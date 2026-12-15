using System.Globalization;
using Sona.Core;
using static Sona.Core.VideoAction;

// No hardware, UI, OS keyboard hook or real user recordings. All timings use a synthetic clock.
internal static class VideoTests
{
    internal static void Run(Action<bool, string> check)
    {
        Tap(check);
        Hold(check);
        Instructions(check);
        Files(check);
    }

    private static void Tap(Action<bool, string> check)
    {
        var key = new VideoGesture(hold: false);
        check(key.Release(10) == VideoAction.None, "video ignores orphan release");
        check(!key.Press(100, true) && key.DownNow && key.Captured && key.Tick(key.Generation, 500) == VideoAction.None,
            "video tap waits for release without arming a hold");
        int generation = key.Generation;
        check(!key.Press(300, true) && key.Generation == generation, "video auto-repeat cannot move the original press");
        check(key.Release(650) == Toggle && !key.DownNow && !key.Captured, "video tap at 550 ms toggles once");
        check(key.Release(651) == VideoAction.None && !key.Press(700, true) && key.Release(770) == Toggle,
            "video duplicate release is ignored and the next tap can stop recording");
        key.Press(800, true);
        check(key.Release(1351) == VideoAction.None, "long modifier press cannot become a video tap");
        key.Press(1400, true);
        check(key.Release(1399) == VideoAction.None, "video ignores backwards event timestamps");
        check(!key.Press(1500, false) && !key.Captured && key.Release(1570) == VideoAction.None, "video ignores a modified press");
        key.Press(1600, true);
        check(key.Interrupt() == VideoAction.None && !key.Press(1640, true) && key.Release(1750) == VideoAction.None,
            "another key and subsequent repeats cannot toggle video");
        check(key.Interrupt(escape: true) == Cancel, "Escape can cancel latched video with the key up");
    }

    private static void Hold(Action<bool, string> check)
    {
        var key = new VideoGesture(hold: true);
        check(!key.Press(0, false) && key.Tick(key.Generation, 500) == VideoAction.None && key.Release(600) == VideoAction.None,
            "a modified video hold never records");
        check(key.Press(1000, true) && key.Tick(key.Generation, 1000 + VideoGesture.Delay - 1) == VideoAction.None,
            "video hold cannot record before the threshold");
        int old = key.Generation;
        check(key.Release(1100 + VideoGesture.Delay) == VideoAction.None && key.Tick(old, 1600) == VideoAction.None,
            "a delayed video timer cannot start after release");
        key.Press(2000, true);
        int armed = key.Generation;
        check(key.Tick(old, 2600) == VideoAction.None && key.Tick(armed, 2600) == VideoAction.Begin && key.Tick(armed, 2700) == VideoAction.None,
            "video hold ignores stale timers and starts at most once");
        check(key.Release(2800) == Finish && key.Release(2810) == VideoAction.None, "video hold release finishes exactly once");
        key.Press(3000, true);
        int interrupted = key.Generation;
        check(key.Interrupt() == VideoAction.None && key.Tick(interrupted, 3600) == VideoAction.None && key.Release(3700) == VideoAction.None,
            "a shortcut during the arming delay cannot open the camera");
        key.Press(4000, true);
        check(key.Tick(key.Generation, 4000 + VideoGesture.Delay) == VideoAction.Begin && key.Interrupt() == Cancel
            && key.Interrupt() == VideoAction.None && key.Release(4800) == VideoAction.None, "interrupted video hold discards once without finishing");
        key.Press(5000, true);
        int abandoned = key.Generation;
        key.Reset();
        check(!key.DownNow && !key.Captured && key.Tick(abandoned, 5600) == VideoAction.None && key.Release(5800) == VideoAction.None,
            "video reset invalidates all pending gestures");
    }

