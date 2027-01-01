#!/usr/bin/env python3
"""Runs the built Windows app on this desktop, uses it with real mouse and keyboard input, and takes
pictures of the screen where its window is.  usage: windows_shots.py OUT_DIR"""
import atexit, ctypes, os, shutil, struct, subprocess, sys, tempfile, time, zlib
from ctypes import wintypes as w

root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
app = os.path.join(root, "build", "windows", "diri-odin.exe")
out = os.path.abspath(sys.argv[1]); os.makedirs(out, exist_ok=True)
tmp = tempfile.mkdtemp(prefix="diri-shots-")
fails = 0
u, g, k = ctypes.windll.user32, ctypes.windll.gdi32, ctypes.windll.kernel32
for f in (u.GetDC, g.CreateCompatibleDC, g.CreateCompatibleBitmap, g.SelectObject, u.GetForegroundWindow, u.WindowFromPoint): f.restype = ctypes.c_void_p
u.ReleaseDC.argtypes = [w.HWND, w.HDC]
g.CreateCompatibleDC.argtypes = g.DeleteDC.argtypes = [w.HDC]
g.CreateCompatibleBitmap.argtypes = [w.HDC, ctypes.c_int, ctypes.c_int]
g.SelectObject.argtypes = [w.HDC, w.HANDLE]; g.DeleteObject.argtypes = [w.HANDLE]
g.BitBlt.argtypes = [w.HDC] + [ctypes.c_int] * 4 + [w.HDC, ctypes.c_int, ctypes.c_int, w.DWORD]
g.GetDIBits.argtypes = [w.HDC, w.HANDLE, w.UINT, w.UINT, ctypes.c_void_p, ctypes.c_void_p, w.UINT]
u.SendMessageW.argtypes = u.PostMessageW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
u.SetProcessDpiAwarenessContext.argtypes = [ctypes.c_void_p]; u.SetProcessDpiAwarenessContext(-4)

# The marks hold still when Windows' animations are off, as on a server: on while this runs, then back as it was.
u.SystemParametersInfoW.argtypes = [w.UINT, w.UINT, ctypes.c_void_p, w.UINT]
moves = w.BOOL(); u.SystemParametersInfoW(0x1042, 0, ctypes.byref(moves), 0); u.SystemParametersInfoW(0x1043, 0, 1, 0)
atexit.register(lambda: u.SystemParametersInfoW(0x1043, 0, int(bool(moves.value)), 0))

class MI(ctypes.Structure): _fields_ = [("dx", w.LONG), ("dy", w.LONG), ("data", w.DWORD), ("flags", w.DWORD), ("time", w.DWORD), ("extra", ctypes.c_size_t)]
class KI(ctypes.Structure): _fields_ = [("vk", w.WORD), ("scan", w.WORD), ("flags", w.DWORD), ("time", w.DWORD), ("extra", ctypes.c_size_t)]
class IU(ctypes.Union): _fields_ = [("mi", MI), ("ki", KI)]
class INPUT(ctypes.Structure): _fields_ = [("type", w.DWORD), ("u", IU)]
def send(*items): u.SendInput(len(items), (INPUT * len(items))(*items), ctypes.sizeof(INPUT))
def keyi(vk=0, scan=0, flags=0): return INPUT(1, IU(ki=KI(vk, scan, flags, 0, 0)))
VK = {"ctrl": 0x11, "shift": 0x10, "alt": 0x12, "enter": 0x0D, "esc": 0x1B, ",": 0xBC, "space": 0x20, "up": 0x26, "down": 0x28, "right": 0x27}
def press(combo, pause=1.0):
    vks = [VK.get(p) or ord(p.upper()) for p in combo.split("+")]
    send(*[keyi(v, u.MapVirtualKeyW(v, 0)) for v in vks]); time.sleep(0.03)
    send(*[keyi(v, u.MapVirtualKeyW(v, 0), 2) for v in reversed(vks)]); time.sleep(pause)
