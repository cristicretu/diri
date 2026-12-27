package cua

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// PERSISTENT JS REPL (`cua_repl`) — PLAYWRIGHT `page` & DESKTOP `computer` APIs
//
// Exposes a stateful JS REPL backed natively by Apple JavaScriptCore on macOS
// (sub-ms eval, zero external runtime dependencies, zero memory overhead until
// first use) and direct page-V8 evaluation on Linux/Windows.
//
// Variables persist across turns so agents can write loops, branching, error
// recovery (`try/catch`), DOM scraping, and in-page API calls without repeating
// prior steps or dumping raw DOM trees into the context window.
// ═════════════════════════════════════════════════════════════════════════════

when ODIN_OS == .Darwin {
	foreign import cua_shims "../build/cua_shims.a"
	@(require) foreign import jsc_framework "system:JavaScriptCore.framework"

	Cua_Js_Host_Call_Fn :: #type proc "c" (op: cstring, arg_json: cstring, userdata: rawptr) -> [^]u8

	Cua_Js_Eval_Result :: struct {
		ok:         bool,
		value_json: [^]u8,
		logs:       [^]u8,
		error:      [^]u8,
	}

	@(default_calling_convention = "c")
	foreign cua_shims {
		cua_js_strdup  :: proc(s: cstring, length: i32) -> [^]u8 ---
		cua_js_create  :: proc(prelude_js: cstring, cb: Cua_Js_Host_Call_Fn, userdata: rawptr) -> rawptr ---
		cua_js_destroy :: proc(ctx: rawptr) ---
		cua_js_reset   :: proc(ctx: rawptr, prelude_js: cstring) -> bool ---
		cua_js_eval    :: proc(ctx: rawptr, code: cstring, timeout_ms: i32) -> Cua_Js_Eval_Result ---
	}
}

Repl_State :: struct {
	engine:     rawptr,
	mcp_ctx:    ^Mcp_Context,
	caller_ctx: runtime.Context,
	agent_id:   string,
	evals:      int,
}

repl_init :: proc(r: ^Repl_State) {
	if r == nil do return
	r^ = {}
}

repl_destroy :: proc(r: ^Repl_State) {
	if r == nil do return
	when ODIN_OS == .Darwin {
		if r.engine != nil {
			cua_js_destroy(r.engine)
			r.engine = nil
		}
	}
	delete(r.agent_id)
	r^ = {}
}

