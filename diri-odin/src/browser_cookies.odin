package diri

// ── Settings › Browser, and bringing cookies over ────────────────────────────
//
// Pages in Diri have their own cookies. They stay after quitting unless a person turns that off; then
// pages keep everything in memory.
//
// Cookies come in one way: the person exports a cookies.txt from their browser, picks that file here,
// and ticks the sites they want. Diri does not read other browsers' own cookie stores or ask for the
// Keychain keys that lock them. The file is held only while the list is up, its bytes are cleared
// after, and no value is logged, stored by Diri or sent anywhere: WebKit's cookie store on this Mac is
// the only place they go. cookies.txt has no passwords in it.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

COOKIE_FILE_MAX :: 4 * 1024 * 1024

Bw_Str :: enum u8 {
	Title,
	Open_Written,
	Open_Written_Tip,
	Keep,
	Keep_Tip,
	Import,
	Import_Tip,
	Choose,
	Import_Go,
	Cancel,
	Bad_File,
	Too_Big,
	None_Left,
	Added_One,
	Added_Many,
	Not_Added,
	Delete_File,
	Tool_Select,
	Tool_Pen,
	Tool_Box,
	Tool_Arrow,
	Tool_Text,
	Clear,
	Add_To_Chat,
	Mark_Failed,
	No_Servers,
	Looking,
}

