using System.Collections.Concurrent;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;

namespace CuePlayer;

// The few names of Windows Forms that MainForm uses, on top of macOS windows: so MainForm.cs stays close to the Windows file.
internal enum DialogResult { OK, Cancel, Yes, No }
internal enum MessageBoxButtons { OK, YesNo, YesNoCancel }
internal enum MessageBoxIcon { Warning, Error, Question }
internal enum MessageBoxDefaultButton { Button1, Button2 }

internal static class MessageBox
{
    public static DialogResult Show(object owner, string text, string title, MessageBoxButtons b, MessageBoxIcon icon, MessageBoxDefaultButton def = MessageBoxDefaultButton.Button1)
    {
        var (names, results) = b switch
        {
            MessageBoxButtons.YesNo => ("Yes|No", new[] { DialogResult.Yes, DialogResult.No }),
            MessageBoxButtons.YesNoCancel => ("Yes|No|Cancel", new[] { DialogResult.Yes, DialogResult.No, DialogResult.Cancel }),
            _ => ("OK", new[] { DialogResult.OK }),
        };
        int i = Native.fv_ask(text, names, def == MessageBoxDefaultButton.Button2 ? 1 : 0, icon == MessageBoxIcon.Error ? 1 : 0);
        return results[Math.Clamp(i, 0, results.Length - 1)];
    }
}

/// <summary>The program's window (native/app.mm). One per process; all On… methods run on the main thread.</summary>
internal abstract unsafe class MacWindow
{
    private static MacWindow? _one;
    private static readonly ConcurrentDictionary<string, (byte[] data, byte[] mime)> Pages = new();
    [ThreadStatic] private static byte* _served;

    /// <summary>For every mode, also the tests without a window (the native side logs and uses the main thread).</summary>
    public static void Connect() => Native.fv_init(&Message, &NativeLog, &Open, &MayQuit, &Serve, &RunAction, &Screen);

    protected MacWindow() => _one = this;

    public void BeginInvoke(Action a) => OnMain(a);
    public static void OnMain(Action a) => Native.fv_main(GCHandle.ToIntPtr(GCHandle.Alloc(a)));

    protected abstract void OnMessage(string json);
    protected abstract void OnOpenFile(string path);
    /// <summary>Asks what there is to ask and ends everything; false = the program stays.</summary>
    protected abstract bool OnQuit();
    protected abstract void OnScreen(string display);
    protected abstract byte[]? PreviewPicture();

    [UnmanagedCallersOnly] private static void RunAction(IntPtr c)
    {
        var h = GCHandle.FromIntPtr(c);
        var a = (Action)h.Target!;
        h.Free();
        try { a(); } catch (Exception e) { Log.Write("window: " + e); }
    }
    [UnmanagedCallersOnly] private static void Message(IntPtr s) { try { _one?.OnMessage(Marshal.PtrToStringUTF8(s)!); } catch (Exception e) { Log.Write("message: " + e); } }
    [UnmanagedCallersOnly] private static void NativeLog(IntPtr s) => Log.Write(Marshal.PtrToStringUTF8(s) ?? "");
    [UnmanagedCallersOnly] private static void Open(IntPtr s) { try { _one?.OnOpenFile(Marshal.PtrToStringUTF8(s)!); } catch (Exception e) { Log.Write("open: " + e); } }
    [UnmanagedCallersOnly] private static void Screen(IntPtr s) { try { _one?.OnScreen(Marshal.PtrToStringUTF8(s)!); } catch (Exception e) { Log.Write("screen: " + e); } }
    [UnmanagedCallersOnly] private static int MayQuit() { try { return _one?.OnQuit() != false ? 1 : 0; } catch (Exception e) { Log.Write("quit: " + e); return 1; } }

    [UnmanagedCallersOnly] private static int Serve(IntPtr path, byte** data, long* length, byte** mime)
    {
        try
        {
            var p = Marshal.PtrToStringUTF8(path)!;
            (byte[] data, byte[] mime)? r = p == "/preview" ? (_one?.PreviewPicture() is { } pic ? (pic, Mime("application/octet-stream")) : null)
                : p.StartsWith("/thumbs/") ? Thumb(p[8..]) : Page(p.TrimStart('/'));
            if (r is not { } x) return 0;
            // the native side copies at once; the memory is kept until the next answer of this thread
            NativeMemory.Free(_served);
            _served = (byte*)NativeMemory.Alloc((nuint)(x.data.Length + x.mime.Length));
            x.data.CopyTo(new Span<byte>(_served, x.data.Length));
            x.mime.CopyTo(new Span<byte>(_served + x.data.Length, x.mime.Length));
            *data = _served; *length = x.data.Length; *mime = _served + x.data.Length;
            return 1;
        }
        catch (Exception e) { Log.Write("page: " + e.Message); return 0; }
    }
    private static byte[] Mime(string m) => Encoding.UTF8.GetBytes(m + "\0");
    private static (byte[], byte[])? Thumb(string name)
    {
        var file = Path.Combine(Thumbs.Folder, Path.GetFileName(name));
        return File.Exists(file) ? (File.ReadAllBytes(file), Mime("image/jpeg")) : null;
    }

    private static (byte[], byte[])? Page(string name)
    {
        if (Pages.TryGetValue(name, out var known)) return known;
        using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream("ui/" + name);
        if (s == null) return null;
        var b = new byte[s.Length];
        s.ReadExactly(b);
        if (name == "index.html") b = Encoding.UTF8.GetBytes(ForMac(Encoding.UTF8.GetString(b)));
        return Pages[name] = (b, Mime(Path.GetExtension(name) switch { ".html" => "text/html; charset=utf-8", ".js" => "text/javascript; charset=utf-8", ".png" => "image/png", _ => "application/octet-stream" }));
    }

    /// <summary>ui/index.html is the page of the Windows version, unchanged; what the Mac words or does differently is replaced here.</summary>
    internal static string ForMac(string html)
    {
        foreach (var (a, b) in new[]
        {
            ("<script>\nconst $ =", "<script src=\"bridge.js\"></script>\n<script>\nconst $ ="),
            ("<style>", "<style>\n:root{color-scheme:dark}"),   // scroll bars
            ("https://thumbs.cueplayer.app/", "/thumbs/"),
            ("if (e.ctrlKey && !e.altKey)", "if ((e.ctrlKey || e.metaKey) && !e.altKey)"),
            ("case 'Delete': {", "case 'Backspace': case 'Delete': {"),
            ("<div class=\"fwrow\">", "<div class=\"fwrow\" style=\"display:none\">"),   // macOS asks by itself, there is no rule to add
            ("For the network, Windows usually needs a firewall rule: <b>Add firewall rule…</b> (asks for administrator rights).", "If the firewall of macOS is on, it asks once whether the player may accept connections: <b>Allow</b>."),
            ("Windows asks for permission. Until then everything goes on running.", "The program asks once more. Until then everything goes on running."),
            ("The setup is running, the player ends now.", "The new version is open in the Finder, the player ends now."),
        })
        {
            if (!html.Contains(a)) Log.Write("page for the Mac: text not found: " + a[..Math.Min(60, a.Length)]);
            html = html.Replace(a, b);
        }
        foreach (var (a, b) in new[] { ("from Explorer", "from the Finder"), ("this PC", "this Mac"), ("This PC", "This Mac"), ("the player PC", "the player's Mac"), ("&lt;player-pc>", "&lt;player-mac>"), ("<player-pc>", "<player-mac>") })
            html = html.Replace(a, b);
        return html;
    }
}
