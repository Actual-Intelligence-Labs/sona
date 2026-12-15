import AppKit
import ApplicationServices

/// Send only Command-V. Never activate a destination, simulate Return, read the
/// field contents or follow focus to a different window while the movie saves.
@MainActor final class ClipPaste {
    enum Outcome: Equatable { case requested, saved, partial }
    enum Failure: String { case focus, unreadable, changed, write, post, missingFile }
    private(set) var failure: Failure?
    private static let tag = Int64.random(in: 1...Int64.max)
    static func own(_ e: NSEvent) -> Bool {
        e.cgEvent?.getIntegerValueField(.eventSourceUserData) == tag
    }
    private static func send(_ pid: pid_t) -> Bool {
        guard let src = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            event.postToPid(pid)
        }
        return true
    }
    /// An explicit stop confirms the destination again. A click back in the
    /// original editor during the recording should not invalidate the paste.
    /// Preserve the stronger field identity if AX becomes temporarily coarse.
    static func confirm(_ start: FocusedElement.Target, atStop stop: FocusedElement.Target) -> FocusedElement.Target? {
        guard start.activity?.session == stop.activity?.session,
              start.windowID == nil || stop.windowID == nil || start.windowID == stop.windowID else { return nil }
        var anchor = start
        if start.activity != stop.activity {
            guard start.element == nil || stop.element != nil,
                  start.document != nil || start.windowTitle == stop.windowTitle else { return nil }
            anchor.activity = stop.activity
        }
        guard FocusedElement.match(anchor, stop) == .same else { return nil }
        return start.element != nil && stop.element == nil ? anchor : stop
    }

    /// When a control disappears during a redraw, wait for the original
    /// concrete field. Never adopt its replacement or a generic container.
    static func canWaitForField(_ start: FocusedElement.Target, atStop stop: FocusedElement.Target?) -> Bool {
        guard start.element != nil, start.activity != nil, !start.blocked else { return false }
        guard let stop else { return true }
        guard start.activity == stop.activity, !stop.blocked, start.pid == stop.pid,
              start.windowID == stop.windowID, start.document == stop.document,
              start.windowTitle == stop.windowTitle else { return false }
        let reason = FocusedElement.match(start, stop)
        return reason == .fieldChanged || reason == .unavailable
    }

    /// No re-anchoring after stop, even between the two paste requests.
    static func match(_ target: FocusedElement.Target, _ current: FocusedElement.Target?,
                      requireField: Bool = false) -> FocusedElement.Match {
        guard let current else { return .unavailable }
        if requireField && current.element == nil { return .unavailable }
        guard target.activity == current.activity else { return .activityChanged }
        if let before = target.windowID, let after = current.windowID, before != after { return .windowChanged }
        if target.document == nil, let before = target.windowTitle, let after = current.windowTitle,
           before != after { return .documentChanged }
        return FocusedElement.match(target, current)
    }
    static func modifiersClear() -> Bool {
        CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty
    }

    private var snapshot: ClipboardSnapshot?
    private var lease = 0
    private var wrote = false
    private var owned: Int?
    private let board: NSPasteboard
    private let pause: (Int) async -> Void
    private let post: (pid_t) -> Bool
    init(board: NSPasteboard = .general, post: ((pid_t) -> Bool)? = nil,
         pause: @escaping (Int) async -> Void = { try? await Task.sleep(for: .milliseconds($0)) }) {
        self.board = board
        self.post = post ?? { ClipPaste.send($0) }
        self.pause = pause
    }
    static func file(_ clip: Clip) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        guard FileManager.default.fileExists(atPath: clip.url.path),
              item.setString(clip.url.absoluteString, forType: .fileURL) else { return nil }
        return item
    }
    static func text(_ string: String) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        return item.setString(string, forType: .string) ? item : nil
    }
    static func copy(_ item: NSPasteboardItem?) -> Bool {
        guard let item else { return false }
        let board = NSPasteboard.general
        board.clearContents()
        return board.writeObjects([item])
    }

    private func send(_ item: NSPasteboardItem?, pid: pid_t, valid: () -> Bool) -> Bool {
        guard let item else { failure = .write; return false }
        guard !Task.isCancelled, valid() else { failure = .focus; return false }
        guard board.changeCount == owned else { failure = .changed; return false }
        for marker in ["org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"] {
            _ = item.setData(Data(), forType: .init(marker))
        }
        let cleared = board.clearContents()
        owned = cleared
        wrote = true
        guard board.changeCount == cleared else { failure = .changed; return false }
        guard board.writeObjects([item]) else { failure = .write; return false }
        owned = board.changeCount
        guard !Task.isCancelled, valid() else { failure = .focus; return false }
        guard board.changeCount == owned else { failure = .changed; return false }
        guard post(pid) else { failure = .post; return false }
        return true
    }
    func restore() {
        defer { snapshot = nil; owned = nil; wrote = false; lease &+= 1 }
        if wrote, let snapshot, let owned { snapshot.restore(board, onlyIfChangeCount: owned) }
    }
    private func waitForTarget(_ valid: () -> Bool, baseline: Int) async -> Bool {
        // Give released modifiers and transient AX gaps a short time to settle.
        // Never replay a posted paste, or acquire a newly copied clipboard.
        for delay in [0, 50, 100, 160, 240] {
            if delay > 0 { await pause(delay) }
            guard !Task.isCancelled, board.changeCount == baseline else { failure = .changed; return false }
            if valid() { return true }
        }
        failure = .focus
        return false
    }
    func deliver(_ clip: Clip, mode: Delivery, pid: pid_t, codex: Bool = false,
                 fileOnly: Bool = false, valid: () -> Bool) async -> Outcome {
        failure = nil
        guard mode != .review, !fileOnly || mode == .attach, !Task.isCancelled, snapshot == nil else { return .saved }
        let currentLease = lease
        guard FileManager.default.fileExists(atPath: clip.url.path) else { failure = .missingFile; return .saved }
        let baseline = board.changeCount
        guard await waitForTarget(valid, baseline: baseline) else { return .saved }
        var saved = ClipboardSnapshot.capture(board)
        if saved == nil && board.changeCount == baseline {
            await pause(100)
            guard !Task.isCancelled, board.changeCount == baseline else { failure = .changed; return .saved }
            saved = ClipboardSnapshot.capture(board)
        }
        guard currentLease == lease, board.changeCount == baseline else { failure = .changed; return .saved }
        guard let original = saved else { failure = .unreadable; return .saved }
        snapshot = original
        owned = baseline
        defer { if currentLease == lease { restore() } }
        // Text first. Let the target resolve the file URL last so it has a
        // full second to open it, even when attaching spawns a background job.
        if !fileOnly {
            let prompt = clip.prompt(local: mode == .local, codex: codex)
            guard send(Self.text(prompt), pid: pid, valid: valid) else { return .saved }
        }
        if mode == .attach {
            if !fileOnly { await pause(300) }
            guard currentLease == lease, let owned, await waitForTarget(valid, baseline: owned), currentLease == lease,
                  send(Self.file(clip), pid: pid, valid: valid) else { return fileOnly ? .saved : .partial }
        }
        await pause(1300)
        return .requested
    }
}
