using System.Text.Json;

namespace CuePlayer;

// The outputs and picture helpers that Windows has in classes of the same name, here on top of libfvmac.dylib.

/// <summary>Full-screen output on a second monitor (native/hdmi.mm). The id of a monitor is its UUID.</summary>
internal sealed class HdmiOutput : IDisposable
{
    public sealed record ScreenInfo(string Id, string Name, uint Display, bool Main);

    private static List<ScreenInfo> All()
    {
        using var d = JsonDocument.Parse(Native.Take(Native.fv_screens()) ?? "[]");
        return d.RootElement.EnumerateArray().Select(s => new ScreenInfo(s.GetProperty("id").GetString()!, s.GetProperty("name").GetString()!,
            s.GetProperty("display").GetUInt32(), s.GetProperty("main").GetBoolean())).ToList();
    }

    /// <summary>All monitors except the one with the control window (a display number).</summary>
    public static List<ScreenInfo> Screens(string? exceptDisplay) => All().Where(s => s.Display.ToString() != exceptDisplay).ToList();
    public static string? MainScreen() => All().FirstOrDefault(s => s.Main)?.Display.ToString();

    private readonly object _life = new();
    private IntPtr _h;
    private readonly bool _everyRefresh;
    public string Name { get; }
    public volatile bool GrabCenter;
    public volatile string CenterPixel = "";

    public HdmiOutput(string id, OutputFormat fmt)
    {
        var s = All().FirstOrDefault(x => x.Id == id) ?? throw new InvalidOperationException("monitor not found");
        // 50p, 25p and 1080i50 want 50 Hz; 59.94 / 60 their own rate
        double rate = fmt.RateN / (double)fmt.RateD;
        _everyRefresh = !fmt.Interlaced && rate >= 40;
        int cut = s.Name.LastIndexOf(" (", StringComparison.Ordinal);
        Name = cut > 0 ? s.Name[..cut] : s.Name;
        _h = Native.fv_hdmi_open(s.Display, Name, fmt.Width, fmt.Height, _everyRefresh ? rate : rate * 2);
        if (_h == IntPtr.Zero) throw new InvalidOperationException("no GPU for this monitor");
    }

    private (int state, double hz, int presented, int repeated, int dropped) Read()
    {
        lock (_life)
        {
            if (_h == IntPtr.Zero) return default;
            Native.fv_hdmi_status(_h, out var s, out var hz, out var p, out var r, out var d);
            return (s, hz, p, r, d);
        }
    }
    public string Status => Read() switch { (0, _, _, _, _) => "starting", (2, _, _, _, _) => "monitor gone", var (_, hz, _, _, _) => $"on, {hz:0.##} Hz" };
    public int Presented => Read().presented;
    public int Repeated => _everyRefresh ? Read().repeated : 0;   // 25 pictures/s: every other refresh repeats on purpose
    public int Dropped => Read().dropped;

    public void Send(IntPtr pic)
    {
        Native.fv_hdmi_send(_h, pic);
        if (!GrabCenter || _grabbing) return;
        _grabbing = true;
        _ = Task.Run(() => { CenterPixel = $"BGRA {Native.fv_hdmi_center(_h):X8}"; GrabCenter = false; _grabbing = false; });
    }
    private volatile bool _grabbing;

    public void Dispose() { lock (_life) { if (_h != IntPtr.Zero) Native.fv_hdmi_close(_h); _h = IntPtr.Zero; } }
}

/// <summary>One DeckLink / UltraStudio port (native/sdi.mm); its clock paces the output thread, as on Windows.</summary>
internal sealed unsafe class SdiOutput : IDisposable
{
    private readonly object _life = new();
    private IntPtr _h;
    public string PortName { get; }
    public static List<string> Ports() => Native.TakeList(Native.fv_sdi_ports());

