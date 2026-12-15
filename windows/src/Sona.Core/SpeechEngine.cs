namespace Sona.Core;

public enum SpeechEngine { Cohere, Whisper }

/// Which local engine a dictation runs on, and when it falls back.
/// English runs on Cohere once its files are verified; Whisper is the backup and the engine for "auto" and every other language.
public static class SpeechEngines
{
    /// Fixed log codes. The log never holds dictated or transcript text.
    public const string CohereLoadFailed = "cohere_load_failed";
    public const string CohereDecodeFailed = "cohere_decode_failed";
    public const string CohereDownloadFailed = "cohere_download_failed";
    public const string CohereTimedOut = "cohere_timed_out";

    /// The engine the language prefers when every model is in place.
    public static SpeechEngine Preferred(string? language) => SpeechModels.IsEnglish(language) ? SpeechEngine.Cohere : SpeechEngine.Whisper;

    /// The engine a dictation starts on. Until Cohere is verified (or after it is marked failed), English stays on Whisper.
    public static SpeechEngine ForDictation(string? language, bool cohereVerified) =>
        Preferred(language) == SpeechEngine.Cohere && cohereVerified ? SpeechEngine.Cohere : SpeechEngine.Whisper;

    /// After Cohere failed on a dictation: that dictation runs on Whisper, unless the user cancelled it.
    public static bool FallBackToWhisper(Exception error, bool cancelled) => !cancelled && error is not OperationCanceledException;
}

/// Tracks Cohere failures for one process. A model folder that failed to load is not tried again until Sona restarts,
/// so a broken install does not pay a load attempt on every dictation. A failed decode drops the loaded recognizer and
/// retries a fresh load next time; after MaximumDecodeFailures failures in a row the folder is left to Whisper too.
public sealed class CohereHealth
{
    public const int MaximumDecodeFailures = 3;
    private readonly HashSet<string> failedFolders = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, int> decodeFailures = new(StringComparer.OrdinalIgnoreCase);

    public bool ShouldTry(string folder) { lock (failedFolders) return !failedFolders.Contains(folder); }

    public void LoadFailed(string folder) { lock (failedFolders) failedFolders.Add(folder); }

    public void DecodeFailed(string folder)
    {
        lock (failedFolders)
        {
            int count = decodeFailures.GetValueOrDefault(folder) + 1;
            decodeFailures[folder] = count;
            if (count >= MaximumDecodeFailures) failedFolders.Add(folder);
        }
    }

    public void Succeeded(string folder) { lock (failedFolders) decodeFailures.Remove(folder); }
}

/// Whisper's segments joined into one transcript. whisper.cpp models can emit a whole segment that is only an
/// annotation, such as [BLANK_AUDIO] or (music), for audio with no words; it is dropped so it is never typed.
/// Brackets inside spoken text are kept.
public static class WhisperText
{
    private static readonly System.Text.RegularExpressions.Regex Annotation =
        new(@"^\s*(?:(?:\[[^\[\]]*\]|\([^()]*\))\s*)+$", System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    public static bool IsAnnotation(string segment) => Annotation.IsMatch(segment);

    public static string Join(IEnumerable<string> segments)
    {
        var text = new System.Text.StringBuilder();
        foreach (var segment in segments) if (!IsAnnotation(segment)) text.Append(segment);
        return text.ToString().Trim();
    }
}
