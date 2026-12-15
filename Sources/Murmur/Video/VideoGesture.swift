import CoreGraphics

/// Interprets only the configured physical shortcut. Modifier events pass
/// through, so using a modifier as part of another shortcut remains possible.
struct VideoGesture {
    let key: VideoKey?
    let hold: Bool
    private var trigger = Trigger()
    private var suppressUntilUp = false
    private(set) var schedule = false
    private(set) var consumed = false

    init(key: VideoKey?, hold: Bool) { self.key = key; self.hold = hold }

    mutating func reset() {
        trigger.reset()
        schedule = false
        consumed = false
        // Keep suppressing the tail of a consumed press across cancellation.
        // Its key-up (or the next fresh nonrepeat press) clears ownership.
    }

    mutating func tick(at time: Double) -> Trigger.Action {
        trigger.timePassed(time, hold: hold)
    }

    mutating func route(type: CGEventType, code: Int64, flags: CGEventFlags, at time: Double,
                        keysDown: Bool, repeatKey: Bool = false) -> Trigger.Action {
        schedule = false
        consumed = false
        guard let key else { return .none }
        if type == .keyDown, code == 53 {
            reset()
            return repeatKey ? .none : .cancel
        }
        let binding = key.binding
        let own = code == binding.keyCode
        // Function keys carry the Fn bit on some keyboards. Plain character
        // shortcuts and physical modifiers must reject an extra Fn modifier.
        var mask = HotKeyBinding.relevant
        if binding.isModifier || code < 64 { mask.insert(.maskSecondaryFn) }
        let modifiers = flags.intersection(mask)
        let clean = modifiers == binding.modifiers && flags.rawValue & key.opposite == 0
        if own, !binding.isModifier {
            if type == .keyUp {
                consumed = suppressUntilUp
                suppressUntilUp = false
                guard consumed else { return .none }
                if !modifiers.isSubset(of: binding.modifiers) {
                    defer { trigger.reset() }
                    return trigger.interrupt()
                }
                return trigger.up(at: time, hold: hold)
            }
            if type == .keyDown {
                if repeatKey || trigger.isPressed {
                    consumed = suppressUntilUp
                    return .none
                }
                suppressUntilUp = false
                guard clean, !keysDown else { return .none }
                consumed = true
                suppressUntilUp = true
                trigger.down(at: time, clean: true)
                schedule = hold
                return .none
            }
        }
        if type == .flagsChanged,
           let changed = HotKeyBinding.physicalModifiers.values.first(where: { $0.0 == code }) {
            let down = flags.rawValue & changed.1 != 0
            if trigger.isPressed {
                // Releasing either component first completes the same press.
                // Never re-arm on a modifier release from an unrelated chord.
                if !down, binding.modifiers.contains(changed.2), !modifiers.contains(changed.2),
                   modifiers.isSubset(of: binding.modifiers) {
                    return trigger.up(at: time, hold: hold)
                }
                if own && down && clean { return .none }
                if own && !down { defer { trigger.reset() }; return trigger.interrupt() }
                return trigger.interrupt()
            }
            if binding.isModifier, down, clean, !keysDown, binding.modifiers.contains(changed.2),
               flags.rawValue & key.side != 0 {
                trigger.down(at: time, clean: true)
                schedule = hold
            }
            return .none
        }
        return trigger.interrupt()
    }
}
