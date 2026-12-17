package diri

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
dgt_show :: proc(cwd, branch: string) {
	h := runtime.heap_allocator()
	diff_git_status_free(&g_dga.status)
	ws_set(g_dga.cwd[:], &g_dga.cwd_len, cwd)
	g_dga.status = Diff_Git_Status{loaded = true, is_repo = true, branch = strings.clone(branch, h)}
}

// The action the footer started in `cwd` ends now.
@(private = "file")
dgt_finish :: proc(op: Diff_Git_Op, cwd: string, err: string = "", pr_url: string = "") {
	h := runtime.heap_allocator()
	g_dga.busy_op = op
	g_dga_job = {}
	g_dga_job.op, g_dga_job.ok, g_dga_job.pr_num = op, len(err) == 0, len(pr_url) > 0 ? 7 : 0
	g_dga_job.cwd, g_dga_job.err, g_dga_job.pr_url = strings.clone(cwd, h), strings.clone(err, h), strings.clone(pr_url, h)
	dga_action_done(nil)
}

@(private = "file")
dgt_reset :: proc() {
	diff_git_status_free(&g_dga.status)
	diff_git_cancel_input()
	g_dga.cwd_len, g_dga.err_len, g_dga.busy_op = 0, 0, .None
}

// A push or a pull request that ends after the pane moved to another repo says nothing about that repo.
@(test)
test_git_footer_action_stays_with_its_repo :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dgt_reset()
	defer dgt_reset()

	dgt_show("/w/shop", "fix/cart")
	diff_git_open_input(.Commit)
	_ = field_append_text(&g_dga.input, "Round totals to cents", false)

	dgt_finish(.Open_PR, "/w/docs", pr_url = "https://github.com/acme/docs/pull/7")
	testing.expect_value(t, string(g_dga.cwd[:g_dga.cwd_len]), "/w/shop")
	testing.expect_value(t, g_dga.mode, Diff_Git_Input_Mode.Commit)
	testing.expect_value(t, field_str(&g_dga.input), "Round totals to cents")
	testing.expect(t, !g_dga.status.has_open_pr, "docs' pull request is not shop's")
	testing.expect_value(t, g_dga.status.branch, "fix/cart")

	dgt_finish(.Push, "/w/docs", err = "rejected: fetch first")
	testing.expect_value(t, g_dga.mode, Diff_Git_Input_Mode.Commit)
	testing.expect_value(t, diff_git_bar_height(""), DIFF_GIT_BAR_H)
}

// A hook that refuses the commit is shown over the message it refused, and the next try clears it.
@(test)
test_git_footer_failed_commit_keeps_message_and_says_why :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	dgt_reset()
	defer dgt_reset()

	dgt_show("/w/shop", "fix/cart")
	diff_git_open_input(.Commit)
	_ = field_append_text(&g_dga.input, "Round totals to cents", false)
	dgt_finish(.Commit, "/w/shop", err = "lint: 2 errors in cart.ts")
	testing.expect_value(t, field_str(&g_dga.input), "Round totals to cents")

	H :: f32(120)
	testing.expect(t, diff_git_bar_height("") > DIFF_GIT_BAR_H, "room for the reason over the form")
	quads := make([]Quad, 4096)
	defer delete(quads)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads)), clip = Rect{0, 0, 600, H}}
	th := theme_build(.Neutral, false, false)
	ime: [4]f32
	_ = diff_git_draw_bar(&dl, &th, &g_app, Rect{0, 0, 600, diff_git_bar_height("")}, "", -1, -1, true, false, &ime)
	testing.expect(t, g_dga.err_close_r.w > 0, "the reason is drawn")
	testing.expect(t, g_dga.submit_r.w > 0 && g_dga.submit_r.y >= g_dga.err_close_r.y + g_dga.err_close_r.h, "over the form, not on it")

	// ✕ takes the reason away and leaves the message.
	x := g_dga.err_close_r
	_ = diff_git_mouse_down("/w/shop", "", x.x + x.w / 2, x.y + x.h / 2)
	testing.expect_value(t, diff_git_bar_height(""), DIFF_GIT_BAR_H)
	testing.expect_value(t, field_str(&g_dga.input), "Round totals to cents")
}
