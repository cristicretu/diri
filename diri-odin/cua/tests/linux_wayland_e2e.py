"""Opt-in test. Use a disposable nested compositor with a private runtime in /tmp.

Source its client environment, set DIRI_CUA_NESTED=1, and run this file with
Python 3. Set XDG_RUNTIME_DIR, WAYLAND_DISPLAY and either HYPRLAND_INSTANCE_SIGNATURE
or SWAYSOCK. Requires cc, odin, wev, stdbuf and hyprctl or swaymsg for the guard.
The script starts a wev window, moves the pointer, clicks, scrolls and sends keys.
It closes its own window and removes its scratch HOME and executable on exit.
Discard the test compositor afterwards. Sway cannot report the original cursor.
"""

import json
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile
import time

PROBE = r"""
#include "linux_cua_shim.c"

int main(int argc, char **argv) {
    LinuxRoutes r;
    linux_detect_routes(&r);
    if (!way_native(r.wm)) return 1;
    CuaWindowInfo windows[WL_CACHE_CAP];
    int n = cua_hal_list_windows(windows, WL_CACHE_CAP);
    CuaWindowInfo target = {0};
    for (int i = 0; i < n; ++i) {
        if (argc == 1) {
            printf("%u ", windows[i].window_id);
            continue;
        }
        if (strcmp(windows[i].app_name, "wev") || !windows[i].is_onscreen) continue;
        bool old = false;
        for (int j = 2; j < argc; ++j)
            if (windows[i].window_id == strtoul(argv[j], NULL, 10)) old = true;
        if (old) continue;
        if (target.window_id) return 2;
        target = windows[i];
    }
    if (argc == 1) return 0;
    uint32_t id = target.window_id;
    int pid = target.pid;
    if (!id) return 3;
    CuaPermissions p = cua_hal_check_permissions();
    if (!p.accessibility || !p.screen_recording) return 4;
    uint8_t *jpeg = NULL;
    int width, height;
    int bytes = cua_hal_capture_window_jpeg(id, 320, 80, NULL, 0, &jpeg, &width, &height);
    if (bytes < 4 || jpeg[0] != 255 || jpeg[1] != 216 || width <= 0 || height <= 0 ||
        width > 320 || height > 320) return 5;
    cua_hal_free_bytes(jpeg);
    WayPrior prior = way_save(r.wm);
    if (!cua_hal_post_mouse(pid, id, .25, .5, false, false)) return 6;
    for (int i = 0; i < 40; ++i)
        if (!cua_hal_post_mouse(pid, id, .02 + .024 * i, .97 - .023 * i, false, false)) return 11;
    if (!cua_hal_post_scroll(pid, id, .25, .5, 0, 60)) return 7;
    if (!cua_hal_post_key_named(pid, id, "ArrowUp", 8, false, NULL, 0)) return 8;
    if (!cua_hal_post_text_ex(pid, id, "Ж", false, NULL, 0)) return 9;
    WayPrior after = way_save(r.wm);
    if (strcmp(prior.id, after.id) || (prior.cursor && (prior.x != after.x || prior.y != after.y))) return 10;
    printf("%d %d %d %d\n", (int)(target.w / 4), (int)(target.h / 2), width, height);
    return 0;
}
"""


def guard():
    runtime = Path(os.environ["XDG_RUNTIME_DIR"]).resolve()
    display = (runtime / os.environ["WAYLAND_DISPLAY"]).resolve()
    if runtime == Path("/tmp") or Path("/tmp") not in runtime.parents or display.parent != runtime:
        raise SystemExit("Use a private nested runtime under /tmp")
    if not display.is_socket() or os.getenv("DISPLAY") or os.getenv("NIRI_SOCKET") or os.getenv("UMBRIEL_SOCKET"):
        raise SystemExit("Ambiguous display environment")
    if os.getenv("HYPRLAND_INSTANCE_SIGNATURE") and not os.getenv("SWAYSOCK"):
        monitors = json.loads(sp.check_output(["hyprctl", "-j", "monitors"]))
        names = [m["name"] for m in monitors]
        if names == ["WAYLAND-1"]:
            return
    elif os.getenv("SWAYSOCK") and not os.getenv("HYPRLAND_INSTANCE_SIGNATURE"):
        outputs = json.loads(sp.check_output(["swaymsg", "-r", "-t", "get_outputs"]))
        if Path(os.environ["SWAYSOCK"]).resolve().parent == runtime and [o["name"] for o in outputs] == ["HEADLESS-1"]:
            return
    raise SystemExit("Expected one nested WAYLAND-1 or HEADLESS-1 output")


def main():
    if os.getenv("DIRI_CUA_NESTED") != "1":
        print("Skipped. Set DIRI_CUA_NESTED=1 inside a disposable nested compositor.")
        return
    guard()
    with tempfile.TemporaryDirectory() as tmp:
        os.environ["HOME"] = tmp
        probe = tmp + "/probe"
        root = sp.check_output(["odin", "root"], text=True).strip()
        shims = Path(__file__).resolve().parents[1] / "shims"
        sp.run(["cc", "-I", shims, "-I", root + "/vendor/stb/src", "-x", "c",
                "-", "-o", probe, "-lm", "-lpthread"], text=True, input=PROBE, check=True)
        old = sp.check_output([probe], text=True).split()
        client = sp.Popen(["stdbuf", "-oL", "wev"], stdout=sp.PIPE, stderr=sp.DEVNULL)
        try:
            time.sleep(.6)
            result = sp.run([probe, "test", *old], capture_output=True, timeout=25, text=True)
            time.sleep(.2)
        finally:
            client.terminate()
            events = client.communicate(timeout=3)[0].decode(errors="replace")
        if result.returncode:
            raise SystemExit(f"HAL probe failed at step {result.returncode}")
        x, y, w, h = map(int, result.stdout.split())
        point = re.search(rf"x, y: {x}\.\d+, {y}\.\d+", events)
        if not point or not all(s in events for s in ("button: 272", "pressed", "released", "axis:", "Control", "Home")):
            raise SystemExit("Missing pointer or keyboard events")
        print(f"Passed. Click ({x}, {y}), scroll, Ctrl+Home, JPEG {w}x{h}, focus restored.")


if __name__ == "__main__":
    main()
