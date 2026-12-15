import AVFoundation
import Speech

/// Optional on-device time hints for the original movie. Never requests a model
/// or uses the network-backed speech recognizer. Each analyzer is single-use.
enum WordTiming {
    struct Result: Sendable {
        var transcript: String
        var anchors: [Double]
    }

    static func analyze(_ url: URL) async -> Result? {
        guard url.isFileURL, !Task.isCancelled, SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current),
              await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }),
              !Task.isCancelled else { return nil }

        let speech = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: [], attributeOptions: [.audioTimeRange])
        guard await AssetInventory.status(forModules: [speech]) == .installed,
              !Task.isCancelled,
              let file = try? catchingFrameworkException({ try AVAudioFile(forReading: url) }),
              file.length > 0 else { return nil }

        let analyzer = SpeechAnalyzer(modules: [speech])
        return await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let results = speech.results
                try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
                var passage = AttributedString()
                for try await segment in results {
                    try Task.checkCancellation()
                    passage.append(segment.text)
                }
                try Task.checkCancellation()
                return summarize(passage)
            } catch {
                await analyzer.cancelAndFinishNow()
                return nil
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// Match exact words only. Favor explicit gestures over a bare “this”.
    /// A missing time tag should never cause an estimated timestamp.
    static func summarize(_ passage: AttributedString) -> Result? {
        let transcript = String(passage.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { return nil }
        var words: [(token: String, time: Double?)] = []
        for run in passage.runs {
            let time = run.audioTimeRange?.start.seconds
            let text = String(passage[run.range].characters)
            for part in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
                words.append((String(part), time))
            }
        }

        let modifiers = ["like", "about", "from", "to", "right", "over", "around", "roughly", "exactly"]
        let qualifiers = ["much", "far", "high", "tall", "long", "wide", "big", "small", "close",
                          "way", "size", "direction", "angle", "fast", "slow", "shape", "side", "one"]
        var candidates: [(priority: Int, time: Double)] = []
        for (index, word) in words.enumerated() {
            guard let time = word.time, time.isFinite, time >= 0 else { continue }
            let previous = index > 0 ? words[index - 1].token : ""
            let next = index + 1 < words.count ? words[index + 1].token : ""
            let paired = modifiers.contains(previous) || qualifiers.contains(next)
            switch word.token {
            case "this", "these", "those", "here", "there":
                candidates.append((paired ? 2 : 1, time))
            case "that" where paired:
                candidates.append((2, time))
            default:
                break
            }
        }
        var anchors: [Double] = []
        for candidate in candidates.sorted(by: {
            $0.priority == $1.priority ? $0.time < $1.time : $0.priority > $1.priority
        }) {
            guard anchors.allSatisfy({ abs($0 - candidate.time) >= 0.8 }) else { continue }
            anchors.append(candidate.time)
            if anchors.count == 5 { break }
        }
        return Result(transcript: transcript, anchors: anchors.sorted())
    }
}
