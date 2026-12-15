import AppKit
import AVFoundation

/// A second input to Sona. The recording surface, cue player, event tap and
/// focus tracker are shared with ordinary dictation. No model runs remotely
/// here. The recipient decides whether to inspect the movie.
@MainActor final class VideoPrompt: NSObject {
    private enum Phase { case idle, authorizing, opening, recording, saving, indexing, pasting }
    private var phase: Phase = .idle
    var busy: Bool { phase != .idle || editing }
    private var editing = false
    private let bar: StatusBarController
    private let cue: CuePlaying
    private let deadlines: AppState.Deadlines
    private let store = ClipStore.live
    private let paste = ClipPaste()
    private var job: Recorder?
    private var target: FocusedElement.Target?
    private var requireOriginalField = false
    private var session = 0
    private var timer: Task<Void, Never>?
    private var processing: Task<Void, Never>?
    private var speech: Task<WordTiming.Result?, Never>?
    private var hands: Task<[Double], Never>?
    private var pending: Clip?
    private var latest: Clip?
    private var cuePlaying = false
    private var purgeTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var sleepObserver: NSObjectProtocol?
    var canStart: () -> Bool = { false }
    var prepare: () -> Void = {}
    var rebind: () -> Void = {}
    var chooseShortcut: () -> Void = {}
    var reset: () -> Void = {}
    var primary: () -> String = { "right-command" }
    private let defaults = UserDefaults.standard
    var key: VideoKey? {
        VideoKey.selected(defaults.string(forKey: "video.key"), disabled: defaults.bool(forKey: "video.disabled"),
                          primary: primary())
    }
    /// Called only after Save in the video picker or an explicit menu choice.
    func selectShortcut(_ shortcut: VideoKey) {
        guard let binding = HotKeyBinding(primary()), !shortcut.conflicts(with: binding) else { return }
        defaults.set(shortcut.config, forKey: "video.key")
        defaults.set(false, forKey: "video.disabled")
        Recorder.prewarm()
    }
    private func shortcutHint(_ key: VideoKey) -> String {
        let glyphs = ["option":"⌥", "command":"⌘", "control":"⌃", "shift":"⇧", "space":"Space",
                      "right-option":"⌥", "left-option":"⌥", "right-command":"⌘", "left-command":"⌘",
                      "right-control":"⌃", "left-control":"⌃", "right-shift":"⇧", "left-shift":"⇧"]
        let hint = key.config.split(separator: "+").map { glyphs[String($0)] ?? $0.uppercased() }.joined()
        return hint.count <= 8 ? hint : "shortcut"
    }
    var hold: Bool { defaults.bool(forKey: "video.hold") }
    private var mode: Delivery { Delivery(rawValue: defaults.string(forKey: "video.delivery") ?? "") ?? .attach }
    private var reference: String { defaults.string(forKey: "video.reference") ?? "" }
    private var useTiming: Bool { !defaults.bool(forKey: "video.skipTiming") }
    init(_ bar: StatusBarController, _ cue: CuePlaying, _ deadlines: AppState.Deadlines) {
        self.bar = bar; self.cue = cue; self.deadlines = deadlines
        super.init()
    }
    func start() {
        if key != nil { Recorder.prewarm() }
        refreshFiles()
        bar.videoMenu = { [weak self] in self?.menu() }
        purgeTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in if self?.busy == false { self?.refreshFiles() } }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }
        sleepObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
    }
    private func refreshFiles() {
        let kept = store.purge()
        if latest?.url != kept.first {
            latest = kept.first.map { Clip(url: $0) }
            bar.refreshMenu()
        }
    }
    func shutdown() {
        cancel()
        purgeTimer?.invalidate()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        if let sleepObserver { DistributedNotificationCenter.default().removeObserver(sleepObserver) }
    }
    func handle(_ action: Trigger.Action) {
        if editing { return }
        switch action {
        case .cancel: cancel()
        case .toggle: if phase == .idle { begin() } else { finish() }
        case .begin: if phase == .idle { begin() }
        case .finish: finish()
        case .none: break
        }
    }
    private func begin() {
        guard canStart(), !busy, key != nil, AXIsProcessTrusted(), !NSApp.isActive else { return }
        let pressed = ProcessInfo.processInfo.systemUptime
        // Permission dialogs can steal focus. A grant never starts capture
        // from underneath the dialog. A new tap establishes the destination.
        if ![AVMediaType.video, .audio].allSatisfy({ AVCaptureDevice.authorizationStatus(for: $0) == .authorized }) {
            let focus = TextFocus.probe()
            if focus.certain && !focus.accepts { return }
            askForAccess()
            return
        }
        prepare()
        FocusedElement.beginTrackingActivity(ignoringKey: { ClipPaste.own($0) })
        guard let target = FocusedElement.captureTarget(), !target.blocked else {
            FocusedElement.endTrackingActivity()
            bar.showError("Click in a prompt box first.")
            return
        }
        self.target = target
        let url: URL
        do { url = try store.nextURL() }
        catch { end("Can’t save a video on this Mac."); return }
        session &+= 1
        let id = session
        phase = .opening
        bar.showProcessing()
        arm(deadlines.videoOpen, "Camera didn’t start. Try again.")
        let job = Recorder()
        self.job = job
        job.start(to: url, ready: { [weak self] in
            guard let self, self.session == id, self.phase == .opening else { return }
            self.record(id)
            Log.write("video: ready_ms=\(Int((ProcessInfo.processInfo.systemUptime - pressed) * 1000))")
        }, completion: { [weak self] result in
            guard let self, self.session == id else {
                if case .success(let file) = result { try? FileManager.default.removeItem(at: file) }
                return
            }
            self.complete(result, id)
        })
        bar.refreshMenu()
    }
    private func askForAccess() {
        guard phase == .idle, canStart() else { return }
        session &+= 1
        let id = session
        phase = .authorizing
        arm(60, "Tap the shortcut again when ready.")
        processing = Task { [weak self] in
            for type in [AVMediaType.video, .audio] {
                if AVCaptureDevice.authorizationStatus(for: type) == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: type)
                }
                guard let self, id == self.session, !Task.isCancelled else { return }
                guard AVCaptureDevice.authorizationStatus(for: type) == .authorized else {
                    let name = type == .video ? "Camera" : "Microphone"
                    self.end("Allow \(name) in Privacy & Security.")
                    return
                }
            }
            Recorder.prewarm()
            self?.end("Ready. Use the video shortcut again.")
        }
    }
    private func record(_ id: Int) {
        guard let job, let key else { cancel(); return }
        phase = .recording
        let glyph = shortcutHint(key)
        let hint = hold ? "Release \(glyph) to finish" : "Tap \(glyph) to finish"
        bar.showVideo(preview: job.preview, finishHint: hint)
        cuePlaying = true
        cue.start()
        bar.refreshMenu()
        timer?.cancel()
        let start = ProcessInfo.processInfo.systemUptime
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, self.session == id, self.phase == .recording else { return }
                let elapsed = Int(ProcessInfo.processInfo.systemUptime - start)
                self.bar.updateVideoTime(elapsed)
                if self.hold && !CGEventSource.keyState(key.binding.isModifier ? .combinedSessionState : .hidSystemState,
                                                        key: CGKeyCode(key.code)) {
                    self.finish()
                    return
                }
                if elapsed >= 180 { self.finish(explicit: false); return }
            }
        }
    }
    private func finish(explicit: Bool = true) {
        if phase == .opening { cancel(); return }
        guard phase == .recording else { return }
        phase = .saving
        job?.stop()
        bar.showProcessing()
        stopCue()
        arm(deadlines.videoSave, "Saving took too long. Please retry.")
        if explicit, mode != .review, let start = target {
            let stop = FocusedElement.captureTarget()
            requireOriginalField = ClipPaste.canWaitForField(start, atStop: stop)
            if !requireOriginalField, let stop { target = ClipPaste.confirm(start, atStop: stop) }
            if target == nil { Log.write("video: stop_target=\(FocusedElement.match(start, stop).rawValue)") }
        }
    }
    private func stopCue() {
        if cuePlaying { cuePlaying = false; cue.stop() }
    }
    private func complete(_ result: Result<URL,Error>, _ id: Int) {
        timer?.cancel()
        job = nil
        stopCue()
        switch result {
        case .failure(let error):
            if error is CancellationError { end(nil) }
            else {
                let stage = phase == .opening ? "startup" : (phase == .saving ? "save" : "capture")
                let failure = error as NSError
                let cause = (failure.userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? 0
                Log.write("video: stage=\(stage) domain=\(failure.domain) code=\(failure.code) underlying=\(cause)")
                end(Recorder.message(for: error, stage: stage))
            }
        case .success(let url):
            bar.showProcessing()
            phase = .indexing
            pending = Clip(url: url, reference: reference)
            guard useTiming else { deliver(id); return }
            let words = Task.detached(priority: .userInitiated) { await WordTiming.analyze(url) }
            let motion = Task.detached(priority: .userInitiated) { await MotionHints.analyze(url) }
            speech = words; hands = motion
            // Independent callbacks let a slow model miss the deadline without
            // losing hints from the other or delaying delivery of the video.
            processing = Task { [weak self] in
                let result = await words.value
                guard let self, self.session == id, self.phase == .indexing else { return }
                self.pending?.speech = result?.anchors ?? []
                self.pending?.transcript = result?.transcript ?? ""
                self.speech = nil
                if self.hands == nil { self.deliver(id) }
            }
            Task { [weak self] in
                let hints = await motion.value
                guard let self, self.session == id, self.phase == .indexing else { return }
                self.pending?.motion = hints
                self.hands = nil
                if self.speech == nil { self.deliver(id) }
            }
            timer = Task { [weak self, delay = deadlines.videoHints] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.deliver(id)
            }
        }
    }
    private func deliver(_ id: Int) {
        guard session == id, phase == .indexing, let clip = pending else { return }
        timer?.cancel()
        speech?.cancel(); hands?.cancel()
        latest = clip; pending = nil
        let mode = self.mode
        guard mode != .review else { end("Saved in Sona → Video prompts."); return }
        sendPrompt(clip, mode: mode, id: id)
    }
    private func sendPrompt(_ clip: Clip, mode: Delivery, id: Int, fileOnly: Bool = false) {
        guard let target else { end("Focus changed. Use Paste last video."); return }
        phase = .pasting
        let codex = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == "com.openai.codex"
        arm(deadlines.videoPaste, "Paste timed out. Check the prompt.")
        processing = Task { [weak self] in
            guard let self, self.session == id else { return }
            var check = "unavailable"
            let outcome = await self.paste.deliver(clip, mode: mode, pid: target.pid,
                                                  codex: codex, fileOnly: fileOnly) {
                guard self.session == id, AXIsProcessTrusted() else { return false }
                guard ClipPaste.modifiersClear() else { check = "modifier"; return false }
                let match = ClipPaste.match(target, FocusedElement.captureTarget(),
                                            requireField: self.requireOriginalField)
                check = match.rawValue
                return match == .same
            }
            guard self.session == id else { return }
            let failure = self.paste.failure
            Log.write("video: paste=\(outcome) reason=\(failure?.rawValue ?? "none") target=\(check)")
            switch outcome {
            case .requested: self.end(nil)
            case .saved:
                if failure == .focus { self.end("Focus changed. Use Paste last video.") }
                else { self.end("Paste failed. Use Paste last video.") }
            case .partial:
                self.end(codex ? "Check the prompt for the local path." : "Use Paste video only in Sona.")
            }
        }
    }
    /// Explicit menu recovery if the user switched windows while saving.
    private func retry(_ clip: Clip, fileOnly: Bool) {
        guard AXIsProcessTrusted(), !NSApp.isActive else { bar.showError("Click in a prompt box first."); return }
        prepare()
        FocusedElement.beginTrackingActivity(ignoringKey: { ClipPaste.own($0) })
        guard let target = FocusedElement.captureTarget(), !target.blocked else {
            FocusedElement.endTrackingActivity()
            bar.showError("Click in a prompt box first.")
            return
        }
        self.target = target
        session &+= 1
        bar.showProcessing()
        sendPrompt(clip, mode: !fileOnly && mode == .local ? .local : .attach, id: session, fileOnly: fileOnly)
        bar.refreshMenu()
    }
    private func arm(_ seconds: Double, _ reason: String) {
        let id = session
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.session == id, !Task.isCancelled else { return }
            self.end(reason)
        }
    }
    private func cancel() {
        guard phase != .idle else { return }
        end(nil)
    }
    private func end(_ message: String?) {
        session &+= 1
        timer?.cancel(); timer = nil
        speech?.cancel(); speech = nil
        hands?.cancel(); hands = nil
        processing?.cancel(); processing = nil
        paste.restore()
        if let pending { try? FileManager.default.removeItem(at: pending.url) }
        pending = nil
        target = nil
        requireOriginalField = false
        FocusedElement.endTrackingActivity()
        if let message { bar.showError(message) } else { bar.showIdle() }
        job?.cancel(); job = nil
        stopCue()
        phase = .idle
        reset()
        bar.refreshMenu()
    }
}

