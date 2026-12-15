using System.Diagnostics;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Windows.Graphics.Imaging;
using Windows.Media.Capture;
using Windows.Media.Capture.Frames;
using Windows.Media.MediaProperties;
using Windows.Storage;
using Windows.Storage.Streams;

namespace Sona.Windows;

/// One explicit video gesture owns one MediaCapture. The system encoder
/// synchronizes the original microphone and camera streams. Dropping preview
/// frames never drops recorded frames.
internal sealed class VideoRecorder : IAsyncDisposable
{
    private const long MaxBytes = 90_000_000;
    private static readonly TimeSpan MaxDuration = TimeSpan.FromMinutes(3);
    private readonly CancellationTokenSource abort = new();
    private readonly TaskCompletionSource ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource stop = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private Task? worker;
    private string? problem, published;
    internal Task Completion => worker ?? Task.CompletedTask;
    internal string? Error => problem;
    // Commit the finished clip only after the caller has accepted it. Disposal
    // also handles a cancellation that arrived while the final move was running.
    internal void Keep() => published = null;
    private Action<BitmapSource>? render;
    private long nextPreview;
    private int rendering, disposed, used;

    public async Task StartAsync(string path, Action<BitmapSource> preview, Action<string> failure, CancellationToken token)
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref disposed) != 0, this);
        if (Interlocked.Exchange(ref used, 1) != 0) throw new InvalidOperationException("This recording has ended.");
        token.ThrowIfCancellationRequested();
        // InitializeAsync must be invoked on the UI's STA for the first
        // Windows privacy prompt. All subsequent processing runs off the UI.
        worker = RunAsync(path, preview, failure);
        try { await ready.Task.WaitAsync(TimeSpan.FromSeconds(18), token).ConfigureAwait(false); }
        catch
        {
            Cancel();
            throw;
        }
    }

    public async Task StopAsync(CancellationToken token)
    {
        var recording = worker ?? throw new InvalidOperationException("Video hasn’t started.");
        if (!ready.Task.IsCompletedSuccessfully)
        {
            Cancel();
            throw new OperationCanceledException();
        }
        try
        {
            token.ThrowIfCancellationRequested();
            stop.TrySetResult();
            await recording.WaitAsync(TimeSpan.FromSeconds(15), token).ConfigureAwait(false);
        }
        catch
        {
            Cancel();
            throw;
        }
        if (problem != null) throw new InvalidOperationException(problem);
        abort.Token.ThrowIfCancellationRequested();
    }

    private async Task RunAsync(string path, Action<BitmapSource> preview, Action<string> failure)
    {
        MediaCapture? capture = null;
        MediaFrameReader? reader = null;
        string? owned = null;
        var token = abort.Token;
        var stage = "Camera or microphone unavailable.";
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(14));
        var loading = timeout.Token;
        try
        {
            if (!Path.IsPathFullyQualified(path) || !string.Equals(Path.GetExtension(path), ".mp4", StringComparison.OrdinalIgnoreCase)
                || File.Exists(path)) throw new IOException();
            capture = new MediaCapture();
            capture.Failed += CaptureFailed;
            capture.RecordLimitationExceeded += LimitExceeded;
            await capture.InitializeAsync(new MediaCaptureInitializationSettings
            {
                StreamingCaptureMode = StreamingCaptureMode.AudioAndVideo,
                MemoryPreference = MediaCaptureMemoryPreference.Cpu,
                SharingMode = MediaCaptureSharingMode.ExclusiveControl
            }).AsTask(loading).WaitAsync(loading).ConfigureAwait(false);
            await Task.CompletedTask.ConfigureAwait(ConfigureAwaitOptions.ForceYielding);
            loading.ThrowIfCancellationRequested();

            stage = "Can’t create a video file.";
            var partial = Path.ChangeExtension(path, "partial.mp4");
            using (File.Open(partial, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { }
            owned = partial;
            var file = await StorageFile.GetFileFromPathAsync(partial).AsTask(loading).WaitAsync(loading).ConfigureAwait(false);

            stage = "Camera preview unavailable.";
            reader = await OpenPreviewAsync(capture, loading).ConfigureAwait(false);
            stage = "Couldn’t start video recording.";
            var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD720p);
            profile.Video.Bitrate = 3_200_000;
            profile.Audio = AudioEncodingProperties.CreateAac(48_000, 1, 96_000);
            loading.ThrowIfCancellationRequested();
            await capture.StartRecordToStorageFileAsync(profile, file).AsTask(loading).WaitAsync(loading).ConfigureAwait(false);
            var elapsed = Stopwatch.StartNew();
            loading.ThrowIfCancellationRequested();
            timeout.CancelAfter(Timeout.InfiniteTimeSpan);
            Volatile.Write(ref render, preview);
            ready.TrySetResult();

            stage = "The recording was interrupted.";
            while (!stop.Task.IsCompleted)
            {
                var left = MaxDuration - elapsed.Elapsed;
                if (left <= TimeSpan.Zero) break;
                var wait = left < TimeSpan.FromMilliseconds(400) ? left : TimeSpan.FromMilliseconds(400);
                await Task.WhenAny(stop.Task, Task.Delay(wait, token)).ConfigureAwait(false);
                token.ThrowIfCancellationRequested();
                // Leave space for packets still in flight and the final MP4 index.
                if (new FileInfo(partial).Length >= MaxBytes - 2_000_000) break;
            }
            Volatile.Write(ref render, null);
            stage = "Couldn’t finish the video.";
            timeout.CancelAfter(TimeSpan.FromSeconds(11));
            await capture.StopRecordAsync().AsTask(loading).WaitAsync(loading).ConfigureAwait(false);
            await CloseAsync(capture, reader).ConfigureAwait(false);
            capture = null;
            reader = null;

            stage = "Missing video or microphone audio.";
            await ValidateAsync(partial, loading).ConfigureAwait(false);
            stage = "Can’t save this clip.";
            loading.ThrowIfCancellationRequested();
            // Atomic, same-directory move. Never overwrite a destination that
            // appeared while recording or delete somebody else's file.
            File.Move(partial, path, overwrite: false);
            published = path;
            owned = null;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (Exception e)
        {
            var message = e switch
            {
                UnauthorizedAccessException => "Allow camera and mic in Windows Settings.",
                OperationCanceledException or TimeoutException => "Video timed out. Please retry.",
                InvalidDataException => "Invalid video or missing audio.",
                _ => stage
            };
            Interlocked.CompareExchange(ref problem, message, null);
        }
        finally
        {
            Volatile.Write(ref render, null);
            if (capture != null) await CloseAsync(capture, reader).ConfigureAwait(false);
            if (owned != null) await RemovePartialAsync(owned).ConfigureAwait(false);
            if (!ready.Task.IsCompleted)
            {
                if (problem != null) ready.TrySetException(new InvalidOperationException(problem));
                else ready.TrySetCanceled();
            }
            else if (problem != null && !stop.Task.IsCompleted && Volatile.Read(ref disposed) == 0)
            {
                try { failure(problem); } catch { }
            }
        }
    }

    private async Task<MediaFrameReader> OpenPreviewAsync(MediaCapture capture, CancellationToken token)
    {
        var sources = capture.FrameSources.Values
            .Where(s => s.Info.SourceKind == MediaFrameSourceKind.Color &&
                        s.Info.MediaStreamType is MediaStreamType.VideoPreview or MediaStreamType.VideoRecord)
            .OrderByDescending(s => s.Info.MediaStreamType == MediaStreamType.VideoPreview);
        foreach (var source in sources)
        {
            MediaFrameReader? candidate = null;
            bool active = false;
            try
            {
                candidate = await capture.CreateFrameReaderAsync(source, MediaEncodingSubtypes.Bgra8,
                    new BitmapSize { Width = 256, Height = 144 }).AsTask(token).WaitAsync(token).ConfigureAwait(false);
                candidate.AcquisitionMode = MediaFrameReaderAcquisitionMode.Realtime;
                candidate.FrameArrived += FrameArrived;
                active = await candidate.StartAsync().AsTask(token).WaitAsync(token).ConfigureAwait(false)
                    == MediaFrameReaderStartStatus.Success;
                if (active) return candidate;
            }
            catch (Exception) when (!token.IsCancellationRequested) { }
            finally
            {
                if (candidate != null && !active)
                {
                    try { candidate.FrameArrived -= FrameArrived; } catch { }
                    try { candidate.Dispose(); } catch { }
                }
            }
            token.ThrowIfCancellationRequested();
        }
        throw new InvalidOperationException();
    }

    private void FrameArrived(MediaFrameReader sender, MediaFrameArrivedEventArgs args)
    {
        var now = Environment.TickCount64;
        if (now < Volatile.Read(ref nextPreview) || Interlocked.Exchange(ref rendering, 1) != 0) return;
        try
        {
            using var frame = sender.TryAcquireLatestFrame();
            using var bitmap = frame?.VideoMediaFrame?.SoftwareBitmap;
            var callback = Volatile.Read(ref render);
            if (bitmap == null || callback == null) return;
            Volatile.Write(ref nextPreview, now + 100);
            int width = bitmap.PixelWidth, height = bitmap.PixelHeight;
            if (width != 256 || height != 144 || bitmap.BitmapPixelFormat != BitmapPixelFormat.Bgra8) return;
            var pixels = new byte[width * height * 4];
            var buffer = new global::Windows.Storage.Streams.Buffer((uint)pixels.Length);
            bitmap.CopyToBuffer(buffer);
            using var data = DataReader.FromBuffer(buffer);
            data.ReadBytes(pixels);
            var image = BitmapSource.Create(width, height, 96, 96, PixelFormats.Bgr32, null, pixels, width * 4);
            image.Freeze();
            if (Volatile.Read(ref render) == callback) callback(image);
        }
        catch (Exception) { /* The preview may close while a frame is arriving. */ }
        finally { Volatile.Write(ref rendering, 0); }
    }

    private static async Task ValidateAsync(string path, CancellationToken token)
    {
        if (new FileInfo(path).Length is <= 0 or > MaxBytes) throw new InvalidDataException();
        var file = await StorageFile.GetFileFromPathAsync(path).AsTask(token).WaitAsync(token).ConfigureAwait(false);
        var profile = await MediaEncodingProfile.CreateFromFileAsync(file).AsTask(token).WaitAsync(token).ConfigureAwait(false);
        var video = profile.Video;
        var audio = profile.Audio;
        if (video == null || audio == null || video.Width != 1280 || video.Height != 720 ||
            audio.ChannelCount == 0 || audio.SampleRate == 0 ||
            !string.Equals(video.Subtype, MediaEncodingSubtypes.H264, StringComparison.OrdinalIgnoreCase) ||
            !string.Equals(audio.Subtype, MediaEncodingSubtypes.Aac, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException();
        var props = await file.Properties.GetVideoPropertiesAsync().AsTask(token).WaitAsync(token).ConfigureAwait(false);
        if (props.Duration <= TimeSpan.Zero || props.Duration > MaxDuration) throw new InvalidDataException();
    }

    private void CaptureFailed(MediaCapture sender, MediaCaptureFailedEventArgs args) =>
        Interrupt("Camera or microphone disconnected.");
    private void LimitExceeded(MediaCapture sender) => Interrupt("The camera recording limit was reached.");
    private void Interrupt(string message)
    {
        Interlocked.CompareExchange(ref problem, message, null);
        Cancel();
    }

    private async Task CloseAsync(MediaCapture capture, MediaFrameReader? reader)
    {
        try
        {
            // A stalled native driver must not hold the WPF dispatcher.
            await Task.Run(async () =>
            {
                try { capture.Failed -= CaptureFailed; capture.RecordLimitationExceeded -= LimitExceeded; } catch { }
                if (reader != null)
                {
                    try
                    {
                        reader.FrameArrived -= FrameArrived;
                        await reader.StopAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(1)).ConfigureAwait(false);
                    }
                    catch { }
                    try { reader.Dispose(); } catch { }
                }
                try { capture.Dispose(); } catch { }
            }).WaitAsync(TimeSpan.FromSeconds(3)).ConfigureAwait(false);
        }
        catch (TimeoutException) { }
    }

    private static async Task RemovePartialAsync(string path)
    {
        for (var i = 0; i < 6; i++)
        {
            try { File.Delete(path); return; }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                await Task.Delay(150).ConfigureAwait(false);
            }
        }
    }

    private void Cancel()
    {
        Volatile.Write(ref render, null);
        _ = abort.CancelAsync();
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        Cancel();
        if (worker is { } recording)
        {
            try { await recording.WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false); }
            catch (TimeoutException)
            {
                _ = recording.ContinueWith(_ => DiscardAsync(), TaskScheduler.Default).Unwrap();
                return;
            }
        }
        await DiscardAsync().ConfigureAwait(false);
    }

    private async Task DiscardAsync()
    {
        if (published != null) await RemovePartialAsync(published).ConfigureAwait(false);
        abort.Dispose();
    }
}
