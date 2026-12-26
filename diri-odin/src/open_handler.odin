package diri

// Links and files macOS hands to Diri: ssh:// and telnet:// links, x-man-page:// links, and
// .command / .tool / .sh files. Same rules as Diri 1.0's open_handler.rs.
//
// A link is untrusted: any web page can offer one. Each becomes one argv, exec'd directly in a new
// terminal and never put on a shell command line, and every value in it is checked against a narrow
// character set, so a host that would read as an option (-oProxyCommand=…) or hold ssh_config
// tokens (%h) is refused before anything runs. Scripts run only when they are executable and
// were not downloaded; the script's path reaches the shell as $0, never as text.
//
// The argv belongs to that one start. A terminal restored after a restart, or recreated after the
// daemon went away, opens as a plain shell in the same folder: a link never runs twice.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"
import "core:testing"

OPEN_LINK_MAX :: 4096
// Waits this long for the daemon after a cold start by a link; then the app runs it itself.
OPEN_WAIT_DAEMON_S :: 6

@(private = "file")
OPEN_TELNET := [3]string{"/opt/homebrew/bin/telnet", "/usr/local/bin/telnet", "/usr/bin/telnet"}

@(private = "file")
OPEN_RUN_THEN_SHELL :: `"$0"; status=$?; printf '\n[Process completed with exit code %s]\n' "$status"; exec "${SHELL:-/bin/zsh}" -l`

Open_Plan :: struct {
	argv:  []string,
	cwd:   string, // "" = home
	title: string,
}

Open_Err :: enum u8 {
	None,
	Unsupported,
	Too_Long,
	Host,
	User,
	Port,
	Page,
	Not_Found,
	Not_Executable,
	Quarantined,
	Telnet_Missing,
}

Open_File_Facts :: struct {
	regular, executable, quarantined: bool,
}

Open_Facts :: struct { // the machine, replaceable in tests
	file: proc(path: string) -> Open_File_Facts,
}

when ODIN_OS == .Darwin {
	foreign import open_libc "system:System"
	@(default_calling_convention = "c")
	foreign open_libc {
		getxattr :: proc(path, name: cstring, value: rawptr, size: uint, position: u32, options: i32) -> int ---
	}
}

open_file_facts :: proc(path: string) -> (f: Open_File_Facts) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return
	f.regular = fi.type == .Regular
	f.executable = posix.access(cpath, {.X_OK}) == .OK
	when ODIN_OS == .Darwin do f.quarantined = getxattr(cpath, "com.apple.quarantine", nil, 0, 0, 0) >= 0
	return
}

// ── Parsing ──────────────────────────────────────────────────────────────────

@(private = "file")
oh_hex :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

@(private = "file")
oh_decode :: proc(s: string) -> (out: string, ok: bool) {
	b := make([dynamic]u8, 0, len(s), context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] != '%' {
			append(&b, s[i])
			continue
		}
		if i + 2 >= len(s) do return "", false
		hi, lo := oh_hex(s[i + 1]), oh_hex(s[i + 2])
		if hi < 0 || lo < 0 do return "", false
		append(&b, u8(hi << 4 | lo))
		i += 2
	}
	return string(b[:]), true
}

@(private = "file")
oh_chars_ok :: proc(s: string, max_len: int, extra: string) -> bool {
	if len(s) == 0 || len(s) > max_len do return false
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case: if strings.index_byte(extra, s[i]) < 0 do return false
		}
	}
	return true
}

