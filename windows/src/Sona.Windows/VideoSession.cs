using System.Diagnostics;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Sona.Core;
using Forms = System.Windows.Forms;

namespace Sona.Windows;

internal sealed partial class App
{
    private readonly DispatcherTimer videoPurge = new() { Interval = TimeSpan.FromMinutes(10) };
    private VideoFiles videos = null!;
    private string? lastVideo;
    private double[] lastTimes = [];
    private CancellationTokenSource? videoOperation;
    private Task? videoTask;
    private TaskCompletionSource? videoStop;
    private bool videoOpening;

    private void SetupVideoMenu(Forms.ContextMenuStrip menu)
    {
        videos = new VideoFiles(Path.Combine(data, "Video Prompts"));
        var item = new Forms.ToolStripMenuItem("Video prompts");
        menu.Items.Insert(4, item);
        item.DropDownItems.Add("Settings…", null, (_, _) => OpenSettings());
        var paste = item.DropDownItems.Add("Paste last video prompt", null, (_, _) => HandleVideo(VideoAction.None, retry: true));
        var view = item.DropDownItems.Add("Watch last video", null, (_, _) =>
            WithLastVideo(path => Process.Start(new ProcessStartInfo(path) { UseShellExecute = true })?.Dispose()));
        var copy = item.DropDownItems.Add("Copy video file", null, (_, _) =>
            WithLastVideo(path => Clipboard.SetDataObject(ClipboardSession.Payload(path, true), true)));
        var delete = item.DropDownItems.Add("Delete last video…", null, (_, _) => WithLastVideo(path =>
        {
            if (MessageBox.Show("Delete this video from Sona on this PC?", "Sona", MessageBoxButton.YesNo,
                MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes) videos.Delete(path);
            RefreshVideos();
        }));
        item.DropDownOpening += (_, _) =>
        {
            RefreshVideos();
            paste.Enabled = view.Enabled = copy.Enabled = delete.Enabled = !busy && lastVideo != null;
        };
        videoPurge.Tick += (_, _) => RefreshVideos();
        RefreshVideos();
        videoPurge.Start();
    }

    private void WithLastVideo(Action<string> use)
    {
        if (busy || lastVideo is not string path) return;
        try { if (videos.Available(path)) { use(path); return; } }
        catch (Exception e) { Log("last_video", e); }
        Notify("Couldn't open the last video. Check that the file is available.");
    }

    private void RefreshVideos()
    {
        if (busy) return;
        string? latest = null;
        try { latest = videos.Purge(DateTime.UtcNow); }
        catch (Exception e) { Log("video_cleanup", e); }
        if (latest != lastVideo) lastTimes = [];
        lastVideo = latest;
    }

    private void HandleVideo(VideoAction action) => HandleVideo(action, retry: false);

    private void HandleVideo(VideoAction action, bool retry)
    {
        if (videoOperation != null)
        {
            if (action == VideoAction.Cancel) videoOperation.Cancel();
            else if (action is VideoAction.Toggle or VideoAction.Finish)
            {
                if (videoOpening) videoOperation.Cancel();
                else videoStop?.TrySetResult();
            }
            return;
        }
        if (!retry && (action is not (VideoAction.Toggle or VideoAction.Begin) || settings.VideoShortcut == null)) return;
        if (!ready || busy || preferences != null || quitting) return;
        if (panel == null && !retry) { Notify("Reopen Sona to restore the camera preview."); return; }
        StopLearning();
        correction = null;
        busy = true;
        sessionFailure = null;
        videoOpening = !retry;
        videoOperation = new();
        videoTask = RunVideoAsync(videoOperation, retry);
    }

    private async Task RunVideoAsync(CancellationTokenSource session, bool retry)
    {
        var token = session.Token;
        try
        {
            // After a tray action, let the menu close and restore the user's editor.
            if (retry) await Task.Delay(250, token);
            var destination = await TextInsertion.CaptureAsync().WaitAsync(token);
            if (destination == null || destination.RuntimeId.Length == 0)
            {
                sessionFailure = "Click in a prompt box first.";
                return;
            }
            if (!retry)
            {
                var motion = new VideoMotionHints();
                var path = videos.Next();
                await RecordVideoAsync(session, destination, path, motion);
                lastVideo = path;
                lastTimes = motion.Timestamps();
                if (settings.VideoReview)
                {
                    Notify("Open Video prompts in Sona’s tray menu to watch or paste this recording.");
                    return;
                }
            }
            token.ThrowIfCancellationRequested();
            if (lastVideo is not string file || !videos.Available(file))
            {
                sessionFailure = "Video no longer available.";
                return;
            }
            var prompt = VideoInstruction.For(file, settings.VideoLocalPath, VideoPaste.IsCodex(destination),
                settings.VideoReference, lastTimes);
            var result = await VideoPaste.DeliverAsync(destination, file, prompt, !settings.VideoLocalPath, token);
            if (result == VideoPasteResult.Partial)
                Notify("The instructions were pasted. Use Video prompts → Copy video file to attach the clip.");
            else if (result == VideoPasteResult.Saved && !token.IsCancellationRequested)
                Notify("Sona couldn’t paste safely. Focus the prompt box and choose Video prompts → Paste last video prompt.");
        }
        catch (OperationCanceledException) { }
        catch (TimeoutException) { sessionFailure = "Video timed out. Please retry."; }
        catch (Exception e)
        {
            Log("video", e);
            sessionFailure ??= "Couldn’t save the video.";
        }
        finally
        {
            videoOperation = null;
            videoStop = null;
            videoOpening = false;
            session.Dispose();
            Reset();
        }
    }

    private async Task RecordVideoAsync(CancellationTokenSource session, FocusTarget destination, string path, VideoMotionHints motion)
    {
        var token = session.Token;
        var clock = new Stopwatch();
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(200) };
        var stop = videoStop = new(TaskCreationOptions.RunContinuationsAsynchronously);
        var binding = settings.VideoShortcut!;
        var display = panel!;
        bool live = false;
        timer.Tick += (_, _) =>
        {
            // If the hook missed a release, a hold can never become a hands-free recording.
            if (settings.VideoHold && !Native.Held(binding.VirtualKey)) stop.TrySetResult();
            if (live) display.UpdateVideo(null, (int)clock.Elapsed.TotalSeconds);
        };
        void Preview(BitmapSource frame) => Dispatcher.BeginInvoke(() =>
        {
            if (!live || token.IsCancellationRequested) return;
            double seconds = clock.Elapsed.TotalSeconds;
            if (settings.VideoTiming) motion.Observe(frame, seconds);
            display.UpdateVideo(frame, (int)seconds);
        });
        void Failed(string message) => Dispatcher.BeginInvoke(() =>
        {
            if (session != videoOperation || token.IsCancellationRequested) return;
            sessionFailure = message;
            session.Cancel();
        });

        token.ThrowIfCancellationRequested();
        if (settings.VideoHold && !Native.Held(binding.VirtualKey)) throw new OperationCanceledException();
        if (tray != null) { tray.Icon = activeIcon; tray.Text = "Sona · Opening camera"; }
        display.Processing(destination.Window);
        await using var camera = new VideoRecorder();
        try
        {
            await camera.StartAsync(path, Preview, Failed, token);
            token.ThrowIfCancellationRequested();
            videoOpening = false;
            live = true;
            clock.Start();
            display.Video(destination.Window, settings.VideoHold ? "Release to finish" : "Tap again to finish");
            if (tray != null) tray.Text = "Sona · Recording video";
            Guard(() => startCue?.Play());
            timer.Start();
            // Leave time to flush the final audio and video packets within the three-minute limit.
            await Task.WhenAny(stop.Task, camera.Completion, Task.Delay(TimeSpan.FromSeconds(178), token));
            token.ThrowIfCancellationRequested();
            live = false;
            timer.Stop();
            var finish = camera.StopAsync(token);
            Guard(() => stopCue?.Play());
            ShowPanel(() => display.Processing(destination.Window));
            if (tray != null) { tray.Icon = idleIcon; tray.Text = "Sona · Preparing video"; }
            await finish;
            token.ThrowIfCancellationRequested();
            camera.Keep();
        }
        catch (InvalidOperationException) when (camera.Error != null)
        {
            sessionFailure = camera.Error;
            throw;
        }
        finally
        {
            live = false;
            timer.Stop();
            videoStop = null;
        }
    }
}
