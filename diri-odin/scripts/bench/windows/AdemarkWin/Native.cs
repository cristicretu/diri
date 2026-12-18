using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace AdemarkWin;

/// Win32: windows, input, clipboard and the host clock. Every timestamp in this tool is
/// QueryPerformanceCounter in nanoseconds, the clock of Windows.Graphics.Capture's
/// SystemRelativeTime and of Python's time.perf_counter_ns (the replay server's log).
static unsafe class Native
{
    public static long NowNs() => (long)(Stopwatch.GetTimestamp() * (1_000_000_000.0 / Stopwatch.Frequency));

    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

    public delegate bool EnumWindowsProc(IntPtr hwnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd, uint cmd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT r);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hwnd, out RECT r);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hwnd, ref POINT p);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, uint flags);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr hwnd, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hwnd, StringBuilder sb, int max);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hwnd, StringBuilder sb, int max);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out RECT r, int size);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out int v, int size);

    [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags; }
    [DllImport("user32.dll")] public static extern IntPtr MonitorFromPoint(POINT p, uint flags);
    [DllImport("user32.dll")] public static extern bool GetMonitorInfoW(IntPtr mon, ref MONITORINFO info);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int pid);

    /// The monitor at screen point (x, y), and its top-left corner.
    public static (IntPtr mon, int left, int top) MonitorAt(int x, int y)
    {
        var mon = MonitorFromPoint(new POINT { X = x, Y = y }, 2 /*NEAREST*/);
        var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
        GetMonitorInfoW(mon, ref mi);
        return (mon, mi.rcMonitor.Left, mi.rcMonitor.Top);
    }

    const uint GW_OWNER = 4;
    public const uint WM_CLOSE = 0x0010;

    /// The main top-level window of `pid`: visible, unowned, not cloaked, largest area.
    public static IntPtr FindMainWindow(int pid)
    {
        IntPtr best = IntPtr.Zero; long bestArea = 0;
        EnumWindows((h, _) =>
        {
            GetWindowThreadProcessId(h, out uint p);
            if (p != (uint)pid || !IsWindowVisible(h) || GetWindow(h, GW_OWNER) != IntPtr.Zero) return true;
            if (DwmGetWindowAttribute(h, 14 /*DWMWA_CLOAKED*/, out int cloaked, 4) == 0 && cloaked != 0) return true;
            GetWindowRect(h, out var r);
            long area = (long)(r.Right - r.Left) * (r.Bottom - r.Top);
            if (area > bestArea && r.Right - r.Left > 50) { best = h; bestArea = area; }
            return true;
        }, IntPtr.Zero);
        return best;
    }

    /// The window's visible frame on screen (DWMWA_EXTENDED_FRAME_BOUNDS: no invisible resize border).
    /// Windows.Graphics.Capture frames cover exactly this rectangle, so regions are frame pixels.
    public static RECT FrameBounds(IntPtr hwnd)
    {
        if (DwmGetWindowAttribute(hwnd, 9, out RECT r, Marshal.SizeOf<RECT>()) == 0) return r;
        GetWindowRect(hwnd, out r);
        return r;
    }

    public static void SetFrameSize(IntPtr hwnd, int w, int h, int? x = null, int? y = null)
    {
        ShowWindow(hwnd, 9 /*SW_RESTORE*/);
        GetWindowRect(hwnd, out var outer);
        var frame = FrameBounds(hwnd);
        // The outer rect is the visible frame plus an invisible resize border on each side.
        int bl = frame.Left - outer.Left, bt = frame.Top - outer.Top;
        int br = outer.Right - frame.Right, bb = outer.Bottom - frame.Bottom;
        int fx = x ?? frame.Left, fy = y ?? frame.Top;
        SetWindowPos(hwnd, IntPtr.Zero, fx - bl, fy - bt, w + bl + br, h + bt + bb, 0x0004 /*NOZORDER*/ | 0x0010 /*NOACTIVATE*/);
    }

    // ---- input ---------------------------------------------------------------------------------
    [StructLayout(LayoutKind.Sequential)] struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct MOUSEINPUT { public int dx, dy; public int mouseData; public uint dwFlags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] struct INPUTUNION { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
    [StructLayout(LayoutKind.Sequential)] struct INPUT { public uint type; public INPUTUNION u; }
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint n, INPUT[] inputs, int size);
    [DllImport("user32.dll")] static extern uint MapVirtualKeyW(uint code, uint type);
    [DllImport("user32.dll")] static extern short VkKeyScanW(char c);

    const uint KEYUP = 0x0002, EXTENDED = 0x0001;

    static INPUT Key(ushort vk, bool up)
    {
        uint flags = up ? KEYUP : 0;
        if (vk is 0x21 or 0x22 or 0x23 or 0x24 or 0x25 or 0x26 or 0x27 or 0x28 or 0x2D or 0x2E) flags |= EXTENDED;
        return new INPUT { type = 1, u = new INPUTUNION { ki = new KEYBDINPUT { wVk = vk, wScan = (ushort)MapVirtualKeyW(vk, 0), dwFlags = flags } } };
    }

    static readonly Dictionary<string, ushort> Named = new()
    {
        ["ctrl"] = 0x11, ["control"] = 0x11, ["shift"] = 0x10, ["alt"] = 0x12, ["win"] = 0x5B,
        ["enter"] = 0x0D, ["return"] = 0x0D, ["escape"] = 0x1B, ["esc"] = 0x1B, ["tab"] = 0x09,
        ["backspace"] = 0x08, ["delete"] = 0x2E, ["space"] = 0x20, ["up"] = 0x26, ["down"] = 0x28,
        ["left"] = 0x25, ["right"] = 0x27, ["home"] = 0x24, ["end"] = 0x23, ["pageup"] = 0x21, ["pagedown"] = 0x22,
        ["comma"] = 0xBC, ["period"] = 0xBE, ["slash"] = 0xBF,
    };

    static ushort VkFor(string name)
    {
        if (Named.TryGetValue(name, out var vk)) return vk;
        if (name.Length == 1) return (ushort)(VkKeyScanW(name[0]) & 0xFF);
        if (name.StartsWith('f') && int.TryParse(name[1..], out int f) && f is >= 1 and <= 24) return (ushort)(0x70 + f - 1);
        throw new ArgumentException($"unknown key: {name}");
    }

    /// Presses a combo like "ctrl+n" or "ctrl+shift+p": the real key codes, as Diri reads them.
    public static void Combo(string combo)
    {
        var keys = combo.ToLowerInvariant().Split('+').Select(VkFor).ToArray();
        var list = new List<INPUT>();
        foreach (var k in keys) list.Add(Key(k, false));
        foreach (var k in keys.Reverse()) list.Add(Key(k, true));
        SendInput((uint)list.Count, list.ToArray(), Marshal.SizeOf<INPUT>());
    }

    /// Types one character with its real key code (and shift when the layout needs it).
    public static void TypeChar(char c)
    {
        short scan = VkKeyScanW(c);
        if (scan == -1) throw new ArgumentException($"cannot type {c}");
        ushort vk = (ushort)(scan & 0xFF);
        bool shift = (scan & 0x100) != 0;
        var list = new List<INPUT>();
        if (shift) list.Add(Key(0x10, false));
        list.Add(Key(vk, false)); list.Add(Key(vk, true));
        if (shift) list.Add(Key(0x10, true));
        SendInput((uint)list.Count, list.ToArray(), Marshal.SizeOf<INPUT>());
    }

    public static void ClickScreen(int x, int y)
    {
        SetCursorPos(x, y);
        var down = new INPUT { type = 0, u = new INPUTUNION { mi = new MOUSEINPUT { dwFlags = 0x0002 } } };
        var up = new INPUT { type = 0, u = new INPUTUNION { mi = new MOUSEINPUT { dwFlags = 0x0004 } } };
        SendInput(2, new[] { down, up }, Marshal.SizeOf<INPUT>());
    }

    public static void Wheel(int delta)
    {
        var w = new INPUT { type = 0, u = new INPUTUNION { mi = new MOUSEINPUT { dwFlags = 0x0800, mouseData = delta } } };
        SendInput(1, new[] { w }, Marshal.SizeOf<INPUT>());
    }

    /// Brings `hwnd` to the front. Windows lets a process take the foreground only if it got the last
    /// input event, so an Alt tap (which no app sees as a shortcut on its own) comes first.
    public static bool Front(IntPtr hwnd)
    {
        if (GetForegroundWindow() == hwnd) return true;
        var alt = new[] { Key(0x12, false), Key(0x12, true) };
        SendInput(2, alt, Marshal.SizeOf<INPUT>());
        ShowWindow(hwnd, 9);
        BringWindowToTop(hwnd);
        SetForegroundWindow(hwnd);
        for (int i = 0; i < 50 && GetForegroundWindow() != hwnd; i++) Thread.Sleep(10);
        return GetForegroundWindow() == hwnd;
    }

    // Lets the next process take the front, as Explorer does for a double-clicked app. Windows allows
    // the grant only from the process that sent the last input, hence the Alt tap (as in Front).
    public static bool GrantForeground()
    {
        var alt = new[] { Key(0x12, false), Key(0x12, true) };
        SendInput(2, alt, Marshal.SizeOf<INPUT>());
        return AllowSetForegroundWindow(-1 /* ASFW_ANY */);
    }

    // ---- clipboard -----------------------------------------------------------------------------
    [DllImport("user32.dll")] static extern bool OpenClipboard(IntPtr owner);
    [DllImport("user32.dll")] static extern bool EmptyClipboard();
    [DllImport("user32.dll")] static extern IntPtr SetClipboardData(uint fmt, IntPtr mem);
    [DllImport("user32.dll")] static extern bool CloseClipboard();
    [DllImport("kernel32.dll")] static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalFree(IntPtr mem);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr mem);
    [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr mem);

    public static void SetClipboard(string text)
    {
        bool opened = false;
        for (int i = 0; i < 20 && !(opened = OpenClipboard(IntPtr.Zero)); i++) Thread.Sleep(25);
        if (!opened) throw new InvalidOperationException("could not open clipboard");
        try
        {
            EmptyClipboard();
            var bytes = Encoding.Unicode.GetBytes(text + "\0");
            IntPtr mem = GlobalAlloc(0x0002 /*GMEM_MOVEABLE*/, (UIntPtr)bytes.Length);
            if (mem == IntPtr.Zero) throw new OutOfMemoryException("GlobalAlloc failed");
            IntPtr ptr = GlobalLock(mem);
            if (ptr == IntPtr.Zero) { GlobalFree(mem); throw new InvalidOperationException("GlobalLock failed"); }
            Marshal.Copy(bytes, 0, ptr, bytes.Length);
            GlobalUnlock(mem);
            if (SetClipboardData(13 /*CF_UNICODETEXT*/, mem) == IntPtr.Zero) { GlobalFree(mem); throw new InvalidOperationException("SetClipboardData failed"); }
        }
        finally { CloseClipboard(); }
    }

    // ---- processes -----------------------------------------------------------------------------
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct PROCESSENTRY32W
    {
        public uint dwSize, cntUsage, th32ProcessID; public IntPtr th32DefaultHeapID; public uint th32ModuleID, cntThreads, th32ParentProcessID;
        public int pcPriClassBase; public uint dwFlags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr snap, ref PROCESSENTRY32W e);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr snap, ref PROCESSENTRY32W e);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll")] public static extern bool GetProcessTimes(IntPtr h, out long create, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] public static extern bool QueryFullProcessImageNameW(IntPtr h, uint flags, StringBuilder sb, ref uint size);

    [StructLayout(LayoutKind.Sequential)]
    public struct PROCESS_MEMORY_COUNTERS_EX2
    {
        public uint cb, PageFaultCount; public UIntPtr PeakWorkingSetSize, WorkingSetSize, QuotaPeakPagedPoolUsage, QuotaPagedPoolUsage,
            QuotaPeakNonPagedPoolUsage, QuotaNonPagedPoolUsage, PagefileUsage, PeakPagefileUsage, PrivateUsage, PrivateWorkingSetSize, SharedCommitUsage;
    }
    [DllImport("psapi.dll")] public static extern bool GetProcessMemoryInfo(IntPtr h, out PROCESS_MEMORY_COUNTERS_EX2 c, uint cb);

    public record Proc(int Pid, int Ppid, string Exe);

    public static List<Proc> Processes()
    {
        var list = new List<Proc>();
        IntPtr snap = CreateToolhelp32Snapshot(0x2, 0);
        var e = new PROCESSENTRY32W { dwSize = (uint)Marshal.SizeOf<PROCESSENTRY32W>() };
        if (Process32FirstW(snap, ref e))
            do list.Add(new Proc((int)e.th32ProcessID, (int)e.th32ParentProcessID, e.szExeFile)); while (Process32NextW(snap, ref e));
        CloseHandle(snap);
        return list;
    }

    public static string ImagePath(int pid)
    {
        IntPtr h = OpenProcess(0x1000 /*QUERY_LIMITED_INFORMATION*/, false, (uint)pid);
        if (h == IntPtr.Zero) return "";
        try { var sb = new StringBuilder(1024); uint n = 1024; return QueryFullProcessImageNameW(h, 0, sb, ref n) ? sb.ToString() : ""; }
        finally { CloseHandle(h); }
    }
}
