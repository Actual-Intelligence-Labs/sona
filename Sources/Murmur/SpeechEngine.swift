import AVFoundation
import Foundation

/// Which speech engine the config asks for: "engine": "cohere", "parakeet" or "apple".
enum SpeechEngineSetting: String {
    case cohere, parakeet, apple

    /// Absent, misspelled or unknown values get the default for this Mac.
    init(configValue: String?, memory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
        let value = configValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = SpeechEngineSetting(rawValue: value) ?? Self.standard(memory: memory)
    }

    /// Cohere is the most accurate but keeps a 2.4 GB model on the GPU, and
    /// was timed only on an M5 Max. Macs with 32 GB or more nearly all carry
    /// the larger chips, so they get it; the rest keep Parakeet.
    static func standard(memory: UInt64) -> SpeechEngineSetting {
        memory >= 32 << 30 ? .cohere : .parakeet
    }
}

extension Config {
    var speechEngine: SpeechEngineSetting { SpeechEngineSetting(configValue: engine) }
}

/// Which engine served a session and why, as a fixed code for the log.
enum EngineServed: String {
    /// Cohere transcribed the session.
    case cohere = "cohere"
    /// Parakeet transcribed the session.
    case parakeet = "parakeet"
    /// Cohere was still downloading, checking or loading; Parakeet served.
    case parakeetCohereNotReady = "parakeet:cohere-not-ready"
    /// The config chose Apple.
    case appleConfigured = "apple:configured"
    /// The user's language is not English, so Apple serves and no model is
    /// ever downloaded or loaded.
    case appleLanguage = "apple:language"
    /// Parakeet was still downloading, checking or loading at the key press.
    case appleParakeetNotReady = "apple:parakeet-not-ready"
    /// Neither Cohere nor Parakeet was ready at the key press.
    case appleCohereNotReady = "apple:cohere-not-ready"
    /// Parakeet threw or overran at finish; Apple transcribed the same audio.
    case appleParakeetFailed = "apple:parakeet-failed"
    /// Cohere threw or overran; Apple transcribed the audio it had not finished.
    case appleCohereFailed = "apple:cohere-failed"
    /// The silence check found no speech, so nothing was transcribed.
    case silence = "none:no-speech"
}

/// The pure decisions, kept apart from the engines so the harness can test them.
enum EnginePolicy {
    enum Live: Equatable { case cohere, parakeet, apple }

    /// Both downloaded models were tested in English only, so they serve
    /// English alone. Other languages keep Apple, which follows the same
    /// locale. Windows makes the same split (Parakeet for English, else Whisper).
    static func modelsSupport(_ locale: Locale) -> Bool {
        locale.language.languageCode == .english
    }

    /// At launch: download, check and load a model only when it could serve.
    static func loadsModel(_ setting: SpeechEngineSetting, locale: Locale) -> Bool {
        setting != .apple && modelsSupport(locale)
    }

    /// At the key press: the chosen engine when it can serve the user's
    /// language and has loaded. Parakeet stands in for Cohere, then Apple.
    static func choose(_ setting: SpeechEngineSetting, languageSupported: Bool,
                       cohereReady: Bool = false, parakeetReady: Bool) -> (Live, EngineServed) {
        guard setting != .apple else { return (.apple, .appleConfigured) }
        guard languageSupported else { return (.apple, .appleLanguage) }
        if setting == .cohere {
            if cohereReady { return (.cohere, .cohere) }
            return parakeetReady ? (.parakeet, .parakeetCohereNotReady) : (.apple, .appleCohereNotReady)
        }
        return parakeetReady ? (.parakeet, .parakeet) : (.apple, .appleParakeetNotReady)
    }

