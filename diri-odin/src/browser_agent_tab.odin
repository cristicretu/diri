package diri

import "core:fmt"
import "core:hash"
import "core:strings"

// ── The tab an agent shows its pages in ──────────────────────────────────────
//
// An agent that shows one page after another (diri_open_browser) uses one browser tab: the next page
// takes the last one's place, and Back still has it. The same address loads again. A page that has to
// stay open beside the others gets a tab by name. A tab the person took somewhere else is theirs, and one
// being marked up is left alone: the page gets a new tab then. Pages that open by themselves
// (browser_written.odin) go by the same rule.

g_agent_tab_rev: u64 // a tab shows another page, or changed hands: the layout is saved again (layout_store.odin)

agent_tab_chat :: proc(bt: ^Browser_Tab_State) -> string {return string(bt.chat_buf[:bt.chat_len])}
agent_tab_name :: proc(bt: ^Browser_Tab_State) -> string {return string(bt.name_buf[:bt.name_len])}

@(private = "file")
agent_tab_page :: proc(url: string) -> string {
	i := strings.index_byte(url, '#')
	return i < 0 ? url : url[:i]
}

agent_tab_mark :: proc(bt: ^Browser_Tab_State, chat: string, name := "") {
	if bt == nil || len(chat) > len(bt.chat_buf) do return
	bt.chat_len = copy(bt.chat_buf[:], chat)
	bt.name_len = copy(bt.name_buf[:], agent_tab_key(name))
}

// A name as the tab keeps it. One too long for that goes by its hash: cut short, two could be the same.
@(private = "file")
agent_tab_key :: proc(name: string) -> string {
	if len(name) <= len(Browser_Tab_State{}.name_buf) do return name
	return fmt.tprintf("#%016x", hash.fnv64a(transmute([]u8)name))
}

// The person took the tab somewhere else: theirs from now on.
agent_tab_release :: proc(bt: ^Browser_Tab_State) {
	if bt == nil || bt.chat_len == 0 do return
	bt.chat_len, bt.name_len = 0, 0
	g_agent_tab_rev += 1
}

// `from_disk`: only a tab that shows a page from disk. A page that opens by itself doesn't take the
// place of a running app.
agent_tab_find :: proc(app: ^App_State, chat, name, url: string, from_disk := false) -> int {
	if len(chat) == 0 do return -1
	want := agent_tab_key(name)
	found := -1
	for i in 0 ..< app.agent_count {
		bt := app_browser_for_agent(app, i)
		if bt == nil || agent_tab_chat(bt) != chat || annot_is_on(bt) || bt.editing_url do continue
		if from_disk && len(written_url_path(browser_tab_url(bt))) == 0 do continue
		if len(want) == 0 && browser_tab_url(bt) == url do return i // open already, under any name
		if found < 0 && agent_tab_name(bt) == want do found = i
	}
	return found
}

// Shows `url` in the tab `chat` already has. False when it has none to use. What is on screen and who
// is being typed to stay as they are; a tab that is in no split comes back beside its chat.
agent_tab_reuse :: proc(app: ^App_State, chat, name, raw_url, title: string, side: Split_Drop_Side) -> bool {
	nbuf: [BROWSER_URL_MAX]u8
	url := normalize_browser_url(raw_url, nbuf[:])
	if len(url) == 0 do return false
	anchor := find_agent_idx_by_id(app, chat)
	idx := agent_tab_find(app, chat, name, url)
	if anchor < 0 || idx < 0 do return false
	bt := app_browser_for_agent(app, idx)
	// WebKit only scrolls when just the #part differs: the page on disk may be newer than the one shown.
	same_page := agent_tab_page(browser_tab_url(bt)) == agent_tab_page(url)
	if browser_tab_url(bt) != url do browser_tab_go(bt, url)
	if same_page do browser_reload(bt)
	g_agent_tab_rev += 1
	a := &app.agents[idx]
	if len(title) > 0 && !a.named do ws_set(a.title_buf[:], &a.title_len, title)
	agent_tab_seen(app, idx, chat)

	if is_agent_visible(app, idx) do return true
	if side == .None {
		if is_agent_visible(app, anchor) do select_agent(app, idx)
	} else if si, _ := find_split_for_agent(app, idx); si < 0 {
		_ = agent_pane_put(app, idx, anchor, side)
	}
	return true
}

// A new tab, opened because `chat` had none to use.
agent_tab_opened :: proc(app: ^App_State, idx: int, chat, name: string) {
	if find_agent_idx_by_id(app, chat) < 0 do return
	agent_tab_mark(app_browser_for_agent(app, idx), chat, name)
	agent_tab_seen(app, idx, chat)
}

// A page from disk counts as opened for the chat, so the same page doesn't open by itself as well
// when the agent writes it, or come back once its tab is closed (browser_written.odin).
@(private = "file")
agent_tab_seen :: proc(app: ^App_State, idx: int, chat: string) {
	path := written_url_path(browser_tab_url(app_browser_for_agent(app, idx)))
	if len(path) > 0 do written_remember(chat, path, agent_id(&app.agents[idx]))
}
