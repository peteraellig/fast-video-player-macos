using System.Text.Json;

namespace CuePlayer;

/// <summary>
/// The window: the page ui/index.html in a WKWebView (native/app.mm, Ui.cs). The file follows MainForm.cs of the Windows version; the
/// page sends commands, the window answers with state messages (10/s) and one small "frame" message per preview picture, which the
/// page then fetches (bridge.js).
/// </summary>
internal sealed class MainForm : MacWindow
{
    private static readonly string[] MediaExtensions =
        [".mp4", ".mov", ".m4v", ".mkv", ".mxf", ".avi", ".wmv", ".webm", ".mpg", ".mpeg", ".ts", ".m2ts", ".mts", ".flv", ".mp3", ".wav", ".aac", ".m4a", ".flac",
         .. Still.Extensions];
    public const string AppTitle = "FastVideo Media Player";
    private readonly PlayerEngine _engine;
    private readonly ShowStore _store;
    private readonly RemoteHttp _remote;
    private readonly Updater _updater = new();
    private readonly System.Threading.Timer _timer;
    private int _tickPending, _framePending;
    private bool _ready;
    private long _sentVersion = -1, _sentListAt;

    public MainForm(PlayerEngine engine, ShowStore store)
    {
        _engine = engine;
        _store = store;
        _startPrint = PlaylistPrint();
        _remote = new RemoteHttp(engine, store);
        _timer = new System.Threading.Timer(_ =>
        {
            if (Interlocked.Exchange(ref _tickPending, 1) == 0) BeginInvoke(() => { Interlocked.Exchange(ref _tickPending, 0); if (!_closed) PushState(); });
        }, null, 100, 100);
        // update: the list is saved before the new version is opened, then the program ends without questions
        _updater.BeforeSetup = _store.Flush;
        _updater.Leave = () => BeginInvoke(() => { _restarting = true; Close(); });
        _updater.Confirm = text => MessageBox.Show(this, text, AppTitle, MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.Yes;
        _engine.PreviewReady += OnPreview;
        ProbeMissing();
        _remote.Apply(_store.Read(s => s.Settings.Clone()));
        _updater.Start();
    }

    private static void Close() => Native.fv_quit();
    private bool _closed;

    // the HDMI output never goes onto the monitor with this window
    protected override void OnScreen(string display) => _engine.ControlScreen = display;
    protected override void OnOpenFile(string path) => OpenPlaylist(path);

    protected override bool OnQuit()
    {
        if (_closed) return true;
        if (!_restarting && IsPlaying() &&
            MessageBox.Show(this, "A cue is playing. Quit the player and stop the output?", AppTitle, MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes) return false;
        // restart for new settings: no question - the list, also unsaved changes, is in show.json and comes back
        // unsaved changes from an earlier session that were not touched in this one: no question either
        if (!_restarting && PlaylistPrint() != _startPrint && !AskSaveChanges()) return false;
        _closed = true;
        _timer.Dispose();
        _engine.PreviewReady -= OnPreview;
        _remote.Dispose();
        _updater.Dispose();
        _store.Flush();
        _engine.Dispose();
        _store.Flush();
        Log.Write("exit");
        return true;
    }

    // ReadPlayState, not Snapshot: Snapshot builds the whole page state and takes the level meter peaks away from the page
    private bool IsPlaying() => _engine.ReadPlayState(_store.Read(s => s.Cues.ToList())).State is "playing" or "paused";

    private static void Post(object o) => Native.fv_post(JsonSerializer.Serialize(o, JsonOpts));

    private static readonly JsonSerializerOptions JsonOpts = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };

    private void PushState()
    {
        if (_ready)
        {
            // the cue list only when the show changed (and at least every 2 s, in case something changed outside the store)
            long v = _store.Version;
            bool withList = v != _sentVersion || Environment.TickCount64 - _sentListAt > 2000;
            if (withList) { _sentVersion = v; _sentListAt = Environment.TickCount64; }
            Post(_engine.Snapshot(withList));
            Post(new { type = "update", update = _updater.Status() });
        }
        if (_ready) AskUnsupported();
        ShowSlowOnce();
    }

    private bool _slowShown;

    /// <summary>
    /// The too-slow warning as a box, once each time it comes up (Peter 2026-12-05: in the list line the text was cut off).
    /// The outputs keep running while the box is open; it is opened outside the timer tick.
    /// </summary>
    private void ShowSlowOnce()
    {
        var slow = _engine.SlowWarning;
        if (slow.Length == 0) { _slowShown = false; return; }
        if (_slowShown) return;
        _slowShown = true;
        BeginInvoke(() => MessageBox.Show(this, slow.TrimStart('⚠', ' '), AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Warning));
    }

    // ================= preview =================

    private readonly object _previewSync = new();
    private readonly byte[] _preview = new byte[PlayerEngine.PreviewWidth * PlayerEngine.PreviewHeight * 4];

    /// <summary>Preview thread: the picture is copied, then the page is told (at most one message waiting at a time).</summary>
    private void OnPreview(byte[] rgba, int half, int serial)
    {
        lock (_previewSync) rgba.CopyTo(_preview, 0);
        if (Interlocked.Exchange(ref _framePending, 1) == 1) return;
        BeginInvoke(() => { Interlocked.Exchange(ref _framePending, 0); if (_ready && !_closed) Native.fv_post("{\"type\":\"frame\"}"); });
    }
    protected override byte[] PreviewPicture() { lock (_previewSync) return (byte[])_preview.Clone(); }

    // ================= messages from the page =================

    protected override void OnMessage(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var m = doc.RootElement;
            string cmd = m.GetProperty("cmd").GetString() ?? "";
            string Str(string name) => m.TryGetProperty(name, out var v) ? v.GetString() ?? "" : "";
            switch (cmd)
            {
                case "ready": if (!_ready) Log.Step("page loaded and running"); _ready = true; _sentVersion = -1;   // page (re)loaded: send the list
                    OnPreview(_engine.Preview().rgba, 0, 0); PushState(); break;
                case "go": _engine.Go(); break;
                case "stop": _engine.Stop(); break;
                case "pause": _engine.TogglePause(); break;
                case "next": _engine.Next(); break;
                case "prev": _engine.Prev(); break;
                case "play": _engine.Play(Str("id")); break;
                case "select": _engine.Select(Str("id")); break;
                case "seek": _engine.Seek(m.GetProperty("ms").GetInt64()); break;
                case "last10": _engine.LastTen(); break;
                case "addFiles": AddWithDialog(); break;
                case "drop":
                    // files dragged from the Finder: their paths were taken by the window
                    var paths = Native.TakeList(Native.fv_dropped());
                    if (paths.Count == 1 && paths[0].EndsWith(".cuelist", StringComparison.OrdinalIgnoreCase)) OpenPlaylist(paths[0]);
                    else AddPaths(paths, Str("before"));
                    break;
                case "remove": ChangeCues(s => s.Cues.RemoveAll(c => c.Id == Str("id"))); break;
                case "endAction":
                    ChangeCues(s =>
                    {
                        var c = s.Cues.FirstOrDefault(c => c.Id == Str("id"));
                        if (c == null) return;
                        c.EndAction = EndAction.Normalize(Str("action"));
                        // jump chosen without a (still existing) target: the first cue - the usual case, the playlist repeats
                        if (EndAction.IsJump(c.EndAction) && !s.Cues.Any(x => x.Id == c.JumpTo)) c.JumpTo = s.Cues[0].Id;
                    });
                    break;
                case "jumpTo":
                    ChangeCues(s =>
                    {
                        var c = s.Cues.FirstOrDefault(c => c.Id == Str("id"));
                        if (c != null && s.Cues.Any(x => x.Id == Str("target"))) c.JumpTo = Str("target");
                    });
                    break;
                case "still":
                    // display time of a still picture, applies at once (also while it is on air)
                    ChangeCues(s =>
                    {
                        var c = s.Cues.FirstOrDefault(c => c.Id == Str("id"));
                        if (c == null) return;
                        c.StillSeconds = Still.Normalize(m.GetProperty("seconds").GetInt32());
                        c.DurationMs = c.StillSeconds * 1000L;
                    });
                    break;
                case "audio":
                    // applies at once, also while the cue plays (the engine follows it within 40 ms)
                    ChangeCues(s => { var c = s.Cues.FirstOrDefault(c => c.Id == Str("id")); if (c != null) c.Audio = AudioChoice.Normalize(Str("value"), c); });
                    break;
                case "order":
                    var ids = m.GetProperty("ids").EnumerateArray().Select(x => x.GetString() ?? "").ToList();
                    ChangeCues(s => s.Cues = s.Cues.OrderBy(c => { int i = ids.IndexOf(c.Id); return i < 0 ? int.MaxValue : i; }).ToList());
                    break;
                case "move":
                    // one place up (-1) or down (+1): the ▲ ▼ buttons and Alt+arrow keys
                    int dir = m.GetProperty("dir").GetInt32();
                    ChangeCues(s =>
                    {
                        int i = s.Cues.FindIndex(c => c.Id == Str("id")), j = i + Math.Sign(dir);
                        if (i < 0 || j < 0 || j >= s.Cues.Count) return;
                        (s.Cues[i], s.Cues[j]) = (s.Cues[j], s.Cues[i]);
                    });
                    break;
                case "settings":
                    // asked after this message is dealt with
                    var form = m.Clone();
                    BeginInvoke(() => ApplySettings(form));
                    break;
                case "gain":
                    double db = Math.Clamp(m.GetProperty("db").GetDouble(), -60, 12);
                    _store.Change(s => s.Settings.GainDb = db);
                    _engine.SetGain(db);
                    break;
                case "openNdi":
                    // fixed address only (NDI trademark notice on the page); opens in the default browser
                    Native.fv_open_url("https://ndi.video");
                    break;
                case "updateAsk": _updater.SetAsk(m.GetProperty("ask").GetBoolean()); break;
                case "updateAsked": _updater.Asked(); break;
                case "updateInstall": _updater.Install(); break;
                case "updateCancel": _updater.Cancel(); break;
                case "updateNotes":
                    // the address comes from the checked version file (own GitHub pages only), never from the page
                    if (_updater.Notes is { } notes) Native.fv_open_url(notes);
                    break;
                case "monitor":
                    _store.Change(s => s.Settings.MonitorDevice = m.GetProperty("device").GetString() ?? "");
                    _engine.ApplyMonitor();
                    break;
                case "remote":
                    // remote HTTP control: applies at once, the outputs keep running
                    _store.Change(s =>
                    {
                        s.Settings.RemoteMode = RemoteHttp.NormalizeMode(Str("mode"));
                        s.Settings.RemotePort = RemoteHttp.NormalizePort(m.TryGetProperty("port", out var rp) && rp.TryGetInt32(out var port) ? port : 0);
                        s.Settings.RemoteAllow = Str("allow").Trim();
                    });
                    _remote.Apply(_store.Read(s => s.Settings.Clone()));
                    break;
                case "fade": ChangeCues(s => s.FadeMs = Fade.Normalize(m.GetProperty("ms").GetInt32())); break;
                case "newList": NewPlaylist(); break;
                case "openList": OpenPlaylistDialog(); break;
                case "saveList": SavePlaylist(false); break;
                case "saveListAs": SavePlaylist(true); break;
            }
        }
        catch (Exception ex)
        {
            Log.Write("message failed: " + ex);
            MessageBox.Show(this, ex.Message, AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private readonly string _startPrint;
    private string PlaylistPrint() => _store.Read(s => Playlist.Fingerprint(s.Cues, s.FadeMs));

    /// <summary>A change to the cue list itself: the playlist now differs from its file.</summary>
    private void ChangeCues(Action<Show> change) => _store.Change(s => { change(s); s.Modified = true; });

    // ================= playlists =================

    /// <summary>Asks to save a changed playlist. False = the user cancelled.</summary>
    private bool AskSaveChanges()
    {
        var (modified, count, name) = _store.Read(s => (s.Modified, s.Cues.Count, PlaylistName(s.PlaylistPath)));
        if (!modified || count == 0) return true;
        var r = MessageBox.Show(this, $"Save the changes to \"{name}\"?", AppTitle, MessageBoxButtons.YesNoCancel, MessageBoxIcon.Question);
        if (r == DialogResult.Cancel) return false;
        return r == DialogResult.No || SavePlaylist(false);
    }

    public static string PlaylistName(string? path) => string.IsNullOrEmpty(path) ? "Untitled" : Path.GetFileNameWithoutExtension(path);

    private void NewPlaylist()
    {
        if (!AskSaveChanges()) return;
        _store.Change(s => { s.Cues.Clear(); s.PlaylistPath = null; s.Modified = false; s.FadeMs = Fade.DefaultMs; });
    }

    private void OpenPlaylistDialog()
    {
        if (!AskSaveChanges()) return;
        if (Native.TakeList(Native.fv_open_files("Open playlist", "cuelist", PlaylistFolder(), 0)).FirstOrDefault() is { } file) OpenPlaylist(file, asked: true);
    }

    private void OpenPlaylist(string file, bool asked = false)
    {
        if (!asked && !AskSaveChanges()) return;
        var (cues, missing, fadeMs) = Playlist.Load(file);
        _store.Change(s => { s.Cues = cues; s.PlaylistPath = file; s.Modified = false; s.FadeMs = fadeMs; });
        Log.Write($"opened playlist {file} ({cues.Count} cues, {missing} missing)");
        ProbeMissing();
        if (missing > 0)
            MessageBox.Show(this, $"{missing} of {cues.Count} files were not found. They stay in the list and are marked.", AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Warning);
    }

    private bool SavePlaylist(bool askName)
    {
        var (cues, path, fadeMs) = _store.Read(s => (s.Cues.ToList(), s.PlaylistPath, s.FadeMs));
        if (askName || string.IsNullOrEmpty(path))
        {
            path = Native.Take(Native.fv_save_file("Save playlist", "cuelist", PlaylistFolder(), string.IsNullOrEmpty(path) ? "Playlist.cuelist" : Path.GetFileName(path)));
            if (string.IsNullOrEmpty(path)) return false;
        }
        Playlist.Save(path!, cues, fadeMs);
        _store.Change(s => { s.PlaylistPath = path; s.Modified = false; });
        Log.Write($"saved playlist {path} ({cues.Count} cues)");
        return true;
    }

    private string PlaylistFolder()
    {
        var p = _store.Read(s => s.PlaylistPath);
        var dir = string.IsNullOrEmpty(p) ? null : Path.GetDirectoryName(p);
        return dir != null && Directory.Exists(dir) ? dir : Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
    }

    // ================= settings / media =================

    /// <summary>
    /// A setting of the outputs was changed in the page (applies at once, there is no Apply button). Changes the running outputs
    /// would need are asked for first and only saved on Yes; the player then restarts with the same list and cue.
    /// </summary>
    /// <summary>A test instance (FVP_...) stays one after the restart: open does not hand the environment on by itself.</summary>
    private static IEnumerable<string> TestEnvironment() =>
        from n in new[] { "FVP_DATA", "FVP_TEST_JS" } let v = Environment.GetEnvironmentVariable(n) where v != null from x in new[] { "--env", $"{n}={v}" } select x;

    private void ApplySettings(JsonElement m)
    {
        try
        {
            var old = _store.Read(s => s.Settings.Clone());
            var n = old.Clone();
            n.Format = OutputFormat.Find(m.GetProperty("format").GetString()).Id;
            n.SourceName = (m.GetProperty("sourceName").GetString() ?? "").Trim() is { Length: > 0 } nm ? nm : ShowSettings.DefaultSourceName;
            n.Ndi = m.GetProperty("ndi").GetBoolean();
            n.Omt = m.GetProperty("omt").GetBoolean();
            // one of the two only (the page unticks the other; here for safety): the newly ticked one wins
            if (n.Ndi && n.Omt) { if (old.Ndi) n.Ndi = false; else n.Omt = false; }
            n.Sdi = m.GetProperty("sdi").GetBoolean();
            n.SdiPort = m.GetProperty("sdiPort").GetString() ?? "";
            n.Hdmi = m.GetProperty("hdmi").GetBoolean();
            n.HdmiScreen = m.GetProperty("hdmiScreen").GetString() ?? "";
            n.AudioOut = ShowSettings.AudioOutOk(m.GetProperty("audioOut").GetInt32());

            // a format the SDI card does not have: SDI is switched off (Peter), said in the question box
            string? sdiNote = null;
            if (n.Sdi && (n.Format != old.Format || !old.Sdi || n.SdiPort != old.SdiPort) && SdiOutput.Supports(n.SdiPort, OutputFormat.Find(n.Format)) == false)
            {
                n.Sdi = false;
                sdiNote = $"The SDI card ({(n.SdiPort == "" ? "first port" : n.SdiPort)}) does not support {n.Format}: SDI is switched off.";
                // only SDI was ticked: nothing else changes, so no restart
                if (!old.Sdi && n.Format == old.Format && n.SourceName == old.SourceName && n.Ndi == old.Ndi && n.Omt == old.Omt && n.Hdmi == old.Hdmi)
                {
                    MessageBox.Show(this, sdiNote, AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }
            }

            var changes = new List<string>();
            static string OnOff(bool b) => b ? "on" : "off";
            if (n.Format != old.Format) changes.Add($"Format: {old.Format} → {n.Format}");
            if (n.SourceName != old.SourceName) changes.Add($"Name: {old.SourceName} → {n.SourceName}");
            if (n.AudioOut != old.AudioOut) changes.Add($"Audio out: {old.AudioOut} → {n.AudioOut} channels");
            if (n.Ndi != old.Ndi) changes.Add($"NDI: {OnOff(n.Ndi)}");
            if (n.Omt != old.Omt) changes.Add($"OMT: {OnOff(n.Omt)}");
            if (n.Sdi != old.Sdi) changes.Add($"SDI: {OnOff(n.Sdi)}");
            else if (n.Sdi && n.SdiPort != old.SdiPort) changes.Add($"SDI port: {n.SdiPort}");
            if (n.Hdmi != old.Hdmi) changes.Add($"HDMI: {OnOff(n.Hdmi)}");
            else if (n.Hdmi && n.HdmiScreen != old.HdmiScreen) changes.Add($"HDMI screen: {HdmiOutput.Screens(null).FirstOrDefault(s => s.Id == n.HdmiScreen)?.Name ?? n.HdmiScreen}");

            // the port / screen of an output that is off: saved, nothing to restart
            if (changes.Count == 0) { _store.Change(s => s.Settings = n); return; }

            var (state, resumeId, resumeName) = ResumeCue();
            var text = string.Join("\n", changes)
                + (sdiNote != null ? "\n\n" + sdiNote : "")
                + "\n\nThe player has to restart for this."
                + (state is "playing" or "paused" ? "\nTHE CUE THAT IS PLAYING STOPS." : "")
                + "\nThe cue list is kept" + (resumeName != null ? $", \"{resumeName}\" is cued again (press Play)." : ".")
                + "\n\nRestart now?\n(No = keep the old settings)";
            // default button No: an accidental Enter must not stop a show
            if (MessageBox.Show(this, text, AppTitle, MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) != DialogResult.Yes)
                return;

            // asked again: the show may have moved on while the box was open
            resumeId = ResumeCue().id;
            n.GainDb = _store.Read(s => s.Settings.GainDb);
            _store.Change(s => s.Settings = n);
            if (!_store.Flush())
            {
                _store.Change(s => s.Settings = old);
                MessageBox.Show(this, "The cue list and settings could not be saved, so the player does not restart. Nothing was changed.", AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            Restart(resumeId);
        }
        catch (Exception ex)
        {
            Log.Write("settings failed: " + ex);
            MessageBox.Show(this, ex.Message, AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
        finally
        {
            // the page shows the saved settings again (after No: the old ones)
            if (!_restarting) Post(new { type = "settingsDone" });
        }
    }

    /// <summary>The cue to come back to after a restart: the one on air, else the chosen one.</summary>
    private (string state, string? id, string? name) ResumeCue()
    {
        var cues = _store.Read(s => s.Cues.ToList());
        var p = _engine.ReadPlayState(cues);
        var id = p.State is "playing" or "paused" ? p.CurrentId : p.SelectedId;
        var cue = cues.FirstOrDefault(c => c.Id == id);
        return (p.State, cue?.Id, cue?.Name);
    }

    private bool _restarting;

    /// <summary>Starts a new player that waits until this one has ended (one instance only), then closes this window.</summary>
    private void Restart(string? resumeId)
    {
        Log.Write("restart for new output settings");
        try
        {
            string[] args = ["--after", Environment.ProcessId.ToString(), .. resumeId != null ? new[] { "--cue", resumeId } : []];
            // as an app through macOS (its permissions belong to the app); while developing the program itself
            var bundle = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "../.."));
            var p = bundle.EndsWith(".app") ? new System.Diagnostics.ProcessStartInfo("/usr/bin/open", ["-n", "-a", bundle, .. TestEnvironment(), "--args", .. args])
                                            : new System.Diagnostics.ProcessStartInfo(Environment.ProcessPath!, args);
            p.UseShellExecute = false;
            System.Diagnostics.Process.Start(p);
        }
        catch (Exception ex)
        {
            Log.Write($"restart failed: {ex.Message}");
            MessageBox.Show(this, "The settings are saved, but the player could not restart itself. Please start it again.", AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        _restarting = true;
        Close();
    }

    private void AddWithDialog()
    {
        AddPaths(Native.TakeList(Native.fv_open_files("Add media", string.Join("|", MediaExtensions.Select(x => x[1..])), "", 1)), "");
    }

    private void AddPaths(IEnumerable<string> paths, string beforeId)
    {
        var files = new List<string>();
        foreach (var p in paths)
        {
            if (Directory.Exists(p))
                files.AddRange(Directory.EnumerateFiles(p).Where(IsMedia).OrderBy(x => x, StringComparer.CurrentCultureIgnoreCase));
            else if (File.Exists(p) && IsMedia(p)) files.Add(p);
        }
        if (files.Count == 0) return;
        // output with more than two channels: new files start with all their channels (a stereo file falls back to 1+2 once it is read)
        string audio = ShowSettings.AudioOutOk(_store.Read(s => s.Settings.AudioOut)) > 2 ? AudioChoice.All : AudioChoice.Default;
        var cues = files.Select(f => new Cue { Path = f, Name = Path.GetFileNameWithoutExtension(f), Audio = audio }).ToList();
        ChangeCues(s =>
        {
            int at = s.Cues.FindIndex(c => c.Id == beforeId);
            s.Cues.InsertRange(at < 0 ? s.Cues.Count : at, cues);
        });
        ProbeCues(cues);
    }

    // at most 3 files are read at once: 100 files dropped from the NAS all at once made the reads time out (review 2026-11-27)
    private static readonly SemaphoreSlim ProbeSlots = new(3, 3);

    /// <summary>Reads length, audio tracks and video of the given cues in the background (for the list and the audio choices).</summary>
    private void ProbeCues(IEnumerable<Cue> cues)
    {
        foreach (var c in cues.ToList())
        {
            var cue = c;
            if (!File.Exists(cue.Path)) continue;
            _ = Task.Run(async () =>
            {
                await ProbeSlots.WaitAsync();
                try
                {
                    // a file that could not be read (timeout, NAS busy) is tried once more; still nothing = the cue stays unprobed
                    // (fields null), so the next start or playlist open tries again - it is never taken as "no picture"
                    (long ms, List<int> tracks, bool video, bool rates48) info;
                    try { info = await _engine.ProbeInfoAsync(cue.Path); }
                    catch (IOException e)
                    {
                        Log.Write($"probe: {cue.Path}: {e.Message}, trying again");
                        await Task.Delay(2000);
                        info = await _engine.ProbeInfoAsync(cue.Path);
                    }
                    var (ms, tracks, video, rates48) = info;
                    _store.Change(s =>
                    {
                        var x = s.Cues.FirstOrDefault(q => q.Id == cue.Id);
                        if (x == null) return;
                        x.DurationMs = x.IsStill ? x.StillSeconds * 1000L : ms;
                        x.Missing = false;   // read just now: the file is there (again)
                        x.AudioTracks = tracks;
                        x.HasVideo = video;
                        x.AudioRates48 = rates48;
                        x.Audio = AudioChoice.Normalize(x.Audio, x);
                    });
                    // VMX (vMix recordings): decoded by libvmx; thumbnail from its first picture
                    bool vmx = video && VmxVideo.IsVmx(cue.Path);
                    if (video && !vmx) FfmpegVideo.Prepare(cue.Path);   // header read now, not at GO
                    _store.Change(s => { var x = s.Cues.FirstOrDefault(q => q.Id == cue.Id); if (x != null) x.Vmx = vmx; });
                    string thumb = Thumbs.NameFor(cue.Path);
                    if (vmx)
                    {
                        Log.Write($"VMX picture (libvmx): {cue.Path}");
                        bool t = VmxVideo.Thumb(cue.Path, thumb);
                        _store.Change(s => { var x = s.Cues.FirstOrDefault(q => q.Id == cue.Id); if (x != null) { x.Unsupported = null; x.DecodeChecked = true; x.Thumb = t ? thumb : null; x.ProbeVersion = Cue.CurrentProbe; } });
                    }
                    // can the picture be decoded? - a short test decode with the reader that plays it; its first picture is the thumbnail
                    else if (video)
                    {
                        var reason = await _engine.CheckDecodableAsync(cue.Path, thumb);
                        if (reason != null) Log.Write($"not supported: {cue.Path}: {reason}");
                        bool t = reason == null && Thumbs.Exists(thumb);
                        _store.Change(s => { var x = s.Cues.FirstOrDefault(q => q.Id == cue.Id); if (x != null) { x.Unsupported = reason; x.DecodeChecked = true; x.Thumb = t ? thumb : null; x.ProbeVersion = Cue.CurrentProbe; } });
                    }
                    else _store.Change(s => { var x = s.Cues.FirstOrDefault(q => q.Id == cue.Id); if (x != null) { x.Unsupported = null; x.DecodeChecked = true; x.ProbeVersion = Cue.CurrentProbe; } });
                }
                catch (Exception ex) { Log.Write("probe failed: " + cue.Path + ": " + ex.Message); }
                finally { ProbeSlots.Release(); }
            });
        }
    }

    /// <summary>Cues from before the audio choices / the decode check (or from an old playlist): read them once.</summary>
    private void ProbeMissing()
    {
        // also cues without a thumbnail yet (or whose thumbnail file is gone / belongs to an older version of the file)
        // also cues marked missing whose file is back (NAS reconnected, drive plugged in): probing clears the tag
        ProbeCues(_store.Read(s => s.Cues.Where(c => c.AudioTracks == null || c.HasVideo == null || !c.DecodeChecked || c.AudioRates48 == null || c.ProbeVersion < Cue.CurrentProbe
            || (c.Missing && File.Exists(c.Path))
            || (c.HasVideo == true && c.Vmx == null)
            || (c.HasVideo == true && c.Unsupported == null && File.Exists(c.Path) && (!Thumbs.Exists(c.Thumb) || c.Thumb != Thumbs.NameFor(c.Path)))).ToList()));
        Thumbs.Clean(_store.Read(s => s.Cues.Select(c => c.Thumb).ToList()));
        // picture headers of the list read ahead in the background (a cold drive must not hold up the first GO)
        var videos = _store.Read(s => s.Cues.Where(c => c.HasVideo == true && c.Vmx != true && !c.IsStill).Select(c => c.Path).ToList());
        _ = Task.Run(() => { foreach (var p in videos) FfmpegVideo.Prepare(p); });
    }

    // ================= files that cannot be played =================

    private readonly HashSet<string> _askedUnsupported = [];
    private bool _asking;

    /// <summary>
    /// A file whose picture cannot be decoded (found by the check when it was added): ask once whether to remove it (Peter).
    /// Kept, it plays its sound only with a black picture.
    /// </summary>
    private void AskUnsupported()
    {
        if (_asking) return;
        var bad = _store.Read(s => s.Cues.Where(c => c.Unsupported != null && !_askedUnsupported.Contains(c.Id)).Select(c => (c.Id, c.Name, c.Unsupported)).ToList());
        if (bad.Count == 0) return;
        _asking = true;
        try
        {
            foreach (var (id, name, reason) in bad)
            {
                _askedUnsupported.Add(id);
                var r = MessageBox.Show(this,
                    $"\"{name}\": this file format is not supported.\n\n{reason}\n\nRemove it from the list?\n(If you keep it, it plays its sound only, with a black picture.)",
                    AppTitle, MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
                if (r == DialogResult.Yes) ChangeCues(s => s.Cues.RemoveAll(c => c.Id == id));
            }
        }
        finally { _asking = false; }
    }

    private static bool IsMedia(string p) => MediaExtensions.Contains(Path.GetExtension(p).ToLowerInvariant());
}
