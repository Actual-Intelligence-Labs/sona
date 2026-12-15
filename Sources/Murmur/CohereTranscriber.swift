import AppKit
import CTranscribe

/// Cohere Transcribe 2.0 through transcribe.cpp, the engine library of the
/// Handy dictation app (MIT, pinned in Package.swift).
///
/// The only file that imports CTranscribe, so the standalone test harness can
/// compile everything else. The model is the pinned copy ModelStore downloads
/// and checks. It loads once, on a task at launch, and stays loaded.
/// Transcript text never enters the log; only counts and timings do.
final class CohereRecognizer: SampleRecognizer, @unchecked Sendable {
    enum Failure: Error { case notLoaded, engine(Int) }

    /// Which calls must stop. Set from any thread, polled by the engine
    /// between steps on its own thread.
    private final class Stops: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0
        private var running: Int?
        private var stopped: Set<Int> = []
        private var quitting = false

        func newCall() -> Int { lock.withLock { last += 1; return last } }
        /// False when the call was stopped while it waited its turn.
        func start(_ call: Int) -> Bool {
            lock.withLock {
                guard !quitting, !stopped.contains(call) else { return false }
                running = call
                return true
            }
        }
        func end(_ call: Int) { lock.withLock { running = nil; _ = stopped.remove(call) } }
        /// A call still running ahead of this one belongs to a discarded
        /// dictation, so it stops too instead of holding up the next one.
        func stop(_ call: Int) {
            lock.withLock {
                stopped.insert(call)
                if let running, running < call { stopped.insert(running) }
            }
        }
        func forget(_ call: Int) { lock.withLock { if running != call { stopped.remove(call) } } }
        func quit() { lock.withLock { quitting = true } }
        var isQuitting: Bool { lock.withLock { quitting } }
        var stopsRunning: Bool { lock.withLock { quitting || running.map(stopped.contains) == true } }
        var isStopping: Bool { lock.withLock { quitting || !stopped.isEmpty } }
    }

    private let lock = NSLock()
    /// A transcribe.cpp session is single-threaded, so every call runs here.
    private let queue = DispatchQueue(label: "sona.cohere", qos: .userInitiated)
    private var session: OpaquePointer?
    private let stops = Stops()
    private var loadTask: Task<Void, Never>?

    /// Loaded, and not still stopping a call that overran. A piece being
    /// decoded does not count as busy: calls queue, and a piece takes well
    /// under a second.
    var isReady: Bool { lock.withLock { session != nil } && !stops.isStopping }

    var decodesWhileRecording: Bool { true }

    /// Download if needed, check, load and warm the model, all in this process.
    func startLoading(store: ModelStore) {
        lock.lock(); defer { lock.unlock() }
        guard loadTask == nil else { return }
        loadTask = Task.detached(priority: .utility) { [weak self] in await self?.load(store) }
    }

    func waitUntilLoaded() async { await loadTask?.value }

    private func load(_ store: ModelStore) async {
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let outcome = try await store.ensure()
            let checked = clock.now
            Log.write("cohere: model ready (cheap_check=\(outcome.cheap) downloaded=\(outcome.downloaded) " +
                      "verified=\(outcome.verified)) in \(Self.ms(checked - start)) ms")
            let path = try store.fileURL(store.manifest.files[0]).path
            Self.shutDownAtQuit(self)
            try await onQueue { [self] in
                guard !stops.isQuitting else { throw CancellationError() }
                // Engine messages stay out of Sona's log and off stderr.
                transcribe_log_set(nil, nil)
                var opened: OpaquePointer?
                let status = transcribe_open(path, nil, nil, &opened)
                guard status == TRANSCRIBE_OK, let opened else { throw Failure.engine(Int(status.rawValue)) }
                transcribe_set_abort_callback(opened, { flag in
                    Unmanaged<Stops>.fromOpaque(flag!).takeUnretainedValue().stopsRunning
                }, Unmanaged.passUnretained(stops).toOpaque())
                // One pass over a second of silence builds the GPU code now,
                // so the first real dictation is not the slow one. A quit
                // stops it; the model must be freed then too.
                do {
                    _ = try Self.run(opened, [Float](repeating: 0, count: 16000))
                } catch {
                    transcribe_session_free(opened)
                    throw error
                }
                lock.withLock { session = opened }
                // Last, so it runs before the engine's own exit handlers.
                atexit { CohereRecognizer.loaded?.shutDown() }
            }
            Log.write("cohere: loaded in \(Self.ms(clock.now - checked)) ms")
        } catch {
            Log.write("cohere: not available (\(type(of: error))); the backup engine serves")
        }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        let call = stops.newCall()
        // A cancel can land after the engine returned but before this call
        // did, and would leave the engine looking busy.
        defer { stops.forget(call) }
        return try await withTaskCancellationHandler {
            try await onQueue { [self] in
                guard stops.start(call) else { throw CancellationError() }
                defer { stops.end(call) }
                guard let session = lock.withLock({ session }) else { throw Failure.notLoaded }
                return try Self.run(session, samples)
            }
        } onCancel: { stops.stop(call) }
    }

    /// Stops the engine and frees the model, waiting for a load or a piece in hand.
    func shutDown() {
        stops.quit()
        queue.sync {
            transcribe_session_free(lock.withLock { () -> OpaquePointer? in
                defer { session = nil }
                return session
            })
        }
    }

    /// The engine aborts the process if it exits with a model still on the GPU
    /// (transcribe.cpp 0.6.0), and crashes if it is still working while exit
    /// tears its globals down. Either would show as a crash on quit. So the
    /// app frees it when told to quit, before exit begins; the exit handler
    /// covers the command line, where nothing is running by then.
    private static var loaded: CohereRecognizer?
    private static func shutDownAtQuit(_ recognizer: CohereRecognizer) {
        loaded = recognizer
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            recognizer.shutDown()
        }
    }

    private static func run(_ session: OpaquePointer, _ samples: [Float]) throws -> String {
        guard !samples.isEmpty else { return "" }
        // Also clears non-finite samples, which the engine refuses.
        let clean = NoiseFloor.under(samples)
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        let status = "en".withCString { english in
            params.language = english
            return transcribe_run(session, clean, Int32(clean.count), &params)
        }
        guard status == TRANSCRIBE_OK else { throw Failure.engine(Int(status.rawValue)) }
        return String(cString: transcribe_full_text(session)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }
}