// scheme://[user[;params]][:password]@host[:port][/…]. A password is never passed on.
@(private = "file")
oh_endpoint :: proc(link: string) -> (user, host, port: string, err: Open_Err) {
	i := strings.index(link, "://")
	if i < 0 do return "", "", "", .Host
	auth := link[i + 3:]
	if j := strings.index_any(auth, "/?#"); j >= 0 do auth = auth[:j]
	if at := strings.last_index_byte(auth, '@'); at >= 0 {
		u := auth[:at]
		auth = auth[at + 1:]
		if c := strings.index_byte(u, ':'); c >= 0 do u = u[:c]
		if len(u) > 0 {
			dec, ok := oh_decode(u)
			if !ok do return "", "", "", .User
			if sc := strings.index_byte(dec, ';'); sc >= 0 do dec = dec[:sc] // ;fingerprint=…
			if !oh_chars_ok(dec, 256, "._@\\-") || dec[0] == '-' do return "", "", "", .User
			user = dec
		}
	}
	if strings.has_prefix(auth, "[") {
		e := strings.index_byte(auth, ']')
		if e < 0 do return "", "", "", .Host
		host = auth[1:e]
		auth = auth[e + 1:]
		if len(host) < 2 || len(host) > 45 || strings.index_byte(host, ':') < 0 do return "", "", "", .Host
		for c in transmute([]u8)host do if oh_hex(c) < 0 && c != ':' && c != '.' do return "", "", "", .Host
		if len(auth) > 0 && auth[0] != ':' do return "", "", "", .Host
		if len(auth) > 0 do port = auth[1:]
	} else {
		if c := strings.last_index_byte(auth, ':'); c >= 0 {
			port = auth[c + 1:]
			auth = auth[:c]
		}
		dec, ok := oh_decode(auth)
		if !ok || !oh_chars_ok(dec, 253, "._-") || dec[0] == '-' || dec[0] == '.' do return "", "", "", .Host
		host = dec
	}
	if len(port) > 0 {
		for c in transmute([]u8)port do if c < '0' || c > '9' do return "", "", "", .Port
		n, ok := strconv.parse_int(port, 10)
		if !ok || n < 1 || n > 65535 do return "", "", "", .Port
		port = fmt.tprintf("%d", n)
	}
	return
}

@(private = "file")
oh_argv :: proc(parts: ..string) -> []string {
	out := make([dynamic]string, 0, len(parts), context.temp_allocator)
	for p in parts do if len(p) > 0 do append(&out, p)
	return out[:]
}

// The terminal a link or file asks for. Everything is in the temp allocator.
open_plan :: proc(link: string, facts: Open_Facts) -> (p: Open_Plan, name: string, err: Open_Err) {
	if len(link) > OPEN_LINK_MAX do return {}, "", .Too_Long
	c := strings.index_byte(link, ':')
	if c < 0 do return {}, "", .Unsupported
	rest := link[c + 1:]
	switch strings.to_lower(link[:c], context.temp_allocator) {
	case "ssh":
		user, host, port, e := oh_endpoint(link)
		if e != .None do return {}, "", e
		p.argv = oh_argv(SSH_BIN, len(user) > 0 ? "-l" : "", user, len(port) > 0 ? "-p" : "", port, "--", host)
		p.title = len(user) > 0 ? fmt.tprintf("ssh %s@%s", user, host) : fmt.tprintf("ssh %s", host)
	case "telnet":
		user, host, port, e := oh_endpoint(link)
		if e != .None do return {}, "", e
		bin := ""
		for t in OPEN_TELNET {
			f := facts.file(t)
			if f.regular && f.executable {
				bin = t
				break
			}
		}
		if len(bin) == 0 do return {}, "", .Telnet_Missing
		p.argv = oh_argv(bin, len(user) > 0 ? "-l" : "", user, host, port)
		p.title = fmt.tprintf("telnet %s", host)
	case "x-man-page":
		if j := strings.index_any(rest, "?#"); j >= 0 do rest = rest[:j]
		parts := strings.split(strings.trim(rest, "/"), "/", context.temp_allocator)
		if len(parts) < 1 || len(parts) > 2 do return {}, "", .Page
		section := ""
		page, ok := oh_decode(parts[len(parts) - 1])
		if !ok || !oh_chars_ok(page, 128, "._+:-") || page[0] == '-' || page[0] == '.' do return {}, "", .Page
		if len(parts) == 2 {
			s, sok := oh_decode(parts[0])
			if !sok || !oh_chars_ok(s, 8, "") do return {}, "", .Page
			if !(s[0] >= '0' && s[0] <= '9') && s != "n" && s != "l" do return {}, "", .Page
			section = s
		}
		p.argv = oh_argv("/usr/bin/man", section, page)
		p.title = len(section) > 0 ? fmt.tprintf("man %s %s", section, page) : fmt.tprintf("man %s", page)
	case "file": // the plain path (integration_bridge.m)
		if len(rest) < 2 || rest[0] != '/' do return {}, "", .Unsupported
		s := strings.last_index_byte(rest, '/')
		name = rest[s + 1:]
		low := strings.to_lower(name, context.temp_allocator)
		if !strings.has_suffix(low, ".command") && !strings.has_suffix(low, ".tool") && !strings.has_suffix(low, ".sh") do return {}, name, .Unsupported
		f := facts.file(rest)
		if !f.regular do return {}, name, .Not_Found
		if f.quarantined do return {}, name, .Quarantined
		if !f.executable do return {}, name, .Not_Executable
		p.argv = oh_argv("/bin/sh", "-c", OPEN_RUN_THEN_SHELL, rest)
		p.cwd = s > 0 ? rest[:s] : "/"
		p.title = name
	case:
		return {}, "", .Unsupported
	}
	return
}

