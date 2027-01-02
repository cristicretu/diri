package diri

// Claude Code's /ultrareview: agents in the cloud review a branch or a pull request. Claude shows what
// it costs and asks before it starts, but only when it runs in a terminal (`claude ultrareview`
// starts, and bills, at once). So Diri opens a terminal in the session's folder, types the command
// and leaves the answer to the person.

import "core:fmt"
import "core:strings"

ULTRAREVIEW_NAME :: "ultrareview"
ULTRAREVIEW_DESC :: "Have Claude review this branch or a pull request in the cloud"

// `s` as one word for the shell a new tab runs.
shell_quoted :: proc(s: string, shell := SIGNIN_SHELL) -> string {
	if shell == .Posix {
		q, _ := strings.replace_all(s, "'", `'\''`, context.temp_allocator)
		return strings.concatenate({"'", q, "'"}, context.temp_allocator)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '\'')
	for r in s {
		switch r {
		case '\'', '\u2018', '\u2019', '\u201a', '\u201b': strings.write_rune(&b, r) // each of these ends a quoted string unless doubled
		}
		strings.write_rune(&b, r)
	}
	strings.write_byte(&b, '\'')
	return strings.to_string(b)
}

// The line typed into the tab. `bin`: the Claude Code chosen in Settings, "" = the shell's own.
// `login`: the folder of the account in use, "" = Claude Code's own login.
ultrareview_line :: proc(target, bin, login: string, shell := SIGNIN_SHELL) -> string {
	// It is typed, so a line break or an escape in it would act as a key.
	clean := strings.builder_make(context.temp_allocator)
	for r in target do strings.write_rune(&clean, r < ' ' || (r >= 0x7f && r < 0xa0) ? ' ' : r)
	what := strings.trim_space(strings.to_string(clean))
	prompt := len(what) > 0 ? strings.concatenate({"/", ULTRAREVIEW_NAME, " ", what}, context.temp_allocator) : "/" + ULTRAREVIEW_NAME

	b := strings.builder_make(context.temp_allocator)
	if len(login) > 0 {
		if shell == .PowerShell do fmt.sbprintf(&b, "$env:CLAUDE_SECURESTORAGE_CONFIG_DIR = %s; ", shell_quoted(login, shell))
		else do fmt.sbprintf(&b, "env CLAUDE_SECURESTORAGE_CONFIG_DIR=%s ", shell_quoted(login, shell))
	}
	if len(bin) > 0 {
		if shell == .PowerShell do strings.write_string(&b, "& ")
		strings.write_string(&b, shell_quoted(bin, shell))
	} else {
		strings.write_string(&b, "claude")
	}
	strings.write_byte(&b, ' ')
	strings.write_string(&b, shell_quoted(prompt, shell))
	return strings.to_string(b)
}

// What the Changes pane's button reviews: the open pull request when it already has everything that is
// here, else the branch as it is in the folder.
ultrareview_target :: proc(s: Diff_Git_Status) -> string {
	if s.has_open_pr && s.pr_number > 0 && s.dirty_count == 0 && s.ahead_upstream == 0 do return fmt.tprintf("%d", s.pr_number)
	return ""
}

// `/ultrareview [what]` typed as a message.
ultrareview_parse :: proc(prompt: string) -> (target: string, ok: bool) {
	t := strings.trim_space(prompt)
	NAME :: "/" + ULTRAREVIEW_NAME
	if !strings.has_prefix(t, NAME) do return "", false
	rest := t[len(NAME):]
	if len(rest) > 0 && rest[0] > ' ' do return "", false
	return strings.trim_space(rest), true
}

g_ultrareview_test: string // tests only: "<folder>|<line>" of the last tab they would have opened

// `th`: the chat it is for, nil = a new one.
ultrareview_open :: proc(app: ^App_State, cwd, target: string, th: ^Store_Thread) -> bool {
	if len(cwd) == 0 do return false // a tab without a folder has nothing to review
	login := ""
	if a := chat_account_of(app, .Claude, th).use; a != nil && !a.builtin do login = accounts_slot_dir(&g_accounts_view.store, a)
	bin := agent_defaults_binary_path(.Claude)
	if len(bin) > 0 do bin = agent_defaults_expand_path(bin)
	line := ultrareview_line(target, bin, login)
	when ODIN_TEST { // never a real shell, and never the real claude
		delete(g_ultrareview_test)
		g_ultrareview_test = strings.concatenate({cwd, "|", line})
		return true
	}
	idx := create_terminal_session(app, -2, .Shell, strings.clone(cwd, context.temp_allocator))
	if idx < 0 do return false
	ts := ensure_terminal_spawned(app, idx)
	if ts == nil do return false
	term_write_str(ts, strings.concatenate({line, "\r"}, context.temp_allocator))
	return true
}

// The composer's `/ultrareview`, chosen from the menu or sent. Other agents' chats, and chats on a host,
// keep the text as an ordinary message.
ultrareview_run_here :: proc(app: ^App_State, target: string) -> bool {
	agent, cwd, ok := slash_composer_source(app)
	if !ok || agent != "claude" || len(cwd) == 0 do return false
	cwd = strings.clone(cwd, context.temp_allocator)
	target := strings.clone(target, context.temp_allocator) // may be in the box, cleared below
	if !ultrareview_open(app, cwd, target, app_active_store_thread(app)) do return false
	field_clear(&app.composer_field)
	mention_popup_close(&app.mention_popup)
	return true
}

ultrareview_intercept_submit :: proc(app: ^App_State, prompt: string) -> bool {
	target := ultrareview_parse(prompt) or_return
	return ultrareview_run_here(app, target)
}