@(rodata)
BW_STRINGS := [Locale][Bw_Str]string{
	.EN = {
		.Title            = "Browser",
		.Open_Written     = "Open pages agents write",
		.Open_Written_Tip = "A new HTML page opens beside its chat",
		.Keep             = "Keep cookies after quitting",
		.Keep_Tip         = "Off: pages sign out when you quit Diri",
		.Import           = "Import cookies",
		.Import_Tip       = "Uses a cookies.txt file exported from another browser",
		.Choose           = "Choose file…",
		.Import_Go        = "Import",
		.Cancel           = "Cancel",
		.Bad_File         = "That isn't a cookies.txt file.",
		.Too_Big          = "That file is over 4 MB. Export fewer sites.",
		.None_Left        = "Every cookie in that file has expired.",
		.Added_One        = "Imported 1 site.",
		.Added_Many       = "Imported %d sites.",
		.Not_Added        = "Couldn't import those cookies.",
		.Delete_File      = "The file can still sign in as you. Delete it when you're done.",
		.Tool_Select      = "Pick an element or drag an area",
		.Tool_Pen         = "Pen",
		.Tool_Box         = "Box",
		.Tool_Arrow       = "Arrow",
		.Tool_Text        = "Text",
		.Clear            = "Clear",
		.Add_To_Chat      = "Add to chat",
		.Mark_Failed      = "Couldn't save the picture",
		.No_Servers       = "No servers running",
		.Looking          = "Looking for servers",
	},
	.ES = {
		.Title            = "Navegador",
		.Open_Written     = "Abrir las páginas que escriben los agentes",
		.Open_Written_Tip = "Una página HTML nueva se abre junto a su chat",
		.Keep             = "Conservar las cookies al salir",
		.Keep_Tip         = "Desactivado: las sesiones se cierran al salir de Diri",
		.Import           = "Importar cookies",
		.Import_Tip       = "Usa un archivo cookies.txt exportado de otro navegador",
		.Choose           = "Elegir archivo…",
		.Import_Go        = "Importar",
		.Cancel           = "Cancelar",
		.Bad_File         = "Ese archivo no es un cookies.txt.",
		.Too_Big          = "El archivo supera los 4 MB. Exporta menos sitios.",
		.None_Left        = "Todas las cookies de ese archivo han caducado.",
		.Added_One        = "Se importó 1 sitio.",
		.Added_Many       = "Se importaron %d sitios.",
		.Not_Added        = "No se pudieron importar esas cookies.",
		.Delete_File      = "Con el archivo aún se puede entrar en tus cuentas. Bórralo al terminar.",
		.Tool_Select      = "Elige un elemento o arrastra una zona",
		.Tool_Pen         = "Lápiz",
		.Tool_Box         = "Recuadro",
		.Tool_Arrow       = "Flecha",
		.Tool_Text        = "Texto",
		.Clear            = "Borrar",
		.Add_To_Chat      = "Añadir al chat",
		.Mark_Failed      = "No se pudo guardar la imagen",
		.No_Servers       = "No hay servidores en marcha",
		.Looking          = "Buscando servidores",
	},
	.ZH = {
		.Title            = "浏览器",
		.Open_Written     = "打开智能体编写的页面",
		.Open_Written_Tip = "新的 HTML 页面会在对话旁打开",
		.Keep             = "退出后保留 Cookie",
		.Keep_Tip         = "关闭后，退出 Diri 时网页会退出登录",
		.Import           = "导入 Cookie",
		.Import_Tip       = "使用从其他浏览器导出的 cookies.txt 文件",
		.Choose           = "选择文件…",
		.Import_Go        = "导入",
		.Cancel           = "取消",
		.Bad_File         = "这不是 cookies.txt 文件。",
		.Too_Big          = "文件超过 4 MB，请减少导出的网站。",
		.None_Left        = "该文件中的 Cookie 均已过期。",
		.Added_One        = "已导入 1 个网站。",
		.Added_Many       = "已导入 %d 个网站。",
		.Not_Added        = "无法导入这些 Cookie。",
		.Delete_File      = "该文件仍可用于登录你的账号，用完请删除。",
		.Tool_Select      = "选取元素或拖选区域",
		.Tool_Pen         = "画笔",
		.Tool_Box         = "方框",
		.Tool_Arrow       = "箭头",
		.Tool_Text        = "文字",
		.Clear            = "清除",
		.Add_To_Chat      = "添加到对话",
		.Mark_Failed      = "无法保存图片",
		.No_Servers       = "没有正在运行的服务器",
		.Looking          = "正在查找服务器",
	},
	.JA = {
		.Title            = "ブラウザ",
		.Open_Written     = "エージェントが作成したページを開く",
		.Open_Written_Tip = "新しい HTML ページをチャットの横に開きます",
		.Keep             = "終了後も Cookie を保持",
		.Keep_Tip         = "オフの場合、Diri の終了時にページからサインアウトします",
		.Import           = "Cookie を読み込む",
		.Import_Tip       = "他のブラウザから書き出した cookies.txt を使用します",
		.Choose           = "ファイルを選択…",
		.Import_Go        = "読み込む",
		.Cancel           = "キャンセル",
		.Bad_File         = "cookies.txt ファイルではありません。",
		.Too_Big          = "ファイルが 4 MB を超えています。書き出すサイトを減らしてください。",
		.None_Left        = "ファイル内の Cookie はすべて期限切れです。",
		.Added_One        = "1 件のサイトを読み込みました。",
		.Added_Many       = "%d 件のサイトを読み込みました。",
		.Not_Added        = "Cookie を読み込めませんでした。",
		.Delete_File      = "このファイルでサインインできる状態が残ります。完了したら削除してください。",
		.Tool_Select      = "要素を選択または範囲をドラッグ",
		.Tool_Pen         = "ペン",
		.Tool_Box         = "枠線",
		.Tool_Arrow       = "矢印",
		.Tool_Text        = "テキスト",
		.Clear            = "消去",
		.Add_To_Chat      = "チャットに追加",
		.Mark_Failed      = "画像を保存できませんでした",
		.No_Servers       = "実行中のサーバーはありません",
		.Looking          = "サーバーを検索中",
	},
	.KO = {
		.Title            = "브라우저",
		.Open_Written     = "에이전트가 작성한 페이지 열기",
		.Open_Written_Tip = "새 HTML 페이지를 채팅 옆에 엽니다",
		.Keep             = "종료 후에도 쿠키 유지",
		.Keep_Tip         = "끄면 Diri를 종료할 때 웹페이지에서 로그아웃됩니다",
		.Import           = "쿠키 가져오기",
		.Import_Tip       = "다른 브라우저에서 내보낸 cookies.txt 파일을 사용합니다",
		.Choose           = "파일 선택…",
		.Import_Go        = "가져오기",
		.Cancel           = "취소",
		.Bad_File         = "cookies.txt 파일이 아닙니다.",
		.Too_Big          = "파일이 4 MB를 넘습니다. 내보내는 사이트 수를 줄여주세요.",
		.None_Left        = "파일의 모든 쿠키가 만료되었습니다.",
		.Added_One        = "1개 사이트를 가져왔습니다.",
		.Added_Many       = "%d개 사이트를 가져왔습니다.",
		.Not_Added        = "쿠키를 가져올 수 없습니다.",
		.Delete_File      = "이 파일로 여전히 로그인할 수 있습니다. 작업이 끝나면 삭제하세요.",
		.Tool_Select      = "요소 선택 또는 영역 드래그",
		.Tool_Pen         = "펜",
		.Tool_Box         = "상자",
		.Tool_Arrow       = "화살표",
		.Tool_Text        = "텍스트",
		.Clear            = "지우기",
		.Add_To_Chat      = "채팅에 추가",
		.Mark_Failed      = "이미지를 저장할 수 없습니다",
		.No_Servers       = "실행 중인 서버 없음",
		.Looking          = "서버 찾는 중",
	},
}

