import AVFoundation
import Speech

/// Only used by Copy transcript. Never download a model or send audio off the Mac.
enum VideoTranscript {
    static func analyze(_ url: URL) async -> String? {
        guard url.isFileURL, !Task.isCancelled, SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current),
              await SpeechTranscriber.installedLocales.contains(where: { $0.identifier == locale.identifier }),
              !Task.isCancelled else { return nil }

        let speech = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: [], attributeOptions: [])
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
                return plainText(passage)
            } catch {
                await analyzer.cancelAndFinishNow()
                return nil
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    static func plainText(_ passage: AttributedString) -> String? {
        let text = String(passage.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
