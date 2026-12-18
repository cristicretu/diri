// ademark-win: Windows instruments for ADEMark's Track A (zqkra/ademark TESTS.md §1.2, §1.3, A1-A11).
// It plays the part of `ademark-native` (Swift, ScreenCaptureKit + Vision + CGEvent) with
// Windows.Graphics.Capture + Windows.Media.Ocr + SendInput. It drives and measures; the runner
// (ademark_windows.py) decides what to run. Every command prints one JSON object.
using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Collections.Concurrent;
using AdemarkWin;
using static AdemarkWin.Native;

var argv = args.ToList();
if (argv.Count == 0) { Console.Error.WriteLine(Cli.Usage); return 2; }
var cmd = argv[0];
var a = new Cli(argv.Skip(1).ToArray());
try
{
    object result = cmd switch
    {
        "find" => Cmd.Find(a),
        "window" => Cmd.Window(a),
        "keys" => Cmd.Keys(a),
        "click" => Cmd.Click(a),
        "paste" => Cmd.Paste(a),
        "close" => Cmd.Close(a),
        "shot" => Cmd.Shot(a),
        "ocr" => Cmd.OcrOnce(a),
        "ocrlab" => Cmd.OcrLab(a),
        "echo" => Cmd.Echo(a),
        "watch" => Cmd.Watch(a),
        "typing" => Cmd.Typing(a),
        "scroll" => Cmd.Scroll(a),
        "sample" => Cmd.Sample(a),
        "gate" => Cmd.Gate(a),
        _ => throw new ArgumentException($"unknown command {cmd}\n{Cli.Usage}"),
    };
    Console.WriteLine(JsonSerializer.Serialize(result, new JsonSerializerOptions { WriteIndented = false }));
    return 0;
}
catch (Exception e)
{
    Console.WriteLine(JsonSerializer.Serialize(new { ok = false, error = e.Message }));
    Console.Error.WriteLine(e);
    return 1;
}

sealed class Cli
{
    public const string Usage = """
        usage: ademark-win <command> [options]
          find    --pid P                                 main window and its frame rect
          window  --pid P [--size WxH] [--pos X,Y] [--front]
          keys    --pid P (--combo C | --text T | --enter)...   real key codes, only while P is in front
          click   --pid P --at X,Y                        window-relative physical pixels
          paste   --pid P --text T                        clipboard + ctrl+v
          close   --pid P                                 WM_CLOSE, like a user closing the window
          shot    --pid P --out F.png
          ocr     --pid P --region X,Y,W,H
          echo    (--launch EXE [--arg A]... | --pid P --trigger T) --region R [--probe ademarkqz]
                  [--focus-click X,Y] [--absent-region R --absent-text W]... [--timeout-s 30] [--settle-ms 1000 --mask R...]
          watch   --pid P --trigger T --region R --text W... [--timeout-s 30] [--settle-ms 1000 --mask R...]
          typing  --pid P --region R [--count 60] [--interval-ms 250] [--focus-click X,Y]
          scroll  --pid P --at X,Y [--events 20] [--hz 60] [--delta 120]
          sample  --root-pid P... [--name exe]... [--agent exe]... [--hz 4] --duration-s S [--csv F]
          gate    [--max-cores 0.1] [--for-s 10] [--timeout-s 120]
        Triggers: combo:ctrl+n, key:enter, click:X,Y, none.
        """;
    readonly Dictionary<string, List<string>> opts = new();
    public Cli(string[] args)
    {
        for (int i = 0; i < args.Length; i++)
        {
            if (!args[i].StartsWith("--")) throw new ArgumentException($"unexpected {args[i]}");
            var key = args[i][2..];
            bool flag = i + 1 >= args.Length || (args[i + 1].StartsWith("--") && !args[i + 1].StartsWith("---"));
            if (!opts.TryGetValue(key, out var list)) opts[key] = list = new();
            if (!flag) list.Add(args[++i]); else list.Add("");
        }
    }
    public bool Has(string k) => opts.ContainsKey(k);
    public string? Get(string k) => opts.TryGetValue(k, out var l) ? l[^1] : null;
    public List<string> All(string k) => opts.TryGetValue(k, out var l) ? l : new();
    public string Req(string k) => Get(k) ?? throw new ArgumentException($"--{k} is required");
    public int Int(string k, int d) => Get(k) is { } s ? int.Parse(s, CultureInfo.InvariantCulture) : d;
    public double Dbl(string k, double d) => Get(k) is { } s ? double.Parse(s, CultureInfo.InvariantCulture) : d;
}

static class Cmd
{
    static IntPtr Hwnd(Cli a, int timeoutMs = 10000)
    {
        int pid = int.Parse(a.Req("pid"));
        var sw = Stopwatch.StartNew();
        while (true)
        {
            var h = FindMainWindow(pid);
            if (h != IntPtr.Zero) return h;
            if (sw.ElapsedMilliseconds > timeoutMs) throw new InvalidOperationException($"no window for pid {pid}");
            Thread.Sleep(5);
        }
    }