bw_tr :: proc(s: Bw_Str) -> string {return BW_STRINGS[g_app.locale][s]}

bw_notice :: proc(s: Bw_Str) {
	g_keys.notice = bw_tr(s)
	g_keys.notice_t = 3
}

// ── cookies.txt ──────────────────────────────────────────────────────────────

// One line of the file. The strings are parts of Cookies_State.data.
Cookie_Line :: struct {
	domain, path, name, value: string,
	expires:                   i64, // unix seconds; 0 = until the store goes away
	subdomains, secure:        bool,
	http_only:                 bool,
	site:                      int, // in Cookies_State.sites, once sorted
}

Cookie_Site :: struct {
	name: string, // part of `data`
	on:   bool,
}

Cookies_State :: struct {
	until_quit: bool, // the setting; stored as cookies_until_quit
	data:       []u8, // heap; the chosen file, cleared as soon as it is not needed
	lines:      [dynamic]Cookie_Line,
	sites:      [dynamic]Cookie_Site,
	status:     Bw_Str,
	status_on:  bool,
	added:      int, // sites, for .Added_Many
	written_r:  Rect,
	keep_r:     Rect,
	choose_r:   Rect,
	import_r:   Rect,
	cancel_r:   Rect,
	list_y:     f32,
	list_x:     f32,
	list_w:     f32,
}

g_cookies: Cookies_State

COOKIE_ROW_H :: f32(30)

// "accounts.google.com" → "google.com". A short list stands in for the public suffixes: getting one
// wrong only changes how the rows are grouped.
cookie_site :: proc(domain: string) -> string {
	d := strings.trim_left(domain, ".")
	if len(d) == 0 || strings.index_byte(d, ':') >= 0 do return d
	last := strings.last_index_byte(d, '.')
	if last < 0 do return d
	if c := d[len(d) - 1]; c >= '0' && c <= '9' do return d // an address
	keep := 2
	mid := d[:last]
	second := mid[strings.last_index_byte(mid, '.') + 1:]
	if len(d) - last - 1 == 2 {
		switch second {
		case "co", "com", "org", "net", "gov", "ac", "edu", "or", "ne", "go": keep = 3
		}
	}
	switch d[last - len(second):] {
	case "github.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev", "herokuapp.com", "web.app", "fly.dev": keep = 3
	}
	at := len(d)
	for _ in 0 ..< keep {
		at = strings.last_index_byte(d[:at], '.')
		if at < 0 do return d
	}
	return d[at + 1:]
}

// Reads the Netscape format every exporter writes: seven fields with tabs between. `any` is false when
// no line looks like one.
cookies_parse :: proc(s: string, now: i64, out: ^[dynamic]Cookie_Line) -> (any: bool) {
	rest := s
	for raw in strings.split_lines_iterator(&rest) {
		line := raw
		http_only := strings.has_prefix(line, "#HttpOnly_")
		if http_only do line = line[len("#HttpOnly_"):]
		else if strings.has_prefix(line, "#") do continue
		f: [7]string
		n := 0
		for n < 6 {
			i := strings.index_byte(line, '\t')
			if i < 0 do break
			f[n] = line[:i]
			line = line[i + 1:]
			n += 1
		}
		if n < 6 do continue
		f[6] = line
		if len(strings.trim_left(f[0], ".")) == 0 || len(f[5]) == 0 || !strings.has_prefix(f[2], "/") do continue
		expires, ok := strconv.parse_f64(f[4])
		if !ok do continue
		any = true
		if expires > 0 && i64(expires) <= now do continue
		append(out, Cookie_Line{
			domain = f[0], path = f[2], name = f[5], value = f[6],
			expires = max(0, i64(expires)),
			subdomains = f[1] == "TRUE" || f[0][0] == '.',
			secure = f[3] == "TRUE",
			http_only = http_only,
		})
	}
	return
}

// Lets go of the file. Its bytes are cleared first: they sign in to things.
cookies_forget :: proc() {
	c := &g_cookies
	if len(c.data) > 0 do mem.zero_explicit(raw_data(c.data), len(c.data))
	delete(c.data, runtime.heap_allocator())
	c.data = nil
	delete(c.lines)
	delete(c.sites)
	c.lines, c.sites = nil, nil
	c.status_on = false
}

@(private = "file")
cookies_say :: proc(s: Bw_Str) {
	g_cookies.status = s
	g_cookies.status_on = true
}

