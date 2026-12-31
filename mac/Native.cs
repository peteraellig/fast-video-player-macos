using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace CuePlayer;

/// <summary>The functions of libfvmac.dylib (native/*.mm) and where the libraries are.</summary>
internal static unsafe partial class Native
{
    private const string Lib = "fvmac";

    /// <summary>FFmpeg, OMT and libfvmac: Contents/Frameworks in the app; while developing (bin/run) next to the program.</summary>
    public static string LibFolder { get; } = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "../Frameworks")) is var f && Directory.Exists(f) ? f : AppContext.BaseDirectory;

    [ModuleInitializer]
    internal static void Init() => NativeLibrary.SetDllImportResolver(Assembly.GetExecutingAssembly(), (name, _, _) =>
    {
        var file = Path.Combine(LibFolder, name switch { Lib => "libfvmac.dylib", "libomt" => "libomt.dylib", "libvmx.dll" => "libvmx.dylib", _ => name });
        return File.Exists(file) ? NativeLibrary.Load(file) : IntPtr.Zero;
    });

    [DllImport(Lib)] private static extern void fv_free(IntPtr p);
    public static string? Take(IntPtr p) { if (p == IntPtr.Zero) return null; var s = Marshal.PtrToStringUTF8(p); fv_free(p); return s; }
    public static List<string> TakeList(IntPtr p) => JsonSerializer.Deserialize<List<string>>(Take(p) ?? "[]") ?? [];

    private const UnmanagedType U8 = UnmanagedType.LPUTF8Str;
    [DllImport(Lib)] public static extern void fv_init(delegate* unmanaged<IntPtr, void> message, delegate* unmanaged<IntPtr, void> log, delegate* unmanaged<IntPtr, void> open,
        delegate* unmanaged<int> mayQuit, delegate* unmanaged<IntPtr, byte**, long*, byte**, int> serve, delegate* unmanaged<IntPtr, void> run, delegate* unmanaged<IntPtr, void> screen);
    [DllImport(Lib)] public static extern void fv_run(int withWindow);
    [DllImport(Lib)] public static extern void fv_quit();
    [DllImport(Lib)] public static extern void fv_main(IntPtr context);
    [DllImport(Lib)] public static extern void fv_post([MarshalAs(U8)] string json);
    [DllImport(Lib)] public static extern void fv_script([MarshalAs(U8)] string text);
    [DllImport(Lib)] public static extern IntPtr fv_dropped();
    [DllImport(Lib)] public static extern int fv_ask([MarshalAs(U8)] string text, [MarshalAs(U8)] string buttons, int def, int warning);
    [DllImport(Lib)] public static extern IntPtr fv_open_files([MarshalAs(U8)] string title, [MarshalAs(U8)] string extensions, [MarshalAs(U8)] string folder, int several);
    [DllImport(Lib)] public static extern IntPtr fv_save_file([MarshalAs(U8)] string title, [MarshalAs(U8)] string extension, [MarshalAs(U8)] string folder, [MarshalAs(U8)] string name);
    [DllImport(Lib)] public static extern void fv_open_url([MarshalAs(U8)] string url);
    [DllImport(Lib)] public static extern void fv_no_nap();
    [DllImport(Lib)] public static extern int fv_realtime(double periodMs, double workMs, double limitMs);

    [DllImport(Lib)] public static extern int fv_image([MarshalAs(U8)] string path, int w, int h, byte* bgrx);
    [DllImport(Lib)] public static extern int fv_jpeg([MarshalAs(U8)] string path, byte* bgrx, int w, int h, double quality);

    [DllImport(Lib)] public static extern IntPtr fv_audio_devices();
    [DllImport(Lib)] public static extern IntPtr fv_audio_open([MarshalAs(U8)] string uid, out int error);
    [DllImport(Lib)] public static extern void fv_audio_write(IntPtr h, float* left, float* right, int n);
    [DllImport(Lib)] public static extern void fv_audio_close(IntPtr h);

    [DllImport(Lib)] public static extern IntPtr fv_gpu_name();
    [DllImport(Lib)] public static extern IntPtr fv_convert_create(int w, int h);
    [DllImport(Lib)] public static extern void fv_convert_destroy(IntPtr c);
    [DllImport(Lib)] public static extern int fv_convert_takes(IntPtr pixels);
    [DllImport(Lib)] public static extern int fv_convert_pixels(IntPtr c, IntPtr pixels, int w, int h, int full, IntPtr dst, int x0, int y0, int fw, int fh);
    [DllImport(Lib)] public static extern int fv_convert_planes(IntPtr c, byte** planes, int* lines, int w, int h, int sx, int sy, int bytes, float mul, int full, int pairs,
        IntPtr dst, int x0, int y0, int fw, int fh);

    [DllImport(Lib)] public static extern IntPtr fv_screens();
    [DllImport(Lib)] public static extern IntPtr fv_hdmi_open(uint display, [MarshalAs(U8)] string name, int w, int h, double hz);
    [DllImport(Lib)] public static extern void fv_hdmi_send(IntPtr h, IntPtr pic);
    [DllImport(Lib)] public static extern void fv_hdmi_status(IntPtr h, out int state, out double hz, out int presented, out int repeated, out int dropped);
    [DllImport(Lib)] public static extern uint fv_hdmi_center(IntPtr h);
    [DllImport(Lib)] public static extern void fv_hdmi_close(IntPtr h);

    [DllImport(Lib)] public static extern IntPtr fv_sdi_ports();
    [DllImport(Lib)] public static extern int fv_sdi_supports([MarshalAs(U8)] string port, int w, int h, int n, int d, int interlaced);
    [DllImport(Lib)] public static extern IntPtr fv_sdi_open([MarshalAs(U8)] string port, int w, int h, int n, int d, int interlaced, int channels, out IntPtr text);
    [DllImport(Lib)] public static extern int fv_sdi_wait(IntPtr h, int ms);
    [DllImport(Lib)] public static extern IntPtr fv_sdi_video(IntPtr h, IntPtr pic);
    [DllImport(Lib)] public static extern void fv_sdi_audio(IntPtr h, float* planar, int channels, int n);
    [DllImport(Lib)] public static extern void fv_sdi_counts(IntPtr h, out int late, out int dropped);
    [DllImport(Lib)] public static extern void fv_sdi_close(IntPtr h);
}