    /// How long the model may take at finish before Apple gets the audio it
    /// has not finished. `cap` is for a short recording and grows 1 s per
    /// minute recorded, which still leaves Apple room inside
    /// AppState.Deadlines.transcribing: a fixed 10 s cap sent a 15-minute
    /// dictation on a busy Mac to Apple's weaker engine (2026-12-14).
    /// - Parameters:
    ///   - waitingSeconds: audio not decoded yet at key-up.
    ///   - live: the model decodes while recording, so little is waiting. It
    ///     ran 48 times faster than real time; a tenth of that still passes.
    ///     Parakeet, which hears everything at key-up, ran about 90 times faster.
    static func modelLimit(audioSeconds: Double, waitingSeconds: Double, live: Bool,
                           cap: TimeInterval) -> TimeInterval {
        min(cap + audioSeconds / 60, live ? max(4, 3 + waitingSeconds / 5) : max(3, 2 + waitingSeconds / 60))
    }
}

/// Whole-utterance speech recognition over 16 kHz mono samples.
protocol SampleRecognizer: AnyObject, Sendable {
    /// Loaded and not busy with an earlier, overrun session.
    var isReady: Bool { get }
    /// Whether long recordings are cut at quiet spots and decoded while the
    /// person still talks. False for an engine that splits long audio itself.
    var decodesWhileRecording: Bool { get }
    func transcribe(_ samples: [Float]) async throws -> String
}

extension SampleRecognizer {
    var decodesWhileRecording: Bool { false }
}

/// How long the engine slot may take after key-up (AppState.Deadlines).
struct SpeechLimits {
    /// The model's own limit for a short recording (EnginePolicy.modelLimit).
    var model: TimeInterval
    /// When AppState gives up on a recording of this many seconds.
    var session: (Double) -> TimeInterval
}

enum SpeechEngineError: Error { case timedOut, noAudioFormat }

/// Lets exactly one of several racers resume a continuation.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

/// Runs the silence check over one session's buffers as they reach Apple's
/// engine, from the audio thread. Apple takes its own format (16-bit on some
/// Macs, not always 16 kHz), so samples are read as Float and the windows
/// follow the buffer's own rate and channel count.
final class SpeechActivityMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var activity: SpeechActivity?
    private var rate = 0.0
    private var channels: AVAudioChannelCount = 0
    private var frames = 0
    /// Audio this cannot judge (an unread sample format or a format change
    /// mid-session). The check then never blocks the session.
    private var unjudged = false

    func reset() {
        lock.withLock { activity = nil; rate = 0; channels = 0; frames = 0; unjudged = false }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        let format = buffer.format
        let samples = PCMSamples.interleaved(buffer)
        lock.withLock {
            guard !unjudged, let samples else { unjudged = true; return }
            if activity == nil {
                activity = SpeechActivity(sampleRate: format.sampleRate, channels: Int(format.channelCount))
                rate = format.sampleRate
                channels = format.channelCount
            }
            guard format.sampleRate == rate, format.channelCount == channels else { unjudged = true; return }
            for sample in samples { activity!.add(sample) }
            frames += Int(buffer.frameLength)
        }
    }

    /// Whether the session held speech, and its length. Takes the result and
    /// starts over. No audio at all is no speech, as on the Parakeet path.
    func take() -> (hasSpeech: Bool, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        let result = (unjudged || activity?.hasSpeech == true, rate > 0 ? Double(frames) / rate : 0)
        activity = nil; rate = 0; channels = 0; frames = 0; unjudged = false
        return result
    }
}