    static (int x, int y) ScreenPoint(IntPtr hwnd, string at)
    {
        var p = at.Split(',').Select(int.Parse).ToArray();
        var r = FrameBounds(hwnd);
        return (r.Left + p[0], r.Top + p[1]);
    }

    public static object Find(Cli a)
    {
        var h = Hwnd(a);
        var r = FrameBounds(h);
        var cls = new StringBuilder(256); GetClassNameW(h, cls, 256);
        var title = new StringBuilder(256); GetWindowTextW(h, title, 256);
        return new { ok = true, hwnd = h.ToInt64(), x = r.Left, y = r.Top, w = r.Right - r.Left, h = r.Bottom - r.Top, dpi = GetDpiForWindow(h), cls = cls.ToString(), title = title.ToString(), front = GetForegroundWindow() == h };
    }

    public static object Window(Cli a)
    {
        var h = Hwnd(a);
        int? x = null, y = null;
        if (a.Get("pos") is { } pos) { var p = pos.Split(',').Select(int.Parse).ToArray(); x = p[0]; y = p[1]; }
        if (a.Get("size") is { } size)
        {
            var s = size.Split('x').Select(int.Parse).ToArray();
            SetFrameSize(h, s[0], s[1], x, y);
        }
        bool front = !a.Has("front") || Front(h);
        Thread.Sleep(50);
        var r = FrameBounds(h);
        return new { ok = front, w = r.Right - r.Left, h = r.Bottom - r.Top, x = r.Left, y = r.Top };
    }

    static void EnsureFront(IntPtr h)
    {
        if (!Front(h)) throw new InvalidOperationException("the window is not in front; refusing to type into another app");
    }

    public static object Keys(Cli a)
    {
        var h = Hwnd(a);
        EnsureFront(h);
        foreach (var c in a.All("combo")) { Combo(c); Thread.Sleep(30); }
        if (a.Get("text") is { } t) foreach (var ch in t) { TypeChar(ch); Thread.Sleep(15); }
        if (a.Has("enter")) Combo("enter");
        return new { ok = true };
    }

    public static object Click(Cli a)
    {
        var h = Hwnd(a);
        EnsureFront(h);
        var (x, y) = ScreenPoint(h, a.Req("at"));
        ClickScreen(x, y);
        return new { ok = true };
    }

    public static object Paste(Cli a)
    {
        var h = Hwnd(a);
        SetClipboard(a.Req("text"));
        EnsureFront(h);
        Combo("ctrl+v");
        return new { ok = true };
    }

    public static object Close(Cli a)
    {
        var h = Hwnd(a);
        PostMessageW(h, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
        return new { ok = true, t_ns = NowNs() };
    }

    static Frame Grab(IntPtr h, int timeoutMs = 3000)
    {
        using var cap = new WindowCapture(h);
        Frame? got = null;
        using var ev = new ManualResetEventSlim();
        cap.OnFrame = f => { got ??= f; ev.Set(); };
        cap.Start();
        if (!ev.Wait(timeoutMs)) throw new TimeoutException("no frame");
        return got!;
    }

    public static object Shot(Cli a)
    {
        var f = Grab(Hwnd(a));
        Png.Write(a.Req("out"), f);
        return new { ok = true, w = f.W, h = f.H };
    }

    // Tries OCR preprocessing on saved composer crops: scale, inversion, padding.
    public static object OcrLab(Cli a)
    {
        var rows = new List<object>();
        foreach (var file in a.All("png"))
        {
            var (px, w, h) = Png.Load(file);
            var res = new Dictionary<string, string>();
            foreach (int sc in new[] { 1, 2, 3, 4 })
                foreach (bool inv in new[] { false, true })
                    foreach (int pad in new[] { 0, 40 })
                    {
                        var (q, qw, qh) = Prep(px, w, h, sc, inv, pad);
                        res[$"s{sc}{(inv ? "i" : "")}{(pad > 0 ? "p" : "")}"] = Ocr.ReadRaw(q, qw, qh);
                    }
            rows.Add(new { file = Path.GetFileName(file), res });
        }
        return rows;
    }

    public static (byte[], int, int) Prep(byte[] px, int w, int h, int sc, bool inv, int pad)
    {
        // Background: the most common colour of the corners; padding takes it.
        int sw = w * sc + 2 * pad, sh = h * sc + 2 * pad;
        var o = new byte[sw * sh * 4];
        byte b0 = px[0], g0 = px[1], r0 = px[2];
        for (int i = 0; i < sw * sh; i++) { o[i * 4] = b0; o[i * 4 + 1] = g0; o[i * 4 + 2] = r0; o[i * 4 + 3] = 255; }
        for (int y = 0; y < h * sc; y++)
            for (int x = 0; x < w * sc; x++)
                Buffer.BlockCopy(px, ((y / sc) * w + x / sc) * 4, o, ((y + pad) * sw + x + pad) * 4, 4);
        if (inv) for (int i = 0; i < sw * sh; i++) { o[i * 4] = (byte)(255 - o[i * 4]); o[i * 4 + 1] = (byte)(255 - o[i * 4 + 1]); o[i * 4 + 2] = (byte)(255 - o[i * 4 + 2]); }
        return (o, sw, sh);
    }

