using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using Sona.Core;

namespace Sona.Windows;

// One dictation shortcut and an optional video shortcut. Retired command bindings stay inert.
// The Mac's gesture for both kinds of shortcut (DictationGesture): the low-level hook sees each press and release.
// A chord is also registered with RegisterHotKey, which reserves it and keeps its key from the focused app, as before.
internal sealed class HotkeyService : IDisposable
{
    private const int Id = 0x534F;
    private const int VideoId = Id + 1;
    private Shortcut? video;
    private VideoGesture videoGesture = new(false);
    private bool holdVideo;
    public event Action<VideoAction>? Video;
    private readonly HwndSource source = new(new HwndSourceParameters("Sona shortcut receiver") { Width = 0, Height = 0, ParentWindow = new nint(-3) });
    private readonly Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
    private volatile bool enabled;
    private readonly bool allowSyntheticForTests;
    private Shortcut shortcut = new();
    private volatile ShortcutHook? hook;
    // Shared by the hook thread and WM_HOTKEY on this one, always under gate. A reset bumps epoch, so events queued
    // before it are dropped (the Mac's HotKeyMonitor generation).
    private readonly object gate = new();
    private DictationGesture gesture = new();
    private int epoch;
    /// The gesture, and when its key moved (Environment.TickCount64).
    public event Action<DictationGestureEvent, long>? Gesture;

