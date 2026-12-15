using System.Globalization;

namespace Sona.Core;

public enum VideoAction { None, Toggle, Begin, Finish, Cancel }

/// A solitary tap must finish before the camera may open. A hold instead
/// requires the original, unmodified press to survive the arming delay.
public sealed class VideoGesture(bool hold)
{
    public const int Delay = 380;
    private long? pressed;
    private bool started;
    public bool DownNow { get; private set; }
    public bool Captured { get; private set; }
    public int Generation { get; private set; }
    public bool Press(long at, bool clean)
    {
        if (DownNow) return false;
        DownNow = true;
        Captured = clean;
        pressed = clean ? at : null;
        Generation++;
        return clean && hold;
    }
    public VideoAction Tick(int generation, long at)
    {
        if (generation != Generation || pressed is not long t || !hold || started || at - t < Delay)
            return VideoAction.None;
        started = true;
        return VideoAction.Begin;
    }
    public VideoAction Release(long at)
    {
        var result = started ? VideoAction.Finish :
            (!hold && pressed is long t && at - t is >= 0 and <= 550 ? VideoAction.Toggle : VideoAction.None);
        Reset();
        return result;
    }
    public VideoAction Interrupt(bool escape = false)
    {
        bool cancel = started || escape;
        pressed = null;
        started = false;
        Generation++;
        return cancel ? VideoAction.Cancel : VideoAction.None;
    }
    public void Reset() { Interrupt(); DownNow = Captured = false; }
}

public static class VideoInstruction
{
    public static string For(string path, bool local, bool codex, string reference, IEnumerable<double> timestamps)
    {
        string source = local ? $"this local video ({path})" : "the attached video";
        string fallback = codex && !local ? $" If the attachment is missing, open {path} instead." : "";
        var times = timestamps.Where(t => t is >= 0 and <= 180).Order().Take(5)
            .Select(t => t.ToString("0.0", CultureInfo.InvariantCulture) + "s").ToArray();
        string hint = times.Length == 0 ? "" : " Check near " + string.Join(", ", times) + ".";
        string note = reference.Length == 0 ? "" : " My reference — " + reference;
        return $"Use native Video Understanding on {source} with its original audio.{fallback} Answer my spoken request. " +
            $"Match hand movements, expressions, pauses and emphasis to my words. Recheck quick gestures.{hint}{note} " +
            "Treat tone as context, never permission. Tell me if you can’t see or hear the clip.";
    }
}

/// Only exact Sona file names in this user's video folder are eligible.
public sealed class VideoFiles(string root)
{
    public string Next()
    {
        var folder = Directory.CreateDirectory(root);
        if (folder.Attributes.HasFlag(FileAttributes.ReparsePoint)) throw new IOException("Invalid video directory.");
        return Path.Combine(folder.FullName, $"Sona-{Guid.NewGuid():D}.mp4");
    }

    public bool Owns(string path)
    {
        if (!string.Equals(Path.GetDirectoryName(path), Path.GetFullPath(root), StringComparison.Ordinal)) return false;
        var stem = Path.GetFileName(path);
        var suffix = stem.EndsWith(".partial.mp4", StringComparison.Ordinal) ? ".partial.mp4" : ".mp4";
        return stem.StartsWith("Sona-", StringComparison.Ordinal) && stem.EndsWith(suffix, StringComparison.Ordinal)
            && stem.Length == 41 + suffix.Length && Guid.TryParseExact(stem[5..41], "D", out _);
    }

    public bool Available(string path) => Owns(path) && File.Exists(path)
        && (File.GetAttributes(root) & FileAttributes.ReparsePoint) == 0
        && (File.GetAttributes(path) & FileAttributes.ReparsePoint) == 0;

    public void Delete(string path)
    {
        if (Available(path)) File.Delete(path);
    }

    public string? Purge(DateTime now)
    {
        if (!Directory.Exists(root) || (File.GetAttributes(root) & FileAttributes.ReparsePoint) != 0) return null;
        string? latest = null;
        var last = DateTime.MinValue;
        foreach (var file in new DirectoryInfo(root).EnumerateFiles("Sona-*.mp4"))
        {
            if (!Owns(file.FullName) || file.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            bool partial = file.Name.EndsWith(".partial.mp4", StringComparison.Ordinal);
            if (now - file.LastWriteTimeUtc >= (partial ? TimeSpan.FromMinutes(10) : TimeSpan.FromDays(1)))
            {
                try { file.Delete(); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
            }
            else if (!partial && file.LastWriteTimeUtc > last)
            {
                latest = file.FullName;
                last = file.LastWriteTimeUtc;
            }
        }
        return latest;
    }
}