// ── Copy ─────────────────────────────────────────────────────────────────────

open_err_text :: proc(loc: Locale, e: Open_Err, name: string) -> (title, body: string) {
	pick :: proc(loc: Locale, en, es, zh, ja, ko: string) -> string {
		switch loc {
		case .EN: return en
		case .ES: return es
		case .ZH: return zh
		case .JA: return ja
		case .KO: return ko
		}
		return en
	}
	title = pick(loc, "Could not open that in diri", "No se pudo abrir en diri", "无法在 diri 中打开", "diri で開けませんでした", "diri에서 열 수 없습니다")
	switch e {
	case .None:
	case .Unsupported:
		body = pick(loc, "diri opens ssh://, telnet:// and man page links, and .command, .tool and .sh files.",
			"diri abre enlaces ssh://, telnet:// y de páginas de manual, y archivos .command, .tool y .sh.",
			"diri 可打开 ssh://、telnet:// 和手册页链接，以及 .command、.tool 和 .sh 文件。",
			"diri は ssh://、telnet://、マニュアルページのリンクと、.command、.tool、.sh ファイルを開けます。",
			"diri는 ssh://, telnet:// 및 매뉴얼 페이지 링크와 .command, .tool, .sh 파일을 열 수 있습니다.")
	case .Too_Long:
		body = pick(loc, "The link is too long.", "El enlace es demasiado largo.", "链接太长。", "リンクが長すぎます。", "링크가 너무 깁니다.")
	case .Host:
		body = pick(loc, "The link's host name is not valid.", "El nombre de host del enlace no es válido.", "链接中的主机名无效。", "リンクのホスト名が無効です。", "링크의 호스트 이름이 올바르지 않습니다.")
	case .User:
		body = pick(loc, "The link's user name is not valid.", "El nombre de usuario del enlace no es válido.", "链接中的用户名无效。", "リンクのユーザー名が無効です。", "링크의 사용자 이름이 올바르지 않습니다.")
	case .Port:
		body = pick(loc, "The link's port is not valid.", "El puerto del enlace no es válido.", "链接中的端口无效。", "リンクのポートが無効です。", "링크의 포트가 올바르지 않습니다.")
	case .Page:
		body = pick(loc, "The link does not name a valid manual page.", "El enlace no indica una página de manual válida.", "链接未指向有效的手册页。", "有効なマニュアルページを指していないリンクです。", "올바른 매뉴얼 페이지를 가리키는 링크가 아닙니다.")
	case .Not_Found:
		body = fmt.tprintf(pick(loc, "%s does not exist.", "%s no existe.", "%s 不存在。", "%s が見つかりません。", "%s 파일이 존재하지 않습니다."), name)
	case .Not_Executable:
		body = fmt.tprintf(pick(loc, "%s is not executable. Make it executable with chmod +x, then open it again.",
			"%s no es ejecutable. Hazlo ejecutable con chmod +x y vuelve a abrirlo.",
			"%s 不可执行。请用 chmod +x 将其设为可执行后再打开。",
			"%s は実行可能ではありません。chmod +x で実行権限を付与してから、もう一度開いてください。",
			"%s 파일에 실행 권한이 없습니다. chmod +x로 실행 가능하게 만든 뒤 다시 열어주세요."), name)
	case .Quarantined:
		body = fmt.tprintf(pick(loc, "%s was downloaded from the internet, so diri will not run it. Check it, then run it from a terminal.",
			"%s se descargó de internet, así que diri no lo ejecutará. Revísalo y ejecútalo desde un terminal.",
			"%s 是从互联网下载的，diri 不会运行它。请先检查，再从终端运行。",
			"%s はインターネットからダウンロードされたため、diri では実行しません。内容を確認してからターミナルで実行してください。",
			"%s 파일은 인터넷에서 다운로드되었으므로 diri에서 실행하지 않습니다. 내용을 확인한 뒤 터미널에서 실행하세요."), name)
	case .Telnet_Missing:
		body = pick(loc, "telnet is not installed. Install it with Homebrew: brew install telnet.",
			"telnet no está instalado. Instálalo con Homebrew: brew install telnet.",
			"未安装 telnet。请用 Homebrew 安装：brew install telnet。",
			"telnet がインストールされていません。Homebrew でインストールしてください：brew install telnet",
			"telnet이 설치되어 있지 않습니다. Homebrew로 설치하세요: brew install telnet")
	}
	return
}