    /// <summary>Can the port send this format? Null = no device at all.</summary>
    public static bool? Supports(string port, OutputFormat f) => Native.fv_sdi_supports(port, f.Width, f.Height, f.RateN, f.RateD, f.Interlaced ? 1 : 0) switch { 1 => true, 0 => false, _ => null };

    public SdiOutput(string port, OutputFormat f, int channels)
    {
        _h = Native.fv_sdi_open(port, f.Width, f.Height, f.RateN, f.RateD, f.Interlaced ? 1 : 0, channels, out var text);
        PortName = Native.Take(text) ?? "";
        if (_h == IntPtr.Zero) throw new InvalidOperationException(PortName);
    }

    public bool WaitFree(int ms) => Native.fv_sdi_wait(_h, ms) != 0;
    public void SendVideo(IntPtr pic) { if (Native.Take(Native.fv_sdi_video(_h, pic)) is { } error) throw new InvalidOperationException(error); }
    public void SendAudio(float[] planar, int channels, int n) { fixed (float* p = planar) Native.fv_sdi_audio(_h, p, channels, n); }

    private (int late, int dropped) Counts() { lock (_life) { if (_h == IntPtr.Zero) return default; Native.fv_sdi_counts(_h, out var l, out var d); return (l, d); } }
    public int Late => Counts().late;
    public int Dropped => Counts().dropped;
    public void Dispose() { lock (_life) { if (_h != IntPtr.Zero) Native.fv_sdi_close(_h); _h = IntPtr.Zero; } }
}

/// <summary>Local listening on a sound device of the Mac (native/audio.mm): the first two channels of the output sound.</summary>
internal sealed unsafe class AudioMonitor : IDisposable
{
    private readonly object _life = new();
    private IntPtr _h;
    public string DeviceName { get; }

    /// <summary>Playback devices (id, name), the default one first.</summary>
    public static List<(string id, string name)> Devices()
    {
        using var d = JsonDocument.Parse(Native.Take(Native.fv_audio_devices()) ?? "[]");
        return d.RootElement.EnumerateArray().Select(x => (x.GetProperty("id").GetString()!, x.GetProperty("name").GetString()!)).ToList();
    }

    public AudioMonitor(string id)
    {
        DeviceName = Devices().FirstOrDefault(d => d.id == id).name ?? id;
        _h = Native.fv_audio_open(id, out int error);
        if (_h == IntPtr.Zero) throw new InvalidOperationException($"the sound device did not open ({error})");
    }

    public void Write(float[] planar, int channels, int n)
    {
        lock (_life) if (_h != IntPtr.Zero) fixed (float* p = planar) Native.fv_audio_write(_h, p, channels > 1 ? p + n : p, n);
    }
    public void Dispose() { lock (_life) { if (_h != IntPtr.Zero) Native.fv_audio_close(_h); _h = IntPtr.Zero; } }
}

/// <summary>The GPU for pictures (Metal, native/convert.mm); takes the place of the Vulkan class of the Windows version.</summary>
internal sealed unsafe class GpuVideo
{
    public static readonly object Lock = new();
    public FFmpeg.AutoGen.AVBufferRef* Device = null;   // Windows only (decoding with Vulkan)
    private static readonly Lazy<GpuVideo?> One = new(() =>
    {
        var name = Native.Take(Native.fv_gpu_name());
        if (name == null) return null;
        Log.Write("Metal ready on " + name);
        return new GpuVideo();
    });
    public static GpuVideo? Get() => One.Value;

    public sealed class Converter : IDisposable
    {
        private IntPtr _c;
        public Converter(GpuVideo g, int w, int h) { _c = Native.fv_convert_create(w, h); if (_c == IntPtr.Zero) throw new InvalidOperationException("Metal did not start"); }

        /// <summary>Can the GPU read this VideoToolbox picture where it is?</summary>
        public bool Takes(IntPtr pixels) => Native.fv_convert_takes(pixels) != 0;