    public static object OcrOnce(Cli a)
    {
        var f = Grab(Hwnd(a));
        return new { ok = true, text = Ocr.ReadFrame(f, Rect.Parse(a.Req("region"))) };
    }

    // ---- triggers --------------------------------------------------------------------------------

    static void Fire(IntPtr h, string trigger)
    {
        if (trigger == "none" || trigger == "") return;
        var (kind, arg) = trigger.IndexOf(':') is int i and >= 0 ? (trigger[..i], trigger[(i + 1)..]) : (trigger, "");
        switch (kind)
        {
            case "combo": Combo(arg); break;
            case "key": Combo(arg); break;
            case "click": { var (x, y) = ScreenPoint(h, arg); ClickScreen(x, y); break; }
            default: throw new ArgumentException($"unknown trigger {trigger}");
        }
    }

    // ---- probe matching (TESTS.md §1.3 steps 6, "first read", "real echo") -----------------------

    /// The longest run of `word` that is a stretch of the repeated probe.
    static int ProbeRun(string word, string probe)
    {
        string rep = string.Concat(Enumerable.Repeat(probe, 40));
        int best = 0;
        for (int i = 0; i < word.Length; i++)
            for (int len = word.Length - i; len > best; len--)
                if (rep.Contains(word.Substring(i, len), StringComparison.Ordinal)) { best = len; break; }
        return best;
    }

    /// A word of the OCR text that is typed probe: it holds a probe pair, and all but at most 2 of its
    /// letters are one stretch of the repeated probe (one last l/i/1 is the caret). Words already on
    /// screen before the trigger never count.
    public static (bool ok, string word, int chars) FindProbe(string text, string probe, HashSet<string> before)
    {
        foreach (var raw in text.Split(new[] { ' ', '\n', '\t' }, StringSplitOptions.RemoveEmptyEntries))
        {
            var word = new string(raw.Where(char.IsLetterOrDigit).ToArray()).ToLowerInvariant();
            if (word.Length >= 3 && "li1".Contains(word[^1])) word = word[..^1];
            if (word.Length < 2 || before.Contains(word)) continue;
            int run = ProbeRun(word, probe);
            int slack = word.Length >= 5 ? 2 : 0;
            if (run >= 2 && run >= word.Length - slack) return (true, word, word.Length);
        }
        return (false, "", 0);
    }

    static bool HasMarker(string text, IEnumerable<string> words)
    {
        var flat = text.Replace(" ", "").Replace("\n", "").ToLowerInvariant();
        foreach (var w in words)
        {
            var t = w.Replace(" ", "").ToLowerInvariant();
            if (flat.Contains(t)) return true;
            // One substituted letter in a window of the marker's length (the A3/A11 rule).
            for (int i = 0; i + t.Length <= flat.Length; i++)
            {
                int miss = 0;
                for (int j = 0; j < t.Length && miss <= 1; j++) if (flat[i + j] != t[j]) miss++;
                if (miss <= 1) return true;
            }
        }
        return false;
    }

    static HashSet<string> Words(string text) =>
        text.Split(new[] { ' ', '\n', '\t' }, StringSplitOptions.RemoveEmptyEntries)
            .Select(w => new string(w.Where(char.IsLetterOrDigit).ToArray()).ToLowerInvariant()).Where(w => w.Length > 0).ToHashSet();

    // ---- settle (TESTS.md §1.3 "visually settled") ---------------------------------------------

    sealed class Settle
    {
        readonly List<Rect> masks; byte[]? prev; public long LastChangeNs;
        public Settle(List<Rect> masks) => this.masks = masks;
        static bool Masked(List<Rect> m, int x, int y) => m.Any(r => x >= r.X && x < r.X + r.W && y >= r.Y && y < r.Y + r.H);
        /// Samples a 4-pixel grid; a frame changes when any unmasked sample moves by more than 24.
        public void Add(Frame f)
        {
            int gw = f.W / 4, gh = f.H / 4;
            var cur = new byte[gw * gh];
            for (int y = 0; y < gh; y++)
                for (int x = 0; x < gw; x++)
                {
                    int o = (y * 4) * f.Stride + (x * 4) * 4;
                    cur[y * gw + x] = (byte)((f.Px[o] + f.Px[o + 1] * 2 + f.Px[o + 2]) >> 2);
                }
            if (prev == null || prev.Length != cur.Length) { LastChangeNs = f.TNs; prev = cur; return; }
            for (int y = 0; y < gh; y++)
                for (int x = 0; x < gw; x++)
                    if (Math.Abs(cur[y * gw + x] - prev[y * gw + x]) > 24 && !Masked(masks, x * 4, y * 4)) { LastChangeNs = f.TNs; prev = cur; return; }
            prev = cur;
        }
    }