// ── Opening ──────────────────────────────────────────────────────────────────

g_open_argv: []string // what the terminal being created runs instead of a login shell (main thread)

// Called on each new Term_Session before it starts (main.odin, dterm_client.odin).
open_argv_attach :: proc(ts: ^Term_Session) {
	if ts == nil || len(g_open_argv) == 0 do return
	term_set_open_argv(ts, g_open_argv)
}

term_set_open_argv :: proc(ts: ^Term_Session, argv: []string) {
	term_clear_open_argv(ts)
	ts.open_argv = make([]string, len(argv))
	for a, i in argv do ts.open_argv[i] = strings.clone(a)
}

term_clear_open_argv :: proc(ts: ^Term_Session) {
	for a in ts.open_argv do delete(a)
	delete(ts.open_argv)
	ts.open_argv = nil
}

// `,"argv":[…]` for the daemon's term_attach line.
open_argv_write_json :: proc(sb: ^strings.Builder, argv: []string) {
	strings.write_string(sb, `,"argv":[`)
	for a, i in argv {
		if i > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, a)
	}
	strings.write_byte(sb, ']')
}

open_terminal :: proc(app: ^App_State, p: Open_Plan) -> int {
	g_open_argv = p.argv
	defer g_open_argv = nil
	g_open_cwd = len(p.cwd) > 0 ? p.cwd : os.get_env("HOME", context.temp_allocator)
	defer g_open_cwd = ""
	idx := create_terminal_session(app, -1, .Shell) // no project: the link says nothing about one
	if idx < 0 do return -1
	a := &app.agents[idx]
	a.title_len = copy(a.title_buf[:], p.title)
	return idx
}

g_open_cwd: string // where that terminal starts