        public void PixelBufferToUyvy(IntPtr pixels, int w, int h, bool full, IntPtr dst, PictureFit f)
        {
            if (Native.fv_convert_pixels(_c, pixels, w, h, full ? 1 : 0, dst, f.X0, f.Y0, f.FW, f.FH) == 0) throw new InvalidOperationException("Metal conversion failed");
        }
        public void PlanarToUyvy(byte* p0, byte* p1, byte* p2, int l0, int l1, int l2, int w, int h, int cwShift, int chShift, int bytes, float mul, bool full, bool nv, IntPtr dst, PictureFit f)
        {
            byte** p = stackalloc byte*[3]; int* l = stackalloc int[3];
            p[0] = p0; p[1] = p1; p[2] = p2; l[0] = l0; l[1] = l1; l[2] = l2;
            if (Native.fv_convert_planes(_c, p, l, w, h, cwShift, chShift, bytes, mul, full ? 1 : 0, nv ? 1 : 0, dst, f.X0, f.Y0, f.FW, f.FH) == 0) throw new InvalidOperationException("Metal conversion failed");
        }
        public void ToUyvy(FFmpeg.AutoGen.AVFrame* f, IntPtr dst, PictureFit fit) => throw new NotSupportedException();
        public void Dispose() { if (_c != IntPtr.Zero) Native.fv_convert_destroy(_c); _c = IntPtr.Zero; }
    }
}

/// <summary>A still picture as a "ring" with one picture that is handed out for any play position (see the Windows StillVideo).</summary>
internal sealed unsafe class StillVideo : RingVideo
{
    private readonly string _path;
    public StillVideo(string path, OutputFormat output) : base(output) { _path = path; Start("still picture", Load); }

    private void Load()
    {
        try
        {
            int w = _out.Width, h = _out.Height;
            var bgrx = new byte[w * h * 4];
            fixed (byte* src = bgrx)
            {
                if (Native.fv_image(_path, w, h, src) == 0) { Error = "picture could not be read"; Log.Write($"still {_path}: {Error}"); return; }
                byte* s = src, dst = (byte*)_slot[0];
                Parallel.For(0, h, PictureScaler.Rows, row =>
                {
                    byte* p = s + (long)row * w * 4, d = dst + (long)row * w * 2;
                    for (int x = 0; x + 1 < w; x += 2, p += 8, d += 4)
                    {
                        float b0 = p[0], g0 = p[1], r0 = p[2], b1 = p[4], g1 = p[5], r1 = p[6];
                        float r = (r0 + r1) * 0.5f, g = (g0 + g1) * 0.5f, b = (b0 + b1) * 0.5f;
                        // BT.709 limited range, 8 bit
                        d[0] = Clamp(128f - 0.1006f * r - 0.3386f * g + 0.4392f * b);
                        d[1] = Clamp(16f + 0.1826f * r0 + 0.6142f * g0 + 0.0620f * b0);
                        d[2] = Clamp(128f + 0.4392f * r - 0.3989f * g - 0.0403f * b);
                        d[3] = Clamp(16f + 0.1826f * r1 + 0.6142f * g1 + 0.0620f * b1);
                    }
                });
            }
            lock (_sync) { _slotFrame[0] = 0; _next = 1; }
            RaiseFirstPicture();
        }
        catch (Exception e) { Error = "still picture failed: " + e.Message; Log.Write($"still {_path}: {e.Message}"); }
    }
    public override bool HasPictureAt(long ms) => HasPicture;
    private static byte Clamp(float v) => (byte)Math.Clamp((int)(v + 0.5f), 0, 255);
}

/// <summary>Small first pictures for the cue list: 160x90 JPEG in the data folder, named after the file, its time and size.</summary>
internal static unsafe class Thumbs
{
    public const int Width = 160, Height = 90;
    public static readonly string Folder = Path.Combine(ShowStore.Folder, "thumbs");