    // ---- echo: A1, A2, A3 --------------------------------------------------------------------------

    public static object Echo(Cli a)
    {
        var region = Rect.Parse(a.Req("region"));
        string probe = a.Get("probe") ?? "ademarkqz";
        double timeout = a.Dbl("timeout-s", 30);
        var absentRegion = a.Get("absent-region") is { } ar ? Rect.Parse(ar) : (Rect?)null;
        var absentText = a.All("absent-text");
        int settleMs = a.Int("settle-ms", 0);
        var masks = a.All("mask").Select(Rect.Parse).ToList();
        masks.Add(region); // the caret blinks in the composer

        WindowCapture.Device(); Ocr.Warm(); // made before the stopwatch starts
        long t0 = long.MaxValue; int pid; IntPtr hwnd; Process? launched = null; bool granted = false;
        HashSet<string> before = new();
        string beforeAbsent = "";
        var queue = new BlockingCollection<Frame>(new ConcurrentQueue<Frame>(), 240);
        var settle = new Settle(masks);
        WindowCapture cap;
        // The capture runs before t0 in both paths, so its start-up is never inside the measurement.
        if (a.Get("launch") is { } exe)
        {
            var at = (a.Get("monitor-at") ?? "100,40").Split(',').Select(int.Parse).ToArray();
            var (mon, ml, mt) = MonitorAt(at[0], at[1]);
            cap = WindowCapture.ForMonitor(mon);
            cap.OnFrame = f => { if (f.TNs >= Interlocked.Read(ref t0)) queue.TryAdd(f); };
            cap.Start();
            Thread.Sleep(200);
            // ShellExecute, like ADEMark's NSWorkspace.openApplication: the app inherits our environment
            // but none of our handles, so a caller reading our stdout never waits on the app's lifetime.
            var psi = new ProcessStartInfo(exe) { UseShellExecute = true, WorkingDirectory = a.Get("cwd") ?? Path.GetDirectoryName(exe)! };
            foreach (var arg in a.All("arg")) psi.ArgumentList.Add(arg);
            // A double-click launches from Explorer, the app in front, so the new app may take the front;
            // launched from here (not in front) it may not, and its window would stand inactive for a probe slot.
            granted = GrantForeground();
            Interlocked.Exchange(ref t0, NowNs());
            launched = Process.Start(psi)!;
            pid = launched.Id;
            hwnd = IntPtr.Zero;
            var sw = Stopwatch.StartNew();
            while ((hwnd = FindMainWindow(pid)) == IntPtr.Zero)
            {
                if (sw.Elapsed.TotalSeconds > timeout) { cap.Dispose(); return new { ok = false, reason = "timed_out", stage = "window", pid }; }
                if (launched.HasExited) { cap.Dispose(); return new { ok = false, reason = $"exited {launched.ExitCode} before a window", pid }; }
                Thread.Sleep(1);
            }
            var fb = FrameBounds(hwnd);
            cap.Clip = new Rect(fb.Left - ml, fb.Top - mt, fb.Right - fb.Left, fb.Bottom - fb.Top);
        }
        else
        {
            pid = int.Parse(a.Req("pid"));
            hwnd = Hwnd(a);
            EnsureFront(hwnd);
            cap = new WindowCapture(hwnd);
            Frame? first = null;
            using (var got = new ManualResetEventSlim())
            {
                cap.OnFrame = f => { first ??= f; got.Set(); };
                cap.Start();
                if (!got.Wait(3000)) { cap.Dispose(); return new { ok = false, reason = "no frame before the trigger", pid }; }
            }
            cap.OnFrame = f => { if (f.TNs >= Interlocked.Read(ref t0)) queue.TryAdd(f); };
            before = Words(Ocr.ReadFrame(first!, region));
            if (absentRegion is Rect r0) beforeAbsent = Ocr.ReadFrame(first!, r0);
            if (absentText.Count > 0 && !HasMarker(beforeAbsent, absentText))
            { cap.Dispose(); return new { ok = false, reason = "the seeded thread's marker was not on screen before the action", pid }; }
            Interlocked.Exchange(ref t0, NowNs());
            Fire(hwnd, a.Req("trigger"));
        }
        long tWindowFound = NowNs();

        // Probe typist: one character every 50 ms ±20 %, only while the window is in front. It starts
        // the moment the window exists, before the capture, so the instrument never delays the keys.
        long ready = 0; int typed = 0, skipped = 0; bool clicked = false;
        var trail = new List<string>(); bool dump = a.Has("dump");
        var rnd = new Random(1);
        var stop = new CancellationTokenSource();
        var typist = new Thread(() =>
        {
            while (!stop.IsCancellationRequested)
            {
                if (GetForegroundWindow() == hwnd)
                {
                    if (!clicked && a.Get("focus-click") is { } fc) { var (x, y) = ScreenPoint(hwnd, fc); ClickScreen(x, y); clicked = true; }
                    TypeChar(probe[typed % probe.Length]); typed++;
                    lock (trail) trail.Add($"key {Ms(NowNs(), Interlocked.Read(ref t0))} {probe[(typed - 1) % probe.Length]}");
                }
                else { skipped++; Front(hwnd); }
                Thread.Sleep((int)(50 * (0.8 + 0.4 * rnd.NextDouble())));
            }
        }) { IsBackground = true, Priority = ThreadPriority.AboveNormal };
        typist.Start();

