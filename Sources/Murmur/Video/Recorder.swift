import Foundation
import AVFoundation
import os

private struct ClipError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
final class Recorder {
    /// Load AVFoundation's device catalogue off the shortcut path. Do not
    /// open inputs, create a live session, or keep a stale device selection.
    static func prewarm() {
        DispatchQueue.global(qos: .utility).async {
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
            try? guardedFramework {
                _ = camera()
                _ = AVCaptureDevice.default(for: .audio)
            }
        }
    }

    fileprivate nonisolated static func camera() -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified)
            ?? AVCaptureDevice.default(for: .video)
    }

    // The Mac rebuilds its recording graph whenever a preview connection
    // is added or removed. Build it once before starting, then only change
    // its position in the view hierarchy. Keep it alive through stopRunning.
    private let session: AVCaptureSession
    let preview: AVCaptureVideoPreviewLayer?

    init() {
        let session = AVCaptureSession()
        self.session = session
        preview = try? guardedFramework { AVCaptureVideoPreviewLayer(session: session) }
    }

    private var capture: ClipCapture?
    private var stopping = false
    private var cancelled = false

    func start(to url: URL, ready: @escaping () -> Void, completion: @escaping (Result<URL, Error>) -> Void) {
        guard capture == nil, !stopping else {
            completion(.failure(ClipError("This recorder has already been used.")))
            return
        }
        let job = ClipCapture(destination: url, session: session, ready: { [weak self] in
            if self?.stopping == false { ready() }
        }, completion: { [weak self, preview] result in
            defer { withExtendedLifetime(preview) {} }
            // Cancellation can race an already queued main-thread delivery.
            if self?.cancelled != false {
                if case .success(let clip) = result { try? FileManager.default.removeItem(at: clip) }
                completion(.failure(CancellationError()))
            } else {
                self?.stopping = true
                self?.capture = nil
                completion(result)
            }
        })
        capture = job
        job.start()
    }

    func stop() {
        stopping = true
        capture?.stop()
    }

    func cancel() {
        cancelled = true
        stopping = true
        capture?.cancel()
        capture = nil
    }

    deinit { capture?.cancel() }

    // Return an actionable description without exposing any recording paths,
    // device identifiers, framework userInfo or user content in our log.
    nonisolated static func message(for error: Error, stage: String) -> String {
        if let known = error as? ClipError, let detail = known.errorDescription { return detail }
        let ns = error as NSError
        if ns.domain == AVFoundationErrorDomain {
            switch ns.code {
            case AVError.sessionConfigurationChanged.rawValue: return "Camera session changed. Try again."
            case AVError.diskFull.rawValue: return "Free some disk space and try again."
            case AVError.deviceInUseByAnotherApplication.rawValue: return "Another app is using the device."
            case AVError.encoderNotFound.rawValue, AVError.encoderTemporarilyUnavailable.rawValue:
                return "Video encoder unavailable. Retry."
            default: break
            }
        }
        return "Video \(stage) failed (\(ns.code))."
    }

    // Validate both streams before publishing the MP4. The source belongs to the caller.
    nonisolated static func prepareForPaste(movie: URL, destination: URL) async throws {
        try Task.checkCancellation()
        guard movie.isFileURL, destination.isFileURL, !FileManager.default.fileExists(atPath: destination.path) else {
            throw ClipError("A new local file is required for this recording.")
        }
        let asset = AVURLAsset(url: movie)
        let suitable = try await checkStreams(asset)
        let preset = suitable ? AVAssetExportPresetPassthrough : AVAssetExportPreset1280x720
        guard let export = AVAssetExportSession(asset: asset, presetName: preset),
              export.supportedFileTypes.contains(.mp4) else {
            throw ClipError("This recording cannot be saved as an MP4.")
        }
        export.metadata = []
        export.shouldOptimizeForNetworkUse = true
        let temp = destination.deletingPathExtension().appendingPathExtension("partial.mp4")
        guard !FileManager.default.fileExists(atPath: temp.path) else {
            throw ClipError("There is already a recording in progress at this location.")
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        try Task.checkCancellation()
        try await export.export(to: temp, as: .mp4)
        try await publish(temp: temp, destination: destination, byteLimit: 100_000_000)
    }

    nonisolated static func publish(temp: URL, destination: URL, byteLimit: Int) async throws {
        try Task.checkCancellation()
        let bytes = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes > 0, bytes <= byteLimit else {
            throw ClipError("The recording is empty or too large.")
        }
        guard try await checkStreams(AVURLAsset(url: temp)) else {
            throw ClipError("Couldn’t prepare H.264 video with AAC audio.")
        }
        try Task.checkCancellation()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    // Return false for playable sources that need transcoding instead of a remux.
    private nonisolated static func checkStreams(_ asset: AVAsset) async throws -> Bool {
        let (playable, duration) = try await asset.load(.isPlayable, .duration)
        guard playable, duration.seconds > 0, duration.seconds <= 180.1 else {
            throw ClipError("The clip must be playable and up to three minutes long.")
        }
        var compatible = true
        for (type, codec) in [(AVMediaType.video, kCMVideoCodecType_H264), (.audio, kAudioFormatMPEG4AAC)] {
            guard let track = try await asset.loadTracks(withMediaType: type).first else {
                throw ClipError("The clip needs both a camera and a microphone track.")
            }
            let (enabled, usable, range, formats) = try await track.load(.isEnabled, .isPlayable, .timeRange, .formatDescriptions)
            guard enabled, usable, range.duration.seconds > 0,
                  range.duration.seconds >= duration.seconds - 0.5, !formats.isEmpty else {
                throw ClipError("The camera or microphone track is incomplete.")
            }
            if formats.contains(where: { CMFormatDescriptionGetMediaSubType($0) != codec }) {
                compatible = false
            }
        }
        return compatible
    }
}

// The same ceiling governs sample timestamps and the independent watchdog.
private let captureLimitSeconds: Double = 180
private let captureLimitBytes = 90_000_000

/// Both AVCapture data delegates run on this one serial queue. The separate
/// session queue can block on hardware startup without discarding early media.
final class ClipWriter: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                        AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum Event { case ready, limit, failed(Error) }
    let samples = DispatchQueue(label: "SonaVideo.samples", qos: .userInitiated)
    let file: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let event: (Event) -> Void
    private var pendingAudio: [CMSampleBuffer] = []
    private var origin: CMTime?
    private var lastVideo: CMTime?
    private var lastAudio: CMTime?
    private var nextSizeCheck = 1.0
    private var ready = false
    private var accepting = true
    private var reachedDuration = false

    init(file: URL, event: @escaping (Event) -> Void) throws {
        self.file = file
        self.event = event
        guard !FileManager.default.fileExists(atPath: file.path) else {
            throw ClipError("A clip is already being recorded at this location.")
        }
        writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 1280, AVVideoHeightKey: 720,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 3_200_000,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalKey: 60
            ]
        ]
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000
        ]
        video = try guardedFramework { AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings) }
        audio = try guardedFramework { AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings) }
        super.init()
        for input in [video, audio] {
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw ClipError("Can’t encode this recording.") }
            try guardedFramework { writer.add(input) }
        }
        do {
            guard try guardedFramework({ writer.startWriting() }) else {
                throw writer.error ?? ClipError("Can’t create a video file.")
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        receive(sampleBuffer, isVideo: output is AVCaptureVideoDataOutput)
    }

    func receive(_ buffer: CMSampleBuffer, isVideo: Bool) {
        guard accepting, buffer.isValid, buffer.dataReadiness == .ready, buffer.numSamples > 0 else { return }
        let pts = buffer.presentationTimeStamp
        guard pts.isNumeric else { return }
        do {
            guard writer.status == .writing else { throw writer.error ?? ClipError("Video encoding stopped.") }
            if !isVideo {
                // Retain only a short runway while the camera wakes. Use the
                // synchronized capture clock, never the order of callback arrival.
                pendingAudio.append(buffer)
                if origin == nil {
                    while let first = pendingAudio.first,
                          pendingAudio.count > 16 || (pts - first.presentationTimeStamp).seconds > 0.20 {
                        pendingAudio.removeFirst()
                    }
                    return
                }
            }
            if origin == nil {
                guard let first = pendingAudio.first, let last = pendingAudio.last,
                      video.isReadyForMoreMediaData,
                      (first.presentationTimeStamp - pts).seconds <= 0.20,
                      (pts - last.presentationTimeStamp).seconds <= 0.20 else { return }
                let start = max(pts - CMTime(value: 1, timescale: 10), min(pts, first.presentationTimeStamp))
                // An earlier buffer may cross the start boundary. AVAssetWriter
                // trims it to the selected session range without changing pitch.
                pendingAudio.removeAll { ($0.presentationTimeStamp + $0.duration) <= start }
                try guardedFramework { writer.startSession(atSourceTime: start) }
                origin = start
            }
            guard let origin else { return }
            let elapsed = (pts - origin).seconds
            if elapsed >= captureLimitSeconds {
                reachedDuration = true
                accepting = false
                event(.limit)
                return
            }
            if isVideo, (lastVideo == nil || pts > lastVideo!), video.isReadyForMoreMediaData {
                try append(buffer, to: video)
                lastVideo = pts
            }
            try drainAudio()
            if !ready, lastVideo != nil, lastAudio != nil {
                ready = true
                event(.ready)
            }
            if elapsed >= nextSizeCheck {
                nextSizeCheck = elapsed + 0.5
                // Leave room for the last encoded buffers and the MP4 index.
                let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                if bytes >= captureLimitBytes - 2_000_000 {
                    accepting = false
                    event(.limit)
                }
            }
        } catch {
            accepting = false
            event(.failed(error))
        }
    }

    private func append(_ sample: CMSampleBuffer, to input: AVAssetWriterInput) throws {
        guard try guardedFramework({ input.append(sample) }) else {
            throw writer.error ?? ClipError("Couldn’t write the microphone or camera track.")
        }
    }

    // Drop individual late video frames under pressure. Never silently discard
    // speech after the start cue or allow unbounded audio to accumulate.
    private func drainAudio() throws {
        while let next = pendingAudio.first, audio.isReadyForMoreMediaData {
            if lastAudio == nil || next.presentationTimeStamp > lastAudio! {
                try append(next, to: audio)
                lastAudio = next.presentationTimeStamp
            }
            pendingAudio.removeFirst()
        }
        if pendingAudio.count > 32 { throw ClipError("Microphone encoding fell behind.") }
    }

    func finish(_ done: @escaping (Result<Void, Error>) -> Void) {
        samples.async { [self] in
            accepting = false
            do {
                guard ready, let origin, writer.status == .writing else {
                    throw writer.error ?? ClipError("Both camera and microphone are required.")
                }
                try drainAudio()
                guard pendingAudio.isEmpty else { throw ClipError("Couldn’t finish the microphone track.") }
                if reachedDuration {
                    let end = origin + CMTime(seconds: captureLimitSeconds, preferredTimescale: 600)
                    try guardedFramework { writer.endSession(atSourceTime: end) }
                }
                try guardedFramework { video.markAsFinished() }
                try guardedFramework { audio.markAsFinished() }
                try guardedFramework {
                    writer.finishWriting { [self] in
                        if writer.status == .completed { done(.success(())) }
                        else { done(.failure(writer.error ?? ClipError("Couldn’t finish the video."))) }
                    }
                }
            } catch {
                done(.failure(error))
            }
        }
    }

    // The control queue never races a cancel against an in-progress append.
    func discard() {
        samples.sync {
            accepting = false
            pendingAudio.removeAll()
            if writer.status == .writing { try? guardedFramework { writer.cancelWriting() } }
            try? FileManager.default.removeItem(at: file)
        }
    }
}