// The chosen file: its sites come up as a list, none ticked.
cookies_load :: proc(path: string, now: i64) {
	cookies_forget()
	c := &g_cookies
	heap := runtime.heap_allocator()
	f, err := os.open(path)
	if err != nil {
		cookies_say(.Bad_File)
		return
	}
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size <= 0 {
		cookies_say(.Bad_File)
		return
	}
	if size > COOKIE_FILE_MAX {
		cookies_say(.Too_Big)
		return
	}
	c.data = make([]u8, int(size), heap)
	n := 0
	for n < len(c.data) {
		k, rerr := os.read(f, c.data[n:])
		if k <= 0 || rerr != nil do break
		n += k
	}
	c.lines = make([dynamic]Cookie_Line, heap)
	c.sites = make([dynamic]Cookie_Site, heap)
	any := cookies_parse(string(c.data[:n]), now, &c.lines)
	if len(c.lines) == 0 {
		cookies_forget()
		cookies_say(any ? .None_Left : .Bad_File)
		return
	}
	for l in c.lines {
		site := cookie_site(l.domain)
		dup := false
		for x in c.sites do if x.name == site do dup = true
		if !dup do append(&c.sites, Cookie_Site{name = site})
	}
	slice.sort_by(c.sites[:], proc(a, b: Cookie_Site) -> bool {return a.name < b.name})
	for &l in c.lines {
		site := cookie_site(l.domain)
		for x, i in c.sites do if x.name == site do l.site = i
	}
}

cookies_any_on :: proc() -> bool {
	for s in g_cookies.sites do if s.on do return true
	return false
}

Cookie_Set :: #type proc(l: ^Cookie_Line, domain: string) -> bool

@(private = "file")
cookie_set_webkit :: proc(l: ^Cookie_Line, domain: string) -> bool {
	when HAS_BROWSER {
		return diri_os_browser_cookie_set(
			raw_data(domain), i32(len(domain)), raw_data(l.path), i32(len(l.path)),
			raw_data(l.name), i32(len(l.name)), raw_data(l.value), i32(len(l.value)),
			l.expires, l.secure, l.http_only,
		)
	} else {
		return false
	}
}

// Puts the ticked sites' cookies in the store Diri's pages use, and lets go of the file.
cookies_import :: proc(set: Cookie_Set = cookie_set_webkit) {
	c := &g_cookies
	if !cookies_any_on() do return
	got := make([]bool, len(c.sites), context.temp_allocator)
	for &l in c.lines {
		if !c.sites[l.site].on do continue
		domain := l.domain
		if l.subdomains && domain[0] != '.' do domain = strings.concatenate({".", domain}, context.temp_allocator)
		if set(&l, domain) do got[l.site] = true
	}
	n := 0
	for g in got do if g do n += 1
	cookies_forget()
	c.added = n
	cookies_say(n == 0 ? .Not_Added : n == 1 ? .Added_One : .Added_Many)
}

// Off: pages keep cookies on disk. On: in memory, until Diri quits. Open pages load again to move over.
cookies_set_until_quit :: proc(app: ^App_State, on: bool) {
	if g_cookies.until_quit == on do return
	g_cookies.until_quit = on
	when HAS_BROWSER {
		diri_os_browser_set_ephemeral(on)
		for &bt, i in app.browsers {
			if !app.browser_used[i] || bt.native_slot < 0 do continue
			annot_stop(&bt)
			diri_os_browser_destroy(bt.native_slot)
			bt.native_slot = -1
			browser_ensure_native(&bt)
		}
	}
}

// ── The page in Settings ─────────────────────────────────────────────────────

