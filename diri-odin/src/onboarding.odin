package diri

// First-run state kept on App_State. The welcome itself (intro, chapters, imports) lives in
// welcome*.odin; `active` says it is covering the window. `disc` is the agent and project
// discovery the launcher also reads.

Onboarding_State :: struct {
	active: bool,
	disc:   Discovery_Result,
}

// Crisp minimal checkbox (5pt rounded square + vector checkmark).
draw_ff_checkbox :: proc(dl: ^Draw_List, r: Rect, checked: bool, th: ^Theme) {
	if checked {
		draw_rect(dl, r, th.primary_bg, 5.0)
		draw_check_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, th.primary_fg)
	} else {
		draw_rect(dl, r, Color{0, 0, 0, 0}, 5.0, th.border_strong, 1.2)
	}
}

// A true first run: nothing saved yet. People who already have projects or sessions never see
// the welcome on their own; Help › Welcome to Diri opens it for anyone.
onboarding_is_fresh :: proc(st: ^Store_State) -> bool {
	return !st.prefs.onboarding_completed && len(st.groups) == 0 && len(st.threads) == 0
}