def typed(text, pause=0.5):
    for c in text: send(keyi(0, ord(c), 4), keyi(0, ord(c), 6)); time.sleep(0.008)
    time.sleep(pause)
def move(x, y, pause=0.4): u.SetCursorPos(int(x), int(y)); send(INPUT(0, IU(mi=MI(1, 0, 0, 1, 0, 0)))); time.sleep(pause)
def button(down, flags=(4, 2)): send(INPUT(0, IU(mi=MI(0, 0, 0, flags[down], 0, 0)))); time.sleep(0.05)
def wheel(n): send(INPUT(0, IU(mi=MI(0, 0, (n * 120) & 0xFFFFFFFF, 0x800, 0, 0)))); time.sleep(0.4)
def click(n=1):
    for _ in range(n): button(True); button(False)
    time.sleep(0.8)

def seen_rect(h): # the window without its invisible borders
    r = w.RECT(); ctypes.windll.dwmapi.DwmGetWindowAttribute(w.HWND(h), 9, ctypes.byref(r), ctypes.sizeof(r)); return r.left, r.top, r.right - r.left, r.bottom - r.top
def png(path, rgb, wd, ht):
    raw = b"".join(b"\0" + rgb[y * wd * 3:(y + 1) * wd * 3] for y in range(ht))
    c = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    open(path, "wb").write(b"\x89PNG\r\n\x1a\n" + c(b"IHDR", struct.pack(">IIBBBBB", wd, ht, 8, 2, 0, 0, 0)) + c(b"IDAT", zlib.compress(raw, 6)) + c(b"IEND", b""))
def grab(x, y, wd, ht, path):
    s = u.GetDC(None); m = g.CreateCompatibleDC(s); b = g.CreateCompatibleBitmap(s, wd, ht); g.SelectObject(m, b)
    g.BitBlt(m, 0, 0, wd, ht, s, x, y, 0x40CC0020)
    hdr = ctypes.create_string_buffer(struct.pack("<IiiHHIIiiII", 40, wd, -ht, 1, 32, 0, 0, 0, 0, 0, 0)); buf = ctypes.create_string_buffer(wd * ht * 4)
    g.GetDIBits(m, b, 0, ht, buf, hdr, 0); g.DeleteObject(b); g.DeleteDC(m); u.ReleaseDC(None, s)
    d = buf.raw; rgb = bytearray(wd * ht * 3); rgb[0::3], rgb[1::3], rgb[2::3] = d[2::4], d[1::4], d[0::4]
    png(path, bytes(rgb), wd, ht)
def shot(name):
    x, y, a, b = seen_rect(win); grab(x, y, a, b, os.path.join(out, name + ".png")); print("shot", name, a, b, flush=True)
def check(what, ok):
    global fails
    print("ok  " if ok else "FAIL", what, flush=True); fails += not ok
def read(p):
    try: return open(p, encoding="utf-8-sig", errors="replace").read()
    except OSError: return ""

def windows_of(pid):
    found = []
    @ctypes.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    def each(h, _):
        p = w.DWORD(); u.GetWindowThreadProcessId(h, ctypes.byref(p))
        if p.value == pid and u.IsWindowVisible(h): found.append(h)
        return True
    u.EnumWindows(each, 0); return found