        using var capture = cap;

        string readyText = ""; int firstRead = 0; byte[]? lastCrop = null; string lastText = "";
        var deadline = Stopwatch.StartNew();
        long settledNs = 0;
        while (deadline.Elapsed.TotalSeconds < timeout)
        {
            if (!queue.TryTake(out var f, 100)) { if (ready != 0 && settleMs > 0 && NowNs() - settle.LastChangeNs > settleMs * 1_000_000L) break; continue; }
            if (settleMs > 0) settle.Add(f);
            if (ready != 0)
            {
                if (settleMs == 0) break;
                if (f.TNs - settle.LastChangeNs > settleMs * 1_000_000L || f.TNs - ready > 5_000_000_000L) break;
                continue;
            }
            var crop = f.Crop(region, out int w, out int h);
            string text = lastCrop != null && crop.AsSpan().SequenceEqual(lastCrop) ? lastText : Ocr.Read(crop, w, h);
            lastCrop = crop; lastText = text;
            if (dump) lock (trail) trail.Add($"frame {Ms(f.TNs, t0)} '{text}'");
            if (a.Get("dump-png") is { } dp) { Directory.CreateDirectory(dp); Png.WriteRaw(Path.Combine(dp, $"f{Ms(f.TNs, t0):0000.00}.png"), crop, w, h); }
            var (ok, word, chars) = FindProbe(text, probe, before);
            if (!ok) continue;
            if (absentRegion is Rect rr && absentText.Count > 0 && HasMarker(Ocr.ReadFrame(f, rr), absentText)) continue;
            ready = f.TNs; readyText = word; firstRead = chars;
            stop.Cancel();
        }
        stop.Cancel(); typist.Join();
        if (settleMs > 0 && ready != 0) settledNs = Math.Max(settle.LastChangeNs, ready);

        // A3 step 4: the old thread must be gone right after Ready.
        bool markerAfter = false;
        if (ready != 0 && absentRegion is Rect r2 && absentText.Count > 0)
        {
            var end = Stopwatch.StartNew();
            while (end.ElapsedMilliseconds < 1000) { if (queue.TryTake(out var f, 50) && HasMarker(Ocr.ReadFrame(f, r2), absentText)) { markerAfter = true; break; } }
            if (!markerAfter) markerAfter = HasMarker(Ocr.ReadFrame(Grab(hwnd), r2), absentText);
        }
        // Clear the composer: Ctrl+A, then Backspace. Never Enter.
        if (GetForegroundWindow() == hwnd) { Combo("ctrl+a"); Thread.Sleep(20); Combo("backspace"); }

        if (ready == 0) return new { ok = false, reason = "timed_out", stage = "ready", pid, typed, skipped, last_text = lastText, t_window_ms = Ms(cap.FirstFrameNs, t0) };
        if (firstRead > 18) return new { ok = false, reason = $"the composer region read the probe late: {firstRead} characters at the first read", pid };
        if (markerAfter) return new { ok = false, reason = "the old thread was still on screen after Ready", pid };
        return new
        {
            ok = true, pid, t0_ns = t0,
            t_window_ms = Ms(cap.FirstFrameNs, t0), t_window_found_ms = Ms(tWindowFound, t0),
            t_ready_ms = Ms(ready, t0), t_settled_ms = settledNs != 0 ? Ms(settledNs, t0) : (double?)null,
            first_read_chars = firstRead, ready_word = readyText, typed, skipped, frames = cap.Frames, focus_click = clicked,
            foreground_granted = granted, trail = dump ? trail : null,
        };
    }

    static double Ms(long t, long t0) => t == 0 ? double.NaN : Math.Round((t - t0) / 1e6, 2);

    // ---- watch: A4 first word, A11 open/switch ---------------------------------------------------

    public static object Watch(Cli a)
    {
        var h = Hwnd(a);
        var region = Rect.Parse(a.Req("region"));
        var texts = a.All("text");
        double timeout = a.Dbl("timeout-s", 30);
        int settleMs = a.Int("settle-ms", 0);
        var masks = a.All("mask").Select(Rect.Parse).ToList();
        EnsureFront(h);
        using var cap = new WindowCapture(h);
        var queue = new BlockingCollection<Frame>(new ConcurrentQueue<Frame>(), 600);
        var settle = new Settle(masks);
        cap.OnFrame = f => queue.TryAdd(f);
        cap.Start();
        // Let the first (current) frame arrive so the trigger is not raced by capture start-up.
        var warm = Stopwatch.StartNew();
        while (cap.Frames == 0 && warm.ElapsedMilliseconds < 500) Thread.Sleep(2);
        while (queue.TryTake(out var f0)) { if (settleMs > 0) settle.Add(f0); }
        string pre = Ocr.ReadFrame(Grab(h), region);
        if (texts.Count > 0 && HasExact(pre, texts) && !a.Has("allow-present"))
            return new { ok = false, reason = "the text was already on screen before the trigger" };