    public HotkeyService(bool allowSyntheticForTests = false)
    {
        this.allowSyntheticForTests = allowSyntheticForTests;
        source.AddHook(Message);
    }
    public void Configure(Shortcut value) => ConfigureShortcuts(value, null, false);
    public void ConfigureShortcuts(Shortcut value, Shortcut? camera, bool hold)
    {
        var old = shortcut; bool wasEnabled = enabled;
        var oldVideo = video; bool oldHold = holdVideo;
        Disable();
        try
        {
            if (!value.IsValid) throw new ArgumentException("Choose a supported shortcut.");
            if (camera != null && !ShortcutPolicy.VideoAllowed(camera, value))
                throw new ArgumentException("Choose a separate video shortcut.");
            shortcut = value;
            lock (gate) { gesture = new(); video = camera; holdVideo = hold; videoGesture = new(hold); epoch++; }
            if (!value.IsModifierOnly && !Native.RegisterHotKey(source.Handle, Id, value.Modifiers | 0x4000, (uint)value.VirtualKey))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "This shortcut is already used or reserved by Windows. Choose another.");
            if (camera is { IsModifierOnly: false } && !Native.RegisterHotKey(source.Handle, VideoId, camera.Modifiers | 0x4000, (uint)camera.VirtualKey))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "This video shortcut is already in use. Choose another.");
            try { hook = ShortcutHook.Start(value, allowSyntheticForTests, this); }
            // Without the hook a chord still starts and stops dictation as a tap, through WM_HOTKEY.
            catch (Win32Exception) when (!value.IsModifierOnly && camera == null) { }
            enabled = true;
        }
        catch
        {
            Disable(); shortcut = old; video = oldVideo; holdVideo = oldHold;
            if (wasEnabled) { try { ConfigureShortcuts(old, oldVideo, oldHold); } catch { throw new InvalidOperationException("The new shortcut failed and the previous shortcut could not be restored. Reopen Settings to choose an available key."); } }
            throw;
        }
    }
    public void Disable()
    {
        enabled = false;
        lock (gate) { gesture.Reset(); videoGesture.Reset(); epoch++; }
        Native.UnregisterHotKey(source.Handle, Id);
        Native.UnregisterHotKey(source.Handle, VideoId);
        var old = hook; hook = null;
        old?.Dispose();
    }
    /// Windows silently removes a low-level hook it once timed out, and an app cannot detect that, so the
    /// hook is installed afresh after each dictation, on unlock and on resume (and every minute).
    /// Safe from any thread.
    public void Rearm() => hook?.Rearm();
    /// The dictation ended or was declined (the Mac's resetGesture): the next press begins afresh, and the release
    /// of a press still held does nothing.
    public void ResetGesture() { lock (gate) { gesture.Reset(); videoGesture.Reset(); epoch++; } }
    private nint Message(nint window, int message, nint wParam, nint lParam, ref bool handled)
    {
        // Reserve a chord but never start a camera from a posted message.
        if (message == Native.WmHotkey && wParam.ToInt32() == VideoId) { handled = true; return 0; }
        if (message == Native.WmHotkey && wParam.ToInt32() == Id)
        {
            handled = true;
            // A press the hook did not see means Windows dropped the hook.
            if (enabled && Route(null, Step.Registered, Environment.TickCount64, false)) Rearm();
        }
        return 0;
    }
    private enum Step { Down, Up, OtherKey, Registered }
    /// Called on the hook thread and on this one. Events are queued while locked, so they reach the app in the order
    /// the keys moved, and only while the epoch that produced them is current. A replaced hook's late callback is ignored.
    private bool Route(ShortcutHook? from, Step step, long milliseconds, bool clean)
    {
        lock (gate)
        {
            if (from != null && from != hook) return false;
            var result = step switch
            {
                Step.Down => gesture.Down(milliseconds, clean),
                Step.Up => gesture.Up(milliseconds),
                Step.OtherKey => gesture.OtherKey(),
                _ => gesture.Registered()
            };
            if (result == DictationGestureEvent.None) return false;
            int expected = epoch;
            dispatcher.BeginInvoke(() =>
            {
                bool current; lock (gate) current = expected == epoch;
                if (enabled && current) Gesture?.Invoke(result, milliseconds);
            });
            return true;
        }
    }
    private void Rehooked(ShortcutHook from)
    {
        lock (gate) if (from == hook) { gesture.Rehooked(); videoGesture.Reset(); }
    }
    private void QueueVideo(VideoAction action)
    {
        if (action == VideoAction.None) return;
        int expected = epoch;
        dispatcher.BeginInvoke(() =>
        {
            lock (gate) if (!enabled || epoch != expected) return;
            Video?.Invoke(action);
        });
    }
    private async Task CheckHoldAsync(VideoGesture current, int generation, int key)
    {
        await Task.Delay(VideoGesture.Delay + 20).ConfigureAwait(false);
        lock (gate)
        {
            if (!enabled || current != videoGesture || !Native.Held(key)) return;
            QueueVideo(current.Tick(generation, Environment.TickCount64));
        }
    }
    // A modifier pressed in the middle of a selection, drag or keypress isn't a tap.
    // Sample only on a candidate shortcut, and retain no key identities.
    private static bool OtherInputHeld()
    {
        for (int key = 1; key <= 254; ++key)
        {
            if (key is 0x10 or 0x11 or 0x12 or 0x5B or 0x5C or >= 0xA0 and <= 0xA5) continue;
            if (!DictationGesture.IgnoredKey(key) && Native.Held(key)) return true;
        }
        return false;
    }
    private bool RouteVideo(ShortcutHook from, int key, bool down, bool up)
    {
        lock (gate)
        {
            if (!enabled || hook != from || video is not { } binding) return false;
            if (key != binding.VirtualKey)
            {
                if (down && !DictationGesture.IgnoredKey(key)) QueueVideo(videoGesture.Interrupt(key == 0x1B));
                return false;
            }
            long at = Environment.TickCount64;
            if (down)
            {
                if (Native.Held(key)) return !binding.IsModifierOnly && videoGesture.Captured;
                if (videoGesture.DownNow) videoGesture.Reset(); // Missed release in another desktop.
                bool clean = DictationGesture.Clean(binding, Native.Held) && !OtherInputHeld()
                    && (key != 0xA5 || Native.StandardUsLayout());
                if (videoGesture.Press(at, clean))
                    _ = CheckHoldAsync(videoGesture, videoGesture.Generation, key);
            }
            if (up) QueueVideo(videoGesture.Release(at));
            return false;
        }
    }
    /// The shortcut key is already down and its press is live, so this key down is auto-repeat that belongs to Sona.
    private bool LiveRepeat(ShortcutHook from) { lock (gate) return from == hook && gesture.Held && gesture.KeyDown; }
    public static string Label(Shortcut value)
    {
        var parts = new List<string>();
        if ((value.Modifiers & 2) != 0) parts.Add("Ctrl");
        if ((value.Modifiers & 1) != 0) parts.Add("Alt");
        if ((value.Modifiers & 4) != 0) parts.Add("Shift");
        if ((value.Modifiers & 8) != 0) parts.Add("Win");
        parts.Add(KeyInterop.KeyFromVirtualKey(value.VirtualKey).ToString());
        return string.Join(" + ", parts);
    }
    public void Dispose() { Disable(); source.RemoveHook(Message); source.Dispose(); }

    /// The shortcut's WH_KEYBOARD_LL hook, installed on and serviced by its own thread with its own message
    /// loop. Windows calls a low-level hook through the installing thread's message loop and silently removes
    /// it after a timeout, so it must never wait behind the WPF thread (clipboard, audio device and panel
    /// work), and every keystroke on the system would wait with it. The Mac event tap runs on its own thread
    /// for the same reason (Sources/Murmur/HotKeyMonitor.swift). It swallows only a chord key's auto-repeat during a
    /// live press, as the Mac's event tap does, so letting go of the modifiers first never types into the field.
    private sealed class ShortcutHook : IDisposable
    {
        private const uint WmQuit = 0x0012, WmTimer = 0x0113, WmRearm = 0x8001; // WM_APP + 1.
        private const uint RearmEveryMs = 60_000, RetryMs = 250;
        private readonly Shortcut shortcut;
        private readonly bool allowSynthetic;
        private readonly HotkeyService owner;
        private readonly Native.HookProc proc; // Rooted for as long as the hook can call it.
        private readonly Native.HookProc pointerProc;
        private nint pointer;
        private static readonly Func<int, bool> Held = Native.Held;
        private readonly ManualResetEventSlim started = new();
        private readonly Thread thread;
        private readonly object gate = new();
        private uint threadId;
        private bool disposed;
        private nint hook;
        private nuint retry;
        private int startError;

        private ShortcutHook(Shortcut shortcut, bool allowSynthetic, HotkeyService owner)
        {
            this.shortcut = shortcut; this.allowSynthetic = allowSynthetic; this.owner = owner;
            proc = Callback;
            pointerProc = Pointer;
            thread = new Thread(Run) { IsBackground = true, Name = "Sona shortcut hook" };
        }

        public static ShortcutHook Start(Shortcut shortcut, bool allowSynthetic, HotkeyService owner)
        {
            var hook = new ShortcutHook(shortcut, allowSynthetic, owner);
            hook.thread.Start();
            if (!hook.started.Wait(TimeSpan.FromSeconds(3)) || hook.startError != 0)
            {
                int error = hook.startError;
                hook.Dispose();
                throw new Win32Exception(error, "Windows could not listen for this modifier. Choose a chord instead.");
            }
            return hook;
        }

        public void Rearm()
        {
            lock (gate) if (threadId != 0 && !disposed) PostThreadMessage(threadId, WmRearm, 0, 0);
        }

        public void Dispose()
        {
            lock (gate) { disposed = true; if (threadId != 0) PostThreadMessage(threadId, WmQuit, 0, 0); }
            // The thread only runs short hook callbacks; a stuck one is a background thread and cannot keep Sona alive.
            if (thread.IsAlive && Thread.CurrentThread != thread) thread.Join(TimeSpan.FromSeconds(1));
        }

        private void Run()
        {
            PeekMessage(out _, 0, 0, 0, 0); // Creates this thread's message queue before anyone posts to it.
            hook = Install();
            if (hook == 0) { startError = Marshal.GetLastWin32Error(); if (startError == 0) startError = -1; started.Set(); return; }
            lock (gate)
            {
                if (disposed) { Uninstall(); started.Set(); return; }
                threadId = GetCurrentThreadId();
            }
            started.Set();
            nuint every = SetTimer(0, 0, RearmEveryMs, 0);
            try
            {
                while (GetMessage(out var message, 0, 0, 0) > 0)
                    if (message.Id is WmRearm or WmTimer) RequestRearm();
            }
            finally
            {
                lock (gate) threadId = 0;
                if (every != 0) KillTimer(0, every);
                if (retry != 0) KillTimer(0, retry);
                Uninstall();
            }
        }

        private nint Install()
        {
            var keyboard = Native.SetWindowsHookEx(Native.WhKeyboardLl, proc, Native.GetModuleHandle(null), 0);
            if (keyboard != 0 && owner.video?.IsModifierOnly == true)
            {
                pointer = Native.SetWindowsHookEx(Native.WhMouseLl, pointerProc, Native.GetModuleHandle(null), 0);
                if (pointer == 0) { Native.UnhookWindowsHookEx(keyboard); return 0; }
            }
            return keyboard;
        }
        private void Uninstall()
        {
            if (pointer != 0) Native.UnhookWindowsHookEx(pointer);
            if (hook != 0) Native.UnhookWindowsHookEx(hook);
            pointer = hook = 0;
        }
        // Disarm modifier-clicks and scrolling without reading coordinates.
        private nint Pointer(int code, nint message, nint data)
        {
            if (code >= 0 && message.ToInt32() is 0x201 or 0x204 or 0x207 or 0x20A or 0x20B or 0x20E)
                owner.RouteVideo(this, -1, true, false);
            return Native.CallNextHookEx(pointer, code, message, data);
        }

        // Never re-hook in the middle of a press: the release would arrive without its press and the gesture would be lost.
        private void RequestRearm()
        {
            if (Native.AnyModifierHeld() || Native.Held(shortcut.VirtualKey) || (owner.video is { } video && Native.Held(video.VirtualKey)))
            {
                if (retry == 0) retry = SetTimer(0, 0, RetryMs, 0);
                return;
            }
            if (retry != 0) { KillTimer(0, retry); retry = 0; }
            Uninstall();
            owner.Rehooked(this);
            hook = Install();
            // A failed install is retried on the next request; the minute timer keeps requesting.
        }

        private nint Callback(int code, nint wParam, nint data)
        {
            if (code >= 0 && (allowSynthetic || (Marshal.ReadInt32(data, 8) & 0x10) == 0))
            {
                int message = wParam.ToInt32(), pressed = Marshal.ReadInt32(data);
                bool down = message is Native.WmKeydown or Native.WmSyskeydown;
                bool up = message is Native.WmKeyup or Native.WmSyskeyup;
                if (owner.video != null && owner.RouteVideo(this, pressed, down, up)) return 1;
                // Only key downs of other keys count: a chord's modifiers come up in any order at the end of a hold.
                // Volume, media and launch keys never count: on the Mac they are not key presses at all.
                if (pressed != shortcut.VirtualKey) { if (down && !DictationGesture.IgnoredKey(pressed)) owner.Route(this, Step.OtherKey, 0, false); }
                else if (down)
                {
                    // Never the first down (RegisterHotKey needs it) and never a key up (that would leave the key stuck).
                    // A low-level hook runs before Windows updates the key's async state, so Held reads the state before
                    // this down: true only for a real auto-repeat. A fresh press after a release the hook never saw (an
                    // elevated window had focus) reads up and is not swallowed, even though the gesture still thinks it is down.
                    bool swallow = !shortcut.IsModifierOnly && Held(shortcut.VirtualKey) && owner.LiveRepeat(this);
                    owner.Route(this, Step.Down, Environment.TickCount64, DictationGesture.Clean(shortcut, Held));
                    if (swallow) return 1;
                }
                else if (up) owner.Route(this, Step.Up, Environment.TickCount64, false);
            }
            return Native.CallNextHookEx(hook, code, wParam, data);
        }

        [DllImport("user32.dll")] private static extern int GetMessage(out Native.Message message, nint window, uint min, uint max);
        [DllImport("user32.dll")] private static extern bool PeekMessage(out Native.Message message, nint window, uint min, uint max, uint remove);
        [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint thread, uint message, nuint wParam, nint lParam);
        [DllImport("user32.dll")] private static extern nuint SetTimer(nint window, nuint id, uint elapse, nint callback);
        [DllImport("user32.dll")] private static extern bool KillTimer(nint window, nuint id);
        [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    }
}
