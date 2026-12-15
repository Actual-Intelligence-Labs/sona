using Whisper.net;
using Whisper.net.LibraryLoader;
using Sona.Core;

namespace Sona.Windows;

/// What one dictation runs on: Whisper always (the backup), and Cohere first when its verified folder is given.
internal sealed record SpeechRoute(string WhisperModelPath, string WhisperLanguage, string? CohereFolder);
internal sealed record Transcript(string Text, SpeechEngine Engine);

internal sealed class Transcriber : IDisposable
{
    private static int Threads => Math.Max(1, Math.Min(Environment.ProcessorCount - 1, 6));
    // Cohere stays loaded between dictations. A dictation does not interrupt its native decode, so one gate serializes
    // load, decode and release. A dictation stops waiting at its time limit or on cancel while the decode it started
    // finishes on its own, and a dictation that finds the gate held runs on Whisper instead of queueing.
    private readonly EngineGate cohereGate = new();
    private CohereRecognizer? cohere;
    private readonly CohereHealth cohereHealth = new();
    private volatile bool quitting;
    public CohereHealth Health => cohereHealth;
    /// A load, warm-up, release or overrun decode holds Cohere; a dictation now runs on Whisper.
    internal bool CohereBusy => cohereGate.Busy;

    /// A WAV recording, through the one conversion both engines share.
    public Task<Transcript> TranscribeAsync(byte[] recording, SpeechRoute route, CancellationToken cancellation) =>
        TranscribeAsync(SpeechAudio.Mono16k(recording), route, cancellation, null);
    public Task<string> TranscribeAsync(byte[] recording, string modelPath, string language, CancellationToken cancellation) =>
        TranscribeAsync(SpeechAudio.Mono16k(recording), modelPath, language, cancellation);

    /// Both engines hear the same 16 kHz mono samples (SpeechAudio.Mono16k).
    /// Cohere first when the route has it and it has not failed; on a load or decode failure that dictation runs on
    /// Whisper. Failures are logged as fixed codes with the exception type only, never text. Cohere gets
    /// DictationDeadlines.CohereLimit; past it, or while an earlier decode still holds Cohere, Whisper transcribes the
    /// same samples. A Cohere result that arrives after this call stopped waiting for it goes to late.
    public async Task<Transcript> TranscribeAsync(float[] samples, SpeechRoute route, CancellationToken cancellation, Action<string>? late)
    {
        if (route.CohereFolder != null && cohereHealth.ShouldTry(route.CohereFolder))
        {
            try
            {
                string? text = await TranscribeCohereAsync(samples, route.CohereFolder, cancellation, late);
                if (text != null) return new(text, SpeechEngine.Cohere);
            }
            catch (Exception e) when (SpeechEngines.FallBackToWhisper(e, cancellation.IsCancellationRequested))
            {
                App.Log(e is CohereLoadException ? SpeechEngines.CohereLoadFailed : SpeechEngines.CohereDecodeFailed, e.InnerException ?? e);
            }
        }
        return new(await TranscribeAsync(samples, route.WhisperModelPath, route.WhisperLanguage, cancellation), SpeechEngine.Whisper);
    }

    /// Loads and warms Cohere ahead of the first dictation, off the UI thread, so that dictation does not wait for
    /// it. A load failure is logged and marks the folder failed, so English keeps running on Whisper.
    public Task PreloadCohereAsync(string folder) => Task.Run(async () =>
    {
        if (!cohereHealth.ShouldTry(folder)) return;
        await cohereGate.RunAsync(() =>
        {
            CohereRecognizer engine;
            try { engine = Load(folder); }
            catch (CohereLoadException e) { App.Log(SpeechEngines.CohereLoadFailed, e.InnerException ?? e); return; }
            // One short silent decode, like the Mac's load, so the first dictation does not pay for the engine's
            // first-run setup. A failure here drops the recognizer the same way a failed dictation decode does.
            try { engine.Transcribe(new float[SpeechAudio.SampleRate]); }
            catch (Exception e)
            {
                if (!quitting) { App.Log(SpeechEngines.CohereDecodeFailed, e); cohereHealth.DecodeFailed(folder); }
                try { engine.Dispose(); } catch { }
                cohere = null;
            }
        });
    });

    /// Frees the loaded Cohere model, for a switch away from English. Skipped while a decode still runs.
    public void ReleaseCohere() => cohereGate.TryRun(() => { cohere?.Dispose(); cohere = null; });