        long t0 = NowNs();
        Fire(h, a.Req("trigger"));
        long found = 0, settled = 0; string seen = ""; byte[]? lastCrop = null;
        var sw = Stopwatch.StartNew();
        while (sw.Elapsed.TotalSeconds < timeout)
        {
            if (!queue.TryTake(out var f, 100))
            {
                if (found != 0 && (settleMs == 0 || NowNs() - Math.Max(settle.LastChangeNs, found) > settleMs * 1_000_000L)) break;
                continue;
            }
            if (f.TNs < t0) { if (settleMs > 0) settle.Add(f); continue; }
            if (settleMs > 0) settle.Add(f);
            if (found == 0)
            {
                var crop = f.Crop(region, out int w, out int hh);
                if (lastCrop != null && crop.AsSpan().SequenceEqual(lastCrop)) continue;
                lastCrop = crop;
                seen = Ocr.Read(crop, w, hh);
                if (HasExact(seen, texts)) found = f.TNs;
            }
            else if (settleMs == 0) break;
            else if (f.TNs - Math.Max(settle.LastChangeNs, found) > settleMs * 1_000_000L || f.TNs - found > 5_000_000_000L) break;
        }
        if (found == 0) return new { ok = false, reason = "timed_out", t0_ns = t0, last_text = seen.Length > 300 ? seen[..300] : seen };
        settled = settleMs > 0 ? Math.Max(settle.LastChangeNs, found) : 0;
        return new { ok = true, t0_ns = t0, found_ns = found, t_found_ms = Ms(found, t0), t_settled_ms = settled != 0 ? Ms(settled, t0) : (double?)null, frames = cap.Frames };
    }

    static bool HasExact(string text, List<string> words)
    {
        var flat = text.Replace(" ", "").Replace("\n", "");
        return words.Any(w => flat.Contains(w.Replace(" ", ""), StringComparison.OrdinalIgnoreCase));
    }

    // ---- typing: A8 --------------------------------------------------------------------------------

    public static object Typing(Cli a)
    {
        var h = Hwnd(a);
        var region = Rect.Parse(a.Req("region"));
        int count = a.Int("count", 60), interval = a.Int("interval-ms", 250);
        string probe = a.Get("probe") ?? "ademarkqz";
        EnsureFront(h);
        if (a.Get("focus-click") is { } fc) { var (x, y) = ScreenPoint(h, fc); ClickScreen(x, y); Thread.Sleep(300); }
        using var cap = new WindowCapture(h);
        var crops = new List<(long t, byte[] px, int w, int hh)>();
        cap.OnFrame = f => { var c = f.Crop(region, out int w, out int hh); lock (crops) crops.Add((f.TNs, c, w, hh)); };
        cap.Start();
        Thread.Sleep(1300);
        var keys = new List<long>();
        var rnd = new Random(8);
        int skipped = 0;
        for (int i = 0; i < count; i++)
        {
            if (GetForegroundWindow() != h) { skipped++; Front(h); }
            else { keys.Add(NowNs()); TypeChar(probe[i % probe.Length]); }
            Thread.Sleep((int)(interval * (0.8 + 0.4 * rnd.NextDouble())));
        }
        Thread.Sleep(2000);
        cap.OnFrame = null;
        Combo("ctrl+a"); Thread.Sleep(20); Combo("backspace");

        List<(long t, byte[] px, int w, int hh)> frames;
        lock (crops) frames = crops.OrderBy(c => c.t).ToList();
        var lat = new List<double>(); int missed = 0;
        foreach (var tk in keys)
        {
            // Reference: every frame of the 1.2 s before the key, plus the last frame before that.
            var refs = frames.Where(f => f.t <= tk && f.t >= tk - 1_200_000_000L).ToList();
            var lastBefore = frames.LastOrDefault(f => f.t < tk - 1_200_000_000L);
            if (lastBefore.px != null) refs.Add(lastBefore);
            if (refs.Count == 0) { missed++; continue; }
            var hit = frames.FirstOrDefault(f => f.t > tk && f.t <= tk + 2_000_000_000L && refs.All(r => DiffColumns(f.px, r.px, f.w, f.hh) >= 3));
            if (hit.px == null) missed++; else lat.Add((hit.t - tk) / 1e6);
        }
        lat.Sort();
        return new
        {
            ok = true, keys = keys.Count, skipped, missed, frames = frames.Count,
            p50_ms = Pct(lat, 0.5), p95_ms = Pct(lat, 0.95), max_ms = lat.Count > 0 ? lat[^1] : double.NaN, latencies_ms = lat,
        };
    }