@(private = "file")
repl_json_err :: proc(msg: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ok":false,"error":`)
	write_json_string(&sb, msg)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
repl_json_ok :: proc(text: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ok":true,"text":`)
	write_json_string(&sb, text)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
repl_host_dispatch :: proc(r: ^Repl_State, op: string, arg_json: string, allocator := context.temp_allocator) -> string {
	if r == nil || r.mcp_ctx == nil do return repl_json_err("repl host context unavailable", allocator)
	ctx := r.mcp_ctx

	parsed_obj: json.Object
	if len(arg_json) > 0 {
		if val, perr := json.parse(transmute([]u8)arg_json, allocator = context.temp_allocator); perr == .None {
			if o, ok_o := val.(json.Object); ok_o {
				parsed_obj = o
			}
		}
	}

	switch op {
	case "sleep":
		ms := clamp(jint(parsed_obj, "ms", 50), 1, 15_000)
		time.sleep(time.Duration(ms) * time.Millisecond)
		return repl_json_ok("ok", allocator)

	case "last_surface":
		return repl_json_ok(ctx.last_surface, allocator)

	case "set_viewport":
		sid := mcp_resolve_surface_arg(ctx, parsed_obj)
		w := jint(parsed_obj, "width", AB_DEFAULT_VIEWPORT_W)
		h := jint(parsed_obj, "height", AB_DEFAULT_VIEWPORT_H)
		if len(sid) == 0 do return repl_json_err("no active browser surface", allocator)
		ok := ext_is_surface(sid) ? ext_set_viewport(sid, w, h) : ab_set_viewport(sid, w, h)
		if !ok do return repl_json_err("setViewportSize failed", allocator)
		return repl_json_ok(fmt.tprintf("%dx%d", w, h), allocator)

	case "page_eval":
		sid := mcp_resolve_surface_arg(ctx, parsed_obj)
		expr := jstr(parsed_obj, "expr", "null")
		if len(sid) == 0 do return repl_json_err("no active browser surface; call page.goto(url) first", allocator)
		val_json, eerr := "", ""
		if ext_is_surface(sid) {
			val_json, eerr = ext_eval_js(sid, expr, context.temp_allocator)
		} else if surface_id_prefix(sid) == "tab" {
			val_json, eerr = ab_eval_js(sid, expr, true, context.temp_allocator)
		} else {
			return repl_json_err(fmt.tprintf("surface %s is not a browser tab", sid), allocator)
		}
		if len(eerr) > 0 do return repl_json_err(eerr, allocator)
		return repl_json_ok(val_json, allocator)

	case "tool":
		tname := jstr(parsed_obj, "name")
		if len(tname) == 0 || tname == "cua_repl" {
			return repl_json_err("invalid tool name", allocator)
		}
		targs: json.Object
		if av, has_a := parsed_obj["args"]; has_a {
			if ao, ok_ao := av.(json.Object); ok_ao do targs = ao
		}
		if targs == nil do targs = make(json.Object, 2, context.temp_allocator)
		if _, has_aid := targs["agent_id"]; !has_aid && len(r.agent_id) > 0 {
			targs["agent_id"] = json.String(r.agent_id)
		}
		payload, is_err := mcp_dispatch_tool(ctx, tname, targs, context.temp_allocator)
		if is_err do return repl_json_err(payload, allocator)
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		strings.write_string(&sb, `{"ok":true,"text":`)
		write_json_string(&sb, payload)
		strings.write_string(&sb, `,"last_surface":`)
		write_json_string(&sb, ctx.last_surface)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	}
	return repl_json_err(fmt.tprintf("unknown host op: %s", op), allocator)
}

when ODIN_OS == .Darwin {
	@(private = "file")
	repl_c_host_cb :: proc "c" (op: cstring, arg_json: cstring, userdata: rawptr) -> [^]u8 {
		r := (^Repl_State)(userdata)
		context = r != nil ? r.caller_ctx : runtime.default_context()
		out := repl_host_dispatch(r, string(op), string(arg_json), context.temp_allocator)
		return cua_js_strdup(strings.clone_to_cstring(out, context.temp_allocator), i32(len(out)))
	}
}

// Dispatches `cua_repl`. Lazily initializes the persistent JS engine on first call.
repl_dispatch :: proc(
	ctx: ^Mcp_Context,
	args: json.Object,
	allocator := context.allocator,
) -> (payload: string, is_err: bool) {
	code := jstr(args, "code")
	reset := jbool(args, "reset", false)
	timeout_ms := clamp(jint(args, "timeout_ms", 30_000), 500, 120_000)
	surf_arg := strings.trim_space(jstr(args, "surface"))
	agent := jstr(args, "agent_id", DEFAULT_AGENT_ID)

	if len(surf_arg) > 0 {
		mcp_set_last_surface(ctx, surf_arg)
	}

	when ODIN_OS == .Darwin {
		if ctx.repl == nil {
			return strings.clone("cua_repl is not initialized on this MCP context", allocator), true
		}
		r := ctx.repl
		r.mcp_ctx = ctx
		r.caller_ctx = context
		delete(r.agent_id)
		r.agent_id = strings.clone(agent)

		prelude_c := strings.clone_to_cstring(REPL_PRELUDE_JS, context.temp_allocator)
		if r.engine == nil {
			r.engine = cua_js_create(prelude_c, repl_c_host_cb, r)
			if r.engine == nil {
				return strings.clone("could not initialize JavaScriptCore REPL", allocator), true
			}
		} else if reset {
			if !cua_js_reset(r.engine, prelude_c) {
				return strings.clone("could not reset JavaScriptCore REPL", allocator), true
			}
			r.evals = 0
		}

		if len(strings.trim_space(code)) == 0 {
			if reset do return strings.clone(`{"ok":true,"reset":true}`, allocator), false
			return strings.clone("code is required", allocator), true
		}

		// Sync active surface into `page.surface` / `computer.surface` before eval.
		if len(ctx.last_surface) > 0 {
			sync_js := fmt.tprintf(`globalThis.__diriSyncSurface(%s);`, ab_json_quote(ctx.last_surface))
			sr := cua_js_eval(r.engine, strings.clone_to_cstring(sync_js, context.temp_allocator), 2000)
			if sr.value_json != nil do cua_hal_free_bytes(sr.value_json)
			if sr.logs != nil do cua_hal_free_bytes(sr.logs)
			if sr.error != nil do cua_hal_free_bytes(sr.error)
		}

		t0 := time.tick_now()
		ev := cua_js_eval(r.engine, strings.clone_to_cstring(code, context.temp_allocator), i32(timeout_ms))
		defer {
			if ev.value_json != nil do cua_hal_free_bytes(ev.value_json)
			if ev.logs != nil do cua_hal_free_bytes(ev.logs)
			if ev.error != nil do cua_hal_free_bytes(ev.error)
		}
		r.evals += 1
		elapsed := time.duration_milliseconds(time.tick_since(t0))

		logs_s := ev.logs != nil ? string(cstring(ev.logs)) : ""
		val_s := ev.value_json != nil ? string(cstring(ev.value_json)) : "undefined"
		err_s := ev.error != nil ? string(cstring(ev.error)) : ""

		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		if !ev.ok {
			fmt.sbprintf(&sb, "REPL error (%.1f ms, state preserved):\n%s", elapsed, err_s)
			if len(logs_s) > 0 {
				fmt.sbprintf(&sb, "\nlogs:\n%s", logs_s)
			}
			if len(ctx.last_surface) > 0 {
				fmt.sbprintf(&sb, "\nactive_surface: %s", ctx.last_surface)
			}
			return strings.to_string(sb), true
		}
		if len(logs_s) > 0 {
			strings.write_string(&sb, logs_s)
			if val_s != "undefined" do strings.write_byte(&sb, '\n')
		}
		if val_s != "undefined" || len(logs_s) == 0 {
			strings.write_string(&sb, val_s)
		}
		return strings.to_string(sb), false
	} else {
		// Linux / Windows: direct page-V8 evaluation on active browser tabs without extra runtime deps.
		if len(strings.trim_space(code)) == 0 {
			return strings.clone("code is required", allocator), true
		}
		sid := mcp_resolve_surface_arg(ctx, args)
		if len(sid) == 0 {
			return strings.clone("cua_repl on this platform requires an active browser tab (call cua_open first)", allocator), true
		}
		val_json, eerr := "", ""
		if ext_is_surface(sid) {
			val_json, eerr = ext_eval_js(sid, code, allocator)
		} else if surface_id_prefix(sid) == "tab" {
			val_json, eerr = ab_eval_js(sid, code, true, allocator)
		} else {
			return fmt.aprintf("cua_repl full desktop REPL requires macOS JavaScriptCore; use cua_act on %s", sid, allocator = allocator), true
		}
		if len(eerr) > 0 do return eerr, true
		return val_json, false
	}
}

// ── REPL Standard Library Prelude (Playwright `page` + `browser` + `computer`) ─

REPL_PRELUDE_JS :: `(() => {
  globalThis.__diriLogs = [];
  const fmtArg = (a) => {
    if (typeof a === 'string') return a;
    if (a instanceof Error) return a.stack || a.message || String(a);
    try { return JSON.stringify(a); } catch { return String(a); }
  };
  globalThis.console = {
    log: (...a) => globalThis.__diriLogs.push(a.map(fmtArg).join(' ')),
    info: (...a) => globalThis.__diriLogs.push(a.map(fmtArg).join(' ')),
    warn: (...a) => globalThis.__diriLogs.push('[warn] ' + a.map(fmtArg).join(' ')),
    error: (...a) => globalThis.__diriLogs.push('[error] ' + a.map(fmtArg).join(' ')),
  };

  globalThis.__diriFormatVal = (v) => {
    if (v === undefined) return 'undefined';
    if (typeof v === 'string') return v.length > 40000 ? v.slice(0, 40000) + '\n...(truncated)' : v;
    try {
      const s = JSON.stringify(v, null, 2);
      if (s === undefined) return String(v);
      return s.length > 40000 ? s.slice(0, 40000) + '\n...(truncated)' : s;
    } catch {
      return String(v);
    }
  };

  globalThis.__diriStartAwait = (p) => {
    globalThis.__diriAwaitDone = false;
    globalThis.__diriAwaitOk = false;
    globalThis.__diriAwaitVal = undefined;
    globalThis.__diriAwaitErr = null;
    Promise.resolve(p).then(
      (v) => { globalThis.__diriAwaitVal = v; globalThis.__diriAwaitOk = true; globalThis.__diriAwaitDone = true; },
      (e) => { globalThis.__diriAwaitErr = e; globalThis.__diriAwaitOk = false; globalThis.__diriAwaitDone = true; }
    );
  };

  // Splits JS source into top-level statements (depth 0, string/comment aware).
  const splitTopLevel = (src) => {
    const stmts = [];
    let cur = '', depth = 0, q = '', esc = false, lineCmt = false, blkCmt = false;
    for (let i = 0; i < src.length; i++) {
      const ch = src[i], nx = src[i + 1] || '';
      if (lineCmt) { cur += ch; if (ch === '\n') lineCmt = false; continue; }
      if (blkCmt) { cur += ch; if (ch === '*' && nx === '/') { cur += nx; i++; blkCmt = false; } continue; }
      if (q) {
        cur += ch;
        if (esc) { esc = false; continue; }
        if (ch === '\\') { esc = true; continue; }
        if (ch === q) q = '';
        continue;
      }
      if (ch === '/' && nx === '/') { cur += ch; lineCmt = true; continue; }
      if (ch === '/' && nx === '*') { cur += ch; blkCmt = true; continue; }
      if (ch === '"' || ch === "'" || ch === '\x60') { q = ch; cur += ch; continue; }
      if (ch === '(' || ch === '[' || ch === '{') { depth++; cur += ch; continue; }
      if (ch === ')' || ch === ']' || ch === '}') { depth = Math.max(0, depth - 1); cur += ch; continue; }
      if (depth === 0 && (ch === ';' || ch === '\n')) {
        if (cur.trim()) stmts.push(cur.trim());
        cur = '';
        continue;
      }
      cur += ch;
    }
    if (cur.trim()) stmts.push(cur.trim());
    return stmts;
  };

  // Prepares user code: sync snippets execute directly in global scope (persisting const/let/var);
  // snippets using top-level await or return are wrapped in an async IIFE with top-level bindings
  // persisted onto globalThis so state survives across REPL turns.
  globalThis.__diriPrepareRepl = (raw) => {
    const src = String(raw || '').trim();
    if (!src) return '';
    const needsAsync = /\bawait\b/.test(src) || /^\s*return\b/m.test(src);
    if (!needsAsync) return src;
    const stmts = splitTopLevel(src);
    if (stmts.length === 0) return '';
    const out = stmts.map((s) => {
      const m = /^(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=(.*)$/s.exec(s);
      return m ? ('globalThis.' + m[1] + ' =' + m[2]) : s;
    });
    const last = out[out.length - 1];
    if (last && !/^(if|for|while|switch|try|catch|finally|throw|return|class|function|const|let|var)\b/.test(last)) {
      const cand = out.slice(0, -1).concat(['return (' + last + ')']).join(';\n');
      try {
        new Function('return (async () => {\n' + cand + '\n})()');
        return '(async () => {\n' + cand + '\n})()';
      } catch {}
    }
    return '(async () => {\n' + out.join(';\n') + '\n})()';
  };

  const host = (op, obj) => {
    const raw = __diriHost(op, JSON.stringify(obj || {}));
    const parsed = JSON.parse(raw || '{"ok":false,"error":"empty host reply"}');
    if (!parsed.ok) throw new Error(parsed.error || (op + ' failed'));
    return parsed;
  };
  const callTool = (name, args) => host('tool', { name, args: args || {} });
  const sleep = (ms) => { host('sleep', { ms: Number(ms) || 50 }); };
  globalThis.sleep = sleep;

  const parseSurfaceFromText = (txt) => {
    const m = /^\[(tab:[^\]]+|win:[^\]]+|mirror:[^\]]+|sim:[^\]]+|mock:[^\]]+)\]/m.exec(String(txt || ''));
    return m ? m[1] : '';
  };

  const isCssSelector = (s) => {
    if (typeof s !== 'string') return false;
    const t = s.trim();
    if (!t || /^@?e\d+$/i.test(t) || /^@?f\d+e\d+$/i.test(t)) return false;
    return /^[#.\[]/.test(t) || /[>\[\]=#:~+]/.test(t) || /^(input|button|a|select|textarea|form|div|span|li|tr|td|th|h[1-6]|label|nav|main|section|article|header|footer|canvas|iframe)(\s|$|\.|#|\[|:)/i.test(t);
  };

  const makePage = (initialSurface) => {
    const P = { surface: initialSurface || '' };

    const needSurface = () => {
      if (!P.surface) {
        const ls = host('last_surface', {}).text || '';
        if (ls.startsWith('tab:')) P.surface = ls;
      }
      if (!P.surface) throw new Error('No active browser page; call page.goto(url) first');
      return P.surface;
    };

    const resolveTarget = (target, opts) => {
      if (target && typeof target === 'object') {
        if (target.__isLocator) return target._resolve();
        const o = {};
        if (target.ref !== undefined) o.ref = String(target.ref).replace(/^@/, '');
        if (target.role) o.role = target.role;
        if (target.name) o.name = target.name;
        if (target.nth !== undefined) o.nth = target.nth;
        return o;
      }
      const s = String(target || '').trim();
      if (/^@?(e\d+|f\d+e\d+)$/i.test(s)) return { ref: s.replace(/^@/, '') };
      if (isCssSelector(s)) {
        const refId = P.evaluate(
          (sel, nth) => {
            const list = [...document.querySelectorAll(sel)];
            const el = list[nth || 0];
            if (!el) return null;
            let id = el.getAttribute('data-diri-ref');
            if (!id) {
              window.__diriRefN = (window.__diriRefN || 0) + 1;
              id = 'e' + window.__diriRefN;
              el.setAttribute('data-diri-ref', id);
            }
            return id;
          },
          s,
          (opts && opts.nth) || 0
        );
        if (!refId) throw new Error('Selector not found: ' + s);
        return { ref: refId };
      }
      return { name: s, nth: (opts && opts.nth) || 0 };
    };

    const makeLocator = (kind, query, extra) => {
      const idx = (extra && extra.nth) || 0;
      const loc = {
        __isLocator: true,
        _resolve() {
          if (kind === 'css') return resolveTarget(query, { nth: idx });
          if (kind === 'role') return { role: query, name: (extra && extra.name) || '', nth: idx };
          if (kind === 'text') return { name: query, nth: idx };
          if (kind === 'label' || kind === 'placeholder') {
            const refId = P.evaluate(
              (q, nth, mode) => {
                const want = String(q || '').toLowerCase();
                const cands = [];
                if (mode === 'placeholder') {
                  for (const el of document.querySelectorAll('input,textarea,select')) {
                    if ((el.getAttribute('placeholder') || '').toLowerCase().includes(want)) cands.push(el);
                  }
                } else {
                  for (const lbl of document.querySelectorAll('label')) {
                    if ((lbl.innerText || '').toLowerCase().includes(want)) {
                      const ctl = lbl.control || (lbl.htmlFor && document.getElementById(lbl.htmlFor)) || lbl.querySelector('input,textarea,select');
                      if (ctl) cands.push(ctl);
                    }
                  }
                  for (const el of document.querySelectorAll('[aria-label]')) {
                    if ((el.getAttribute('aria-label') || '').toLowerCase().includes(want) && !cands.includes(el)) cands.push(el);
                  }
                }
                const el = cands[nth || 0];
                if (!el) return null;
                let id = el.getAttribute('data-diri-ref');
                if (!id) { window.__diriRefN = (window.__diriRefN || 0) + 1; id = 'e' + window.__diriRefN; el.setAttribute('data-diri-ref', id); }
                return id;
              },
              query,
              idx,
              kind
            );
            if (!refId) throw new Error(kind + ' not found: ' + query);
            return { ref: refId };
          }
          return { name: String(query || ''), nth: idx };
        },
        nth(n) { return makeLocator(kind, query, Object.assign({}, extra, { nth: n })); },
        first() { return loc.nth(0); },
        click(opts) { return P.click(loc, opts); },
        dblclick() { return P.dblclick(loc); },
        fill(val, opts) { return P.fill(loc, val, opts); },
        type(val, opts) { return P.type(loc, val, opts); },
        hover() { return P.hover(loc); },
        press(key, mods) { P.click(loc); return P.press(key, mods); },
        selectOption(val) { return P.selectOption(loc, val); },
        count() {
          if (kind === 'css') return P.evaluate((s) => document.querySelectorAll(s).length, query);
          return P.find(typeof query === 'string' ? query : '').split('\n').filter((l) => l.startsWith('@')).length;
        },
        isVisible() {
          if (kind === 'css') {
            return P.evaluate((s, n) => {
              const el = document.querySelectorAll(s)[n || 0];
              if (!el) return false;
              const r = el.getBoundingClientRect();
              return r.width > 0 && r.height > 0;
            }, query, idx);
          }
          try { loc._resolve(); return true; } catch { return false; }
        },
        textContent() {
          if (kind === 'css') return P.evaluate((s, n) => { const el = document.querySelectorAll(s)[n || 0]; return el ? el.textContent : null; }, query, idx);
          const r = loc._resolve();
          return r.ref ? P.evaluate((id) => { const el = document.querySelector('[data-diri-ref=' + JSON.stringify(id) + ']'); return el ? el.textContent : null; }, r.ref) : null;
        },
        innerText() {
          if (kind === 'css') return P.evaluate((s, n) => { const el = document.querySelectorAll(s)[n || 0]; return el ? el.innerText : null; }, query, idx);
          const r = loc._resolve();
          return r.ref ? P.evaluate((id) => { const el = document.querySelector('[data-diri-ref=' + JSON.stringify(id) + ']'); return el ? el.innerText : null; }, r.ref) : null;
        },
        inputValue() {
          if (kind === 'css') return P.evaluate((s, n) => { const el = document.querySelectorAll(s)[n || 0]; return el ? (el.value ?? '') : ''; }, query, idx);
          const r = loc._resolve();
          return r.ref ? P.evaluate((id) => { const el = document.querySelector('[data-diri-ref=' + JSON.stringify(id) + ']'); return el ? (el.value ?? el.innerText ?? '') : ''; }, r.ref) : '';
        },
        waitFor(opts) {
          const ms = (opts && opts.timeout) || 5000;
          const t0 = Date.now();
          while (Date.now() - t0 < ms) {
            if (loc.isVisible()) return true;
            sleep(50);
          }
          throw new Error('Timeout waiting for locator: ' + query);
        },
      };
      return loc;
    };

    P.goto = (url, opts) => {
      if (!P.surface) {
        const res = callTool('cua_open', Object.assign({ url }, opts || {}));
        P.surface = parseSurfaceFromText(res.text) || res.last_surface || P.surface;
        return res.text;
      }
      const res = callTool('cua_act', { surface: P.surface, actions: [{ op: 'goto', url }] });
      return res.text;
    };
    P.snapshot = (opts) => callTool('cua_observe', Object.assign({ surface: needSurface(), mode: 'snapshot' }, opts || {})).text;
    P.observe = P.snapshot;
    P.diff = () => callTool('cua_observe', { surface: needSurface(), mode: 'diff' }).text;
    P.find = (find, role) => callTool('cua_find', { surface: needSurface(), find: find || '', role: role || '' }).text;
    P.screenshot = (opts) => callTool('cua_observe', Object.assign({ surface: needSurface(), mode: 'screenshot' }, opts || {})).text;
    P.console = () => callTool('cua_observe', { surface: needSurface(), mode: 'console' }).text;
    P.evaluate = (fnOrExpr, ...args) => {
      const sid = needSurface();
      const expr = typeof fnOrExpr === 'function'
        ? '(' + fnOrExpr.toString() + ')(...(' + JSON.stringify(args) + '))'
        : String(fnOrExpr);
      const res = host('page_eval', { surface: sid, expr });
      try { return JSON.parse(res.text); } catch { return res.text; }
    };
    P.url = () => P.evaluate('location.href');
    P.title = () => P.evaluate('document.title');
    P.content = () => P.evaluate('document.documentElement.outerHTML');
    P.setViewportSize = (sz) => {
      const sid = needSurface();
      return host('set_viewport', { surface: sid, width: sz.width || 1440, height: sz.height || 900 }).text;
    };
    P.locator = (sel) => makeLocator('css', sel);
    P.getByRole = (role, opts) => makeLocator('role', role, opts);
    P.getByText = (text) => makeLocator('text', text);
    P.getByLabel = (text) => makeLocator('label', text);
    P.getByPlaceholder = (text) => makeLocator('placeholder', text);
    P.batch = (actions, opts) => callTool('cua_act', Object.assign({ surface: needSurface(), actions }, opts || {})).text;
    P.click = (target, opts) => P.batch([Object.assign({ op: 'click' }, resolveTarget(target, opts), opts || {})]);
    P.dblclick = (target) => P.batch([Object.assign({ op: 'click', double: true }, resolveTarget(target))]);
    P.fill = (target, text, opts) => P.batch([Object.assign({ op: 'fill', text: String(text) }, resolveTarget(target, opts), opts || {})]);
    P.type = (target, text, opts) => P.batch([Object.assign({ op: 'type', text: String(text) }, resolveTarget(target, opts), opts || {})]);
    P.hover = (target) => P.batch([Object.assign({ op: 'hover' }, resolveTarget(target))]);
    P.selectOption = (target, text) => P.batch([Object.assign({ op: 'select', text: String(text) }, resolveTarget(target))]);
    P.press = (key, mods) => P.batch([Object.assign({ op: 'key', key: String(key) }, mods ? { mods } : {})]);
    P.scroll = (dy, dx) => P.batch([{ op: 'scroll', dy: dy ?? 500, dx: dx ?? 0 }]);
    P.drag = (from, to) => {
      const f = resolveTarget(from), t = resolveTarget(to);
      const act = { op: 'drag' };
      if (f.ref) act.from_ref = f.ref; else if (f.name) act.from_name = f.name;
      if (t.ref) act.to_ref = t.ref; else if (t.name) act.to_name = t.name;
      return P.batch([act]);
    };
    P.upload = (target, paths) => P.batch([Object.assign({ op: 'upload', paths: Array.isArray(paths) ? paths : [paths] }, resolveTarget(target))]);
    P.dialog = (accept, text) => P.batch([Object.assign({ op: 'dialog', accept: accept !== false }, text ? { text } : {})]);
    P.waitForTimeout = (ms) => { sleep(ms); };
    P.waitForText = (text, timeoutMs) => P.batch([{ op: 'wait', text: String(text), duration_ms: timeoutMs || 5000 }]);
    P.waitForSelector = (sel, opts) => P.locator(sel).waitFor(opts);
    P.close = () => {
      const sid = needSurface();
      const r = callTool('cua_close', { surface: sid }).text;
      P.surface = '';
      return r;
    };
    return P;
  };

  const makeComputer = (boundSurface) => {
    const C = { surface: boundSurface || '' };
    const needSurface = () => {
      if (!C.surface) {
        const ls = host('last_surface', {}).text || '';
        if (ls) C.surface = ls;
      }
      if (!C.surface) throw new Error('No active desktop surface; call computer.open(app) or computer.use(id) first');
      return C.surface;
    };
    const resolveDesktop = (target) => {
      if (typeof target === 'number') return { ref: target };
      if (typeof target === 'string') {
        const t = target.trim();
        if (/^@?\d+$/.test(t)) return { ref: Number(t.replace(/^@/, '')) };
        if (/^@?(e\d+|f\d+e\d+)$/i.test(t)) return { ref: t.replace(/^@/, '') };
        return { name: t };
      }
      if (target && typeof target === 'object') return Object.assign({}, target);
      return {};
    };
    const actOne = (action) => {
      const txt = callTool('cua_act', { surface: needSurface(), actions: [action] }).text;
      try { return JSON.parse(txt); } catch { return txt; }
    };

    C.surfaces = (filter) => {
      const txt = callTool('cua_list_surfaces', filter ? { filter } : {}).text;
      const obj = JSON.parse(txt);
      return obj.surfaces || [];
    };
    C.use = (surfaceId) => { C.surface = surfaceId; return C; };
    C.app = (nameOrSurface) => {
      if (/^(win|tab|mirror|sim|mock):/.test(nameOrSurface)) return makeComputer(nameOrSurface);
      const list = C.surfaces(nameOrSurface);
      if (list.length > 0) return makeComputer(list[0].id);
      const opened = C.open(nameOrSurface);
      return makeComputer(opened.surface || C.surface);
    };
    C.open = (appOrUrl, opts) => {
      const a = Object.assign({}, opts || {});
      if (/^https?:\/\//i.test(appOrUrl)) a.url = appOrUrl;
      else if (appOrUrl.startsWith('/') || appOrUrl.startsWith('~')) a.url = appOrUrl;
      else a.app = appOrUrl;
      const txt = callTool('cua_open', a).text;
      try {
        const obj = JSON.parse(txt);
        if (obj.surface) C.surface = obj.surface;
        return obj;
      } catch {
        const sid = parseSurfaceFromText(txt);
        if (sid) C.surface = sid;
        return { surface: sid, text: txt };
      }
    };
    C.observe = (modeOrOpts) => {
      const o = typeof modeOrOpts === 'string' ? { mode: modeOrOpts } : (modeOrOpts || {});
      return callTool('cua_observe', Object.assign({ surface: needSurface(), mode: 'tree' }, o)).text;
    };
    C.snapshot = C.observe;
    C.nodes = (snapOrOpts) => {
      const txt = typeof snapOrOpts === 'string' ? snapOrOpts : C.observe(snapOrOpts);
      const out = [];
      for (const line of String(txt || '').split('\n')) {
        const m = /^@([A-Za-z0-9_]+)\s+(\S+)\s+"((?:\\.|[^"\\])*)"/.exec(line.trim());
        if (!m) continue;
        const idNum = /^\d+$/.test(m[1]) ? Number(m[1]) : m[1];
        out.push({ ref: '@' + m[1], id: idNum, role: m[2], text: m[3].replace(/\\"/g, '"'), raw: line });
      }
      return out;
    };
    C.diff = () => callTool('cua_observe', { surface: needSurface(), mode: 'diff' }).text;
    C.find = (find, role) => callTool('cua_find', { surface: needSurface(), find: find || '', role: role || '' }).text;
    C.screenshot = (opts) => callTool('cua_observe', Object.assign({ surface: needSurface(), mode: 'screenshot' }, opts || {})).text;
    C.batch = (actionsOrOpts, opts) => {
      let req;
      if (actionsOrOpts && !Array.isArray(actionsOrOpts) && typeof actionsOrOpts === 'object' && Array.isArray(actionsOrOpts.actions)) {
        req = Object.assign({ surface: needSurface() }, actionsOrOpts, opts || {});
      } else {
        req = Object.assign({ surface: needSurface(), actions: actionsOrOpts }, opts || {});
      }
      const txt = callTool('cua_act', req).text;
      try { return JSON.parse(txt); } catch { return txt; }
    };
    C.harvest = (maxPagesOrOpts) => {
      const o = typeof maxPagesOrOpts === 'number'
        ? { max_pages: maxPagesOrOpts }
        : Object.assign({ max_pages: 5 }, maxPagesOrOpts || {});
      const userPipe = !!o.into;
      const pipeName = o.into || ('__repl_h_' + Date.now().toString(36));
      const hAct = Object.assign({ op: 'harvest_list', direction: 'down' }, o, { into: pipeName });
      const steps = [
        hAct,
        { op: 'pipe', action: 'peek', pipe: pipeName, limit: o.limit || 500 }
      ];
      if (!userPipe) steps.push({ op: 'pipe', action: 'clear', pipe: pipeName });
      const res = C.batch(steps);
      let rows = [];
      if (res && Array.isArray(res.pipes)) {
        for (const p of res.pipes) {
          if (p && p.action === 'peek' && Array.isArray(p.rows)) {
            rows = p.rows.map((r) => (r && typeof r === 'object' && 'text' in r) ? r.text : r);
          }
        }
      }
      return { rows, count: rows.length, elapsed_ms: res && res.elapsed_ms ? res.elapsed_ms : 0, raw: res };
    };
    C.waitFor = (text, msOrOpts) => {
      const sid = needSurface();
      const isMirror = sid.startsWith('mirror:');
      const o = typeof msOrOpts === 'number' ? { ms: msOrOpts } : (msOrOpts || {});
      return actOne(Object.assign(
        { op: 'wait', text: String(text), duration_ms: o.ms || o.duration_ms || 4000 },
        isMirror && o.after_change === undefined ? { after_change: true } : {},
        o
      ));
    };
    C.swipe = (x0, y0, x1, y1, opts) => {
      const sid = needSurface();
      const isMirror = sid.startsWith('mirror:');
      const base = isMirror
        ? { op: 'swipe', px0: x0, py0: y0, px1: x1, py1: y1, duration_ms: 220, inertia: false }
        : { op: 'swipe', x0, y0, x1, y1, duration_ms: 220 };
      return actOne(Object.assign(base, opts || {}));
    };
    C.back = (opts) => actOne(Object.assign({ op: 'back', expect_change: true }, opts || {}));
    C.mute = (muted) => actOne({ op: 'mute', muted: muted !== false });
    C.sleep = (ms) => { sleep(ms); };
    C.click = (target, opts) => actOne(Object.assign({ op: 'click' }, resolveDesktop(target), opts || {}));
    C.doubleClick = (target) => actOne(Object.assign({ op: 'click', double: true }, resolveDesktop(target)));
    C.rightClick = (target) => actOne(Object.assign({ op: 'click', right: true }, resolveDesktop(target)));
    C.fill = (target, text, opts) => actOne(Object.assign({ op: 'fill', text: String(text) }, resolveDesktop(target), opts || {}));
    C.type = (text, target, opts) => actOne(Object.assign({ op: 'type', text: String(text) }, target !== undefined ? resolveDesktop(target) : {}, opts || {}));
    C.key = (key, mods) => actOne(Object.assign({ op: 'key', key: String(key) }, mods ? { mods } : {}));
    C.press = C.key;
    C.hover = (target) => actOne(Object.assign({ op: 'hover' }, resolveDesktop(target)));
    C.select = (target, text) => actOne(Object.assign({ op: 'select', text: String(text) }, resolveDesktop(target)));
    C.scroll = (dy, dx) => actOne({ op: 'scroll', dy: dy ?? 360, dx: dx ?? 0 });
    C.drag = (from, to) => {
      const f = resolveDesktop(from), t = resolveDesktop(to);
      const act = { op: 'drag' };
      if (f.ref !== undefined) act.from_ref = String(f.ref); else if (f.name) act.from_name = f.name; else if (f.x !== undefined) { act.x0 = f.x; act.y0 = f.y; }
      if (t.ref !== undefined) act.to_ref = String(t.ref); else if (t.name) act.to_name = t.name; else if (t.x !== undefined) { act.x1 = t.x; act.y1 = t.y; }
      return actOne(act);
    };
    C.menu = (path) => actOne({ op: 'menu', path: String(path) });
    C.wait = (msOrText) => typeof msOrText === 'number' ? sleep(msOrText) : actOne({ op: 'wait', text: String(msOrText), duration_ms: 5000 });
    C.close = (opts) => {
      const sid = needSurface();
      const r = callTool('cua_close', Object.assign({ surface: sid }, opts || {})).text;
      C.surface = '';
      return r;
    };
    C.skills = (action, opts) => {
      const txt = callTool('cua_skills', Object.assign({ action }, opts || {})).text;
      try { return JSON.parse(txt); } catch { return txt; }
    };
    return C;
  };

  globalThis.page = makePage('');
  globalThis.computer = makeComputer('');
  globalThis.browser = {
    newPage(url, opts) {
      const res = callTool('cua_open', Object.assign({ url: url || 'about:blank' }, opts || {}));
      const sid = parseSurfaceFromText(res.text) || res.last_surface || '';
      const p = makePage(sid);
      globalThis.page.surface = sid;
      return p;
    },
    pages() {
      return globalThis.computer.surfaces().filter((s) => s.kind === 'browser_tab');
    },
  };

  globalThis.__diriSyncSurface = (sid) => {
    if (!sid) return;
    if (sid.startsWith('tab:')) globalThis.page.surface = sid;
    globalThis.computer.surface = sid;
  };
})();`