win = proc = home = None
def start(name, side, theme, frame=None):
    global win, proc, home, fails
    home = os.path.join(tmp, name); os.makedirs(home)
    subprocess.run([sys.executable, os.path.join(root, "scripts", "platform", "seed_demo.py"), home, "--side", side, "--theme", theme], check=True)
    env = {**os.environ, "HOME": home, "USERPROFILE": home, "APPDATA": home + "\\AppData\\Roaming", "DIRI_DAEMON_NO_REHOME": "1"}
    proc = subprocess.Popen([app], env=env, stdout=open(os.path.join(out, name + ".log"), "wb"), stderr=subprocess.STDOUT, cwd=home)
    win = None
    for _ in range(200):
        ws = windows_of(proc.pid)
        if ws: win = ws[0]; break
        if proc.poll() is not None: break
        time.sleep(0.1)
    if not win:
        print("FAIL", name, "no window, exit", proc.poll(), read(os.path.join(out, name + ".log"))[-3000:], flush=True); fails += 1; return False
    u.SetWindowPos(w.HWND(win), None, 40, 20, min(1180, u.GetSystemMetrics(0) - 60), min(740, u.GetSystemMetrics(1) - 70), 0)
    u.SetForegroundWindow(w.HWND(win)); park(); time.sleep(3)
    if u.GetForegroundWindow() != win: x, y, a, b = seen_rect(win); move(x + a // 2, y + 12); click()
    park(); return True
def cpu(): # seconds of processor the app has used
    t = [w.FILETIME() for _ in range(4)]; k.GetProcessTimes(w.HANDLE(int(proc._handle)), *[ctypes.byref(x) for x in t])
    return sum(x.dwHighDateTime << 32 | x.dwLowDateTime for x in t[2:]) / 1e7
def park(): x, y, a, b = seen_rect(win); move(x + a // 2, y + b - 6)
def daemons():
    r = subprocess.run(["powershell", "-NoProfile", "-Command", "Get-CimInstance Win32_Process -Filter \"Name='diri-odin.exe'\" | Where-Object { $_.CommandLine -match '--daemon' } | ForEach-Object { $_.ProcessId }"], capture_output=True, text=True)
    return [int(x) for x in r.stdout.split()]
def stop():
    if proc.poll() is None:
        u.PostMessageW(win, 0x10, 0, 0)
        try: proc.wait(8)
        except subprocess.TimeoutExpired: print("FAIL the app did not close"); proc.kill()
    for d in daemons(): subprocess.run(["taskkill", "/F", "/PID", str(d)], capture_output=True)
    time.sleep(0.5)

print("screen", u.GetSystemMetrics(0), u.GetSystemMetrics(1), flush=True)
for theme in ("dark", "light"):
    for side in ("left", "right"):
        n = "windows-%s-%s" % (side, theme)
        if not start(n, side, theme): stop(); continue
        shot(n)
        if theme == "dark":
            x, y, a, b = seen_rect(win)
            move(x + a - 20, y + 18); shot(n + "-close-hover"); park()
        press("ctrl+b"); shot(n + "-closed"); stop()

for theme in ("dark", "light"): # the model's name and the permission in the composer, opened; then in a narrow window
    n = "windows-picker-" + theme
    if not start(n, "left", theme): stop(); continue
    x, y, a, b = seen_rect(win)
    move(x + 443, y + b - 31); click(); shot(n)
    for key in ("up", "up", "right", "right", "right", "right", "right"): press(key, 0.1)
    time.sleep(0.5); shot(n + "-sonnet"); press("enter", 0); began = time.time()
    took = lambda: "claude-sonnet-5-5" in read(os.path.join(home, ".diri-odin", "state.json"))
    while not took() and time.time() - began < 10: time.sleep(0.1) # a CI machine can fall seconds behind the keys
    print("the model was saved after %.1f s" % (time.time() - began), flush=True); time.sleep(1); shot(n + "-taken")
    check("the picker takes a model", took())
    move(x + 563, y + b - 31); click(); shot("windows-permissions-" + theme); press("esc", 0.5)
    u.SetWindowPos(w.HWND(win), None, 40, 20, 774, 740, 0); time.sleep(1)
    x, y, a, b = seen_rect(win); move(x + 335, y + b - 31); click(); shot(n + "-narrow"); stop()
os.environ["DIRI_BLUR"] = "1" # the blur a graphics card gets, here in software: behind the names, and a page under the composer and the header
for theme in ("dark", "light"):
    n = "windows-blur-" + theme
    if not start(n, "left", theme): stop(); continue
    x, y, a, b = seen_rect(win)
    move(x + 443, y + b - 31); click(); shot(n + "-picker"); press("esc", 0.5)
    move(x + 563, y + b - 31); click(); shot(n + "-permissions"); press("esc", 0.5)
    u.SetWindowPos(w.HWND(win), None, 40, 20, 914, 534, 0); time.sleep(1)
    x, y, a, b = seen_rect(win); move(x + 560, y + 250); wheel(1); time.sleep(1); shot(n + "-scrolled"); stop()
del os.environ["DIRI_BLUR"]
if start("windows-working", "left", "dark"): # an agent that thinks: only its marks move
    press("ctrl+n"); typed("Take your time"); press("enter", 5); park(); time.sleep(2)
    was = cpu(); time.sleep(5); used = cpu() - was
    print("working: %.2f s of processor in 5 s" % used)
    shot("windows-working"); time.sleep(0.3); shot("windows-working-later")
    check("the working marks move", open(os.path.join(out, "windows-working.png"), "rb").read() != open(os.path.join(out, "windows-working-later.png"), "rb").read())
    check("a working agent costs little", used <= 3.5); stop() # software drawing: 6.1 s when the whole window was drawn again; 0.6 to 3.1 s otherwise, by the machine
if start("windows-use", "left", "dark"):
    x, y, a, b = seen_rect(win)
    time.sleep(12); was = cpu(); time.sleep(5); used = cpu() - was
    print("idle: %.2f s of processor in 5 s" % used); check("idle costs nothing", used <= 0.1)
    press("ctrl+n"); shot("windows-new")
    typed("Shorten the pricing page intro"); shot("windows-typed")
    press("enter", 6); shot("windows-reply")
    saved = any("Shorten the pricing page intro" in read(os.path.join(d, f)) for d, _, fs in os.walk(os.path.join(home, ".diri-odin")) for f in fs)
    check("the message is saved", saved)
    check("its answer is saved", any("goes to the back of it" in read(os.path.join(d, f)) for d, _, fs in os.walk(os.path.join(home, ".diri-odin")) for f in fs))
    press("ctrl+r", 0.5); typed("Pricing intro"); shot("windows-rename"); press("enter", 1.5)
    check("Ctrl+R renames the session", any("Pricing intro" in read(os.path.join(d, f)) for d, _, fs in os.walk(os.path.join(home, ".diri-odin")) for f in fs))
    press("ctrl+down"); move(x + 100, y + 220); button(True, (64, 32)); button(False, (64, 32)); time.sleep(1); park(); time.sleep(1); shot("windows-next-session") # and the row below it, closed with the middle button
    press("ctrl+up")
    press("ctrl+k"); shot("windows-palette"); press("esc", 0.5)
    press("ctrl+,"); shot("windows-settings"); press("esc", 0.5)
    press("ctrl+j", 6)
    typed('"typed-$(40+2)" | Set-Content "$HOME\\term.txt"; Get-ChildItem'); press("enter", 2)
    check("a terminal runs what is typed", read(home + "\\term.txt").strip() == "typed-42")
    subprocess.run(["powershell", "-NoProfile", "-Command", "Set-Clipboard '\"pasted\" | Set-Content \"$HOME\\paste.txt\"'"])
    u.SetForegroundWindow(w.HWND(win)); press("ctrl+shift+v"); press("enter", 2)
    check("paste reaches the terminal", read(home + "\\paste.txt").strip() == "pasted")
    typed("Start-Sleep 60"); press("enter", 1); press("ctrl+c", 1)
    typed('"stopped" | Set-Content "$HOME\\stop.txt"'); press("enter", 2); shot("windows-terminal")
    check("Ctrl+C reaches the program", read(home + "\\stop.txt").strip() == "stopped")

    HIT = lambda px, py: u.SendMessageW(win, 0x84, 0, (py & 0xFFFF) << 16 | (px & 0xFFFF))
    check("the maximize button is one to Windows (snap layouts)", HIT(x + a - 69, y + 18) == 9)
    check("so are minimize and close", (HIT(x + a - 115, y + 18), HIT(x + a - 20, y + 18)) == (8, 20))
    check("the top edge resizes", HIT(x + 300, y + 1) == 12)
    mid = x + a // 2
    for i in range(0, 300, 20): # an empty spot of the bar
        if HIT(mid + i, y + 14) == 1: mid += i; break
    move(mid, y + 14); click(2); check("double click maximizes", bool(u.IsZoomed(win))); shot("windows-maximized")
    mx, my, ma, mb = seen_rect(win); move(mx + ma // 2, my + 14); click(2); check("and again restores", not u.IsZoomed(win) and seen_rect(win) == (x, y, a, b))
    move(mid, y + 14); button(True)
    for i in range(1, 9): move(mid + i * 5, y + 14 + i * 4, 0.03)
    button(False); time.sleep(0.5); n = seen_rect(win); check("dragging the bar moves the window", abs(n[0] - x - 40) < 8 and abs(n[1] - y - 32) < 8 and n[2:] == (a, b))
    x, y, a, b = n; print("corner", [HIT(x + a + d, y + b + d) for d in (-1, 0, 2, 4)]); move(x + a + 2, y + b + 2); button(True); time.sleep(0.2) # the grip is mostly outside the window's edge
    for i in range(1, 9): move(x + a + 2 - i * 10, y + b + 2 - i * 6, 0.05)
    button(False); time.sleep(0.5); n = seen_rect(win); print("from", (a, b), "to", n[2:]); check("the corner resizes it", abs(n[2] - a + 80) < 16 and abs(n[3] - b + 48) < 16)
    move(n[0] + n[2] - 115, n[1] + 18); click(); check("minimize", bool(u.IsIconic(win))); u.ShowWindow(win, 9); time.sleep(1)
    move(n[0] + n[2] - 69, n[1] + 18); click(); check("maximize", bool(u.IsZoomed(win))); m = seen_rect(win); move(m[0] + m[2] - 69, m[1] + 18); click(); check("restore", not u.IsZoomed(win))
    move(n[0] + n[2] - 20, n[1] + 18); click()
    try: proc.wait(8); check("close", proc.returncode == 0)
    except subprocess.TimeoutExpired: check("close", False)
stop()

# What a new chat's first message can turn into (src/surprise.odin): one in the window, then all ten.
g.GetPixel.argtypes = [w.HDC, ctypes.c_int, ctypes.c_int]; g.GetPixel.restype = w.DWORD
def wet(): # the flood stands at the foot of the window
    x, y, a, b = seen_rect(win); s = u.GetDC(None); c = g.GetPixel(s, x + a // 2, y + b - 12); u.ReleaseDC(None, s); return (c >> 16 & 255) > (c & 255) + 25
os.environ["DIRI_SURPRISE"] = "flood"
if start("windows-surprise", "left", "dark"):
    press("ctrl+n"); typed("Shorten the intro", 1.5); press("enter", 0); seen = False
    for i in range(8): time.sleep(0.25); seen |= wet(); shot("windows-surprise-%d" % (i + 1))
    check("a surprise plays in the window", seen)
    time.sleep(6); shot("windows-surprise-after")
stop()
os.environ["DIRI_SURPRISE"] = "all"; ten = os.path.join(out, "surprises").replace("\\", "/")
with open(ten + ".log", "wb") as log: check("all ten surprises play", subprocess.run([app, "--render-surprise", ten, "all", "1x"], stdout=log, stderr=subprocess.STDOUT).returncode == 0)
shutil.rmtree(ten + "/home", ignore_errors=True)

for d, _, fs in os.walk(tmp): # what the daemon said, for a run that went wrong
    for f in fs:
        if f.endswith(".log"): shutil.copy(os.path.join(d, f), os.path.join(out, os.path.basename(os.path.dirname(d)) + "-" + f))
print("failures:", fails); sys.exit(fails != 0)