    /// For a quit, and final: a decode in hand gives up and the model is freed. A load in hand cannot be stopped, but what
    /// follows it can. Waits three seconds at most, so a very slow PC can still exit with the engine at work.
    public void StopCohere()
    {
        quitting = true;
        cohere?.Stop();
        cohereGate.TryRun(() => { cohere?.Dispose(); cohere = null; }, TimeSpan.FromSeconds(3));
    }

    /// Null when Cohere is busy or ran past its limit: the caller runs Whisper.
    private async Task<string?> TranscribeCohereAsync(float[] samples, string folder, CancellationToken cancellation, Action<string>? late)
    {
        int abandoned = 0;
        var run = await cohereGate.RunBoundedAsync(decoding =>
        {
            var engine = Load(folder);
            decoding();
            try { return engine.Transcribe(samples); }
            catch (Exception)
            {
                // The recognizer may be in a bad state: drop it, reload on the next dictation. A decode that already
                // ran out of time was counted then.
                if (Volatile.Read(ref abandoned) == 0) cohereHealth.DecodeFailed(folder);
                try { engine.Dispose(); } catch { }
                cohere = null;
                throw;
            }
        }, DictationDeadlines.CohereLoad, DictationDeadlines.CohereLimit(samples.Length / (double)SpeechAudio.SampleRate), cancellation, text =>
        {
            // Late: never a success that would clear the time-out, so a machine too slow for Cohere stops using it.
            if (!string.IsNullOrWhiteSpace(text)) late?.Invoke(text);
        });
        switch (run.Outcome)
        {
            case EngineOutcome.Completed: cohereHealth.Succeeded(folder); return run.Value!;
            case EngineOutcome.TimedOut:
                Interlocked.Exchange(ref abandoned, 1);
                // Counted like a failed decode: after MaximumDecodeFailures the folder is left to Whisper.
                cohereHealth.DecodeFailed(folder);
                App.Log(SpeechEngines.CohereTimedOut, new TimeoutException());
                return null;
            default: return null; // Busy: an earlier decode, a load or a release still holds Cohere.
        }
    }

    // Caller holds the gate.
    private CohereRecognizer Load(string folder)
    {
        if (cohere != null && string.Equals(cohere.Folder, folder, StringComparison.OrdinalIgnoreCase)) return cohere;
        cohere?.Dispose(); cohere = null;
        try { cohere = new CohereRecognizer(folder, Threads); }
        catch (Exception e) { cohereHealth.LoadFailed(folder); throw new CohereLoadException(e); }
        if (quitting) cohere.Stop(); // StopCohere ran while this loaded and had nothing to stop yet.
        return cohere;
    }

    private WhisperFactory? factory;
    private string? factoryPath;
    // A processor whose dispose did not finish may still run on its factory. Such a factory is kept alive,
    // never freed under it, when a language change selects another model file.
    private bool processorMayLinger;
    private readonly List<WhisperFactory> retained = [];
    public Task<string> TranscribeAsync(float[] samples, string modelPath, string language, CancellationToken cancellation) => Task.Run(async () =>
    {
        RuntimeOptions.RuntimeLibraryOrder = [RuntimeLibrary.Cpu, RuntimeLibrary.CpuNoAvx];
        if (factory != null && !string.Equals(factoryPath, modelPath, StringComparison.OrdinalIgnoreCase))
        {
            if (processorMayLinger) retained.Add(factory); else factory.Dispose();
            factory = null; factoryPath = null; processorMayLinger = false;
        }
        factory ??= WhisperFactory.FromPath(modelPath);
        factoryPath = modelPath;
        var processor = factory.CreateBuilder().WithLanguage(language).WithNoContext()
            .WithThreads(Threads).Build();
        try
        {
            var segments = new List<string>();
            await foreach (var segment in processor.ProcessAsync(samples, cancellation)) segments.Add(segment.Text);
            return WhisperText.Join(segments);
        }
        catch (Exception) when (cancellation.IsCancellationRequested)
        {
            throw new OperationCanceledException(cancellation); // A cancelled run reports a cancellation, not a failure.
        }
        finally
        {
            // A cancelled run can still hold the processor until the native abort lands. The synchronous
            // Dispose throws in that window, so dispose asynchronously and stop waiting after 5 s.
            try { await processor.DisposeAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(5)); } catch { processorMayLinger = true; }
        }
    }, cancellation);
    public void Dispose()
    {
        factory?.Dispose(); factory = null;
        StopCohere();
    }
}

/// Cohere could not be created for its folder. The dictation falls back to Whisper.
internal sealed class CohereLoadException(Exception inner) : Exception("Cohere did not load.", inner);
