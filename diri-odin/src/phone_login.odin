package diri

import "core:fmt"
import "core:strings"
import "core:sync"

// Signing in to a command-line tool from the phone.
//
// `claude auth login`, `gh auth login --web` and others open a web page through $BROWSER, which in
// a Diri terminal is Diri (term_browser.odin). The person who typed the command is who the page is
// for: when they typed it on a phone that still shows the terminal, the page goes to the phone.
//
//   GET /api/session/<id>/stream?pages=1   adds  event: open  {"id":<number>,"url":"https://…"}
//                                          (an app that doesn't ask for them doesn't open them)
//   GET /api/session/<id>/login/<port>   with "Upgrade: diri-preview", as in phone_preview.odin
//
// Many tools then wait on localhost for the browser to come back with the answer. The phone listens
// on the same port of its own localhost and carries that one request here. Nobody else may ask that
// port for anything: some tools (gcloud) take exactly one request and stop. So the look for dev
// servers (phone_preview.odin) passes over the ports a sign-in link names.

PHONE_LOGIN_TYPED_MS :: i64(5 * 60_000) // a sign-in may ask a few things before it opens a page
PHONE_LOGIN_KEEP_MS  :: i64(60_000)     // for a stream that dropped as the page was sent
PHONE_LOGIN_WAIT_MS  :: i64(10 * 60_000) // how long a port named by a sign-in link is left alone

@(private = "file")
Typed :: struct {
	id: string, // heap
	at: i64,
}

@(private = "file")
Page :: struct {
	id, url: string, // heap
	seq:     i64,
}

@(private = "file")
Wait :: struct {
	port: int,
	at:   i64,
}

@(private = "file")
g_login: struct {
	mu:    sync.Mutex,
	waits: [dynamic]Wait,
	typed: [dynamic]Typed,
	pages: [dynamic]Page,
}

@(private = "file")
prune_locked :: proc(now: i64) {
	for i := len(g_login.typed) - 1; i >= 0; i -= 1 do if now - g_login.typed[i].at > PHONE_LOGIN_TYPED_MS {
		delete(g_login.typed[i].id)
		unordered_remove(&g_login.typed, i)
	}
	for i := len(g_login.pages) - 1; i >= 0; i -= 1 do if now - g_login.pages[i].seq > PHONE_LOGIN_KEEP_MS {
		delete(g_login.pages[i].id)
		delete(g_login.pages[i].url)
		unordered_remove(&g_login.pages, i)
	}
}

// Remembers the localhost ports that sign-in links in `text` send the browser back to: a query
// value like redirect_uri=http%3A%2F%2Flocalhost%3A8085%2F, encoded or not, in a link to a site.
phone_login_note :: proc(text: string, now := i64(-1)) {
	at := now < 0 ? dterm_now_ms() : now
	for host in ([2]string{"localhost", "127.0.0.1"}) {
		s := text
		for {
			i := strings.index(s, host)
			if i < 0 do break
			before, after := s[:i], s[i + len(host):]
			s = after
			if len(before) >= 13 && strings.equal_fold(before[len(before) - 13:], "http%3A%2F%2F") do before = before[:len(before) - 13]
			else if strings.has_suffix(before, "http://") do before = before[:len(before) - 7]
			else do continue
			if !strings.has_suffix(before, "=") do continue
			k := len(before) - 1
			for k > 0 && (before[k - 1] == '_' || before[k - 1] == '-' || before[k - 1] >= '0' && before[k - 1] <= '9' || before[k - 1] | 0x20 >= 'a' && before[k - 1] | 0x20 <= 'z') do k -= 1
			if k == 0 || before[k - 1] != '?' && before[k - 1] != '&' do continue // API=http://localhost:3000 is a setting
			if !in_link_to_a_site(before[:k]) do continue // a dev server's log: GET /signin?callbackUrl=…
			if strings.has_prefix(after, ":") do after = after[1:]
			else if len(after) >= 3 && strings.equal_fold(after[:3], "%3A") do after = after[3:]
			else do continue
			port, n := 0, 0
			for n < len(after) && n < 6 && after[n] >= '0' && after[n] <= '9' {
				port = port * 10 + int(after[n] - '0')
				n += 1
			}
			if port <= 0 || port > 65535 do continue
			sync.mutex_guard(&g_login.mu)
			known := false
			for &w in g_login.waits do if w.port == port do w.at, known = at, true
			if !known {
				if len(g_login.waits) >= 32 do ordered_remove(&g_login.waits, 0)
				append(&g_login.waits, Wait{port, at})
			}
		}
	}
}