// Per frame: one queue check in the platform layer.
open_handler_tick :: proc(app: ^App_State) {
	if app.onboarding.active do return // opens behind the welcome otherwise
	if len(g_dterm_sock) > 0 && !daemon_client_connected(&app.client) && app.elapsed_sec < OPEN_WAIT_DAEMON_S do return
	buf: [OPEN_LINK_MAX + 1]u8
	for _ in 0 ..< 16 {
		n := diri_os_take_open(raw_data(buf[:]), i32(len(buf)))
		if n == 0 do return
		p: Open_Plan
		name: string
		err := Open_Err.Too_Long
		if n > 0 do p, name, err = open_plan(string(buf[:n]), Open_Facts{open_file_facts})
		if err == .None && open_terminal(app, p) >= 0 do continue
		if err == .None do continue // no free terminal slot; create_terminal_session changed nothing
		title, body := open_err_text(app.locale, err, name)
		diri_os_show_notice(strings.clone_to_cstring(title, context.temp_allocator), strings.clone_to_cstring(body, context.temp_allocator))
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_open_links_become_argv_and_hostile_ones_are_refused :: proc(t: ^testing.T) {
	facts := Open_Facts{proc(path: string) -> Open_File_Facts {
		switch path {
		case "/usr/local/bin/telnet", "/t/Run Me.command", "/t/a;rm -rf.sh": return {true, true, false}
		case "/t/plain.sh":  return {true, false, false}
		case "/t/web.tool":  return {true, true, true}
		case "/t/dir.sh":    return {false, true, false}
		}
		return {}
	}}
	ok := [][2]string{
		{"ssh://forge", "/usr/bin/ssh|--|forge"},
		{"ssh://me@forge.example:2222/", "/usr/bin/ssh|-l|me|-p|2222|--|forge.example"},
		{"SSH://me;fingerprint=x:secret@forge", "/usr/bin/ssh|-l|me|--|forge"},
		{"ssh://root@[::1]:22", "/usr/bin/ssh|-l|root|-p|22|--|::1"},
		{"telnet://h:23", "/usr/local/bin/telnet|h|23"},
		{"x-man-page://3/printf", "/usr/bin/man|3|printf"},
		{"x-man-page:///ls/", "/usr/bin/man|ls"},
	}
	for c in ok {
		p, _, err := open_plan(c[0], facts)
		testing.expect_value(t, err, Open_Err.None)
		want := c[1]
		if strings.has_prefix(want, "/usr/bin/ssh|") do want = strings.concatenate({SSH_BIN, want[len("/usr/bin/ssh"):]}, context.temp_allocator)
		testing.expect_value(t, strings.join(p.argv, "|", context.temp_allocator), want)
	}
	p, _, err := open_plan("file:/t/a;rm -rf.sh", facts)
	testing.expect_value(t, err, Open_Err.None)
	testing.expect_value(t, len(p.argv), 4)
	if len(p.argv) == 4 {
		testing.expect(t, !strings.contains(p.argv[2], "rm -rf"), "the path never becomes shell text")
		testing.expect_value(t, p.argv[3], "/t/a;rm -rf.sh")
	}
	testing.expect_value(t, p.cwd, "/t")

	Bad :: struct {link: string, err: Open_Err}
	for b in ([]Bad{
		{"ssh://-oProxyCommand=touch%20x", .Host},
		{"ssh://%2DoProxyCommand", .Host},
		{"ssh://a%20b", .Host},
		{"ssh://a%zz", .Host},
		{"ssh://", .Host},
		{"ssh:forge", .Host},
		{"ssh://h%h", .Host},
		{"ssh://[fe80::1%25en0]", .Host},
		{"ssh://-lroot@h", .User},
		{"ssh://a$(x)@h", .User},
		{"ssh://h:0", .Port},
		{"ssh://h:99999", .Port},
		{"ssh://h:2x", .Port},
		{"x-man-page://-P/ls", .Page},
		{"x-man-page://a/b/c", .Page},
		{"x-man-page://-Pevil", .Page},
		{"https://example.com", .Unsupported},
		{"file:/t/readme.txt", .Unsupported},
		{"file:/t/gone.sh", .Not_Found},
		{"file:/t/dir.sh", .Not_Found},
		{"file:/t/plain.sh", .Not_Executable},
		{"file:/t/web.tool", .Quarantined},
	}) {
		_, _, e := open_plan(b.link, facts)
		testing.expectf(t, e == b.err, "%s: %v, want %v", b.link, e, b.err)
	}
	_, _, e := open_plan(strings.concatenate({"ssh://", strings.repeat("a", 5000, context.temp_allocator)}, context.temp_allocator), facts)
	testing.expect_value(t, e, Open_Err.Too_Long)
}

@(test)
test_open_errors_have_text_in_every_language :: proc(t: ^testing.T) {
	for loc in Locale do for e in Open_Err {
		if e == .None do continue
		title, body := open_err_text(loc, e, "x.sh")
		testing.expect(t, len(title) > 0 && len(body) > 0 && !strings.contains(body, "%!"))
	}
}

// The argv is for the first start only: a restart or restore must not run the link again.
@(test)
test_open_argv_runs_once :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24, true)
	ts.headless = true
	defer term_session_destroy(ts)
	mark := fmt.tprintf("/tmp/diri-open-%d", posix.getpid())
	defer os.remove(mark)
	term_set_open_argv(ts, []string{"/bin/sh", "-c", `printf %s "$1" >> "$0"`, mark, "a;b $(c)"})
	testing.expect(t, term_session_spawn(ts, .Shell, "/tmp"))
	testing.expect_value(t, len(ts.open_argv), 0)
	code: i32
	for _ in 0 ..< 500 {
		if diri_proc_wait_nonblock(ts.pid, &code) != 0 do break
		diri_sleep_ms(10)
	}
	ts.pid = -1
	got, _ := os.read_entire_file_from_path(mark, context.temp_allocator)
	testing.expect_value(t, string(got), "a;b $(c)")
}
