import AVFoundation
import Vision

/// Local frame selection only. The original recording carries the meaning.
enum MotionHints {
    typealias Hand = [VNHumanHandPoseObservation.JointName: CGPoint]
    struct Sample {
        let time: Double
        let hands: [Hand]
    }

    static func analyze(_ url: URL) async -> [Double] {
        guard url.isFileURL, !Task.isCancelled else { return [] }
        let deadline = ContinuousClock.now + .milliseconds(1650)
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds,
              duration.isFinite, duration > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let tolerance = CMTime(value: 1, timescale: 15)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        defer { generator.cancelAllCGImageGeneration() }

        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let count = Int(min(48, ceil(duration * 4)))
        var samples = [Sample]()
        // Cover the clip once before filling gaps so a slow scan still sees the end.
        for phase in 0...1 {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            let times = stride(from: phase, to: count, by: 2).map {
                CMTime(seconds: (Double($0) + 0.5) * duration / Double(count), preferredTimescale: 600)
            }
            guard !times.isEmpty else { continue }
            for await frame in generator.images(for: times) {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
                guard case let .success(_, image, actual) = frame, actual.seconds.isFinite,
                      actual.seconds >= 0, actual.seconds < duration else { continue }
                autoreleasepool {
                    let handler = VNImageRequestHandler(cgImage: image)
                    guard (try? handler.perform([request])) != nil else { return }
                    let hands = (request.results ?? []).compactMap { observation -> Hand? in
                        guard let joints = try? observation.recognizedPoints(.all) else { return nil }
                        let visible = joints.filter { $0.value.confidence >= 0.5 }
                        return visible.count >= 6 ? visible.mapValues { $0.location } : nil
                    }
                    samples.append(Sample(time: actual.seconds, hands: hands))
                }
            }
        }
        return Task.isCancelled ? [] : rank(samples)
    }

    /// Compare only shared landmarks. Vision can change the order of hands between frames.
    private static func change(_ hand: Hand, from others: [Hand]) -> Double? {
        others.compactMap { previous -> Double? in
            let distances = hand.compactMap { name, point -> Double? in
                guard let old = previous[name] else { return nil }
                return hypot(point.x - old.x, point.y - old.y)
            }
            guard distances.count >= 4 else { return nil }
            // A single unstable joint should not dominate. Fingers can move independently.
            return distances.sorted(by: >).dropFirst().prefix(3).reduce(0, +) / 3
        }.min()
    }

    /// Pure ranking over normalized hand positions, returning chronological clip times.
    static func rank(_ input: [Sample]) -> [Double] {
        let frames = input.sorted { $0.time < $1.time }
        var candidates = [(time: Double, score: Double)]()
        for i in frames.indices.dropFirst() {
            let frame = frames[i], previous = frames[i - 1]
            guard frame.time > previous.time else { continue }
            let next = i + 1 < frames.count ? frames[i + 1].hands : []
            for hand in frame.hands {
                let held = (change(hand, from: next) ?? .infinity) < 0.025
                let distance = change(hand, from: previous.hands)
                let appeared = frame.hands.count > previous.hands.count
                // A new hand far from the old one is not necessarily fast motion.
                // Require a second sighting before treating it as a held pose.
                if appeared && !held { continue }
                guard (distance ?? 0) >= 0.035 || (distance == nil && appeared) else { continue }
                let delta = appeared ? 0 : distance ?? 0
                let score = min(delta, 0.35) + (held ? 0.05 : 0) + (appeared ? 0.04 : 0)
                candidates.append((frame.time, score))
            }
        }
        var result = [Double]()
        for candidate in candidates.sorted(by: { $0.score > $1.score }) {
            guard result.allSatisfy({ abs($0 - candidate.time) >= 0.8 }) else { continue }
            result.append(candidate.time)
            if result.count == 4 { break }
        }
        return result.sorted()
    }
}
