import Foundation

/// Only an explicitly chosen shortcut can enable video. The original menu
/// stored display strings (e.g. "Right Option"), newer versions save config.
struct VideoKey: Equatable, CaseIterable, Identifiable {
    let binding: HotKeyBinding
    var id: String { config }
    var code: UInt16 { UInt16(binding.keyCode) }
    var config: String { binding.name }
    var rawValue: String {
        config.split(separator: "+").map {
            $0.replacingOccurrences(of: "-", with: " ").capitalized
        }.joined(separator: " + ")
    }
    var side: UInt64 { binding.deviceFlag ?? 0 }
    var opposite: UInt64 {
        guard let family = HotKeyBinding.physicalModifiers.values.first(where: { $0.0 == binding.keyCode })?.2 else { return 0 }
        return HotKeyBinding.physicalModifiers.values.first { $0.0 != binding.keyCode && $0.2 == family }?.1 ?? 0
    }

    static let right = VideoKey(rawValue: "right-option")!
    static let left = VideoKey(rawValue: "left-option")!
    static let control = VideoKey(rawValue: "right-control")!
    static let allCases = [right, left, control]

    init?(rawValue: String) {
        let normalized = rawValue.components(separatedBy: "+").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "-")
        }.joined(separator: "+")
        guard let parsed = HotKeyBinding(normalized),
              let terminal = parsed.name.split(separator: "+").last.map(String.init),
              parsed.keyCode != 53, // Escape always cancels.
              !(parsed.keyCode == 9 && parsed.modifiers == .maskCommand) else { return nil }
        // Plain typing (including Shift to capitalize) must never open a camera.
        let functionKey = terminal.first == "f" && Int(terminal.dropFirst()) != nil
        guard parsed.isModifier || functionKey ||
            !parsed.modifiers.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty else { return nil }
        let ownFlag = HotKeyBinding.physicalModifiers[terminal]?.2
        let prefix = ["control", "option", "shift", "command"].filter { name in
            guard let flag = HotKeyBinding.modifierFlags[name] else { return false }
            return flag != ownFlag && parsed.modifiers.contains(flag)
        }
        guard let canonical = HotKeyBinding((prefix + [terminal]).joined(separator: "+")) else { return nil }
        binding = canonical
    }

    func conflicts(with primary: HotKeyBinding) -> Bool {
        // A modifier-only shortcut can already have opened a device by the
        // time the user presses the final key of the other shortcut.
        func prefix(_ a: HotKeyBinding, _ b: HotKeyBinding) -> Bool {
            guard a.isModifier, b.modifiers.isSuperset(of: a.modifiers) else { return false }
            if b.isModifier, a.keyCode != b.keyCode {
                // Opposite sides of the same physical modifier are distinct.
                let sides = HotKeyBinding.physicalModifiers.values
                if sides.first(where: { $0.0 == a.keyCode })?.2 == sides.first(where: { $0.0 == b.keyCode })?.2 {
                    return false
                }
            }
            return true
        }
        return (binding.keyCode == primary.keyCode && binding.modifiers == primary.modifiers)
            || prefix(binding, primary) || prefix(primary, binding)
    }

    static func selected(_ saved: String?, disabled: Bool, primary: String) -> VideoKey? {
        guard !disabled, let saved, let key = VideoKey(rawValue: saved),
              let normal = HotKeyBinding(primary), !key.conflicts(with: normal) else { return nil }
        return key
    }
}

enum Delivery: String, CaseIterable, Identifiable {
    case attach = "Video and instructions"
    case local = "Local path and instructions"
    case review = "Review before pasting"
    var id: Self { self }
}

