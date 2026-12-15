using System.Diagnostics;
using System.Windows;
using Sona.Core;

namespace Sona.Windows;

internal enum VideoPasteResult { Requested, Saved, Partial }

internal static class VideoPaste
{
    // A browser tab or terminal titled "Codex" must not receive a local fallback path.
    internal static bool IsCodex(FocusTarget target)
    {
        try
        {
            if (!Native.IsWindow(target.Window) || Native.FocusAt(target.Window).Process != target.Process) return false;
            using var process = Process.GetProcessById(checked((int)target.Process));
            return process.ProcessName.Equals("Codex", StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception e) when (e is not OutOfMemoryException) { return false; }
    }

    // Require both the Win32 destination and the UIA field. In particular, multiple
    // Chromium editors can share the same focused render-widget HWND.
    private static async Task<bool> SameEditorAsync(FocusTarget target, CancellationToken token)
    {
        if (token.IsCancellationRequested || Native.MenuActive() || Native.GetForegroundWindow() != target.Window) return false;
        // Only the owned-window self-test can supply a Sona target.
        var current = await TextInsertion.CaptureAsync(allowOwnProcess: target.Process == Environment.ProcessId).WaitAsync(token);
        return current != null && target.RuntimeId.Length != 0 &&
            InsertionPolicy.MayPaste(target.Window, target.Process, target.Focus, current.Window,
                current.Process, current.Focus, false, target.RuntimeId.SequenceEqual(current.RuntimeId));
    }

    // One snapshot spans both requests. Ctrl+V is the only action. A successful
    // request is not proof that the receiver supports a pasted movie.
    internal static async Task<VideoPasteResult> DeliverAsync(FocusTarget target, string path, string prompt,
        bool attach, CancellationToken token)
    {
        var result = VideoPasteResult.Saved;
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(token);
        budget.CancelAfter(TimeSpan.FromSeconds(12));
        token = budget.Token;
        try
        {
            if (string.IsNullOrWhiteSpace(prompt) || !Path.IsPathFullyQualified(path) || !File.Exists(path))
                return result;
            // Wait for any previous dictation's clipboard lease to return the user's data.
            await TextInsertion.LastRestore.WaitAsync(token);
            for (int i = 0; Native.AnyModifierHeld() && i < 50; i++) await Task.Delay(20, token);
            if (Native.AnyModifierHeld() || !await SameEditorAsync(target, token)) return result;
            using var clipboard = await ClipboardSession.StartAsync();
            if (clipboard == null || token.IsCancellationRequested) return result;
            uint expected = Native.GetClipboardSequenceNumber();
            if (expected == 0 || !await clipboard.SnapshotAsync().WaitAsync(TextInsertion.SnapshotDeadline, token))
                return result;

            bool Ready() => !token.IsCancellationRequested && !Native.MenuActive() && !Native.AnyModifierHeld()
                && Native.GetForegroundWindow() == target.Window
                && Native.FocusAt(target.Window) == (target.Process, target.Focus)
                && InsertionPolicy.MayRestoreClipboard(expected, Native.GetClipboardSequenceNumber());

            async Task<bool> PasteAsync(string value, bool file)
            {
                if (!Ready() || !File.Exists(path) || !await SameEditorAsync(target, token) || !Ready()) return false;
                using var write = CancellationTokenSource.CreateLinkedTokenSource(token);
                write.CancelAfter(TextInsertion.SetDeadline);
                if (!await clipboard.SetAsync(value, file, expected, write.Token).WaitAsync(write.Token)) return false;
                expected = clipboard.Sequence;
                if (!Ready() || !await SameEditorAsync(target, token) || !Ready()) return false;
                if (Native.Paste() != 4) return false;
                // Even on cancellation, leave the requested payload available long
                // enough for a busy receiver. A newer copy invalidates Ready().
                await Task.Delay(InsertionPolicy.ClipboardRestoreDelay);
                return true;
            }

            try
            {
                if (!await PasteAsync(prompt, file: false)) return result;
                result = VideoPasteResult.Partial;
                if (!attach || await PasteAsync(path, file: true)) result = VideoPasteResult.Requested;
            }
            finally
            {
                // Queue behind any late write. RestoreAsync rechecks sequence ownership.
                await clipboard.RestoreAsync().WaitAsync(TextInsertion.RestoreDeadline);
            }
        }
        catch (Exception e) when (e is not OutOfMemoryException) { }
        return result;
    }

    // STA self-test with private WPF data objects. No clipboard or keyboard access.
    internal static bool CheckPayloads()
    {
        const string prompt = "Show how much wider ✓";
        string path = Path.Combine(Path.GetTempPath(), $"Sona sample {Guid.NewGuid():N}.mp4");
        var text = ClipboardSession.Payload(prompt, false);
        var movie = ClipboardSession.Payload(path, true);
        var editor = new System.Windows.Controls.TextBox();
        editor.SelectedText = text.GetText(TextDataFormat.UnicodeText);
        var files = movie.GetFileDropList();
        static bool Flag(DataObject item, string name, int value) =>
            item.GetData(name, false) is MemoryStream stream && stream.ToArray().SequenceEqual(BitConverter.GetBytes(value));
        return editor.Text == prompt && !text.ContainsFileDropList() && !movie.ContainsText() &&
            files.Count == 1 && files[0] == path && Flag(movie, "Preferred DropEffect", 1) &&
            new[] { text, movie }.All(item => Flag(item, "CanIncludeInClipboardHistory", 0) &&
                Flag(item, "CanUploadToCloudClipboard", 0));
    }
}
