namespace CuePlayer;

/// <summary>Start of the program. The test modes are those of the Windows version (same words, same CUEPLAYER_TEST_… variables).</summary>
internal static class Program
{
    private static int Main(string[] args)
    {
        Directory.CreateDirectory(ShowStore.Folder);
        MacWindow.Connect();
        ProcessTuning.Apply();
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Log.Write("UNHANDLED EXCEPTION (program ends): " + e.ExceptionObject);

        // --probe ADDRESS [seconds] [omt|ndi], --test FILE [seconds] [format] ..., --duration FILE ..., --page
        if (args.Length > 0 && args[0] is "--probe" or "--test" or "--duration" or "--page")
        {
            Log.ToConsole = true;
            // the main thread belongs to macOS (HDMI window), the test runs beside it
            new Thread(() =>
            {
                int rc = 1;
                try
                {
                    rc = args[0] switch
                    {
                        "--probe" => Probe.Run(args), "--duration" => Durations(args), "--page" => Page(), _ => TestPlay(args),
                    };
                }
                catch (Exception e) { Console.WriteLine(e); }
                Environment.Exit(rc);
            }) { IsBackground = true }.Start();
            Native.fv_run(0);
            return 0;
        }

        // --after PID: restart after new output settings - wait until the old player has ended
        if (args.Length > 1 && args[0] == "--after" && int.TryParse(args[1], out var oldPid))
        {
            try { using var old = System.Diagnostics.Process.GetProcessById(oldPid); old.WaitForExit(20000); }
            catch (ArgumentException) { }   // already gone
            catch (InvalidOperationException) { }
        }
        // only one player per Mac: two would fight over the source name and the show file. The lock ends with the program.
        FileStream single;
        try { single = new FileStream(Path.Combine(ShowStore.Folder, "player.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
        catch (IOException) { Log.Write("another player is running, this one ends"); return 0; }

        Log.Write($"FastVideo Media Player {typeof(Program).Assembly.GetName().Version} start ({Environment.OSVersion.VersionString})");
        var store = new ShowStore();
        var engine = new PlayerEngine(store);
        // --cue ID (after a restart for new settings): that cue is chosen again, i.e. cued with its first picture, not playing
        int at = Array.IndexOf(args, "--cue");
        if (at >= 0 && at + 1 < args.Length && store.Read(s => s.Cues.Any(c => c.Id == args[at + 1]))) engine.Select(args[at + 1]);
        else
        {
            // normal start with a list: the first cue whose file is there is chosen and cued - nothing plays
            var firstCue = store.Read(s => s.Cues.FirstOrDefault(c => !c.Missing && File.Exists(c.Path))?.Id);
            if (firstCue != null) { engine.Select(firstCue); Log.Write("start: first cue chosen and cued"); }
        }
        var window = new MainForm(engine, store);
        // FVP_TEST_JS=FILE: tests of the page - whenever the file is there, its script runs in the page and the file is removed
        if (Environment.GetEnvironmentVariable("FVP_TEST_JS") is { Length: > 0 } script)
            new Thread(() => { for (; ; Thread.Sleep(200)) if (File.Exists(script)) { var js = File.ReadAllText(script); File.Delete(script); MacWindow.OnMain(() => Native.fv_script(js)); } }) { IsBackground = true }.Start();
        Native.fv_run(1);   // ends the process itself (MainForm.OnQuit has closed everything)
        GC.KeepAlive(window);
        GC.KeepAlive(single);
        return 0;
    }

    private static int Page() { using var s = typeof(Program).Assembly.GetManifestResourceStream("ui/index.html")!; Console.Write(MacWindow.ForMac(new StreamReader(s).ReadToEnd())); return 0; }

    private static int Durations(string[] args)
    {
        using var e = new PlayerEngine(new ShowStore(Path.Combine(Path.GetTempPath(), "cueplayer_test_show.json")));
        foreach (var f in args.Skip(1))
        {
            try { Console.WriteLine($"{f}: {e.ProbeDurationAsync(f).GetAwaiter().GetResult()} ms; {e.ProbeTracksAsync(f).GetAwaiter().GetResult()}"); }
            catch (Exception ex) { Console.WriteLine($"{f}: {ex.Message}"); continue; }
            var thumb = Thumbs.NameFor(f);
            var check = e.CheckDecodableAsync(f, thumb).GetAwaiter().GetResult();
            Console.WriteLine($"  decode check: {check ?? "picture OK"}; {(Still.Is(f) ? "still" : FfmpegVideo.Why(f))}; thumbnail {(Thumbs.Exists(thumb) ? Path.Combine(Thumbs.Folder, thumb) : "none")}");
        }
        return 0;
    }

    /// <summary>Plays one file without a window (own show file in the temp folder), prints the output state every second.</summary>
    private static int TestPlay(string[] args)
    {
        if (args.Length < 2 || !File.Exists(args[1])) { Console.WriteLine("usage: CuePlayer --test FILE [seconds] [format] [endaction] [FILE2] [fadeSeconds]"); return 1; }
        int seconds = args.Length > 2 && int.TryParse(args[2], out var s) ? s : 10;
        var store = new ShowStore(Path.Combine(Path.GetTempPath(), "cueplayer_test_show.json"));
        store.Change(sh =>
        {
            sh.Cues.Clear();
            sh.Settings.SourceName = "CuePlayer Test";
            if (args.Length > 3) sh.Settings.Format = OutputFormat.Find(args[3]).Id;
            // CUEPLAYER_TEST_SDI=1 (or a port name): also play out on the DeckLink / UltraStudio port
            var sdi = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_SDI");
            sh.Settings.Sdi = !string.IsNullOrEmpty(sdi);
            sh.Settings.SdiPort = sdi is null or "1" ? "" : sdi;
            // CUEPLAYER_TEST_HDMI=1 (or \\.\DISPLAYn): full-screen output on the second monitor
            var hdmiEnv = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_HDMI");
            sh.Settings.Hdmi = !string.IsNullOrEmpty(hdmiEnv);
            sh.Settings.HdmiScreen = hdmiEnv is null or "1" ? "" : hdmiEnv;
            // CUEPLAYER_TEST_AUDIOOUT=8|16: sound channels of the outputs
            sh.Settings.AudioOut = int.TryParse(Environment.GetEnvironmentVariable("CUEPLAYER_TEST_AUDIOOUT"), out var ao) ? ShowSettings.AudioOutOk(ao) : 2;
            // CUEPLAYER_TEST_MONITOR=1: listen on the default playback device
            sh.Settings.MonitorDevice = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_MONITOR") == "1" ? AudioMonitor.Devices().FirstOrDefault().id ?? "" : "";
            sh.Cues.Add(new Cue { Path = args[1], Name = Path.GetFileName(args[1]), EndAction = args.Length > 4 ? EndAction.Normalize(args[4]) : EndAction.Hold });
            // optional second file: tests "next" / "fade" transitions without a window
            if (args.Length > 5) sh.Cues.Add(new Cue { Path = args[5], Name = Path.GetFileName(args[5]), EndAction = EndAction.Hold });
            // CUEPLAYER_TEST_MORE="file|file|...": more cues after FILE2; every cue but the last gets the first cue's end action (chains)
            if (Environment.GetEnvironmentVariable("CUEPLAYER_TEST_MORE") is { Length: > 0 } more)
            {
                foreach (var m in more.Split('|', StringSplitOptions.RemoveEmptyEntries)) sh.Cues.Add(new Cue { Path = m, Name = Path.GetFileName(m), EndAction = EndAction.Hold });
                for (int i = 1; i < sh.Cues.Count - 1; i++) sh.Cues[i].EndAction = sh.Cues[0].EndAction;
            }
            if (args.Length > 6 && double.TryParse(args[6], System.Globalization.CultureInfo.InvariantCulture, out var fade)) sh.FadeMs = Fade.Normalize((int)(fade * 1000));
        });
        using var engine = new PlayerEngine(store);
        // CUEPLAYER_TEST_REMOTE=port[:network[:allowed IPs]]: remote HTTP control during the test (default local only)
        using var remote = new RemoteHttp(engine, store);
        if (Environment.GetEnvironmentVariable("CUEPLAYER_TEST_REMOTE") is { Length: > 0 } rt)
        {
            var p = rt.Split(':', 3);
            remote.Apply(new ShowSettings
            {
                RemotePort = int.TryParse(p[0], out var rport) ? rport : RemoteHttp.DefaultPort,
                RemoteMode = p.Length > 1 ? p[1] : RemoteHttp.Local,
                RemoteAllow = p.Length > 2 ? p[2] : "",
            });
            Console.WriteLine("remote: " + remote.Status);
        }
        // read tracks like the window does when files are added; CUEPLAYER_TEST_AUDIO=choice sets the first cue's audio choice
        foreach (var c in store.Read(sh => sh.Cues.ToList()))
        {
            var (ms, tracks, video, rates48) = engine.ProbeInfoAsync(c.Path).GetAwaiter().GetResult();
            var audio = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_AUDIO");
            store.Change(sh =>
            {
                var x = sh.Cues.First(q => q.Id == c.Id);
                // CUEPLAYER_TEST_STILLSECS=N: display time of still pictures (default 10, 0 = infinite)
                if (int.TryParse(Environment.GetEnvironmentVariable("CUEPLAYER_TEST_STILLSECS"), out var ss)) x.StillSeconds = Still.Normalize(ss);
                x.DurationMs = x.IsStill ? x.StillSeconds * 1000L : ms; x.AudioTracks = tracks; x.HasVideo = video; x.AudioRates48 = rates48;
                x.Vmx = video && VmxVideo.IsVmx(x.Path);
                if (video) FfmpegVideo.Prepare(x.Path);
                x.Audio = AudioChoice.Normalize(x == sh.Cues[0] && audio != null ? audio : x.Audio, x);
            });
            var cc = store.Read(sh => sh.Cues.First(q => q.Id == c.Id));
            Console.WriteLine($"{cc.Name}: tracks [{string.Join(",", tracks)}] video {video}, ffmpeg audio {cc.UsesFfmpegAudio} ({FfmpegAudio.Status}), audio {cc.Audio}, options {string.Join(" ", AudioChoice.Options(cc).Select(o => o.value))}");
        }
        Thread.Sleep(1500);
        // CUEPLAYER_TEST_FLIP=N[:ms]: stopped, choose cue 1 / cue 2 alternately N times (every ms, default 900) and check that the picture on the
        // outputs is the chosen cue's first picture (reference = the signature seen the first time each cue was cued)
        var flip = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_FLIP")?.Split(':');
        if (flip != null && int.TryParse(flip[0], out var flips))
        {
            int ms = flip.Length > 1 && int.TryParse(flip[1], out var fm) ? fm : 900;
            var ids = store.Read(sh => sh.Cues.Select(q => q.Id).ToList());
            var refSig = new Dictionary<string, long>();
            int bad = 0;
            for (int i = 0; i < flips; i++)
            {
                var id = ids[i % 2];
                engine.Select(id);
                var swFlip = System.Diagnostics.Stopwatch.StartNew();
                string? cued = null; long readyMs = -1;
                while (swFlip.ElapsedMilliseconds < ms)
                {
                    Thread.Sleep(10);
                    var j0 = System.Text.Json.JsonDocument.Parse(System.Text.Json.JsonSerializer.Serialize(engine.Snapshot())).RootElement;
                    cued = j0.GetProperty("cuedId").ValueKind == System.Text.Json.JsonValueKind.String ? j0.GetProperty("cuedId").GetString() : null;
                    if (cued == id && readyMs < 0) readyMs = swFlip.ElapsedMilliseconds;
                }
                long sig = engine.CuedSignature();
                if (cued != null && i < 2 && cued == id) refSig[id] = sig;
                // the picture must belong to the cue marked CUED; a cue still loading keeps the previous one (that is fine)
                bool match = cued != null && refSig.TryGetValue(cued, out var want) && want == sig;
                if (!match) bad++;
                Console.WriteLine($"{i + 1,3} chose {(i % 2) + 1}: cued={(cued == ids[0] ? "1" : cued == ids[1] ? "2" : "-")} sig={sig:X6} " +
                    $"{(!match ? "WRONG PICTURE" : cued == id ? $"ok, ready after {readyMs} ms" : "still loading (previous picture stays)")}");
            }
            Console.WriteLine($"flip test: {bad} wrong of {flips}");
            return bad == 0 ? 0 : 2;
        }
        // CUEPLAYER_TEST_NOGO=1: stay stopped (the preview must show the first frame of the NEXT cue, the output must stay black)
        if (Environment.GetEnvironmentVariable("CUEPLAYER_TEST_NOGO") != "1") engine.Go();
        else engine.Select(store.Read(sh => sh.Cues[0].Id));   // like a click on the first cue
        for (int i = 0; i < seconds; i++)
        {
            Thread.Sleep(1000);
            var j = System.Text.Json.JsonSerializer.Serialize(engine.Snapshot());
            var d = System.Text.Json.JsonDocument.Parse(j).RootElement;
            if (i == 2) SavePreview(engine, Path.Combine(Path.GetTempPath(), "cueplayer_test_preview.jpg"));
            // HDMI test: what the second monitor shows after 4 s
            if (i == 3 && Environment.GetEnvironmentVariable("CUEPLAYER_TEST_HDMI") is { Length: > 0 })
            {
                Console.WriteLine("hdmi drawn: " + engine.HdmiCheck());
            }
            // CUEPLAYER_TEST_SETEND=N:action changes the end action of the first cue after N seconds (like the dropdown while it plays)
            var setEnd = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_SETEND")?.Split(':');
            if (setEnd is { Length: 2 } && int.TryParse(setEnd[0], out var se) && i + 1 == se)
            {
                store.Change(sh => sh.Cues[0].EndAction = EndAction.Normalize(setEnd[1]));
                Console.WriteLine($"end action of the first cue -> {setEnd[1]}");
            }
            // CUEPLAYER_TEST_SETAUDIO=N:choice changes the first cue's audio choice after N seconds (like the dropdown while it plays)
            var setAudio = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_SETAUDIO")?.Split(':');
            if (setAudio is { Length: 2 } && int.TryParse(setAudio[0], out var sa) && i + 1 == sa)
            {
                store.Change(sh => sh.Cues[0].Audio = AudioChoice.Normalize(setAudio[1], sh.Cues[0]));
                Console.WriteLine($"audio of the first cue -> {store.Read(sh => sh.Cues[0].Audio)}");
            }
            // CUEPLAYER_TEST_SETSTILL=N:secs changes the first cue's still display time after N seconds (like the dropdown while on air)
            var setStill = Environment.GetEnvironmentVariable("CUEPLAYER_TEST_SETSTILL")?.Split(':');
            if (setStill is { Length: 2 } && int.TryParse(setStill[0], out var sst) && int.TryParse(setStill[1], out var ssv) && i + 1 == sst)
            {
                store.Change(sh => { sh.Cues[0].StillSeconds = Still.Normalize(ssv); sh.Cues[0].DurationMs = sh.Cues[0].StillSeconds * 1000L; });
                Console.WriteLine($"still time of the first cue -> {ssv} s");
            }
            // CUEPLAYER_TEST_SELECT2=N clicks the second cue after N seconds
            if (int.TryParse(Environment.GetEnvironmentVariable("CUEPLAYER_TEST_SELECT2"), out var s2) && i + 1 == s2) engine.Select(store.Read(sh => sh.Cues[1].Id));
            // CUEPLAYER_TEST_SELECT1=N clicks the first cue after N seconds
            if (int.TryParse(Environment.GetEnvironmentVariable("CUEPLAYER_TEST_SELECT1"), out var s1) && i + 1 == s1) engine.Select(store.Read(sh => sh.Cues[0].Id));
            // CUEPLAYER_TEST_STOP=N presses Stop after N seconds
            if (int.TryParse(Environment.GetEnvironmentVariable("CUEPLAYER_TEST_STOP"), out var st) && i + 1 == st) engine.Stop();
            // CUEPLAYER_TEST_LAST10=N presses "Last 10 s" after N seconds
            if (int.TryParse(Environment.GetEnvironmentVariable("CUEPLAYER_TEST_LAST10"), out var l10) && i + 1 == l10) engine.LastTen();
            var cuedNow = d.GetProperty("cuedId").ValueKind == System.Text.Json.JsonValueKind.String ? d.GetProperty("cuedId").GetString() : null;
            var cueIds = store.Read(sh => sh.Cues.Select(q => q.Id).ToList());
            if (Environment.GetEnvironmentVariable("CUEPLAYER_TEST_METER") == "1")
                Console.WriteLine("     ffmpeg sound: " + engine.AudioStats() + " | meter dBFS per file channel: " + string.Join(" ", d.GetProperty("meter").EnumerateArray().Select((v, k) => $"{k + 1}:{(v.GetDouble() > 0 ? 20 * Math.Log10(v.GetDouble()) : -99):0}")));
            Console.WriteLine($"{i + 1,3}s cued={(cuedNow == null ? "-" : (cueIds.IndexOf(cuedNow) + 1).ToString())} cuedSig={engine.CuedSignature():X6} state={d.GetProperty("state")} pos={d.GetProperty("positionMs")} len={d.GetProperty("lengthMs")} sent={d.GetProperty("fps")} decoded={d.GetProperty("decodedFps")} skipped={d.GetProperty("skipped")} omt={d.GetProperty("omt")} ndi={d.GetProperty("ndi")} sdi={d.GetProperty("sdi")} hdmi={d.GetProperty("hdmi")} monitor={d.GetProperty("monitor").GetProperty("status")}");
        }
        return 0;
    }

    private static void SavePreview(PlayerEngine engine, string file)
    {
        var (rgba, _, w, h) = engine.Preview();
        var bgra = (byte[])rgba.Clone();
        for (int i = 0; i < bgra.Length; i += 4) (bgra[i], bgra[i + 2]) = (bgra[i + 2], bgra[i]);
        unsafe { fixed (byte* p = bgra) Native.fv_jpeg(file, p, w, h, 0.9); }
        Console.WriteLine("preview saved: " + file);
    }
}