/// The app's speech engine slot: the chosen model when it is ready and the
/// user's language is English, Apple otherwise, and Apple again over whatever
/// audio the model did not finish if it fails.
///
/// The models take 16 kHz mono samples, buffered while recording. Cohere
/// decodes finished pieces as the person talks (PieceDecoder); Parakeet hears
/// the whole recording after the key comes up. The silence check covers every
/// engine; no speech returns an empty result and nothing is typed. Apple
/// streams live, so its audio is measured as it is fed and a silent session is
/// cancelled instead of finished, as Windows does.
final class DictationTranscriber: Transcriber {
    static let sampleRate = 16000.0
    static let modelFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                              channels: 1, interleaved: false)!

    private let setting: SpeechEngineSetting
    /// Whether the models can serve the user's language (fixed at creation).
    private let languageSupported: Bool
    private let cohere: SampleRecognizer?
    private let parakeet: SampleRecognizer?
    private let apple: Transcriber
    private let makeApple: () -> Transcriber
    private let limits: SpeechLimits
    /// The session's samples and text while a model serves; nil under Apple.
    /// Locked: a last microphone buffer can arrive while a discard clears it.
    private var decoder: PieceDecoder? {
        get { decoderLock.withLock { lockedDecoder } }
        set { decoderLock.withLock { lockedDecoder = newValue } }
    }
    private let decoderLock = NSLock()
    private var lockedDecoder: PieceDecoder?
    /// Whether the last finished text is missing its end.
    private(set) var lastWasCutShort = false
    private let meter = SpeechActivityMeter()
    private var live: EnginePolicy.Live = .apple
    private var reason: EngineServed = .appleConfigured
    private let log: (String) -> Void
    /// Last session's engine code, for the self-test.
    private(set) var lastServed: EngineServed?

    /// - Parameter locale: the user's locale, the same one Apple's engine
    ///   follows; anything but English keeps every session on Apple.
    init(setting: SpeechEngineSetting, locale: Locale, cohere: SampleRecognizer? = nil, parakeet: SampleRecognizer?,
         makeApple: @escaping () -> Transcriber, limits: SpeechLimits,
         log: @escaping (String) -> Void = { Log.write($0) }) {
        self.setting = setting
        languageSupported = EnginePolicy.modelsSupport(locale)
        self.cohere = cohere
        self.parakeet = parakeet
        self.makeApple = makeApple
        apple = makeApple()
        self.limits = limits
        self.log = log
    }

    var requiredFormat: AVAudioFormat? {
        get async { live == .apple ? await apple.requiredFormat : Self.modelFormat }
    }

    /// Warms Apple only: Apple serves until a model has loaded, and the
    /// first key press waits for this. The models load on their own tasks.
    func prepare() async { await apple.prepare() }

    func begin() async throws {
        (live, reason) = EnginePolicy.choose(setting, languageSupported: languageSupported,
                                             cohereReady: cohere?.isReady == true,
                                             parakeetReady: parakeet?.isReady == true)
        lastWasCutShort = false
        decoder?.stop()
        decoder = (live == .cohere ? cohere : live == .parakeet ? parakeet : nil).map(PieceDecoder.init)
        if decoder == nil {
            meter.reset()
            try await apple.begin()
        }
    }

    func feed(_ pcm: AVAudioPCMBuffer) {
        if let decoder {
            decoder.append(pcm)
        } else {
            meter.append(pcm)
            apple.feed(pcm)
        }
    }

    func finish() async throws -> String {
        let clock = ContinuousClock()
        let start = clock.now
        func done(_ served: EngineServed, _ text: String, audio: Double?) -> String {
            lastServed = served
            let seconds = audio.map { String(format: " audio_s=%.1f", $0) } ?? ""
            log("engine: served=\(served.rawValue)\(seconds) finish_ms=\(Self.ms(clock.now - start)) chars=\(text.count)")
            return text
        }
        guard let decoder else {
            // Apple may type a stray word over room noise; no speech skips it.
            let heard = meter.take()
            guard heard.hasSpeech else {
                await apple.cancel()
                return done(.silence, "", audio: heard.seconds)
            }
            let text = try await apple.finish()
            return done(reason, text, audio: nil)
        }
        self.decoder = nil
        let samples = decoder.all
        let seconds = Double(samples.count) / Self.sampleRate
        guard SpeechActivity.detect(samples, sampleRate: Self.sampleRate) else {
            decoder.stop()
            return done(.silence, "", audio: seconds)
        }
        do {
            let limit = EnginePolicy.modelLimit(audioSeconds: seconds, waitingSeconds: decoder.waitingSeconds,
                                                live: live == .cohere, cap: limits.model)
            return done(reason, try await Self.bounded(limit) { try await decoder.finish() }, audio: seconds)
        } catch {
            let failed: EngineServed = live == .cohere ? .appleCohereFailed : .appleParakeetFailed
            let (kept, rest) = decoder.salvage()
            // The error's type only: never its text, which could quote audio.
            log("engine: \(live == .cohere ? "cohere" : "parakeet") failed (\(type(of: error))); " +
                String(format: "Apple transcribes the last %.1f s", Double(rest.count) / Self.sampleRate))
            // Nothing but room noise left: what the model finished is everything.
            if !kept.isEmpty, !SpeechActivity.detect(rest, sampleRate: Self.sampleRate) {
                return done(failed, kept, audio: seconds)
            }
            let backup = makeApple()
            guard !kept.isEmpty else { return done(failed, try await Self.replay(rest, into: backup), audio: seconds) }
            do {
                // Ends before AppState gives up, so a stalled Apple cannot
                // take the finished text down with it.
                let left = limits.session(seconds) - Double(Self.ms(clock.now - start)) / 1000 - 1.5
                let text = try await Self.bounded(max(1, left)) { try await Self.replay(rest, into: backup) }
                return done(failed, PieceDecoder.join([kept, text]), audio: seconds)
            } catch {
                // Minutes of finished text are worth more than an error.
                log("engine: Apple failed too (\(type(of: error))); the finished part is kept")
                lastWasCutShort = true
                return done(failed, kept, audio: seconds)
            }
        }
    }

    func cancel() async {
        decoder?.stop()
        decoder = nil
        meter.reset()
        if live == .apple { await apple.cancel() }
    }

    /// Runs `work`, or throws timedOut after `seconds`, whichever is first.
    /// Not a task group: a group waits for every child, and a Core ML call
    /// that ignores cancellation would hold it past the limit. The overrun
    /// work keeps running detached; a recognizer stays busy (not ready) until
    /// it really returns, so the next session uses Apple instead of queueing.
    static func bounded<T: Sendable>(_ seconds: TimeInterval,
                                     _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let once = ResumeOnce()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let worker = Task {
                do {
                    let value = try await work()
                    if once.claim() { continuation.resume(returning: value) }
                } catch {
                    if once.claim() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                if once.claim() {
                    worker.cancel()
                    continuation.resume(throwing: SpeechEngineError.timedOut)
                }
            }
        }
    }

    /// Feeds recorded samples to a fresh Apple engine as fast as it takes them.
    static func replay(_ samples: [Float], into transcriber: Transcriber) async throws -> String {
        try await transcriber.begin()
        guard let format = await transcriber.requiredFormat else {
            await transcriber.cancel()
            throw SpeechEngineError.noAudioFormat
        }
        do {
            for chunk in try convert(samples, to: format) { transcriber.feed(chunk) }
        } catch {
            await transcriber.cancel()
            throw error
        }
        return try await transcriber.finish()
    }

    /// 16 kHz mono Float32 samples to buffers in `format`, 0.5 s at a time.
    /// AVAudioConverter can raise Objective-C exceptions.
    static func convert(_ samples: [Float], to format: AVAudioFormat) throws -> [AVAudioPCMBuffer] {
        let chunkFrames = Int(sampleRate / 2)
        var input: [AVAudioPCMBuffer] = []
        var index = 0
        while index < samples.count {
            let count = min(chunkFrames, samples.count - index)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: modelFormat, frameCapacity: AVAudioFrameCount(count)) else { break }
            pcm.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { source in
                pcm.floatChannelData![0].update(from: source.baseAddress! + index, count: count)
            }
            input.append(pcm)
            index += count
        }
        if format == modelFormat { return input }
        return try catchingFrameworkException {
            guard let converter = AVAudioConverter(from: modelFormat, to: format) else {
                throw SpeechEngineError.noAudioFormat
            }
            var output: [AVAudioPCMBuffer] = []
            var pending = input[...]
            var ended = false
            let ratio = format.sampleRate / sampleRate
            while true {
                let capacity = AVAudioFrameCount(Double(chunkFrames) * ratio) + 1024
                guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { break }
                var error: NSError?
                let status = converter.convert(to: out, error: &error) { _, inputStatus in
                    if let next = pending.first {
                        pending = pending.dropFirst()
                        inputStatus.pointee = .haveData
                        return next
                    }
                    ended = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if let error { throw error }
                if out.frameLength > 0 { output.append(out) }
                if status == .endOfStream || status == .error || (ended && out.frameLength == 0) { break }
            }
            return output
        }
    }

    private static func ms(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }
}