// Whether the word `text` ends in is a web link to another computer.
@(private = "file")
in_link_to_a_site :: proc(text: string) -> bool {
	word := text[strings.last_index_any(text, " \t\r\n\"'<`") + 1:]
	at := strings.index(word, "https://")
	if i := strings.index(word, "http://"); i >= 0 && (at < 0 || i < at) do at = i
	if at < 0 do return false
	host := word[at:]
	host = host[strings.index(host, "://") + 3:]
	for own in ([4]string{"localhost", "127.0.0.1", "0.0.0.0", "[::1]"}) do if strings.has_prefix(host, own) do return false
	return len(host) > 0
}

// Whether a sign-in waits on this port.
phone_login_waits :: proc(port: int, now := i64(-1)) -> bool {
	at := now < 0 ? dterm_now_ms() : now
	sync.mutex_guard(&g_login.mu)
	for w in g_login.waits do if w.port == port && at - w.at <= PHONE_LOGIN_WAIT_MS do return true
	return false
}

// A phone typed into this terminal.
phone_login_typed :: proc(id: string, now := i64(-1)) {
	at := now < 0 ? dterm_now_ms() : now
	sync.mutex_guard(&g_login.mu)
	prune_locked(at)
	for &t in g_login.typed do if t.id == id {
		t.at = at
		return
	}
	append(&g_login.typed, Typed{strings.clone(id), at})
}

// Someone typed into it at this computer: the next page is theirs.
phone_login_typed_here :: proc(id: string) {
	sync.mutex_guard(&g_login.mu)
	for t, i in g_login.typed do if t.id == id {
		delete(t.id)
		unordered_remove(&g_login.typed, i)
		return
	}
}

// Hands a page to the phone that shows terminal `id`, when the last to type there, within a few
// minutes, was a phone. False: it opens on this computer, as before. `url` is already checked.
phone_login_offer :: proc(id, url: string, now := i64(-1)) -> bool {
	if len(id) == 0 || !phone_takes_pages(id) do return false
	at := now < 0 ? dterm_now_ms() : now
	{
		sync.mutex_guard(&g_login.mu)
		prune_locked(at)
		typed := false
		for t in g_login.typed do if t.id == id do typed = true
		if !typed do return false
		seq := at // later than every page before it, also after a restart
		for p in g_login.pages do seq = max(seq, p.seq + 1)
		append(&g_login.pages, Page{strings.clone(id), strings.clone(url), seq})
	}
	phone_notify(.Term, id)
	return true
}

// The pages of `id` this stream has not sent, as events. A stream that starts within a minute of
// one sends it again; the phone knows it by its number.
phone_login_frames :: proc(sb: ^strings.Builder, id: string, sent: ^i64, now := i64(-1)) {
	at := now < 0 ? dterm_now_ms() : now
	sync.mutex_guard(&g_login.mu)
	prune_locked(at)
	top := sent^
	for p in g_login.pages do if p.id == id && p.seq > sent^ {
		data := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&data, `{{"id":%d,"url":`, p.seq)
		phone_json_str(&data, p.url)
		strings.write_byte(&data, '}')
		phone_sse_frame(sb, "open", strings.to_string(data))
		top = max(top, p.seq)
	}
	sent^ = top
}

phone_login_forget_all :: proc() {
	sync.mutex_guard(&g_login.mu)
	for t in g_login.typed do delete(t.id)
	for p in g_login.pages {
		delete(p.id)
		delete(p.url)
	}
	delete(g_login.typed)
	delete(g_login.pages)
	delete(g_login.waits)
	g_login.typed, g_login.pages, g_login.waits = nil, nil, nil
}