browser_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y0, pw: f32, vp: Rect, th: ^Theme, mx, my: f32, is_top: bool) -> f32 {
	c := &g_cookies
	c.written_r, c.keep_r, c.choose_r, c.import_r, c.cancel_r = {}, {}, {}, {}, {}
	live := is_top && rect_contains(vp, mx, my)
	cy := y0
	row :: proc(dl: ^Draw_List, title, tip_s: string, px, cy, pw, right: f32, th: ^Theme, live: bool, key: int) {
		draw_text_ellipsized(dl, title, px, Rect{px, cy, pw - right, 34}, pw - right, 13.5, th.text)
		tip(Rect{px, cy + 7, min(pw - right, measure_text(title, 13.5) + 4), 20}, tip_s, "", key, !live)
	}
	row(dl, bw_tr(.Open_Written), bw_tr(.Open_Written_Tip), px, cy, pw, 50, th, live, 9510)
	c.written_r = Rect{px + pw - skin_switch_w(), cy + 7, skin_switch_w(), 20}
	draw_settings_switch(dl, c.written_r, !g_written.off, live && rect_contains(c.written_r, mx, my), th)
	cy += SETTINGS_GENERAL_PITCH

	draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	row(dl, bw_tr(.Keep), bw_tr(.Keep_Tip), px, cy, pw, 50, th, live, 9511)
	c.keep_r = Rect{px + pw - skin_switch_w(), cy + 7, skin_switch_w(), 20}
	draw_settings_switch(dl, c.keep_r, !c.until_quit, live && rect_contains(c.keep_r, mx, my), th)
	cy += SETTINGS_GENERAL_PITCH

	draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
	if len(c.sites) == 0 {
		w := math_ceil_text(bw_tr(.Choose)) + 28
		row(dl, bw_tr(.Import), bw_tr(.Import_Tip), px, cy, pw, w + 16, th, live, 9512)
		c.choose_r = Rect{px + pw - w, cy + 2, w, 30}
		draw_ff_button(dl, c.choose_r, bw_tr(.Choose), .Secondary, th, .Compact, live && rect_contains(c.choose_r, mx, my), false, false)
		cy += SETTINGS_GENERAL_PITCH - 6
		if c.status_on {
			s := bw_tr(c.status)
			if c.status == .Added_Many do s = fmt.tprintf(s, c.added)
			added := c.status == .Added_One || c.status == .Added_Many
			if added do s = strings.concatenate({s, " ", bw_tr(.Delete_File)}, context.temp_allocator)
			col := added ? th.text_muted : th.dark ? Color{0.94, 0.44, 0.42, 1} : Color{0.78, 0.18, 0.18, 1}
			cy += draw_text_wrapped(dl, s, px, cy, pw, 12.5, 18, col)
		}
		return cy + 6
	}

	// The file's sites. The buttons are above them: the list can be long.
	iw, cw := math_ceil_text(bw_tr(.Import_Go)) + 32, math_ceil_text(bw_tr(.Cancel)) + 28
	draw_text_ellipsized(dl, bw_tr(.Import), px, Rect{px, cy, pw - iw - cw - 24, 34}, pw - iw - cw - 24, 13.5, th.text)
	c.import_r = Rect{px + pw - iw, cy + 2, iw, 30}
	c.cancel_r = Rect{c.import_r.x - cw - 6, cy + 2, cw, 30}
	draw_ff_button(dl, c.cancel_r, bw_tr(.Cancel), .Ghost, th, .Compact, live && rect_contains(c.cancel_r, mx, my), false, false)
	ready := cookies_any_on()
	draw_ff_button(dl, c.import_r, bw_tr(.Import_Go), ready ? .Primary : .Secondary, th, .Compact, ready && live && rect_contains(c.import_r, mx, my), false, false)
	cy += SETTINGS_GENERAL_PITCH - 7
	c.list_x, c.list_y, c.list_w = px, cy, pw
	for s in c.sites {
		r := Rect{px - 8, cy, pw + 16, COOKIE_ROW_H}
		if cy + COOKIE_ROW_H >= vp.y && cy <= vp.y + vp.h {
			if live && rect_contains(r, mx, my) do draw_rect(dl, r, th.hover_fill, 8)
			draw_ff_checkbox(dl, Rect{px, cy + 7, 16, 16}, s.on, th)
			draw_text_ellipsized(dl, s.name, px + 26, Rect{px + 26, cy, pw - 26, COOKIE_ROW_H}, pw - 26, 13, th.text)
		}
		cy += COOKIE_ROW_H
	}
	return cy + 6
}

@(private = "file")
math_ceil_text :: proc(s: string) -> f32 {return f32(int(measure_text(s, 13)) + 1)}

browser_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	c := &g_cookies
	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	switch {
	case hit(c.written_r, x, y):
		g_written.off = !g_written.off
		persist_prefs_to_daemon(app)
	case hit(c.keep_r, x, y):
		cookies_set_until_quit(app, !c.until_quit)
		persist_prefs_to_daemon(app)
	case hit(c.choose_r, x, y):
		buf: [1024]u8
		n := diri_os_pick_file(cstring("txt"), &buf[0], i32(len(buf)))
		if n > 0 do cookies_load(string(buf[:n]), diri_now_unix())
	case hit(c.cancel_r, x, y):
		cookies_forget()
	case hit(c.import_r, x, y):
		cookies_import()
	case len(c.sites) > 0 && x >= c.list_x - 8 && x <= c.list_x + c.list_w + 8 && y >= c.list_y:
		i := int((y - c.list_y) / COOKIE_ROW_H)
		if i >= len(c.sites) do return false
		c.sites[i].on = !c.sites[i].on
	case:
		return false
	}
	return true
}
