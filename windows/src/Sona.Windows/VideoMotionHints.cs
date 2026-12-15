using System.Buffers;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Sona.Windows;

// One per recording, called on the preview dispatcher. These are places to
// review in the original movie, not classifications of gestures or expressions.
internal sealed class VideoMotionHints
{
    private const int Columns = 64, Rows = 36, Count = Columns * Rows;
    private readonly byte[] previous = new byte[Count];
    private readonly List<(double Time, int Score)> samples = new();
    private int width, height;

    public void Observe(BitmapSource frame, double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0 || (samples.Count > 0 && seconds <= samples[^1].Time)) return;
        int w = frame.PixelWidth, h = frame.PixelHeight;
        if (w < 1 || h < 1 || (long)w * h > 1920 * 1080) return;
        byte[] pixels = ArrayPool<byte>.Shared.Rent(w * h);
        try
        {
            var gray = frame.Format == PixelFormats.Gray8 ? frame : new FormatConvertedBitmap(frame, PixelFormats.Gray8, null, 0);
            gray.CopyPixels(pixels, w, 0);
            Span<byte> grid = stackalloc byte[Count];
            for (int y = 0; y < Rows; ++y)
            {
                int row = ((2 * y + 1) * h / (2 * Rows)) * w;
                for (int x = 0; x < Columns; ++x)
                    grid[y * Columns + x] = pixels[row + (2 * x + 1) * w / (2 * Columns)];
            }
            bool contiguous = w == width && h == height && samples.Count > 0 && seconds - samples[^1].Time <= 1.5;
            samples.Add((seconds, contiguous ? Score(grid) : 0));
            grid.CopyTo(previous);
            width = w;
            height = h;
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            // A skipped preview must never interrupt the recording.
            width = 0;
        }
        finally { ArrayPool<byte>.Shared.Return(pixels, clearArray: true); }
    }

    private int Score(ReadOnlySpan<byte> current)
    {
        // Median signed brightness change removes common exposure shifts.
        Span<int> histogram = stackalloc int[511];
        histogram.Clear();
        for (int i = 0; i < Count; ++i) histogram[current[i] - previous[i] + 255]++;
        int bias = -255, total = 0;
        while ((total += histogram[bias + 255]) < Count / 2) ++bias;

        // Require spatially clustered changes. Isolated sensor noise, camera
        // cuts and changes across most of the frame make poor time hints.
        Span<int> tiles = stackalloc int[8 * 6];
        tiles.Clear();
        int changed = 0, peak = 0, energy = 0;
        for (int i = 0; i < Count; ++i)
        {
            int delta = Math.Abs(current[i] - previous[i] - bias);
            if (delta < 18) continue;
            ++changed;
            int tile = i / (Columns * 6) * 8 + i % Columns / 8;
            peak = Math.Max(peak, ++tiles[tile]);
            energy += Math.Min(64, delta - 12);
        }
        return changed >= 12 && changed <= Count * 2 / 5 && peak >= 6 ? energy : 0;
    }

    public double[] Timestamps()
    {
        if (samples.Count < 2) return Array.Empty<double>();
        var peaks = samples.Where((sample, i) => i > 0 && sample.Score > samples[i - 1].Score &&
            (i + 1 == samples.Count || sample.Score >= samples[i + 1].Score))
            .OrderByDescending(sample => sample.Score).ToArray();
        var times = new List<double>(5);
        // Give every fifth of the clip a chance, then fill remaining places
        // from other distinct peaks when all the motion happened in one part.
        var buckets = new HashSet<int>();
        foreach (bool spread in new[] { true, false })
        {
            foreach (var peak in peaks)
            {
                if (times.Count == 5) break;
                if (times.Any(t => Math.Abs(t - peak.Time) < 1.2)) continue;
                int bucket = Math.Min(4, (int)(5 * peak.Time / samples[^1].Time));
                if (spread && !buckets.Add(bucket)) continue;
                times.Add(peak.Time);
            }
        }
        times.Sort();
        return times.ToArray();
    }

    // Synthetic grayscale and BGRA previews only. No files or capture devices.
    public static bool CheckSynthetic()
    {
        static BitmapSource Frame(int brightness, bool patch, bool color = false)
        {
            var pixels = new byte[Count];
            for (int i = 0; i < pixels.Length; ++i)
            {
                bool inside = i % Columns is >= 8 and < 16 && i / Columns is >= 18 and < 24;
                pixels[i] = (byte)(brightness + i % 30 + (patch && inside ? 100 : 0));
            }
            BitmapSource frame = BitmapSource.Create(Columns, Rows, 96, 96, PixelFormats.Gray8, null, pixels, Columns);
            if (color) frame = new FormatConvertedBitmap(frame, PixelFormats.Bgra32, null, 0);
            frame.Freeze();
            return frame;
        }
        var test = new VideoMotionHints();
        test.Observe(Frame(20, false), 0);
        test.Observe(Frame(90, false), 0.25);
        test.Observe(Frame(90, false), 0.5);
        if (test.Timestamps().Length != 0) return false;
        test.Observe(Frame(50, true), 0.75);
        test.Observe(Frame(50, true), 1);
        test.Observe(Frame(50, false), 1.25);
        if (!test.Timestamps().SequenceEqual(new[] { 0.75 })) return false;
        var longClip = new VideoMotionHints();
        var still = Frame(32, false, true);
        var moving = Frame(32, true, true);
        for (int i = 0; i <= 80; ++i) longClip.Observe(i % 8 == 2 ? moving : still, i * 0.25);
        return longClip.Timestamps().SequenceEqual(new[] { 0.5, 4.5, 8.5, 12.5, 16.5 });
    }
}