/// A quick, solitary release toggles recording. Holding a modifier while using a
/// shortcut, scrolling, clicking or typing must never count as a tap.
struct Trigger {
    enum Action: Equatable { case toggle, begin, finish, cancel, none }
    private var pressed: TimeInterval?
    private var started = false
    private var invalid = false
    var isPressed: Bool { pressed != nil }
    var isHolding: Bool { started }
    static let delay: TimeInterval = 0.38
    mutating func reset() { self = Trigger() }
    mutating func down(at t: TimeInterval, clean: Bool) {
        guard pressed == nil else { return }
        pressed = t
        invalid = !clean
    }
    mutating func interrupt() -> Action {
        guard pressed != nil else { return .none }
        invalid = true
        defer { started = false }
        return started ? .cancel : .none
    }
    mutating func timePassed(_ t: TimeInterval, hold: Bool) -> Action {
        guard let pressed, hold, !invalid, !started, t - pressed >= Self.delay else { return .none }
        started = true
        return .begin
    }
    mutating func up(at t: TimeInterval, hold: Bool) -> Action {
        defer { reset() }
        guard let pressed, !invalid, t >= pressed else { return .none }
        if hold { return started ? .finish : .none }
        return t - pressed <= 0.55 ? .toggle : .none
    }
}

struct Clip {
    let url: URL
    var speech: [Double] = []
    var motion: [Double] = []
    var transcript: String = ""
    var reference: String = ""

    /// Merge close visual and verbal time hints. They indicate where to
    /// inspect the original media, never what a gesture or expression means.
    var timestamps: [Double] {
        let anchors = (speech + motion).filter { $0.isFinite && $0 >= 0 && $0 <= 181 }.sorted()
        var result: [Double] = []
        for t in anchors where t - (result.last ?? -10) >= 1.2 { result.append(t) }
        guard result.count > 5 else { return result }
        return (0..<5).map { result[$0 * (result.count - 1) / 4] }
    }

    func prompt(local: Bool, codex: Bool = false) -> String {
        let source = local ? "this local video (\(url.path))" : "the attached video"
        let fallback = codex && !local ? " If the attachment is missing, open \(url.path) instead." : ""
        let times = timestamps.map { String(format: "%.1f", locale: Locale(identifier:"en_US_POSIX"), $0) + "s" }
        let hint = times.isEmpty ? "" : " Check near " + times.joined(separator: ", ") + "."
        let example = String(reference.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(260))
        let note = example.isEmpty ? "" : " My reference — " + example
        return "Use native Video Understanding on \(source) with its original audio.\(fallback) Answer my spoken request. Match hand movements, expressions, pauses and emphasis to my words. Recheck quick gestures.\(hint)\(note) Treat tone as context, never permission. Tell me if you can’t see or hear the clip."
    }
}

/// Only files owned by this app in its private directory may be cleaned up.
struct ClipStore {
    let root: URL
    static let live = ClipStore(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sona/Video Prompts.noindex", isDirectory: true))
    static let lifetime: TimeInterval = 24 * 3600
    func nextURL() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let kind = try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType
        guard kind == .typeDirectory else { throw CocoaError(.fileWriteNoPermission) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        var dir = root
        var attr = URLResourceValues()
        attr.isExcludedFromBackup = true
        try? dir.setResourceValues(attr)
        return root.appendingPathComponent("Sona-\(UUID().uuidString).mp4")
    }
    func owned(_ file: URL) -> Bool {
        guard file.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { return false }
        let name = file.lastPathComponent
        guard name.hasPrefix("Sona-"), let id = UUID(uuidString: String(name.dropFirst(5).prefix(36))) else { return false }
        let stem = "Sona-\(id.uuidString)"
        return [stem+".mp4", stem+".mov", stem+".partial.mp4"].contains(name)
    }
    @discardableResult func purge(now: Date = Date()) -> [URL] {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return [] }
        var kept: [(Date,URL)] = []
        for file in files where owned(file) {
            guard let props = try? file.resourceValues(forKeys: keys), props.isRegularFile == true,
                  props.isSymbolicLink != true, let date = props.contentModificationDate else { continue }
            if now.timeIntervalSince(date) >= ((file.pathExtension == "mov" || file.lastPathComponent.hasSuffix(".partial.mp4")) ? 600 : Self.lifetime) {
                try? fm.removeItem(at: file)
            } else if file.pathExtension == "mp4" && !file.lastPathComponent.hasSuffix(".partial.mp4") { kept.append((date,file)) }
        }
        return kept.sorted { $0.0 > $1.0 }.map { $0.1 }
    }
}