    private static void Instructions(Action<bool, string> check)
    {
        const string path = @"C:\Example User\Video Prompts\Sona-test.mp4";
        string standard = VideoInstruction.For(path, false, false, "", []);
        check(standard.Contains("attached video") && !standard.Contains(path) && !standard.Contains("Sona-test"),
            "ordinary video attachments never include a local path");
        check(standard.Contains("native Video Understanding") && standard.Contains("original audio")
            && standard.Contains("spoken request") && standard.Contains("hand movements") && standard.Contains("emphasis")
            && standard.Contains("never permission"), "video instructions retain speech, motion, emphasis and the permission boundary");
        check(!standard.Contains("Check near") && !standard.Contains("My reference"), "absent hints leave the prompt clean");
        string codex = VideoInstruction.For(path, false, true, "", []);
        check(codex.Contains("attached video") && codex.Contains(path) && codex.Contains("attachment is missing"),
            "Codex video delivery retains attachment instructions plus the backup path");
        string local = VideoInstruction.For(path, true, false, "", []);
        check(local.Contains(path) && !local.Contains("attached video") && local == VideoInstruction.For(path, true, true, "", []),
            "local video delivery includes the original path without a redundant fallback");
        var culture = CultureInfo.CurrentCulture;
        try
        {
            var comma = (CultureInfo)CultureInfo.InvariantCulture.Clone();
            comma.NumberFormat.NumberDecimalSeparator = ",";
            CultureInfo.CurrentCulture = comma;
            const string reference = "Hands apart means more space.";
            string hints = VideoInstruction.For(path, false, false, reference,
                [double.NaN, 21.2, -1, 10, 5.4, 1.6, 0, double.PositiveInfinity, 26, 181]);
            check(hints.Contains("Check near 0.0s, 1.6s, 5.4s, 10.0s, 21.2s.") && !hints.Contains("26.0s")
                && hints.Contains(reference), "video timestamps are sorted, capped and independent of decimal culture");
            check(VideoInstruction.For(path, false, false, "", [180, 180.1, -0.1, double.NegativeInfinity])
                .Contains("Check near 180.0s."), "video timestamps stop at the recording limit");
        }
        finally { CultureInfo.CurrentCulture = culture; }
    }

    private static void Files(Action<bool, string> check)
    {
        var temp = Directory.CreateTempSubdirectory("sona-video-tests-");
        try
        {
            string root = Path.Combine(temp.FullName, "Video Prompts");
            var clips = new VideoFiles(root);
            var now = new DateTime(2026, 1, 10, 12, 0, 0, DateTimeKind.Utc);
            check(clips.Purge(now) == null && !Directory.Exists(root), "empty video cleanup creates no directory");
            string first = clips.Next(), latest = clips.Next();
            check(first != latest && clips.Owns(first) && clips.Owns(latest) && !clips.Available(first),
                "video filenames are distinct, recognized and initially absent");
            string partial = Path.ChangeExtension(clips.Next(), "partial.mp4");
            string expired = clips.Next(), interrupted = Path.ChangeExtension(clips.Next(), "partial.mp4");
            check(clips.Owns(partial) && !clips.Owns(first + ".mp4") && !clips.Owns(first + ".bak"),
                "video storage only accepts exact movie and partial suffixes");
            void Place(string file, int ageSeconds)
            {
                File.WriteAllText(file, "fixture");
                File.SetLastWriteTimeUtc(file, now.AddSeconds(-ageSeconds));
            }
            string outside = Path.Combine(temp.FullName, Path.GetFileName(first));
            string foreign = Path.Combine(root, "Sona-" + new string('x', 36) + ".mp4");
            Place(outside, 90000); Place(foreign, 90000);
            clips.Delete(outside); clips.Delete(foreign);
            check(!clips.Owns(outside) && !clips.Owns(foreign) && File.Exists(outside) && File.Exists(foreign),
                "video deletion ignores unrelated paths and malformed identifiers");
            Place(partial, 5); Place(interrupted, 600); Place(expired, 86400);
            check(clips.Purge(now) == null && File.Exists(partial) && !File.Exists(interrupted) && !File.Exists(expired),
                "video purge expires interrupted files at ten minutes and complete clips at one day");
            Place(first, 86398); Place(latest, 30);
            check(clips.Purge(now) == latest && clips.Available(first) && File.Exists(partial),
                "latest video excludes newer incomplete recordings");
            clips.Delete(latest); clips.Delete(latest);
            check(!clips.Available(latest) && clips.Purge(now) == first, "deleting the latest video leaves the previous clip available");
            check(clips.Purge(now.AddDays(1)) == null && !File.Exists(first) && !File.Exists(partial)
                && File.Exists(outside) && File.Exists(foreign), "later video cleanup preserves all unrelated files");
        }
        finally { temp.Delete(recursive: true); }
    }
}