extension VideoPrompt {
    private func menu() -> NSMenuItem {
        let desc = key?.rawValue ?? "Off"
        let item = NSMenuItem(title: "Video prompts · \(desc)", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        item.submenu = menu
        menu.autoenablesItems = false
        func add(_ title: String, _ action: String, checked: Bool = false, enabled: Bool = true) {
            let entry = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = action
            entry.state = checked ? .on : .off
            entry.isEnabled = enabled
        }
        if busy {
            if phase == .recording { add("Finish video", "stop") }
            add("Cancel", "cancel")
            return item
        }
        if let key {
            add(hold ? "Hold \(key.rawValue) to record" : "Tap \(key.rawValue) to start and stop", "", enabled: false)
        }
        add(key == nil ? "Choose video hotkey…" : "Change video hotkey…", "chooseShortcut")
        for option in VideoKey.allCases {
            add(option.rawValue, "preset:" + option.config, checked: key == option,
                enabled: HotKeyBinding(primary()).map { !option.conflicts(with: $0) } == true)
        }
        add("Off", "off", checked: key == nil)
        add("Hold instead of tap", "hold", checked: hold, enabled: key != nil)
        menu.addItem(.separator())
        for choice in Delivery.allCases { add(choice.rawValue, choice.rawValue, checked: mode == choice) }
        add("Mark gestures and spoken cues", "timing", checked: useTiming)
        add("Personal example…", "reference")
        add("How video prompts work…", "help")
        if let latest {
            menu.addItem(.separator())
            add("Paste last video", "paste")
            add("Paste video only", "pasteFile")
            add("Watch last video", "watch")
            add("Copy last video", "file")
            add("Copy instructions", "instructions")
            add("Copy prompt with local path", "local")
            if !latest.transcript.isEmpty { add("Copy transcript", "words") }
            add("Show in Finder", "show")
            add("Delete last video…", "delete")
        }
        return item
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard let action = item.representedObject as? String else { return }
        if action == "cancel" { cancel(); return }
        if action == "stop" { finish(); return }
        guard !busy, canStart() else { return }
        if action == "chooseShortcut" { chooseShortcut(); return }
        if action.hasPrefix("preset:"), let option = VideoKey(rawValue: String(action.dropFirst(7))) {
            selectShortcut(option)
            rebind()
        } else if let choice = Delivery(rawValue: action) {
            defaults.set(choice.rawValue, forKey: "video.delivery")
        } else {
            switch action {
            case "off": defaults.set(true, forKey: "video.disabled"); rebind()
            case "hold": defaults.set(!hold, forKey: "video.hold"); rebind()
            case "timing": defaults.set(useTiming, forKey: "video.skipTiming")
            case "reference", "help", "delete": dialog(action)
            default:
                guard let latest, FileManager.default.fileExists(atPath: latest.url.path) else { refreshFiles(); return }
                let copied: Bool
                switch action {
                case "paste", "pasteFile": retry(latest, fileOnly: action == "pasteFile"); return
                case "watch": NSWorkspace.shared.open(latest.url); return
                case "show": NSWorkspace.shared.activateFileViewerSelecting([latest.url]); return
                case "file": copied = ClipPaste.copy(ClipPaste.file(latest))
                case "words": copied = ClipPaste.copy(ClipPaste.text(latest.transcript))
                default: copied = ClipPaste.copy(ClipPaste.text(latest.prompt(local: action == "local")))
                }
                if !copied { bar.showError("Couldn’t copy the video prompt.") }
            }
        }
        bar.refreshMenu()
    }

    private func dialog(_ action: String) {
        editing = true
        defer { editing = false; reset() }
        let alert = NSAlert()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 376, height: 26))
        switch action {
        case "reference":
            alert.messageText = "How should the AI read your cues?"
            alert.informativeText = "Add a short example in your own words. Sona saves it on this Mac and includes it in future video prompts. Clear it to remove it. Limit 260 characters."
            field.placeholderString = "When I spread my hands, I mean space between items."
            field.stringValue = reference
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: "Save")
        case "delete":
            alert.messageText = "Delete your last video from this Mac?"
            alert.informativeText = "Any copies shared with an app will stay there."
            alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        default:
            alert.messageText = "Speak and show what you mean"
            alert.informativeText = """
            Video starts off. Choose a separate video hotkey, click a prompt box and tap your key. Wait for the camera and chime. Tap again to finish, or press Escape to discard. The limit is three minutes.

            Sona pastes instructions and your MP4. The Codex desktop prompt also includes the local file path as a backup. Check the attachment before sending. Apps may upload files when pasted.

            Timing hints use on-device hand detection and installed speech models. The receiving AI needs audio and video support. Sona clears local clips after 24 hours while running or on next launch.
            """
            alert.addButton(withTitle: "OK")
        }
        if action != "help" { alert.addButton(withTitle: "Cancel") }
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if action == "reference" {
            defaults.set(String(field.stringValue.prefix(260)), forKey: "video.reference")
        } else if action == "delete", let latest, store.owned(latest.url) {
            do { try FileManager.default.removeItem(at: latest.url); refreshFiles() }
            catch { bar.showError("Couldn’t delete the video.") }
        }
    }
}