    static int DiffColumns(byte[] a, byte[] b, int w, int h)
    {
        if (a.Length != b.Length) return int.MaxValue;
        int cols = 0;
        for (int x = 0; x < w; x++)
            for (int y = 0; y < h; y++)
            {
                int o = (y * w + x) * 4;
                if (Math.Abs(a[o] - b[o]) + Math.Abs(a[o + 1] - b[o + 1]) + Math.Abs(a[o + 2] - b[o + 2]) > 48) { cols++; break; }
            }
        return cols;
    }

    public static double Pct(List<double> sorted, double q)
    {
        if (sorted.Count == 0) return double.NaN;
        double pos = (sorted.Count - 1) * q; int lo = (int)Math.Floor(pos), hi = (int)Math.Ceiling(pos);
        return Math.Round(sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo), 2);
    }

    // ---- scroll: A11 -------------------------------------------------------------------------------

    public static object Scroll(Cli a)
    {
        var h = Hwnd(a);
        EnsureFront(h);
        var (x, y) = ScreenPoint(h, a.Req("at"));
        SetCursorPos(x, y);
        int events = a.Int("events", 20), hz = a.Int("hz", 60), delta = a.Int("delta", 120);
        using var cap = new WindowCapture(h);
        var times = new List<long>();
        cap.OnFrame = f => { lock (times) times.Add(f.TNs); };
        cap.Start();
        Thread.Sleep(300);
        long period = 1_000_000_000L / hz;
        long first = NowNs(), next = first;
        for (int i = 0; i < events; i++)
        {
            while (NowNs() < next) Thread.SpinWait(50);
            Wheel(delta);
            next += period;
        }
        long end = next; // last event plus one interval
        Thread.Sleep(300);
        List<long> ts; lock (times) ts = times.Where(t => t >= first && t <= end).OrderBy(t => t).ToList();
        var seq = new List<long> { first }; seq.AddRange(ts); seq.Add(end);
        int gaps = 0; double worst = 0;
        for (int i = 1; i < seq.Count; i++) { double g = (seq[i] - seq[i - 1]) / 1e6; if (g > 33) gaps++; worst = Math.Max(worst, g); }
        return new { ok = true, gaps_over_33ms = gaps, frames = ts.Count, worst_gap_ms = Math.Round(worst, 2) };
    }

    // ---- sampler: A5, A6, A7, A9 -----------------------------------------------------------------

