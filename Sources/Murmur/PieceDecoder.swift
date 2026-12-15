import AVFoundation
import Foundation

/// Where to cut a recording that is still going.
///
/// Handy cuts long audio at pauses and decodes the pieces while the person
/// talks, so little is left at key-up. Sona does the same with the quietest
/// spot instead of a speech detector. Measured 2026-12-14 on a 16-minute
/// dictation and 25 minutes of real readers: pieces of 10 to 20 s lost no
/// words and scored as well as any other length.
enum PieceCut {
    static let rate = 16000
    static let earliest = 10 * rate
    static let latest = 20 * rate
    /// Audio that must follow the latest cut, so the last piece is never a scrap.
    static let tail = 2 * rate
    /// The shortest piece worth trying again in halves.
    static let splittable = 4 * rate
    private static let step = rate / 50            // 20 ms
    private static let window = 20                 // 0.4 s of steps

    /// Enough audio waits for a cut to be made.
    static func isDue(_ waiting: Int) -> Bool { waiting >= latest + tail }

    /// The middle of the quietest 0.4 s between `earliest` and `latest`,
    /// counted from the start of `samples`.
    static func quietest(_ samples: ArraySlice<Float>, from earliest: Int = earliest, to latest: Int = latest) -> Int {
        var energy: [Float] = []
        var at = samples.startIndex + earliest
        while at + step <= samples.startIndex + latest {
            var sum: Float = 0
            for i in at..<(at + step) where samples[i].isFinite { sum += samples[i] * samples[i] }
            energy.append(sum)
            at += step
        }
        var running = energy[0..<window].reduce(0, +)
        var best = running, bestStep = 0
        for i in window..<energy.count {
            running += energy[i] - energy[i - window]
            if running < best { best = running; bestStep = i - window + 1 }
        }
        return earliest + (bestStep + window / 2) * step
    }
}

/// Faint noise under every piece Cohere hears.
///
/// A mic muted at the hardware or by its driver delivers exact zeros. Over
/// those Cohere writes sentences nobody said, and a click among them makes it
/// repeat itself until it runs out of room. Measured 2026-12-15 on the Mac and
/// Windows models: with no noise, 16 of 96 clips of clicks, key taps, hum and
/// offsets over zeros came back with words on the Mac; with this, none of 318
/// did on either. It is about the last bit of a 16-bit recording, and fixed,
/// so a recording always gives the same text.
enum NoiseFloor {
    static let peak: Float = 6e-5

    /// The samples with the noise added; a non-finite one counts as zero.
    static func under(_ samples: [Float]) -> [Float] {
        var state: UInt32 = 1
        return samples.map {
            state = state &* 1_664_525 &+ 1_013_904_223
            return ($0.isFinite ? $0 : 0) + Float(Int32(bitPattern: state)) * (peak / 2_147_483_648)
        }
    }
}

/// One recording's samples and the text decoded from them so far.
///
/// With a recognizer that decodes while recording, each finished piece is
/// decoded in order on its own task; `finish` waits for those and decodes the
/// rest. The samples are all kept, so a backup engine can pick up exactly
/// where this one stopped.
final class PieceDecoder: @unchecked Sendable {
    private let recognizer: SampleRecognizer
    private let lock = NSLock()
    private var samples: [Float] = []
    private var texts: [String] = []
    /// Everything before this sample is in `texts`.
    private var decoded = 0
    private var work: Task<Void, Never>?
    private var stopped = false
    private var failure: Error?

    init(_ recognizer: SampleRecognizer) { self.recognizer = recognizer }

    /// Mono Float32 buffers only (AudioCapture converts to requiredFormat).
    /// Called from the audio thread: it stores the samples and at most starts a task.
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        lock.withLock {
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            guard recognizer.decodesWhileRecording, !stopped, work == nil, failure == nil,
                  PieceCut.isDue(samples.count - decoded) else { return }
            work = Task.detached(priority: .userInitiated) { [self] in await decodeDuePieces() }
        }
    }

    private func decodeDuePieces() async {
        while let (piece, end) = nextPiece() {
            do {
                let text = try await decode(piece)
                lock.withLock { texts.append(text); decoded = end }
            } catch {
                lock.withLock { failure = error; work = nil }
                return
            }
        }
    }

    /// One piece, or its two halves if the model refuses it. The model can
    /// loop on one stretch of audio until its output limit; that must not send
    /// the rest of a long dictation to the weaker backup.
    private func decode(_ piece: [Float]) async throws -> String {
        do {
            return try await recognizer.transcribe(piece)
        } catch where recognizer.decodesWhileRecording && !Task.isCancelled && piece.count >= PieceCut.splittable {
            let cut = PieceCut.quietest(piece[...], from: piece.count / 4, to: piece.count * 3 / 4)
            let first = try await recognizer.transcribe(Array(piece[..<cut]))
            return Self.join([first, try await recognizer.transcribe(Array(piece[cut...]))])
        }
    }

    /// The next piece to decode live, or nil (and no longer working) when none is due.
    private func nextPiece() -> ([Float], Int)? {
        lock.withLock {
            guard !stopped, !Task.isCancelled, PieceCut.isDue(samples.count - decoded) else { work = nil; return nil }
            let end = decoded + PieceCut.quietest(samples[decoded...])
            return (Array(samples[decoded..<end]), end)
        }
    }

    /// The whole recording, for the silence check.
    var all: [Float] { lock.withLock { samples } }

    /// Seconds not decoded yet.
    var waitingSeconds: Double { lock.withLock { Double(samples.count - decoded) / Double(PieceCut.rate) } }

    /// Decodes what is left and returns the whole text. Throws when the
    /// recognizer fails; `salvage` then has what it did finish.
    func finish() async throws -> String {
        // Pieces already due keep their own cuts; the last one takes the rest.
        await withTaskCancellationHandler {
            await lock.withLock { work }?.value
        } onCancel: { lock.withLock { work }?.cancel() }
        if let failure = lock.withLock({ failure }) { throw failure }
        try Task.checkCancellation()
        let (rest, end) = lock.withLock { (Array(samples[decoded...]), samples.count) }
        if !rest.isEmpty {
            let text = try await decode(rest)
            lock.withLock { texts.append(text); decoded = end }
        }
        return Self.join(lock.withLock { texts })
    }

    /// The text decoded so far and the samples after it.
    func salvage() -> (text: String, rest: [Float]) {
        lock.withLock { stopped = true; return (Self.join(texts), Array(samples[decoded...])) }
    }

    /// Drops the session. A piece already being decoded finishes unheard.
    func stop() { lock.withLock { stopped = true; samples = [] ; decoded = 0 } }

    static func join(_ texts: [String]) -> String {
        texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