    public static string NameFor(string path)
    {
        var fi = new FileInfo(path);
        return Convert.ToHexString(System.Security.Cryptography.SHA1.HashData(System.Text.Encoding.UTF8.GetBytes($"{path}|{fi.LastWriteTimeUtc.Ticks}|{fi.Length}")))[..16] + ".jpg";
    }
    public static bool Exists(string? name) => !string.IsNullOrEmpty(name) && File.Exists(Path.Combine(Folder, name));

    /// <summary>A UYVY picture of exactly Width x Height (BT.709 limited range) as JPEG.</summary>
    public static bool SaveUyvy(IntPtr uyvy, string name)
    {
        try
        {
            Directory.CreateDirectory(Folder);
            var pic = new byte[Width * Height * 4];
            byte* s = (byte*)uyvy;
            for (int y = 0, o = 0; y < Height; y++)
                for (int x = 0; x < Width; x++, o += 4)
                {
                    byte* row = s + y * Width * 2;
                    int u = row[(x & ~1) * 2] - 128, v = row[(x & ~1) * 2 + 2] - 128, yy = row[x * 2 + 1] - 16;
                    pic[o] = (byte)Math.Clamp((int)(1.164 * yy + 2.112 * u), 0, 255);
                    pic[o + 1] = (byte)Math.Clamp((int)(1.164 * yy - 0.213 * u - 0.533 * v), 0, 255);
                    pic[o + 2] = (byte)Math.Clamp((int)(1.164 * yy + 1.793 * v), 0, 255);
                }
            var file = Path.Combine(Folder, name);
            fixed (byte* p = pic) if (Native.fv_jpeg(file + ".tmp", p, Width, Height, 0.85) == 0) throw new IOException("JPEG not written");
            File.Move(file + ".tmp", file, true);
            return true;
        }
        catch (Exception e) { Log.Write("thumbnail failed: " + e.Message); return false; }
    }

    /// <summary>A UYVY picture of any size scaled to fit Width x Height (nearest pixel, black bars), then saved.</summary>
    public static bool SaveUyvyScaled(IntPtr src, int w, int h, string name)
    {
        var dst = new uint[Width * Height / 2];
        Array.Fill(dst, 0x10801080u);
        double scale = Math.Min(Width / (double)w, Height / (double)h);
        int fw = (int)(w * scale) & ~1, fh = (int)(h * scale), x0 = ((Width - fw) / 2) & ~1, y0 = (Height - fh) / 2;
        for (int y = 0; y < fh; y++)
        {
            uint* row = (uint*)((byte*)src + (long)Math.Min(h - 1, (int)(y / scale)) * w * 2);
            for (int x = 0; x < fw / 2; x++) dst[(y0 + y) * Width / 2 + x0 / 2 + x] = row[Math.Min(w / 2 - 1, (int)(x * 2 / scale) / 2)];
        }
        fixed (uint* p = dst) return SaveUyvy((IntPtr)p, name);
    }

    /// <summary>Removes thumbnails no cue uses any more.</summary>
    public static void Clean(IEnumerable<string?> inUse)
    {
        try
        {
            if (!Directory.Exists(Folder)) return;
            var keep = new HashSet<string>(inUse.Where(n => !string.IsNullOrEmpty(n))!, StringComparer.OrdinalIgnoreCase);
            foreach (var f in Directory.GetFiles(Folder, "*.jpg"))
                if (!keep.Contains(Path.GetFileName(f)) && File.GetLastWriteTimeUtc(f) < DateTime.UtcNow.AddDays(-30)) File.Delete(f);
        }
        catch { }
    }
}

/// <summary>macOS must not slow the player down: no App Nap, no sleep of the Mac, exact timers.</summary>
internal static class ProcessTuning
{
    public static void Apply() => Native.fv_no_nap();
    /// <summary>The calling thread gets the CPU on the spot when it is due (the output thread: a picture every 16-40 ms).</summary>
    public static void OutputThread() { int e = Native.fv_realtime(16, 6, 12); if (e != 0) Log.Write($"output thread without a time constraint ({e})"); }
}
