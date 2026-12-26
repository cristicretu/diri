// Builds the `diri` object a plugin uses (docs/plugins.md, plugins/diri.d.ts). Runs once before the
// plugin's own code. What it returns is called by plugin_host.odin and can't be reached from the plugin.
(function (native) {
  "use strict";

  const { parse, stringify } = JSON;
  const { freeze } = Object;
  const text = (v) => {
    if (typeof v === "string") return v;
    if (v instanceof Error) return v.stack ? `${v}\n${v.stack}` : String(v);
    try { return stringify(v) ?? String(v); } catch { return String(v); }
  };
  const guard = (fn, ...args) => {
    try { return fn(...args); } catch (e) { native.error(0, text(e), ""); }
  };

  // ── Asking Diri ────────────────────────────────────────────────────────────

  const waiting = new Map();
  let calls = 0;
  const call = (name, arg = {}) => new Promise((resolve, reject) => {
    const id = ++calls;
    waiting.set(id, { resolve, reject, at: new Error() }); // made here, so its stack names the caller
    native.call(id, String(name), stringify(arg) ?? "{}");
  });

  // ── Timers ─────────────────────────────────────────────────────────────────

  const timers = new Map();
  let timerIds = 0;
  const now = performance.now.bind(performance);
  const addTimer = (fn, ms, repeat, args) => {
    if (typeof fn !== "function") throw new TypeError("a timer needs a function");
    const wait = Math.max(0, Number(ms) || 0);
    timers.set(++timerIds, { fn, args, due: now() + wait, every: repeat ? Math.max(4, wait) : 0 });
    return timerIds;
  };
  let nextFrame = new Map();

  // ── Events ─────────────────────────────────────────────────────────────────

  const listeners = new Map();
  const on = (name, fn) => {
    if (typeof fn !== "function") throw new TypeError("diri.on needs a function");
    let set = listeners.get(name);
    if (!set) {
      listeners.set(name, (set = new Set()));
      call("on", { name });
      if (name === "files") call("fs.watch");
    }
    set.add(fn);
    return () => { set.delete(fn); };
  };

  const color = {
    BG: 0, SURFACE: 1, ELEVATED: 2, BORDER: 3, BORDER_STRONG: 4,
    TEXT: 5, TEXT_SECONDARY: 6, TEXT_MUTED: 7, ACCENT: 8,
    GOOD: 9, WARN: 10, BAD: 11, HOVER: 12, ACTIVE: 13, PRIMARY_BG: 14, PRIMARY_FG: 15,
    SERIES_0: 16, SERIES_1: 17, SERIES_2: 18, SERIES_3: 19, SERIES_4: 20, SERIES_5: 21, SERIES_6: 22, SERIES_7: 23,
  };

  const diri = {
    draw: {
      ...native.draw,
      image: (image, x, y, w, h = (w * image.h) / image.w, radius) => native.draw.image(x, y, w, h, radius, image.id),
    },
    ui: native.ui,
    theme: { ...color, color: native.ui.themeColor },
    call,
    on,
    storage: {
      get: (key, scope) => call("storage.get", { key, scope }),
      set: (key, value, scope) => call("storage.set", { key, scope, json: stringify(value) ?? "null" }),
      del: (key, scope) => call("storage.del", { key, scope }),
      list: (prefix, scope) => call("storage.list", { prefix, scope }),
    },
    threads: {
      list: () => call("threads.list"),
      active: () => call("threads.active"),
      send: (threadId, message, { images = [] } = {}) => call("threads.send", { thread_id: threadId, text: message, images: images.map((i) => i.id) }),
    },
    events: { list: () => call("events.list") },
    notes: { list: () => call("notes.list") },
    schedules: { list: () => call("schedules.list") },
    nav: {
      openThread: (id) => call("nav.open_thread", { id }),
      openNote: (id) => call("nav.open_note", { id }),
      openDiff: (sha) => call("nav.open_diff", { sha }),
      openFile: (path, line) => call("nav.open_file", { path, line }),
      openUrl: (url) => call("nav.open_url", { url }),
    },
    git: {
      log: (opts) => call("git.log", opts),
      status: () => call("git.status"),
      branches: () => call("git.branches"),
    },
    fs: {
      read: (path) => call("fs.read", { path }).then((r) => r.content),
      image: (path) => call("fs.image", { path }).then(freeze),
    },
    net: {
      image: (url) => call("net.image", { url }).then(freeze),
    },
    exec: (bin, args) => call("exec", { bin, args }),
    mcp: { call: (server, tool, args) => call("mcp.call", { server, tool, args }) },
  };
  for (const k of Object.keys(diri)) if (typeof diri[k] === "object") freeze(diri[k]);
  Object.defineProperty(globalThis, "diri", { value: freeze(diri) });

  const say = (send) => (...parts) => send(0, parts.map(text).join(" "), "");
  Object.assign(globalThis, {
    console: freeze({ log: say(native.log), info: say(native.log), debug: say(native.log), warn: say(native.log), error: say(native.error) }),
    setTimeout: (fn, ms, ...args) => addTimer(fn, ms, false, args),
    setInterval: (fn, ms, ...args) => addTimer(fn, ms, true, args),
    clearTimeout: (id) => { timers.delete(id); },
    clearInterval: (id) => { timers.delete(id); },
    requestAnimationFrame: (fn) => { nextFrame.set(++timerIds, fn); return timerIds; },
    cancelAnimationFrame: (id) => { nextFrame.delete(id); },
  });

  // Code made from text at run time would never have been in the files a person approved.
  const blocked = () => { throw new TypeError("eval and Function are not available in plugins"); };
  for (const name of ["eval", "Function"]) Object.defineProperty(globalThis, name, { value: blocked });
  for (const fn of [function () {}, async function () {}, function* () {}, async function* () {}]) {
    Object.defineProperty(Object.getPrototypeOf(fn), "constructor", { value: blocked });
  }

  // ── Called by Diri, each with (a, b, ...numbers) ───────────────────────────

  let pointer = false;
  let mx = -1;
  let my = -1;
  const view = {
    w: 0,
    h: 0,
    dark: false,
    // Reading them asks Diri to draw again whenever the pointer moves.
    get mx() { pointer = true; return mx; },
    get my() { pointer = true; return my; },
  };
  const hook = (name) => {
    const p = globalThis.plugin;
    return p && typeof p[name] === "function" ? p : null;
  };

  return {
    init() {
      const p = hook("init");
      const r = p && p.init();
      if (r && typeof r.then === "function") r.then(null, (e) => native.fail(0, String(e), ""));
      if (!hook("render")) throw new Error("the plugin has no render function");
    },
    // 1: it asked where the pointer is.  2: key.  4: pointer drag.  8: wheel/pinch.
    render(_a, _b, w, h, dark, x, y) {
      view.w = w;
      view.h = h;
      view.dark = dark !== 0;
      mx = x;
      my = y;
      pointer = false;
      hook("render").render(view);
      return (pointer ? 1 : 0) | (hook("key") ? 2 : 0) | (hook("pointer") ? 4 : 0) | (hook("wheel") ? 8 : 0);
    },
    key(event) {
      const p = hook("key");
      if (p) guard(() => p.key(parse(event)));
    },
    pointer(event) {
      const p = hook("pointer");
      if (p) guard(() => p.pointer(parse(event)));
    },
    wheel(event) {
      const p = hook("wheel");
      if (p) guard(() => p.wheel(parse(event)));
    },
    settle(body, _b, id, ok) {
      const w = waiting.get(id);
      if (!w) return;
      waiting.delete(id);
      if (ok) {
        w.resolve(body === "" ? null : parse(body));
      } else {
        w.at.message = body;
        w.reject(w.at);
      }
    },
    event(name, body) {
      const data = body === "" ? undefined : parse(body);
      for (const fn of [...(listeners.get(name) ?? [])]) guard(fn, data);
    },
    // Runs what is due.
    tick() {
      const at = now();
      const due = [...timers].filter(([, t]) => t.due <= at).sort((a, b) => a[1].due - b[1].due);
      for (const [id, t] of due) {
        if (!timers.has(id)) continue; // cleared by one before it
        if (t.every) t.due = Math.max(t.due + t.every, at + 1);
        else timers.delete(id);
        guard(t.fn, ...t.args);
      }
    },
    // How many ms are left until the next timer; -1: there is none.
    next() {
      let next = -1;
      for (const t of timers.values()) if (next < 0 || t.due < next) next = t.due;
      return next < 0 ? -1 : Math.max(0, next - now());
    },
    // The last frame is on screen: runs what waited for it. 1: something waits for the next one.
    shown(peek) {
      if (peek) return nextFrame.size ? 1 : 0;
      const fns = nextFrame;
      nextFrame = new Map();
      for (const fn of fns.values()) guard(fn, now());
      return nextFrame.size ? 1 : 0;
    },
    context() {
      const p = hook("paneContext");
      const r = p && guard(() => p.paneContext());
      return r === undefined || r === null || r === false ? "" : text(r);
    },
  };
})