    public static object Sample(Cli a)
    {
        var roots = a.All("root-pid").Select(int.Parse).ToHashSet();
        var names = a.All("name").Select(n => n.ToLowerInvariant()).ToHashSet();
        var agentNames = a.All("agent").Select(n => n.ToLowerInvariant()).ToHashSet();
        if (agentNames.Count == 0) agentNames = new() { "claude.exe", "codex.exe" };
        double hz = a.Dbl("hz", 4), dur = a.Dbl("duration-s", 60);
        var csv = a.Get("csv") is { } path ? new StreamWriter(path) : null;
        csv?.WriteLine("t_ns,pid,ppid,group,exe,private_ws_b,ws_b,commit_b,cpu_user_ns,cpu_sys_ns");
        var appTicks = new List<double>(); var agentTicks = new List<double>(); var counts = new List<int>();
        var firstCpu = new Dictionary<int, long>(); var lastCpu = new Dictionary<int, long>();
        var handles = new Dictionary<int, IntPtr>();
        var seen = new Dictionary<int, string>();
        var seenGroup = new Dictionary<int, string>();
        long tStart = NowNs(); long period = (long)(1e9 / hz); long next = tStart;
        long tEnd = tStart + (long)(dur * 1e9);
        List<Proc> procs = Processes(); long procsAt = tStart;
        while (NowNs() < tEnd)
        {
            long t = NowNs();
            if (t - procsAt > 1_000_000_000L) { procs = Processes(); procsAt = t; }
            var byPid = procs.ToDictionary(p => p.Pid);
            // Attributed: a root, a named exe, or a descendant of either. Agents: the subtree under an agent exe.
            var attributed = new Dictionary<int, string>();
            string GroupOf(Proc p)
            {
                if (attributed.TryGetValue(p.Pid, out var g)) return g;
                string res = "";
                if (roots.Contains(p.Pid) || names.Contains(p.Exe.ToLowerInvariant())) res = agentNames.Contains(p.Exe.ToLowerInvariant()) ? "agents" : "app";
                if (res == "" && byPid.TryGetValue(p.Ppid, out var parent) && parent.Pid != p.Pid && Depth(p) < 32)
                {
                    var pg = GroupOf(parent);
                    if (pg != "") res = pg == "agents" || agentNames.Contains(p.Exe.ToLowerInvariant()) ? "agents" : "app";
                }
                attributed[p.Pid] = res;
                return res;
            }
            int Depth(Proc p) { int d = 0; var cur = p; while (byPid.TryGetValue(cur.Ppid, out var par) && par.Pid != cur.Pid && d < 40) { cur = par; d++; } return d; }
            double app = 0, agents = 0; int agentRoots = 0;
            foreach (var p in procs)
            {
                var g = GroupOf(p);
                if (g == "") continue;
                if (!handles.TryGetValue(p.Pid, out var hnd)) handles[p.Pid] = hnd = OpenProcess(0x1000 | 0x0010, false, (uint)p.Pid);
                if (hnd == IntPtr.Zero) continue;
                if (!GetProcessMemoryInfo(hnd, out var mem, (uint)System.Runtime.InteropServices.Marshal.SizeOf<PROCESS_MEMORY_COUNTERS_EX2>())) continue;
                GetProcessTimes(hnd, out _, out long exit, out long k, out long u);
                if (exit != 0) continue;
                long cpu = (k + u) * 100;
                if (!firstCpu.ContainsKey(p.Pid)) firstCpu[p.Pid] = t - tStart < period * 2 ? cpu : 0; // a process born in the window counts whole
                lastCpu[p.Pid] = cpu;
                seen[p.Pid] = p.Exe;
                seenGroup[p.Pid] = g;
                double mb = (double)(ulong)mem.PrivateWorkingSetSize / 1048576.0;
                if (g == "agents") { agents += mb; if (agentNames.Contains(p.Exe.ToLowerInvariant()) && !(byPid.TryGetValue(p.Ppid, out var pp) && agentNames.Contains(pp.Exe.ToLowerInvariant()))) agentRoots++; }
                else app += mb;
                csv?.WriteLine($"{t},{p.Pid},{p.Ppid},{g},{p.Exe},{(ulong)mem.PrivateWorkingSetSize},{(ulong)mem.WorkingSetSize},{(ulong)mem.PrivateUsage},{u * 100},{k * 100}");
            }
            appTicks.Add(app); agentTicks.Add(agents); counts.Add(agentRoots);
            next += period;
            long sleep = (next - NowNs()) / 1_000_000;
            if (sleep > 0) Thread.Sleep((int)sleep);
        }
        long wall = NowNs() - tStart;
        double appCpu = 0, agentCpu = 0;
        foreach (var (pid, last) in lastCpu)
        {
            double d = last - firstCpu[pid];
            if (seenGroup.TryGetValue(pid, out var g) && g == "agents") agentCpu += d; else appCpu += d;
        }
        foreach (var hnd in handles.Values) if (hnd != IntPtr.Zero) CloseHandle(hnd);
        csv?.Dispose();
        var sa = appTicks.OrderBy(x => x).ToList(); var sg = agentTicks.OrderBy(x => x).ToList();
        var tot = appTicks.Zip(agentTicks, (x, y) => x + y).OrderBy(x => x).ToList();
        return new
        {
            ok = true, ticks = appTicks.Count,
            app_mb_median = Pct(sa, 0.5), app_mb_p95 = Pct(sa, 0.95), agents_mb_median = Pct(sg, 0.5), agents_mb_p95 = Pct(sg, 0.95),
            total_mb_median = Pct(tot, 0.5), total_mb_p95 = Pct(tot, 0.95),
            agent_count_median = counts.Count > 0 ? counts.OrderBy(c => c).ElementAt(counts.Count / 2) : 0,
            app_cpu_pct = Math.Round(appCpu / wall * 100, 3), agents_cpu_pct = Math.Round(agentCpu / wall * 100, 3),
            processes = seen.Values.GroupBy(x => x).ToDictionary(g => g.Key, g => g.Count()),
            app_mb_first = appTicks.Count > 0 ? Math.Round(appTicks[0], 2) : 0, app_mb_last = appTicks.Count > 0 ? Math.Round(appTicks[^1], 2) : 0,
        };
    }

    // ---- gate: TESTS.md A1 step 4 ----------------------------------------------------------------

    [System.Runtime.InteropServices.DllImport("kernel32.dll")] static extern bool GetSystemTimes(out long idle, out long kernel, out long user);

    public static object Gate(Cli a)
    {
        double maxCores = a.Dbl("max-cores", 0.1), forS = a.Dbl("for-s", 10), timeout = a.Dbl("timeout-s", 120);
        int self = Environment.ProcessId;
        var sw = Stopwatch.StartNew(); var quiet = Stopwatch.StartNew();
        GetSystemTimes(out long i0, out long k0, out long u0); long w0 = NowNs();
        double worst = 0;
        while (sw.Elapsed.TotalSeconds < timeout)
        {
            Thread.Sleep(500);
            GetSystemTimes(out long i1, out long k1, out long u1); long w1 = NowNs();
            double busyNs = ((k1 - k0) + (u1 - u0) - (i1 - i0)) * 100.0;
            double cores = busyNs / (w1 - w0);
            (i0, k0, u0, w0) = (i1, k1, u1, w1);
            if (cores > maxCores) { worst = cores; quiet.Restart(); }
            if (quiet.Elapsed.TotalSeconds >= forS) return new { ok = true, waited_s = Math.Round(sw.Elapsed.TotalSeconds, 1) };
        }
        return new { ok = false, reason = "not quiet", last_cores = Math.Round(worst, 3) };
    }
}
