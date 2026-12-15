import AppKit
import AVFoundation
import Speech
import Vision

@main @MainActor struct VideoPromptTests {
    static var count = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        count += 1
        if !condition { fatalError("Line \(line) — \(message)") }
    }

    static func videoShortcuts() {
        func selected(_ saved: String?, disabled: Bool = false, primary: String = "right-command") -> VideoKey? {
            VideoKey.selected(saved, disabled: disabled, primary: primary)
        }
        check(selected(nil) == nil && selected("") == nil, "fresh installation has no camera shortcut")
        check(selected("Right Option", disabled: true) == nil, "preserve disabled choice")
        for (saved, key) in [("Right Option", VideoKey.right), ("Left Option", .left), ("Right Control", .control)] {
            check(selected(saved) == key && selected(key.config) == key && key.rawValue == saved,
                  "migrate explicit \(saved) without assigning it to new users")
        }
        for invalid in ["bogus", "left+right", "control++space", "ctrl+control+a", "a", "shift+a",
                        "space", "enter", "tab", "escape", "ctrl+esc", "cmd+v", "command+v", "keypad-2"] {
            check(selected(invalid) == nil, "reject unsafe or malformed \(invalid)")
        }
        let combo = selected("Alt + Ctrl + Space")
        check(combo?.config == "control+option+space" && combo?.code == 49, "normalize aliases and modifier order")
        check(selected(combo?.rawValue) == combo, "display name round-trips")
        check(selected("f8")?.rawValue == "F8", "standalone function keys")
        check(selected("Left Command")?.code == 55, "opposite physical side is distinct")
        check(selected("Right Command") == nil, "dictation key reserved")
        check(selected("cmd+space") == nil && selected("Right Control", primary: "ctrl+space") == nil,
              "neither shortcut can be a modifier-only prefix of the other")
        check(selected("alt+control+space", primary: "ctrl+option+space") == nil, "matching shortcut, reordered")
        check(selected("ctrl+space", primary: "alt+space") != nil, "distinct modifiers on the same regular key")
        check(selected("f8", primary: "unknown") == nil, "unknown primary cannot activate camera shortcut")
    }

    static func customRouting() {
        let ctrl = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x01)
        let option = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        let both = ctrl.union(option)
        let cmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        let shortcut = VideoKey(rawValue: "control+option+space")
        var normal = HotKeyRouter(binding: HotKeyBinding("right-command")!)
        var video = VideoGesture(key: shortcut, hold: false)
        var dictation = [HotKeyEvent]()
        func event(_ type: CGEventType, _ code: Int64, _ flags: CGEventFlags, _ time: Double,
                   repeatKey: Bool = false, consumed: Bool = false, line: Int = #line) -> Trigger.Action {
            let action = video.route(type: type, code: code, flags: flags, at: time,
                                     keysDown: normal.hasHeldKeys, repeatKey: repeatKey)
            let route = normal.route(type: type, code: code, flags: flags, repeatKey: repeatKey, time: time)
            dictation += route.events
            check((video.consumed || route.consumed) == consumed, "wrong key consumption", line: line)
            return action
        }
        _ = event(.flagsChanged, 59, ctrl, 1)
        _ = event(.flagsChanged, 61, both, 1.01)
        _ = event(.keyDown, 49, both, 1.02, consumed: true)
        check(event(.keyDown, 49, both, 1.03, repeatKey: true, consumed: true) == .none, "autorepeat")
        check(event(.keyUp, 49, both, 1.04, consumed: true) == .toggle, "main key released first")
        _ = event(.flagsChanged, 61, ctrl, 1.05)
        _ = event(.flagsChanged, 59, [], 1.06)
        for (code, remaining) in [(Int64(59), option), (61, ctrl)] {
            _ = event(.keyDown, 49, both, 2, consumed: true)
            check(event(.flagsChanged, code, remaining, 2.1) == .toggle, "either modifier can release first")
            check(event(.keyDown, 49, remaining, 2.2, repeatKey: true, consumed: true) == .none,
                  "consumed down never leaks repeats")
            check(event(.keyUp, 49, [], 2.3, consumed: true) == .none, "final release never toggles twice")
        }
        for flags in [CGEventFlags(), ctrl, option, both.union(.maskShift), both.union(.maskSecondaryFn)] {
            _ = event(.keyDown, 49, flags, 3)
            check(event(.keyUp, 49, [], 3.1) == .none, "invalid chord passes through")
        }
        _ = event(.keyDown, 49, [], 4)
        _ = event(.keyDown, 49, both, 4.1, repeatKey: true)
        check(event(.keyUp, 49, both, 4.2) == .none, "held typing cannot become a video shortcut")
        _ = event(.keyDown, 0, [], 5)
        _ = event(.keyDown, 49, both, 5.1)
        check(event(.keyUp, 49, [], 5.2) == .none, "unrelated held key blocks capture")
        _ = event(.keyUp, 0, [], 5.3)
        _ = event(.keyDown, 49, both, 6, consumed: true)
        _ = event(.flagsChanged, 56, both.union(.maskShift), 6.05)
        check(event(.keyUp, 49, both, 6.1, consumed: true) == .none, "added modifier disarms")
        video = VideoGesture(key: shortcut, hold: true)
        _ = event(.keyDown, 49, both, 7, consumed: true)
        check(video.schedule && video.tick(at: 7.42) == .begin, "regular key starts a deliberate hold")
        check(event(.flagsChanged, 59, option, 7.5) == .finish, "modifier released during hold")
        video.reset()
        _ = event(.keyDown, 49, [], 7.6, repeatKey: true, consumed: true)
        _ = event(.keyUp, 49, [], 7.7, consumed: true)
        _ = event(.keyDown, 49, both, 8, consumed: true)
        check(video.tick(at: 8.41) == .begin && event(.keyDown, 53, both, 8.6) == .cancel, "Escape cancels")
        _ = event(.keyUp, 53, both, 8.65)
        check(event(.keyUp, 49, [], 8.7, consumed: true) == .none, "cancelled shortcut never leaks")
        video = VideoGesture(key: VideoKey(rawValue: "F8"), hold: false)
        _ = event(.keyDown, 100, .maskSecondaryFn, 9, consumed: true)
        check(event(.keyUp, 100, [], 9.1, consumed: true) == .toggle, "F8 with macOS Fn bit")
        video = VideoGesture(key: VideoKey(rawValue: "control+right-option"), hold: false)
        _ = event(.flagsChanged, 59, ctrl, 10)
        _ = event(.flagsChanged, 61, both, 10.01)
        check(event(.flagsChanged, 59, option, 10.1) == .toggle &&
              event(.flagsChanged, 61, [], 10.2) == .none, "physical modifier combo ends once")
        _ = event(.flagsChanged, 61, option, 10.3)
        _ = event(.flagsChanged, 59, both, 10.4)
        check(event(.flagsChanged, 61, ctrl, 10.5) == .toggle &&
              event(.flagsChanged, 59, [], 10.6) == .none, "physical modifiers in reverse order")
        check(dictation.isEmpty, "no dictation side effects from video")
        _ = event(.flagsChanged, 54, cmd, 11)
        check(event(.flagsChanged, 54, [], 11.1) == .none && dictation == [.begin, .latch],
              "dictation still works independently")
        normal = HotKeyRouter(binding: HotKeyBinding("option+space")!)
        dictation = []
        video = VideoGesture(key: shortcut, hold: false)
        _ = event(.keyDown, 49, option, 12, consumed: true)
        check(event(.keyUp, 49, [], 12.1, consumed: true) == .none && dictation == [.begin, .latch],
              "same-key primary remains independent")
        _ = event(.keyDown, 49, both, 13, consumed: true)
        check(event(.keyUp, 49, [], 13.1, consumed: true) == .toggle && dictation == [.begin, .latch],
              "distinct video modifiers do not stop dictation")
    }

    static func trigger() {
        check(VideoKey.right.code == 61 && VideoKey.right.config == "right-option", "Right Option key")
        check(VideoKey.right.side == VideoKey.left.opposite && VideoKey.right.side != VideoKey.left.side, "sides differ")
        var key = Trigger()
        check(key.up(at: 0, hold: false) == .none, "ignore orphan release")
        for t in [1.0, 2.0] {
            key.down(at: t, clean: true)
            check(key.timePassed(t + 0.4, hold: false) == .none, "toggle mode ignores hold timer")
            check(key.up(at: t + 0.45, hold: false) == .toggle && !key.isPressed, "tap toggles once")
        }
        key.down(at: 3, clean: false)
        check(key.timePassed(4, hold: true) == .none && key.up(at: 4, hold: false) == .none, "existing chord")
        key.down(at: 5, clean: true)
        check(key.interrupt() == .none && key.up(at: 5.1, hold: false) == .none, "new chord cancels tap")
        key.down(at: 6, clean: true)
        check(key.up(at: 7, hold: false) == .none, "long press does not toggle")
        key.down(at: 8, clean: true)
        check(key.up(at: 8.1, hold: true) == .none, "short tap in hold mode")
        key.down(at: 9, clean: true)
        key.down(at: 9.2, clean: true)
        check(key.timePassed(9.3, hold: true) == .none, "wait for hold")
        check(key.timePassed(9.4, hold: true) == .begin && key.isHolding, "repeated down preserves start")
        check(key.timePassed(10, hold: true) == .none && key.up(at: 11, hold: true) == .finish, "finish once")
        key.down(at: 12, clean: true)
        check(key.timePassed(13, hold: true) == .begin && key.interrupt() == .cancel, "interrupt active hold")
        check(!key.isHolding && key.up(at: 14, hold: true) == .none, "cancel cannot publish")
        key.down(at: 15, clean: true)
        key.reset()
        check(key.up(at: 15.1, hold: false) == .none, "reset disarms release")
    }

    /// Feed values directly to the event router. No CGEvent is created or posted.
    static func routing() {
        let right = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
        let left = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x20)
        let control = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)
        var route = VideoGesture(key: .right, hold: false)
        func event(_ type: CGEventType, _ code: Int64, _ flags: CGEventFlags, _ t: Double,
                   held: Bool = false) -> Trigger.Action {
            route.route(type: type, code: code, flags: flags, at: t, keysDown: held)
        }
        for (key, code, flag, other, wrong) in [(VideoKey.right, Int64(61), right, Int64(58), left),
                                                (.left, 58, left, 61, right), (.control, 62, control, 61, right)] {
            route = VideoGesture(key: key, hold: false)
            check(event(.flagsChanged, other, wrong, 0) == .none && event(.flagsChanged, other, [], 0.1) == .none,
                  "other modifier ignored for \(key)")
            check(event(.flagsChanged, code, flag, 1) == .none && !route.schedule, "tap waits for release")
            check(event(.flagsChanged, code, [], 1.1) == .toggle, "physical \(key) toggles")
        }
        route = VideoGesture(key: .right, hold: false)
        for extra in [CGEventFlags.maskCommand, .maskShift, .maskControl, .maskSecondaryFn, left] {
            check(event(.flagsChanged, 61, right.union(extra), 2) == .none &&
                  event(.flagsChanged, 61, extra, 2.1) == .none, "modified Option never toggles")
        }
        check(event(.flagsChanged, 61, right, 3, held: true) == .none &&
              event(.flagsChanged, 61, [], 3.1) == .none, "already held nonmodifier")
        for (type, code) in [(CGEventType.keyDown, Int64(10)), (.flagsChanged, 58), (.leftMouseDown, -1),
                             (.rightMouseDown, -1), (.scrollWheel, -1), (.leftMouseDragged, -1)] {
            _ = event(.flagsChanged, 61, right, 4)
            check(event(type, code, right, 4.1) == .none && event(.flagsChanged, 61, [], 4.2) == .none,
                  "keyboard and mouse shortcuts disarm tap")
        }
        check(event(.keyDown, 53, [], 5) == .cancel, "Escape cancels latched recording")
        route = VideoGesture(key: .right, hold: true)
        check(event(.flagsChanged, 61, right, 6) == .none && route.schedule, "clean down arms hold timer")
        check(route.tick(at: 6.4) == .begin && event(.flagsChanged, 61, [], 7) == .finish, "hold to record")
        _ = event(.flagsChanged, 61, right, 8)
        _ = event(.scrollWheel, -1, right, 8.1)
        check(!route.schedule && route.tick(at: 8.4) == .none &&
              event(.flagsChanged, 61, [], 9) == .none, "scroll cancels pending timer")
        for (type, code) in [(CGEventType.leftMouseDown, Int64(-1)), (.keyDown, 53), (.keyDown, 48)] {
            _ = event(.flagsChanged, 61, right, 10)
            check(route.tick(at: 10.4) == .begin && event(type, code, right, 11) == .cancel &&
                  event(.flagsChanged, 61, [], 12) == .none, "interrupt active hold without finishing")
        }
        route = VideoGesture(key: nil, hold: false)
        check(event(.flagsChanged, 61, right, 13) == .none && event(.flagsChanged, 61, [], 13.1) == .none &&
              event(.keyDown, 53, [], 14) == .none, "disabled mode ignores Option and Escape")
    }

    static func hints() {
        func sample(_ t: Double, _ xs: Double...) -> MotionHints.Sample {
            .init(time: t, hands: xs.map { x in
                [.wrist: CGPoint(x: x, y: 0.1), .thumbTip: CGPoint(x: x, y: 0.2),
                 .indexTip: CGPoint(x: x, y: 0.5), .middleTip: CGPoint(x: x, y: 0.55),
                 .ringTip: CGPoint(x: x, y: 0.45), .littleTip: CGPoint(x: x, y: 0.4)]
            })
        }
        let rank = MotionHints.rank
        check(rank([sample(0), sample(1)]).isEmpty, "no visible hands")
        check(rank([sample(0, 0.1, 0.7), sample(1, 0.71, 0.09)]).isEmpty, "ignore jitter and hand ordering")
        check(rank([sample(0, 0.2), sample(1, 0.2, 0.9), sample(2, 0.2)]).isEmpty, "single noisy detection")
        check(rank([sample(0), sample(0.25, 0.2), sample(0.5, 0.2)]) == [0.25], "newly held pose")
        check(rank([sample(0.5, 0.5), sample(0, 0.1), sample(0.25, 0.3), sample(0.75, 0.5)]) == [0.5],
              "prefer settled endpoint and suppress nearby repeats")
        check(rank([sample(0, 0.1), sample(1, 0.15), sample(2, 0.3), sample(3, 0.6),
                    sample(4, 0.4), sample(5, 0.65)]) == [2, 3, 4, 5], "strongest four in time order")

        func timed(_ text: String, _ t: Double) -> AttributedString {
            var run = AttributedString(text)
            run.audioTimeRange = CMTimeRange(start: .init(seconds: t, preferredTimescale: 600),
                                             duration: .init(value: 1, timescale: 5))
            return run
        }
        check(WordTiming.summarize(AttributedString(" \n")) == nil, "blank transcript")
        check(WordTiming.summarize(AttributedString("Like this."))?.anchors == [], "no invented time")
        var words = timed(" I think that ", 0) + timed("therefore ", 1) + timed("this ", 2)
        words += timed("like ", 2.2) + timed("THAT, ", 2.4) + timed("over here. ", 4)
        let summary = WordTiming.summarize(words)
        check(summary?.transcript == "I think that therefore this like THAT, over here.", "retain spoken words")
        check(summary?.anchors == [2.4, 4], "word boundaries, qualified that and priority over bare this")
        var many = AttributedString()
        for i in 1...6 { many += timed("here ", Double(i)) }
        many += timed("this wide", 9)
        check(WordTiming.summarize(many)?.anchors == [1, 2, 3, 4, 9], "prioritize explicit late gesture")
    }

    static func storage(_ folder: URL) throws -> URL {
        let fm = FileManager.default
        let store = ClipStore(root: folder.appendingPathComponent("Private Clips", isDirectory: true))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func place(_ file: URL, age: Double) throws {
            try Data("fixture".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
        func exists(_ file: URL) -> Bool { fm.fileExists(atPath: file.path) }
        let latest = try store.nextURL(), older = try store.nextURL(), expired = try store.nextURL()
        let permissions = try fm.attributesOfItem(atPath: store.root.path)[.posixPermissions] as? NSNumber
        check(permissions?.intValue == 0o700, "private storage directory")
        check(latest != older && store.owned(latest) && latest.pathExtension == "mp4", "unique owned recording")
        check(ClipStore.lifetime == 86400, "one-day retention")
        try place(latest, age: 1)
        try place(older, age: ClipStore.lifetime - 1)
        try place(expired, age: ClipStore.lifetime)
        let outside = folder.appendingPathComponent(expired.lastPathComponent)
        let foreign = store.root.appendingPathComponent("Sona-unrelated.mp4")
        let suffix = expired.appendingPathExtension("backup")
        for file in [outside, foreign, suffix] {
            check(!store.owned(file), "reject foreign recording")
            try place(file, age: 100000)
        }
        let link = try store.nextURL()
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        var active = [URL](), stale = [URL]()
        for ext in ["mov", "partial.mp4"] {
            let fresh = latest.deletingPathExtension().appendingPathExtension(ext)
            let old = expired.deletingPathExtension().appendingPathExtension(ext)
            check(store.owned(fresh) && store.owned(old), "owned \(ext)")
            try place(fresh, age: 599)
            try place(old, age: 600)
            active.append(fresh)
            stale.append(old)
        }
        let kept = ClipStore(root: store.root).purge(now: now)
        check(kept.allSatisfy(store.owned) && kept.map(\.lastPathComponent) == [latest, older].map(\.lastPathComponent), "reopen with only finished clips, newest first")
        check(!exists(expired) && !stale.contains(where: exists), "expired movie and partials removed")
        check(([outside, foreign, suffix, link] + active).allSatisfy(exists), "unrelated and active files untouched")
        return latest
    }

    static func promptFocus() {
        let pid = getpid()
        let field = AXUIElementCreateApplication(pid)
        let other = AXUIElementCreateApplication(pid + 1)
        let session = UUID()
        func target(_ revision: UInt64, element: AXUIElement? = nil, window: CGWindowID = 12,
                    document: String? = nil, title: String = "Prompt", protected: Bool = false,
                    process: pid_t? = nil) -> FocusedElement.Target {
            FocusedElement.Target(pid: process ?? pid, element: element, window: nil, document: document,
                                  windowTitle: title, windowID: window,
                                  activity: .init(session: session, revision: revision), blocked: protected)
        }
        let editor = target(0, element: field)
        let replacement = target(0, element: other)
        check(ClipPaste.canWaitForField(editor, atStop: replacement), "allow transient redraw to settle")
        check(!ClipPaste.canWaitForField(editor, atStop: target(1, element: other)), "click prevents redraw fallback")
        check(!ClipPaste.canWaitForField(editor, atStop: target(0, element: other, protected: true)),
              "protected controls cannot trigger redraw fallback")
        check(ClipPaste.match(editor, replacement, requireField: true) == .fieldChanged, "never redirect to replacement")
        check(ClipPaste.match(editor, target(0), requireField: true) == .unavailable, "no coarse redraw fallback")
        check(ClipPaste.match(editor, editor, requireField: true) == .same, "original field returned")
        let refocused = target(3, element: field)
        let confirmed = ClipPaste.confirm(editor, atStop: refocused)
        check(confirmed?.activity == refocused.activity, "explicit stop accepts a click in the same field")
        check(ClipPaste.match(editor, refocused) == .activityChanged, "no implicit re-anchoring after stop")
        check(ClipPaste.match(refocused, target(3, element: other)) == .fieldChanged, "reject later field change")
        check(ClipPaste.match(refocused, target(3, element: field, window: 14)) == .windowChanged, "window change")
        check(ClipPaste.confirm(editor, atStop: target(3, element: other)) == nil, "reject a new field at stop")
        check(ClipPaste.confirm(editor, atStop: target(3)) == nil, "no field downgrade after a click")
        check(ClipPaste.confirm(editor, atStop: target(0))?.element != nil, "preserve known field")
        let coarse = target(0)
        let sameWindow = target(4)
        check(ClipPaste.confirm(coarse, atStop: sameWindow)?.activity == sameWindow.activity,
              "explicit stop refreshes a coarse editor in the same window")
        check(ClipPaste.match(sameWindow, target(5)) == .activityChanged, "click during save blocks coarse paste")
        check(ClipPaste.confirm(coarse, atStop: target(4, window: 21)) == nil, "reject switched window")
        check(ClipPaste.confirm(coarse, atStop: target(4, document: "different")) == nil, "reject switched document")
        check(ClipPaste.confirm(coarse, atStop: target(4, title: "Other")) == nil, "reject switched tab")
        check(ClipPaste.confirm(coarse, atStop: target(4, protected: true)) == nil, "reject secure destination")
        check(ClipPaste.confirm(coarse, atStop: target(4, process: pid + 1)) == nil, "reject switched app")
        var otherSession = sameWindow
        otherSession.activity = .init(session: UUID(), revision: 4)
        check(ClipPaste.confirm(coarse, atStop: otherSession) == nil, "reject replaced tracking session")
        check(ClipPaste.match(sameWindow, nil) == .unavailable, "temporary AX failure")
    }

    static func paste(_ file: URL) async {
        let clip = Clip(url: file, speech: [0, 0.5, 2, 4, 6, 8, .nan], motion: [-1, 2.2, 10, 12, .infinity, 999],
                        transcript: "private-test-transcript", reference: "  pinching\n means    smaller  ")
        check(clip.timestamps == [0, 2, 6, 8, 12], "filter, merge and spread timestamps")
        let text = clip.prompt(local: false)
        check(!text.contains(file.path) && !text.contains(clip.transcript), "attachment omits path and transcript")
        check(text.contains("pinching means smaller") && text.contains("12.0s"), "reference and time hints")
        check(clip.prompt(local: true).contains(file.path), "local prompt includes path")
        let codex = clip.prompt(local: false, codex: true)
        check(codex.contains(file.path) && codex.contains("attached video") && !codex.contains(clip.transcript),
              "desktop Codex includes local fallback for missing attachment")
        check(text.contains("original audio") && text.contains("hand movements") && text.contains("emphasis"),
              "automatic audiovisual instructions")

        let board = NSPasteboard(name: .init("SonaVideoTests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let custom = NSPasteboard.PasteboardType("test.sona.fixture")
        let bytes = Data([0, 5, 255])
        let original = NSPasteboardItem()
        original.setString("original", forType: .string)
        original.setData(bytes, forType: custom)
        board.clearContents()
        check(board.writeObjects([original]), "isolated test pasteboard available")
        var posted = [String]()
        var focused = true, allow = true
        var duringPause: () -> Void = {}
        let pid = getpid()
        let paste = ClipPaste(board: board, post: { target in
            check(target == pid, "target PID preserved")
            posted.append(board.string(forType: .fileURL) ?? board.string(forType: .string) ?? "")
            return allow
        }, pause: { _ in duringPause() })
        func deliver(_ mode: Delivery) async -> ClipPaste.Outcome {
            posted = []
            return await paste.deliver(clip, mode: mode, pid: pid, valid: { focused })
        }
        let before = board.changeCount
        check(await deliver(.review) == .saved && posted.isEmpty, "manual review never posts")
        focused = false
        check(await deliver(.attach) == .saved && posted.isEmpty && board.changeCount == before, "stale target")
        check(paste.failure == .focus, "records stop reason without content")
        duringPause = { focused = true }
        check(await deliver(.attach) == .requested && posted == [text, file.absoluteString],
              "temporary modifier or AX gap heals before paste")
        duringPause = {}
        posted = []
        check(await paste.deliver(clip, mode: .attach, pid: pid, codex: true, valid: { true }) == .requested &&
              posted == [codex, file.absoluteString], "desktop fallback never replaces the actual file")
        posted = []
        check(await paste.deliver(clip, mode: .attach, pid: pid, fileOnly: true, valid: { true }) == .requested &&
              posted == [file.absoluteString], "retry only missing attachment")
        focused = true
        check(await deliver(.attach) == .requested && posted == [text, file.absoluteString], "instructions then movie")
        check(board.string(forType: .string) == "original" && board.data(forType: custom) == bytes,
              "restore original text and binary representations")
        check(await deliver(.local) == .requested && posted == [clip.prompt(local: true)], "local path only")
        allow = false
        check(await deliver(.attach) == .saved && posted == [text], "failed post falls back to saved file")
        check(paste.failure == .post, "failed post not retried")
        allow = true
        duringPause = { focused = false }
        check(await deliver(.attach) == .partial && posted == [text], "focus changed before attachment")
        check(board.string(forType: .string) == "original", "restore after interrupted delivery")
        focused = true
        duringPause = {
            board.clearContents()
            board.setString("new copy", forType: .string)
        }
        check(await deliver(.attach) == .partial && posted == [text], "copy changed before attachment")
        check(paste.failure == .changed, "clipboard ownership changed")
        check(board.string(forType: .string) == "new copy", "do not overwrite a newer copy")
        focused = false
        duringPause = {
            board.clearContents()
            board.setString("copy while waiting", forType: .string)
            focused = true
        }
        check(await deliver(.attach) == .saved && posted.isEmpty && board.string(forType: .string) == "copy while waiting",
              "do not claim a new clipboard during retry")
        check(ClipPaste.file(clip)?.string(forType: .fileURL) == file.absoluteString, "manual file remains available")
        check(ClipPaste.file(Clip(url: file.appendingPathExtension("missing"))) == nil, "missing file unavailable")
    }

    // Feed decoded samples to the production writer with a late camera. Never
    // start an AVCaptureSession or use a system capture device in these tests.
    static func directRecording(_ input: URL, folder: URL) async throws {
        let media = AVURLAsset(url: input)
        let reader = try AVAssetReader(asset: media)
        let video = AVAssetReaderTrackOutput(track: try await media.loadTracks(withMediaType: .video)[0],
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        let audio = AVAssetReaderTrackOutput(track: try await media.loadTracks(withMediaType: .audio)[0],
            outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        reader.add(video)
        reader.add(audio)
        check(reader.startReading(), "decode synthetic samples")
        defer { reader.cancelReading() }
        let temp = folder.appendingPathComponent("capture.partial.mp4")
        let output = folder.appendingPathComponent("capture.mp4")
        var ready = 0
        let writer = try ClipWriter(file: temp) { event in
            switch event {
            case .ready: ready += 1
            case .failed(let error): fatalError("Encoding failed \(error)")
            case .limit: fatalError("Unexpected limit")
            }
        }
        defer { writer.discard() }
        let delay = min(0.6, try await media.load(.duration).seconds / 4)
        writer.samples.sync {
            var v = video.copyNextSampleBuffer(), a = audio.copyNextSampleBuffer()
            while let picture = v, let sound = a {
                let isVideo = picture.presentationTimeStamp <= sound.presentationTimeStamp
                let sample = isVideo ? picture : sound
                let time = sample.presentationTimeStamp.seconds
                if time > delay + 1.0 { break }
                if !isVideo || time >= delay { writer.receive(sample, isVideo: isVideo) }
                if isVideo { v = video.copyNextSampleBuffer() } else { a = audio.copyNextSampleBuffer() }
                if time >= delay { usleep(8000) }
            }
        }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            writer.finish { done.resume(with: $0) }
        }
        check(ready == 1, "ready only once for both tracks")
        try await Recorder.publish(temp: temp, destination: output, byteLimit: 90_000_000)
        let clip = AVURLAsset(url: output)
        let picture = try await clip.loadTracks(withMediaType: .video)[0].load(.timeRange)
        let sound = try await clip.loadTracks(withMediaType: .audio)[0].load(.timeRange)
        check(abs((picture.start - sound.start).seconds) <= 0.15, "trimmed delayed camera lead-in")
        check(abs((picture.end - sound.end).seconds) <= 0.15, "both tracks finish together")
        let cancelled = try ClipWriter(file: temp) { _ in fatalError("cancelled recording") }
        cancelled.discard()
        check(!FileManager.default.fileExists(atPath: temp.path), "cancel removes unfinished movie")
    }

    static func streams(_ input: URL, missing: URL?, folder: URL) async throws {
        let fm = FileManager.default
        let output = folder.appendingPathComponent("export.mp4")
        let partial = folder.appendingPathComponent("export.partial.mp4")
        if let missing {
            check(fm.fileExists(atPath: missing.path), "missing-stream fixture must exist")
            do {
                try await Recorder.prepareForPaste(movie: missing, destination: output)
                check(false, "missing-stream fixture must be rejected")
            } catch {
                check(!fm.fileExists(atPath: output.path) && !fm.fileExists(atPath: partial.path), "no partial export")
            }
        }
        try await Recorder.prepareForPaste(movie: input, destination: output)
        check(fm.fileExists(atPath: input.path) && !fm.fileExists(atPath: partial.path), "source retained, temp removed")
        let attrs = try fm.attributesOfItem(atPath: output.path)
        check((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, "private movie permissions")
        let asset = AVURLAsset(url: output)
        for (type, expected) in [(AVMediaType.video, kCMVideoCodecType_H264), (.audio, kAudioFormatMPEG4AAC)] {
            let tracks = try await asset.loadTracks(withMediaType: type)
            check(!tracks.isEmpty, "required \(type.rawValue) track")
            let (formats, range) = try await tracks[0].load(.formatDescriptions, .timeRange)
            check(range.duration.seconds > 0 && formats.first?.mediaSubType.rawValue == expected, "playable \(type.rawValue)")
        }
        do {
            try await Recorder.prepareForPaste(movie: input, destination: output)
            check(false, "existing destination must not be overwritten")
        } catch { check(fm.fileExists(atPath: output.path), "kept original export") }
    }

    static func main() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("SonaVideoTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let changed = NSError(domain: AVFoundationErrorDomain, code: AVError.sessionConfigurationChanged.rawValue)
        check(Recorder.message(for: changed, stage: "capture").contains("session changed"), "configuration error must not blame permissions")
        let unknown = NSError(domain: "Test", code: -13, userInfo: [NSLocalizedDescriptionKey: "secret text"])
        let notice = Recorder.message(for: unknown, stage: "save")
        check(notice.contains("save") && notice.contains("-13") && !notice.contains("secret"), "safe error and stage")
        videoShortcuts()
        customRouting()
        trigger()
        routing()
        promptFocus()
        hints()
        let file = try storage(dir)
        let args = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        if let input = args.first {
            try await streams(input, missing: args.dropFirst().first, folder: dir)
            try await directRecording(input, folder: dir)
        } else { print("Stream checks skipped. Supply a synthetic movie to include them.") }
        await paste(file)
        print("PASS \(count) video prompt checks")
    }
}
