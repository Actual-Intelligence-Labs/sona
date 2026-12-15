using System.Reflection;
using System.Runtime.InteropServices;
using Sona.Core;

namespace Sona.Windows;

/// Cohere Transcribe 2.0 nano through transcribe.cpp, the engine library of the Handy dictation app (the Mac uses the
/// same library). Created once for a verified model folder and kept loaded between dictations. One decode at a time:
/// the caller serializes. It uses no Windows-only API, so a Mac console can run the same code.
internal sealed class CohereRecognizer : IDisposable
{
    private IntPtr session;
    private volatile bool stopping;
    // The engine keeps this pointer for the life of the session, so the delegate must outlive it.
    private readonly AbortCallback abort;

    public string Folder { get; }

    public CohereRecognizer(string folder, int threads)
    {
        Folder = folder;
        abort = _ => stopping;
        // Read outside the engine, so a struct that does not match the library is refused instead of misread.
        if (transcribe_abi_struct_size(AbiSessionParams) != (nuint)Marshal.SizeOf<SessionParams>() ||
            transcribe_abi_struct_size(AbiRunParams) != (nuint)Marshal.SizeOf<RunParams>())
            throw new InvalidDataException("The speech engine is not the version Sona was built for.");
        transcribe_log_set(IntPtr.Zero, IntPtr.Zero); // Engine messages stay out of Sona's log.
        // The processor builds (AVX2, AVX-512 and so on) are separate files beside the library; this picks the best one.
        Check(transcribe_init_backends(LibraryFolder));
        transcribe_session_params_init(out var options);
        options.Threads = Math.Max(1, threads);
        Check(transcribe_open(Path.Combine(folder, SpeechModels.Cohere.Files[0].Name), IntPtr.Zero, ref options, out session));
        transcribe_set_abort_callback(session, abort, IntPtr.Zero);
    }

    /// 16 kHz mono float samples in, trimmed text out. A recording over 20 s is decoded in pieces cut at pauses
    /// (SpeechAudio.SpeechPieces) and the texts are joined with spaces.
    public string Transcribe(float[] samples)
    {
        ObjectDisposedException.ThrowIf(session == IntPtr.Zero, this);
        var texts = new List<string>();
        foreach (var (start, length) in SpeechAudio.SpeechPieces(samples))
        {
            string text = Decode(SpeechAudio.WithNoiseFloor(samples.AsSpan(start, length)));
            if (text.Length > 0) texts.Add(text);
        }
        return string.Join(' ', texts);
    }

    /// Makes a decode still running on another thread give up, so a quit can free the model. It throws
    /// OperationCanceledException. The engine looks between steps, so the first step of a piece, about a second of
    /// work or less on a fast PC, finishes first.
    public void Stop() => stopping = true;

    public void Dispose()
    {
        transcribe_session_free(session);
        session = IntPtr.Zero;
        GC.KeepAlive(abort);
    }

    private string Decode(float[] samples)
    {
        transcribe_run_params_init(out var options);
        IntPtr english = Marshal.StringToCoTaskMemUTF8("en");
        try
        {
            options.Language = english;
            int status = stopping ? 0 : transcribe_run(session, samples, samples.Length, ref options);
            if (stopping) throw new OperationCanceledException();
            Check(status);
            return (Marshal.PtrToStringUTF8(transcribe_full_text(session)) ?? "").Trim();
        }
        finally { Marshal.FreeCoTaskMem(english); }
    }

    private static void Check(int status)
    {
        if (status != 0) throw new InvalidOperationException($"The speech engine returned {status}.");
    }

    // The library and its processor builds sit in their own folder, away from Whisper's copies of the same code.
    internal static string LibraryFolder { get; set; } = Path.Combine(AppContext.BaseDirectory, "transcribe");
    private const string Library = "transcribe";
    static CohereRecognizer() => NativeLibrary.SetDllImportResolver(typeof(CohereRecognizer).Assembly, (name, assembly, path) =>
        name != Library ? IntPtr.Zero : NativeLibrary.Load(Path.Combine(LibraryFolder, OperatingSystem.IsWindows() ? "transcribe.dll" : "libtranscribe.dylib")));

    // transcribe.h, version 0.6.0. build.ps1 pins that release by SHA-256.
    private const int AbiSessionParams = 1, AbiRunParams = 2;

    [StructLayout(LayoutKind.Sequential)]
    private struct SessionParams
    {
        public ulong StructSize;
        public int Threads, KvType, ContextTokens;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RunParams
    {
        public ulong StructSize;
        public int Task, Timestamps, Punctuation, NumberStyle, Diarize;
        public IntPtr Language, TargetLanguage;
        [MarshalAs(UnmanagedType.I1)] public bool KeepSpecialTags;
        public IntPtr Family;
        public int DraftTokens;
        public IntPtr Vocabulary;
        public int VocabularyCount;
        public IntPtr Prompt, Prefix;
        public int TranscriptStyle;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    [return: MarshalAs(UnmanagedType.I1)]
    private delegate bool AbortCallback(IntPtr userData);

    [DllImport(Library)] private static extern nuint transcribe_abi_struct_size(int which);
    [DllImport(Library)] private static extern void transcribe_log_set(IntPtr callback, IntPtr userData);
    [DllImport(Library)] private static extern int transcribe_init_backends([MarshalAs(UnmanagedType.LPUTF8Str)] string folder);
    [DllImport(Library)] private static extern void transcribe_session_params_init(out SessionParams options);
    [DllImport(Library)] private static extern void transcribe_run_params_init(out RunParams options);
    [DllImport(Library)] private static extern int transcribe_open([MarshalAs(UnmanagedType.LPUTF8Str)] string path, IntPtr loadOptions, ref SessionParams options, out IntPtr session);
    [DllImport(Library)] private static extern void transcribe_set_abort_callback(IntPtr session, AbortCallback callback, IntPtr userData);
    [DllImport(Library)] private static extern int transcribe_run(IntPtr session, float[] samples, int count, ref RunParams options);
    [DllImport(Library)] private static extern IntPtr transcribe_full_text(IntPtr session);
    [DllImport(Library)] private static extern void transcribe_session_free(IntPtr session);
}