private final class ClipCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "SonaVideo.capture", qos: .userInitiated)
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let destination: URL
    private let ready: @MainActor () -> Void
    private let completion: @MainActor (Result<URL, Error>) -> Void
    private var session: AVCaptureSession?
    private var writer: ClipWriter?
    private var observers: [NSObjectProtocol] = []
    private var validation: Task<Void, Never>?
    private enum Phase { case starting, recording, stopping, finished }
    private var phase = Phase.starting

    init(destination: URL, session: AVCaptureSession, ready: @escaping @MainActor () -> Void,
         completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        self.session = session
        self.destination = destination
        self.ready = ready
        self.completion = completion
    }

    func start() {
        queue.async { [self] in
            do { try configureAndStart() }
            catch { finish(.failure(error)) }
        }
    }

    private func configureAndStart() throws {
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        guard destination.isFileURL, destination.pathExtension == "mp4",
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw ClipError("A new local file is required for this recording.")
        }
        let dir = destination.deletingLastPathComponent()
        if let space = try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           space < 120_000_000 { throw ClipError("Free some disk space and try again.") }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw ClipError("Allow camera and microphone access in System Settings.")
        }
        guard let camera = Recorder.camera() else { throw ClipError("No camera is available.") }
        guard let mic = AVCaptureDevice.default(for: .audio) else { throw ClipError("No microphone is available.") }
        guard let session else { throw CancellationError() }
        let file = destination.deletingPathExtension().appendingPathExtension("partial.mp4")
        let writer = try ClipWriter(file: file) { [weak self] event in
            guard let self else { return }
            self.queue.async { self.receive(event) }
        }
        self.writer = writer
        let video = AVCaptureVideoDataOutput()
        let audio = AVCaptureAudioDataOutput()
        try guardedFramework { session.beginConfiguration() }
        do {
            for device in [camera, mic] {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw ClipError("Can’t use \(device.localizedName).") }
                try guardedFramework { session.addInput(input) }
                observe(AVCaptureDevice.wasDisconnectedNotification, object: device)
            }
            guard session.canSetSessionPreset(.hd1280x720) else { throw ClipError("This camera doesn’t support 720p.") }
            try guardedFramework { session.sessionPreset = .hd1280x720 }
            video.alwaysDiscardsLateVideoFrames = true
            for output in [video as AVCaptureOutput, audio] {
                guard session.canAddOutput(output) else { throw ClipError("Can’t connect both recording tracks.") }
                try guardedFramework { session.addOutput(output) }
            }
            if let format = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                             kCVPixelFormatType_32BGRA].first(where: video.availableVideoPixelFormatTypes.contains) {
                try guardedFramework { video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format] }
            }
            guard let connection = video.connection(with: .video), audio.connection(with: .audio) != nil else {
                throw ClipError("Both camera and microphone are required.")
            }
            if connection.isVideoMirroringSupported {
                try guardedFramework { connection.automaticallyAdjustsVideoMirroring = false }
                try guardedFramework { connection.isVideoMirrored = false }
            }
            try guardedFramework { video.setSampleBufferDelegate(writer, queue: writer.samples) }
            try guardedFramework { audio.setSampleBufferDelegate(writer, queue: writer.samples) }
        } catch {
            try? guardedFramework { session.commitConfiguration() }
            throw error
        }
        try guardedFramework { session.commitConfiguration() }
        for event in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                      AVCaptureSession.didStopRunningNotification] {
            observe(event, object: session)
        }
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        try guardedFramework { session.startRunning() }
        guard session.isRunning else { throw ClipError("The camera or microphone didn’t start.") }
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        queue.asyncAfter(deadline: .now() + captureLimitSeconds) { [weak self] in self?.stopOnQueue() }
    }

    private func observe(_ name: Notification.Name, object: AnyObject) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                if self.session != nil { self.finish(.failure(ClipError("Recording was interrupted. Please try again."))) }
            }
        })
    }

    private func receive(_ event: ClipWriter.Event) {
        guard phase == .starting || phase == .recording, !cancelled.withLock({ $0 }) else { return }
        switch event {
        case .ready:
            guard phase == .starting else { return }
            phase = .recording
            DispatchQueue.main.async { [ready] in ready() }
        case .limit: stopOnQueue()
        case .failed(let error): finish(.failure(error))
        }
    }

    func stop() { queue.async { [self] in stopOnQueue() } }

    private func stopOnQueue() {
        if phase == .starting { finish(.failure(CancellationError())); return }
        guard phase == .recording, let writer else { return }
        phase = .stopping
        releaseDevices()
        writer.finish { [self] result in
            queue.async {
                guard self.phase == .stopping else { return }
                switch result {
                case .failure(let error): self.finish(.failure(error))
                case .success: self.publish(writer.file)
                }
            }
        }
    }

    private func publish(_ file: URL) {
        validation = Task.detached(priority: .userInitiated) { [self] in
            let result: Result<URL, Error>
            do {
                try await Recorder.publish(temp: file, destination: destination, byteLimit: captureLimitBytes)
                result = .success(destination)
            } catch {
                result = .failure(error)
            }
            queue.async { self.finish(result) }
        }
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        queue.async { [self] in
            if let validation { validation.cancel() }
            else { finish(.failure(CancellationError())) }
        }
    }

    private func releaseDevices() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        guard let session else { return }
        for case let output as AVCaptureVideoDataOutput in session.outputs {
            try? guardedFramework { output.setSampleBufferDelegate(nil, queue: nil) }
        }
        for case let output as AVCaptureAudioDataOutput in session.outputs {
            try? guardedFramework { output.setSampleBufferDelegate(nil, queue: nil) }
        }
        try? guardedFramework { session.stopRunning() }
        for output in session.outputs { try? guardedFramework { session.removeOutput(output) } }
        for input in session.inputs { try? guardedFramework { session.removeInput(input) } }
        self.session = nil
    }

    private func finish(_ result: Result<URL, Error>) {
        guard phase != .finished else { return }
        phase = .finished
        releaseDevices()
        validation = nil
        writer?.discard()
        writer = nil
        DispatchQueue.main.async { [completion] in completion(result) }
    }
}
