package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Stable widget IDs for Focus_Scope, Overlay_Stack, and deterministic hit-testing.
ID_COMPOSER_INPUT       :: Widget_Id(100)
ID_CMD_TRIG             :: Widget_Id(103)
ID_CMD_MENU             :: Widget_Id(104)
ID_CMD_INPUT            :: Widget_Id(105)
ID_MODE_TRIG            :: Widget_Id(106)
ID_MODE_MENU            :: Widget_Id(107)
ID_SEND_BTN             :: Widget_Id(108)
ID_SETTINGS_TRIG        :: Widget_Id(109)
ID_SETTINGS_DIALOG      :: Widget_Id(110)
ID_SETTINGS_CLOSE       :: Widget_Id(111)
ID_SETTINGS_SELECT_MENU :: Widget_Id(112)
ID_CONTEXT_MENU         :: Widget_Id(114)
ID_PROJECT_PICKER_MENU  :: Widget_Id(115)
ID_MORE_LAUNCHERS_MENU  :: Widget_Id(116)
ID_PROJECT_TARGET_MENU  :: Widget_Id(117)
ID_USAGE_POPOVER        :: Widget_Id(118)
ID_CHECKOUT_MENU        :: Widget_Id(119)
ID_WORKSPACE_POPOVER    :: Widget_Id(120)
ID_RECORDING_MODAL      :: Widget_Id(121)
ID_CUA_ONBOARDING_MODAL :: Widget_Id(122)
ID_BROWSER_VIEWPORT_MENU :: Widget_Id(123)
ID_PHONE_DEVICE_MENU     :: Widget_Id(125)
ID_MEM_POPOVER           :: Widget_Id(127) // memory_pressure.odin
ID_BROWSER_SERVERS_MENU  :: Widget_Id(128) // browser_servers.odin

Sidebar_Side :: enum {
	Left,
	Right,
}

SETTINGS_SELECT_MAX :: 20

Settings_Select_Kind :: enum {
	None,
	Sidebar_Side,
	Language,
	Theme,
	Skin,
	Palette,
	Surface_Tint,
	Density,
	Working_Mark, // mark_patterns.odin
	Alerts,
	Sounds,
	Auto_Speak,
	Share_Usage,
	New_Session, // ⌘N opens a chat or a terminal
	Preferred_Editor, // workspace_panel.odin
	New_Chat_Perm, // permission mode new chats start in (approvals_ui.odin)
	Open_At_Login, // login_items.odin
	Confirm_Close, // sidebar_close.odin
	Auto_Resume_Turns, // turn_resume.odin
	Screensaver, // screensaver.odin
	Christmas, // christmas.odin
	Surprises, // surprise.odin
	Terminal_Font, // term_font_picker.odin
	Code_Font, // term_font_picker.odin (Font_Style.Mono)
	Chat_Text_Size, // term_font.odin
	Feature_Tips, // feature_tips.odin
	Privacy_Mode, // privacy_mode.odin
	Keep_Awake, // keep_awake.odin
	T3_Chats, // t3_import.odin
}

Message :: struct {
	from_user: bool,
	text_buf:  [256]u8,
	text_len:  int,
	i18n_key:  Str_Id,
	has_key:   bool,
}

MAX_MESSAGES    :: 24
MAX_AGENTS      :: 1024
MAX_GROUPS      :: 256
MAX_UNDO_CLOSED :: 16

Closed_Local_Entry :: struct {
	orig_idx: int,
	agent:    Agent_Thread,
	batch:    u32, // sidebar_select.odin: closes of one bulk action share a batch (one undo)
	split:      Split_Tab, // the split it was in (splits.odin, split_undo_restore)
	split_wait: bool,      // reopened, not yet listed by the daemon
	tick:       u32,       // splits.odin, undo_tick_next
	shelf:      bool,           // a chat put in Closed (sidebar_close.odin): its row is still there
	view:       Ui_Thread_View, // and how it was listed before
}

Sidebar_Group :: struct {
	long_path: string, // owned when the display buffer cannot hold the project path
	name_buf:  [96]u8,
	name_len:  int,
	path_buf:  [256]u8,
	path_len:  int,
	i18n_key:  Str_Id,
	has_key:   bool,
	collapsed: bool,   // Click project header to collapse / expand its sessions!
	y_off_sp:  Spring, // Smooth Dia-style displacement spring when projects reorder!
}

sidebar_group_path :: proc(g: ^Sidebar_Group) -> string {
	if g.long_path != "" do return g.long_path
	return string(g.path_buf[:g.path_len])
}

sidebar_group_set_path :: proc(g: ^Sidebar_Group, path: string) {
	changes_own(&g.long_path,len(path)>len(g.path_buf) ? path : "")
	g.path_len = copy(g.path_buf[:],path)
}

group_label :: proc(g: ^Sidebar_Group, loc: Locale) -> string {
	if g.name_len > 0 do return string(g.name_buf[:g.name_len])
	if g.has_key do return tr(loc, g.i18n_key)
	return ""
}

Session_Kind :: enum {
	Chat,
	Terminal,
	Browser,
	Phone,
	Note,
	Diff,   // Changes pane (diff_view.odin)
	Plugin, // Sandboxed native plugin tab (plugin_page.odin)
}

Steps_Hit :: struct {
	msg_idx:      int,
	toggle_r:     Rect,
	list_r:       Rect,
	max_scroll_y: f32,
}

Reply_Bar_Hit :: struct {
	r:             Rect,
	child_tid_buf: [64]u8,
	child_tid_len: int,
}

Agent_Thread :: struct {
	space_id: [8]u8, // direct space chats only, never a project group
	cloud_session: bool,
	id_buf:          [64]u8,
	id_len:          int,
	parent_id_buf:   [64]u8,
	parent_id_len:   int,
	data:                Session_Data, // which kind of session this is, and what only that kind has (session_data.odin)
	project_path_buf:    [ROW_PATH_CAP]u8, // its project's folder, for rows the daemon doesn't keep (terminals, browsers, phones, notes)
	project_path_len:    int,
	group:               int,            // -1 = No project, 0..group_count-1 = project index
	title_buf:       [128]u8,
	title_len:       int,
	title_key:       Str_Id,
	has_key:         bool,
	turn:            Turn_State,
	left_on:         bool, // its turn is over, commands it started still run (status_sync_chat)
	needs_attention: bool,
	unread:          Unread,
	pinned:          bool,
	archived:        bool,
	sort_ts:         i64,  // Creation/activity timestamp so newest sessions ALWAYS stay at the very top!
	y_off_sp:            Spring, // Smooth Dia-style displacement spring when sessions reorder!
	saved_scroll_offset: f32,    // Preserved per-session scroll offset across tab switches & splits!
	has_saved_scroll:    bool,
	anchor:              Chat_Anchor, // what is being read in it (chat_anchor.odin)
	// Unified status indicator facts (status_indicator.odin)
	status_completed_at:  i64,
	status_failed_at:     i64,
	last_viewed_at:       i64,
	limit_resume_at:      i64, // paused for a usage limit until then (usage_limit.odin); 0 = not
	named:                bool, // session_rename.odin: the person chose the name; programs and pages don't change it
	saved_follow:         bool, // chat_follow.odin: was following the bottom when last shown
}

agent_id :: proc(a: ^Agent_Thread) -> string {
	if a.id_len <= 0 do return ""
	return string(a.id_buf[:a.id_len])
}

rubber_band_axis :: proc(val, min_v, max_v: f32, factor: f32 = 0.22) -> f32 {
	if val < min_v do return min_v + (val - min_v) * factor
	if val > max_v do return max_v + (val - max_v) * factor
	return val
}

rubber_band_offset :: proc(delta, limit: f32) -> f32 {
	ad := abs(delta)
	if ad < 0.001 do return 0
	s := (delta >= 0) ? f32(1.0) : f32(-1.0)
	return s * (limit * ad) / (ad + limit * 3.0)
}

Ctx_Target_Kind :: enum {
	None,
	Space_Chat,
	Agent,
	Group,
	Message,      // transcript message (message_actions.odin); target_idx = message index
	Island,       // canvas_menu.odin: a project's island on the canvas; target_idx = its group (-1: no project)
	Split,        // the focused pane of a split; target_idx = the split
	Split_Whole,  // a split, by its map (split_motion.odin); target_idx = the split
	File_Link,    // a file in the chat: a link to it or a picture (file_open.odin)
	Move_Targets, // memory popover: Move to <host> target picker (machine_move.odin)
	Space,        // spaces.odin; target_idx = the space
}

Ctx_File_Diff :: struct {
	full_cwd, full_path: string,
	valid:    bool,
	cwd_buf:  [1024]u8,
	cwd_len:  int,
	path_buf: [512]u8,
	path_len: int,
	scope:    Diff_Scope,
}

g_ctx_file_diff: Ctx_File_Diff

ctx_file_diff_clear :: proc() {
	changes_own(&g_ctx_file_diff.full_cwd,"")
	changes_own(&g_ctx_file_diff.full_path,"")
	g_ctx_file_diff = {}
}

Ctx_Action :: enum {
	New_Session,
	New_Terminal,
	Pin_Session,
	Move_Up,
	Move_Down,
	Stop_Run,
	Unsplit_Pane,
	Close_Session,
	Close_All_Sessions,
	Remove_Project,
	Mark_Unread,
	Settle_Session, // sidebar_g.odin (Un-settle when settled)
	Msg_Action_0, // message actions: Msg_Action_0 + i runs the i-th entry of msg_actions_ctx_entries
	Msg_Action_1,
	Msg_Action_2,
	Msg_Action_3,
	Msg_Action_4,
	Msg_Action_5,
	Unarchive_Sessions, // sidebar_select.odin: bulk menu only
	Open_In_Split,      // sidebar_select.odin: bulk menu only
	Rename_Session,     // session_rename.odin
	Sort_By_Latest,     // sidebar_order.odin: undo a folder's own order
	Move_Session,       // machine_move.odin: arg = the machine
	Move_To_Project,    // sidebar_project_move.odin
	Settle_Done,        // canvas_menu.odin: an island's sessions that are done
	Collapse_Island,    // canvas_menu.odin
	Pane_Big,           // a split's pane fills the sheet, or all of them show again (split_motion.odin)
	Pane_Even,          // the panes beside it get equal room
	Split_Turn,         // a whole split: side by side or stacked (split_motion.odin)
	Split_Apart,        // a whole split: every session on its own
	Open_In_Diff,       // chat file link present in the session's diff
	File_Default_App,   // file_open.odin: these three
	File_Reveal,
	File_Copy_Path,
	Move_To_Space,      // spaces.odin: arg = the space, -1 = a new one
	Space_Edit,         // spaces.odin, from here on: arg = the space
	Space_New_Session,
	Space_Chat,
	Space_Instructions,
	Space_Memory,
	Space_Left,
	Space_Right,
	Space_Merge,
}

CTX_MENU_MAX :: 16

Ctx_Menu_Item :: struct {
	action:      Ctx_Action,
	label:       string,
	destructive: bool,
	arg:         int, // Move_Session: the machine
}

Ctx_Menu_State :: struct {
	target_kind: Ctx_Target_Kind,
	target_idx:  int,
	pos_x:       f32,
	pos_y:       f32,
	move_checked, can_move, move_projects: bool,
	move_roster: u64,
}

agent_title :: proc(a: ^Agent_Thread, loc: Locale) -> string {
	if a.title_len > 0 do return term_title_clean(string(a.title_buf[:a.title_len]))
	if a.has_key do return tr(loc, a.title_key)
	return ""
}

msg_text :: proc(m: ^Message, loc: Locale) -> string {
	if m.text_len > 0 {
		t := string(m.text_buf[:m.text_len])
		return !m.from_user && t == TURN_STOPPED_TEXT ? tp_say(loc, "Stopped", "Detenido", "已停止", "停止しました", "중지됨") : t
	}
	if m.has_key do return tr(loc, m.i18n_key)
	return ""
}

Cmd_Item_Kind :: enum {
	New_Chat,
	New_Terminal,
	New_Terminal_Split,
	New_Browser,
	New_Phone,
	New_Note,
	Launch_Tui,
	Toggle_Theme,
	Flip_Sidebar,
	Open_Settings,
	Open_Help,
	Open_Onboarding,
	Import_Diri1,
	Toggle_Full_Width,
	Select_Agent,
	Open_Message,   // search hit in a Diri thread's messages
	Resume_Session, // search hit in an older Claude Code / Codex session
	Open_Folder,    // enters the ⌘P folders page (folder_palette.odin)
	Folder_Path,    // a folder on the ⌘P page
	Toggle_Auto_Speak,
	Toggle_Chat_Speak,
	Cloud_Here,   // claude --teleport in a terminal (remote_cloud.odin)
	Connect_Host, // enters the ⌘K hosts page (remote_ui.odin)
	Host_Item,    // a host on that page
	Open_Closed_Note, // a closed note (notes_closed.odin), search_idx = its index
	Schedule,         // schedules_ui.odin
	Plugin,           // plugin_page.odin
	Restart_Update,   // update_ready.odin
	Whats_New,        // whats_new.odin
	Check_Updates,    // opens Settings > About and checks, like the app menu's item (update_row.odin)
	Rename_Session,   // session_rename.odin
	Add_Agent,        // enters the ⌘K agents page (agent_palette.odin)
	Agent_Item,       // a row on that page
	Move_Session,     // machine_move.odin: search_idx = the machine
	Show_Canvas,      // canvas.odin
	Canvas_Action,    // canvas_menu.odin: a menu item for the tiles selected on the canvas; search_idx = the Ctx_Action, agent_idx = its arg
	Stash_Draft,        // prompt_stash.odin
	Restore_Stash,      // prompt_stash.odin
	Toggle_Privacy_Mode, // privacy_mode.odin
	Start_Screensaver,   // screensaver.odin / skin_screensaver.odin
	Space,               // spaces.odin: search_idx = the space, -1 = a new one; agent_idx = the project to move there, -1 = just go
}

Cmd_Entry :: struct {
	kind:      Cmd_Item_Kind,
	agent_idx: int,
	tui_agent: Tui_Agent_Kind,
	label:     string,
	shortcut:  string,
	search_idx: int, // index into g_search.results (Open_Message / Resume_Session)
}

App_State :: struct {
	beh:                Behavior_State,
	locale:             Locale,
	dark_mode:          bool,
	theme_preset:       Theme_Preset,
	skin:               Skin_Id, // extensible OS skin (skin.odin)
	skin_plugin_buf:    [64]u8,  // active skin plugin id when skin == .Plugin
	skin_plugin_len:    int,
	skin_plugin_slot:   u16,     // 1-based slot in g_skin_plugins (0 = none)
	tint_surfaces:      bool,
	full_width:         bool,
	full_width_sp:      Spring, // Smooth Notion-style centered (0) <-> full width (1) glide!
	ui_zoom:            f32,    // Retina UI zoom [0.70..1.60] via ⌘+ / ⌘- / ⌘0
	zoom_toast_timer:   f32,    // Brief floating percentage pill after zooming
	sidebar_side:       Sidebar_Side, // Left by default
	sidebar_open:       bool,
	sidebar_width:      f32,          // User-resizable [192..360]
	resizing_sidebar:   bool,
	resize_sb_off:      f32, // sidebar width less the pointer's, when grabbed
	sb_reveal:          int, // session_rename.odin: frames left to bring sb_reveal_idx's row into view
	sb_reveal_idx:      int,
	sidebar_peeking:       bool,         // Hover-to-peek floating sidebar when closed!
	sidebar_peek_suppress: bool,         // Closing via toggle suppresses peek until pointer leaves toggle/edge
	sidebar_toggle_hov_at: f64,          // elapsed_sec when pointer entered sb_toggle_r while closed (0 = none)
	nav_hist:           Sidebar_Nav_History, // sidebar_nav.odin: session visit history + header press state
	archived_expanded:  bool,         // Collapsible "Archived" section at bottom of sidebar
	size_tier:          Size_Tier,    // Default (36pt) or Compact (28pt)
	new_chat_group:     int,
	home_prewarm_tid:   [64]u8,  // standby Claude thread id for active Home draft (daemon_prewarm.odin)
	home_prewarm_tlen:  int,
	home_prewarm_key:   [256]u8, // model|effort|perm|cwd already pre-warmed
	home_prewarm_klen:  int,

	// Settings dialog state (2-pane Fluid Functionalism Settings!)
	settings_scroll:    Scroll_Area, // the page shown, when it can outgrow the dialog (settings_simple.odin)
	settings_tab:       Settings_Tab, // settings_tabs.odin
	settings_select:    Settings_Select_Kind,
	settings_select_r:  Rect, // Anchor rect of currently open nested select dropdown
	alerts_on:          bool,
	sounds_on:          bool,
	followup_mode:      Followup_Mode, // 0 = Queue (default), 1 = Steer

	groups:             [MAX_GROUPS]Sidebar_Group,
	group_count:        int,
	agents:             [MAX_AGENTS]Agent_Thread,
	agent_count:        int,
	active_agent:       int, // -1 = Home screen (new chat)
	onboarding:         Onboarding_State,

	// Component states
	sidebar_scroll:     Scroll_Area,
	sb_anchor:          Sb_Anchor, // sidebar_anchor.odin
	chat_scroll:        Scroll_Area,
	elapsed_sec:        f64,
	clock_started:      bool,
	clock_start_s:      f64, // frame_clock.odin

	// Fluid Hover state machines (single gliding pill per list!)
	sb_hover:           Fluid_Hover,
	cmd_hover:          Fluid_Hover,
	settings_nav_hover: Fluid_Hover,

	// Interactive text fields (UTF-8 + macOS IME)
	composer_field:     Text_Field,
	cmd_field:          Text_Field,

	// Critically-damped springs (120fps, 0 overshoot, 0 Hz idle!)
	sidebar_open_sp:    Spring, // 1.0 open -> 0.0 collapsed
	sidebar_side_sp:    Spring, // 0.0 Left -> 1.0 Right
	peek_sp:            Spring, // 0.0 hidden -> 1.0 peeked floating sidebar
	overlay_scale:      Spring,
	send_btn_scale:     Spring,

	mouse_x, mouse_y:      f32,
	mouse_down:            bool,

	// Persistent detached daemon client & live sync state
	client:                Daemon_Client,
	active_thread_id_buf:  [64]u8,
	active_thread_id_len:  int,
	daemon_sync_ver:       u64,
	daemon_stream_ver:     u64,
	prefs_synced_once:     bool,
	chat_h_cache:          Chat_Height_Cache,
	onboarding_completed:  bool,
	start_in_terminal:     bool, // ⌘N opens a terminal instead of a chat (Settings › General, the welcome)
	auto_resume_turns:     bool, // Settings › General › Resume interrupted sessions (turn_resume.odin)
	keep_awake:            bool, // Settings › General › Prevent sleep while running (keep_awake.odin)
	prompt_suggestions:    bool, // Settings › General › Agents › Claude › Suggest next message, on by default (prompt_suggestion.odin)
	codex_suggestions_off: bool, // the same switch for Codex, also on by default
	pending_select_newest: bool, // row_refs.odin
	pending_newest_known:  [dynamic]string, // sessions there were when it was asked for
	pending_newest_until:  f64,
	sync_owed:             bool, // the daemon's list changed while a row was being dragged
	last_chat_vp_h:        f32,
	last_term_vp:          Rect,

	// Rich Markdown interaction, native chat text selection & Codex Preview Rail / Message Scroller
	words_wi:              Words_Interact,
	words_sel:             Words_Selection,
	msg_scroller:          Message_Scroller_State,

	// Sidebar drag-to-reorder & right-click context menu
	sb_drag:               Sidebar_Drag_State,
	sb_settle:             Sidebar_Drag_State, // the one before, still landing after the next was picked up (sidebar_drag_settle.odin)
	sbd:                   Sbd_State, // sidebar_drop_settle.odin: drop on Settled, drag back out
	sb_swipe:              Sb_Swipe, // trackpad swipe on a sidebar row (sidebar_swipe.odin)
	ctx_menu:              Ctx_Menu_State,

	// Dia-style Split Tabs (combined sidebar pills + multi-pane workspace + drag-out preview)
	splits:                 [MAX_SPLITS]Split_Tab,
	split_vis:              Split_Visual_State,

	// Closed-session undo / redo stacks (⌘Z / ⌘⇧T to restore, ⌘⇧Z to redo close!)
	undo_closed:            [MAX_UNDO_CLOSED]Closed_Local_Entry,
	undo_closed_count:      int,
	redo_closed:            [MAX_UNDO_CLOSED]Closed_Local_Entry,
	redo_closed_count:      int,
	pending_select_tid_buf: [64]u8,
	pending_select_tid_len: int,
	pending_split_anc_buf:  [64]u8,
	pending_split_anc_len:  int,

	// Live interactive Terminal PTY sessions (TUI agents + shells!)
	terms:                  [MAX_TERM_SESSIONS]^Term_Session,

	// Native macOS WKWebView Browser preview tabs (single & Dia split-pane!)
	browsers:               [MAX_BROWSER_SESSIONS]Browser_Tab_State,
	browser_used:           [MAX_BROWSER_SESSIONS]bool,
	next_browser_seq:       int,
	browser_tb_geom:        Browser_Toolbar_Geom,

	// Native macOS Phone panes (iOS Simulator + iPhone Mirroring, paired with CUA & Reflex)
	phones:                 [MAX_PHONE_SESSIONS]Phone_Pane_State,
	phone_used:             [MAX_PHONE_SESSIONS]bool,
	next_phone_seq:         int,

	// Notion-grade Block Notes tabs (lazy heap-allocated on open; ~132 KB each).
	notes:                  [MAX_NOTE_SESSIONS]^Note_Editor_State,
	note_used:              [MAX_NOTE_SESSIONS]bool,
	next_note_seq:          int,
	note_cursor:            Cursor_Kind,
	notes_hydrated:         bool,
	note_sources:           Note_Sources,
	note_hits:              [MAX_SPLIT_PANES + 1]Note_Hit,
	note_press:             Note_Chat_Link,

	// Composer attachments (drag-drop, ⌘V clipboard images/files, '+' picker)
	composer_attachments:   [dynamic]string,
	composer_att_scroll_y:  f32,
	composer_att_hit:       Composer_Attachment_Hit,
	composer_voice_hit:     Composer_Voice_Hit,
	composer_followup_hit:  Composer_Followup_Hit,
	drag_hover_active:      bool,
	drag_hover_x:           f32,
	drag_hover_y:           f32,

	// Fluid Thinking Steps & Cross-Agent Reply Quote Bar hit rects (per-message!)
	steps_hits:             [32]Steps_Hit,
	steps_hit_count:        int,
	reply_hits:             [32]Reply_Bar_Hit,
	reply_hit_count:        int,

	// Sparkle 2 Auto-Updater, Voice STT/TTS, Computer Use, and @Mention Multi-Agent Popover
	updater:                Updater_State,
	voice:                  Voice_State,
	computer_use:           Computer_Use_State,
	mention_popup:          Mention_Popup_State,
	settings_update_btn_r:  Rect,
	voice_last_spoken_len:  int,
	voice_last_spoken_tid:  [64]u8,
	voice_last_spoken_tlen: int,

	// Unified Launchpad + Project '+' Quick Picker + auto-detected MRU TUI launchers
	launchers:              Launcher_Registry,
	prev_active_agent:      int,
	picker_group:           int,
	picker_anchor_r:        Rect,

	// Today's multi-agent usage (Claude, Codex, Gemini, Pi, OpenCode) + Diri 1.0 migration + Starting Checkout + Workspace Inspector
	usage_today:            Usage_Today_Summary,
	usage_view:             Usage_View_State,
	events_view:            Events_View_State,
	diri1_migrated_once:    bool,
	d1_rows:                D1_Rows, // diri1_rows.odin
	checkout:               Checkout_State,
	ws_inspect:             Workspace_Inspect_State,
	activity_cache:         [MAX_AGENTS]Agent_Activity_Slot, // agent_activity.odin, per agent slot
	ui_view:                Ui_View_Store, // ~/.diri-odin/ui-state.json (last_viewed_at per thread)
	sbg:                    Sidebar_G_State, // sidebar_g.odin: cached partition, scope, shelves, snooze menu
	split_home_draft:       u32, // split_panes.odin: draft pane shown while active_agent == -1 (0 = plain home)
	split_draft_seq:        u32,
	split_left:             [MAX_SPLIT_LEFT]Split_Left, // panes taken out, for ⌘Z (splits.odin)
	split_left_n:           int,
	split_past:             [MAX_SPLIT_PAST]Split_Past, // panes moved, for ⌘Z (split_hold.odin)
	split_past_n:           int,
	undo_tick:              u32,
	split_draft_pending:    u32, // draft pane waiting for the thread its send creates
	win_w:                  f32, // this frame's
	win_h:                  f32,
	layout_store:           Layout_Store, // layout_store.odin: ~/.diri-odin/layout.json
	thread_drafts:          Thread_Drafts, // thread_drafts.odin: each chat's unsent words
	home_drafts:            Home_Drafts, // home_drafts.odin: one "New session" sidebar row per project
	reply_inset:            f32, // chat_column.odin: reply indent when the author logo sits inside the column
	sbc:                    Sidebar_Close_State, // sidebar_close.odin: where a close lands, ask first
	sbsel:                  Sidebar_Select_State, // sidebar_select.odin: Finder-style multi-selection
	notify:                 Notify_Prefs, // alerts.odin: background-only + per-event sounds
	pump_active_delta:      bool, // client_pump.odin: text streamed into the focused thread since the last frame
	chat_follow:            Chat_Follow, // chat_follow.odin: follow the bottom only when the person is there
}

g_app: App_State
g_app_inited: bool

app_init :: proc() {
	// First call runs against fresh OS zero-filled .bss pages; skipping mem_zero avoids faulting
	// ~15 MB of unused slots (agents[1024], notes[16], browsers[16]) into dirty physical RAM.
	if g_app_inited {
		changes_close(&g_dv)
		for &group in g_app.groups[:g_app.group_count] do changes_own(&group.long_path,"")
		destroy_all_notes(&g_app)
		destroy_all_phones(&g_app)
		runtime.mem_zero(&g_app, size_of(g_app)) // field by field: a whole App_State literal would be built on the stack first
	}
	g_app_inited = true
	temp_arena_use_pages() // bg_temp.odin: a snapshot's scratch goes back to the system after it is read
	g_app.locale = .EN
	g_app.dark_mode = true
	g_app.theme_preset = .Neutral
	g_app.tint_surfaces = true
	g_app.ui_zoom = 1.0
	g_app.sidebar_side = .Left
	g_app.sidebar_open = true
	g_app.sidebar_width = 244.0
	g_app.size_tier = .Default
	g_app.settings_tab = .Appearance // Open straight onto Appearance (matches reference screenshot!)
	g_app.alerts_on = true
	g_app.sounds_on = true
	g_app.auto_resume_turns = true
	g_app.prompt_suggestions = true
	g_app.notify = Notify_Prefs{sounds = NOTIFY_DEFAULT_SOUNDS}
	g_app.active_agent = -1
	g_app.prev_active_agent = -1
	thread_drafts_destroy(&g_app)
	sidebar_nav_reset(&g_app.nav_hist)
	g_app.sidebar_open_sp = spring_init(1.0)
	g_app.sidebar_side_sp = spring_init(0.0)
	g_app.peek_sp = spring_init(0.0)
	g_app.overlay_scale = spring_init(1.0)
	g_app.send_btn_scale = spring_init(1.0)
	g_app.split_vis = Split_Visual_State{resizing_div = -1}
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	usage_view_init(&g_app.usage_view)
	events_view_init(&g_app.events_view)

	// Start empty: the sidebar only ever shows real projects and threads from saved state.
	g_app.group_count = 0
	g_app.agent_count = 0

	// Load MRU launcher order immediately (<0.1ms); defer PATH binary scan until after Frame 0!
	launchers_load_mru(&g_app.launchers)

	// Populate instant zero-I/O agent defaults for Frame 0; defer disk history scan until after Frame 0!
	// Onboarding stays closed until saved prefs are known: the first state sync opens it only when
	// onboarding was never completed (see sync_app_from_daemon / welcome_open).
	discovery_init_defaults(&g_app.onboarding.disc)
	g_app.onboarding.active = false
	when !ODIN_TEST do sur_env(os.get_env("DIRI_SURPRISE", context.temp_allocator)) // surprise.odin
}

// Butter-smooth resizable + collapsible + Left/Right inset-sheet layout
Shell_Layout :: struct {
	sidebar_clip_r:    Rect,
	sidebar_content_x: f32,
	sidebar_full_w:    f32,
	resize_seam_r:     Rect, // Interactive drag handle between sidebar & inset sheet
	sheet_r:           Rect,
	sb_top_y:          f32,
	sheet_hdr_x:       f32,
}


compute_shell_layout :: proc(width, height: f32, side: Sidebar_Side, want_sb_w: f32, open_t_in: f32 = 1.0, side_t_in: f32 = -1.0) -> Shell_Layout {
	max_sb := min(360.0, max(192.0, width * 0.42))
	full_sb_w := clamp(want_sb_w, 192.0, max_sb)
	open_t := clamp(open_t_in, 0.0, 1.0)
	side_t := side_t_in >= 0 ? clamp(side_t_in, 0.0, 1.0) : (side == .Right ? f32(1.0) : f32(0.0))

	fw := skin_window_frame_px() // 6pt real translucent Aero Glass outer border on Win7; 0 otherwise
	fl, fr := fw + skin_frame_left(width), fw + skin_frame_right(width) // skin_blades.odin
	inner_w := max(0, width - fl - fr)
	inner_h := max(0, height - fw)

	vis_w := full_sb_w * open_t
	main_w := max(0, inner_w - vis_w)
	sb_clip_x := fl + side_t * main_w
	main_x := fl + (1.0 - side_t) * vis_w

	// Fixed-width content slides cleanly under clip (ZERO text squishing!)
	left_slide_x := sb_clip_x - (1.0 - open_t) * full_sb_w
	right_slide_x := sb_clip_x
	sb_content_x := left_slide_x * (1.0 - side_t) + right_slide_x * side_t

	inset := shell_inset() // window_chrome.odin
	top_y := shell_top_y()
	left_pad := inset * (side_t + (1.0 - side_t) * (1.0 - open_t))
	right_pad := inset * ((1.0 - side_t) + side_t * (1.0 - open_t))
	sheet_x := main_x + left_pad
	sheet_w := max(0, main_w - left_pad - right_pad)
	sheet_r := Rect{sheet_x, top_y, sheet_w, max(0, inner_h - top_y - inset)}

	seam_r := seam_grab_x(side == .Left ? sheet_x : sheet_x + sheet_w, max(SHELL_INSET_MAC, top_y) + 12, max(0, inner_h - max(SHELL_INSET_MAC, top_y) - inset - 24)) // seams.odin

	sb_top_y := sidebar_first_row_top(side_t, size_metrics(g_app.size_tier).row_h) // window_chrome.odin
	// The toggle never moves with the sidebar: it sits in the window's corner row (toolbar.odin).
	sheet_hdr_x := (sidebar_toggle_x(.Left, width) * (1.0 - side_t) + sidebar_toggle_x(.Right, width) * side_t) - sheet_x

	return Shell_Layout{
		sidebar_clip_r    = Rect{sb_clip_x, top_y, vis_w, max(0, inner_h - top_y)},
		sidebar_content_x = sb_content_x,
		sidebar_full_w    = full_sb_w,
		resize_seam_r     = seam_r,
		sheet_r           = sheet_r,
		sb_top_y          = sb_top_y,
		sheet_hdr_x       = sheet_hdr_x,
	}
}

// Floating peek sidebar card rect when collapsed + hovered!
// Always starts below the top toolbar row so it never covers the window's buttons or the sidebar toggle.
compute_peek_card_rect :: proc(width, height: f32, side: Sidebar_Side, full_sb_w: f32, peek_t: f32) -> Rect {
	pad: f32 = 10.0
	top_y: f32 = shell_top_y() + toolbar_row_height(toolbar_row_center_y()) + 6.0
	h := max(180.0, height - top_y - pad)
	if side == .Left {
		x := pad - (1.0 - peek_t) * (full_sb_w + pad + 8.0)
		return Rect{x, top_y, full_sb_w, h}
	}
	x := (width - pad - full_sb_w) + (1.0 - peek_t) * (full_sb_w + pad + 8.0)
	return Rect{x, top_y, full_sb_w, h}
}

app_active_thread_id :: proc(app: ^App_State) -> string {
	if app.active_thread_id_len <= 0 do return ""
	return string(app.active_thread_id_buf[:app.active_thread_id_len])
}

app_set_active_thread_id :: proc(app: ^App_State, id: string) {
	n := min(len(id), len(app.active_thread_id_buf))
	if n > 0 do copy(app.active_thread_id_buf[:n], id[:n])
	app.active_thread_id_len = n
}

// Puts row `idx` on screen (-1 = Home). What is remembered is the session's id; `active_agent` is
// only where its row is now, and app_reanchor_active finds it again when the rows are rebuilt.
// True when another session was on screen.
app_set_active :: proc(app: ^App_State, idx: int) -> (changed: bool) {
	id := ""
	app.active_agent = -1
	if idx >= 0 && idx < app.agent_count {
		app.active_agent = idx
		id = agent_id(&app.agents[idx])
	}
	changed = app_active_thread_id(app) != id
	app_set_active_thread_id(app, id)
	if len(id) > 0 do mru_note_visit(id)
	return
}

// The rows were rebuilt: back to the one whose id is remembered, or Home when it is gone.
app_reanchor_active :: proc(app: ^App_State) {
	if id := app_active_thread_id(app); len(id) > 0 {
		_ = app_set_active(app, find_agent_idx_by_id(app, id))
	} else if app.active_agent >= app.agent_count {
		app.active_agent = -1
	}
}

app_active_store_thread :: proc(app: ^App_State) -> ^Store_Thread {
	if !app.client.has_state do return nil
	if app.active_agent >= 0 && app.active_agent < app.agent_count && row_kind(&app.agents[app.active_agent]) != .Chat {
		return nil
	}
	tid := app_active_thread_id(app)
	if len(tid) > 0 {
		if idx := store_find_thread(&app.client.state, tid); idx >= 0 {
			return &app.client.state.threads[idx]
		}
		return nil
	}
	if app.active_agent >= 0 && app.active_agent < len(app.client.state.threads) {
		return &app.client.state.threads[app.active_agent]
	}
	return nil
}

app_build_prefs_snapshot :: proc(app: ^App_State) -> Store_Prefs {
	own_skin := themes_app_skin(app) // not a space's
	return Store_Prefs{
		onboarding_completed = app.onboarding_completed,
		dark_mode            = themes_app_dark(app),
		theme_preset         = app.theme_preset,
		skin                 = own_skin.id,
		skin_plugin          = own_skin.id == .Plugin && own_skin.n > 0 ? strings.clone(string(own_skin.plugin[:own_skin.n]), context.temp_allocator) : "",
		tint_surfaces        = app.tint_surfaces,
		full_width           = app.full_width,
		ui_zoom              = app.ui_zoom,
		sidebar_side         = app.sidebar_side,
		sidebar_width        = app.sidebar_width,
		size_tier            = app.size_tier,
		locale               = app.locale,
		alerts_on             = app.alerts_on,
		sounds_on             = app.sounds_on,
		auto_speak            = app.voice.speak_mode == .All_Chats,
		speak_mode            = voice_speak_mode_id(app.voice.speak_mode),
		tts_voice             = voice_tts_voice_id(&app.voice),
		followup_mode         = app.followup_mode,
		default_model         = model_current(app).id,
		last_active_thread_id = app_active_thread_id(app),
		theme_auto            = g_themes.builtin_auto,
		theme_id              = themes_selected_id(),
		notify_bg_only        = app.notify.bg_only,
		notify_sounds         = notify_sounds_encode(app.notify.sounds),
		start_in_terminal     = app.start_in_terminal,
		confirm_close         = app.sbc.confirm,
		auto_resume_turns     = app.auto_resume_turns,
		keep_awake            = app.keep_awake,
		prompt_suggestions    = app.prompt_suggestions,
		codex_suggestions_off = app.codex_suggestions_off,
		screensaver_off       = g_ss.off,
		christmas_off         = g_xm.off,
		surprises_off         = g_sur.off,
		surprises_seen        = int(g_sur.seen),
		pages_stay_closed     = g_written.off,
		cookies_until_quit    = g_cookies.until_quit,
		working_mark          = g_mark_pattern,
		term_font_pt          = g_term_font_pt == TERM_FONT_DEFAULT_PT ? 0 : g_term_font_pt,
		term_font_family      = term_font_family(),
		code_font_family      = code_font_family(),
		chat_text_size        = g_chat_text_size,
		preferred_editor      = preferred_editor_id(),
	}
}

persist_prefs_to_daemon :: proc(app: ^App_State) {
	if !daemon_client_connected(&app.client) do return
	p := app_build_prefs_snapshot(app)
	daemon_client_save_prefs(&app.client, &p)
}

persist_onboarding_to_daemon :: proc(app: ^App_State) {
	if !daemon_client_connected(&app.client) do return
	groups := make([dynamic]Store_Group, 0, app.group_count, context.temp_allocator)
	for i in 0 ..< app.group_count {
		g := &app.groups[i]
		append(&groups, Store_Group{
			name = group_label(g, app.locale),
			path = g.path_len > 0 ? sidebar_group_path(g) : "",
		})
	}
	// Onboarding imports projects only; threads are created by real sends, never from sidebar rows.
	threads := make([dynamic]struct { group_idx: int, title: string }, 0, 0, context.temp_allocator)
	p := app_build_prefs_snapshot(app)
	daemon_client_import_onboarding(&app.client, groups[:], threads[:], &p)
}

// Lookups for one sync, so it stays linear in sessions and projects. A repeated key keeps its first
// index, as scanning from the start would.
@(private = "file")
index_first :: proc(m: ^map[string]int, key: string, i: int) {
	if key not_in m do m[key] = i
}

@(private = "file")
groups_by_path :: proc(app: ^App_State) -> map[string]int {
	m := make(map[string]int, app.group_count, context.temp_allocator)
	for gi in 0 ..< app.group_count {
		g := &app.groups[gi]
		index_first(&m, strings.trim_right(sidebar_group_path(g), "/"), gi)
	}
	return m
}

// The project path a terminal, browser, note or diff row was opened in.
@(private = "file")
local_session_project :: proc(a: ^Agent_Thread) -> string {
	return strings.trim_right(string(a.project_path_buf[:a.project_path_len]), "/")
}

sync_app_from_daemon :: proc(app: ^App_State) {
	if !app.client.has_state do return
	st := &app.client.state
	remote_chat_sync_hosts(app) // remote_chat.odin: which chat rows run on a host
	send_instant_before_sync(app) // resolved provisional sessions (send_instant.odin)

	// Apply saved preferences on initial boot (skipping onboarding if already completed!)
	first_boot := !app.prefs_synced_once
	// A first run's welcome opened before the saved state was known: its choices stand over the
	// daemon's defaults. If the state turns out to belong to someone, it closes unseen.
	welcome_owns := first_boot && wl.owns_prefs && onboarding_is_fresh(st)
	if first_boot && wl.owns_prefs {
		wl.owns_prefs = false
		if !welcome_owns && app.onboarding.active do welcome_close(app)
	}
	if welcome_owns {
		app.prefs_synced_once = true
		if app.onboarding_completed do persist_prefs_to_daemon(app) // Done before the daemon answered
	} else if first_boot {
		app.prefs_synced_once = true
		app.onboarding_completed = st.prefs.onboarding_completed
		app.dark_mode = st.prefs.dark_mode
		app.theme_preset = st.prefs.theme_preset
		app.skin = st.prefs.skin
		app.skin_plugin_len = 0
		app.skin_plugin_slot = 0
		if app.skin == .Plugin && len(st.prefs.skin_plugin) > 0 {
			app.skin_plugin_len = copy(app.skin_plugin_buf[:], st.prefs.skin_plugin)
			when !ODIN_TEST do skin_plugins_sync()
			if slot, ok := skin_plugin_find(string(app.skin_plugin_buf[:app.skin_plugin_len])); ok {
				app.skin_plugin_slot = slot
			}
		}
		skin_apply_env_once(app, force_boot = true)
		themes_app_is()
		app.tint_surfaces = st.prefs.tint_surfaces
		themes_apply_prefs(app, &st.prefs) // custom theme selection + auto (themes.odin)
		app.full_width = st.prefs.full_width
		app.full_width_sp = spring_init(app.full_width ? 1.0 : 0.0)
		app.ui_zoom = st.prefs.ui_zoom
		diri_os_set_ui_zoom(app.ui_zoom)
		app.sidebar_side = st.prefs.sidebar_side
		app.sidebar_side_sp = spring_init(app.sidebar_side == .Right ? 1.0 : 0.0)
		app.sidebar_width = st.prefs.sidebar_width
		app.size_tier = st.prefs.size_tier
		app.locale = st.prefs.locale
		app.alerts_on = st.prefs.alerts_on
		app.sounds_on = st.prefs.sounds_on
		app.notify.bg_only = st.prefs.notify_bg_only
		app.notify.sounds = notify_sounds_decode(st.prefs.notify_sounds, st.prefs.sounds_on)
		_ = voice_set_speak_mode(&app.voice, voice_speak_mode_from_id(st.prefs.speak_mode, st.prefs.auto_speak))
		voice_set_voice_id(&app.voice, st.prefs.tts_voice)
		app.followup_mode = st.prefs.followup_mode
		model_select_id(app, st.prefs.default_model)
		app.start_in_terminal = st.prefs.start_in_terminal
		app.sbc.confirm = st.prefs.confirm_close
		app.auto_resume_turns = st.prefs.auto_resume_turns
		app.keep_awake = st.prefs.keep_awake
		app.prompt_suggestions = st.prefs.prompt_suggestions
		app.codex_suggestions_off = st.prefs.codex_suggestions_off
		g_ss.off = st.prefs.screensaver_off
		g_xm.off = st.prefs.christmas_off
		g_sur.off = st.prefs.surprises_off
		g_sur.seen = u16(st.prefs.surprises_seen)
		g_written.off = st.prefs.pages_stay_closed // browser_written.odin
		cookies_set_until_quit(app, st.prefs.cookies_until_quit) // browser_cookies.odin
		term_font_set(st.prefs.term_font_pt) // term_font.odin
		term_font_set_family(st.prefs.term_font_family)
		code_font_set_family(st.prefs.code_font_family)
		chat_text_size_set(st.prefs.chat_text_size)
		preferred_editor_set(st.prefs.preferred_editor)
		g_mark_pattern = st.prefs.working_mark
		if !app.onboarding_completed && onboarding_is_fresh(st) && !d1_auto_first_run(app) do welcome_open(app, false) // diri1_auto.odin
	}

	// While actively dragging, update running/done badges by stable ID without shuffling pointer slots!
	if sb_drag_active(&app.sb_drag) {
		app.sync_owed = true
		ui_changed := false
		by_id := store_thread_index(st)
		for ai in 0 ..< app.agent_count {
			aid := agent_id(&app.agents[ai])
			if len(aid) == 0 do continue
			if ti, known := by_id[aid]; known {
				dt := &st.threads[ti]
				app.agents[ai].limit_resume_at = limit_row_resume_at(dt) // usage_limit.odin
				if row_kind(&app.agents[ai]) == .Chat {
					ui_changed |= status_sync_chat(app, &app.agents[ai], dt, is_agent_visible(app, ai), first_boot)
				}
			}
		}
		if ui_changed do ui_view_save(app)
		return
	}

	app.sync_owed = false

	// Preserve in-flight displacement springs AND pending local project groups across daemon state echoes!
	old_g_cnt := app.group_count
	old_g_names: [MAX_GROUPS]string
	old_g_paths: [MAX_GROUPS]string
	old_g_sp: [MAX_GROUPS]Spring
	old_g_col: [MAX_GROUPS]bool
	old_g_by_name := make(map[string]int, old_g_cnt, context.temp_allocator) // first group with it
	old_g_by_path := make(map[string]int, old_g_cnt, context.temp_allocator)
	for gi in 0 ..< old_g_cnt {
		old_g_names[gi] = strings.clone(group_label(&app.groups[gi], app.locale), context.temp_allocator)
		gp := (app.groups[gi].path_len > 0) ? strings.trim_right(sidebar_group_path(&app.groups[gi]), "/") : ""
		old_g_paths[gi] = strings.clone(gp, context.temp_allocator)
		index_first(&old_g_by_name, old_g_names[gi], gi)
		index_first(&old_g_by_path, old_g_paths[gi], gi)
		old_g_sp[gi] = app.groups[gi].y_off_sp
		old_g_col[gi] = app.groups[gi].collapsed
	}
	old_a_cnt := app.agent_count
	old_a_ids: [MAX_AGENTS]string
	old_a_sp: [MAX_AGENTS]Spring
	old_a_scroll: [MAX_AGENTS]f32
	old_a_has_scroll: [MAX_AGENTS]bool
	old_a_follow: [MAX_AGENTS]bool
	old_a_anchor := make([]Chat_Anchor, old_a_cnt, context.temp_allocator)
	old_a_by_id := make(map[string]int, old_a_cnt, context.temp_allocator)
	save_current_scroll_positions(app)
	for ai in 0 ..< old_a_cnt {
		old_a_ids[ai] = strings.clone(agent_id(&app.agents[ai]), context.temp_allocator)
		index_first(&old_a_by_id, old_a_ids[ai], ai)
		old_a_sp[ai] = app.agents[ai].y_off_sp
		old_a_scroll[ai] = app.agents[ai].saved_scroll_offset
		old_a_has_scroll[ai] = app.agents[ai].has_saved_scroll
		old_a_follow[ai] = app.agents[ai].saved_follow
		old_a_anchor[ai] = app.agents[ai].anchor
	}
	active_tid_before := strings.clone(app_active_thread_id(app), context.temp_allocator)

	// Snapshot ONLY existing local .Terminal, .Browser, .Phone & .Note sessions (zero 1.3 MB MAX_AGENTS malloc!)
	saved_term_cnt := 0
	for ai in 0 ..< app.agent_count {
		if row_kind(&app.agents[ai]) != .Chat {
			saved_term_cnt += 1
		}
	}
	saved_terms := saved_term_cnt > 0 ? make([]Agent_Thread, saved_term_cnt) : nil
	defer if saved_terms != nil do delete(saved_terms)
	saved_write := 0
	for ai in 0 ..< app.agent_count {
		if row_kind(&app.agents[ai]) != .Chat && saved_write < saved_term_cnt {
			st_item := app.agents[ai]
			if st_item.project_path_len == 0 && st_item.group >= 0 && st_item.group < old_g_cnt && len(old_g_paths[st_item.group]) > 0 {
				gp := old_g_paths[st_item.group]
				pn := min(len(gp), len(st_item.project_path_buf))
				copy(st_item.project_path_buf[:pn], gp[:pn])
				st_item.project_path_len = pn
			}
			saved_terms[saved_write] = st_item
			saved_write += 1
		}
	}

	// Sync groups from daemon if present (or after onboarding completed!)
	if len(st.groups) > 0 || app.onboarding_completed {
		for &old in app.groups[:old_g_cnt] do changes_own(&old.long_path,"")
		app.group_count = min(len(st.groups), MAX_GROUPS)
		for gi in 0 ..< app.group_count {
			sg := &st.groups[gi]
			g := &app.groups[gi]
			g^ = Sidebar_Group{}
			nn := min(len(sg.name), len(g.name_buf))
			if nn > 0 do copy(g.name_buf[:nn], sg.name[:nn])
			g.name_len = nn
			sidebar_group_set_path(g,sg.path)
			sg_p := strings.trim_right(sg.path, "/")
			g.collapsed = project_collapse_saved(sg_p) // project_collapse.odin
			og, kept := old_g_by_name[sg.name]
			if og_p, same := old_g_by_path[sg_p]; same && len(sg_p) > 0 && (!kept || og_p < og) do og, kept = og_p, true
			if kept {
				g.y_off_sp = old_g_sp[og]
				g.collapsed = old_g_col[og]
			}
		}

		// Preserve any locally-added groups whose async Add_Group IPC hasn't echoed back from daemon yet!
		// Only those at least one local .Terminal session still references.
		referenced := make(map[string]int, saved_term_cnt, context.temp_allocator)
		for &a, ti in saved_terms do index_first(&referenced, local_session_project(&a), ti)
		g_by_path := groups_by_path(app)
		for og in 0 ..< old_g_cnt {
			if len(old_g_paths[og]) == 0 || app.group_count >= MAX_GROUPS do continue
			if old_g_paths[og] not_in referenced do continue
			if old_g_paths[og] not_in g_by_path {
				g_by_path[old_g_paths[og]] = app.group_count
				g := &app.groups[app.group_count]
				g^ = Sidebar_Group{y_off_sp = old_g_sp[og], collapsed = old_g_col[og]}
				nn := min(len(old_g_names[og]), len(g.name_buf))
				if nn > 0 do copy(g.name_buf[:nn], old_g_names[og][:nn])
				g.name_len = nn
				sidebar_group_set_path(g,old_g_paths[og])
				app.group_count += 1
			}
		}
	}

	// Sync sidebar thread roster from daemon (preserving live & lazy local Terminal, Browser & Note sessions
	// merged in descending recency order so new sessions ALWAYS stay at the very top!)
	if len(st.threads) > 0 || app.onboarding_completed {
		ui_changed := false
		defer if ui_changed do ui_view_save(app)
		chat_cnt := min(len(st.threads), MAX_AGENTS - saved_term_cnt)
		chat_rows := chat_cnt > 0 ? make([]Agent_Thread, chat_cnt) : nil
		defer if chat_rows != nil do delete(chat_rows)
		for ti in 0 ..< chat_cnt {
			dt := &st.threads[ti]
			a := &chat_rows[ti]
			a^ = Agent_Thread{
				group           = dt.group_idx,
				needs_attention = store_thread_has_pending_approval(st, dt.id) || pending_ask_active(&dt.pending_ask) || thread_has_tool_approval(dt),
				pinned          = dt.pinned,
				archived        = dt.archived,
				sort_ts         = dt.updated_at,
			}
			copy(a.space_id[:], space_thread_id(dt))
			idn := min(len(dt.id), len(a.id_buf))
			if idn > 0 do copy(a.id_buf[:idn], dt.id[:idn])
			a.id_len = idn
			a.limit_resume_at = limit_row_resume_at(dt) // usage_limit.odin
			if len(dt.parent_id) > 0 {
				pidn := min(len(dt.parent_id), len(a.parent_id_buf))
				copy(a.parent_id_buf[:pidn], dt.parent_id[:pidn])
				a.parent_id_len = pidn
			}
			tn := min(len(dt.title), len(a.title_buf))
			if tn > 0 do copy(a.title_buf[:tn], dt.title[:tn])
			a.title_len = tn
			if oa, kept := old_a_by_id[dt.id]; kept && len(dt.id) > 0 {
				a.y_off_sp = old_a_sp[oa]
				a.saved_scroll_offset = old_a_scroll[oa]
				a.has_saved_scroll = old_a_has_scroll[oa]
				a.saved_follow = old_a_follow[oa]
				a.anchor = old_a_anchor[oa]
			}
			// Unread/failed/connecting facts from last_viewed_at (status_indicator.odin)
			ui_changed |= status_sync_chat(app, a, dt, len(active_tid_before) > 0 && active_tid_before == dt.id, first_boot)
		}
		g_by_path := groups_by_path(app)
		for ti in 0 ..< saved_term_cnt {
			a := &saved_terms[ti]
			// Remap local session to its EXACT project group by path (never clamp into group 0!)
			if a.group >= 0 {
				tp := local_session_project(a)
				matched := -1
				if gi, found := g_by_path[tp]; found && len(tp) > 0 do matched = gi
				if matched >= 0 {
					a.group = matched
				} else if a.group >= app.group_count {
					a.group = -1
				}
			}
		}
		// Stable merge by descending sort_ts so new local sessions (Browser/Note/Terminal) AND new Chats
		// always sit at the VERY TOP of their project!
		app.agent_count = chat_cnt + saved_term_cnt
		ci := 0
		li := 0
		wi := 0
		for wi < app.agent_count {
			take_local := false
			if li < saved_term_cnt && ci < chat_cnt {
				take_local = (saved_terms[li].sort_ts > 0 && saved_terms[li].sort_ts >= chat_rows[ci].sort_ts)
			} else if li < saved_term_cnt {
				take_local = true
			}
			if take_local {
				app.agents[wi] = saved_terms[li]
				li += 1
			} else {
				app.agents[wi] = chat_rows[ci]
				ci += 1
			}
			wi += 1
		}

		// What was on screen stays there, wherever its row is now; a session asked for since may take its place.
		had_active := len(app_active_thread_id(app)) > 0
		app_reanchor_active(app)
		if nti := pending_newest_find(app); nti >= 0 && nti < chat_cnt { // row_refs.odin
			pending_newest_clear(app)
			newest := &st.threads[nti]
			newest_idx := find_agent_idx_by_id(app, newest.id)
			if split_draft_claim(app, newest_idx) {
			} else if app.pending_split_anc_len > 0 {
				anc_id := string(app.pending_split_anc_buf[:app.pending_split_anc_len])
				app.pending_split_anc_len = 0
				anc_idx := find_agent_idx_by_id(app, anc_id)
				if !split_put(app, newest_idx, anc_idx, .Right) {
					_ = app_set_active(app, newest_idx)
					model_select_id(app, newest.model_id)
				}
			} else {
				_ = app_set_active(app, newest_idx)
				model_select_id(app, newest.model_id)
			}
		} else if app.pending_select_tid_len > 0 {
			want_tid := string(app.pending_select_tid_buf[:app.pending_select_tid_len])
			if idx := find_agent_idx_by_id(app, want_tid); idx >= 0 {
				app.pending_select_tid_len = 0
				_ = app_set_active(app, idx)
				if sti := store_find_thread(st, want_tid); sti >= 0 {
					model_select_id(app, st.threads[sti].model_id)
				}
			}
		} else if !had_active && first_boot && !app.onboarding.active && app.agent_count > 0 {
			// Reopen directly on the last active session (or most recent non-archived session) instead of Home!
			restore_idx := -1
			if len(st.prefs.last_active_thread_id) > 0 {
				for ai in 0 ..< app.agent_count {
					if !app.agents[ai].archived && agent_id(&app.agents[ai]) == st.prefs.last_active_thread_id {
						restore_idx = ai
						break
					}
				}
			}
			if restore_idx < 0 {
				for ai in 0 ..< app.agent_count {
					if !app.agents[ai].archived {
						restore_idx = ai
						break
					}
				}
			}
			if restore_idx >= 0 {
				_ = app_set_active(app, restore_idx)
				chat_follow_jump(&app.chat_follow, &app.chat_scroll, Chat_End{})
				if dt := app_store_thread_for_agent(app, restore_idx); dt != nil {
					model_select_id(app, dt.model_id)
					expand_project_if_valid(app, app.agents[restore_idx].group)
				}
			}
		}
		split_resolve_after_daemon_sync(app)
	}
}

// Only chats that have been laid out have a position: at launch, while a split is being restored, the
// offsets are still 0 and saving them would open every chat at its top.
save_current_scroll_positions :: proc(app: ^App_State) {
	if si := split_active_index(app); si >= 0 { // also while a ⌘D pane has the focus
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count {
			pai := sp.panes[pi]
			if pai >= 0 && pai < app.agent_count && row_kind(&app.agents[pai]) == .Chat && app.split_vis.pane_scrolls[pi].content_h > 1.0 {
				app.agents[pai].saved_scroll_offset = app.split_vis.pane_scrolls[pi].offset
				app.agents[pai].has_saved_scroll = true
				if app.split_vis.pane_auto_scroll[pi] do app.agents[pai].saved_follow = true // sent to the end, not drawn yet
			}
		}
	} else if app.active_agent >= 0 && app.active_agent < app.agent_count && row_kind(&app.agents[app.active_agent]) == .Chat && app.chat_scroll.content_h > 1.0 {
		app.agents[app.active_agent].saved_scroll_offset = app.chat_scroll.offset
		app.agents[app.active_agent].has_saved_scroll = true
		app.agents[app.active_agent].saved_follow = chat_following(&app.chat_follow)
	}
}

restore_split_scroll_positions :: proc(app: ^App_State, si: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	for pi in 0 ..< app.splits[si].pane_count do split_pane_restore_scroll(app, si, pi)
}

split_pane_restore_scroll :: proc(app: ^App_State, si, pi: int) {
	pai := app.splits[si].panes[pi]
	if pai >= 0 && pai < app.agent_count && row_kind(&app.agents[pai]) == .Chat {
		if app.agents[pai].has_saved_scroll {
			app.split_vis.pane_scrolls[pi].offset = app.agents[pai].saved_scroll_offset
			app.split_vis.pane_auto_scroll[pi] = app.agents[pai].saved_follow
			if app.agents[pai].saved_follow do chat_open_reset(agent_id(&app.agents[pai]))
		} else {
			app.split_vis.pane_scrolls[pi].offset = 0
			app.split_vis.pane_auto_scroll[pi] = true
		}
	} else {
		app.split_vis.pane_scrolls[pi].offset = 0
		app.split_vis.pane_auto_scroll[pi] = false
	}
}

// ⌘N / ⌘T: a chat, or a terminal for people who chose to start in one (Settings › General).
start_new_session_default :: proc(app: ^App_State, group: int) {
	if app.start_in_terminal {
		execute_launcher_item(app, Launcher_Item{kind = .Terminal, id = "tool:terminal"}, group, false)
	} else {
		start_new_chat_home(app, group)
	}
}

start_new_chat_home :: proc(app: ^App_State, group: int = -2) {
	thread_draft_leave(app) // thread_drafts.odin: the words stay with the chat being left
	home_draft_stash(app) // home_drafts.odin: every new-session entry point lands here
	save_current_scroll_positions(app)
	app.split_home_draft = 0
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		app.prev_active_agent = app.active_agent
		if group == -2 {
			app.new_chat_group = app.agents[app.active_agent].group
		} else {
			app.new_chat_group = group
		}
	} else if group != -2 {
		app.new_chat_group = group
	} else if app.new_chat_group < -2 {
		app.new_chat_group = -1
	}
	if app.new_chat_group >= 0 {
		if app.group_count > 0 {
			app.new_chat_group = clamp(app.new_chat_group, 0, app.group_count - 1)
		} else {
			app.new_chat_group = -1
		}
	}
	_ = app_set_active(app, -1)
	app.chat_scroll.offset = 0
	app.words_sel = {}
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	field_clear(&app.composer_field)
	app.beh.focused_id = ID_COMPOSER_INPUT
	home_draft_enter(app) // this project's one draft: restore it, focus its ⌘D pane, or create it
	thread_draft_bind(app)
}

toggle_project_collapsed :: proc(app: ^App_State, gidx: int) {
	if gidx < 0 || gidx >= app.group_count do return
	app.groups[gidx].collapsed = !app.groups[gidx].collapsed
	sb_anchor_group(app, gidx) // sidebar_anchor.odin
	project_collapse_note(app, gidx) // project_collapse.odin
}

expand_project_if_valid :: proc(app: ^App_State, gidx: int) {
	if gidx >= 0 && gidx < app.group_count {
		was := app.groups[gidx].collapsed
		app.groups[gidx].collapsed = false
		if was do project_collapse_note(app, gidx) // project_collapse.odin
	}
}

add_or_select_project_folder :: proc(app: ^App_State, path: string, opt_name: string = "") -> int {
	clean := strings.trim_right(strings.trim_space(path), "/")
	if len(clean) == 0 do return -1

	// If this folder already exists as a project, select it immediately!
	for gi in 0 ..< app.group_count {
		gp := (app.groups[gi].path_len > 0) ? strings.trim_right(sidebar_group_path(&app.groups[gi]), "/") : ""
		if len(gp) > 0 && path_same(gp, clean) {
			app.new_chat_group = gi
			return gi
		}
	}

	if app.group_count >= MAX_GROUPS do return -1

	name := opt_name
	name_tmp: [96]u8
	if len(name) == 0 {
		nn := resolve_project_display_name(clean, name_tmp[:])
		if nn > 0 {
			name = string(name_tmp[:nn])
		} else {
			name = clean
		}
	}

	idx := app.group_count
	g := &app.groups[idx]
	g^ = Sidebar_Group{}
	nn := min(len(name), len(g.name_buf))
	if nn > 0 do copy(g.name_buf[:nn], name[:nn])
	g.name_len = nn
	sidebar_group_set_path(g,clean)
	app.group_count += 1
	app.new_chat_group = idx

	if daemon_client_connected(&app.client) {
		daemon_client_add_group(&app.client, string(g.name_buf[:g.name_len]), sidebar_group_path(g))
	}
	return idx
}

execute_checkout_menu_choice :: proc(app: ^App_State, idx: int) {
	checkout_choose(&app.checkout, idx) // checkout.odin
}

execute_project_target_entry :: proc(app: ^App_State, entry: Project_Target_Entry) {
	switch entry.kind {
	case .No_Project:
		app.new_chat_group = -1
	case .Existing_Group:
		if entry.group_idx >= 0 && entry.group_idx < app.group_count {
			app.new_chat_group = entry.group_idx
		}
	case .Discovered_Repo:
		_ = add_or_select_project_folder(app, entry.path, entry.label)
	case .Choose_Folder:
		fbuf: [512]u8
		fn := diri_os_pick_folder(raw_data(fbuf[:]), i32(len(fbuf)))
		if fn > 0 {
			_ = add_or_select_project_folder(app, string(fbuf[:fn]))
		}
	}
}

// Shifts existing agents down by 1 and returns slot 0 so every newly opened session
// (Chat, Browser, Note, Terminal/TUI) lands at the VERY TOP of its project in the sidebar!
alloc_agent_at_front :: proc(app: ^App_State) -> int {
	if app == nil || app.agent_count >= MAX_AGENTS do return -1
	for i := app.agent_count; i > 0; i -= 1 {
		app.agents[i] = app.agents[i - 1]
	}
	app.agent_count += 1
	if app.active_agent >= 0 do app.active_agent += 1
	if app.prev_active_agent >= 0 do app.prev_active_agent += 1
	for si in 0 ..< MAX_SPLITS {
		if !app.splits[si].active do continue
		for pi in 0 ..< app.splits[si].pane_count {
			if app.splits[si].panes[pi] >= 0 do app.splits[si].panes[pi] += 1
		}
	}
	for d in ([2]^Sidebar_Drag_State{&app.sb_drag, &app.sb_settle}) do if sb_drag_is_session(d) && d.src_idx >= 0 { // the row being dragged moved down one
		d.src_idx += 1
		d.orig_idx += 1
	}
	return 0
}

find_agent_idx_by_id :: proc(app: ^App_State, id: string) -> int {
	if app == nil || len(id) == 0 do return -1
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == id do return i
	}
	return -1
}

execute_launcher_item :: proc(app: ^App_State, item: Launcher_Item, group_idx: int, open_in_split: bool = false) {
	group_idx := group_idx
	if group_idx < -2 && item.kind != .Gui_Chat do group_idx = -1
	if item.kind == .Files && !files_pick_project(app, &group_idx) do return // file_links.odin
	draft := split_focused_draft(app) // launched from a ⌘D pane: the session fills that pane
	open_in_split := open_in_split && draft == 0
	defer if draft != 0 do split_draft_after_launch(app, draft, item.kind == .Gui_Chat)

	split_anchor := (app.active_agent >= 0 && app.active_agent < app.agent_count) ? app.active_agent : app.prev_active_agent
	anchor_id := ""
	if split_anchor >= 0 && split_anchor < app.agent_count {
		anchor_id = strings.clone(agent_id(&app.agents[split_anchor]), context.temp_allocator)
	}

	if ridx := remote_launch(app, item, group_idx); ridx >= 0 { // remote_ui.odin: machine chip set to a host
		if open_in_split do _ = split_put(app, ridx, find_agent_idx_by_id(app, anchor_id), .Right)
		return
	}
	launchers_record_use(&app.launchers, item.id)
	// Looking through files is not what a typed prompt was for: its words stay in the draft.
	keep_words := item.kind == .Files && (app.composer_field.len > 0 || len(app.composer_attachments) > 0)
	if item.kind != .Gui_Chat && !keep_words do home_draft_note_start(app)

	#partial switch item.kind {
	case .Gui_Chat:
		start_new_chat_home(app, group_idx)
	case .Terminal, .Tui_Agent:
		agent := (item.kind == .Tui_Agent) ? item.tui_agent : Tui_Agent_Kind.Shell
		new_idx := create_terminal_session(app, group_idx, agent)
		if open_in_split do _ = split_put(app, new_idx, find_agent_idx_by_id(app, anchor_id), .Right)
	case .Browser:
		new_idx := create_browser_session(app, group_idx, "") // opens on the new-tab page (browser_newtab.odin)
		if open_in_split do _ = split_put(app, new_idx, find_agent_idx_by_id(app, anchor_id), .Right)
	case .Phone:
		new_idx := create_phone_session(app, group_idx)
		if open_in_split do _ = split_put(app, new_idx, find_agent_idx_by_id(app, anchor_id), .Right)
	case .Notes:
		new_idx := create_note_session(app, group_idx, "", "Untitled note")
		if open_in_split do _ = split_put(app, new_idx, find_agent_idx_by_id(app, anchor_id), .Right)
	case .Files:
		files_open_project(app, group_idx, open_in_split ? anchor_id : "")
	}
}

is_agent_visible :: proc(app: ^App_State, idx: int) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	if app.active_agent == idx do return true
	if si, _ := find_split_for_agent(app, app.active_agent); si >= 0 {
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count {
			if sp.panes[pi] == idx do return true
		}
	}
	return false
}

mark_agent_seen :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	a.unread = .No
	sbg_on_viewed(app, idx)
	switch row_kind(a) {
	case .Chat:
		status_mark_viewed(app, idx)
	case .Terminal:
		row_terminal(a).seen_done = true
		if ts := app_term_for_agent(app, idx); ts != nil do ts.has_unread_notify = false
	case .Browser, .Phone, .Note, .Diff, .Plugin:
	}
}

// Row `idx` was just put on screen: what it shows is started or loaded. `changed`: another was there.
@(private = "file")
session_opened :: proc(app: ^App_State, idx: int, changed: bool) {
	switch row_kind(&app.agents[idx]) {
	case .Terminal:
		if ts := ensure_terminal_spawned(app, idx); ts != nil do ts.has_unread_notify = false
	case .Note:
		_ = app_note_for_agent(app, idx)
	case .Chat:
		if dt := app_store_thread_for_agent(app, idx); dt != nil {
			model_select_id(app, dt.model_id)
			if changed && app.prefs_synced_once do persist_prefs_to_daemon(app)
		}
	case .Plugin:
		_ = app_plugin_for_agent(app, idx)
	case .Browser, .Phone, .Diff: // drawn from what they already have
	}
}

select_agent :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	sbg_reopen(app, idx) // sidebar_g.odin: a closed chat opens again
	thread_draft_leave(app, td_key_agent(app, idx)) // thread_drafts.odin
	home_draft_leave(app)
	prev_si, _ := find_split_for_agent(app, app.active_agent)
	new_si, new_pi := find_split_for_agent(app, idx)

	switched := app.active_agent != idx
	if switched {
		save_current_scroll_positions(app)
	}
	changed := app_set_active(app, idx)
	app.split_home_draft = 0
	if new_si >= 0 {
		app.splits[new_si].focused = new_pi
		sp := &app.splits[new_si]
		for pi in 0 ..< sp.pane_count {
			mark_agent_seen(app, sp.panes[pi])
		}
		split_spawn_visible_terms(app, new_si)
	} else {
		mark_agent_seen(app, idx)
	}
	session_opened(app, idx, changed)
	expand_project_if_valid(app, app.agents[idx].group)

	// Restore exact per-session scroll position (zero jump / zero layout shift!)
	if new_si >= 0 {
		if new_si != prev_si {
			restore_split_scroll_positions(app, new_si)
		}
	} else if switched && row_kind(&app.agents[idx]) == .Chat {
		chat_follow_restore(app, &app.agents[idx]) // chat_follow.odin
	}
	app.words_sel = {}
	if switched do msg_scroller_reset(&app.msg_scroller) // a chat newly shown: its rail and Jump to latest fade in
	g_copied_block = {} // words_code.odin
	app.sidebar_peeking = false
	app.peek_sp.target = 0
	app.beh.focused_id = ID_COMPOSER_INPUT
	thread_draft_bind(app)
	sidebar_nav_sync(app)
}

g_browser_focused_slot_hook: proc() -> i32
g_browser_blur_hook: proc()

browser_focused_native_slot :: proc() -> i32 {
	if g_browser_focused_slot_hook != nil do return g_browser_focused_slot_hook()
	return diri_os_browser_focused_slot()
}

browser_blur_native :: proc() {
	if g_browser_blur_hook != nil {
		g_browser_blur_hook()
		return
	}
	diri_os_browser_blur()
}

focus_split_pane :: proc(app: ^App_State, si, pi: int) {
	if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return
	sp := &app.splits[si]
	if pi < 0 || pi >= sp.pane_count do return
	thread_draft_leave(app, split_is_draft(sp, pi) ? td_key_pane(sp.draft_serial[pi]) : td_key_agent(app, sp.panes[pi])) // thread_drafts.odin
	home_draft_leave(app)
	if split_is_draft(sp, pi) {
		browser_blur_native()
		split_focus_draft(app, si, pi)
		return
	}
	prev_si := split_active_index(app)
	if prev_si != si {
		save_current_scroll_positions(app)
	}
	side_panes_focus_leaving(app, sp, pi) // side_panes.odin: a page's selection, read as focus leaves it
	sp.focused = pi
	idx := sp.panes[pi]
	if idx < 0 || idx >= app.agent_count do return
	if fslot := browser_focused_native_slot(); fslot >= 0 {
		bt := app_browser_for_agent(app, idx)
		if bt == nil || bt.native_slot != fslot do browser_blur_native()
	}
	changed := app_set_active(app, idx)
	app.split_home_draft = 0
	if prev_si != si do split_spawn_visible_terms(app, si)
	mark_agent_seen(app, idx)
	session_opened(app, idx, changed)
	if prev_si != si {
		restore_split_scroll_positions(app, si)
	}
	app.words_sel = {}
	app.beh.focused_id = ID_COMPOSER_INPUT
	thread_draft_bind(app)
	sidebar_nav_sync(app)
}

// ── Live Interactive Terminal Pane Helpers (PTY + TUI Agents + OSC!) ─────────

app_term_for_agent :: proc(app: ^App_State, idx: int) -> ^Term_Session {
	if idx < 0 || idx >= app.agent_count do return nil
	a := &app.agents[idx]
	if row_dup_pid(a) > 0 do return dup_view_term(a) // dup_resume.odin: runs in another app
	return row_term(app, a)
}

destroy_all_terminals :: proc(app: ^App_State) {
	d1_rows_flush(app) // diri1_rows.odin
	for i in 0 ..< app.undo_closed_count {
		e := &app.undo_closed[i]
		if !e.shelf && row_kind(&e.agent) == .Terminal && row_term(app, &e.agent) == nil && !remote_agent_is(&e.agent) {
			term_row_end(app, &e.agent) // attached ones end on socket EOF when marked closed
		}
	}
	g_dterm_quitting = true // dterm_client.odin: the daemon keeps them
	for i in 0 ..< MAX_TERM_SESSIONS {
		if app.terms[i] != nil {
			term_session_destroy(app.terms[i])
			app.terms[i] = nil
		}
	}
}

// ── Native WKWebView Browser Tab & Attachment Helpers ────────────────────────

app_browser_for_agent :: proc(app: ^App_State, idx: int) -> ^Browser_Tab_State {
	if app == nil || idx < 0 || idx >= app.agent_count do return nil
	return row_browser(app, &app.agents[idx])
}

destroy_all_browsers :: proc(app: ^App_State) {
	if app == nil do return
	for i in 0 ..< MAX_BROWSER_SESSIONS {
		if app.browser_used[i] {
			if app.browsers[i].native_slot >= 0 {
				diri_os_browser_destroy(app.browsers[i].native_slot)
			}
			app.browsers[i] = {}
			app.browser_used[i] = false
		}
	}
	for att in app.composer_attachments do delete(att)
	delete(app.composer_attachments)
}

// ── Native Phone Pane Helpers (iOS Simulator + iPhone Mirroring) ─────────────

app_phone_for_agent :: proc(app: ^App_State, idx: int) -> ^Phone_Pane_State {
	if app == nil || idx < 0 || idx >= app.agent_count do return nil
	return row_phone(app, &app.agents[idx])
}

destroy_all_phones :: proc(app: ^App_State) {
	if app == nil do return
	for i in 0 ..< MAX_PHONE_SESSIONS {
		if app.phone_used[i] {
			phone_pane_destroy(&app.phones[i])
			app.phone_used[i] = false
		}
	}
}

create_phone_session :: proc(app: ^App_State, group_idx: int = -2, show := true) -> int {
	if app == nil || app.agent_count >= MAX_AGENTS do return -1
	slot := -1
	for i in 0 ..< MAX_PHONE_SESSIONS {
		if !app.phone_used[i] {
			slot = i
			break
		}
	}
	if slot < 0 do return -1

	gidx := group_idx
	if gidx == -2 {
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			gidx = app.agents[app.active_agent].group
		} else {
			gidx = app.new_chat_group
		}
	}
	if gidx >= 0 {
		if app.group_count > 0 do gidx = clamp(gidx, 0, app.group_count - 1)
		else do gidx = -1
	}

	pp := &app.phones[slot]
	phone_pane_init(pp, slot)
	app.phone_used[slot] = true
	phone_discovery_refresh_async(true)

	app.next_phone_seq += 1
	idx := alloc_agent_at_front(app)
	if idx < 0 {
		phone_pane_destroy(pp)
		app.phone_used[slot] = false
		return -1
	}
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Phone_Data{slot = slot},
		group   = gidx,
		sort_ts = diri_now_unix(),
	}
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		gp := sidebar_group_path(&app.groups[gidx])
		gn := min(len(gp), len(a.project_path_buf))
		copy(a.project_path_buf[:gn], gp[:gn])
		a.project_path_len = gn
	}
	id_str := fmt.bprintf(a.id_buf[:], "phone-%d", app.next_phone_seq)
	a.id_len = len(id_str)
	tbuf: [128]u8
	lbl := phone_pane_display_title(pp, tbuf[:])
	tn := min(len(lbl), len(a.title_buf))
	copy(a.title_buf[:tn], lbl[:tn])
	a.title_len = tn

	expand_project_if_valid(app, gidx)
	if show do select_agent(app, idx)
	return idx
}

// ── Notion-Grade Block Notes Session Helpers ─────────────────────────────────

app_note_slot_ensure :: proc(app: ^App_State, slot: int) -> ^Note_Editor_State {
	if app.notes[slot] == nil do app.notes[slot] = new(Note_Editor_State)
	return app.notes[slot]
}

app_note_slot_release :: proc(app: ^App_State, slot: int) {
	if app.notes[slot] != nil {
		note_editor_destroy(app.notes[slot])
		free(app.notes[slot])
		app.notes[slot] = nil
	}
	app.note_used[slot] = false
}

app_note_for_agent :: proc(app: ^App_State, idx: int) -> ^Note_Editor_State {
	if app == nil || idx < 0 || idx >= app.agent_count do return nil
	a := &app.agents[idx]
	nd, is_note := &a.data.(Note_Data)
	if !is_note do return nil
	if ed := row_note(app, a); ed != nil do return ed
	// Lazy-open disk note into a live editor slot on first access
	slot := -1
	for i in 0 ..< MAX_NOTE_SESSIONS {
		if !app.note_used[i] {
			slot = i
			break
		}
	}
	if slot < 0 do return nil
	nid := row_note_id(a)
	if len(nid) == 0 {
		app.next_note_seq += 1
		nid = fmt.tprintf("note-%d-%d", diri_now_unix(), app.next_note_seq)
		nd.id_len = copy(nd.id_buf[:], nid)
	}
	proj := a.project_path_len > 0 ? string(a.project_path_buf[:a.project_path_len]) : ""
	tfb := a.title_len > 0 ? string(a.title_buf[:a.title_len]) : "Untitled note"
	ed := app_note_slot_ensure(app, slot)
	note_editor_open(ed, nid, tfb, proj)
	app.note_used[slot] = true
	nd.slot = slot
	return ed
}

destroy_all_notes :: proc(app: ^App_State) {
	if app == nil do return
	note_sources_free(&app.note_sources)
	for i in 0 ..< MAX_NOTE_SESSIONS {
		if app.note_used[i] || app.notes[i] != nil {
			app_note_slot_release(app, i)
		}
	}
}

find_note_agent_by_id :: proc(app: ^App_State, note_id: string) -> int {
	if app == nil || len(note_id) == 0 do return -1
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if row_note_id(a) == note_id { // never empty (above)
			return i
		}
	}
	return -1
}

create_note_session :: proc(app: ^App_State, group_idx: int = -2, note_id: string = "", title_fallback: string = "Untitled note", select_now: bool = true, show := true) -> int {
	if app == nil || app.agent_count >= MAX_AGENTS do return -1
	if len(note_id) > 0 {
		notes_closed_forget(&g_notes_closed, note_id) // opened again: no longer closed
		if existing := find_note_agent_by_id(app, note_id); existing >= 0 {
			if select_now && show do select_agent(app, existing)
			return existing
		}
	}

	gidx := group_idx
	if gidx == -2 {
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			gidx = app.agents[app.active_agent].group
		} else {
			gidx = app.new_chat_group
		}
	}
	if gidx >= 0 {
		if app.group_count > 0 do gidx = clamp(gidx, 0, app.group_count - 1)
		else do gidx = -1
	}

	app.next_note_seq += 1
	eff_nid := len(note_id) > 0 ? note_id : fmt.tprintf("note-%d-%d", diri_now_unix(), app.next_note_seq)
	proj := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		proj = sidebar_group_path(&app.groups[gidx])
	}

	slot := -1
	if select_now {
		for i in 0 ..< MAX_NOTE_SESSIONS {
			if !app.note_used[i] {
				slot = i
				break
			}
		}
	}

	idx := select_now ? alloc_agent_at_front(app) : app.agent_count
	if idx < 0 do return -1
	if !select_now do app.agent_count += 1
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Note_Data{slot = slot >= 0 ? Maybe(int)(slot) : nil},
		group   = gidx,
		sort_ts = select_now ? diri_now_unix() : 0,
	}
	if len(proj) > 0 {
		gn := min(len(proj), len(a.project_path_buf))
		copy(a.project_path_buf[:gn], proj[:gn])
		a.project_path_len = gn
	}
	nd := &a.data.(Note_Data)
	nd.id_len = copy(nd.id_buf[:], eff_nid)
	id_str := fmt.bprintf(a.id_buf[:], "note-%s", eff_nid)
	a.id_len = len(id_str)

	disp_title := len(title_fallback) > 0 ? title_fallback : "Untitled note"
	if slot >= 0 {
		ed := app_note_slot_ensure(app, slot)
		note_editor_open(ed, eff_nid, disp_title, proj)
		app.note_used[slot] = true
		if len(ed.doc.title) > 0 {
			disp_title = ed.doc.title
		}
		if ed.doc.updated_at > a.sort_ts {
			a.sort_ts = ed.doc.updated_at
		}
		a.parent_id_len = set_buf(a.parent_id_buf[:], ed.doc.parent)
		d1_notes_place(app)
	}
	tn := min(len(disp_title), len(a.title_buf))
	copy(a.title_buf[:tn], disp_title[:tn])
	a.title_len = tn

	if select_now {
		expand_project_if_valid(app, gidx)
		if show do select_agent(app, idx)
	}
	return idx
}

hydrate_saved_notes_once :: proc(app: ^App_State) {
	if app == nil || app.notes_hydrated do return
	app.notes_hydrated = true
	sums := notes_list_summaries("", context.temp_allocator, &app.note_sources)
	for s in sums {
		if app.agent_count >= MAX_AGENTS do break
		if find_note_agent_by_id(app, s.id) >= 0 do continue
		if !notes_hydrate_keep(&g_notes_closed, s) do continue // closed or blank (notes_closed.odin)
		if ni := create_note_session(app, note_group_for(app, s.project_path), s.id, note_title_is_default(s.title) ? NOTE_UNTITLED : s.title, false); ni >= 0 {
			a := &app.agents[ni]
			a.sort_ts = s.updated_at // sidebar age + recency order (notes_sidebar.odin)
			a.parent_id_len = set_buf(a.parent_id_buf[:], s.parent)
			if a.group < 0 do a.project_path_len = set_buf(a.project_path_buf[:], s.project_path) // its project may come later
		}
	}
	d1_notes_place(app) // diri1_notes.odin
}

// The project a note belongs to, -1 when it isn't in the sidebar.
note_group_for :: proc(app: ^App_State, path: string) -> int {
	sp := strings.trim_right(path, "/")
	if len(sp) == 0 do return -1
	for gi in 0 ..< app.group_count {
		if strings.trim_right(sidebar_group_path(&app.groups[gi]), "/") == sp do return gi
	}
	return -1
}

create_browser_session :: proc(app: ^App_State, group_idx: int = -2, initial_url: string = "", show := true) -> int {
	if app.agent_count >= MAX_AGENTS do return -1
	slot := -1
	for i in 0 ..< MAX_BROWSER_SESSIONS {
		if !app.browser_used[i] {
			slot = i
			break
		}
	}
	if slot < 0 do return -1

	gidx := group_idx
	if gidx == -2 {
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			gidx = app.agents[app.active_agent].group
		} else {
			gidx = app.new_chat_group
		}
	}
	if gidx >= 0 {
		if app.group_count > 0 do gidx = clamp(gidx, 0, app.group_count - 1)
		else do gidx = -1
	}

	bt := &app.browsers[slot]
	browser_tab_init(bt, initial_url)
	browser_ensure_native(bt) // browser_newtab.odin: a new empty tab has no web view until it navigates
	app.browser_used[slot] = true

	app.next_browser_seq += 1
	idx := alloc_agent_at_front(app)
	if idx < 0 do return -1
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Browser_Data{slot = slot},
		group   = gidx,
		sort_ts = diri_now_unix(),
	}
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		gp := sidebar_group_path(&app.groups[gidx])
		gn := min(len(gp), len(a.project_path_buf))
		copy(a.project_path_buf[:gn], gp[:gn])
		a.project_path_len = gn
	}
	id_str := fmt.bprintf(a.id_buf[:], "browser-%d", app.next_browser_seq)
	a.id_len = len(id_str)
	tbuf: [128]u8
	lbl := browser_tab_display_title(bt, tbuf[:])
	tn := min(len(lbl), len(a.title_buf))
	copy(a.title_buf[:tn], lbl[:tn])
	a.title_len = tn

	expand_project_if_valid(app, gidx)
	if show do select_agent(app, idx)
	return idx
}

browser_apply_toolbar_action :: proc(app: ^App_State, bt: ^Browser_Tab_State, act: Browser_Toolbar_Action, win_w: f32 = 1280.0, win_h: f32 = 800.0) {
	if bt == nil || act == .None do return
	switch act {
	case .None:
	case .Back:
		annot_stop(bt)
		if bt.native_slot >= 0 do diri_os_browser_go_back(bt.native_slot)
	case .Forward:
		annot_stop(bt)
		if bt.native_slot >= 0 do diri_os_browser_go_forward(bt.native_slot)
	case .Reload:
		annot_stop(bt)
		browser_reload(bt) // browser_newtab.odin
	case .Stop:
		if bt.native_slot >= 0 do diri_os_browser_stop(bt.native_slot)
	case .Focus_Url:
		annot_stop(bt)
		browser_tab_begin_url_edit(bt)
	case .Navigate_Url:
		annot_stop(bt)
		nbuf: [BROWSER_URL_MAX]u8
		norm := normalize_browser_url(field_str(&bt.url_field), nbuf[:])
		if len(norm) > 0 {
			n := min(len(norm), len(bt.url_buf))
			copy(bt.url_buf[:n], norm[:n])
			bt.url_len = n
			field_clear(&bt.url_field)
			field_append_text(&bt.url_field, norm, false)
			bt.editing_url = false
			browser_navigate(bt, norm) // browser_newtab.odin
		}
	case .Annotate:
		annot_toggle(app, bt) // browser_annotate.odin
	case .Open_Servers_Menu:
		annot_stop(bt)
		browser_srv_menu_open(app, bt, app.browser_tb_geom.servers_r, win_w, win_h) // browser_servers.odin
	case .Open_Viewport_Menu:
		annot_stop(bt)
		browser_vp_menu_open(app, bt, app.browser_tb_geom.vp_r, win_w, win_h)
	case .Rotate_Viewport:
		if bt.vp_preset != .Fill {
			bt.vp_landscape = !bt.vp_landscape
		}
	case .Open_External:
		u := browser_tab_url(bt)
		if len(u) > 0 {
			cu := strings.clone_to_cstring(u, context.temp_allocator)
			diri_os_open_url(cu)
		}
	case .Open_Suggestion:
		browser_open_suggestion(bt) // browser_newtab.odin
	case .Stop_Server:
		if bt.sug_sel >= 0 && bt.sug_sel < bt.sug_count {
			pid := bt.sug[bt.sug_sel].pid
			if pid > 1 {
				_ = browser_stop_dev_server(pid, browser_tab_project(bt))
			}
		}
	}
}

COMPOSER_MAX_ATTACHMENTS :: 100

// `place`: it also goes in the text at the caret (inline_images.odin). A folder's path is kept with a
// trailing separator ("/" or "\\"): that is how its tile, and the agent, know it is one.
composer_add_attachment :: proc(app: ^App_State, path: string, place := true) -> bool {
	if app == nil || len(path) == 0 || len(app.composer_attachments) >= COMPOSER_MAX_ATTACHMENTS do return false
	p := strings.trim_space(path)
	if len(p) == 0 || p == "/" || p == "\\" do return false
	cp := strings.clone_to_cstring(p, context.temp_allocator)
	probe := diri_os_probe_path(cp)
	if probe < 0 do return false // Missing or iCloud dataless placeholder
	if probe == 2 && !strings.has_suffix(p, "/") && !strings.has_suffix(p, "\\") {
		p = strings.concatenate({p, att_folder_sep(p)}, context.temp_allocator)
	}
	norm := att_path_trim(p)
	for ex in app.composer_attachments {
		if ex == p || att_path_trim(ex) == norm do return false
	}
	append(&app.composer_attachments, strings.clone(p))
	app.composer_att_scroll_y = 1e9 // clamped during draw so newly attached files stay in view
	if place do _ = composer_inline_insert(app, p)
	return true
}

composer_remove_attachment :: proc(app: ^App_State, idx: int) {
	if app == nil || idx < 0 || idx >= len(app.composer_attachments) do return
	delete(app.composer_attachments[idx])
	ordered_remove(&app.composer_attachments, idx)
	if len(app.composer_attachments) == 0 do app.composer_att_scroll_y = 0
	composer_inline_sync(app) // its place in the text goes too
}

composer_clear_attachments :: proc(app: ^App_State) {
	if app == nil do return
	had := len(app.composer_attachments) > 0
	for p in app.composer_attachments do delete(p)
	clear(&app.composer_attachments)
	app.composer_att_scroll_y = 0
	if app == &g_app || had do composer_inline_reset()
}

// Files pasted or picked. Says so when the message can't hold them all; false = there were none to take.
composer_attach_paths :: proc(app: ^App_State, blob: string) -> bool {
	if len(blob) == 0 do return false
	added := composer_attach_files_from_blob(app, blob)
	full := len(app.composer_attachments) >= COMPOSER_MAX_ATTACHMENTS && added < strings.count(strings.trim_space(blob), "\n") + 1
	if full do app_notice(.Attach_Full)
	return full || added > 0
}

composer_attach_files_from_blob :: proc(app: ^App_State, blob: string) -> int {
	added := 0
	rest := blob
	for part in strings.split_iterator(&rest, "\x00") {
		tr := strings.trim_space(part)
		if len(tr) == 0 do continue
		// Also split by newline in case caller returned newline-separated paths
		r2 := tr
		for line in strings.split_lines_iterator(&r2) {
			if composer_add_attachment(app, line) do added += 1
		}
	}
	return added
}

msg_steps_is_open :: proc(m: ^Store_Message, is_live_running: bool) -> bool {
	if m == nil do return false
	if m.steps_user_toggled do return m.steps_expanded
	// Collapsed unless opened (T3 Code): while it runs, the header carries the step in flight.
	return false
}

app_sync_pending_daemon_split :: proc(app: ^App_State) {
	if app == nil do return
	phone_app_tick(app) // phone_app.odin
	agent_panes_tick(app)
}

AGENT_PANE_WAIT_S :: i64(20)

// Panes agents asked for (diri_split_pane, diri_open_browser, notes). Each goes beside the session that asked.
// What the person is looking at and typing in stays; a session that isn't listed yet is waited for.
agent_panes_tick :: proc(app: ^App_State) {
	c := &app.client
	if sb_drag_active(&app.sb_drag) do return // rows hold still under a drag
	for i := 0; i < len(c.pending_splits); {
		r := &c.pending_splits[i]
		idx := find_agent_idx_by_id(app, r.session_id)
		if idx < 0 && diri_now_unix() - r.at < AGENT_PANE_WAIT_S {
			i += 1
			continue
		}
		if idx >= 0 do _ = agent_pane_put(app, idx, agent_pane_anchor(app, r.target_session_id), r.side)
		pending_split_destroy(r)
		ordered_remove(&c.pending_splits, i)
	}
	for len(c.pending_tool_tabs) > 0 {
		r := c.pending_tool_tabs[0]
		ordered_remove(&c.pending_tool_tabs, 0)
		defer pending_tool_tab_destroy(&r)
		anc := agent_pane_anchor(app, r.target_session_id)
		anc_id := anc >= 0 ? strings.clone(agent_id(&app.agents[anc]), context.temp_allocator) : ""
		group := anc >= 0 ? app.agents[anc].group : app.new_chat_group
		idx := -1
		switch target in r.target {
		case Browser_Tab_Req:
			idx = create_browser_session(app, group, target.url, show = false)
			if idx >= 0 && len(r.title) > 0 do ws_set(app.agents[idx].title_buf[:], &app.agents[idx].title_len, r.title)
		case Note_Tab_Req:
			idx = create_note_session(app, group, target.note_id, len(r.title) > 0 ? r.title : "Untitled note", show = false)
		}
		if idx < 0 do continue
		anc = find_agent_idx_by_id(app, anc_id)
		if r.side != .None {
			_ = agent_pane_put(app, idx, anc, r.side)
		} else if is_agent_visible(app, anc) {
			select_agent(app, idx) // a tab of its own, asked for by the session on screen
		}
	}
}

// The session an agent's pane goes beside: the one it named, else the one on screen.
agent_pane_anchor :: proc(app: ^App_State, id: string) -> int {
	if i := find_agent_idx_by_id(app, id); i >= 0 do return i
	return app.active_agent >= 0 && app.active_agent < app.agent_count ? app.active_agent : -1
}

agent_pane_put :: proc(app: ^App_State, idx, anchor: int, side: Split_Drop_Side) -> bool {
	return split_put(app, idx, anchor, side, focus = false)
}

app_initial_term_size :: proc(app: ^App_State) -> (cols, rows: int, measured: bool) {
	if app != nil && app.last_term_vp.w >= 40 && app.last_term_vp.h >= 30 {
		m := term_compute_viewport_metrics(app.last_term_vp)
		return max(10, m.cols), max(4, m.rows), true
	}
	return 96, 30, false
}

ensure_terminal_spawned :: proc(app: ^App_State, idx: int) -> ^Term_Session {
	if idx < 0 || idx >= app.agent_count do return nil
	a := &app.agents[idx]
	td := row_terminal(a)
	if td == nil || td.wt_pending do return nil
	if ts := row_term(app, a); ts != nil do return ts
	if remote_agent_is(a) do return remote_ensure_terminal(app, idx) // remote.odin: attach over the host link

	// Lazy-spawn imported Diri 1.0 TUI session on first click (0 startup PTY explosion, 100% independent of old Diri 1.0!)
	slot := -1
	for i in 0 ..< MAX_TERM_SESSIONS {
		if app.terms[i] == nil {
			slot = i
			break
		}
	}
	if slot < 0 do return nil

	cwd := row_cwd(a)
	if len(cwd) == 0 && a.group >= 0 && a.group < app.group_count && app.groups[a.group].path_len > 0 {
		cwd = sidebar_group_path(&app.groups[a.group])
	}
	cwd = d1_rows_cwd(app, a, cwd) // diri1_rows.odin
	if len(g_open_cwd) > 0 { // open_handler.odin
		cwd = g_open_cwd
		td.cwd_len = copy(td.cwd_buf[:], cwd)
	}
	resume_id := row_resume_id(a)
	if dup_resume_blocks_spawn(app, idx, resume_id) do return nil // dup_resume.odin: one live process per conversation

	if dts := dterm_client_spawn(app, a, cwd, resume_id); dts != nil { // dterm_client.odin: runs in the daemon
		app.terms[slot] = dts
		td.slot = slot
		return dts
	}
	init_cols, init_rows, _ := app_initial_term_size(app)
	ts := term_session_create(init_cols, init_rows, app.dark_mode)
	term_inject_set_owner(ts, agent_id(a), app.client.sock_path) // its agent's Diri tools know this row
	open_argv_attach(ts)
	_, handled, ok := d1_launch(ts, td.agent, cwd, resume_id, dterm_row_meta(app, a)) // diri1_launch.odin
	if !handled do ok = len(resume_id) > 0 ? term_session_spawn_with_resume(ts, td.agent, cwd, resume_id) : term_session_spawn(ts, td.agent, cwd)
	if !ok {
		term_session_destroy(ts)
		return nil
	}
	app.terms[slot] = ts
	td.slot = slot
	return ts
}

// ⌘J (split) / ⇧⌘J: a shell in the current session's folder and project, or in the selected
// project's folder when no session is open. ⌘J adds a pane to the right of the current one; a focused
// ⌘D pane takes the shell whichever key it was.
terminal_open_here :: proc(app: ^App_State, split: bool) -> int {
	anchor := (app.active_agent >= 0 && app.active_agent < app.agent_count) ? app.active_agent : -1
	group := anchor >= 0 ? app.agents[anchor].group : app.new_chat_group
	cwd := (anchor >= 0 && !remote_agent_is(&app.agents[anchor])) ? strings.clone(active_session_cwd(app), context.temp_allocator) : ""
	anchor_id := anchor >= 0 ? strings.clone(agent_id(&app.agents[anchor]), context.temp_allocator) : ""
	draft := split_focused_draft(app)
	if split && draft == 0 && split_full(app) do return -1
	idx := create_terminal_session(app, group, .Shell, cwd)
	if idx < 0 do return -1
	if draft != 0 {
		_ = split_draft_fill(app, draft, idx, keep_words = true)
	} else if split {
		_ = split_put(app, idx, find_agent_idx_by_id(app, anchor_id), .Right)
		feature_tips_mark_used(.Split_Shell)
	}
	return idx
}

// `cwd`: where the shell starts, as is (no new worktree); empty = the project's folder.
create_terminal_session :: proc(app: ^App_State, group_idx: int = -2, agent: Tui_Agent_Kind = .Shell, cwd := "") -> int {
	if app.agent_count >= MAX_AGENTS do return -1
	slot := -1
	for i in 0 ..< MAX_TERM_SESSIONS {
		if app.terms[i] == nil {
			slot = i
			break
		}
	}
	if slot < 0 do return -1

	gidx := group_idx
	if gidx == -2 {
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			gidx = app.agents[app.active_agent].group
		} else {
			gidx = app.new_chat_group
		}
	}
	if gidx >= 0 {
		if app.group_count > 0 {
			gidx = clamp(gidx, 0, app.group_count - 1)
		} else {
			gidx = -1
		}
	}

	base_cwd := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		base_cwd = sidebar_group_path(&app.groups[gidx])
	}
	want_async_wt := false
	want_sandbox := false
	if len(base_cwd) > 0 && len(cwd) == 0 {
		checkout_sync_for_path(&app.checkout, base_cwd)
		if app.checkout.mode == .New_Worktree && app.checkout.is_git_repo {
			want_async_wt = true
		} else if app.checkout.mode == .Sandbox && g_remote.machine == 0 && sandbox_platform_supported() {
			sandbox_ensure_loaded()
			if sp := sandbox_selected_profile(&g_sandbox.cfg); sp != nil {
				want_async_wt = true
				want_sandbox = true
			}
		}
	}

	if want_async_wt {
		idx := alloc_agent_at_front(app)
		if idx < 0 do return -1
		a := &app.agents[idx]
		// 0ms instant tab open: create git worktree (+ optional sandbox) on GCD background queue (zero UI beachball!)
		a^ = Agent_Thread{
			data        = Terminal_Data{agent = agent, wt_pending = true},
			turn        = .Working,
			group       = gidx,
			sort_ts     = diri_now_unix(),
		}
		td := &a.data.(Terminal_Data)
		td.cwd_len = copy(td.cwd_buf[:], base_cwd)
		gn := min(len(base_cwd), len(a.project_path_buf))
		copy(a.project_path_buf[:gn], base_cwd[:gn])
		a.project_path_len = gn
		id_str := term_row_new_id(a) // term_family_app.odin: stable, also the daemon's id for it
		title := tui_agent_display_name(agent)
		tn := min(len(title), len(a.title_buf))
		copy(a.title_buf[:tn], title[:tn])
		a.title_len = tn
		expand_project_if_valid(app, gidx)
		select_agent(app, idx)
		dispatch_async_worktree_term(app, id_str, base_cwd, checkout_selected_branch(&app.checkout), agent, want_sandbox, app.checkout.is_git_repo)
		analytics_record_session(.Terminal, agent)
		return idx
	}

	ts: ^Term_Session
	if len(g_dterm_sock) == 0 { // with a daemon, ensure_terminal_spawned below starts it there
		init_cols, init_rows, _ := app_initial_term_size(app)
		ts = term_session_create(init_cols, init_rows, app.dark_mode)
		open_argv_attach(ts) // open_handler.odin
		if !term_session_spawn(ts, agent, len(g_open_cwd) > 0 ? g_open_cwd : (len(cwd) > 0 ? cwd : base_cwd)) {
			term_session_destroy(ts)
			if agent != .Shell do analytics_usage(.Fail_Terminal)
			return -1
		}
		app.terms[slot] = ts
	}

	idx := alloc_agent_at_front(app)
	if idx < 0 {
		term_session_destroy(ts)
		if ts != nil do app.terms[slot] = nil
		return -1
	}
	a := &app.agents[idx]
	a^ = Agent_Thread{
		data    = Terminal_Data{slot = ts != nil ? Maybe(int)(slot) : nil, agent = agent},
		group   = gidx,
		sort_ts = diri_now_unix(),
	}
	if start := len(cwd) > 0 ? cwd : base_cwd; len(start) > 0 {
		td := &a.data.(Terminal_Data)
		td.cwd_len = copy(td.cwd_buf[:], start)
	}
	if len(base_cwd) > 0 {
		gn := min(len(base_cwd), len(a.project_path_buf))
		copy(a.project_path_buf[:gn], base_cwd[:gn])
		a.project_path_len = gn
	}
	_ = term_row_new_id(a)
	title := tui_agent_display_name(agent)
	tn := min(len(title), len(a.title_buf))
	copy(a.title_buf[:tn], title[:tn])
	a.title_len = tn

	if ts == nil && ensure_terminal_spawned(app, idx) == nil {
		if agent != .Shell do analytics_usage(.Fail_Terminal)
		close_session_at(app, idx, false)
		return -1
	}
	expand_project_if_valid(app, gidx)
	select_agent(app, idx)
	analytics_record_session(.Terminal, agent)
	return idx
}

// Returns milliseconds until the next timer poll is due (0 = none, see term_pump.odin).
poll_all_terminals :: proc(app: ^App_State) -> (next_ms: f64) {
	term_parse_frame_begin() // terminal_pty_read.odin
	defer term_parse_frame_end()
	for ai in 0 ..< app.agent_count {
		a := &app.agents[ai]
		if row_kind(a) != .Terminal || row_dup_pid(a) > 0 do continue
		ts := app_term_for_agent(app, ai)
		if ts == nil do continue
		_ = term_poll_row(app, ai, ts, app.elapsed_sec)
		if d := term_poll_delay_ms(ts, app.elapsed_sec); d > 0 && (next_ms == 0 || d < next_ms) do next_ms = d
	}
	return
}

// One terminal: its output, status and row facts. `now` is the app clock's time (elapsed_sec in a frame).
term_poll_row :: proc(app: ^App_State, ai: int, ts: ^Term_Session, now: f64) -> (got_output: bool) {
	a := &app.agents[ai]
	td := row_terminal(a)
	if td == nil do return
	if ts.dterm do dterm_client_visibility(ts, is_agent_visible(app, ai), now) // dterm_client.odin
	got_output = term_session_poll(ts, now)

	td.agent = ts.agent_kind
	a.turn = ts.status == .Working ? .Working : .Idle
	a.needs_attention = (ts.status == .Needs_Attention)
	if ts.status == .Working {
		td.seen_done = false
		a.unread = .No
	} else if ts.status == .Needs_Attention {
		a.unread = .No
	} else if a.unread != .Marked { // marked unread (status_mark_unread): until the next visit or turn
		if ts.status == .Done && is_agent_visible(app, ai) do td.seen_done = true
		a.unread = ts.status == .Done && !td.seen_done ? .Reply : .No
	}
	if fam_app_note_turn(a, ts) && ts.remote do remote_row_touched(app, a) // term_family_app.odin
	term_names_sync_row(app, ai, a, ts) // program-aware label + icon (terminal_names.odin)
	return
}

select_model_idx :: proc(app: ^App_State, idx: int) {
	cat := model_catalog_slice()
	if len(cat) == 0 do return
	select_model_id(app, cat[clamp(idx, 0, len(cat) - 1)].id)
}

select_model_id :: proc(app: ^App_State, id: string) {
	model_select_id(app, id)
	if daemon_client_connected(&app.client) {
		tid := app_active_thread_id(app)
		if len(tid) > 0 {
			daemon_client_set_thread_model(&app.client, tid, id)
		} else {
			persist_prefs_to_daemon(app)
		}
	}
}

SIDEBAR_TOGGLE_PEEK_DELAY :: 0.18 // dwell on the toggle button before peeking so a normal click doesn't flash peek

toggle_sidebar_side :: proc(app: ^App_State) {
	app.sidebar_side = (app.sidebar_side == .Left) ? .Right : .Left
	app.sidebar_side_sp.target = (app.sidebar_side == .Right) ? 1.0 : 0.0
	app.sidebar_toggle_hov_at = 0
	app.sidebar_peek_suppress = false
	persist_prefs_to_daemon(app)
}

toggle_sidebar_open :: proc(app: ^App_State) {
	app.sidebar_open = !app.sidebar_open
	app.sidebar_open_sp.target = app.sidebar_open ? 1.0 : 0.0
	app.sidebar_peeking = false
	app.sidebar_toggle_hov_at = 0
	if app.sidebar_open {
		app.sidebar_peek_suppress = false
		app.peek_sp = spring_init(0.0)
	} else {
		app.sidebar_peek_suppress = true
		app.peek_sp.target = 0
	}
}

sidebar_peek_near_edge :: proc(side: Sidebar_Side, x, y, width: f32, peek_r: Rect) -> bool {
	if y < peek_r.y || y > peek_r.y + peek_r.h do return false
	return (side == .Left) ? (x >= 0 && x <= 16.0) : (x <= width && x >= width - 16.0)
}

sidebar_peek_grace_rect :: proc(peek_r, sb_toggle_r: Rect) -> Rect {
	top := min(peek_r.y - 14.0, sb_toggle_r.y)
	bottom := peek_r.y + peek_r.h + 12.0
	return Rect{peek_r.x - 14.0, top, peek_r.w + 28.0, bottom - top}
}

sidebar_peek_update_pointer :: proc(app: ^App_State, x, y, width: f32, peek_r, sb_toggle_r: Rect) {
	if app.sidebar_open || layer_blocked(app, .Sidebar_Peek) || rename_active() || app.sbg.up.press {
		app.sidebar_toggle_hov_at = 0
		return
	}
	if x < 0 || y < 0 || x > width {
		app.sidebar_peeking = false
		app.sidebar_peek_suppress = false
		app.sidebar_toggle_hov_at = 0
		app.peek_sp.target = 0
		return
	}
	on_toggle := rect_contains(sb_toggle_r, x, y)
	near_edge := sidebar_peek_near_edge(app.sidebar_side, x, y, width, peek_r)
	if app.sidebar_peek_suppress {
		if !on_toggle && !near_edge {
			app.sidebar_peek_suppress = false
		}
		app.sidebar_toggle_hov_at = 0
		app.peek_sp.target = 0
		return
	}
	if !app.sidebar_peeking {
		if app.mouse_down || app.sidebar_open_sp.value > 0.05 {
			app.sidebar_toggle_hov_at = 0
		} else if near_edge {
			app.sidebar_peeking = true
			app.sidebar_toggle_hov_at = 0
		} else if on_toggle {
			if app.sidebar_toggle_hov_at <= 0 {
				app.sidebar_toggle_hov_at = max(app.elapsed_sec, 0.001)
			}
		} else {
			app.sidebar_toggle_hov_at = 0
		}
	} else {
		app.sidebar_toggle_hov_at = 0
		grace := sidebar_peek_grace_rect(peek_r, sb_toggle_r)
		if !rect_contains(grace, x, y) && !on_toggle {
			app.sidebar_peeking = false
		}
	}
	app.peek_sp.target = app.sidebar_peeking ? 1.0 : 0.0
}

sidebar_peek_tick :: proc(app: ^App_State, sb_toggle_r: Rect) {
	if app.sidebar_open || app.sidebar_peeking || app.sidebar_peek_suppress || layer_blocked(app, .Sidebar_Peek) || rename_active() || app.mouse_down || app.sidebar_open_sp.value > 0.05 {
		app.sidebar_toggle_hov_at = 0
		return
	}
	if app.sidebar_toggle_hov_at <= 0 do return
	if !rect_contains(sb_toggle_r, app.mouse_x, app.mouse_y) {
		app.sidebar_toggle_hov_at = 0
		return
	}
	rem := SIDEBAR_TOGGLE_PEEK_DELAY - (app.elapsed_sec - app.sidebar_toggle_hov_at)
	if rem <= 0 {
		app.sidebar_peeking = true
		app.sidebar_toggle_hov_at = 0
		app.peek_sp.target = 1.0
	} else {
		diri_os_request_render_after(f64(rem) * 1000.0 + 4.0)
	}
}

toggle_dark_mode :: proc(app: ^App_State) {
	if themes_toggle_mode(app) do return // custom / auto themes (themes.odin)
	app.dark_mode = !app.dark_mode
	persist_prefs_to_daemon(app)
}

toggle_full_width :: proc(app: ^App_State) {
	app.full_width = !app.full_width
	app.full_width_sp.target = app.full_width ? 1.0 : 0.0
	persist_prefs_to_daemon(app)
}

// The shared conversation column and the reply indent for the author logo (chat_column.odin).
chat_column_rect :: proc(sheet: Rect, is_home: bool) -> (col_x, col_w, reply_inset: f32) {
	if is_home {
		col_x, col_w = chat_lane_column(sheet.x, sheet.w, CHAT_HOME_COL_MAX, CHAT_COL_MIN, CHAT_COL_MARGIN)
		return
	}
	col_x, col_w = chat_lane_column(sheet.x, sheet.w, CHAT_COL_MAX, CHAT_COL_MIN, CHAT_COL_MARGIN)
	return col_x, col_w, chat_reply_inset(sheet.x, col_x)
}

trigger_overlay_entrance :: proc(app: ^App_State) {
	app.overlay_scale.value = 0.968
	app.overlay_scale.target = 1.0
	app.overlay_scale.vel = 0
}

stop_active_agent :: proc(app: ^App_State) {
	if !daemon_client_connected(&app.client) do return
	tid := app_active_thread_id(app)
	if len(tid) > 0 {
		turn_pages_stop_pressed(tid)
		daemon_client_stop_thread(&app.client, tid)
	}
}

edit_queued_message_in_composer :: proc(app: ^App_State, thread_id: string, qidx: int) -> bool {
	if app == nil || !app.client.has_state || len(thread_id) == 0 do return false
	ti := store_find_thread(&app.client.state, thread_id)
	if ti < 0 do return false
	th := &app.client.state.threads[ti]
	if qidx < 0 || qidx >= len(th.queued) do return false

	q := &th.queued[qidx]
	qid := strings.clone(q.id, context.temp_allocator)
	prompt_copy := strings.clone(prompt_strip_side(q.prompt), context.temp_allocator) // side_panes.odin: sent again if still current

	_ = prompt_stash_save(app) // a draft in the box is kept, not overwritten (prompt_stash.odin)
	queue_edit_begin(thread_id, th.queued[:], qidx) // followup_queue.odin
	// Load queued prompt + attachments back into composer cleanly!
	ask_ui_composer_taken(app) // ask_ui.odin: an open question's card leaves it alone
	composer_load_prompt(app, prompt_copy, q.attachments[:]) // its attachments back in place (inline_images.odin)
	composer_quotes_absorb(app) // its quotes too (composer_quotes.odin)
	if daemon_client_connected(&app.client) && len(qid) > 0 {
		daemon_client_remove_queued(&app.client, thread_id, qid)
	}
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// The folder a message runs in. A chat stays where it started: its worktree, not the project's main
// checkout. The project's folder is for a new chat, or one whose worktree has been removed.
chat_send_cwd :: proc(st: ^Store_Thread, project: string) -> string {
	if st != nil && len(st.cwd) > 0 && (len(st.host) > 0 || os.is_dir(st.cwd)) do return st.cwd
	return project
}

g_send_r: Rect // the send button, for what drives it without a window

send_has_draft :: proc(app: ^App_State) -> bool {
	return app.composer_field.len > 0 || app.composer_field.marked_len > 0 || len(app.composer_attachments) > 0 || g_paste_chips.n > 0 || g_secret_chips.n > 0
}

// The last send from the round button: when and where. Sending empties the box, and an empty box
// over a working agent turns the same button into Stop, so the second click of a double-click on
// Send or Steer landed on Stop and stopped the agent it had just been sent to.
Send_Press :: struct {
	at:   f64, // event_time, 0 = none yet
	x, y: f32,
}
g_send_press: Send_Press

SEND_REPEAT_S  :: 0.5 // a press on Stop this soon after a send, ...
SEND_REPEAT_PX :: 10  // ... and this close to it, is the send's repeat, not a Stop

// Whether a press on Stop at (`t`, `x`, `y`) is the second half of a double-click on the send just
// before it. A later press, one aimed elsewhere, Esc and the stop shortcut all stop at once.
stop_press_repeats_send :: proc(last: Send_Press, t: f64, x, y: f32) -> bool {
	if last.at <= 0 || t < last.at || t - last.at > SEND_REPEAT_S do return false
	dx, dy := x - last.x, y - last.y
	return dx * dx + dy * dy <= SEND_REPEAT_PX * SEND_REPEAT_PX
}

// The round button in the composer: sends, or stops when there is nothing to send. `ev`: the press
// (or, after a pull, the release) that pushed it.
send_btn_act :: proc(app: ^App_State, live: ^Store_Thread, comp: Composer_Send, mods: u32, ev: Event) {
	txt := field_str(&app.composer_field)
	has_draft := send_has_draft(app)
	if (has_draft || cgo_away(app) || cgo_has_notes()) && cgo_enter(app, live, comp, (mods & MOD_CMD) != 0 ? Followup_Mode.Steer : .Queue) { // composer_go.odin
		g_send_press = {event_time(ev), ev.x, ev.y}
	} else if comp.stop && !has_draft { // Stop also stops tagged agents (group_chat.odin)
		if stop_press_repeats_send(g_send_press, event_time(ev), ev.x, ev.y) do return
		stop_active_agent(app)
	} else if len(txt) > 0 || len(app.composer_attachments) > 0 || g_paste_chips.n > 0 || g_secret_chips.n > 0 {
		mode: Maybe(Followup_Mode)
		if (mods & MOD_CMD) != 0 do mode = .Steer
		submit_prompt(app, txt, false, mode)
		g_send_press = {event_time(ev), ev.x, ev.y}
	}
}

submit_prompt :: proc(app: ^App_State, prompt_in_raw: string, open_in_split: bool = false, mode: Maybe(Followup_Mode) = nil) {
	if p := send_instant_find(&app.client, app_active_thread_id(app)); p != nil && p.from_note && p.phase != .Resolved do return
	space_dir := ""
	if app.active_agent < 0 && app.new_chat_group < -2 {
		k := space_draft_index(app.new_chat_group)
		if k < 0 || g_remote.machine != 0 || cloud_chosen(app) || !space_chat_prepare(space_chat_id(k)) {
			space_chat_error(app)
			return
		}
		space_dir = space_chat_path(space_chat_id(k))
	} else if id := space_thread_id(app_active_store_thread(app)); len(id) > 0 && !space_chat_prepare(id) {
		space_chat_error(app)
		return
	}
	prompt_in_raw := prompt_in_raw
	// No daemon yet: a new session waits for it (si_dispatch), anything else stays in the box.
	offline := app.client.expected && !daemon_client_connected(&app.client)
	waiting := app.active_agent >= 0 && send_instant_find(&app.client, app_active_thread_id(app)) != nil // takes follow-ups
	if offline && !waiting && (app.active_agent >= 0 || len(mention_extract_targets(prompt_in_raw, context.temp_allocator)) > 0) do return
	thread_draft_send_begin(app) // thread_drafts.odin
	defer thread_draft_send_end(app)
	fb := field_bytes(&app.composer_field)
	from_box := len(prompt_in_raw) > 0 && len(fb) > 0 && raw_data(prompt_in_raw) == raw_data(fb)
	composer_inline_sync(app)
	if from_box do prompt_in_raw = field_str(&app.composer_field) // the sync may have tidied the box's text in place
	if from_box && msg_edit_waits(app) do return // message_actions.odin
	// Ending an edit below puts the draft back into the box, under a prompt that still points there.
	if g_msg_act.edit_mi >= 0 do prompt_in_raw = strings.clone(prompt_in_raw, context.temp_allocator)
	// An approval note or schedule goes out without this box's attachments: their text names each
	// one by its path (inline_images.odin). An AskUserQuestion answer carries its attachments
	// alongside its exported text (ask_ui.odin).
	with_paths := inline_runes_to_text(prompt_in_raw)
	typed := composer_inline_typed(prompt_in_raw) // without the quoted words
	prompt_in := composer_inline_export(app, prompt_in_raw)
	if ask_ui_intercept_submit(app, prompt_in, with_paths) do return // answers an open agent question (ask_ui.odin)
	if from_box && side_intercept_submit(app, prompt_in) do return // /btw, a question on the side (side_chat.odin)
	if mcpx_intercept_submit(app, prompt_in) do return // /mcp quick-connect palette (mcpx_palette.odin)
	if from_box && ultrareview_intercept_submit(app, prompt_in) do return // Claude asks its price in a terminal (ultrareview.odin)
	if sched_intercept_submit(app, prompt_in_raw) do return // makes a schedule (schedules_ui.odin)
	if from_box && chip_need_stops_send(app, typed) do return // signed out or not installed: the words stay (chip_need.odin)
	if from_box && cloud_submit(app, prompt_in, typed, open_in_split) do return // Runs on: Cloud (remote_cloud.odin)
	pending_links := forge_collect_send_links(prompt_in, context.temp_allocator)
	mentions := mention_extract_targets(cgo_sending() ? uq_typed_lines(typed) : typed, context.temp_allocator) // not quotes
	tid := app.active_agent >= 0 ? app_active_thread_id(app) : ""
	live_now := len(tid) > 0 ? app_active_store_thread(app) : nil
	spec := model_current(app)
	waits := live_now == nil || thread_enter_waits(live_now, spec, send_wants_steer(mode))
	// Chips are consumed below. Only copy them for a normal send or a queued follow-up.
	can_undo := g_msg_act.edit_mi < 0 && len(mentions) == 0 && fam_to(app) < 0 &&
	            (live_now == nil || !live_now.running || waits) && (daemon_client_connected(&app.client) || offline)
	draft: Prompt_Stash_Entry
	if can_undo {
		stash_text_capture(app, &draft, prompt_in_raw)
		stash_parts_capture(&draft, prompt_in_raw)
	}
	defer stash_entry_free(&draft)
	prompt := composer_context_compose(prompt_in) // @thread / @project / #PR / issue refs (composer_context.odin)
	prompt = composer_paste_compose(prompt) // large pasted-text chips (composer_paste.odin)
	prompt = composer_secrets_compose(prompt) // auto-secure secret chips -> path refs (composer_secrets.odin)
	composer_context_clear()
	composer_paste_clear()
	composer_secrets_clear()
	if len(prompt) == 0 && len(app.composer_attachments) > 0 do prompt = "Review the attached files."
	if len(prompt) > 0 && msg_edit_submit(app, prompt) do return // editing a sent prompt (message_actions.odin)
	composer_quotes_clear()
	if len(prompt) == 0 do return
	prompt = side_panes_attach(app, prompt) // what the split shows beside this chat (side_panes.odin)
	launchers_record_use(&app.launchers, "gui:chat")
	analytics_usage(.Message_Chat) // analytics_usage.odin
	split_draft_note_submit(app)
	home_draft_note_start(app)
	g_xm.sent = true // christmas.odin: shakes the snow off
	if daemon_client_connected(&app.client) || offline {
		mid := spec.id
		gidx := app.new_chat_group
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			gidx = app.agents[app.active_agent].group
		}
		base_cwd := ""
		if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
			base_cwd = sidebar_group_path(&app.groups[gidx])
		}
		if len(tid) == 0 && len(base_cwd) > 0 {
			checkout_sync_for_path(&app.checkout, base_cwd)
			if (app.checkout.mode == .New_Worktree || app.checkout.mode == .Sandbox) && app.checkout.is_git_repo && g_remote.machine == 0 {
				// The session shows now; the prompt goes out once the worktree exists (send_instant.odin).
				new_tid := send_instant_start(app, gidx, mid, prompt, base_cwd, app.composer_attachments[:], effort_for_spec(model_spec_by_id(mid)), open_in_split, true)
				if can_undo do undo_send_new(app, new_tid, &draft)
				forge_apply_send_links(app, new_tid, base_cwd, pending_links)
				if !open_in_split do home_send_start(new_tid) // home_send.odin
				chat_follow_jump(&app.chat_follow, &app.chat_scroll, Chat_End{})
				dispatch_async_worktree_chat(app, gidx, mid, prompt, base_cwd, checkout_selected_branch(&app.checkout), new_tid)
				composer_clear_attachments(app)
				field_clear(&app.composer_field)
				app.beh.focused_id = ID_COMPOSER_INPUT
				return
			}
		}

		cwd := chat_send_cwd(live_now, base_cwd)
		if len(space_dir) > 0 do cwd, gidx = space_dir, -1
		if len(mentions) == 0 && fam_submit(app, prompt) do return // family_zoom.odin: for an agent this chat sent
		if len(tid) > 0 && g_fam_page.open do g_fam_page.open = false
		new_tid := ""
		opt_main_too := false
		pre_msg_count := (len(tid) > 0 && live_now != nil) ? len(live_now.messages) : 0
		if len(tid) == 0 && len(mentions) == 0 {
			pw_tid := home_prewarm_take_tid(app)
			new_tid = send_instant_start(app, gidx, mid, prompt, cwd, app.composer_attachments[:], effort_for_spec(model_spec_by_id(mid)), open_in_split, false, remote_chat_target_new(app), pw_tid)
			if can_undo do undo_send_new(app, new_tid, &draft)
			if !open_in_split do home_send_start(new_tid) // home_send.odin
		} else if len(tid) == 0 {
			// Tagging from Home (⌘T): propose the parent id and show the new group chat on Frame 0!
			new_tid = send_instant_start(app, gidx, mid, prompt, cwd, app.composer_attachments[:], effort_for_spec(model_spec_by_id(mid)), open_in_split, true, remote_chat_target_new(app))
			if p := send_instant_find(&app.client, new_tid); p != nil do p.phase = .Sent
			pending_newest_arm(app) // also follow if daemon allocates a different parent id
			_ = group_optimistic_tag(app, new_tid, prompt, app.composer_attachments[:], mentions[:])
			if pi := store_find_thread(&app.client.state, new_tid); pi >= 0 && len(app.client.state.threads[pi].messages) >= 3 {
				// Replace provisional default user+empty reply with the optimistic tagged messages cleanly.
				store_message_destroy(&app.client.state.threads[pi].messages[0])
				store_message_destroy(&app.client.state.threads[pi].messages[1])
				remove_range(&app.client.state.threads[pi].messages, 0, 2)
			}
			if !open_in_split do home_send_start(new_tid)
		} else if len(mentions) > 0 {
			// Instant Frame-0 feedback on @tag: show user bubble + each tagged agent's "•••" block immediately!
			opt_main_too = group_optimistic_tag(app, tid, prompt, app.composer_attachments[:], mentions[:])
			if opt_main_too && app.active_agent >= 0 && app.active_agent < app.agent_count {
				a := &app.agents[app.active_agent]
				if !row_working(a) do a.turn = .Working
				a.unread = .No
			}
			if !open_in_split && split_active_index(app) < 0 && !text_only_atts(prompt, app.composer_attachments[:]) {
				home_send_follow_start(tid, prompt, pre_msg_count)
			}
		} else if app.active_agent >= 0 && app.active_agent < app.agent_count {
			// Optimistically light up the 3x3 matrix loader immediately on send!
			a := &app.agents[app.active_agent]
			if !row_working(a) do a.turn = .Working
			a.unread = .No
		}
		// Sending brings the new message into view, queued or not (chat_follow.odin).
		target_tid := len(tid) > 0 ? tid : new_tid
		forge_apply_send_links(app, target_tid, cwd, pending_links)
		chat_follow_on_send(app, target_tid, pre_msg_count)
		// Check if user @mentioned another agent (iMessage-style multi-agent delegation!)
		if len(mentions) > 0 {
			tgt := mentions[0]
			parent_arg := len(tid) > 0 ? tid : new_tid
			if live_now != nil && !live_now.running do usage_turn_start(parent_arg)
			daemon_client_tag_agent(&app.client, parent_arg, gidx, tgt.id, "user", prompt, cwd, app.composer_attachments[:], group_mention_ids(mentions[:]))
		} else if len(new_tid) > 0 || send_instant_hold_followup(&app.client, tid, prompt) {
			// Already sent by send_instant_start, or held until its worktree exists.
			if p := send_instant_find(&app.client, tid); can_undo && p != nil && len(p.followup_jids) > 0 {
				undo_send_arm(&app.client, tid, p.followup_jids[len(p.followup_jids)-1], &draft, true)
			}
		} else {
			home_prewarm_drop_local(app)
			if live_now != nil && !live_now.running do usage_turn_start(tid) // not one its agent is already on
			spec.effort = chat_effort(live_now, spec)
			sent := daemon_client_send_prompt(&app.client, tid, gidx, mid, prompt, cwd, app.composer_attachments[:], mode, spec.effort, len(tid) == 0 ? remote_chat_target_new(app) : {}, queue_before = queue_edit_take(tid))
			// A follow-up moves to its bubble too, in the chat or among the waiting ones (home_send.odin).
			if len(tid) > 0 && live_now != nil && !open_in_split && split_active_index(app) < 0 && !text_only_atts(prompt, app.composer_attachments[:]) {
				same := 0
				for &q in live_now.queued do if q.prompt == prompt do same += 1
				home_send_follow_start(tid, prompt, len(live_now.messages), same)
			}
			if sent && can_undo && live_now != nil {
				undo_send_arm(&app.client, tid, app.client.sent_jid, &draft, waits)
			}
			if sent && !waits do send_echo_start(&app.client, tid, app.client.sent_jid, prompt, mid, app.composer_attachments[:]) // in this frame
		}
		composer_clear_attachments(app)
		field_clear(&app.composer_field)
		mention_popup_close(&app.mention_popup)
		app.beh.focused_id = ID_COMPOSER_INPUT
		return
	}

	// Unit tests only: an app that runs on a daemon never gets here (Daemon_Client.expected).
	if app.active_agent < 0 {
		if alloc_agent_at_front(app) < 0 do return
		anc := open_in_split ? app.prev_active_agent : -1
		a := &app.agents[0]
		a^ = Agent_Thread{
			group      = app.new_chat_group,
			unread = .Reply,
		}
		tn := min(len(prompt), len(a.title_buf))
		copy(a.title_buf[:tn], prompt[:tn])
		a.title_len = tn
		offline_chat_add(a, prompt)
		if split_draft_claim(app, 0) {
		} else if !split_put(app, 0, anc, .Right) {
			select_agent(app, 0)
		}
	} else if app.active_agent < app.agent_count {
		a := &app.agents[app.active_agent]
		a.unread = .Reply
		offline_chat_add(a, prompt)
	}
	field_clear(&app.composer_field)
	app.beh.focused_id = ID_COMPOSER_INPUT
}

// ── Sidebar Session & Project Reorder / Close / Context Menu Helpers ─────────

// Row `idx` leaves app.agents. The one place that does it, so what is on screen, the splits and their
// scroll positions move together.
agent_row_remove :: proc(app: ^App_State, idx: int) {
	if row_kind(&app.agents[idx]) == .Diff do changes_close(&g_dv)
	shown := split_active_index(app)
	save_current_scroll_positions(app)
	if app.active_agent == idx {
		_ = app_set_active(app, -1)
		app.words_sel = {}
	} else if app.active_agent > idx {
		app.active_agent -= 1
	}
	for i := idx; i < app.agent_count - 1; i += 1 {
		app.agents[i] = app.agents[i + 1]
	}
	app.agent_count -= 1
	split_on_agent_closed(app, idx, shown)
	if sb_drag_is_session(&app.sb_settle) do app.sb_settle = {}
	if sb_drag_is_session(&app.sb_drag) do split_drag_end(app) // the rows under it moved
}

undo_closed_push :: proc(app: ^App_State, e: Closed_Local_Entry, keep_redo := false) {
	if app.undo_closed_count >= MAX_UNDO_CLOSED {
		if !app.undo_closed[0].shelf { // past undoing: now it is gone
			evicted := app.undo_closed[0].agent
			sandbox_on_session_archived(agent_id(&evicted))
			term_row_end(app, &evicted)
		}
		for i in 0 ..< MAX_UNDO_CLOSED - 1 do app.undo_closed[i] = app.undo_closed[i + 1]
		app.undo_closed_count = MAX_UNDO_CLOSED - 1
	}
	app.undo_closed[app.undo_closed_count] = e
	app.undo_closed_count += 1
	if !keep_redo do app.redo_closed_count = 0
}

// The entry ⌘Z would bring this terminal back from; nil when there is none.
undo_closed_terminal :: proc(app: ^App_State, dt: string) -> ^Closed_Local_Entry {
	if len(dt) == 0 do return nil
	for &e in app.undo_closed[:app.undo_closed_count] do if !e.shelf && row_dterm_id(&e.agent) == dt do return &e
	return nil
}

// The next ⌘Z would open chats that are open again already, or gone: nothing left to undo there.
undo_drop_stale :: proc(app: ^App_State) {
	for app.undo_closed_count > 0 {
		e := &app.undo_closed[app.undo_closed_count - 1]
		if !e.shelf do return
		if i := find_agent_idx_by_id(app, agent_id(&e.agent)); i >= 0 && sbg_settled_now(app, i) do return
		app.undo_closed_count -= 1
	}
}

close_session_at :: proc(app: ^App_State, idx: int, record_undo: bool = true) {
	if idx < 0 || idx >= app.agent_count do return
	if remote_on_close(app, idx) && record_undo { // remote.odin: ends it on the host; no undo for it
		close_session_at(app, idx, false)
		return
	}
	record_undo := record_undo && !note_on_close(app, idx) // notes_closed.odin: stays closed; blank ones go to .trash
	if record_undo {
		saved := app.agents[idx]
		saved.turn = .Idle
		undo_closed_push(app, Closed_Local_Entry{orig_idx = idx, agent = saved, split = split_undo_note(app, idx), tick = undo_tick_next(app)})
		dterm_client_mark_closed(app, &saved, true)
	} else if row_kind(&app.agents[idx]) == .Phone {
		row_release(app, &app.agents[idx])
	}
	thread_draft_closed(app, td_key_agent(app, idx), record_undo) // thread_drafts.odin
	if !record_undo {
		sandbox_on_session_archived(agent_id(&app.agents[idx]))
	}
	if daemon_client_connected(&app.client) && row_kind(&app.agents[idx]) == .Chat {
		tid := agent_id(&app.agents[idx])
		if len(tid) == 0 && app.client.has_state && idx < len(app.client.state.threads) {
			tid = app.client.state.threads[idx].id
		}
		p := send_instant_find(&app.client, tid)
		if p != nil && p.not_sent do journal_gui_record_closed(&app.client, tid)
		else if len(tid) > 0 do daemon_client_delete_thread(&app.client, tid)
		send_instant_forget(&app.client, tid)
	}
	agent_row_remove(app, idx)
}

undo_close_session :: proc(app: ^App_State) -> bool {
	undo_drop_stale(app)
	if app.undo_closed_count <= 0 {
		if daemon_client_connected(&app.client) {
			return daemon_client_restore_closed(&app.client)
		}
		return false
	}
	app.undo_closed_count -= 1
	entry := app.undo_closed[app.undo_closed_count]
	if entry.shelf { // back from Closed, where it was
		i := find_agent_idx_by_id(app, agent_id(&entry.agent))
		sbg_put_back(app, i, entry.view, entry.agent.pinned)
		_ = split_undo_restore(app, &entry.split, agent_id(&entry.agent))
		select_agent(app, i)
		redo_closed_push(app, entry)
		return true
	}
	if app.group_count > 0 {
		entry.agent.group = clamp(entry.agent.group, 0, app.group_count - 1)
	}

	if row_kind(&entry.agent) == .Chat {
		if tid := agent_id(&entry.agent); len(tid) > 0 {
			n := min(len(tid), len(app.pending_select_tid_buf))
			copy(app.pending_select_tid_buf[:n], tid[:n])
			app.pending_select_tid_len = n
		}
		if daemon_client_connected(&app.client) {
			daemon_client_restore_closed(&app.client)
		}
	}

	ins := clamp(entry.orig_idx, 0, app.agent_count)
	if app.agent_count < MAX_AGENTS {
		for i := app.agent_count; i > ins; i -= 1 {
			app.agents[i] = app.agents[i - 1]
		}
		app.agents[ins] = entry.agent
		app.agent_count += 1
		dterm_client_mark_closed(app, &app.agents[ins], false)
		if len(row_note_id(&entry.agent)) > 0 do notes_closed_forget(&g_notes_closed, row_note_id(&entry.agent))
		// Shift split indices above insertion point cleanly
		for si in 0 ..< MAX_SPLITS {
			if !app.splits[si].active do continue
			for pi in 0 ..< app.splits[si].pane_count {
				if app.splits[si].panes[pi] >= ins {
					app.splits[si].panes[pi] += 1
				}
			}
		}
		if app.active_agent >= ins {
			app.active_agent += 1
		}
		_ = split_undo_restore(app, &entry.split, agent_id(&entry.agent))
		select_agent(app, ins)
	}

	redo_closed_push(app, Closed_Local_Entry{orig_idx = ins, agent = entry.agent, split = entry.split, split_wait = entry.split.active && row_kind(&entry.agent) == .Chat && daemon_client_connected(&app.client)})
	return true
}

@(private = "file")
redo_closed_push :: proc(app: ^App_State, e: Closed_Local_Entry) {
	if app.redo_closed_count >= MAX_UNDO_CLOSED {
		for i in 0 ..< MAX_UNDO_CLOSED - 1 do app.redo_closed[i] = app.redo_closed[i + 1]
		app.redo_closed_count = MAX_UNDO_CLOSED - 1
	}
	app.redo_closed[app.redo_closed_count] = e
	app.redo_closed_count += 1
}

redo_close_session :: proc(app: ^App_State) -> bool {
	if app.redo_closed_count <= 0 {
		if daemon_client_connected(&app.client) {
			return daemon_client_redo_close(&app.client)
		}
		return false
	}
	app.redo_closed_count -= 1
	entry := app.redo_closed[app.redo_closed_count]
	if entry.shelf {
		i := find_agent_idx_by_id(app, agent_id(&entry.agent))
		if i < 0 || sbg_closed_now(app, i) do return false
		sbc_shelve(app, i, keep_redo = true)
		return true
	}

	target := -1
	if tid := agent_id(&entry.agent); len(tid) > 0 {
		for i in 0 ..< app.agent_count {
			if agent_id(&app.agents[i]) == tid {
				target = i
				break
			}
		}
	}
	if target < 0 && entry.orig_idx >= 0 && entry.orig_idx < app.agent_count {
		target = entry.orig_idx
	}
	if target < 0 do return false
	one: [1]Sbsel_Id
	sbsel_id_set(&one[0], agent_id(&app.agents[target]))
	if sbc_note_running(app, one[:]) { // started since ⌘Z
		sbc_ask_ids(app, one[:])
		return false
	}

	// Push back onto undo stack without wiping redo stack!
	saved := app.agents[target]
	saved.turn = .Idle
	undo_closed_push(app, Closed_Local_Entry{orig_idx = target, agent = saved, split = split_undo_note(app, target), tick = undo_tick_next(app)}, keep_redo = true)
	dterm_client_mark_closed(app, &saved, true)
	thread_draft_closed(app, td_key_agent(app, target), true) // thread_drafts.odin

	if daemon_client_connected(&app.client) && row_kind(&app.agents[target]) == .Chat {
		daemon_client_redo_close(&app.client)
	}
	agent_row_remove(app, target)
	return true
}

// Jump to visible sidebar tab slot (1-based: ⌘1..⌘8, or 9 = last tab!)
select_sidebar_slot :: proc(app: ^App_State, sg: ^Sidebar_Geom, slot_1_based: int) {
	items: [192]Sidebar_Hit_Row
	n := 0
	for ri in 0 ..< sg.row_count {
		k := sg.rows[ri].kind
		if (k == .Agent || k == .Split || k == .Space_Chat) && n < len(items) {
			items[n] = sg.rows[ri]
			n += 1
		}
	}
	if n == 0 do return
	idx := (slot_1_based == 9) ? (n - 1) : (slot_1_based - 1)
	if idx < 0 || idx >= n do return
	row := items[idx]
	if row.kind == .Space_Chat {
		space_agent_select(app, row.agent_idx)
	} else if row.kind == .Split {
		focus_split_pane(app, row.split_idx, -1 - row.agent_idx) // a pane with no session yet
	} else {
		select_agent(app, row.agent_idx)
	}
}

cycle_sidebar_session :: proc(app: ^App_State, sg: ^Sidebar_Geom, dir: int) {
	items: [192]Sidebar_Hit_Row
	n := 0
	cur := -1
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if (row.kind == .Agent || row.kind == .Split || row.kind == .Space_Chat) && n < len(items) {
			if row.kind == .Space_Chat && row.agent_idx < 0 {
				if app.active_agent < 0 && app.new_chat_group == space_chat_draft(g_spaces.shown) do cur = n
			} else if (row.kind == .Agent || row.kind == .Space_Chat) && row.agent_idx == app.active_agent {
				cur = n
			} else if row.kind == .Split {
				if app.active_agent < 0 && split_active_index(app) == row.split_idx && app.splits[row.split_idx].focused == -1 - row.agent_idx do cur = n
			}
			items[n] = row
			n += 1
		}
	}
	if n == 0 do return
	next := (cur < 0) ? (dir > 0 ? 0 : n - 1) : ((cur + dir + n) % n)
	row := items[next]
	if row.kind == .Space_Chat {
		space_agent_select(app, row.agent_idx)
		return
	}
	if row.kind == .Split {
		focus_split_pane(app, row.split_idx, -1 - row.agent_idx) // a pane with no session yet
	} else {
		select_agent(app, row.agent_idx)
	}
	sidebar_reveal(app, app.active_agent)
}

stop_session_at :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	if daemon_client_connected(&app.client) {
		tid := agent_id(&app.agents[idx])
		if len(tid) == 0 && app.client.has_state && idx < len(app.client.state.threads) {
			tid = app.client.state.threads[idx].id
		}
		if len(tid) > 0 {
			turn_pages_stop_pressed(tid)
			daemon_client_stop_thread(&app.client, tid)
		}
	}
	app.agents[idx].turn = .Idle
}

reorder_session_local :: proc(app: ^App_State, src_idx, dst_idx: int, after: bool) -> int {
	if src_idx < 0 || src_idx >= app.agent_count || dst_idx < 0 || dst_idx >= app.agent_count || src_idx == dst_idx do return src_idx
	moved := app.agents[src_idx]
	moved.group = app.agents[dst_idx].group
	if row_kind(&moved) == .Terminal {
		if moved.group >= 0 && moved.group < app.group_count && app.groups[moved.group].path_len > 0 {
			gp := sidebar_group_path(&app.groups[moved.group])
			gn := min(len(gp), len(moved.project_path_buf))
			copy(moved.project_path_buf[:gn], gp[:gn])
			moved.project_path_len = gn
		} else {
			moved.project_path_len = 0
		}
	}
	was_active := (app.active_agent == src_idx)
	active_before := app.active_agent

	for i := src_idx; i < app.agent_count - 1; i += 1 {
		app.agents[i] = app.agents[i + 1]
	}
	new_di := (src_idx < dst_idx) ? (dst_idx - 1) : dst_idx
	ins := after ? (new_di + 1) : new_di
	ins = clamp(ins, 0, app.agent_count - 1)
	for i := app.agent_count - 1; i > ins; i -= 1 {
		app.agents[i] = app.agents[i - 1]
	}
	app.agents[ins] = moved

	if was_active {
		app.active_agent = ins
	} else if active_before >= 0 {
		a_idx := (active_before > src_idx) ? (active_before - 1) : active_before
		if a_idx >= ins {
			a_idx += 1
		}
		app.active_agent = a_idx
	}
	split_on_agent_reordered(app, src_idx, ins)
	return ins
}

reorder_session_to :: proc(app: ^App_State, src_idx, dst_idx: int, after: bool) {
	if src_idx < 0 || src_idx >= app.agent_count || dst_idx < 0 || dst_idx >= app.agent_count || src_idx == dst_idx do return
	if daemon_client_connected(&app.client) {
		src_id := agent_id(&app.agents[src_idx])
		dst_id := agent_id(&app.agents[dst_idx])
		if len(src_id) == 0 && app.client.has_state && src_idx < len(app.client.state.threads) {
			src_id = app.client.state.threads[src_idx].id
		}
		if len(dst_id) == 0 && app.client.has_state && dst_idx < len(app.client.state.threads) {
			dst_id = app.client.state.threads[dst_idx].id
		}
		if len(src_id) > 0 && len(dst_id) > 0 {
			daemon_client_reorder_thread(&app.client, src_id, dst_id, after)
		}
	}
	_ = reorder_session_local(app, src_idx, dst_idx, after)
}

find_sibling_session :: proc(app: ^App_State, idx, dir: int) -> int {
	if idx < 0 || idx >= app.agent_count do return -1
	grp := app.agents[idx].group
	pin := app.agents[idx].pinned
	arch := app.agents[idx].archived
	if dir < 0 {
		for i := idx - 1; i >= 0; i -= 1 {
			if app.agents[i].group == grp && app.agents[i].pinned == pin && app.agents[i].archived == arch do return i
		}
	} else {
		for i := idx + 1; i < app.agent_count; i += 1 {
			if app.agents[i].group == grp && app.agents[i].pinned == pin && app.agents[i].archived == arch do return i
		}
	}
	return -1
}

move_session_in_project :: proc(app: ^App_State, idx, dir: int) {
	sib := find_sibling_session(app, idx, dir)
	if sib >= 0 {
		reorder_session_to(app, idx, sib, dir > 0)
	}
}

reorder_project_group_local :: proc(app: ^App_State, from_idx, to_idx: int) {
	if from_idx < 0 || from_idx >= app.group_count || to_idx < 0 || to_idx >= app.group_count || from_idx == to_idx do return
	moved := app.groups[from_idx]
	if from_idx < to_idx {
		for i in from_idx ..< to_idx {
			app.groups[i] = app.groups[i + 1]
		}
	} else {
		for i := from_idx; i > to_idx; i -= 1 {
			app.groups[i] = app.groups[i - 1]
		}
	}
	app.groups[to_idx] = moved
	follow :: proc(g, from_idx, to_idx: int) -> int {
		if g == from_idx do return to_idx
		if from_idx < to_idx && g > from_idx && g <= to_idx do return g - 1
		if from_idx > to_idx && g >= to_idx && g < from_idx do return g + 1
		return g
	}
	for &a in app.agents[:app.agent_count] do a.group = follow(a.group, from_idx, to_idx)
	for &sp in app.splits do for &g in sp.draft_group[:sp.pane_count] do g = follow(g, from_idx, to_idx) // ⌘D panes
	if app.sb_settle.kind == .Group do app.sb_settle.src_idx = follow(app.sb_settle.src_idx, from_idx, to_idx)
}

reorder_project_group :: proc(app: ^App_State, from_idx, to_idx: int) {
	if from_idx < 0 || from_idx >= app.group_count || to_idx < 0 || to_idx >= app.group_count || from_idx == to_idx do return
	if daemon_client_connected(&app.client) {
		daemon_client_reorder_group(&app.client, from_idx, to_idx)
	}
	reorder_project_group_local(app, from_idx, to_idx)
}

toggle_pin_session :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	a.pinned = !a.pinned
	if a.pinned do a.archived = false
	if daemon_client_connected(&app.client) && row_kind(a) == .Chat {
		tid := agent_id(a)
		if len(tid) > 0 {
			daemon_client_set_thread_flags(&app.client, tid, a.pinned, a.archived)
		}
	}
}

toggle_archive_session :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	a.archived = !a.archived
	if a.archived {
		a.pinned = false
		sandbox_on_session_archived(agent_id(a))
		if si, pi := find_split_for_agent(app, idx); si >= 0 {
			split_remove_pane(app, si, pi)
		}
		if app.active_agent == idx {
			_ = app_set_active(app, -1)
			app.words_sel = {}
		}
	}
	if daemon_client_connected(&app.client) && row_kind(a) == .Chat {
		tid := agent_id(a)
		if len(tid) > 0 {
			daemon_client_set_thread_flags(&app.client, tid, a.pinned, a.archived)
		}
	}
}

close_all_sessions_in_project :: proc(app: ^App_State, gidx: int) -> int {
	if gidx < 0 || gidx >= app.group_count do return 0
	ids: [MAX_AGENTS]Sbsel_Id
	n := 0
	for i in 0 ..< app.agent_count {
		if a := &app.agents[i]; a.group == gidx && !a.archived && len(agent_id(a)) > 0 && !sbg_closed_now(app, i) {
			sbsel_id_set(&ids[n], agent_id(a))
			n += 1
		}
	}
	closed := n > 0 ? sbsel_bulk_close(app, ids[:n]) : 0
	// Rows with no session behind them have nothing to keep.
	next := sbc_next_without_group(app, gidx, keep_drafts = true)
	defer sbc_land(app, &next)
	i := 0
	for i < app.agent_count {
		if app.agents[i].group == gidx && !app.agents[i].archived && len(agent_id(&app.agents[i])) == 0 {
			thread_draft_closed(app, td_key_agent(app, i), true) // thread_drafts.odin
			sandbox_on_session_archived(agent_id(&app.agents[i]))
			row_release(app, &app.agents[i])
			agent_row_remove(app, i)
			closed += 1
		} else {
			i += 1
		}
	}
	return closed
}

remove_project_group :: proc(app: ^App_State, gidx: int) {
	if gidx < 0 || gidx >= app.group_count do return
	spaces_project_gone(sbg_group_key(app, gidx)) // spaces.odin
	next := sbc_next_without_group(app, gidx)
	defer sbc_land(app, &next)
	if daemon_client_connected(&app.client) {
		daemon_client_delete_group(&app.client, gidx)
	}
	i := 0
	for i < app.agent_count {
		if app.agents[i].group == gidx {
			thread_draft_closed(app, td_key_agent(app, i), false) // thread_drafts.odin
			sandbox_on_session_archived(agent_id(&app.agents[i]))
			term_row_end(app, &app.agents[i])
			agent_row_remove(app, i)
		} else {
			if app.agents[i].group > gidx {
				app.agents[i].group -= 1
			}
			i += 1
		}
	}
	changes_own(&app.groups[gidx].long_path,"")
	for j := gidx; j < app.group_count - 1; j += 1 {
		app.groups[j] = app.groups[j + 1]
	}
	app.group_count -= 1
	for &sp in app.splits do for &g in sp.draft_group[:sp.pane_count] { // ⌘D panes keep their project
		if g == gidx do g = -1
		else if g > gidx do g -= 1
	}
}

build_ctx_menu_items :: proc(app: ^App_State, out: ^[CTX_MENU_MAX]Ctx_Menu_Item) -> int {
	n := 0
	switch app.ctx_menu.target_kind {
	case .None:
		return 0
	case .Message:
		return msg_actions_ctx_items(app, out)
	case .File_Link:
		return ctx_file_items(app, out) // file_open.odin
	case .Move_Targets:
		move_ctx_items(app, app.ctx_menu.target_idx, out[:], &n)
		return n
	case .Island:
		return canvas_island_ctx_items(app, out) // canvas_menu.odin
	case .Space_Chat:
		space_chat_menu(app, app.ctx_menu.target_idx, out[:], &n)
	case .Space:
		spaces_own_ctx_items(app, app.ctx_menu.target_idx, out[:], &n) // spaces.odin
	case .Split:
		si := app.ctx_menu.target_idx
		if si < 0 || si >= MAX_SPLITS || !app.splits[si].active do return 0
		split_ctx_items(app, si, app.splits[si].focused, out[:], &n) // split_motion.odin
	case .Split_Whole:
		split_whole_ctx_items(app, app.ctx_menu.target_idx, out[:], &n) // split_motion.odin
	case .Agent:
		idx := app.ctx_menu.target_idx
		if idx < 0 || idx >= app.agent_count do return 0
		if sbsel_ctx_items(app, out, &n) do return n // sidebar_select.odin: a row inside a multi-selection
		a := &app.agents[idx]
		if row_working(a) {
			out[n] = Ctx_Menu_Item{.Stop_Run, tr(app.locale, .Ctx_Stop_Run), false, 0}
			n += 1
		}
		if status_can_mark_unread(app, idx) {
			out[n] = Ctx_Menu_Item{.Mark_Unread, tr(app.locale, .Ctx_Mark_Unread), false, 0}
			n += 1
		}
		if k := space_chat_index(space_row_id(a)); k >= 0 do space_chat_menu(app, k, out[:], &n)
		if !a.archived && a.space_id[0] == 0 {
			out[n] = Ctx_Menu_Item{.Pin_Session, tr(app.locale, a.pinned ? .Ctx_Unpin_Session : .Ctx_Pin_Session), false, 0}
			n += 1
		}
		if len(agent_id(a)) > 0 && (a.space_id[0] == 0 || sbg_closed_now(app, idx)) {
			out[n] = Ctx_Menu_Item{.Rename_Session, tr(app.locale, .Ctx_Rename), false, 0}
			n += 1
		}
		sbg_ctx_items(app, idx, out, &n)
		if chat_project_offered(app, idx) {
			out[n] = {.Move_To_Project, app.ctx_menu.move_projects ? CHAT_PROJECT_LABEL[app.locale] : CHAT_FOLDER_LABEL[app.locale], false, 0}
			n += 1
		}
		move_ctx_items(app, idx, out[:len(out)-1], &n) // leave room for Close
		if si, pi := find_split_for_agent(app, idx); si >= 0 do split_ctx_items(app, si, pi, out[:len(out)-1], &n)
		out[n] = Ctx_Menu_Item{.Close_Session, tr(app.locale, len(agent_id(a)) > 0 && sbg_closed_now(app, idx) ? .Ctx_To_History : .Ctx_Close_Session), true, 0}
		n += 1
	case .Group:
		gidx := app.ctx_menu.target_idx
		if gidx < 0 || gidx >= app.group_count do return 0
		out[n] = Ctx_Menu_Item{.New_Session, tr(app.locale, .Ctx_New_Session), false, 0}
		n += 1
		out[n] = Ctx_Menu_Item{.New_Terminal, tr(app.locale, .Ctx_New_Terminal), false, 0}
		n += 1
		if spaces_neighbour(app, gidx, -1) >= 0 {
			out[n] = Ctx_Menu_Item{.Move_Up, tr(app.locale, .Ctx_Move_Up), false, 0}
			n += 1
		}
		if spaces_neighbour(app, gidx, 1) >= 0 {
			out[n] = Ctx_Menu_Item{.Move_Down, tr(app.locale, .Ctx_Move_Down), false, 0}
			n += 1
		}
		has_sessions := false
		for i in 0 ..< app.agent_count {
			if app.agents[i].group == gidx && !app.agents[i].archived && !sbg_closed_now(app, i) {
				has_sessions = true
				break
			}
		}
		spaces_ctx_items(app, gidx, out[:], &n) // spaces.odin
		if has_sessions {
			out[n] = Ctx_Menu_Item{.Close_All_Sessions, tr(app.locale, .Ctx_Close_All_Sessions), true, 0}
			n += 1
		}
		if sbo_group_is_ordered(app, gidx) {
			out[n] = Ctx_Menu_Item{.Sort_By_Latest, SBO_RESET_LABEL[app.locale], false, 0}
			n += 1
		}
		if app.group_count > 1 {
			out[n] = Ctx_Menu_Item{.Remove_Project, tr(app.locale, .Ctx_Remove_Project), true, 0}
			n += 1
		}
	}
	return n
}

execute_ctx_action :: proc(app: ^App_State, act: Ctx_Action, arg := 0) {
	if app.ctx_menu.target_kind == .Island {
		canvas_island_ctx_run(app, act) // canvas_menu.odin
		app.ctx_menu.target_kind = .None
		return
	}
	if app.ctx_menu.target_kind == .Split_Whole {
		split_whole_ctx_run(app, app.ctx_menu.target_idx, act) // split_motion.odin
		app.ctx_menu.target_kind = .None
		return
	}
	if app.ctx_menu.target_kind == .Agent && sbsel_ctx_run(app, act) { // sidebar_select.odin: bulk menu
		app.ctx_menu.target_kind = .None
		return
	}
	switch act {
	case .New_Session:
		if app.ctx_menu.target_kind == .Group {
			start_new_chat_home(app, app.ctx_menu.target_idx)
		}
	case .New_Terminal:
		if app.ctx_menu.target_kind == .Group {
			_ = create_terminal_session(app, app.ctx_menu.target_idx, .Shell)
		}
	case .Pin_Session:
		if app.ctx_menu.target_kind == .Agent {
			toggle_pin_session(app, app.ctx_menu.target_idx)
		}
	case .Move_Up:
		if app.ctx_menu.target_kind == .Agent {
			move_session_in_project(app, app.ctx_menu.target_idx, -1)
		} else if app.ctx_menu.target_kind == .Group {
			reorder_project_group(app, app.ctx_menu.target_idx, spaces_neighbour(app, app.ctx_menu.target_idx, -1))
		}
	case .Move_Down:
		if app.ctx_menu.target_kind == .Agent {
			move_session_in_project(app, app.ctx_menu.target_idx, 1)
		} else if app.ctx_menu.target_kind == .Group {
			reorder_project_group(app, app.ctx_menu.target_idx, spaces_neighbour(app, app.ctx_menu.target_idx, 1))
		}
	case .Mark_Unread:
		if app.ctx_menu.target_kind == .Agent {
			status_mark_unread(app, app.ctx_menu.target_idx)
		}
	case .Rename_Session:
		if app.ctx_menu.target_kind == .Agent do _ = rename_start(app, app.ctx_menu.target_idx)
	case .Settle_Session: // Open again
		if app.ctx_menu.target_kind == .Agent do sbg_reopen(app, app.ctx_menu.target_idx)
	case .Msg_Action_0, .Msg_Action_1, .Msg_Action_2, .Msg_Action_3, .Msg_Action_4, .Msg_Action_5:
		if app.ctx_menu.target_kind == .Message do msg_actions_ctx_run(app, act)
	case .Unarchive_Sessions, .Open_In_Split: // sidebar_select.odin: bulk menu only
	case .Sort_By_Latest:
		if app.ctx_menu.target_kind == .Group do sbo_group_reset(app, app.ctx_menu.target_idx)
	case .Move_Session:
		if app.ctx_menu.target_kind == .Agent || app.ctx_menu.target_kind == .Move_Targets do _ = move_start(app, app.ctx_menu.target_idx, arg)
	case .Move_To_Project:
		if app.ctx_menu.target_kind == .Agent do sbg_open_chat_projects(app, app.ctx_menu.target_idx)
	case .File_Default_App:
		ctx_file_run(app, .Default_App)
	case .File_Reveal:
		ctx_file_run(app, .Reveal)
	case .File_Copy_Path:
		ctx_file_run(app, .Copy_Path)
	case .Open_In_Diff:
		if g_ctx_file_diff.valid {
			diff_view_open_changes_file(
				app,
				g_ctx_file_diff.full_cwd,
				g_ctx_file_diff.full_path,
				g_ctx_file_diff.scope,
			)
			ctx_file_diff_clear()
		}
	case .Stop_Run:
		if app.ctx_menu.target_kind == .Agent {
			stop_session_at(app, app.ctx_menu.target_idx)
		}
	case .Pane_Big, .Pane_Even:
		si, pi := -1, -1
		if app.ctx_menu.target_kind == .Agent do si, pi = find_split_for_agent(app, app.ctx_menu.target_idx)
		else if app.ctx_menu.target_kind == .Split && app.splits[app.ctx_menu.target_idx].active do si, pi = app.ctx_menu.target_idx, app.splits[app.ctx_menu.target_idx].focused
		if si < 0 do break
		if act == .Pane_Even do split_even_at(app, si, -1, pi) // split_motion.odin
		else do split_toggle_big(app, si, pi)
	case .Unsplit_Pane:
		if app.ctx_menu.target_kind == .Split {
			si := app.ctx_menu.target_idx
			if si >= 0 && si < MAX_SPLITS && app.splits[si].active do split_pane_close(app, si, app.splits[si].focused)
		} else if app.ctx_menu.target_kind == .Agent {
			if si, pi := find_split_for_agent(app, app.ctx_menu.target_idx); si >= 0 {
				split_pane_close(app, si, pi)
			}
		}
	case .Close_Session:
		if app.ctx_menu.target_kind == .Agent {
			sbc_close_one(app, app.ctx_menu.target_idx)
		}
	case .Close_All_Sessions:
		if app.ctx_menu.target_kind == .Group {
			g := app.ctx_menu.target_idx
			if !sbc_group_asks(app, g) do _ = close_all_sessions_in_project(app, g)
		}
	case .Remove_Project:
		if app.ctx_menu.target_kind == .Group {
			g := app.ctx_menu.target_idx
			if !sbc_group_asks(app, g, remove = true) do remove_project_group(app, g)
		}
	case .Move_To_Space:
		if app.ctx_menu.target_kind == .Group do spaces_move(app, app.ctx_menu.target_idx, arg)
	case .Space_Chat, .Space_Instructions, .Space_Memory:
		space_chat_action(app, act, arg)
	case .Space_Edit, .Space_New_Session, .Space_Left, .Space_Right, .Space_Merge:
		spaces_ctx_run(app, act, arg)
	case .Settle_Done, .Collapse_Island, .Split_Turn, .Split_Apart: // islands and whole splits only, above
	}
	app.ctx_menu.target_kind = .None
}

// A ⌘K page (agents, hosts, folders) ends with the palette: each of these drops its own when closed.
cmd_pages_drop_closed :: proc(app: ^App_State) {
	_ = agents_page_active(app)
	_ = remote_palette_active(app)
	_ = folder_palette_active(app)
}

build_command_entries :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry) -> int {
	switch cmd_page(&app.beh) {
	case .Agents:  return agents_page_entries(app, query, out)
	case .Hosts:   return remote_palette_entries(app, query, out)
	case .Folders: return folder_palette_entries(app, query, out)
	case .Root:
	}
	n := 0
	actions := [?]struct {
		kind: Cmd_Item_Kind,
		key:  Str_Id,
		sc:   Key_Cmd, // its keys, from keybindings.odin
	}{
		{.New_Chat, .Cmd_New_Chat, .Session_New},
		{.Open_Folder, .Cmd_Open_Folder, .Folder_Open},
		{.New_Terminal, .Cmd_New_Terminal, .Terminal_New_Session},
		{.New_Terminal_Split, .Cmd_New_Terminal_Split, .Terminal_New},
		{.New_Browser, .Launch_Browser, .Browser_New},
		{.New_Phone, .Launch_Phone, .None},
		{.New_Note, .Launch_Notes, .Note_New},
		{.Toggle_Theme, .Cmd_Toggle_Theme, .Theme_Toggle},
		{.Flip_Sidebar, .Cmd_Flip_Sidebar, .Sidebar_Flip},
		{.Show_Canvas, .Cmd_All_Sessions, .Canvas_All},
		{.Open_Settings, .Cmd_Open_Settings, .Settings_Open},
		{.Open_Help, .Cmd_Open_Help, .None},
		{.Import_Diri1, .Cmd_Import_Diri1, .None},
		{.Open_Onboarding, .Cmd_Welcome_Import, .None},
		{.Whats_New, .Whats_New, .None},
	}
	for act in actions {
		if act.kind == .Toggle_Theme do n = spaces_cmd_append(app, query, out, n) // spaces.odin: after the other new ones
		if act.kind == .New_Browser && !HAS_BROWSER do continue
		if act.kind == .New_Phone && !HAS_PHONE_PANE do continue
		if act.kind == .Import_Diri1 && !HAS_DIRI1 do continue
		lbl := tr(app.locale, act.key)
		if contains_ci(lbl, query) && n < len(out) {
			out[n] = Cmd_Entry{kind = act.kind, agent_idx = -1, label = lbl, shortcut = act.sc == .None ? "" : keys_label(act.sc)}
			n += 1
		}
	}
	if lbl := tr(app.locale, .Cmd_Rename_Session); app.active_agent >= 0 && app.active_agent < app.agent_count && !canvas_is_open() && contains_ci(lbl, query) && n < len(out) { // on the canvas: the chosen tile's menu below
		out[n] = Cmd_Entry{kind = .Rename_Session, agent_idx = -1, label = lbl, shortcut = keys_label(.Session_Rename)}
		n += 1
	}
	n = remote_cmd_append(app, query, out, n)
	n = move_cmd_append(app, query, out, n) // machine_move.odin
	n = agents_cmd_append(app, query, out, n)
	n = sched_cmd_append(app, query, out, n)
	n = plugin_cmd_append(query, out, n) // plugin_page.odin
	n = prompt_stash_cmd_append(app, query, out, n) // prompt_stash.odin
	n = privacy_cmd_append(app, query, out, n) // privacy_mode.odin
	if lbl := SS_SETTING[app.locale][0]; contains_ci(lbl, query) && n < len(out) {
		out[n] = Cmd_Entry{kind = .Start_Screensaver, agent_idx = -1, label = lbl}
		n += 1
	}
	n = canvas_cmd_append(app, query, out, n) // canvas_menu.odin
	if lbl := tr(app.locale, .Update_Restart); update_staged() && contains_ci(lbl, query) && n < len(out) {
		out[n] = Cmd_Entry{kind = .Restart_Update, agent_idx = -1, label = lbl}
		n += 1
	}
	if lbl := tr(app.locale, .Updates_Check); contains_ci(lbl, query) && n < len(out) {
		out[n] = Cmd_Entry{kind = .Check_Updates, agent_idx = -1, label = lbl}
		n += 1
	}
	if HAS_VOICE {
		cur_tid := app_active_thread_id(app)
		if len(cur_tid) > 0 && app.voice.speak_mode != .Off {
			if lbl := "Read this chat aloud"; contains_ci(lbl, query) && n < len(out) {
				out[n] = Cmd_Entry{kind = .Toggle_Chat_Speak, agent_idx = -1, label = lbl, shortcut = voice_thread_reads_aloud(&app.voice, cur_tid) ? "On" : "Off"}
				n += 1
			}
		}
		if lbl := "Read replies aloud"; contains_ci(lbl, query) && n < len(out) {
			out[n] = Cmd_Entry{kind = .Toggle_Auto_Speak, agent_idx = -1, label = lbl, shortcut = notify_speak_mode_label(app.locale, app.voice.speak_mode)}
			n += 1
		}
	}
	// Installed TUI agents first (MRU-ordered!), then uninstalled ones!
	inst_tuis: [8]Launcher_Item
	more_tuis: [8]Launcher_Item
	inst_n, more_n := launchers_build_tui_lists(&app.launchers, &inst_tuis, &more_tuis)
	for i in 0 ..< inst_n {
		lbl := fmt.tprintf("%s (terminal)", inst_tuis[i].label)
		if contains_ci(lbl, query) && n < len(out) {
			out[n] = Cmd_Entry{kind = .Launch_Tui, agent_idx = -1, tui_agent = inst_tuis[i].tui_agent, label = lbl}
			n += 1
		}
	}
	for i in 0 ..< more_n {
		lbl := fmt.tprintf("%s (terminal)", more_tuis[i].label)
		if contains_ci(lbl, query) && n < len(out) {
			out[n] = Cmd_Entry{kind = .Launch_Tui, agent_idx = -1, tui_agent = more_tuis[i].tui_agent, label = lbl}
			n += 1
		}
	}
	search_room := search_palette_reserved(query)
	for i in 0 ..< app.agent_count {
		if spaces_on() && spaces_of_agent(app, i) != g_spaces.cur do continue // spaces.odin
		lbl := agent_title(&app.agents[i], app.locale)
		if contains_ci(lbl, query) && n < len(out) - search_room {
			out[n] = Cmd_Entry{kind = .Select_Agent, agent_idx = i, label = lbl}
			n += 1
		}
	}
	n = notes_closed_palette_append(query, out, n, search_room)
	return search_palette_append_entries(app, query, out, n)
}

execute_command :: proc(app: ^App_State, entry: Cmd_Entry, dlg_r, settings_r: Rect, open_in_split: bool = false) {
	switch entry.kind {
	case .Rename_Session:
		_ = rename_start(app, app.active_agent)
	case .New_Chat:
		start_new_chat_home(app)
	case .New_Terminal, .New_Terminal_Split:
		_ = terminal_open_here(app, open_in_split || entry.kind == .New_Terminal_Split)
	case .New_Browser:
		execute_launcher_item(app, Launcher_Item{kind = .Browser, id = "tool:browser"}, -2, open_in_split)
	case .New_Phone:
		execute_launcher_item(app, Launcher_Item{kind = .Phone, id = "tool:phone"}, -2, open_in_split)
	case .New_Note:
		execute_launcher_item(app, Launcher_Item{kind = .Notes, id = "tool:notes"}, -2, open_in_split)
	case .Launch_Tui:
		id := ""
		for sp in TUI_CLI_SPECS {
			if sp.agent == entry.tui_agent {
				id = sp.id
				break
			}
		}
		execute_launcher_item(app, Launcher_Item{kind = .Tui_Agent, tui_agent = entry.tui_agent, id = id}, -2, open_in_split)
	case .Toggle_Theme:
		toggle_dark_mode(app)
	case .Flip_Sidebar:
		toggle_sidebar_side(app)
	case .Open_Settings:
		if behavior_open_overlay(&app.beh, Overlay_Layer{
			id = ID_SETTINGS_DIALOG, kind = .Modal,
			bounds = dlg_r, trigger_bounds = settings_r,
			trigger_id = ID_SETTINGS_TRIG, initial_focus_id = ID_SETTINGS_CLOSE,
			trap_focus = true,
		}) {
			if app.settings_tab == .Help do help_settings_on_open()
			trigger_overlay_entrance(app)
		}
	case .Open_Help:
		help_settings_on_open()
		settings_open_tab(app, .Help, dlg_r, settings_r)
	case .Restart_Update:
		update_note_restart()
	case .Whats_New:
		whats_new_open(app)
	case .Check_Updates:
		settings_open_about(app, dlg_r, settings_r)
		trigger_check_for_updates()
		updater_sync(&app.updater)
	case .Open_Onboarding:
		welcome_open(app, true)
	case .Import_Diri1:
		trigger_bg_diri1_migration()
	case .Toggle_Full_Width:
		toggle_full_width(app)
	case .Select_Agent:
		select_agent(app, entry.agent_idx)
	case .Open_Message:
		search_open_message(app, entry.search_idx)
	case .Resume_Session:
		search_resume_session(app, entry.search_idx)
	case .Open_Folder:
		folder_palette_enter(app, false)
	case .Folder_Path:
		folder_palette_execute(app, entry)
	case .Toggle_Auto_Speak:
		cvoice_cycle_speak_mode(app)
	case .Toggle_Chat_Speak:
		_ = cvoice_toggle_thread_speak(app, app_active_thread_id(app))
	case .Cloud_Here:
		cloud_here(app)
	case .Connect_Host:
		remote_palette_enter(app)
	case .Host_Item:
		remote_palette_execute(app, entry)
	case .Add_Agent:
		agents_page_enter(app)
	case .Agent_Item:
		agents_page_execute(app, entry)
	case .Move_Session:
		_ = move_start(app, entry.agent_idx, entry.search_idx)
	case .Open_Closed_Note:
		notes_reopen_closed(app, entry.search_idx)
	case .Schedule:
		sched_cmd_execute(app, entry)
	case .Plugin:
		plugin_cmd_execute(app, entry, open_in_split)
	case .Show_Canvas:
		canvas_request(.Remembered) // canvas.odin
	case .Canvas_Action:
		canvas_cmd_execute(app, Ctx_Action(entry.search_idx), entry.agent_idx) // canvas_menu.odin
	case .Stash_Draft, .Restore_Stash:
		prompt_stash_cmd_execute(app, entry.kind) // prompt_stash.odin
	case .Toggle_Privacy_Mode:
		privacy_cmd_execute(app) // privacy_mode.odin
	case .Space:
		spaces_cmd_execute(app, entry) // spaces.odin
	case .Start_Screensaver:
		ss_start(&g_ss, ss_now(&g_ss), max(app.win_w, 640), max(app.win_h, 480))
		g_ss.eat_up = true // ignore release of the click/key that triggered it
	}
}

// Nested Settings Select dropdown helpers (supports up to SETTINGS_SELECT_MAX options + keyboard roving + Esc LIFO!)
settings_select_options :: proc(kind: Settings_Select_Kind, loc: Locale, out: ^[SETTINGS_SELECT_MAX]string) -> (count: int, cur_idx: int) {
	switch kind {
	case .None:
		return 0, 0
	case .Sidebar_Side:
		out[0] = tr(loc, .Side_Left)
		out[1] = tr(loc, .Side_Right)
		return 2, g_app.sidebar_side == .Right ? 1 : 0
	case .Language:
		out[0] = tr(loc, .Lang_EN)
		out[1] = tr(loc, .Lang_ES)
		out[2] = tr(loc, .Lang_ZH)
		out[3] = tr(loc, .Lang_JA)
		out[4] = tr(loc, .Lang_KO)
		return len(Locale), int(g_app.locale)
	case .Theme:
		out[0] = tr(loc, .Theme_Light)
		out[1] = tr(loc, .Theme_Dark)
		out[2] = te_tr(loc, .Auto)
		return 3, themes_mode_index(&g_app)
	case .Skin:
		when !ODIN_TEST do skin_plugins_sync()
		builtins := SKIN_BUILTIN_ORDER
		n := len(builtins)
		cur := 0
		for id, i in builtins {
			out[i] = skin_name(id)
			if g_app.skin == id do cur = i
		}
		for &e, i in g_skin_plugins.entries {
			if n >= SETTINGS_SELECT_MAX do break
			out[n] = e.spec.name
			if g_app.skin == .Plugin && g_app.skin_plugin_slot == u16(i + 1) {
				cur = n
			}
			n += 1
		}
		return n, cur
	case .Palette:
		out[0] = tr(loc, .Preset_Neutral)
		out[1] = tr(loc, .Preset_Rose_Pine)
		out[2] = tr(loc, .Preset_Catppuccin)
		out[3] = tr(loc, .Preset_Tokyo_Night)
		out[4] = tr(loc, .Preset_Nord)
		out[5] = tr(loc, .Preset_Gruvbox)
		return 6, int(themes_showing_preset(&g_app))
	case .Surface_Tint:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.tint_surfaces ? 0 : 1
	case .Density:
		out[0] = tr(loc, .Density_Default)
		out[1] = tr(loc, .Density_Compact)
		return 2, g_app.size_tier == .Compact ? 1 : 0
	case .Working_Mark:
		for p in Mark_Pattern do out[int(p)] = mark_pattern_name(p, loc)
		return len(Mark_Pattern), int(g_mark_pattern)
	case .Alerts:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.alerts_on ? 0 : 1
	case .Sounds:
		out[0] = tr(loc, .Val_Subtle)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.sounds_on ? 0 : 1
	case .Auto_Speak:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.voice.auto_speak_enabled ? 0 : 1
	case .Share_Usage:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, analytics_sharing_on() ? 0 : 1
	case .New_Session:
		out[0] = tr(loc, .New_Session_Chat)
		out[1] = tr(loc, .New_Session_Terminal)
		return 2, g_app.start_in_terminal ? 1 : 0
	case .Preferred_Editor:
		return preferred_editor_select_options(loc, out) // workspace_panel.odin
	case .New_Chat_Perm:
		return perm_default_options(&g_app, out) // approvals_ui.odin
	case .Open_At_Login:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, login_switch_is_on() ? 0 : 1
	case .Confirm_Close:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.sbc.confirm ? 0 : 1
	case .Auto_Resume_Turns:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.auto_resume_turns ? 0 : 1
	case .Keep_Awake:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_app.keep_awake ? 0 : 1
	case .Screensaver:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_ss.off ? 1 : 0
	case .Christmas:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_xm.off ? 1 : 0
	case .Surprises:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_sur.off ? 1 : 0
	case .Terminal_Font, .Code_Font:
		return 0, 0 // custom searchable picker (term_font_picker.odin)
	case .Chat_Text_Size:
		cur_i := 1
		for sz, i in CHAT_TEXT_SIZE_ORDER {
			out[i] = chat_text_size_label(sz, loc)
			if sz == g_chat_text_size do cur_i = i
		}
		return len(CHAT_TEXT_SIZE_ORDER), cur_i
	case .Feature_Tips:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, feature_tips_enabled() ? 0 : 1
	case .Privacy_Mode:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, privacy_mode_active() ? 0 : 1
	case .T3_Chats:
		out[0] = tr(loc, .Val_On)
		out[1] = tr(loc, .Val_Off)
		return 2, g_t3.on ? 0 : 1
	}
	return 0, 0
}

apply_settings_select :: proc(app: ^App_State, kind: Settings_Select_Kind, idx: int) {
	switch kind {
	case .None:
	case .Sidebar_Side:
		want := (idx == 1) ? Sidebar_Side.Right : Sidebar_Side.Left
		if want != app.sidebar_side do toggle_sidebar_side(app)
	case .Language:
		if idx >= 0 && idx < len(Locale) do app.locale = Locale(idx)
	case .Theme:
		themes_set_mode_index(app, idx)
	case .Skin:
		builtins := SKIN_BUILTIN_ORDER
		if spaces_skin_pick(app, idx < len(builtins) ? builtins[max(idx, 0)] : .Plugin, u16(max(0, idx - len(builtins) + 1))) do return // spaces.odin
		if idx >= 0 && idx < len(builtins) {
			skin_mark_user_chosen()
			app.skin = builtins[idx]
			app.skin_plugin_len = 0
			app.skin_plugin_slot = 0
			themes_bump()
		} else if idx >= len(builtins) {
			slot := u16(idx - len(builtins) + 1)
			if e := skin_plugin_at(slot); e != nil {
				skin_mark_user_chosen()
				app.skin = .Plugin
				app.skin_plugin_slot = slot
				app.skin_plugin_len = copy(app.skin_plugin_buf[:], e.plugin_id)
				themes_bump()
			}
		}
	case .Palette:
		if idx >= 0 && idx < 6 do themes_select_builtin(app, Theme_Preset(idx))
	case .Surface_Tint:
		app.tint_surfaces = (idx == 0)
	case .Density:
		app.size_tier = (idx == 1) ? .Compact : .Default
	case .Working_Mark:
		if idx >= 0 && idx < len(Mark_Pattern) do g_mark_pattern = Mark_Pattern(idx)
	case .Alerts:
		app.alerts_on = (idx == 0)
	case .Sounds:
		app.sounds_on = (idx == 0)
	case .Auto_Speak:
		if voice_set_auto_speak(&app.voice, idx == 0) do voice_stop_all(&app.voice)
	case .Share_Usage:
		analytics_set_sharing(idx == 0)
		crash_sharing_changed(idx == 0) // crash_reports.odin
		return // analytics.json, not daemon prefs
	case .New_Session:
		app.start_in_terminal = idx == 1
	case .Preferred_Editor:
		preferred_editor_apply_index(idx)
		app.ws_inspect.editor_label_len, app.ws_inspect.editor_app_len, app.ws_inspect.editor_id_len = workspace_detect_editor(app.ws_inspect.editor_label_buf[:], app.ws_inspect.editor_app_buf[:], app.ws_inspect.editor_id_buf[:])
	case .New_Chat_Perm:
		perm_default_apply(app, idx) // approvals_ui.odin
		return // daemon state, not prefs
	case .Open_At_Login:
		login_row_toggle() // macOS's state, not prefs
		return
	case .Confirm_Close:
		app.sbc.confirm = idx == 0
	case .Auto_Resume_Turns:
		app.auto_resume_turns = idx == 0
	case .Keep_Awake:
		app.keep_awake = idx == 0
	case .Screensaver:
		g_ss.off = idx != 0
	case .Christmas:
		g_xm.off = idx != 0
	case .Surprises:
		sur_set_off(idx != 0)
	case .Terminal_Font, .Code_Font:
		return // handled by term_font_picker.odin
	case .Chat_Text_Size:
		if idx >= 0 && idx < len(CHAT_TEXT_SIZE_ORDER) {
			chat_text_size_set(CHAT_TEXT_SIZE_ORDER[idx])
			app.chat_scroll.content_h = 0 // force immediate re-measure on next frame
		}
	case .Feature_Tips:
		feature_tips_set_enabled(idx == 0)
		return // tips.json, not daemon prefs
	case .Privacy_Mode:
		privacy_mode_set(idx == 0)
		return // session-only privacy toggle, never persisted
	case .T3_Chats:
		t3_app_set(app, idx == 0)
		return // t3_import.odin
	}
	persist_prefs_to_daemon(app)
}

Sidebar_Item_Kind :: enum {
	Search,
	New_Chat,
	Agent,
	Split,
	Draft, // home_drafts.odin: a project's "New session" row (agent_idx = draft index)
	Space_Chat, // fixed Space Agent, agent_idx is -1 until the first send
}

// Shared by layout, drawing and hit testing, including during a space transition.
SB_SPACE_ROW :: 2
SB_FIXED_ROWS :: SB_SPACE_ROW + 1

Sidebar_Hit_Row :: struct {
	kind:      Sidebar_Item_Kind,
	agent_idx: int,
	split_idx: int,
	r:         Rect,
}

Sidebar_Geom :: struct {
	bounds:       Rect,
	fixed_r:      Rect, // Search, New and the Space Agent are outside the scrolling list
	list_vp_r:    Rect,
	rows:         [192]Sidebar_Hit_Row,
	row_close_r:  [192]Rect,
	row_count:    int,
	group_hdr_r:  [MAX_GROUPS]Rect,
	group_plus_r: [MAX_GROUPS]Rect,
	group_lbl_y:    [MAX_GROUPS]f32,
	group_end_y:    [MAX_GROUPS]f32,
	group_count:    int,
	archived_hdr_r: Rect,
	archived_count: int,
	footer_r:       Rect,
	usage_r:      Rect,
	settings_r:   Rect,
	content_h:    f32,
	sbg:          Sbg_Geom, // sidebar_g.odin
	update_r:     Rect, // update_ready.odin: "Update ready", only once one is staged
	mem_r:        Rect, // memory_pressure.odin: only while memory is low
	spaces_r:     Rect, // spaces.odin: only with more than one
}

// Today's cost, without the tokens.
usage_cost_word :: proc(app: ^App_State) -> string {
	l := usage_summary_label(&app.usage_today)
	if i := strings.index(l, " ·"); i >= 0 do return l[:i]
	return l
}

// Reusable geometry for BOTH pinned sidebar AND floating peek-on-hover sidebar!
compute_sidebar_geom_in_box :: proc(app: ^App_State, content_x, top_y, full_w, box_y, box_h: f32, clip_r: Rect, again := false) -> Sidebar_Geom {
	sg: Sidebar_Geom
	sg.bounds = Rect{content_x, box_y, full_w, box_h}
	if clip_r.w < 1.0 do return sg

	sm := size_metrics(app.size_tier)
	pad_x := SBG_MARGIN
	inner_x := content_x + pad_x
	inner_w := max(80.0, full_w - pad_x * 2)

	footer_h: f32 = 46.0
	sg.footer_r = Rect{content_x, box_y + box_h - footer_h, full_w, footer_h}
	btn_sz: f32 = 28.0
	fy := sg.footer_r.y + (footer_h - btn_sz) * 0.5
	sg.settings_r = Rect{inner_x + inner_w - btn_sz, fy, btn_sz, btn_sz}
	sg.usage_r = Rect{inner_x, fy, max(60.0, sg.settings_r.x - inner_x - 8.0), btn_sz}
	mem_pressure_layout(&sg) // memory_pressure.odin
	update_note_layout(&sg, app.locale) // update_ready.odin
	spaces_layout(&sg, inner_x, measure_text(usage_cost_word(app), sm.cap_pt, .Mono)) // spaces.odin

	bottom := sg.footer_r.y - 4 - max(update_note_list_inset(), feature_tips_list_inset())
	room := max(0, bottom - top_y)
	// Leave room for at least one scrolling row and the Closed shelf in short windows.
	step := min(sm.row_h + 2, max(24, (room - 84) / 3))
	header_h := min(room, 3 * step + 12)
	sg.fixed_r = {clip_r.x, top_y, clip_r.w, header_h}
	sg.list_vp_r = {clip_r.x, top_y + header_h, clip_r.w, room - header_h}
	for kind, i in ([SB_FIXED_ROWS]Sidebar_Item_Kind{.Search, .New_Chat, .Space_Chat}) {
		y := top_y + f32(i) * step + (i == SB_SPACE_ROW ? 8 : 0)
		sg.rows[i] = {kind, -1, -1, {inner_x, y, inner_w, step - 2}}
		sg.row_count += 1
	}

	barred := app.sidebar_scroll.content_h > sg.list_vp_r.h + 1.0
	if barred do inner_w = max(80.0, inner_w - skin_list_bar_w())
	list_top := sg.list_vp_r.y
	y := sbg_layout(app, &sg, inner_x, inner_w, list_top + 10 - scroll_shown(&app.sidebar_scroll), list_top, sm.row_h, sm.row_h + 2)
	sg.content_h = y + scroll_shown(&app.sidebar_scroll) - list_top
	if !again && barred != (sg.content_h > sg.list_vp_r.h + 1.0) && skin_list_bar_w() > 0 {
		app.sidebar_scroll.content_h = sg.content_h
		return compute_sidebar_geom_in_box(app, content_x, top_y, full_w, box_y, box_h, clip_r, again = true)
	}
	return sg
}

sidebar_find_agent_rect :: proc(sg: ^Sidebar_Geom, agent_idx: int) -> (Rect, bool) {
	for ri in 0 ..< sg.row_count {
		if (sg.rows[ri].kind == .Agent || sg.rows[ri].kind == .Space_Chat && agent_idx >= 0) && sg.rows[ri].agent_idx == agent_idx {
			return sg.rows[ri].r, true
		}
	}
	return {}, false
}

draw_sidebar_agent_row :: proc(
	dl: ^Draw_List,
	r: Rect,
	a: ^Agent_Thread,
	sel: bool,
	row_hov: bool,
	lifted: f32,
	app: ^App_State,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
) -> bool {
	anim := false
	rad := skin_row_radius(th, r.h * 0.5)
	if lifted > 0.01 {
		if !skin_draw_popover_box(dl, r, th, level = 3, fallback_r = rad, alpha = lifted, shadow_tier = 1) {
			// Dia-style lifted floating pill: soft shadow + elevated glass fill + crisp border!
			sh_a := (th.dark ? f32(0.42) : f32(0.14)) * lifted
			draw_shadow(dl, r, rad, 14.0 * lifted, 5.0 * lifted, Color{0, 0, 0, sh_a})
			surf := surface_color(th, 3)
			fill := Color{
				th.active_fill[0] + (surf[0] - th.active_fill[0]) * lifted,
				th.active_fill[1] + (surf[1] - th.active_fill[1]) * lifted,
				th.active_fill[2] + (surf[2] - th.active_fill[2]) * lifted,
				th.active_fill[3] + (surf[3] - th.active_fill[3]) * lifted,
			}
			bdr := Color{th.border_strong[0], th.border_strong[1], th.border_strong[2], th.border_strong[3] * lifted}
			draw_rect(dl, r, fill, rad, bdr, 1.0)
		}
	} else if sel {
		if !skin_draw_selection_row(dl, skin_list_row_rect(th, r, SBG_MARGIN), rad, th) do draw_rect(dl, r, th.active_fill, rad)
	}
	sel_classic := sel && lifted < 0.01 && skin_has_classic_selection(th)

	icon_cx := r.x + 16.0
	mid_y := r.y + r.h * 0.5
	a_txt_x := r.x + 12.0
	// One leading slot: the unified status indicator wins; identity icons only show when idle.
	if status := resolve_agent_status(a); status != .Idle {
		anim = draw_status_indicator(dl, status, icon_cx, mid_y, th, app.elapsed_sec, sel || lifted > 0.01)
		a_txt_x = r.x + 30.0
	} else {
		icon_col := sel_classic ? skin_selection_fg(th, true, th.text) : ((sel || lifted > 0.01) ? th.text : th.text_muted)
		kind := row_kind(a)
		switch kind {
		case .Chat: // the name alone
		case .Browser:
			draw_browser_agent_icon(dl, app, a, icon_cx, mid_y, sel_classic ? skin_selection_fg(th, true, th.text) : ((sel || lifted > 0.01) ? th.text : th.status_active), 13.0)
		case .Phone:
			draw_phone_pane_icon(dl, icon_cx, mid_y, icon_col, 13.0)
		case .Note:
			draw_notes_icon(dl, icon_cx, mid_y, icon_col, 13.0)
		case .Diff:
			draw_ui_icon(dl, diff_pane_icon(), icon_cx, mid_y, 13.0, icon_col)
		case .Plugin:
			draw_ui_icon(dl, plugin_ui_icon(row_plugin_id(a)), icon_cx, mid_y, 13.0, icon_col)
		case .Terminal:
			term_th := th^
			if sel_classic {
				term_th.dark = true
				term_th.text = skin_selection_fg(th, true, th.text)
			}
			tui_agent_icon_draw(dl, row_term_agent(a), icon_cx, mid_y, icon_col, &term_th)
		}
		if kind != .Chat do a_txt_x = r.x + 30.0
	}

	show_close := row_hov || lifted > 0.15
	show_pin := a.pinned && !show_close
	right_pad: f32 = show_close ? 28.0 : (show_pin ? 26.0 : 12.0)
	// Relative age ("3m", "2h", discovery.odin) from the thread's real updated_at; hover swaps it for the close button.
	age_buf: [16]u8
	age := (!show_close && !show_pin) ? format_relative_age(age_buf[:], diri_now_unix(), a.sort_ts) : ""
	age_pt := sm.cap_pt - 1.0
	if len(age) > 0 do right_pad = 14.0 + age_pt * 2.4 + 6.0 // fixed column: no per-row text measuring
	a_txt_max := max(0, (r.x + r.w - right_pad) - a_txt_x)
	txt_col := sel_classic ? skin_selection_fg(th, true, th.text) : ((sel || lifted > 0.01) ? th.text : (a.archived ? th.text_muted : th.text_secondary))
	draw_text_ellipsized(dl, agent_title(a, app.locale), a_txt_x, r, a_txt_max, sm.body_pt - 0.5, txt_col, .Regular)
	if len(age) > 0 {
		age_col := sel_classic ? skin_selection_sub_fg(th, true, th.text_muted) : th.text_muted
		if !sel_classic do age_col[3] *= 0.8
		draw_text_right(dl, age, r, 14.0, age_pt, age_col, .Regular)
	}

	if show_pin {
		pin_col := sel_classic ? Color{1, 1, 1, 0.88} : th.text_muted
		if !sel_classic do pin_col[3] *= 0.72
		draw_ui_icon(dl, .Pin_02, r.x + r.w - 14.0, mid_y, 11.5, pin_col)
	} else if show_close {
		cr := Rect{r.x + r.w - 24.0, r.y + (r.h - 20.0) * 0.5, 20.0, 20.0}
		c_hov := row_hov && lifted < 0.05 && rect_contains(cr, mx, my)
		skinned_btn := c_hov && skin_draw_button(dl, cr, 4.0, th, .Toolbar_Icon, true, false, -1.0)
		if c_hov && !skinned_btn do draw_rect(dl, cr, th.active_fill, 10.0)
		ic := skinned_btn ? th.text : (sel_classic ? skin_selection_fg(th, true, th.text) : (c_hov ? th.text : th.text_muted))
		if lifted > 0.15 && !row_hov {
			ic[3] *= clamp(lifted, 0.0, 1.0)
		}
		draw_close_icon(dl, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5, ic)
	}
	return anim
}

drag_edge_autoscroll_velocity :: proc(vp: Rect, cursor_y: f32, edge_zone: f32 = 46.0) -> f32 {
	if vp.h <= 10.0 || edge_zone <= 1.0 do return 0.0
	zone := min(edge_zone, vp.h * 0.35)
	if cursor_y < vp.y + zone {
		t := clamp((vp.y + zone - cursor_y) / zone, 0.0, 1.35)
		return -(90.0 + 420.0 * t * t)
	}
	if cursor_y > vp.y + vp.h - zone {
		t := clamp((cursor_y - (vp.y + vp.h - zone)) / zone, 0.0, 1.35)
		return 90.0 + 420.0 * t * t
	}
	return 0.0
}

sidebar_drag_update_position :: proc(
	app: ^App_State,
	sg: ^Sidebar_Geom,
	lay: Shell_Layout,
	peek_r: Rect,
	height: f32,
	px, py: f32,
) {
	app.sb_drag.cur_x = app.sb_drag.base_x + rubber_band_offset(px - app.sb_drag.start_x, 8.0)
	raw_y := py - app.sb_drag.grab_dy

	if sb_drag_is_session(&app.sb_drag) {
		sbg_drag_follow(app, sg, raw_y)
		if chat_project_hover(app, sg, px, py) do return
		if sbo_drag(app, sg) { // sidebar_order.odin: the others made room
			sg^ = app.sidebar_open ? compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r) : compute_sidebar_geom_in_box(app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
		}
	} else if sb_drag_is_group(&app.sb_drag) && sg.group_count > 0 {
		min_y := sg.group_lbl_y[0]
		max_y := max(min_y, sg.group_end_y[sg.group_count - 1] - app.sb_drag.block_h)
		app.sb_drag.cur_y = rubber_band_axis(raw_y, min_y, max_y, 0.22)

		for _ in 0 ..< MAX_GROUPS {
			swapped := false
			si := app.sb_drag.src_idx
			if si > 0 {
				prev := si - 1
				prev_mid := (sg.group_lbl_y[prev] + sg.group_end_y[prev]) * 0.5
				if app.sb_drag.cur_y < prev_mid {
					prev_old_y := sg.group_lbl_y[prev]
					reorder_project_group_local(app, si, prev)
					app.sb_drag.src_idx = prev
					sg^ = app.sidebar_open ? compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r) : compute_sidebar_geom_in_box(app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
					app.groups[prev + 1].y_off_sp.value += prev_old_y - sg.group_lbl_y[prev + 1]
					app.groups[prev + 1].y_off_sp.target = 0
					swapped = true
				}
			}
			if !swapped && si < sg.group_count - 1 {
				next := si + 1
				next_mid := (sg.group_lbl_y[next] + sg.group_end_y[next]) * 0.5
				if app.sb_drag.cur_y + app.sb_drag.block_h > next_mid {
					next_old_y := sg.group_lbl_y[next]
					reorder_project_group_local(app, si, next)
					app.sb_drag.src_idx = next
					sg^ = app.sidebar_open ? compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r) : compute_sidebar_geom_in_box(app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
					app.groups[next - 1].y_off_sp.value += next_old_y - sg.group_lbl_y[next - 1]
					app.groups[next - 1].y_off_sp.target = 0
					swapped = true
				}
			}
			if !swapped do break
		}
	}
}

// Reusable renderer for BOTH pinned sidebar AND floating hover-peek card!
draw_sidebar_contents :: proc(
	dl: ^Draw_List,
	sg: ^Sidebar_Geom,
	app: ^App_State,
	th: ^Theme,
	sm: Size_Metrics,
	mx, my: f32,
	blocked: bool,
	dt: f32,
) -> (fast_anim: bool, ambient_anim: bool) {
	fast_anim = false
	ambient_anim = false
	is_floating := sb_drag_floating(&app.sb_drag)
	page_q0 := dl.count
	{
		vp, fade := sbg_list_clip(app, sg) // sidebar_g.odin: below Closed's name while it stays at the top
		lv_old := clip_push(dl, vp)
		defer dl.clip = lv_old
		sb_fade := dl.fade
		dl.fade = fade
		lmx, lmy := mx, my // the pointer, for the rows
		if !sbg_list_hit(sg, mx, my) || sbu_moving(app) || spaces_moving() || app.sbg.up.press do lmx, lmy = LAYER_AWAY, LAYER_AWAY

		p_th := skin_sidebar_theme(th) // skin_luna.odin
		pth := &p_th
		skin_draw_list_boxes(dl, sg, app, th)
		if !is_floating {
			draw_fluid_hover(dl, &app.sb_hover, th.hover_fill, theme_skin(th).row_radius, list_margin = SBG_MARGIN, list_w = sg.row_count > 0 ? sg.rows[0].r.w : 0, on = pth)
		}
		drop_rows_draw(dl, sg, app, th) // drop_rows.odin
		fx, fy := mx, my
		if !rect_contains(sg.fixed_r, mx, my) || spaces_moving() || sbu_moving(app) || app.sbg.up.press do fx, fy = LAYER_AWAY, LAYER_AWAY
		if sg.fixed_r.h > 0 {
			old_clip, old_fade := dl.clip, dl.fade
			defer dl.clip, dl.fade = old_clip, old_fade
			dl.clip, dl.fade = lv_old, sb_fade
			_ = clip_push(dl, sg.fixed_r)
			if skin_has_ruled_lists(th) {
				bar := sg.fixed_r
				bar.h = sg.rows[1].r.y + sg.rows[1].r.h + 6 - bar.y
				skin_draw_list_bar(dl, bar, th)
			}
			if !is_floating {
				draw_fluid_hover(dl, &app.sb_hover, th.hover_fill, theme_skin(th).row_radius, list_margin = SBG_MARGIN, list_w = sg.rows[0].r.w, on = pth)
			}
			sbg_draw_new_controls(dl, sg, app, th, fx, fy, !blocked && !is_floating)
		}
		fast_anim |= sbd_step(app, sg, mx, my, dt) // sidebar_drop_settle.odin

		// 1. Project folder headers, projects with nothing open, "more" rows, Closed (sidebar_g.odin)
		vp_top := vp.y - 4.0
		vp_bot := vp.y + vp.h + 4.0
		if g := &sg.sbg; !g.closed_bar && !g.closed_stuck && !g.closed_low && !g.closed_moving do sbg_draw_closed(dl, sg, app, th, sm, lmx, lmy, blocked, is_floating)
		sbg_draw_chrome(dl, sg, app, th, sm, lmx, lmy, blocked, is_floating, vp_top, vp_bot)
		sbu_draw_labels(dl, sg, app, pth, sm, vp_top, vp_bot) // sidebar_gather.odin

		for g in sg.sbg.splits[:sg.sbg.split_n] {
			q0 := dl.count
			sbg_draw_split(dl, sg, g, app, th, vp_top, vp_bot) // sidebar_g.odin
			if gone := g.n > 0 ? sg.sbg.meta[g.ri].fade : 0; gone > 0 do arrive_fade_since(dl, q0, 1 - gone) // sidebar_gather.odin
		}

		// 2. Non-dragged rows (gliding smoothly out of the way in real time like Dia!)
		sheet, sheet_fade := sbg_closed_sheet(app, sg)
		for ri in 0 ..< sg.row_count {
			row := sg.rows[ri]
			// Closed on its way: its rows are drawn from its name down, the list's above it.
			in_sheet := sg.sbg.closed_moving && sg.sbg.meta[ri].section == .Settled
			row_clip, row_fade := dl.clip, dl.fade
			defer dl.clip, dl.fade = row_clip, row_fade
			vp_top, vp_bot := vp_top, vp_bot
			lmx, lmy := lmx, lmy
			if ri < SB_FIXED_ROWS {
				lmx, lmy = fx, fy
				dl.clip, dl.fade = lv_old, sb_fade
				_ = clip_push(dl, sg.fixed_r)
				vp_top, vp_bot = sg.fixed_r.y, sg.fixed_r.y + sg.fixed_r.h
			} else if in_sheet {
				dl.clip, dl.fade = lv_old, sheet_fade
				_ = clip_push(dl, sheet)
				vp_top, vp_bot = sheet.y - 4, sheet.y + sheet.h + 4
			}
			icon_cx := row.r.x + 16.0
			mid_y := row.r.y + row.r.h * 0.5
			txt_x := row.r.x + 32.0
			txt_max := max(0, (row.r.x + row.r.w - 12.0) - txt_x)
			switch row.kind {
			case .Search:
				if row.r.y + row.r.h < vp_top || row.r.y > vp_bot do continue
				s_hov := !blocked && !is_floating && rect_contains(row.r, lmx, lmy)
				s_h := min(row.r.h - 4.0, SBG_SCOPE_BTN)
				s_r := skin_sidebar_control_rect(Rect{row.r.x, row.r.y + (row.r.h - s_h) * 0.5, row.r.w, s_h}, th)
				if skin_draw_search_pill(dl, s_r, th, s_hov) {
					draw_search_icon(dl, icon_cx, mid_y, skin_search_icon_color(th))
					draw_text_ellipsized(dl, tr(app.locale, .Search_Row), txt_x, row.r, txt_max, sm.body_pt - 1.0, th.text_muted, .Regular)
				} else {
					draw_search_icon(dl, icon_cx, mid_y, th.text_muted)
					draw_text_ellipsized(dl, tr(app.locale, .Search_Row), txt_x, row.r, txt_max, sm.body_pt - 0.5, th.text_secondary, .Regular)
				}
				tip(row.r, tr(app.locale, .Tip_Search), keys_symbols(.Palette_Open), 0, blocked || is_floating)
			case .New_Chat:
				if row.r.y + row.r.h < vp_top || row.r.y > vp_bot do continue
				new_w := sg.sbg.sched_r.w > 0 ? sg.sbg.sched_r.x - row.r.x - 4.0 : sg.sbg.scope_r.w > 0 ? sg.sbg.scope_r.x - row.r.x - 4.0 : row.r.w
				def_h := min(row.r.h - 4.0, SBG_SCOPE_BTN)
				ny := sg.sbg.scope_r.w > 0 ? sg.sbg.scope_r.y : row.r.y + (row.r.h - def_h) * 0.5
				nh := sg.sbg.scope_r.w > 0 ? sg.sbg.scope_r.h : def_h
				new_btn := Rect{row.r.x, ny, max(44.0, new_w), nh}
				n_hov := !blocked && !is_floating && rect_contains(new_btn, lmx, lmy)
				new_btn = skin_sidebar_control_rect(new_btn, th, sg.sbg.scope_r.w <= 0)
				if skin_draw_button(dl, new_btn, new_btn.h * 0.5, th, .Secondary, n_hov, false, -1.0) {
					draw_plus_icon(dl, icon_cx, new_btn.y + new_btn.h * 0.5, th.text, 4.5)
					draw_text_ellipsized(dl, tr(app.locale, .New_Row), txt_x, row.r, max(0, new_btn.w - 38.0), sm.body_pt - 1.0, th.text, .Regular)
				} else {
					draw_plus_icon(dl, icon_cx, mid_y, th.text_muted, 4.5)
					draw_text_ellipsized(dl, tr(app.locale, .New_Row), txt_x, row.r, txt_max, sm.body_pt - 0.5, th.text_secondary, .Regular)
				}
				tip(Rect{row.r.x, row.r.y, sg.sbg.sched_r.w > 0 ? sg.sbg.sched_r.x - row.r.x : sg.sbg.scope_r.w > 0 ? sg.sbg.scope_r.x - row.r.x : row.r.w, row.r.h}, tr(app.locale, .Tip_New_Session), keys_symbols(.Session_New), 0, blocked || is_floating)
			case .Agent:
				// A first run: rows show top to bottom as the ribbon passes (welcome_arrive.odin).
				ra := arrive_row_alpha(row.agent_idx, row.agent_idx >= 0 && row.agent_idx < app.agent_count ? app.agents[row.agent_idx].group : -1, icon_cx, mid_y, row.r.y + row.r.h > vp_top && row.r.y < vp_bot) * (1 - sg.sbg.meta[ri].fade)
				if ra <= 0.004 do continue
				q0 := dl.count
				ambient_anim |= sbg_draw_agent_row_slot(dl, sg, ri, app, th, sm, lmx, lmy, blocked, is_floating, vp_top, vp_bot)
				arrive_fade_since(dl, q0, ra)
			case .Split:
				if row.r.y + row.r.h < vp_top || row.r.y > vp_bot || split_row_lifted(app, row) do continue
				ambient_anim |= sbg_draw_draft_pane_row(dl, row, sg.sbg.meta[ri], app, th, sm) // sidebar_g.odin
			case .Space_Chat:
				hov := !blocked && !is_floating && rect_contains(row.r, lmx, lmy)
				if idx := row.agent_idx; idx >= 0 && idx < app.agent_count {
					ambient_anim |= sbg_draw_row(dl, row.r, idx, sg.sbg.meta[ri], sg.sbg.act_r[ri], idx == app.active_agent, hov, 0, app, pth, sm, lmx, lmy)
				} else {
					space_chat_draw_empty(dl, app, row.r, th, sm, hov)
				}
			case .Draft:
				if sg.sbg.meta[ri].fade >= 0.99 do continue // sidebar_gather.odin
				home_draft_draw_row(dl, sg, ri, app, th, sm, lmx, lmy, blocked, is_floating, vp_top, vp_bot)
			}
		}
		for g in sg.sbg.splits[:sg.sbg.split_n] { // over the rows: a skin's row light runs under its split's map
			q0 := dl.count
			sbg_draw_split_map(dl, sg, g, app, th, blocked || is_floating ? -1e6 : lmx, lmy, vp_top, vp_bot) // sidebar_g.odin
			if gone := g.n > 0 ? sg.sbg.meta[g.ri].fade : 0; gone > 0 do arrive_fade_since(dl, q0, 1 - gone)
		}
		xm_lights(dl, app, sg, lv_old, th, dt) // christmas.odin
		dl.fade = sb_fade // lifted rows and the scrollbar stay crisp
		// 3. Dia-style lifted floating session (when inside sidebar!) OR floating project group rendered ON TOP!
		//    (When detached past the safe zone, the mini preview card renders at the top layer outside sidebar clip!)
		ambient_anim |= sb_draw_lifted(dl, sg, app, &app.sb_settle, th, sm, mx, my) // sidebar_drag_settle.odin: dragged > settling > rest
		held_q0 := dl.count
		ambient_anim |= sb_draw_lifted(dl, sg, app, &app.sb_drag, th, sm, mx, my)
		if sb_drag_is_group(&app.sb_drag) do arrive_fade_since(dl, held_q0, spaces_block_alpha()) // spaces_drag.odin

		scrollbar_paint(dl, sg.list_vp_r, &app.sidebar_scroll, th)
	}
	sbu_draw_grip(dl, sg, app, th, blocked || is_floating) // sidebar_gather.odin
	if g := &sg.sbg; g.closed_bar || g.closed_stuck || g.closed_low || g.closed_moving do sbg_draw_closed(dl, sg, app, th, sm, mx, my, blocked, is_floating)
	ad_draw_grains(dl, sg, app, th, sm) // archive_dissolve.odin: grains falling into the Closed count
	spaces_draw_page(dl, sg, app, page_q0, th) // spaces.odin

	// Footer: [Today · $XX.XX · X.XM]   [Settings gear] (No placeholder name, no dark mode toggle!)
	list_th := th // what floats over the list keeps the list's ink
	foot_th := skin_footer_theme(th, sg.footer_r) // skin_blades.odin
	th := &foot_th
	if !skin_draw_list_footer(dl, sg.footer_r, SBG_MARGIN, th) {
		_ = skin_draw_groove(dl, sg.footer_r.x + 8.0, sg.footer_r.y, max(0, sg.footer_r.w - 16.0), th)
	}
	u_open := behavior_is_open(&app.beh, ID_USAGE_POPOVER)
	u_hov := !blocked && rect_contains(sg.usage_r, mx, my) && spaces_cost_alpha() >= 1
	if u_hov || u_open {
		if !skin_draw_button(dl, rect_inset(sg.usage_r, 1.0), (sg.usage_r.h - 2.0) * 0.5, th, .Secondary, u_hov, u_open, -1.0) {
			draw_rect(dl, sg.usage_r, th.hover_fill, 10.0)
		}
	}
	today_lbl := tr(app.locale, .Usage_Today)
	val_lbl := usage_summary_label(&app.usage_today)
	ux := sg.usage_r.x + 8.0
	usage_val_c := (u_hov || u_open) ? th.text : th.text_secondary
	usage_q0 := dl.count
	usage_drawn := false
	if spaces_on() && sg.spaces_r.w > 0 { // its amount only, beside the spaces
		if sg.usage_r.w > 0 do draw_text_centered_y(dl, usage_cost_word(app), ux, sg.usage_r, sm.cap_pt, usage_val_c, .Mono)
		usage_drawn = true
	} else {
		usage_drawn = update_note_usage_draw(dl, sg.usage_r, today_lbl, val_lbl, sm.cap_pt, th.text_muted, usage_val_c) // update_ready.odin
	}
	tw_today := measure_text(today_lbl, sm.cap_pt, .Regular)
	if !usage_drawn do draw_text_ellipsized(dl, today_lbl, ux, sg.usage_r, max(24.0, tw_today + 4.0), sm.cap_pt, th.text_muted, .Regular)
	vx := ux + tw_today + 7.0
	vmax := max(0.0, (sg.usage_r.x + sg.usage_r.w - 8.0) - vx)
	if vmax > 16.0 && !usage_drawn {
		draw_text_ellipsized(dl, val_lbl, vx, sg.usage_r, vmax, sm.cap_pt, usage_val_c, .Mono)
	}
	arrive_fade_since(dl, usage_q0, spaces_cost_alpha())
	spaces_draw(dl, sg, app, th, mx, my, blocked || is_floating) // spaces.odin

	set_hov := !blocked && rect_contains(sg.settings_r, mx, my)
	if !skin_draw_button(dl, skin_has_list_boxes(theme_skin(th)) ? rect_inset(sg.settings_r, -1.0) : rect_inset(sg.settings_r, 1.0), 13.0, th, .Secondary, set_hov, false, -1.0) {
		if set_hov do draw_rect(dl, sg.settings_r, th.hover_fill, 14.0)
	}
	draw_gear_icon(dl, sg.settings_r.x + 14, sg.settings_r.y + 14, (set_hov || theme_skin(th).button_style != .Flat) ? th.text : th.text_muted)
	update_note_draw(dl, sg, list_th, app.locale, mx, my, blocked) // update_ready.odin
	feature_tips_draw(dl, sg, app.locale, list_th, mx, my, blocked) // feature_tips.odin
	tip_clear := !update_note_up() // a tooltip here would cover the note's buttons
	mem_pressure_draw_icon(dl, app, sg, th, mx, my, blocked, tip_clear) // memory_pressure.odin
	tip_hov(u_hov && !u_open && tip_clear, sg.usage_r, tr(app.locale, .Tip_Usage))
	tip_hov(set_hov && tip_clear, sg.settings_r, tr(app.locale, .Tip_Settings), keys_symbols(.Settings_Open))
	spaces_draw_chip(dl, sg, app, list_th) // spaces_drag.odin
	return fast_anim, ambient_anim
}

compute_starter_pills :: proc(col_x, col_w, y0: f32, loc: Locale, keys: [4]Str_Id) -> [4]Rect {
	out: [4]Rect
	h: f32 = 32.0
	gap: f32 = 8.0
	ws: [4]f32
	for i in 0 ..< 4 {
		ws[i] = min(col_w * 0.48, measure_text(tr(loc, keys[i]), 12.5, .Regular) + 28.0)
	}
	for row in 0 ..< 2 {
		i0 := row * 2
		i1 := i0 + 1
		row_w := ws[i0] + gap + ws[i1]
		sx := col_x + (col_w - row_w) * 0.5
		ry := y0 + f32(row) * (h + gap)
		out[i0] = Rect{sx, ry, ws[i0], h}
		out[i1] = Rect{sx + ws[i0] + gap, ry, ws[i1], h}
	}
	return out
}

// 2-Pane Fluid Functionalism Settings Dialog Geometry (up to 4 clean rows per tab!)
Settings_Geom :: struct {
	dlg_r:       Rect,
	rail_r:      Rect,
	pane_r:      Rect,
	close_r:     Rect,
	nav_rects:   [Settings_Tab]Rect,
	row_sel_r:   [16]Rect,
	row_y:       [16]f32,
	row_h:       [16]f32,
	row_kinds:   [16]Settings_Select_Kind,
	row_count:   int,
	rows_end_y:  f32,
}

SETTINGS_RAIL_W :: f32(216.0)

settings_dialog_rect :: proc(width, height: f32) -> Rect {
	w := min(width - 64.0, 960.0)
	h := min(height - 64.0, 656.0)
	return Rect{(width - w) * 0.5, (height - h) * 0.5, w, h}
}

// What a frame needs of it: everything while Settings is open, else only where the dialog will open.
settings_geom_frame :: proc(app: ^App_State, width, height: f32) -> Settings_Geom {
	if behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) do return compute_settings_geom(app, width, height)
	settings_sub_sync(app) // settings_simple.odin: a page's view ends with the dialog
	return Settings_Geom{dlg_r = settings_dialog_rect(width, height)}
}

compute_settings_geom :: proc(app: ^App_State, width, height: f32) -> Settings_Geom {
	sg: Settings_Geom
	sg.dlg_r = settings_dialog_rect(width, height)
	w, h := sg.dlg_r.w, sg.dlg_r.h
	rail_w := SETTINGS_RAIL_W
	sg.rail_r = Rect{sg.dlg_r.x, sg.dlg_r.y, rail_w, h}
	sg.pane_r = Rect{sg.dlg_r.x + rail_w, sg.dlg_r.y, max(0, w - rail_w), h}
	_, hdr_dy := skin_dialog_header(active_skin_spec())
	sg.close_r = skin_dialog_close_rect(sg.dlg_r, Rect{sg.dlg_r.x + w - 40, sg.dlg_r.y + 16 + hdr_dy, 26, 26})

	// In a short window the rows close up, so the last page can always be reached.
	tabs := 0
	for tab in Settings_Tab do tabs += int(settings_tab_here(tab))
	pitch := min(36, (h - 60 - hdr_dy - 12) / f32(tabs))
	nav_h := pitch - (pitch < 30 ? 1 : 4)
	for tab in Settings_Tab {
		if !settings_tab_here(tab) do continue
		ny := sg.rail_r.y + 60 + hdr_dy + f32(settings_nav_pos(tab)) * pitch
		if tab == .Help do ny = max(ny, sg.rail_r.y + h - 16 - nav_h)
		sg.nav_rects[tab] = Rect{sg.rail_r.x + 12, ny, rail_w - 24, nav_h}
	}

	sel_w: f32 = 172.0
	sel_h: f32 = 34.0
	sel_x := sg.pane_r.x + sg.pane_r.w - 28 - sel_w

	settings_sub_sync(app) // settings_simple.odin
	switch app.settings_tab {
	case .General:
		if g_set_gen.sub != .None do break // Always allowed / Worktree cleanup: settings_simple.odin
		general := [?]Settings_Select_Kind{.Language, .New_Session, .Preferred_Editor, .New_Chat_Perm, .Auto_Resume_Turns, .Keep_Awake, .Confirm_Close, .Feature_Tips, .Privacy_Mode, .T3_Chats}
		for k in general {
			if k == .T3_Chats && !t3_setting_shown() do continue // t3_import.odin
			if k == .Keep_Awake && !HAS_KEEP_AWAKE do continue // nothing to hold on Linux yet (keep_awake.odin)
			sg.row_kinds[sg.row_count] = k
			sg.row_count += 1
		}
		when HAS_CRASHES {
			sg.row_kinds[sg.row_count] = .Share_Usage
			sg.row_count += 1
		}
		when HAS_LOGIN_ITEMS {
			sg.row_kinds[sg.row_count] = .Open_At_Login
			sg.row_count += 1
		}
	case .Appearance:
		sg.row_kinds[0] = .Skin
		sg.row_count = 1
		// Full-palette OS skins (e.g. Mac OS X Aqua, Win95, System 1) own their colors & chrome,
		// so hide the Modern Mode / Color theme / Tint surfaces controls while one is active.
		if !app_skin_spec(app).owns_palette {
			sg.row_kinds[sg.row_count] = .Theme; sg.row_count += 1
			sg.row_kinds[sg.row_count] = .Palette; sg.row_count += 1
			sg.row_kinds[sg.row_count] = .Surface_Tint; sg.row_count += 1
		}
		appearance_rest := [?]Settings_Select_Kind{.Density, .Chat_Text_Size, .Code_Font, .Terminal_Font, .Working_Mark, .Sidebar_Side, .Screensaver}
		for k in appearance_rest {
			sg.row_kinds[sg.row_count] = k
			sg.row_count += 1
		}
		if diri_os_surprise_can() { // surprise.odin
			sg.row_kinds[sg.row_count] = .Surprises
			sg.row_count += 1
		}
		if xm_in_season() { // christmas.odin: that week only
			sg.row_kinds[sg.row_count] = .Christmas
			sg.row_count += 1
		}
	case .Usage, .Events, .Notifications, .About, .Hosts, .Accounts, .Phone, .Computer_Use, .Keyboard, .Mcp, .Sandboxes, .Plugins, .Help:
		sg.row_count = 0 // pages of their own (settings_tabs.odin)
	}
	cur_y := settings_rows_y(app, sg.pane_r)
	for i in 0 ..< len(sg.row_sel_r) {
		rk := i < sg.row_count ? sg.row_kinds[i] : Settings_Select_Kind.None
		rh := i < sg.row_count ? settings_row_pitch_for(app, app.settings_tab, rk) : settings_row_pitch(app.settings_tab)
		has_sub := i < sg.row_count && len(settings_row_subtitle(app, rk)) > 0
		ctrl_h := has_sub ? f32(48.0) : sel_h
		sg.row_y[i] = cur_y
		sg.row_h[i] = rh
		sg.row_sel_r[i] = Rect{sel_x, cur_y, sel_w, ctrl_h}
		cur_y += rh
		if i == sg.row_count - 1 do sg.rows_end_y = cur_y
	}
	if sg.row_count == 0 do sg.rows_end_y = settings_rows_y(app, sg.pane_r)
	settings_simplify_geom(&sg)
	return sg
}

// Height of one message, with the same spacing the chat draws it in, and where its text starts in it.
// A chat in a split is drawn like the single one (chat_stream.odin), so it is measured the same way.
measure_chat_message :: proc(live: ^Store_Thread, mi: int, col_w: f32, sm: Size_Metrics, th: ^Theme, reply_inset: f32, grp_live: int) -> (cy, text_y: f32) {
	rw := col_w - reply_inset // reply content width
	m := &live.messages[mi]
	media := g_media
	defer g_media = media
	g_media = media_chat(live) // media_paths.odin
	if m.from_user {
		note_bubble_begin(&g_app, live, mi)
		defer g_note_run = {}
		u_att_h, u_bub_h, _, _ := chat_user_block_h(m, col_w, sm.body_pt) // msg_header.odin
		return u_att_h + u_bub_h + USER_TURN_GAP + setup_cards_height_after_msg(live, mi, rw), 0
	}
	m_live := mi == grp_live // the drawing's rule: a tagged agent's reply under it is not the running one (group_chat.odin)
	r_live := m_live || m.mention.pending
	paged := turn_pages_on(live, mi) // turn_pages.odin
	headed := !paged && len(m.steps) == 0 && turn_pages_head_only(m)
	cy += chat_reply_pre_h(m, reply_head_kind(live.messages[:], mi, live.model_id), paged || headed || len(m.steps) > 0) // msg_header.odin
	if m.mention.is_cross_agent && len(m.mention.reply_to_sender) > 0 && !group_is_block(m) {
		cy += 26.0
	}
	if m.mention.pending || m.mention.failed do cy += group_block_measure_h(&g_app, m, rw, sm, th) // group_chat_view.odin
	psteps, pmetas := subagents_parent_steps_meta(m, live.id, mi) // subagents.odin
	ps_n := len(psteps)
	if paged {
		cy += turn_pages_h()
	} else if headed {
		cy += WL_HEAD_H + TP_DONE_GAP
	} else if ps_n > 0 {
		is_open := msg_steps_is_open(m, m_live)
		wsm := sub_slot(subagent_msg_key(live.id, mi), false)
		psteps = ask_label_steps(m, psteps, wsm != nil ? wsm.parent_src[:] : nil, g_app.locale) // ask_ui.odin
		wa := Work_Log_Args{
			running = m_live, expanded = is_open,
			locale = g_app.locale,
			thread_id = live.id, msg_idx = mi, cwd = live.cwd,
			open_steps = wsm != nil ? wsm.open_steps[:] : nil,
			src_map = wsm != nil ? wsm.parent_src[:] : nil,
			folds = !m_live && turn_pages_folds(m),
		}
		sh, _, _ := measure_work_log(psteps, pmetas, rw, wa, g_app.size_tier, wsm != nil ? wsm.open_groups[:] : nil) // work_log.odin
		cy += sh + (wa.folds ? turn_open_h(&g_app, live, mi, rw) + TP_DONE_GAP : 10.0)
	}
	cy += subagents_height(m, live.id, mi, 0, cy, rw, thread_subagents_live(live, mi), th)
	pad_t, pad_b: f32
	if len(m.text) > 0 && m.text != STEERED_TEXT && !paged && m.text != TURN_STOPPED_TEXT do pad_t, pad_b = skin_reply_pad(th)
	cy += pad_t
	text_y = cy
	if !turn_pages_folds(m) do cy += turn_stopped_line(nil, m, 0, 0, rw, th, g_app.locale) // turn_pages.odin
	if len(m.text) > 0 && m.text != STEERED_TEXT && !paged && m.text != TURN_STOPPED_TEXT {
		g_code_wrap_text = code_wrap_text_key(live.id, m) // words_code.odin
		cy += words_layout_or_draw_metal(nil, m.text, m_live, 0, cy, rw, sm, th, false, "", "", 0, 0, true) + 8.0
		g_code_wrap_text = 0
	}
	cy += pad_b
	if m_live && mi != len(live.messages) - 1 && !paged && ps_n == 0 do cy += REPLY_THINK_H + 6.0 + 8.0 // its working line, above a tagged agent's reply
	cy += ask_answered_rows(nil, m, 0, cy, rw, th, g_app.locale, true) // ask_ui.odin
	r_ends := reply_run_ends(live.messages[:], mi, live.id, live.model_id, grp_live)
	cy += reply_meta_h(r_live || !r_ends)
	cy += setup_cards_height_after_msg(live, mi, rw) // setup_card.odin
	cy = turn_pages_floor(&g_app, live, mi, cy) // turn_pages.odin
	return
}

measure_chat_content_height :: proc(
	app: ^App_State,
	a: ^Agent_Thread,
	live: ^Store_Thread,
	col_w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	in_split: bool,
	reply_inset: f32 = 0, // chat_column.odin
	cache: ^Chat_Height_Cache = nil, // heights known already (chat_anchor.odin)
	table_wide: Words_Wide = {},
) -> f32 {
	cy: f32 = chat_stream_top(in_split) // chat_stream.odin
	if live != nil {
		n := len(live.messages)
		none: Chat_Height_Cache
		if in_split do turn_pages_pick(live.id) // turn_pages.odin
		cl := chat_lay(cache != nil ? cache : &none, col_w, sm, in_split, reply_inset, table_wide)
		grp_live := group_live_idx(live)
		from := chat_from(live)
		if cache != nil && !in_split && !live.running &&
		   chat_height_cache_fast_ok(cache, from, n, col_w, reply_inset, sm, cache.fast.find_room, table_wide, app.size_tier, app.locale, privacy_mode_active(), app.client.dirty_version, visual_state_rev(), code_wrap_rev(), tool_details_version(live.id), diri_os_image_gen()) {
			cy += cache.fast.total_h
		} else {
			for mi in from ..< n do cy += chat_msg_height(app, live, mi, &cl, grp_live, th).total_h
		}
		grp_inline := grp_live >= 0 && grp_live != n - 1 // its working line is in it (measure_chat_message)
		last_had_steps := n > 0 && grp_live == n - 1 && len(subagents_parent_steps(&live.messages[n - 1], live.id, n - 1)) > 0
		if live.running && !last_had_steps && !grp_inline {
			lm := len(live.messages) > 0 ? &live.messages[len(live.messages) - 1] : nil
			if lm == nil || lm.from_user do cy += reply_head_h(reply_head_for(live.messages[:], live.model_id, live.model_id))
			if turn_pages_on(live, n) do cy += turn_pages_h() // turn_pages.odin
			else if !turn_pages_on(live, n - 1) do cy += REPLY_THINK_H + 6.0
		}
		cy += setup_cards_height_trailing(live, max(60.0, col_w - reply_inset)) // setup_card.odin
		cy += limit_banner_h(live) // usage_limit.odin
		cy += turn_resume_banner_h(app, live, col_w - reply_inset) // turn_resume.odin
		cy += chat_notice_head_h(live) // chat_notice.odin
		cy += chat_error_h(app, live, col_w - reply_inset, sm.body_pt) // chat_error_card.odin
		cy += queue_chat_height(live, col_w, sm.body_pt) // queue_chat.odin
		cy += cgo_room(live.id, from, n) // composer_go.odin: only the chat the box is in has any
	} else if a != nil {
		for &m in row_offline_msgs(a) {
			txt := msg_text(&m, app.locale)
			if m.from_user {
				max_bw := in_split ? min(col_w * 0.80, 420.0) : min(col_w * 0.74, 680.0)
				pad_x: f32 = in_split ? 24.0 : 28.0
				pad_y: f32 = in_split ? 16.0 : 18.0
				gap_y: f32 = in_split ? 14.0 : 16.0
				tw := min(measure_text(txt, sm.body_pt, .Regular), max(60.0, max_bw - pad_x))
				_, th_h := measure_text_wrapped(txt, tw + 1, sm.body_pt, 20.0, .Regular)
				cy += (th_h + pad_y) + gap_y
			} else {
				_, th_h := measure_text_wrapped(txt, col_w, sm.body_pt, 21.0, .Regular)
				cy += th_h + (in_split ? 14.0 : 16.0)
			}
		}
		if row_working(a) do cy += 32.0
	}
	return cy + (in_split ? 12.0 : 24.0)
}

// Single frame callback: events -> springs -> zero-copy translucent Metal quads
app_frame :: proc "c" (
	events: [^]Event,
	event_count: i32,
	width, height, dt_in: f32,
	out_quads: [^]Quad,
	max_quads: i32,
	out_quad_count: ^i32,
	out_bg_rgba: ^[4]f32,
	out_dark_chrome: ^bool,
	out_ime_rect: ^[4]f32,
) -> bool {
	context = runtime.default_context()
	defer {
		when DRAW_STATS do g_frame_temp = int(runtime.global_default_temp_allocator_data.arena.total_used)
		free_all(context.temp_allocator)
	}
	frame_clock_begin(&g_app, frame_time_now()) // frame_clock.odin: the one clock read of a frame
	dt := min(dt_in, FRAME_DT_MAX)
	ca_marks_frame_begin() // ca_marks.odin
	composer_blur_frame_begin() // composer_blur.odin
	glass_frame_begin() // glass_experiment.odin
	glass_demo_anim := glass_demo_tick()
	glass_key_anim := glass_handle_keys(events[:event_count])
	ad_frame_begin(&g_app, dt) // archive_dissolve.odin: one compare unless a row is crumbling
	turn_pages_frame_begin(dt) // turn_pages.odin
	turn_open_tick(&g_app)
	stream_mask_frame_begin(dt) // stream_soft_mask.odin: continuous 120Hz Soft Mask frontier
	composer_smooth_frame_begin(dt) // composer_smooth.odin: smooth caret glide & blink
	composer_dust_frame_begin(dt) // composer_dust.odin: one compare unless a deleted draft is coming apart
	perf_frame_begin(events, event_count)
	g_app.win_w = width
	g_app.win_h = height
	chrome_frame_begin() // window_chrome.odin
	platform_keys_filter(events[:event_count]) // platform_keys.odin
	keys_tick(&g_keys, g_app.locale) // keybindings.odin: ~/.diri-odin/keybindings.json, when it changed
	keys_frame_begin(events[:event_count], &g_keys) // a menu item's key -> its command's key now
	caret_frame_begin(events[:event_count]) // caret blink clock (caret_blink.odin)
	clip_peek_frame_begin(&g_app, g_caret.window_key) // clip_peek.odin: one compare unless the window just got the keys
	key_guard_filter(events[:event_count]) // ⌘W / Delete meant for another window (key_guard.odin)
	ss_frame_begin(events[:event_count], width, height) // screensaver.odin: input that wakes it is swallowed here
	usage_input(&g_app, events[:event_count]) // analytics_usage.odin: nothing without input
	wave_frame_begin(events[:event_count], width, height, dt) // wave.odin: one compare unless the welcome just closed
	update_wave_frame_begin(events[:event_count]) // update_wave.odin: one compare unless an update just relaunched
	when WAVE_DEV {
		wave_dev_keys(events[:event_count])
		wave_dev_auto(dt)
	}

	// Tests set it themselves: the Mac running them may have Reduce Motion on (CI's do).
	when !ODIN_TEST { if !g_marks_still_fixed do g_marks_still = diri_os_reduce_motion() }
	analytics_tick(g_app.elapsed_sec) // analytics.odin: one compare until a daily check is due
	update_poll_tick(g_app.elapsed_sec) // update_poll.odin: one compare until the 15-minute ask is due
	crash_tick(g_app.elapsed_sec) // crash_reports.odin: two compares; a folder check every few minutes

	// Non-blocking drain of live detached daemon stream (0 Hz idle via kqueue dispatch_source!)
	// Only run full sidebar roster sync on state/done/split (ZERO 1.3MB allocs per streaming token!).
	daemon_synced := false
	if daemon_client_connected(&g_app.client) {
		_ = daemon_client_poll(&g_app.client)
		diri_os_fd_watches_rearm() // socket drained: let its next byte wake us (no level-triggered spin)
	}
	fam_app_tick(&g_app) // term_family_app.odin: before the sync below, which may show a new terminal in a split
	if len(g_side_pending) > 0 do side_panes_tick(&g_app) // side_panes.odin: answers waiting on a page read
	daemon_watchdog_tick(&g_app.client) // daemon_watchdog.odin: a connected daemon that stopped answering
	daemon_reconnect_tick() // daemon_handoff.odin: reconnects only after a lost connection
	if len(g_app.client.provisional) > 0 do send_instant_tick(&g_app.client)
	if len(g_app.client.echoes) > 0 do send_echoes_tick(&g_app.client) // send_echo.odin
	undo_send_tick(&g_app)
	if daemon_client_connected(&g_app.client) {
		owed := g_app.sync_owed && !sb_drag_floating(&g_app.sb_drag) && !sb_drag_settling(&g_app.sb_settle) // a drop's own echo usually gets there first
		if g_app.client.roster_version != g_app.daemon_sync_ver || owed {
			g_app.daemon_sync_ver = g_app.client.roster_version
			g_app.daemon_stream_ver = g_app.client.dirty_version
			sync_app_from_daemon(&g_app)
			hydrate_saved_notes_once(&g_app)
			app_sync_pending_daemon_split(&g_app)
			daemon_synced = true
		} else if g_app.client.dirty_version != g_app.daemon_stream_ver {
			g_app.daemon_stream_ver = g_app.client.dirty_version
			daemon_synced = true
			defer g_app.pump_active_delta = false
		}
	}

	remote_tick(&g_app) // remote.odin: boot once after the first sync (before layout restore), adopt host lists
	layout_store_restore_once(&g_app) // layout_store.odin: once, after the first sync built the sidebar
	if len(g_app.client.pending_splits) > 0 || len(g_app.client.pending_tool_tabs) > 0 do agent_panes_tick(&g_app) // held back by a drag
	sbc_track(&g_app) // sidebar_close.odin
	notes_discard_blank_on_leave(&g_app) // notes_closed.odin: leaving a blank untitled note trashes it
	search_frame_tick(&g_app) // FTS index upkeep + palette search results (all I/O off the main thread)
	history_frame_tick(&g_app, width, height) // ⌘Y session history (history_palette.odin)
	mru_frame_tick(&g_app) // mru_switcher.odin: drop switcher if window loses focus
	ring_frame_tick(&g_app, width, height) // launch_ring.odin: ⌘T held long enough opens the ring

	// Non-blocking drain of all live local Terminal PTYs + OSC / TUI Agent status reduction!
	term_ambient_anim := false
	if next_ms := poll_all_terminals(&g_app); next_ms > 0 do diri_os_request_term_pump_after(next_ms) // term_pump.odin
	open_handler_tick(&g_app) // open_handler.odin: ssh links, man pages and scripts macOS hands us
	term_end_tick(&g_app) // term_end.odin: close, keep or restart tabs whose process ended
	dup_resume_tick(&g_app) // dup_resume.odin: one row and one process per conversation
	d1_row_tick(&g_app) // d1_row.odin: sessions that run in Diri 1.0
	alerts_tick(&g_app)
	state_edge_track(&g_app) // state_edge.odin: which sessions just finished their turn
	voice_fast_anim := false

	// Sync native WKWebView states -> sidebar tab titles & toolbar progress!
	for ai in 0 ..< g_app.agent_count {
		if row_kind(&g_app.agents[ai]) != .Browser do continue
		bt := app_browser_for_agent(&g_app, ai)
		if bt == nil || bt.native_slot < 0 do continue
		ns: Browser_Native_State
		if diri_os_browser_get_state(bt.native_slot, &ns) {
			if browser_tab_sync_native(bt, &ns) && !g_app.agents[ai].named {
				tbuf: [128]u8
				lbl := browser_tab_display_title(bt, tbuf[:])
				tn := min(len(lbl), len(g_app.agents[ai].title_buf))
				copy(g_app.agents[ai].title_buf[:tn], lbl[:tn])
				g_app.agents[ai].title_len = tn
			}
		}
	}

	browser_links_tick(&g_app) // session_rename.odin
	browser_polish_tick(&g_app) // browser_polish.odin
	if phone_panes_tick(&g_app, dt) do term_ambient_anim = true // phone_pane.odin

	// Debounced auto-save + live external reload for all open Notion-style Block Notes!
	for ai in 0 ..< g_app.agent_count {
		ed := row_note(&g_app, &g_app.agents[ai])
		if ed == nil do continue
		note_editor_sync_disk(ed, g_app.elapsed_sec)
		note_sync_sort_ts(&g_app.agents[ai], ed) // notes_sidebar.odin
		if len(ed.doc.title) > 0 {
			cur_t := string(g_app.agents[ai].title_buf[:g_app.agents[ai].title_len])
			if cur_t != ed.doc.title {
				tn := min(len(ed.doc.title), len(g_app.agents[ai].title_buf))
				copy(g_app.agents[ai].title_buf[:tn], ed.doc.title[:tn])
				g_app.agents[ai].title_len = tn
			}
		}
	}

	// Poll native Voice STT dictation + TTS speaking status!
	{
		pocket_tts_tick()
		voice_mark_tts_speaking(&g_app.voice, voice_is_speaking_now())
		if cvoice_tick(&g_app, dt) do voice_fast_anim = true // dictation pill + live draft (composer_voice.odin)
		if msg_actions_tick(&g_app, dt) do voice_fast_anim = true // message hover actions (message_actions.odin)
		// Auto-speak freshly finished replies in chats with read-aloud enabled (global All_Chats or per-chat toggle).
		if g_app.voice.speak_mode != .Off {
			for &th, ti in g_app.client.state.threads {
				last_from_user := true
				last_text_len := 0
				if len(th.messages) > 0 {
					lm := &th.messages[len(th.messages) - 1]
					last_from_user = lm.from_user
					last_text_len = len(lm.text)
				}
				if voice_poll_thread_completion(&g_app.voice, th.id, th.running, len(th.messages), last_from_user, last_text_len, ti) && !g_app.voice.tts_interrupted_by_user {
					last_m := &th.messages[len(th.messages) - 1]
					spoken := voice_prepare_reply_for_tts(&g_app.voice, last_m.text, context.temp_allocator)
					if len(spoken) > 0 {
						voice_speak(&g_app.voice, spoken)
						cvoice_mark_reading(th.id, len(th.messages) - 1)
					}
				}
			}
		}
	}

	row_refs_tick(&g_app) // row_refs.odin: the rows are final for this frame's layout and events

	// Periodic background refresh of today's multi-agent usage (streaming 64 KiB reader).
	// Skip the 60s scan while idle and unchanged; fall back to a 10m floor to catch external CLIs.
	frame_has_scroll := false
	scroll_frame_begin(events[:event_count]) // scroll_physics.odin
	for ei in 0 ..< event_count {
		if events[ei].kind == .Scroll {
			frame_has_scroll = true
			break
		}
	}
	if !frame_has_scroll && g_app.usage_today.scanned {
		usage_age := g_app.elapsed_sec - g_app.usage_today.last_scan_sec
		usage_dirty := g_app.client.dirty_version != g_bg_usage_scanned_ver
		usage_visible := g_app.beh.overlay_count > 0 && (g_app.beh.overlays[g_app.beh.overlay_count - 1].id == ID_USAGE_POPOVER || (g_app.beh.overlays[g_app.beh.overlay_count - 1].id == ID_SETTINGS_DIALOG && g_app.settings_tab == .Usage))
		any_running := false
		for &th in g_app.client.state.threads {
			if th.running {
				any_running = true
				break
			}
		}
		if (usage_age >= 60.0 && (usage_dirty || any_running || usage_visible)) || usage_age >= 600.0 {
			trigger_bg_usage_scan()
		}
	}

	perf_lap(.Poll)
	fam_frame_start(&g_app) // family_zoom.odin: the chat a name opened, before anything is laid out

	// Welcome to Diri: first run, or Help › Welcome to Diri (welcome.odin).
	welcome_tick(&g_app)
	d1_rows_tick(&g_app) // diri1_rows.odin
	if g_app.onboarding.active {
		{
			th := theme_current(&g_app)
			out_bg_rgba^ = th.surfaces[0]
			out_dark_chrome^ = th.dark
			dl := Draw_List{quads = out_quads, cap = max_quads}
			diri_os_browser_hide_all() // a replay opens over the app, web pages included
			anim := welcome_frame(&dl, events[:event_count], width, height, dt)
			chrome_draw(&dl, &th, width) // window_chrome.odin
			composer_blur_frame_end()
			sur_covered()
			glass_frame_end(true)
			anim |= ca_marks_finish(&dl, anim)
			out_quad_count^ = dl.count
			perf_lap(.Sheet)
			perf_frame_end(&g_app, width, height, dl.count)
			_ = composer_smooth_frame_end()
			caret_frame_end()
			return anim
		}
	}

	if ss_covers() { // screensaver.odin: fully black, so the app under it isn't built
		out_bg_rgba^ = {0, 0, 0, 1}
		out_dark_chrome^ = true
		dl := Draw_List{quads = out_quads, cap = max_quads}
		diri_os_browser_hide_all()
		_ = ss_draw(&dl, width, height, dt)
		composer_blur_frame_end()
		sur_covered()
		glass_frame_end(true)
		_ = ca_marks_finish(&dl, true) // no working marks over the black
		out_quad_count^ = dl.count
		perf_frame_end(&g_app, width, height, dl.count)
		_ = composer_smooth_frame_end()
		caret_frame_end()
		diri_os_set_anim_fps(SS_FPS)
		return true
	}

	sm := size_metrics(g_app.size_tier)

	// ── Target Layout for Deterministic Event Routing ────────────────────────
	lay := compute_shell_layout(width, height, g_app.sidebar_side, g_app.sidebar_width, g_app.sidebar_open ? 1.0 : 0.0, -1.0)
	peek_r := compute_peek_card_rect(width, height, g_app.sidebar_side, lay.sidebar_full_w, 1.0)
	sb_interactive := g_app.sidebar_open || g_app.sidebar_peeking
	g_layers.peek_r = peek_r // layers.odin
	thread_draft_bind(&g_app) // thread_drafts.odin: the daemon sync may have changed the chat on screen
	home_draft_frame_sync(&g_app)
	sg := g_app.sidebar_open ? compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r) : compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)

	sheet := lay.sheet_r
	active_si := split_active_index(&g_app) // split_panes.odin: also the split whose ⌘D draft is focused
	if active_si >= 0 && g_app.beh.overlay_count == 0 {
		if fslot := browser_focused_native_slot(); fslot >= 0 {
			sp := &g_app.splits[active_si]
			for pi in 0 ..< sp.pane_count {
				ai := sp.panes[pi]
				if ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Browser {
					if bt := app_browser_for_agent(&g_app, ai); bt != nil && bt.native_slot == fslot {
						if pi != sp.focused do focus_split_pane(&g_app, active_si, pi)
						break
					}
				}
			}
		}
	}
	is_home := g_app.active_agent < 0 || g_app.active_agent >= g_app.agent_count
	active_is_term := !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Terminal
	active_is_browser := !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Browser
	active_is_phone := !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Phone
	active_is_note := !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Note
	active_is_diff := !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Diff
	active_is_plugin := !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Plugin
	ws_prefetch_tick(is_home)
	split_rest_ws_tick(&g_app) // split_rest.odin
	diff_prefetch_tick(&g_app, is_home)
	prt_tick(&g_app, is_home)
	if pr_approve_tick(&g_pr_approve, g_app.elapsed_sec) do diri_os_request_render()
	if !behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER) do pr_approve_disarm(&g_pr_approve)
	when !ODIN_TEST {
		mem_pressure_init()
		mem_pressure_tick(&g_app)
	}
	active_no_composer := active_is_term || active_is_browser || active_is_phone || active_is_note || active_is_diff || active_is_plugin

	hdr_cy := toolbar_row_center_y()
	hdr_h := toolbar_row_height(hdr_cy) // window_chrome.odin: same row the sidebar's Search shares
	sb_toggle_r := Rect{sheet.x + lay.sheet_hdr_x, hdr_cy - 14.0, 28, 28}
	sidebar_nav_sync(&g_app)
	sb_nav_r := sidebar_nav_layout(lay, sb_toggle_r, g_app.sidebar_side, hdr_cy) // sidebar_nav.odin

	active_tid := (!is_home && !active_no_composer) ? string(g_app.agents[g_app.active_agent].id_buf[:g_app.agents[g_app.active_agent].id_len]) : ""
	chat_sheet, comp_pane_r, comp_pane_vis := cua_computer_split_sheet(sheet, active_si < 0 ? active_tid : "")
	chat_sheet = side_chat_layout(&g_app, chat_sheet, side_chat_lane(&g_app, sheet, hdr_h, active_si), active_si >= 0, active_tid) // side_chat.odin
	col_x, col_w, _ := chat_column_rect(chat_sheet, is_home)

	// Defer composer_text_frame_end() for the post-event layout/draw phase; do NOT enter
	// in-frame short-circuit before the event loop (events may edit the field in-place to same len).
	defer composer_text_frame_end()
	comp_h := cgo_dock_h(&g_app, composer_desired_height(&g_app.composer_field, col_w, is_home, len(g_app.composer_attachments))) // where it is going; its spring is for drawing
	home_block_h: f32 = 32.0 + 22.0 + 112.0 + 18.0 + (32.0 * 2 + 8.0)
	home_top_y := max(sheet.y + hdr_h + 24.0, sheet.y + (sheet.h - home_block_h) * 0.44)
	comp_y := is_home ? (home_top_y + 54.0) : (sheet.y + sheet.h - comp_h - 18.0)
	comp_r := Rect{col_x, comp_y, col_w, comp_h}
	if is_home do arrive_note_box(comp_r) // welcome_arrive.odin: the ribbon closes round this box

	// If active session belongs to a Dia Split Tab, lay out all panes side-by-side & bind focused pane composer!
	if active_si >= 0 {
		sp := &g_app.splits[active_si]
		split_compute_pane_layout(sp, &g_app.split_vis, sheet, hdr_h, comp_h)
		comp_r = g_app.split_vis.pane_comp_rects[sp.focused]
		composer_rest_heights(&g_app, sp, &g_app.split_vis) // composer_rest.odin
		comp_h = cgo_dock_h(&g_app, composer_desired_height(&g_app.composer_field, comp_r.w, false, len(g_app.composer_attachments))) // composer_go.odin
		split_compute_pane_layout(sp, &g_app.split_vis, sheet, hdr_h, comp_h)
		comp_r = g_app.split_vis.pane_comp_rects[sp.focused]
		col_x = comp_r.x
		col_w = comp_r.w
	}
	if active_si >= 0 && is_home do col_x, col_w, home_top_y, comp_h, comp_r, _ = split_draft_home_layout(&g_app, active_si, hdr_h)
	ws_btn_r, corner_r := toolbar_layout(&g_app, active_si < 0 ? chat_sheet : sheet, width, sb_toggle_r, hdr_cy, active_si) // toolbar.odin
	g_app.split_vis.corner_r = corner_r

	model_cat := model_catalog_slice()
	cur_model := model_current(&g_app)
	active_live := (!is_home) ? app_active_store_thread(&g_app) : nil
	comp := thread_composer(&g_app, active_live, cur_model) // live_turns.odin
	comp_g := composer_geom_chip(comp_r, g_app.size_tier, model_chip(cur_model, true)) // composer_split.odin
	attach_btn_r := (g_composer_footer.attach_r.w > 0 && rect_contains(comp_g.meta, g_composer_footer.attach_r.x + 1, g_composer_footer.attach_r.y + 1)) ? g_composer_footer.attach_r : comp_g.attach
	mode_btn_r := comp_g.model
	send_btn_r := cgo_away(&g_app) ? composer_geom(cgo_whole(cgo_box_r(comp_r)), g_app.size_tier, 0).send : comp_g.send // composer_go.odin

	g_send_r = send_btn_r

	lg: Launchpad_Geom
	if is_home {
		sur_up, sur_down := sur_home_room() // surprise.odin
		lg = compute_launchpad_geom(&g_app, col_x, col_w, home_top_y - sur_up, comp_r.y + comp_r.h + sur_down)
	}

	note_chat_frame(&g_app, sheet) // notes_chat_ui.odin

	// Overlays: only build overlay item lists when their overlay is open (zero wasted per-frame work!)
	mode_popup_r: Rect
	if behavior_is_open(&g_app.beh, ID_MODE_MENU) || model_line_showing() {
		mln_trigger, mln_sheet, _, _ := model_line_place(mode_btn_r, sheet, width, height)
		mode_popup_r = model_line_bounds(mln_trigger, mln_sheet) // model_line.odin
	}

	picker_items: [MAX_PICKER_ITEMS]Launcher_Item
	picker_count := behavior_is_open(&g_app.beh, ID_PROJECT_PICKER_MENU) ? launchers_build_project_picker(&g_app.launchers, g_app.locale, &picker_items) : 0
	picker_h := min(height - 64.0, f32(max(1, picker_count)) * 30.0 + 12.0)
	picker_popup_r := anchor_popup(g_app.picker_anchor_r, 212.0, picker_h, width, height)

	more_popup_h := min(height - 64.0, f32(max(1, lg.more_count)) * 30.0 + 12.0)
	more_popup_r := anchor_popup(lg.more_btn_r, 196.0, more_popup_h, width, height)

	pp_frame(&g_app, lg.project_pill_r, width, height) // project_picker.odin

	checkout_popup_r, ckm := ckm_popup_rect(&g_app, ckm_pill(&lg), width, height) // remote_checkout.odin

	cmd_entries: [48]Cmd_Entry
	cmd_count := behavior_is_open(&g_app.beh, ID_CMD_MENU) ? build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries) : 0
	if cmd_count > 0 {
		behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
	}

	cmd_w := min(width - 40, 480.0)
	cmd_h := cmd_panel_height()
	cmd_r := Rect{(width - cmd_w) * 0.5, max(56.0, height * 0.18), cmd_w, cmd_h}
	cmd_input_r := skin_palette_input_rect(cmd_r)
	folder_palette_layout_input(&g_app, cmd_r, &cmd_input_r)
	remote_palette_layout_input(&g_app, cmd_r, &cmd_input_r)

	set_g := settings_geom_frame(&g_app, width, height)
	tfp_trig: Rect
	if g_app.settings_tab == .Appearance {
		want_kind := g_tfp.target == .Code ? Settings_Select_Kind.Code_Font : Settings_Select_Kind.Terminal_Font
		for ri in 0 ..< set_g.row_count {
			if set_g.row_kinds[ri] == want_kind { tfp_trig = set_g.row_sel_r[ri]; break }
		}
	}
	tfp_frame(&g_app, tfp_trig, width, height) // term_font_picker.odin
	sel_opts: [SETTINGS_SELECT_MAX]string
	sel_opt_count, sel_cur_idx := settings_select_options(g_app.settings_select, g_app.locale, &sel_opts)
	set_sel_popup_r := anchor_popup(g_app.settings_select_r, max(152.0, g_app.settings_select_r.w), f32(max(1, sel_opt_count)) * 32 + 12, width, height)

	ctx_items: [CTX_MENU_MAX]Ctx_Menu_Item
	ctx_count := build_ctx_menu_items(&g_app, &ctx_items)
	ctx_w: f32 = 192.0
	ctx_h := f32(max(1, ctx_count)) * 30.0 + 12.0
	ctx_x := clamp(g_app.ctx_menu.pos_x, 8.0, max(8.0, width - ctx_w - 8.0))
	ctx_y := clamp(g_app.ctx_menu.pos_y, 8.0, max(8.0, height - ctx_h - 8.0))
	ctx_popup_r := Rect{ctx_x, ctx_y, ctx_w, ctx_h}

	sbc_confirm_layout(&g_app, width, height) // sidebar_close.odin
	chip_confirm_layout(&g_app, width, height) // chip_need.odin
	behavior_set_overlay_bounds(&g_app.beh, ID_MODE_MENU, mode_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_CMD_MENU, cmd_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_SETTINGS_DIALOG, set_g.dlg_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_RECORDING_MODAL, cua_rec_modal_rect(width, height))
	cua_rec_modal_sync_closed(&g_app)
	behavior_set_overlay_bounds(&g_app.beh, ID_CUA_ONBOARDING_MODAL, cua_ob_rect(width, height))
	cua_onboarding_sync_closed(&g_app)
	usage_popup_w: f32 = 286.0
	usage_popup_h := USAGE_POP_ROWS_Y + f32(len(Usage_Provider)) * USAGE_POP_ROW_H + limits_popover_height() + USAGE_POP_FOOTER_H
	usage_popup_r := anchor_popup(sg.usage_r, usage_popup_w, usage_popup_h, width, height)
	mem_popup_r := mem_pressure_popup_rect(&sg, width, height) // memory_pressure.odin
	mem_pressure_sync_popup(&g_app, mem_popup_r)

	ws_arts: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	ws_art_count := (!is_home && behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER)) ? workspace_collect_session_artifacts(&g_app, g_app.active_agent, &ws_arts) : 0
	ws_vis_arts := min(ws_art_count, 6)
	if ws_art_count > 0 {
		pr_meta_request(ws_arts[:ws_art_count], refresh = true)
		diri_os_request_render_after(PR_META_FRESH_SECS * 1000) // the next look, with the popover left open
	}
	ws_popup_w: f32 = WS_POP_W
	ws_pop_x := clamp(ws_btn_r.x + ws_btn_r.w - ws_popup_w, 12.0, max(12.0, width - ws_popup_w - 12.0))
	ws_pop_y := max(sheet.y + hdr_h + 8.0, ws_btn_r.y + ws_btn_r.h + 8.0)
	ws_pop := ws_pop_build(&g_app, ws_pop_x, ws_pop_y, ws_vis_arts, ws_art_count) // ws_popover.odin
	ws_btn_on := !is_home && ws_btn_r.w > 0
	ws_popup_r := Rect{ws_pop_x, ws_pop_y, ws_popup_w, min(height - 72.0, ws_pop.h)}

	behavior_set_overlay_bounds(&g_app.beh, ID_SETTINGS_SELECT_MENU, set_sel_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_CONTEXT_MENU, ctx_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_PROJECT_PICKER_MENU, picker_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_MORE_LAUNCHERS_MENU, more_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_USAGE_POPOVER, usage_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_CHECKOUT_MENU, checkout_popup_r)
	behavior_set_overlay_bounds(&g_app.beh, ID_WORKSPACE_POPOVER, ws_popup_r)

	chat_above_pad: f32 = 0.0
	if !is_home && active_live != nil {
		ap_h := composer_approval_card_height(g_app.client.state.pending_approvals[:], active_live.id, g_app.events_view.editing_appr_n > 0, comp_r.w, g_app.size_tier == .Compact)
		chat_above_pad = ap_h > 0 ? ap_h + 8.0 : 0.0
		g_ask_ui.room = max(1, (active_si >= 0 ? g_app.split_vis.pane_vp_rects[g_app.splits[active_si].focused].h : comp_r.y - sheet.y - hdr_h) - chat_above_pad)
		chat_above_pad += ask_dock_pad(&g_app, comp_r.w) // ask_ui.odin
		if active_si < 0 {
			chat_above_pad += fam_line_pad(&g_app, active_live) // family_line.odin
			chat_above_pad += todo_dock_pad(active_live) // agent_events_ui.odin
		} else {
			chat_above_pad += msg_edit_pad(active_live) // message_actions.odin
		}
	}
	model_notice := gemini_banner(active_live, comp_r, chat_above_pad, g_app.locale)
	chat_above_pad += model_notice.pad
	chat_vp := Rect{chat_sheet.x, sheet.y + hdr_h + 1, chat_sheet.w, max(0, comp_r.y - chat_above_pad - (sheet.y + hdr_h + 1) - 12)}
	term_vp := skin_page_rect(Rect{sheet.x, sheet.y + hdr_h + 1, sheet.w, max(0, sheet.h - hdr_h - 1)}) // skin_blades.odin
	if active_si >= 0 {
		sp := &g_app.splits[active_si]
		if chat_above_pad > 0 {
			g_app.split_vis.pane_vp_rects[sp.focused].h = max(0, g_app.split_vis.pane_vp_rects[sp.focused].h - chat_above_pad)
		}
		chat_vp = g_app.split_vis.pane_vp_rects[sp.focused]
		pr := g_app.split_vis.pane_rects[sp.focused]
		term_vp = skin_page_rect(Rect{pr.x, pr.y + hdr_h + 1, pr.w, max(0, pr.h - hdr_h - 1)})
	}
	if term_vp.w >= 40 && term_vp.h >= 30 do g_app.last_term_vp = term_vp

	perf_lap(.Layout)
	pre_ev_agent := g_app.active_agent

	update_about_tick(&g_app, set_g.dlg_r, sg.settings_r) // update_row.odin: app menu › Check for Updates…
	go_back_tick() // go_back.odin

	cfr := canvas_frame_make(sheet, lay.sidebar_clip_r, width, height, hdr_h, hdr_cy, toolbar_text_x(sheet.x, sb_toggle_r), sb_toggle_r) // canvas.odin
	// ── Event Processing ─────────────────────────────────────────────────────
	drawn_hits_check(&g_app, active_si, width, height) // drawn_hits.odin
	hits_agent := g_app.active_agent
	chat_off_drawn := scroll_shown(chat_active_scroll(&g_app))
	for ei in 0 ..< event_count {
		ev := events[ei]
		if g_app.active_agent != hits_agent { // an event before this one opened another session
			drawn_hits_forget(&g_app)
			hits_agent = g_app.active_agent
			chat_off_drawn = scroll_shown(chat_active_scroll(&g_app))
		}
		if set_g.pane_r.w == 0 && behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG) do set_g = compute_settings_geom(&g_app, width, height) // an earlier event opened it
		haptic_note_event(ev) // haptics.odin: did the finger on the trackpad do this?
		clip_peek_note_event(&g_app, ev) // clip_peek.odin: typing, or a press elsewhere, puts the copied picture away
		if taken, launch := sling_event(&g_app, ev); taken { // slingshot.odin: the send button is held
			if launch && send_has_draft(&g_app) {
				at := ev // let go now, but a repeat click comes back to where it was pressed, not where it was let go
				at.x, at.y = g_sling.press.x, g_sling.press.y
				send_btn_act(&g_app, active_live, comp, g_sling.mods, at)
			}
			g_sling.next = {}
			continue
		}
		// What scrolls moves under the pointer: hover, the cursor and a click after it go by where that is.
		if ev.kind == .Scroll do g_app.mouse_x, g_app.mouse_y = ev.x, ev.y
		// For what the chat drew: this event, with the pointer where the text under it was drawn.
		cev := ev
		if !is_home && !active_no_composer do cev.y = drawn_chat_y(&g_app, chat_vp, chat_off_drawn, ev.x, ev.y)
		if ev.kind == .Key_Down && ev.key == .Menu_Welcome { // Help › Welcome to Diri
			if theme_editor_is_open() { g_te.open = false; g_themes.preview_on = false; themes_bump() }
			for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
			welcome_open(&g_app, true)
			continue
		}
		if ev.kind == .Key_Down && ev.key == .Menu_Whats_New { // Help › What's New (whats_new.odin)
			if theme_editor_is_open() { g_te.open = false; g_themes.preview_on = false; themes_bump() }
			whats_new_open(&g_app)
			continue
		}
		if layers_event(&g_app, ev, width, height, cev.y) do continue // layers.odin: whatever floats over the sheet, topmost first
		if keys_capture_event(&g_app, ev) do continue // keys_settings.odin: Settings › Keyboard is waiting for a key
		if spaces_edit_event(&g_app, ev) do continue // spaces_edit.odin: a space's name
		if rename_event(&g_app, ev) do continue // session_rename.odin: the name being edited comes first
		if fam_ask_field_event(&g_app, ev) do continue // family_ask.odin: so does an answer being typed in its card
		if layers_open_event(&g_app, ev, cev.y, is_home || active_no_composer ? {} : chat_vp) do continue // layers.odin: a thumbnail, ⌘T, ⌘Y
		if ev.kind == .Magnify && layer_at(&g_app, ev.x, ev.y) == .Sheet && plugins_magnify(ev) do continue // plugin_page.odin
		if ev.kind == .Magnify && layer_at(&g_app, ev.x, ev.y) == .Sheet && diff_view_event(&g_app, ev) do continue // a pinch on a picture in Files is the picture's
		if canvas_event(&g_app, ev, cfr) { // canvas.odin: pinch, pan and keys over the plane of sessions
			if canvas_take_menu() { // canvas_menu.odin: a tile's or an island's menu, opened as the sidebar opens its own
				ctx_count = build_ctx_menu_items(&g_app, &ctx_items)
				if ctx_count > 0 {
					ctx_h = f32(ctx_count) * 30.0 + 12.0
					ctx_x = clamp(ev.x, 8.0, max(8.0, width - ctx_w - 8.0))
					ctx_y = clamp(ev.y, 8.0, max(8.0, height - ctx_h - 8.0))
					ctx_popup_r = Rect{ctx_x, ctx_y, ctx_w, ctx_h}
					if behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CONTEXT_MENU, kind = .Dropdown, bounds = ctx_popup_r, roving_count = i32(ctx_count), roving_index = 0}) {
						trigger_overlay_entrance(&g_app)
					}
				} else {
					g_app.ctx_menu.target_kind = .None
				}
			}
			continue
		}
		on_peek := layer_on_peek(&g_app, ev) // layers.odin: the sidebar's card is over the sheet's own handlers
		if !on_peek && chat_find_event(&g_app, ev) do continue // chat_find.odin: the find bar's own keys and ⌘G (its key opens it below)
		if !on_peek && !is_home && !active_no_composer && cgo_event(&g_app, active_live, ev) do continue // composer_go.odin: the box or a waiting message is being held
		edit_observe_event(&g_app, ev, Edit_Env{active_is_term, active_is_note, active_is_browser, term_vp})
		if !on_peek && annot_event(&g_app, ev) do continue // browser_annotate.odin: marks on a page
		if !on_peek && diff_view_event(&g_app, ev) {
			if ctx_file_take_menu(&g_app, ev) {
				ctx_count = build_ctx_menu_items(&g_app, &ctx_items)
				if ctx_count > 0 {
					ctx_h = f32(ctx_count) * 30.0 + 12.0
					ctx_x = clamp(ev.x, 8.0, max(8.0, width - ctx_w - 8.0))
					ctx_y = clamp(ev.y, 8.0, max(8.0, height - ctx_h - 8.0))
					ctx_popup_r = Rect{ctx_x, ctx_y, ctx_w, ctx_h}
					if behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CONTEXT_MENU, kind = .Dropdown, bounds = ctx_popup_r, roving_count = i32(ctx_count), roving_index = 0}) {
						trigger_overlay_entrance(&g_app)
					}
				}
			}
			continue
		}
		if !on_peek && sched_event(&g_app, ev) do continue // schedules_ui.odin
		if !on_peek && !is_home && !active_no_composer && active_live != nil && layer_at(&g_app, ev.x, ev.y) == .Sheet && !(active_si >= 0 && ev.kind == .Mouse_Down && split_hover_seams(&g_app.split_vis, ev.x, ev.y, (ev.mods & MOD_ALT) != 0) > 0) && (turn_open_event(&g_app, active_live, ev, cev, chat_vp) || turn_pages_event(&g_app, active_live, ev, cev, chat_vp)) do continue // turn_pages.odin
		#partial switch ev.kind {
		case .Mouse_Move:
			g_app.mouse_x = ev.x
			g_app.mouse_y = ev.y

			if sbu_mouse_move(&g_app, ev.y) do continue // sidebar_gather.odin: the grip in hand
			// Live sidebar drag-resize, split divider drag-resize, OR scrollbar drag!
			if g_app.resizing_sidebar {
				max_sb := min(360.0, max(192.0, width * 0.42))
				if g_app.sidebar_side == .Left {
					g_app.sidebar_width = clamp(ev.x + g_app.resize_sb_off, 192.0, max_sb)
				} else {
					g_app.sidebar_width = clamp(width - ev.x + g_app.resize_sb_off, 192.0, max_sb)
				}
				continue
			}
			if active_si >= 0 && g_app.split_vis.grab.n > 0 {
				split_grab_move(&g_app, &g_app.splits[active_si], ev.x, ev.y, (ev.mods & MOD_ALT) != 0) // split_motion.odin
				split_compute_pane_layout(&g_app.splits[active_si], &g_app.split_vis, sheet, hdr_h, comp_h)
				continue
			}
			if scroll_area_pointer_move(&g_app.settings_scroll, settings_general_vp(set_g.pane_r), ev.y) {
				set_g = compute_settings_geom(&g_app, width, height)
				continue
			}
			if scroll_area_pointer_move(&g_app.sidebar_scroll, sg.list_vp_r, ev.y) {
				continue
			}
			if scroll_area_pointer_move(&g_fam_page.scroll, g_fam_page.vp, ev.y) do continue // family_zoom.odin
			if plugins_pointer_move(ev.x, ev.y, ev.mods) do continue // plugin_page.odin
			if scroll_area_pointer_move(&g_app.chat_scroll, chat_vp, ev.y) {
				chat_follow_on_scrollbar_drag(&g_app) // chat_follow.odin
				continue
			}
			if active_si >= 0 {
				dragged_pane_sb := false
				for pi in 0 ..< g_app.splits[active_si].pane_count {
					if scroll_area_pointer_move(&g_app.split_vis.pane_scrolls[pi], g_app.split_vis.pane_vp_rects[pi], ev.y) {
						dragged_pane_sb = true
						chat_follow_pane_moved(&g_app, active_si, pi, 0)
						break
					}
				}
				if dragged_pane_sb do continue
			}
			if g_app.words_sel.dragging {
				words_sel_drag(&g_app.words_sel, &g_app.words_wi, ev.x, ev.y + scroll_shown(chat_active_scroll(&g_app)))
				continue
			}
			if g_app.beh.overlay_count == 0 && active_is_term {
				if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil {
					if term_handle_mouse_move(ts, term_vp, ev) do continue
				}
			}
			if g_app.beh.overlay_count == 0 && active_is_phone {
				if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil && (pp.pin_dragging || pp.interact_dragging) {
					phone_pane_handle_mouse_move(pp, ev.x, ev.y)
					continue
				}
			}

			// Dia-style 1:1 sidebar drag-to-reorder + safe-zone drag-out into mini tab preview & Left/Right splits!
			if _, pressed := g_app.sb_drag.phase.(Sidebar_Drag_Press); pressed && (abs(ev.y - g_app.sb_drag.start_y) > 4.0 || abs(ev.x - g_app.sb_drag.start_x) > 4.0) {
				g_app.sb_drag.phase = Sidebar_Drag_Lifted{}
				g_app.sb_drag.lift_sp.target = 1.0
				if sb_drag_same(&g_app.sb_settle, &g_app.sb_drag) do g_app.sb_settle = {} // caught again
				if g_app.sb_drag.from_title { // a pane, by its title: in hand over the workspace at once
					g_app.sb_drag.phase = Sidebar_Drag_Out{}
					g_app.sb_drag.went_out = true
					g_app.sb_settle.went_out = false
					g_app.split_vis.morph_sp = spring_init(1)
				}
			}
			if sb_drag_active(&g_app.sb_drag) {
				if g_app.sb_drag.kind == .Agent || g_app.sb_drag.kind == .Draft {
					// Safe zone hysteresis: drag > 34pt past sidebar edge to morph into mini preview card;
					// drag back inside (< 10pt) to smoothly re-dock into sidebar reorder!
					sb_edge := (g_app.sidebar_side == .Left) ? (sg.bounds.x + sg.bounds.w) : sg.bounds.x
					out_dist := (g_app.sidebar_side == .Left) ? (ev.x - sb_edge) : (sb_edge - ev.x)
					is_out := sb_drag_out(&g_app.sb_drag)
					if !sb_interactive do out_dist = 100 // no list on screen to go back into
					if !is_out && out_dist > 34.0 {
						g_app.sb_drag.phase = Sidebar_Drag_Out{}
						g_app.sb_drag.went_out = true
						g_app.sb_settle.went_out = false // one card: the one before lands as its row
					} else if is_out && out_dist < 10.0 {
						g_app.sb_drag.phase = Sidebar_Drag_Lifted{}
					}
					split_hold_move(&g_app, &sg, ev.x, ev.y) // split_hold.odin

					if sb_drag_out(&g_app.sb_drag) {
						g_app.split_vis.morph_sp.target = 1.0
						g_app.sb_drag.cur_x = ev.x - g_app.sb_drag.block_w * 0.5
						g_app.sb_drag.cur_y = ev.y - g_app.sb_drag.block_h * 0.5
						continue
					} else {
						g_app.split_vis.morph_sp.target = 0.0
						if g_app.sbg.dirty do sg = g_app.sidebar_open ? compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r) : compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
					}
				}

				sidebar_drag_update_position(&g_app, &sg, lay, peek_r, height, ev.x, ev.y)
				continue
			}

			if g_app.msg_scroller.scrubbing && !is_home && !active_no_composer {
				_ = msg_scroller_handle_event(&g_app.msg_scroller, ev, chat_vp, &g_app.chat_scroll, &g_app.chat_follow, g_app.beh.overlay_count > 0)
				continue
			}
			if g_app.beh.overlay_count == 0 && active_is_note {
				if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
					if cons, _ := note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec); cons {
						continue
					}
				}
			}

			// Hover-to-Peek Sidebar when closed (exact Fluid Functionalism peek!)
			sidebar_peek_update_pointer(&g_app, ev.x, ev.y, width, peek_r, sb_toggle_r)

			if top, has_top := behavior_top_overlay(&g_app.beh); has_top {
				switch top.id {
				case ID_CMD_MENU:
					if at := cmd_row_at(cmd_r, ev.x, ev.y); at >= 0 && at < cmd_count do behavior_set_roving_index(&g_app.beh, ID_CMD_MENU, i32(at))
				case ID_MODE_MENU:
					model_line_hover(ev.x, ev.y)
				case ID_SETTINGS_SELECT_MENU:
					for i in 0 ..< sel_opt_count {
						ir := Rect{set_sel_popup_r.x + 6, set_sel_popup_r.y + 6 + f32(i) * 32, set_sel_popup_r.w - 12, 30}
						if rect_contains(ir, ev.x, ev.y) {
							behavior_set_roving_index(&g_app.beh, ID_SETTINGS_SELECT_MENU, i32(i))
							break
						}
					}
				case ID_CONTEXT_MENU:
					for i in 0 ..< ctx_count {
						ir := Rect{ctx_popup_r.x + 6, ctx_popup_r.y + 6 + f32(i) * 30, ctx_popup_r.w - 12, 28}
						if rect_contains(ir, ev.x, ev.y) {
							behavior_set_roving_index(&g_app.beh, ID_CONTEXT_MENU, i32(i))
							break
						}
					}
				case ID_SBG_MENU:
					sbg_menu_hover(&g_app, ev.x, ev.y)
				case ID_PROJECT_STYLE:
					project_style_hover(&g_app, ev.x, ev.y)
				case ID_SPACE_EDIT:
					spaces_edit_hover(ev.x, ev.y)
				case ID_BC_MENU:
					bc_menu_hover(&g_app, ev.x, ev.y)
				case ID_PROJECT_PICKER_MENU:
					for i in 0 ..< picker_count {
						ir := Rect{picker_popup_r.x + 6, picker_popup_r.y + 6 + f32(i) * 30, picker_popup_r.w - 12, 28}
						if rect_contains(ir, ev.x, ev.y) {
							behavior_set_roving_index(&g_app.beh, ID_PROJECT_PICKER_MENU, i32(i))
							break
						}
					}
				case ID_MORE_LAUNCHERS_MENU:
					for i in 0 ..< lg.more_count {
						ir := Rect{more_popup_r.x + 6, more_popup_r.y + 6 + f32(i) * 30, more_popup_r.w - 12, 28}
						if rect_contains(ir, ev.x, ev.y) {
							behavior_set_roving_index(&g_app.beh, ID_MORE_LAUNCHERS_MENU, i32(i))
							break
						}
					}
				case ID_PROJECT_TARGET_MENU:
					pp_hover(&g_app, ev.x, ev.y)
				case ID_TERM_FONT_MENU:
					tfp_hover(&g_app, ev.x, ev.y)
				case ID_CHECKOUT_MENU:
					if i := ckm_row_at(checkout_popup_r, &ckm, ev.x, ev.y); i >= 0 do behavior_set_roving_index(&g_app.beh, ID_CHECKOUT_MENU, i32(i))
				case ID_BROWSER_VIEWPORT_MENU:
					browser_vp_menu_hover(&g_app, ev.x, ev.y)
				case ID_BROWSER_SERVERS_MENU:
					browser_srv_menu_hover(&g_app, ev.x, ev.y)
				case ID_PHONE_DEVICE_MENU:
					phone_device_menu_hover(&g_app, ev.x, ev.y)
				}
			}

		case .Mouse_Up:
			g_app.mouse_down = false
			sidebar_nav_mouse_up(&g_app)
			if pick := model_line_release(ev.x, ev.y); len(pick) > 0 && behavior_is_open(&g_app.beh, ID_MODE_MENU) {
				model_line_take(&g_app, pick)
				behavior_dismiss_top(&g_app.beh)
			}
			update_note_mouse_up(&g_app, ev.x, ev.y) // update_ready.odin
			if feature_tips_mouse_up(&g_app, width, height, ev.x, ev.y) do continue // feature_tips.odin
			pressed := g_app.note_press
			g_app.note_press = {}
			if pressed.n > 0 && g_app.words_sel.dragging && !words_sel_pulled(&g_app.words_sel) &&
			   abs(ev.x - g_app.words_sel.px) <= 4 && abs(ev.y + scroll_shown(chat_active_scroll(&g_app)) - g_app.words_sel.py) <= 4 &&
			   app_active_thread_id(&g_app) == string(pressed.id[:pressed.n]) && note_hit_at(&g_app, cev.x, cev.y) == pressed {
				g_app.words_sel = {}
				if !note_source_open(&g_app, pressed) do note_chat_notice(.Lost)
				continue
			}
			g_app.words_sel.dragging = false
			if active_is_term {
				if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil {
					_ = term_handle_mouse_up(ts, term_vp, ev)
				}
			} else if active_is_note {
				if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
					_, _ = note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
				}
			} else if active_is_phone {
				if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
					_ = phone_pane_handle_mouse_up(&g_app, pp, ev.x, ev.y)
				}
			}
			switch _ in g_app.sb_drag.phase {
			case nil, Sidebar_Drag_Settling:
			case Sidebar_Drag_Out:
				if !split_drag_drop(&g_app, &sg, ev.x, ev.y) do split_drag_settle(&g_app, &sg) // split_hold.odin
			case Sidebar_Drag_Lifted:
				if spaces_drop(&g_app, &sg, ev.x, ev.y) do break // spaces_drag.odin
				if chat_project_drop(&g_app, &sg, ev.x, ev.y) do break
				drop := sbd_drop(&g_app, &sg, ev.x, ev.y) // sidebar_drop_settle.odin
				split_hold_drop_list(&g_app, &sg, ev.y) // split_hold.odin: it joins or leaves a split
				if drop == .Settle {
					g_app.sb_drag = {} // the row is back in its place, crumbling into Closed
				} else {
					// Un-settled by the drop or reordered: the row springs into its slot.
					if drop == .None {
						sbo_drop(&g_app) // sidebar_order.odin
						// Row order lives in the sidebar. Only dragging a project reorders daemon groups.
						if d := &g_app.sb_drag; d.kind == .Group && d.src_idx != d.orig_idx && daemon_client_connected(&g_app.client) {
							daemon_client_reorder_group(&g_app.client, d.orig_idx, d.src_idx)
						}
					}
					if g_app.sbg.dirty do sg = g_app.sidebar_open ? compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r) : compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
					sb_settle_begin(&g_app, &sg, &g_app.sb_drag) // sidebar_drag_settle.odin
				}
			case Sidebar_Drag_Press:
				// Clean click (did not cross 4pt drag threshold) -> select session OR collapse/expand project!
				if g_app.sb_drag.from_title {
					_ = bc_handle_click(&g_app, active_si, is_home, ev.x, ev.y) // the steps above its name (breadcrumb.odin)
				} else if g_app.sb_drag.kind == .Draft {
					split_draft_row_click(&g_app) // split_hold.odin
				} else if sbsel_on_release(&g_app, &sg) {
					// sidebar_select.odin: ⌘/⇧ click changed the selection, nothing opens
				} else if split_drag_click(&g_app) {
					// split_hold.odin: the split's map, pressed: it opens
				} else if g_app.sb_drag.kind == .Group {
					toggle_project_collapsed(&g_app, g_app.sb_drag.src_idx)
				} else {
					select_agent(&g_app, g_app.sb_drag.src_idx)
				}
				g_app.sb_drag = {}
			}
			sbu_mouse_up(&g_app, &sg) // sidebar_gather.odin
			if g_app.resizing_sidebar {
				g_app.resizing_sidebar = false
				persist_prefs_to_daemon(&g_app)
			}
			if active_si >= 0 do split_grab_end(&g_app, &g_app.splits[active_si]) // split_motion.odin
			g_app.split_vis.grab = {}
			g_app.split_vis.resizing_div = -1
			g_app.msg_scroller.scrubbing = false
			scroll_area_pointer_up(&g_app.sidebar_scroll)
			scroll_area_pointer_up(&g_app.settings_scroll)
			chat_sb_was_dragging := g_app.chat_scroll.dragging
			scroll_area_pointer_up(&g_app.chat_scroll)
			scroll_area_pointer_up(&g_fam_page.scroll)
			plugins_pointer_up(ev.x, ev.y, ev.mods)
			chat_follow_on_scrollbar_release(&g_app, chat_sb_was_dragging, chat_vp.h)
			for pi in 0 ..< MAX_SPLIT_PANES {
				scroll_area_pointer_up(&g_app.split_vis.pane_scrolls[pi])
			}
			g_app.beh.active_id = ID_NONE
			g_app.send_btn_scale.target = 1.0

		case .Right_Mouse_Down:
			g_app.mouse_x = ev.x
			g_app.mouse_y = ev.y
			sb_settle_hand_over(&g_app)
			// Dismiss any open context menu before checking new target
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_CONTEXT_MENU {
				behavior_dismiss_top(&g_app.beh)
			}
			on_space := g_app.beh.overlay_count == 0 && sb_interactive && spaces_right_click(&g_app, &sg, ev.x, ev.y) // spaces.odin
			if !on_space && g_app.beh.overlay_count == 0 do sbsel_pointer_down(&g_app, &sg, sb_interactive, ev.x, ev.y, 0) // sidebar_select.odin: kept on a selected row
			if !on_space && g_app.beh.overlay_count == 0 && sb_interactive && rect_contains(sg.fixed_r, ev.x, ev.y) {
				row := sg.rows[SB_SPACE_ROW]
				if !rect_contains(row.r, ev.x, ev.y) do continue
				g_app.ctx_menu = {target_kind = .Space_Chat, target_idx = g_spaces.shown, pos_x = ev.x, pos_y = ev.y}
				if row.agent_idx >= 0 do g_app.ctx_menu.target_kind, g_app.ctx_menu.target_idx = .Agent, row.agent_idx
				on_space = true
			}
			if g_app.beh.overlay_count == 0 && sb_interactive && (on_space || sbg_list_hit(&sg, ev.x, ev.y)) {
				opened_ctx := on_space
				if on_space {
				} else if g, on := sbg_map_at(&sg, ev.x, ev.y); on { // a split's map: the whole of it
					g_app.ctx_menu = Ctx_Menu_State{target_kind = .Split_Whole, target_idx = g.si, pos_x = ev.x, pos_y = ev.y}
					opened_ctx = true
				}
				for ri in 0 ..< sg.row_count {
					if opened_ctx do break
					row := sg.rows[ri]
					if row.kind == .Agent && rect_contains(row.r, ev.x, ev.y) {
						sbsel_ctx_prepare(&g_app, &sg, ri) // sidebar_select.odin: bulk menu inside a selection
						g_app.ctx_menu = Ctx_Menu_State{
							target_kind = .Agent,
							target_idx  = row.agent_idx,
							pos_x       = ev.x,
							pos_y       = ev.y,
						}
						opened_ctx = true
						break
					} else if row.kind == .Split && rect_contains(row.r, ev.x, ev.y) {
						sbsel_ctx_prepare(&g_app, &sg, ri) // sidebar_select.odin
						focus_split_pane(&g_app, row.split_idx, -1 - row.agent_idx) // no session yet: its menu is about the pane
						g_app.ctx_menu = Ctx_Menu_State{target_kind = .Split, target_idx = row.split_idx, pos_x = ev.x, pos_y = ev.y}
						opened_ctx = true
						break
					}
				}
				if !opened_ctx {
					for grp in 0 ..< sg.group_count {
						if rect_contains(sg.group_hdr_r[grp], ev.x, ev.y) || rect_contains(sg.sbg.quiet_r[grp], ev.x, ev.y) {
							g_app.ctx_menu = Ctx_Menu_State{
								target_kind = .Group,
								target_idx  = grp,
								pos_x       = ev.x,
								pos_y       = ev.y,
							}
							opened_ctx = true
							break
						}
					}
				}
				if opened_ctx {
					ctx_count = build_ctx_menu_items(&g_app, &ctx_items)
					if ctx_count > 0 {
						ctx_h = f32(ctx_count) * 30.0 + 12.0
						ctx_x = clamp(ev.x, 8.0, max(8.0, width - ctx_w - 8.0))
						ctx_y = clamp(ev.y, 8.0, max(8.0, height - ctx_h - 8.0))
						ctx_popup_r = Rect{ctx_x, ctx_y, ctx_w, ctx_h}
						if behavior_open_overlay(&g_app.beh, Overlay_Layer{
							id = ID_CONTEXT_MENU, kind = .Dropdown,
							bounds = ctx_popup_r,
							roving_count = i32(ctx_count), roving_index = 0,
						}) {
							trigger_overlay_entrance(&g_app)
						}
					}
				}
			} else if hp := split_header_at(&g_app, active_si, ev.x, ev.y, hdr_h); hp >= 0 && g_app.beh.overlay_count == 0 && layer_at(&g_app, ev.x, ev.y) == .Sheet { // a pane's title: the menu its row has
				sp := &g_app.splits[active_si]
				g_app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = sp.panes[hp], pos_x = ev.x, pos_y = ev.y}
				if split_over_map(&g_app, active_si, sheet, ev.x, ev.y) do g_app.ctx_menu.target_kind, g_app.ctx_menu.target_idx = .Split_Whole, active_si
				else if split_is_draft(sp, hp) {
					focus_split_pane(&g_app, active_si, hp)
					g_app.ctx_menu.target_kind, g_app.ctx_menu.target_idx = .Split, active_si
				}
				ctx_count = build_ctx_menu_items(&g_app, &ctx_items)
				if ctx_count > 0 {
					ctx_h = f32(ctx_count) * 30.0 + 12.0
					ctx_x = clamp(ev.x, 8.0, max(8.0, width - ctx_w - 8.0))
					ctx_y = clamp(ev.y, 8.0, max(8.0, height - ctx_h - 8.0))
					ctx_popup_r = Rect{ctx_x, ctx_y, ctx_w, ctx_h}
					if behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CONTEXT_MENU, kind = .Dropdown, bounds = ctx_popup_r, roving_count = i32(ctx_count), roving_index = 0}) {
						trigger_overlay_entrance(&g_app)
					}
				}
			} else if layer_at(&g_app, ev.x, ev.y) == .Sheet && !is_home {
				// A file's name or picture in the chat: what can be done with the file (file_open.odin).
				ctx_file_diff_clear()
				g_ctx_file = {}
				t := zoom_thumb_at(cev.x, cev.y)
				in_reply := t != nil && t.key & ZOOM_KEY_KIND == ZOOM_KEY_MARKDOWN // a link too, which knows the file's diff
				if t != nil && !in_reply do ctx_file_set(zoom_thumb_path(t), "")
				if !active_no_composer && !g_ctx_file.valid {
					for li in 0 ..< g_app.words_wi.link_count {
						lk := g_app.words_wi.links[li]
						if !rect_contains(lk.r, cev.x, cev.y) || !ctx_file_is(lk.url) do continue
						link_cwd, _ := prt_thread_location(&g_app)
						ctx_file_set(lk.url, link_cwd)
						if mp, sc, ok := diff_session_find_file(link_cwd, active_tid, lk.url); ok {
							g_ctx_file_diff.valid = true
							changes_own(&g_ctx_file_diff.full_cwd,link_cwd)
							changes_own(&g_ctx_file_diff.full_path,mp)
							g_ctx_file_diff.scope = sc
						}
						break
					}
				}
				if in_reply && !g_ctx_file.valid && ctx_file_is(zoom_thumb_path(t)) do ctx_file_set(zoom_thumb_path(t), "") // in the other pane
				msg_row := g_ctx_file.valid ? -1 : msg_actions_row_at(&g_app, cev.x, cev.y)
				if msg_row >= 0 || g_ctx_file.valid {
					g_app.ctx_menu = Ctx_Menu_State{
						target_kind = msg_row >= 0 ? .Message : .File_Link,
						target_idx  = msg_row,
						pos_x       = ev.x,
						pos_y       = ev.y,
					}
					ctx_count = build_ctx_menu_items(&g_app, &ctx_items)
					if ctx_count > 0 {
						ctx_h = f32(ctx_count) * 30.0 + 12.0
						ctx_x = clamp(ev.x, 8.0, max(8.0, width - ctx_w - 8.0))
						ctx_y = clamp(ev.y, 8.0, max(8.0, height - ctx_h - 8.0))
						ctx_popup_r = Rect{ctx_x, ctx_y, ctx_w, ctx_h}
						if behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CONTEXT_MENU, kind = .Dropdown, bounds = ctx_popup_r, roving_count = i32(ctx_count), roving_index = 0}) {
							trigger_overlay_entrance(&g_app)
						}
					}
				} else if g_app.beh.overlay_count == 0 && rect_contains(sheet, ev.x, ev.y) {
					_ = edit_open_context_menu(&g_app, ev.x, ev.y, Edit_Env{active_is_term, active_is_note, active_is_browser, term_vp})
				}
			} else if g_app.beh.overlay_count == 0 && rect_contains(sheet, ev.x, ev.y) {
				_ = edit_open_context_menu(&g_app, ev.x, ev.y, Edit_Env{active_is_term, active_is_note, active_is_browser, term_vp})
			}

		case .Resize:
			g_app.chat_scroll.content_h = 0
			for pi in 0 ..< MAX_SPLIT_PANES {
				g_app.split_vis.pane_scrolls[pi].content_h = 0
			}

		case .Drag_Update:
			g_app.drag_hover_active = true
			g_app.drag_hover_x = ev.x
			g_app.drag_hover_y = ev.y
			drop_handle_update(ev.x, ev.y) // drop_overlay.odin
			sidebar_peek_update_pointer(&g_app, ev.x, ev.y, width, peek_r, sb_toggle_r)

		case .Drag_Leave:
			g_app.drag_hover_active = false
			drop_on_leave(&g_drop)

		case .Notify_Open:
			alerts_open_thread(&g_app, string(ev.text[:clamp(ev.text_len, 0, 64)]))

		case .Drop_Files:
			g_app.drag_hover_active = false
			dropped := make([dynamic]string, 0, 16, context.temp_allocator)
			pbuf: [1024]u8
			for di: i32 = 0; di < 256; di += 1 {
				pn := diri_os_take_dropped_path(di, raw_data(pbuf[:]), i32(len(pbuf)))
				if pn <= 0 do break
				append(&dropped, strings.clone(string(pbuf[:pn]), context.temp_allocator))
			}
			diri_os_clear_dropped_paths()
			_ = drop_deliver(&g_app, ev.x, ev.y, dropped[:]) // drop_overlay.odin: terminal, note, chat or composer under the pointer

		case .Scroll:
			// sidebar_swipe.odin: a sideways trackpad swipe on a session row marks it unread or settles it
			if spaces_swipe_event(&g_app, &sg, ev, sb_interactive && g_app.beh.overlay_count == 0) do continue // spaces.odin: sideways anywhere else in the sidebar
			if sb_swipe_event(&g_app, &sg, ev, sb_interactive && g_app.beh.overlay_count == 0) do continue
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_RECORDING_MODAL {
				cua_rec_modal_scroll(ev.dy)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_SETTINGS_DIALOG && g_app.settings_tab == .Events {
				_ = events_view_handle_scroll(&g_app.events_view, ev.x, ev.y, ev.dy, ev.phase)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_SETTINGS_DIALOG && (notify_settings_scroll(&g_app, ev.x, ev.y, ev.dy) || agent_defaults_settings_wheel(&g_app, ev.x, ev.y, ev.dy)) {
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_SETTINGS_DIALOG && settings_tab_scrolls(g_app.settings_tab) {
				g_vp := settings_general_vp(set_g.pane_r)
				if rect_contains(g_vp, ev.x, ev.y) {
					scroll_area_wheel(&g_app.settings_scroll, ev.dy, g_vp.h, ev.phase)
					set_g = compute_settings_geom(&g_app, width, height)
				}
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_CMD_MENU {
				behavior_set_roving_index(&g_app.beh, ID_CMD_MENU, i32(cmd_layout_wheel(cmd_r, ev.x, ev.y, ev.dy, int(top.roving_index))))
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_PR_ARTIFACT_MODAL {
				_ = pr_artifact_viewer_scroll(ev.dy)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_MODE_MENU {
				model_line_wheel(ev.x, ev.y, ev.dy)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_PROJECT_TARGET_MENU {
				pp_wheel(&g_app, ev.x, ev.y, ev.dy)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_TERM_FONT_MENU {
				tfp_wheel(&g_app, ev.x, ev.y, ev.dy)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_CHECKOUT_MENU {
				ckm_wheel(&g_app, checkout_popup_r, &ckm, ev.x, ev.y, ev.dy)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_SBG_MENU {
				sbg_menu_wheel(&g_app, ev.x, ev.y, ev.dy)
				continue
			}
			if g_app.beh.overlay_count == 0 && mention_popup_scroll(&g_app.mention_popup, ev.x, ev.y, ev.dy) do continue // agent_mentions.odin
			if on_peek {
				if (rect_contains(sg.list_vp_r, ev.x, ev.y) || rect_contains(sg.fixed_r, ev.x, ev.y)) && !sbu_moving(&g_app) {
					scroll_area_wheel(&g_app.sidebar_scroll, ev.dy, sg.list_vp_r.h, ev.phase)
					if ei + 1 < event_count do sg = compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r) // a click later in this frame finds the rows here
				}
				continue
			}
			if g_app.beh.overlay_count == 0 && words_tables_wheel(cev, &g_app.words_sel, g_app.words_wi.scroll_off) do continue // words_table_scroll.odin: sideways over a wide table or code block
			if g_app.beh.overlay_count == 0 && !active_no_composer && ask_ui_wheel(ev.x, ev.y, ev.dy, ev.phase) do continue // ask_ui.odin
			if g_app.beh.overlay_count == 0 && !active_no_composer && !is_home && fam_page_wheel(&g_app, ev.x, ev.y, ev.dy, ev.phase) do continue // family_zoom.odin
			if g_app.beh.overlay_count == 0 && tool_drawer_wheel(cev.x, cev.y, ev.dy) do continue // tool_inspector.odin: scroll inside expanded tool drawer
			if g_app.beh.overlay_count == 0 {
				// 1. Scroll inside expanded ThinkingSteps 312px bounded rail if hovered!
				scrolled_steps := false
				if !active_no_composer && active_live != nil {
					for si in 0 ..< g_app.steps_hit_count {
						sh := g_app.steps_hits[si]
						if sh.max_scroll_y > 1.0 && sh.list_r.w > 0 && rect_contains(sh.list_r, cev.x, cev.y) {
							if sh.msg_idx >= 0 && sh.msg_idx < len(active_live.messages) {
								ms := &active_live.messages[sh.msg_idx]
								old_sy := ms.steps_scroll_y
								ms.steps_scroll_y = clamp(ms.steps_scroll_y - ev.dy, 0.0, sh.max_scroll_y)
								if abs(ms.steps_scroll_y - old_sy) > 0.1 {
									scrolled_steps = true
								}
							}
							break
						}
					}
				}
				if scrolled_steps do continue
				// Attachment strip scrolls independently when wrapped past COMPOSER_ATT_MAX_ROWS.
				comp_max_sy := (!active_no_composer) ? composer_max_scroll_y(&g_app.composer_field, g_composer_footer.text_r) : 0.0
				if !active_no_composer && g_app.composer_att_hit.max_scroll_y > 0.5 && rect_contains(g_app.composer_att_hit.strip_r, ev.x, ev.y) {
					g_app.composer_att_scroll_y = clamp(g_app.composer_att_scroll_y - ev.dy, 0.0, g_app.composer_att_hit.max_scroll_y)
				} else if !active_no_composer && comp_max_sy > 0.5 && rect_contains(cgo_box_r(comp_r), ev.x, ev.y) {
					g_app.composer_field.scroll_y = clamp(g_app.composer_field.scroll_y - ev.dy, 0.0, comp_max_sy)
					g_app.composer_field.stick_bottom = (g_app.composer_field.scroll_y >= comp_max_sy - 2.0)
				} else if sb_interactive && (rect_contains(sg.list_vp_r, ev.x, ev.y) || rect_contains(sg.fixed_r, ev.x, ev.y)) {
					if sbu_moving(&g_app) do continue // sidebar_gather.odin
					was := scroll_shown(&g_app.sidebar_scroll)
					scroll_area_wheel(&g_app.sidebar_scroll, ev.dy, sg.list_vp_r.h, ev.phase)
					// The rows moved: a click later in this same frame finds them where they are now.
					if scroll_shown(&g_app.sidebar_scroll) != was && ei + 1 < event_count {
						sg = compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r)
					}
				} else if active_si >= 0 {
					sp := &g_app.splits[active_si]
					for pi in 0 ..< sp.pane_count {
						ai := sp.panes[pi]
						pr := g_app.split_vis.pane_rects[pi]
						p_full := skin_page_rect(Rect{pr.x, pr.y + hdr_h + 1, pr.w, max(0, pr.h - hdr_h - 1)})
						if ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Terminal {
							if rect_contains(p_full, ev.x, ev.y) {
								if ts := app_term_for_agent(&g_app, ai); ts != nil {
									_ = term_handle_scroll(ts, p_full, ev)
								}
								break
							}
						} else if ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Note {
							if rect_contains(p_full, ev.x, ev.y) {
								if ed := app_note_for_agent(&g_app, ai); ed != nil {
									_, _ = note_editor_handle_event(ed, ev, p_full, g_app.elapsed_sec)
								}
								break
							}
						} else if ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Phone {
							if rect_contains(p_full, ev.x, ev.y) {
								if pp := app_phone_for_agent(&g_app, ai); pp != nil {
									_ = phone_pane_handle_scroll(&g_app, pp, ev.x, ev.y, ev.dx, ev.dy)
								}
								break
							}
						} else if ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Plugin {
							if rect_contains(p_full, ev.x, ev.y) {
								plugin_tab_scroll(&g_app, ai, ev)
								break
							}
						} else if rect_contains(g_app.split_vis.pane_vp_rects[pi], ev.x, ev.y) {
							chat_follow_pane_wheel(&g_app, active_si, pi, ev) // chat_follow.odin
							break
						}
					}
				} else if active_is_term && rect_contains(term_vp, ev.x, ev.y) {
					if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil {
						_ = term_handle_scroll(ts, term_vp, ev)
					}
				} else if active_is_note && rect_contains(term_vp, ev.x, ev.y) {
					if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
						_, _ = note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
					}
				} else if active_is_phone && rect_contains(term_vp, ev.x, ev.y) {
					if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
						_ = phone_pane_handle_scroll(&g_app, pp, ev.x, ev.y, ev.dx, ev.dy)
					}
				} else if active_is_plugin && rect_contains(term_vp, ev.x, ev.y) {
					plugin_tab_scroll(&g_app, g_app.active_agent, ev)
				} else if !is_home && !active_no_composer && rect_contains(chat_vp, ev.x, ev.y) {
					g_app.msg_scroller.scrubbing = false
					chat_follow_on_wheel(&g_app, ev, chat_vp.h) // chat_follow.odin
					g_app.agents[g_app.active_agent].saved_scroll_offset = g_app.chat_scroll.offset
					g_app.agents[g_app.active_agent].has_saved_scroll = true
				}
			}

		case .Middle_Click:
			g_app.mouse_x = ev.x
			g_app.mouse_y = ev.y
			if g_app.beh.overlay_count == 0 && sb_interactive && g_app.sb_drag.phase == nil {
				if rect_contains(sg.fixed_r, ev.x, ev.y) {
					row := sg.rows[SB_SPACE_ROW]
					if row.agent_idx >= 0 && rect_contains(row.r, ev.x, ev.y) do sbc_close_one(&g_app, row.agent_idx)
					continue
				}
				if rect_contains(sg.list_vp_r, ev.x, ev.y) {
					sbc_middle_click(&g_app, &sg, ev.x, ev.y)
					continue
				}
			}
			if g_app.beh.overlay_count > 0 do continue
			if active_si >= 0 { // the terminal under the pointer, focused or not
				sp := &g_app.splits[active_si]
				for pi in 0 ..< sp.pane_count {
					pr := g_app.split_vis.pane_rects[pi]
					if !rect_contains(pr, ev.x, ev.y) do continue
					if ev.y < pr.y + hdr_h { // a pane's title works like its part of the sidebar pill
						sbc_close_pane(&g_app, active_si, pi)
						break
					}
					if split_is_draft(sp, pi) do continue
					_ = term_middle_click(app_term_for_agent(&g_app, sp.panes[pi]), skin_page_rect(Rect{pr.x, pr.y + hdr_h + 1, pr.w, max(0, pr.h - hdr_h - 1)}), ev)
				}
			} else if active_is_term {
				_ = term_middle_click(app_term_for_agent(&g_app, g_app.active_agent), term_vp, ev)
			}
			if !is_home && !active_no_composer && rect_contains(chat_vp, ev.x, ev.y) {
				for lk in g_app.words_wi.links[:g_app.words_wi.link_count] {
					if !rect_contains(lk.r, cev.x, cev.y) do continue
					if strings.has_prefix(lk.url, FILE_LINK_SCHEME) do break // not a page to open
					diri_os_open_url(strings.clone_to_cstring(lk.url, context.temp_allocator))
					break
				}
			}

		case .Key_Down:
			feature_tips_note_key(&g_app) // feature_tips.odin
			if sbc_confirm_key(&g_app, ev) do continue // sidebar_close.odin
			if chip_confirm_key(&g_app, ev) do continue // chip_need.odin
			if split_drag_key(&g_app, &sg, ev) do continue // split_hold.odin
			keys_ctx := keys_app_ctx(&g_app) // keybindings.odin
			// Commands checked before open menus and fields see the key (⌘↑ ⌘↓ ⌘R).
			#partial switch kc := keys_resolve(&g_keys, ev, keys_ctx, .Early); kc {
			case .Pane_Left, .Pane_Right, .Pane_Up, .Pane_Down:
				dx := kc == .Pane_Left ? -1 : kc == .Pane_Right ? 1 : 0
				dy := kc == .Pane_Up ? -1 : kc == .Pane_Down ? 1 : 0
				if split_focus_toward(&g_app, active_si, dx, dy) do continue // toolbar.odin
				// No pane that way: ⌘⌥↑ / ⌘⌥↓ go to the session before / after, like ⌘[ / ⌘] in one pane.
				if dy != 0 do cycle_sidebar_session(&g_app, &sg, dy)
				continue
			case .Pane_Move_Left, .Pane_Move_Right, .Pane_Move_Up, .Pane_Move_Down:
				dx := kc == .Pane_Move_Left ? -1 : kc == .Pane_Move_Right ? 1 : 0
				dy := kc == .Pane_Move_Up ? -1 : kc == .Pane_Move_Down ? 1 : 0
				_ = split_move_toward(&g_app, dx, dy) // split_hold.odin
				continue
			case .Pane_Big: // with a message waiting in this chat ⇧⌘↩ sends it, below
				if active_si < 0 || (active_live != nil && len(active_live.queued) > 0) do break
				split_toggle_big(&g_app, active_si, g_app.splits[active_si].focused) // split_motion.odin
				continue
			case .Session_Previous:
				cycle_sidebar_session(&g_app, &sg, -1)
				continue
			case .Session_Next:
				cycle_sidebar_session(&g_app, &sg, 1)
				continue
			case .Session_Rename:
				_ = rename_start(&g_app, g_app.active_agent) // session_rename.odin
				continue
			case .Space_Next, .Space_Previous, .Space_1 ..= .Space_6:
				if spaces_key(&g_app, kc, ev.phase & KEY_PHASE_REPEAT != 0) do continue // spaces.odin
			}
			if ev.key == .Escape && sbu_drop(&g_app) do continue // sidebar_gather.odin: the grip goes back
			if layers_popup_key(&g_app, ev) do continue // layers.odin: the composer's open menu or picker
			if clip_peek_key(&g_app, ev, !comp.stop && prompt_suggestion_visible(&g_app, active_live)) do continue // clip_peek.odin
			if project_style_handle_key(&g_app, ev) do continue // project_style.odin
			if ev.key == .Escape && g_app.beh.overlay_count == 0 && !active_no_composer && !is_home && fam_page_escape(&g_app) do continue // family_zoom.odin
			if ev.key == .Escape && g_app.beh.overlay_count == 0 && (cvoice_escape(&g_app) || msg_edit_escape(&g_app)) do continue
			if active_live != nil && !active_no_composer && msg_sel_bar_key(&g_app, ev) do continue // message_actions.odin
			if settings_page_key(&g_app, ev) do continue // settings_tabs.odin: the open page's fields and menus
			if prompt_stash_handle_key(&g_app, ev, g_app.beh.overlay_count == 0 && !active_no_composer) do continue // prompt_stash.odin
			if sbsel_handle_key(&g_app, &sg, ev, g_app.composer_field.len == 0, active_no_composer) do continue // sidebar_select.odin
			if !is_home && !active_no_composer && !cgo_away(&g_app) && ask_ui_handle_key(&g_app, ev) do continue // ask_ui.odin
			if !is_home && !active_no_composer && !cgo_away(&g_app) && fam_composer_key(&g_app, ev) do continue // family_line.odin
			// ⌘X/⌘C/⌘V/⌘A/⌘Z/⌘⇧Z (keys, Edit menu, right-click menu) for whichever surface has focus.
			if ecmd := edit_cmd_from_key(ev.key, ev.mods); ecmd != .None {
				eres := edit_dispatch(&g_app, ecmd, Edit_Env{active_is_term, active_is_note, active_is_browser, term_vp})
				if eres.cmd_field_changed {
					cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
					behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(min(cmd_count, 8)))
				}
				pp_sync(&g_app)
				tfp_sync(&g_app)
				if eres.handled || g_app.beh.overlay_count > 0 do continue // never leak edit keys under an open overlay
			}
			if active_is_note && g_app.beh.overlay_count == 0 {
				if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil && note_editor_claims_key(ed, ev) {
					_, _ = note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec) // ⌘D duplicates selected blocks
					continue
				}
			}
			// Every other command (keybindings.odin). A key no command has goes on to the fields,
			// menus and the terminal below, as before.
			kc := keys_resolve(&g_keys, ev, keys_ctx, .Late)
			if kc != .None && (ev.mods & MOD_CMD) == 0 {
				if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_RECORDING_MODAL do kc = .None // its own keys
			}
			#partial switch kc {
			case .Canvas_Out, .Canvas_In, .Canvas_All: // canvas.odin
				canvas_request(kc == .Canvas_Out ? .Out : kc == .Canvas_In ? .In : .All)
				continue
			case .Zoom_In, .Zoom_Out, .Zoom_Reset:
				prev_z := g_app.ui_zoom
				new_z := prev_z
				if kc == .Zoom_Reset {
					new_z = 1.0
				} else if kc == .Zoom_In {
					new_z = clamp(f32(int(prev_z * 10.0 + 0.5) + 1) * 0.1, UI_ZOOM_MIN, UI_ZOOM_MAX)
				} else {
					new_z = clamp(f32(int(prev_z * 10.0 + 0.5) - 1) * 0.1, UI_ZOOM_MIN, UI_ZOOM_MAX)
				}
				g_app.ui_zoom = new_z
				g_app.zoom_toast_timer = 1.15
				diri_os_set_ui_zoom(new_z)
				g_app.mouse_x *= prev_z / new_z // the pointer didn't move; the points did
				g_app.mouse_y *= prev_z / new_z
				g_app.chat_scroll.content_h = 0
				if active_si >= 0 {
					for pi in 0 ..< g_app.splits[active_si].pane_count {
						g_app.split_vis.pane_scrolls[pi].content_h = 0
					}
				}
				persist_prefs_to_daemon(&g_app)
				continue
			case .Terminal_New, .Terminal_New_Session:
				for g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				}
				_ = terminal_open_here(&g_app, kc == .Terminal_New)
				active_is_term = !is_home && g_app.active_agent >= 0 && g_app.active_agent < g_app.agent_count && row_kind(&g_app.agents[g_app.active_agent]) == .Terminal
				continue
			case .Palette_Open:
				g_app.beh.focus_visible = true
				g_app.sidebar_peeking = false
				g_app.peek_sp.target = 0
				field_clear(&g_app.cmd_field)
				cmd_count = build_command_entries(&g_app, "", &cmd_entries)
				if behavior_toggle_overlay(&g_app.beh, Overlay_Layer{
					id = ID_CMD_MENU, kind = .Modal,
					bounds = cmd_r, trigger_id = ID_CMD_TRIG,
					initial_focus_id = ID_CMD_INPUT,
					roving_count = i32(cmd_count),
					roving_index = cmd_count > 0 ? 0 : -1,
				}) {
					trigger_overlay_entrance(&g_app)
				}
				continue
			case .Folder_Open:
				folder_palette_toggle(&g_app)
				cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
				behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
				continue
			case .Browser_New:
				when HAS_BROWSER {
					for g_app.beh.overlay_count > 0 {
						behavior_dismiss_top(&g_app.beh)
					}
					execute_launcher_item(&g_app, Launcher_Item{kind = .Browser, id = "tool:browser"}, -2, false)
					continue
				}
			case .Note_New:
				for g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				}
				execute_launcher_item(&g_app, Launcher_Item{kind = .Notes, id = "tool:notes"}, -2, false)
				continue
			case .Session_New:
				for g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				}
				grp := (g_app.active_agent >= 0 && g_app.active_agent < g_app.agent_count) ? g_app.agents[g_app.active_agent].group : g_app.new_chat_group
				start_new_session_default(&g_app, max(-1, grp))
				continue
			case .Session_Reopen:
				for g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				}
				_ = sbsel_undo(&g_app) // sidebar_select.odin: a bulk close reopens as one
				continue
			case .Pane_Split_Right, .Pane_Split_Down:
				// A new session in a pane right of / below the focused one (split_panes.odin)
				for g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				}
				_ = split_open_draft(&g_app, kc == .Pane_Split_Down ? .Column : .Row)
				continue
			case .Tab_Close:
				if g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				} else {
					sbc_close_key(&g_app, &sg) // sidebar_close.odin
				}
				continue
			case .Session_1 ..= .Session_9:
				for g_app.beh.overlay_count > 0 {
					behavior_dismiss_top(&g_app.beh)
				}
				select_sidebar_slot(&g_app, &sg, int(kc) - int(Key_Cmd.Session_1) + 1)
				continue
			case .Pane_Previous, .Pane_Next:
				dir := kc == .Pane_Next ? 1 : -1
				if active_si >= 0 {
					sp := &g_app.splits[active_si]
					next_p := (sp.focused + dir + sp.pane_count) % sp.pane_count
					focus_split_pane(&g_app, active_si, next_p)
				} else {
					cycle_sidebar_session(&g_app, &sg, dir) // one pane: the session before / after
				}
				continue
			case .Session_Previous, .Session_Next:
				cycle_sidebar_session(&g_app, &sg, kc == .Session_Next ? 1 : -1)
				continue
			case .Session_Rename: // a key of the person's own; the defaults are early
				_ = rename_start(&g_app, g_app.active_agent)
				continue
			case .History_Open:
				history_open(&g_app) // history_palette.odin (its own key is read there first)
				continue
			case .Chat_Find:
				if chat_find_open(&g_app) do continue // chat_find.odin; nothing to search: the key passes on
			case .Chat_Prev_Turn:
				_ = chat_jump_turn(&g_app, -1, chat_vp.h) // turn_nav.odin
				continue
			case .Chat_Next_Turn:
				_ = chat_jump_turn(&g_app, 1, chat_vp.h) // turn_nav.odin
				continue
			case .Effort_Decrease, .Effort_Increase:
				on_side := side_chat_showing() && g_app.beh.focused_id == ID_SIDE_CHAT
				step_spec := on_side ? model_spec_by_id(side_model_id()) : model_current(&g_app)
				if next_e, changed := effort_step(&g_app, step_spec, kc == .Effort_Increase ? 1 : -1, on_side); changed {
					effort_toast_show(next_e, step_spec)
				}
				continue
			case .Sidebar_Toggle:
				toggle_sidebar_open(&g_app)
				continue
			case .Sidebar_Flip:
				toggle_sidebar_side(&g_app)
				continue
			case .Space_Next, .Space_Previous, .Space_1 ..= .Space_6: // keys of the person's own; the defaults are early
				if spaces_key(&g_app, kc, ev.phase & KEY_PHASE_REPEAT != 0) do continue
			case .Sidebar_Active:
				if ev.phase & KEY_PHASE_REPEAT == 0 do sbu_toggle(&g_app, false) // sidebar_gather.odin; held, it would flip back and forth
				continue
			case .Theme_Toggle:
				toggle_dark_mode(&g_app)
				continue
			case .Privacy_Mode:
				privacy_mode_toggle()
				continue
			case .Settings_Keyboard:
				g_app.beh.focus_visible = true
				g_app.sidebar_peeking = false
				g_app.peek_sp.target = 0
				if behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG) && g_app.settings_tab == .Keyboard {
					behavior_dismiss_top(&g_app.beh)
				} else {
					settings_open_tab(&g_app, .Keyboard, set_g.dlg_r, sg.settings_r) // update_row.odin
				}
				continue
			case .Settings_Open:
				g_app.beh.focus_visible = true
				g_app.sidebar_peeking = false
				g_app.peek_sp.target = 0
				if behavior_toggle_overlay(&g_app.beh, Overlay_Layer{
					id = ID_SETTINGS_DIALOG, kind = .Modal,
					bounds = set_g.dlg_r, trigger_bounds = sg.settings_r,
					trigger_id = ID_SETTINGS_TRIG, initial_focus_id = ID_SETTINGS_CLOSE,
					trap_focus = true,
				}) {
					if g_app.settings_tab == .Help do help_settings_on_open()
					trigger_overlay_entrance(&g_app)
				}
				continue
			}
			if (ev.mods & MOD_CMD) != 0 && ev.key == .V {
				if g_app.beh.overlay_count == 0 && active_is_term {
					_ = term_paste_clipboard(app_term_for_agent(&g_app, g_app.active_agent))
				} else if g_app.beh.overlay_count == 0 && active_is_note {
					if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
						_, tchg := note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
						if tchg && len(ed.doc.title) > 0 {
							tn := min(len(ed.doc.title), len(g_app.agents[g_app.active_agent].title_buf))
							copy(g_app.agents[g_app.active_agent].title_buf[:tn], ed.doc.title[:tn])
							g_app.agents[g_app.active_agent].title_len = tn
						}
					}
				} else if g_app.beh.overlay_count == 0 && active_is_plugin {
					_ = plugin_tab_key(&g_app, g_app.active_agent, ev)
				} else if g_app.beh.overlay_count == 0 && active_is_browser {
					if bt := app_browser_for_agent(&g_app, g_app.active_agent); bt != nil && bt.editing_url {
						pbuf: [1024]u8
						pn := diri_os_clipboard_get(raw_data(pbuf[:]), i32(len(pbuf)))
						if pn > 0 do _ = field_append_text(&bt.url_field, string(pbuf[:pn]), false)
					}
				} else {
					// First check if macOS clipboard contains an image/screenshot or Finder files!
					attached_clip := false
					if g_app.beh.overlay_count == 0 {
						attached_clip = composer_paste_files(&g_app) // composer_paste.odin
						if !attached_clip && g_app.beh.focused_id != ID_CMD_INPUT && composer_paste_as_file(&g_app, (ev.mods & MOD_SHIFT) != 0) {
							attached_clip = true
							g_app.beh.focused_id = ID_COMPOSER_INPUT
						}
					}
					if !attached_clip {
						pbuf: [FIELD_CAP]u8 = ---
						pn := diri_os_clipboard_get(raw_data(pbuf[:]), i32(len(pbuf)))
						if pn > 0 {
							dst_f := &g_app.composer_field
							if g_app.beh.focused_id == ID_CMD_INPUT && behavior_is_open(&g_app.beh, ID_CMD_MENU) {
								dst_f = &g_app.cmd_field
							}
							pasted := string(pbuf[:pn])
							if dst_f == &g_app.composer_field do pasted = composer_inline_paste(pasted) // inline_images.odin
							_ = field_append_text(dst_f, pasted, dst_f == &g_app.composer_field)
							if dst_f == &g_app.cmd_field {
								cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
								behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
							} else if dst_f == &g_app.composer_field {
								mention_popup_sync(&g_app.mention_popup, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
							}
						}
					}
				}
				continue
			}
			if (ev.mods & MOD_CMD) != 0 && ev.key == .X {
				if g_app.beh.overlay_count == 0 && active_is_note {
					if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
						_, _ = note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
					}
					continue
				}
				if g_app.beh.overlay_count == 0 && active_is_term {
					if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil && term_has_selection(ts) {
						_ = term_copy_selection(ts)
					}
					continue
				}
				dst_f := &g_app.composer_field
				if g_app.beh.focused_id == ID_CMD_INPUT && behavior_is_open(&g_app.beh, ID_CMD_MENU) {
					dst_f = &g_app.cmd_field
				}
				if dst_f.len > 0 {
					sel_f := field_selected_text(dst_f)
					if len(sel_f) > 0 {
						field_copy_text(dst_f, sel_f)
						_ = field_delete_selection(dst_f)
					} else {
						ct := field_str(dst_f)
						field_copy_text(dst_f, ct)
						field_clear(dst_f)
					}
					if dst_f == &g_app.cmd_field {
						cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
						behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
					}
				} else {
					_ = chat_copy_selection(&g_app) // copy_sheen.odin
				}
				continue
			}
			if (ev.mods & MOD_CMD) != 0 && ev.key == .C {
				if g_app.beh.overlay_count == 0 && active_is_note {
					if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
						_, _ = note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
					}
					continue
				}
				if g_app.beh.overlay_count == 0 && active_is_term {
					if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil && term_has_selection(ts) {
						_ = term_copy_selection(ts)
					}
					continue
				}
				if !chat_copy_selection(&g_app) && g_app.beh.focused_id == ID_COMPOSER_INPUT && g_app.composer_field.len > 0 {
					sel_f := field_selected_text(&g_app.composer_field)
					_ = composer_inline_copy(len(sel_f) > 0 ? sel_f : field_str(&g_app.composer_field))
				}
				continue
			}
			if (ev.mods & MOD_CMD) != 0 && ev.key == .Z {
				if (ev.mods & MOD_SHIFT) != 0 {
					// ⌘⇧Z: Redo closing session
					_ = sbsel_redo(&g_app)
				} else if g_app.beh.overlay_count == 0 && !active_is_term && g_app.composer_field.len == 0 {
					if undo_send_key(&g_app) do continue
					_ = sbsel_undo(&g_app) // sidebar_select.odin: also a bulk archive
				}
				continue
			}
			if (ev.mods & MOD_CMD) == 0 {
				if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_RECORDING_MODAL {
					if cua_rec_modal_key(&g_app, ev.key) do continue
				}
				if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_CUA_ONBOARDING_MODAL {
					if cua_onboarding_key(&g_app, ev.key) do continue
				}
			}

			if agents_page_key(&g_app, ev) || folder_palette_handle_key(&g_app, ev) || remote_palette_handle_key(&g_app, ev) {
				cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
				behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_MODE_MENU {
				if pick, used, close := model_line_event(ev); used {
					if len(pick) > 0 do model_line_take(&g_app, pick)
					if len(pick) > 0 || close do behavior_dismiss_top(&g_app.beh)
					continue
				}
			}
			dlg_ring := [?]Widget_Id{ID_SETTINGS_CLOSE}
			pp_sync(&g_app)
			tfp_sync(&g_app)
			if pph_key(&g_app, ev) do continue // project_picker_host.odin: into a folder, the menu stays
			outcome, oid, idx := behavior_key_down(&g_app.beh, ev.key, ev.mods, dlg_ring[:])
			if outcome == .Roving_Moved && oid == ID_PROJECT_TARGET_MENU do pp_follow(int(idx))
			if outcome == .Roving_Moved && oid == ID_TERM_FONT_MENU do tfp_follow(int(idx))
			if outcome == .Roving_Moved && oid == ID_CHECKOUT_MENU do ckm_follow(&ckm, int(idx))
			if outcome == .Roving_Moved && oid == ID_SBG_MENU do sbg_menu_follow(&g_app, int(idx))
			if outcome == .Roving_Confirmed {
				want_split := (ev.mods & MOD_SHIFT) != 0
				n := int(idx)
				switch oid {
				case ID_CMD_MENU:
					if n >= 0 && n < cmd_count do execute_command(&g_app, cmd_entries[n], set_g.dlg_r, sg.settings_r, want_split)
				case ID_MODE_MENU:
					if n >= 0 && n < len(model_cat) do model_line_take(&g_app, model_cat[n].id)
				case ID_SETTINGS_SELECT_MENU:
					if n >= 0 && n < sel_opt_count do apply_settings_select(&g_app, g_app.settings_select, n)
				case ID_CONTEXT_MENU:
					if n >= 0 && n < ctx_count do execute_ctx_action(&g_app, ctx_items[n].action, ctx_items[n].arg)
				case ID_SBG_MENU:
					sbg_menu_confirm(&g_app, n, false)
				case ID_BC_MENU:
					bc_menu_confirm(&g_app, n)
				case ID_PROJECT_PICKER_MENU:
					if n >= 0 && n < picker_count do execute_launcher_item(&g_app, picker_items[n], g_app.picker_group, want_split)
				case ID_MORE_LAUNCHERS_MENU:
					if n >= 0 && n < lg.more_count do execute_launcher_item(&g_app, lg.more_items[n], g_app.new_chat_group, want_split)
				case ID_PROJECT_TARGET_MENU:
					pp_confirm(&g_app, n)
				case ID_TERM_FONT_MENU:
					tfp_confirm(&g_app, n)
				case ID_CHECKOUT_MENU:
					ckm_execute(&g_app, &ckm, n)
				case ID_BROWSER_VIEWPORT_MENU:
					browser_vp_menu_apply_row(&g_app, n)
				case ID_BROWSER_SERVERS_MENU:
					browser_srv_menu_apply(&g_app, n)
				case ID_PHONE_DEVICE_MENU:
					phone_device_menu_apply_row(&g_app, n)
				}
				continue
			}
			if outcome != .None do continue
			if pp_field_event(&g_app, ev) do continue // project_picker.odin
			if tfp_field_event(&g_app, ev) do continue // term_font_picker.odin
			if ckm_field_event(&g_app, &ckm, ev) { // remote_checkout.odin
				checkout_popup_r, ckm = ckm_popup_rect(&g_app, ckm_pill(&lg), width, height)
				continue
			}

			if g_app.beh.focused_id == ID_CMD_INPUT && behavior_is_open(&g_app.beh, ID_CMD_MENU) {
				if field_handle_event(&g_app.cmd_field, ev) {
					cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
					behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
				}
			} else if g_app.beh.overlay_count == 0 {
				if g_app.events_view.editing_appr_n > 0 {
					if ev.key == .Escape {
						events_view_cancel_edit_approval(&g_app.events_view)
					} else if ev.key == .Enter && (ev.mods & MOD_CMD) != 0 {
						aid := events_view_editing_id(&g_app.events_view)
						draft := field_str(&g_app.events_view.edit_field)
						_ = daemon_client_events_approve_action(&g_app.client, aid, draft, true)
						events_view_cancel_edit_approval(&g_app.events_view)
					} else {
						field_handle_event(&g_app.events_view.edit_field, ev)
					}
					continue
				}
				if active_is_term {
					_ = term_handle_key_event(app_term_for_agent(&g_app, g_app.active_agent), ev)
					continue
				}
				if active_is_browser {
					if bt := app_browser_for_agent(&g_app, g_app.active_agent); bt != nil {
						bact, consumed := browser_toolbar_handle_event(bt, ev)
						if bact != .None do browser_apply_toolbar_action(&g_app, bt, bact)
						if consumed do continue
					}
					continue
				}
				if active_is_plugin {
					_ = plugin_tab_key(&g_app, g_app.active_agent, ev)
					continue
				}
				if active_is_phone {
					if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
						_ = phone_pane_handle_key(&g_app, pp, ev)
					}
					continue
				}
				if active_is_note {
					if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
						_, tchg := note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
						if tchg && len(ed.doc.title) > 0 {
							tn := min(len(ed.doc.title), len(g_app.agents[g_app.active_agent].title_buf))
							copy(g_app.agents[g_app.active_agent].title_buf[:tn], ed.doc.title[:tn])
							g_app.agents[g_app.active_agent].title_len = tn
						}
					}
					continue
				}
				if !comp.stop && prompt_suggestion_key(&g_app, active_live, ev) do continue
				// Esc stops the turn, like the round Stop button. Popups, modals, find bar,
				// text selections, question cards, and IME composition take Esc first.
				if ev.key == .Escape && ev.mods == 0 {
					has_comp_sel := g_app.composer_field.sel_anchor >= 0 && g_app.composer_field.sel_anchor != g_app.composer_field.cursor
					if !chat_find_is_open() && !has_comp_sel && g_app.composer_field.marked_len == 0 && cgo_escape(&g_app) do continue // composer_go.odin
					switch chat_escape_decide(chat_find_is_open(), has_comp_sel, comp.stop, is_home, g_app.composer_field.marked_len > 0) {
					case .Close_Find:
						chat_find_close(&g_app)
						continue
					case .Clear_Composer_Selection:
						g_app.composer_field.sel_anchor = -1
						continue
					case .Stop_Turn:
						stop_active_agent(&g_app)
						continue
					case .None:
					}
				}
				// ⌥↑ opens the newest waiting message; then ⌥↑ and ⌥↓ move it. Plain arrows walk the empty box.
				if ev.key == .Up && (ev.mods & MOD_ALT) != 0 && active_live != nil && len(active_live.queued) > 0 && g_app.composer_field.len == 0 && !cgo_away(&g_app) {
					queue_chat_edit(&g_app, active_live, len(active_live.queued) - 1)
					continue
				}
				if cgo_arrow(&g_app, active_live, ev) do continue // composer_go.odin
				if ev.key == .Enter {
					has_draft := g_app.composer_field.len > 0 || len(g_app.composer_attachments) > 0 || g_paste_chips.n > 0 || g_secret_chips.n > 0
					// ⌘⇧Enter sends every waiting message now, leaving any draft alone.
					if (ev.mods & MOD_CMD) != 0 && (ev.mods & MOD_SHIFT) != 0 {
						if comp.busy do queue_chat_steer(&g_app, active_live, -1, true)
						else do queue_chat_steer(&g_app, active_live, 0)
						continue
					}
					if (ev.mods & (MOD_SHIFT | MOD_ALT)) == 0 && cgo_enter(&g_app, active_live, comp, (ev.mods & MOD_CMD) != 0 ? Followup_Mode.Steer : .Queue) do continue // composer_go.odin
					// Nothing typed: ⌘Enter sends the first waiting message now; so does Enter when the agent is stopped.
					if !has_draft && g_cq.n == 0 && (ev.mods & (MOD_SHIFT | MOD_ALT)) == 0 && active_live != nil && len(active_live.queued) > 0 && ((ev.mods & MOD_CMD) != 0 || !comp.busy) {
						for &q, qi in active_live.queued do if !q.steer {
							queue_chat_steer(&g_app, active_live, qi)
							break
						}
						continue
					}
					// ⌘Enter goes now; Enter while the agent works waits for it.
					if (ev.mods & MOD_CMD) != 0 {
						txt := field_str(&g_app.composer_field)
						if len(txt) > 0 || len(g_app.composer_attachments) > 0 || g_paste_chips.n > 0 || g_secret_chips.n > 0 {
							submit_prompt(&g_app, txt, false, .Steer)
						}
						continue
					}
					if (ev.mods & (MOD_SHIFT | MOD_ALT)) != 0 {
						g_app.beh.focused_id = ID_COMPOSER_INPUT
						_ = field_append_text(&g_app.composer_field, "\n", true)
						continue
					}
					txt := field_str(&g_app.composer_field)
					if len(txt) > 0 || len(g_app.composer_attachments) > 0 || g_paste_chips.n > 0 || g_secret_chips.n > 0 do submit_prompt(&g_app, txt, false)
					continue
				}
				if ev.key == .Backspace && (ev.mods & MOD_CMD) != 0 && cgo_remove_emptied(&g_app, active_live) do continue // composer_go.odin
				if ev.key == .Backspace && (composer_secrets_backspace(&g_app) || composer_paste_chips_backspace(&g_app)) do continue // empty input: drop last secret / paste chip
				if voice_on_user_typing(&g_app.voice) {
					voice_stop_all(&g_app.voice)
				}
				g_app.beh.focused_id = ID_COMPOSER_INPUT
				mt_used, mt_prev := composer_mentions_before(&g_app.composer_field, ev) // atomic @ tokens (mention_tokens.odin)
				if !mt_used {
					composer_dust_arm_key(&g_app.composer_field, ev) // composer_dust.odin
					field_handle_event(&g_app.composer_field, ev)
					composer_dust_disarm()
				}
				composer_mentions_after(&g_app.composer_field, mt_prev)
				mention_popup_sync(&g_app.mention_popup, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
			}

		case .Text, .IME_Marked:
			g_app.sbsel.focus = false // typed text goes to the composer; the sidebar keys let go
			if !layer_blocked(&g_app, .Secret_Popover) && composer_secrets_handle_text(&g_app, ev) do continue // composer_secrets.odin
			if settings_page_text(&g_app, ev) do continue // settings_tabs.odin
			if pp_field_event(&g_app, ev) do continue // project_picker.odin
			if tfp_field_event(&g_app, ev) do continue // term_font_picker.odin
			if ckm_field_event(&g_app, &ckm, ev) { // remote_checkout.odin
				checkout_popup_r, ckm = ckm_popup_rect(&g_app, ckm_pill(&lg), width, height)
				continue
			}
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_MODE_MENU {
				_, _, _ = model_line_event(ev)
				continue
			}
			if active_live != nil && !active_no_composer && msg_sel_bar_key(&g_app, ev) do continue // message_actions.odin
			if !is_home && !active_no_composer && !cgo_away(&g_app) && ask_ui_handle_text(&g_app, ev) do continue // digit shortcuts (ask_ui.odin / approvals_ui.odin / events_view.odin)
			if g_app.beh.focused_id == ID_CMD_INPUT && behavior_is_open(&g_app.beh, ID_CMD_MENU) {
				if field_handle_event(&g_app.cmd_field, ev) {
					cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
					behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
				}
			} else if g_app.beh.overlay_count == 0 {
				if g_app.events_view.editing_appr_n > 0 {
					field_handle_event(&g_app.events_view.edit_field, ev)
					continue
				}
				if active_is_term {
					_ = term_handle_text_event(app_term_for_agent(&g_app, g_app.active_agent), ev)
					continue
				}
				if active_is_browser {
					if bt := app_browser_for_agent(&g_app, g_app.active_agent); bt != nil && bt.editing_url {
						bact, _ := browser_toolbar_handle_event(bt, ev)
						if bact != .None do browser_apply_toolbar_action(&g_app, bt, bact)
					}
					continue
				}
				if active_is_phone {
					if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
						_ = phone_pane_handle_key(&g_app, pp, ev)
					}
					continue
				}
				if active_is_note {
					if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
						_, tchg := note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
						if tchg && len(ed.doc.title) > 0 {
							tn := min(len(ed.doc.title), len(g_app.agents[g_app.active_agent].title_buf))
							copy(g_app.agents[g_app.active_agent].title_buf[:tn], ed.doc.title[:tn])
							g_app.agents[g_app.active_agent].title_len = tn
						}
					}
					continue
				}
				if active_is_plugin {
					_ = plugin_tab_text(&g_app, g_app.active_agent, ev)
					continue
				}
				if voice_on_user_typing(&g_app.voice) {
					voice_stop_all(&g_app.voice)
				}
				g_app.beh.focused_id = ID_COMPOSER_INPUT
				field_handle_event(&g_app.composer_field, ev)
				mention_popup_sync(&g_app.mention_popup, field_str(&g_app.composer_field), field_cursor(&g_app.composer_field))
			}

		case .Mouse_Down:
			g_app.note_press = {}
			g_app.mouse_x = ev.x
			g_app.mouse_y = ev.y
			g_app.mouse_down = true
			g_app.sbsel.focus = false // sidebar_select.odin: a press on a sidebar row takes it back

			_, dismissed := behavior_pointer_down(&g_app.beh, ev.x, ev.y)
			if dismissed do continue
			if g_app.beh.overlay_count == 0 && !active_no_composer && mention_popup_mouse_down(&g_app, cgo_box_r(comp_r), ev.x, ev.y) do continue // agent_mentions.odin
			on_sheet := layer_at(&g_app, ev.x, ev.y) == .Sheet // layers.odin: else a menu's, or the peeking sidebar's
			if on_sheet && int(ev.key) == 1 && ev.mods == 0 do g_app.note_press = note_hit_at(&g_app, cev.x, cev.y)
			if on_sheet && !active_no_composer && perm_ui_mouse_down(&g_app, ev.x, ev.y, is_home) do continue // approvals_ui.odin
			if on_sheet && !is_home && !active_no_composer && ctx_pop_mouse_down(&g_app, ev.x, ev.y) do continue // context_popover.odin
			if on_sheet && !active_no_composer && prompt_stash_mouse_down(&g_app, ev.x, ev.y) do continue // prompt_stash.odin
			if on_sheet && !is_home && !active_no_composer && (fam_line_press(&g_app, ev.x, ev.y) || fam_ask_press(&g_app, ev) || fam_page_press(&g_app, ev.x, ev.y)) do continue // family_line.odin
			if on_sheet && !is_home && todo_dock_mouse_down(app_active_store_thread(&g_app), ev.x, ev.y) do continue // agent_events_ui.odin
			if on_sheet && !is_home && plan_card_mouse_down(&g_app, ev.x, ev.y) do continue // agent_events_ui.odin
			if g_app.beh.overlay_count == 0 do sbsel_pointer_down(&g_app, &sg, sb_interactive, ev.x, ev.y, ev.mods) // sidebar_select.odin: a click outside clears
			if on_sheet && !is_home && msg_actions_mouse_down(&g_app, cev.x, cev.y) do continue // message hover actions
			if on_sheet && !is_home && setup_card_mouse_down(&g_app, cev.x, cev.y, set_g.dlg_r, sg.settings_r) do continue // setup_card.odin
			if on_sheet && chat_error_mouse_down(&g_app, cev.x, cev.y, set_g.dlg_r, sg.settings_r) do continue // chat_error_card.odin: Retry, Copy, Dismiss...
			if on_sheet && !is_home && turn_resume_mouse_down(&g_app, cev.x, cev.y) do continue // turn_resume.odin: Resume / Dismiss
			if on_sheet && !is_home && limit_banner_mouse_down(&g_app, cev.x, cev.y) do continue // usage_limit.odin: Switch to <account>
			if on_sheet && !is_home && dup_resume_mouse_down(&g_app, ev.x, ev.y) do continue // dup_resume.odin: Close the other copy

			// 1. Active overlays (LIFO stack: nested select dropdown -> Settings dialog -> CommandMenu -> Mode menu)
			if top, has_top := behavior_top_overlay(&g_app.beh); has_top {
				// behavior_pointer_down leaves a click on a menu's own button to the menu: the button
				// toggles it closed.
				if top.kind != .Modal && top.trigger_bounds.w > 0 && rect_contains(top.trigger_bounds, ev.x, ev.y) && !rect_contains(top.bounds, ev.x, ev.y) {
					behavior_dismiss_top(&g_app.beh)
					continue
				}
				switch top.id {
				case ID_CMD_MENU:
					if rect_contains(cmd_input_r, ev.x, ev.y) {
						g_app.beh.focused_id = ID_CMD_INPUT
					} else {
						for row_i in 0 ..< cmd_count {
							ir := cmd_row_rect(cmd_r, row_i)
							if cmd_row_visible(cmd_r, row_i) && rect_contains(ir, ev.x, ev.y) {
								entry := cmd_entries[row_i]
								behavior_dismiss_top(&g_app.beh)
								execute_command(&g_app, entry, set_g.dlg_r, sg.settings_r, (ev.mods & MOD_SHIFT) != 0)
								break
							}
						}
					}
				case ID_MODE_MENU:
					pick, close := model_line_click(ev.x, ev.y, int(ev.key), ev.mods)
					if len(pick) > 0 do model_line_take(&g_app, pick)
					if len(pick) > 0 || close do behavior_dismiss_top(&g_app.beh)
				case ID_CONTEXT_MENU:
					for i in 0 ..< ctx_count {
						ir := Rect{ctx_popup_r.x + 6, ctx_popup_r.y + 6 + f32(i) * 30, ctx_popup_r.w - 12, 28}
						if rect_contains(ir, ev.x, ev.y) {
							act, arg := ctx_items[i].action, ctx_items[i].arg
							behavior_dismiss_top(&g_app.beh)
							execute_ctx_action(&g_app, act, arg)
							break
						}
					}
				case ID_CLOSE_CONFIRM:
					sbc_confirm_click(&g_app, ev.x, ev.y)
				case ID_INSTALL_CONFIRM:
					chip_confirm_click(&g_app, ev.x, ev.y)
				case ID_SBG_MENU:
					sbg_menu_click(&g_app, ev.x, ev.y)
				case ID_PROJECT_STYLE:
					project_style_click(&g_app, ev.x, ev.y)
				case ID_SPACE_EDIT:
					spaces_edit_click(ev.x, ev.y)
				case ID_BC_MENU:
					bc_menu_click(&g_app, ev.x, ev.y)
				case ID_PROJECT_PICKER_MENU:
					for i in 0 ..< picker_count {
						ir := Rect{picker_popup_r.x + 6, picker_popup_r.y + 6 + f32(i) * 30, picker_popup_r.w - 12, 28}
						if rect_contains(ir, ev.x, ev.y) {
							item := picker_items[i]
							behavior_dismiss_top(&g_app.beh)
							execute_launcher_item(&g_app, item, g_app.picker_group, (ev.mods & MOD_SHIFT) != 0)
							break
						}
					}
				case ID_MORE_LAUNCHERS_MENU:
					for i in 0 ..< lg.more_count {
						ir := Rect{more_popup_r.x + 6, more_popup_r.y + 6 + f32(i) * 30, more_popup_r.w - 12, 28}
						if rect_contains(ir, ev.x, ev.y) {
							item := lg.more_items[i]
							behavior_dismiss_top(&g_app.beh)
							execute_launcher_item(&g_app, item, g_app.new_chat_group, (ev.mods & MOD_SHIFT) != 0)
							break
						}
					}
				case ID_PROJECT_TARGET_MENU:
					pp_click(&g_app, ev.x, ev.y)
				case ID_TERM_FONT_MENU:
					tfp_click(&g_app, ev.x, ev.y)
				case ID_CHECKOUT_MENU:
					if i := ckm_row_at(checkout_popup_r, &ckm, ev.x, ev.y); i >= 0 {
						behavior_dismiss_top(&g_app.beh)
						ckm_execute(&g_app, &ckm, i)
					}
				case ID_WORKSPACE_POPOVER:
					if rect_contains(ws_btn_r, ev.x, ev.y) {
						behavior_dismiss_top(&g_app.beh) // the trigger toggles the popover closed
					} else if ws_pop_click(&g_app, &ws_pop, ws_popup_r, ws_arts[:ws_vis_arts], ev.x, ev.y, ev.mods, width, height) { // ws_popover.odin
						behavior_dismiss_top(&g_app.beh)
					}
				case ID_PR_ARTIFACT_MODAL:
					_ = pr_artifact_viewer_click(&g_app, ev.x, ev.y)
				case ID_BROWSER_VIEWPORT_MENU:
					if rect_contains(g_browser_vp_menu.anchor_r, ev.x, ev.y) {
						behavior_dismiss_top(&g_app.beh)
					} else {
						_ = browser_vp_menu_click(&g_app, ev.x, ev.y)
					}
				case ID_BROWSER_SERVERS_MENU:
					browser_srv_menu_click(&g_app, ev.x, ev.y)
				case ID_PHONE_DEVICE_MENU:
					if rect_contains(g_phone_dev_menu.anchor_r, ev.x, ev.y) {
						behavior_dismiss_top(&g_app.beh)
					} else {
						_ = phone_device_menu_click(&g_app, ev.x, ev.y)
					}
				case ID_SETTINGS_SELECT_MENU:
					for i in 0 ..< sel_opt_count {
						ir := Rect{set_sel_popup_r.x + 6, set_sel_popup_r.y + 6 + f32(i) * 32, set_sel_popup_r.w - 12, 30}
						if rect_contains(ir, ev.x, ev.y) {
							apply_settings_select(&g_app, g_app.settings_select, i)
							behavior_dismiss_top(&g_app.beh)
							break
						}
					}
					if rect_contains(g_app.settings_select_r, ev.x, ev.y) {
						behavior_dismiss_top(&g_app.beh)
					}
				case ID_USAGE_POPOVER:
					if g_app.usage_view.open_full_r.w > 0 && rect_contains(g_app.usage_view.open_full_r, ev.x, ev.y) {
						behavior_dismiss_top(&g_app.beh)
						g_app.settings_tab = .Usage
						set_g = compute_settings_geom(&g_app, width, height)
						if behavior_open_overlay(&g_app.beh, Overlay_Layer{
							id = ID_SETTINGS_DIALOG, kind = .Modal,
							bounds = set_g.dlg_r, trigger_bounds = sg.usage_r,
							trigger_id = ID_SETTINGS_TRIG, initial_focus_id = ID_SETTINGS_CLOSE,
							trap_focus = true,
						}) {
							trigger_overlay_entrance(&g_app)
						}
					}
				case ID_MEM_POPOVER:
					mem_pressure_click(&g_app, width, height, ev.x, ev.y) // memory_pressure.odin
				case ID_RECORDING_MODAL:
					_ = cua_rec_modal_click(&g_app, ev.x, ev.y)
				case ID_CUA_ONBOARDING_MODAL:
					_ = cua_onboarding_click(&g_app, ev.x, ev.y)
				case ID_SETTINGS_DIALOG:
					g_vp := settings_general_vp(set_g.pane_r)
					scrolls := settings_tab_scrolls(g_app.settings_tab)
					switch {
					case rect_contains(set_g.close_r, ev.x, ev.y):
						behavior_dismiss_top(&g_app.beh)
					case g_app.settings_tab == .General && settings_general_click(&g_app, g_vp, ev.x, ev.y): // settings_simple.odin
						set_g = compute_settings_geom(&g_app, width, height)
					case g_set_gen.back_r.w > 0 && rect_contains(g_set_gen.back_r, ev.x, ev.y) && settings_page_click(&g_app, ev.x, ev.y):
						set_g = compute_settings_geom(&g_app, width, height)
					case scrolls && rect_contains(set_g.pane_r, ev.x, ev.y) && !rect_contains(g_vp, ev.x, ev.y):
						// The title: rows scrolled under it don't take the click.
					case scrolls && scroll_area_pointer_down(&g_app.settings_scroll, g_vp, ev.x, ev.y):
						set_g = compute_settings_geom(&g_app, width, height)
					case settings_page_click(&g_app, ev.x, ev.y): // settings_tabs.odin
					case: // a row, or a page in the rail
						clicked_sel := false
						for ri in 0 ..< set_g.row_count {
							rk := set_g.row_kinds[ri]
							rr := set_g.row_sel_r[ri]
							if rk == .Palette {
								if theme_swatches_click(&g_app, rr, ev.x, ev.y) { clicked_sel = true; break }
								continue
							}
							if rk == .Working_Mark {
								if mark_tiles_click(&g_app, rr, ev.x, ev.y) { clicked_sel = true; break }
								continue
							}
							if rk == .Terminal_Font {
								if tfp_row_click(&g_app, rr, ev.x, ev.y, width, height) { clicked_sel = true; break }
								continue
							}
							if rk == .Code_Font {
								if tfp_code_row_click(&g_app, rr, ev.x, ev.y, width, height) { clicked_sel = true; break }
								continue
							}
							if rk != .None && settings_kind_is_switch(rk) && rect_contains(rr, ev.x, ev.y) {
								settings_toggle_switch(&g_app, rk)
								clicked_sel = true
								break
							}
							if rk != .None && rect_contains(rr, ev.x, ev.y) {
								g_app.settings_select = rk
								g_app.settings_select_r = rr
								n_opt, cur_i := settings_select_options(rk, g_app.locale, &sel_opts)
								pr := anchor_popup(rr, rr.w, f32(n_opt) * 32 + 12, width, height)
								if behavior_open_overlay(&g_app.beh, Overlay_Layer{
									id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown,
									bounds = pr, trigger_bounds = rr,
									roving_count = i32(n_opt), roving_index = i32(cur_i),
								}) {
									trigger_overlay_entrance(&g_app)
								}
								clicked_sel = true
								break
							}
						}
						if !clicked_sel {
							for r, tab in set_g.nav_rects {
								if rect_contains(r, ev.x, ev.y) {
									if tab != g_app.settings_tab do g_app.settings_scroll.offset = 0
									if tab == .Help && tab != g_app.settings_tab do help_settings_on_open()
									g_app.settings_tab = tab
									if tab == .Events && daemon_client_connected(&g_app.client) {
										_ = daemon_client_events_fetch(&g_app.client)
									}
									break
								}
							}
						}
					}
				}
				continue
			}

			// Dedicated Row 1 classic OS window caption bar (when skin sets caption_bar_h > 0)
			if cap_h := skin_caption_bar_h(); cap_h > 0.5 && ev.y < cap_h {
				if chrome_mac() {
					mini_r, max_r, close_r := skin_caption_btn_rects(width)
					if rect_contains(close_r, ev.x, ev.y) {
						diri_os_window_caption_action(3)
						continue
					}
					if rect_contains(max_r, ev.x, ev.y) {
						diri_os_window_caption_action(2)
						continue
					}
					if rect_contains(mini_r, ev.x, ev.y) {
						diri_os_window_caption_action(1)
						continue
					}
				}
				diri_os_begin_titlebar_drag()
				continue
			}

			if blades_mouse_down(&g_app, width, height, ev.x, ev.y) do continue // skin_blades.odin
			if update_note_mouse_down(&g_app, sb_interactive, ev.x, ev.y) do continue // update_ready.odin
			if feature_tips_mouse_down(&g_app, sb_interactive, ev.x, ev.y) do continue // feature_tips.odin
			if first_line_mouse_down(&g_app, ev.x, ev.y) do continue // welcome_arrive.odin: sources, backup, theme after a first run

			// 2. Sidebar drag-resize seam check first when pinned open!
			if g_app.sidebar_open && rect_contains(lay.resize_seam_r, ev.x, ev.y) {
				g_app.resizing_sidebar = true
				g_app.resize_sb_off = lay.sidebar_full_w - (g_app.sidebar_side == .Left ? ev.x : width - ev.x)
				continue
			}

			// 3. Sidebar clicks (works identically whether pinned OR peeking!)
			if sb_interactive && rect_contains(sg.settings_r, ev.x, ev.y) {
				g_app.sidebar_peeking = false
				g_app.peek_sp.target = 0
				if behavior_open_overlay(&g_app.beh, Overlay_Layer{
					id = ID_SETTINGS_DIALOG, kind = .Modal,
					bounds = set_g.dlg_r, trigger_bounds = sg.settings_r,
					trigger_id = ID_SETTINGS_TRIG, initial_focus_id = ID_SETTINGS_CLOSE,
					trap_focus = true,
				}) {
					if g_app.settings_tab == .Help do help_settings_on_open()
					trigger_overlay_entrance(&g_app)
				}
				continue
			}
			if sb_interactive && sg.mem_r.w > 0 && rect_contains(sg.mem_r, ev.x, ev.y) {
				if behavior_toggle_overlay(&g_app.beh, Overlay_Layer{
					id = ID_MEM_POPOVER, kind = .Dropdown,
					bounds = mem_popup_r, trigger_bounds = sg.mem_r,
				}) {
					trigger_overlay_entrance(&g_app)
				}
				continue
			}
			if sb_interactive && rect_contains(sg.usage_r, ev.x, ev.y) {
				trigger_bg_usage_scan()
				limits_request_refresh()
				if behavior_toggle_overlay(&g_app.beh, Overlay_Layer{
					id = ID_USAGE_POPOVER, kind = .Dropdown,
					bounds = usage_popup_r, trigger_bounds = sg.usage_r,
				}) {
					trigger_overlay_entrance(&g_app)
				}
				continue
			}
			if sb_interactive && spaces_mouse_down(&g_app, &sg, ev.x, ev.y) do continue // spaces.odin
			if sb_interactive && sbu_mouse_down(&g_app, &sg, ev.x, ev.y) do continue // sidebar_gather.odin
			if sb_interactive && sbg_closed_click(&g_app, &sg, ev.x, ev.y) do continue // sidebar_g.odin
			fixed := rect_contains(sg.fixed_r, ev.x, ev.y)
			if sb_interactive && (fixed || rect_contains(sg.list_vp_r, ev.x, ev.y)) {
				if !fixed && scroll_area_pointer_down(&g_app.sidebar_scroll, sg.list_vp_r, ev.x, ev.y) {
					continue
				}
				if sbg_handle_click(&g_app, &sg, ev.x, ev.y) do continue // scope, Close, projects with nothing open, more
				handled_sb := false
				// 1. The word New on a project's name, or the draggable name
				for grp in 0 ..< sg.group_count {
					if fixed do break
					if rect_contains(sg.group_plus_r[grp], ev.x, ev.y) {
						g_app.picker_group = grp
						g_app.picker_anchor_r = sg.group_plus_r[grp]
						picker_count = launchers_build_project_picker(&g_app.launchers, g_app.locale, &picker_items)
						picker_h = min(height - 64.0, f32(max(1, picker_count)) * 30.0 + 12.0)
						picker_popup_r = anchor_popup(g_app.picker_anchor_r, 212.0, picker_h, width, height)
						if behavior_open_overlay(&g_app.beh, Overlay_Layer{
							id = ID_PROJECT_PICKER_MENU, kind = .Dropdown,
							bounds = picker_popup_r, trigger_bounds = g_app.picker_anchor_r,
							roving_count = i32(picker_count), roving_index = 0,
						}) {
							trigger_overlay_entrance(&g_app)
						}
						handled_sb = true
						break
					}
					if rect_contains(sg.group_hdr_r[grp], ev.x, ev.y) {
						bh := max(24.0, sg.group_end_y[grp] - sg.group_lbl_y[grp])
						bw := sg.group_plus_r[grp].x + sg.group_plus_r[grp].w - sg.group_hdr_r[grp].x
						sb_settle_hand_over(&g_app)
						g_app.sb_drag = Sidebar_Drag_State{
							phase    = Sidebar_Drag_Press{},
							kind     = .Group,
							src_idx  = grp,
							orig_idx = grp,
							start_x  = ev.x,
							start_y  = ev.y,
							grab_dx  = ev.x - sg.group_hdr_r[grp].x,
							grab_dy  = ev.y - sg.group_lbl_y[grp],
							base_x   = sg.group_hdr_r[grp].x,
							cur_x    = sg.group_hdr_r[grp].x,
							cur_y    = sg.group_lbl_y[grp],
							block_w  = bw,
							block_h  = bh,
							lift_sp  = spring_init(0.0),
						}
						handled_sb = true
						break
					}
				}
				if g, on := sbg_map_at(&sg, ev.x, ev.y); on && !fixed && !handled_sb { // a split's map: the whole of it
					split_drag_arm(&g_app, g, ev.x, ev.y) // split_hold.odin: a press opens it on release
					handled_sb = true
				}
				// 2. Sidebar rows (hover 'x' close button OR select + Dia-style drag-to-reorder!)
				if !handled_sb {
					for ri in 0 ..< sg.row_count {
						row := sg.rows[ri]
						if fixed != (ri < SB_FIXED_ROWS) do continue
						if rect_contains(row.r, ev.x, ev.y) {
							if !fixed && sbsel_on_press(&g_app, &sg, ri, ev.mods) do break // sidebar_select.odin
							switch row.kind {
							case .Search:
								g_app.sidebar_peeking = false
								g_app.peek_sp.target = 0
								field_clear(&g_app.cmd_field)
								cmd_count = build_command_entries(&g_app, "", &cmd_entries)
								if behavior_open_overlay(&g_app.beh, Overlay_Layer{
									id = ID_CMD_MENU, kind = .Modal,
									bounds = cmd_r, trigger_id = ID_CMD_TRIG,
									initial_focus_id = ID_CMD_INPUT,
									roving_count = i32(cmd_count),
									roving_index = cmd_count > 0 ? 0 : -1,
								}) {
									trigger_overlay_entrance(&g_app)
								}
							case .New_Chat:
								start_new_chat_home(&g_app)
							case .Space_Chat:
								space_agent_select(&g_app, row.agent_idx)
							case .Agent:
								if rename_double_click(&g_app, row.agent_idx, ev, row.r.x + 32 + (sg.sbg.meta[ri].depth > 0 ? 17 + f32(sg.sbg.meta[ri].depth - 1) * 14 + sbg_child_mark_w(&g_app, row.agent_idx) : 0), row.r.x + row.r.w - 60, rename_pt(&g_app)) {
									// session_rename.odin
								} else if rect_contains(sg.row_close_r[ri], ev.x, ev.y) {
									close_session_at(&g_app, row.agent_idx)
								} else if row.agent_idx >= 0 && row.agent_idx < g_app.agent_count {
									if g_app.agents[row.agent_idx].archived {
										select_agent(&g_app, row.agent_idx)
									} else {
										// Arm drag WITHOUT switching active_agent yet so dragging out splits onto the CURRENT session!
										// Clean clicks without dragging select the session immediately on Mouse_Up!
										sb_settle_hand_over(&g_app)
										g_app.sb_drag = Sidebar_Drag_State{
											phase      = Sidebar_Drag_Press{},
											kind       = .Agent,
											src_idx    = row.agent_idx,
											orig_idx   = row.agent_idx,
											src_group  = g_app.agents[row.agent_idx].group,
											orig_group = g_app.agents[row.agent_idx].group,
											start_x   = ev.x,
											start_y   = ev.y,
											grab_dx   = ev.x - row.r.x,
											grab_dy   = ev.y - row.r.y,
											base_x    = row.r.x,
											cur_x     = row.r.x,
											cur_y     = row.r.y,
											block_w   = row.r.w,
											block_h   = row.r.h,
											lift_sp   = spring_init(0.0),
										}
									}
								}
							case .Split:
								split_draft_row_press(&g_app, row, ev.x, ev.y) // a pane with no session yet (split_hold.odin)
							case .Draft:
								if rect_contains(sg.row_close_r[ri], ev.x, ev.y) do home_draft_click(&g_app, &sg, ri, ev.x, ev.y)
								else do split_draft_row_press(&g_app, row, ev.x, ev.y)
							}
							break
						}
					}
				}
				continue
			}

			// Sidebar toggle sits in the window's corner row on either side, whether open or closed.
			if rect_contains(sb_toggle_r, ev.x, ev.y) {
				toggle_sidebar_open(&g_app)
				continue
			}

			// Sidebar top bar: Back / Forward visit history and Canvas toggle (sidebar_nav.odin)
			if sidebar_nav_mouse_down(&g_app, sb_nav_r, cfr, ev.x, ev.y) {
				continue
			}

			// Empty top titlebar strip inside the sidebar (beside the window's buttons and sidebar toggle)
			if g_app.sidebar_open && rect_contains(lay.sidebar_clip_r, ev.x, ev.y) && ev.y < lay.sb_top_y {
				diri_os_begin_titlebar_drag()
				continue
			}

			if !on_sheet do continue // the rest of the peeking sidebar's card

			// 4. Workspace clicks
			if privacy_toolbar_click(ev.x, ev.y) do continue // privacy_mode.odin: quiet toolbar pill turns Privacy Mode off
			if hp := split_header_at(&g_app, active_si, ev.x, ev.y, hdr_h); (hp < 0 || !g_app.split_vis.pane_folded[hp]) && bc_handle_click(&g_app, active_si, is_home, ev.x, ev.y) do continue // pane breadcrumbs (breadcrumb.odin)
			titlebar_bottom := max(44.0, sheet.y + hdr_h)
			if active_si >= 0 {
				sp := &g_app.splits[active_si]
				handled_split_hdr := false
				// A divider: drag it, double-click to share the room equally (split_motion.odin).
				if split_hover_seams(&g_app.split_vis, ev.x, ev.y, (ev.mods & MOD_ALT) != 0) > 0 {
					if int(ev.key) >= 2 {
						for on, di in g_app.split_vis.hov do if on {
							split_even_at(&g_app, active_si, di, -1)
							break
						}
					} else do split_grab_begin(&g_app, sp, ev.x, ev.y)
					continue
				}
				if split_map_click(&g_app, active_si, sheet, ev.x, ev.y) do continue // one pane is big: its map
				if ws_btn_on && rect_contains(ws_btn_r, ev.x, ev.y) {
					if g := toolbar_git(&g_app); g.pr > 0 && len(g.pr_url) > 0 && (ev.mods & (MOD_CMD | MOD_CTRL)) != 0 {
						open_clicked_link(g.pr_url, ev.mods)
						continue
					}
					ws_cwd, t_pr := prt_thread_location(&g_app)
					trigger_bg_ws_inspect(ws_cwd, t_pr)
					if behavior_toggle_overlay(&g_app.beh, Overlay_Layer{
						id = ID_WORKSPACE_POPOVER, kind = .Popover,
						bounds = ws_popup_r, trigger_bounds = ws_btn_r,
					}) {
						pr_artifacts_request_on_open(&g_app.ws_inspect)
						trigger_overlay_entrance(&g_app)
					}
					continue
				}
				// A pane's title: press to focus, hold and move to take the pane, double-click to make it big. Beside
				// the name in the top row it is the window that moves (or zooms).
				if hp := split_header_at(&g_app, active_si, ev.x, ev.y, hdr_h); hp >= 0 {
					if rect_contains(toolbar_pane_close(g_app.split_vis.pane_rects[hp], sheet, g_app.split_vis.corner_r), ev.x, ev.y) && !g_app.split_vis.pane_folded[hp] {
						sbc_close_pane(&g_app, active_si, hp) // sidebar_close.odin
						continue
					}
					holds := split_title_holds(&g_app, active_si, hp, ev.x)
					if holds && int(ev.key) == 2 {
						split_toggle_big(&g_app, active_si, hp)
						continue
					}
					if hp != sp.focused do focus_split_pane(&g_app, active_si, hp)
					if !holds {
						diri_os_begin_titlebar_drag()
						continue
					}
					split_title_press(&g_app, &sg, active_si, hp, ev.x, ev.y) // split_hold.odin
					continue
				}
				// Clicking an unfocused split pane focuses it.
				for pi in 0 ..< sp.pane_count {
					if pi != sp.focused && rect_contains(g_app.split_vis.pane_rects[pi], ev.x, ev.y) {
						focus_split_pane(&g_app, active_si, pi)
						split_press_select(&g_app, active_si, pi, hdr_h, ev)
						if ai := sp.panes[pi]; ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Plugin && rect_contains(split_body_rect(&g_app.split_vis, pi, hdr_h), ev.x, ev.y) {
							_ = plugin_tab_click(&g_app, ai, ev.x, ev.y, ev.mods)
						}
						handled_split_hdr = true
						break
					}
				}
				if handled_split_hdr do continue
			}
			if !is_home && !active_no_composer && active_si < 0 && cua_computer_click(&g_app, active_tid, ev.x, ev.y) {
				continue
			}
			// Before the window drag below, which takes every other press in this row.
			if !is_home && active_si < 0 && thread_header_pills_click(&g_app, active_live, ev.x, ev.y) do continue // forge_links.odin
			if !is_home && ws_btn_on && rect_contains(ws_btn_r, ev.x, ev.y) {
				if g := toolbar_git(&g_app); g.pr > 0 && len(g.pr_url) > 0 && (ev.mods & (MOD_CMD | MOD_CTRL)) != 0 {
					open_clicked_link(g.pr_url, ev.mods)
				} else {
					ws_cwd, t_pr := prt_thread_location(&g_app)
					trigger_bg_ws_inspect(ws_cwd, t_pr) // usually already prefetched; refreshes only if stale
					if behavior_toggle_overlay(&g_app.beh, Overlay_Layer{
						id = ID_WORKSPACE_POPOVER, kind = .Popover,
						bounds = ws_popup_r, trigger_bounds = ws_btn_r,
					}) {
						pr_artifacts_request_on_open(&g_app.ws_inspect)
						trigger_overlay_entrance(&g_app)
					}
				}
			} else if ev.y <= titlebar_bottom && !(is_home && (rect_contains(lg.project_pill_r, ev.x, ev.y) || rect_contains(lg.machine_pill_r, ev.x, ev.y) || (lg.has_checkout && rect_contains(lg.checkout_pill_r, ev.x, ev.y)))) {
				diri_os_begin_titlebar_drag()
			} else if !active_no_composer && cvoice_click(&g_app, &g_app.composer_voice_hit, ev.x, ev.y) {
				// before "+": while dictating, "+" is hidden under the dictation controls (composer_voice.odin)
			} else if !active_no_composer && !dict_active(&g_cvoice.dict) && rect_contains(attach_btn_r, ev.x, ev.y) {
				_ = composer_attach_paths(&g_app, pick_files())
				g_app.beh.focused_id = ID_COMPOSER_INPUT
			} else if !active_no_composer && rect_contains(mode_btn_r, ev.x, ev.y) && chip_need_click(&g_app, cur_model) {
				// signed out or not installed: the chip signs in or installs instead (chip_need.odin)
			} else if !active_no_composer && (rect_contains(mode_btn_r, ev.x, ev.y) || (model_notice.change.w > 0 && rect_contains(model_notice.change, ev.x, ev.y))) {
				model_line_open(ev.x, ev.y, true)
				mode_popup_r = model_line_bounds(mode_btn_r, sheet)
				if behavior_open_overlay(&g_app.beh, Overlay_Layer{
					id = ID_MODE_MENU, kind = .Dropdown,
					bounds = mode_popup_r, trigger_bounds = mode_btn_r,
					trigger_id = ID_MODE_TRIG, roving_count = i32(len(model_cat)), roving_index = i32(model_row_by_id(model_selected_id())),
				}) {
					trigger_overlay_entrance(&g_app)
				}
			} else if !active_no_composer && !is_home && ask_ui_click(&g_app, ev.x, ev.y) { // ask_ui.odin
			} else if !active_no_composer && g_app.events_view.approval_hit.card_r.w > 0 && rect_contains(g_app.events_view.approval_hit.card_r, ev.x, ev.y) {
				_ = events_approval_handle_click(&g_app.events_view, &g_app.client, ev.x, ev.y)
			} else if !active_no_composer && rect_contains(send_btn_r, ev.x, ev.y) {
				g_app.beh.active_id = ID_SEND_BTN
				g_app.send_btn_scale.target = 0.94
				if !sling_press(&g_app, send_btn_r, ev, {width, height}) do send_btn_act(&g_app, active_live, comp, ev.mods, ev) // slingshot.odin: sends when let go
			} else if !active_no_composer && cgo_away(&g_app) && rect_contains(comp_g.box, ev.x, ev.y) && !rect_contains(cgo_box_r(comp_r), ev.x, ev.y) {
				cgo_go(&g_app, {}) // composer_go.odin: back to the end of the chat
			} else if !active_no_composer && rect_contains(cgo_box_r(comp_r), ev.x, ev.y) {
				removed_att := false
				for ai in 0 ..< g_app.composer_att_hit.count {
					if rect_contains(g_app.composer_att_hit.remove_rects[ai], ev.x, ev.y) {
						composer_remove_attachment(&g_app, g_app.composer_att_hit.att_indices[ai])
						removed_att = true
						break
					}
				}
				if !removed_att do removed_att = composer_secrets_click(&g_app, ev.x, ev.y) // secret chips / Secure all
				if !removed_att do removed_att = composer_paste_chips_click(&g_app, ev.x, ev.y) // paste chip ✕ / preview
				if !removed_att do removed_att = composer_quotes_click(&g_app, ev.x, ev.y) // quote ✕ / expand
				if !removed_att do removed_att = composer_mention_token_click(&g_app, ev.x, ev.y) // inline token ✕
				if !removed_att {
					g_app.beh.focused_id = ID_COMPOSER_INPUT
					g_app.words_sel = {} // typing in the composer must not hit the selection bar's keys
					if rect_contains(cgo_away(&g_app) ? cgo_box_r(comp_r) : comp_g.box, ev.x, ev.y) do cgo_hold(&g_app, comp_r, ev.x, ev.y) // composer_go.odin
				}
			} else if is_home {
				want_split := (ev.mods & MOD_SHIFT) != 0
				if rect_contains(lg.machine_pill_r, ev.x, ev.y) {
					ckm_open(&g_app, .Machine, lg.machine_pill_r, width, height) // remote_checkout.odin
				} else if g_app.new_chat_group >= -2 && rect_contains(lg.project_pill_r, ev.x, ev.y) {
					trigger_bg_discovery_if_needed()
					pp_open(&g_app, lg.project_pill_r, width, height) // project_picker.odin
				} else if lg.has_checkout && rect_contains(lg.checkout_pill_r, ev.x, ev.y) {
					ckm_open(&g_app, .Branch, lg.checkout_pill_r, width, height) // remote_checkout.odin
				} else {
					clicked_chip := false
					for i in 0 ..< lg.row1_count {
						if rect_contains(lg.row1[i].r, ev.x, ev.y) {
							it := lg.row1[i].item
							if it.kind == .More_Agents && lg.more_count > 0 {
								more_popup_h = min(height - 64.0, f32(lg.more_count) * 30.0 + 12.0)
								more_popup_r = anchor_popup(lg.more_btn_r, 196.0, more_popup_h, width, height)
								if behavior_open_overlay(&g_app.beh, Overlay_Layer{
									id = ID_MORE_LAUNCHERS_MENU, kind = .Dropdown,
									bounds = more_popup_r, trigger_bounds = lg.more_btn_r,
									roving_count = i32(lg.more_count), roving_index = 0,
								}) {
									trigger_overlay_entrance(&g_app)
								}
							} else {
								execute_launcher_item(&g_app, it, g_app.new_chat_group, want_split)
							}
							clicked_chip = true
							break
						}
					}
					if !clicked_chip {
						for i in 0 ..< lg.row2_count {
							if rect_contains(lg.row2[i].r, ev.x, ev.y) {
								execute_launcher_item(&g_app, lg.row2[i].item, g_app.new_chat_group, want_split)
								break
							}
						}
					}
				}
			} else if !is_home && active_is_browser && rect_contains(term_vp, ev.x, ev.y) {
				if bt := app_browser_for_agent(&g_app, g_app.active_agent); bt != nil {
					bact := browser_toolbar_hit_test(g_app.browser_tb_geom, bt, ev.x, ev.y)
					if bact != .None {
						browser_apply_toolbar_action(&g_app, bt, bact, width, height)
					} else {
						bt.editing_url = false
					}
				}
			} else if !is_home && active_is_phone && rect_contains(term_vp, ev.x, ev.y) {
				if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
					_ = phone_pane_handle_mouse_down(&g_app, pp, ev.x, ev.y, width, height)
				}
			} else if !is_home && active_is_note && rect_contains(term_vp, ev.x, ev.y) {
				if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
					_, tchg := note_editor_handle_event(ed, ev, term_vp, g_app.elapsed_sec)
					if tchg && len(ed.doc.title) > 0 {
						tn := min(len(ed.doc.title), len(g_app.agents[g_app.active_agent].title_buf))
						copy(g_app.agents[g_app.active_agent].title_buf[:tn], ed.doc.title[:tn])
						g_app.agents[g_app.active_agent].title_len = tn
					}
				}
			} else if !is_home && active_is_plugin && rect_contains(term_vp, ev.x, ev.y) {
				_ = plugin_tab_click(&g_app, g_app.active_agent, ev.x, ev.y, ev.mods)
			} else if !is_home && active_is_term && rect_contains(term_vp, ev.x, ev.y) {
				if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil {
					_ = term_handle_mouse_down(ts, term_vp, ev, max(1, int(ev.key)))
				}
			} else if !is_home && !active_no_composer && rect_contains(chat_vp, ev.x, ev.y) {
				fam_page_up := fam_page_on(&g_app) // the chat under it has no rail or scrollbar
				if active_si < 0 && !fam_page_up && msg_scroller_handle_event(&g_app.msg_scroller, ev, chat_vp, &g_app.chat_scroll, &g_app.chat_follow, g_app.beh.overlay_count > 0) {
					continue
				}
				active_scroll := chat_active_scroll(&g_app)
				if !fam_page_up && (active_si >= 0 || !g_app.msg_scroller.overflowing || active_skin_spec().always_scrollbars) && scroll_area_pointer_down(active_scroll, chat_vp, ev.x, ev.y) {
					continue
				}
				handled_chat := queue_chat_mouse_down(&g_app, active_live, comp, cev.x, cev.y, ev.mods) // queue_chat.odin
				// 0. Inline visual card Source/Visual toggle buttons (visual_render.odin)
				if !handled_chat && visual_handle_click(cev.x, cev.y) {
					handled_chat = true
				}
				// 0b. Wrap on code blocks (words_code.odin): the block stays under the pointer, the chat grows below it
				for wh in g_app.words_wi.wraps[:g_app.words_wi.wrap_count] {
					if handled_chat || !rect_contains(wh.r, cev.x, cev.y) do continue
					code_wrap_toggle(wh.key)
					g_app.words_sel = {} // the text under the selection moved
					chat_follow_hold(&g_app, ev.y)
					chat_follow_pane_hold(&g_app)
					handled_chat = true
				}
				// 1. Code block / LaTeX block Copy buttons (copies directly to macOS clipboard!)
				for ci in 0 ..< g_app.words_wi.copy_count {
					if handled_chat do break
					cp := g_app.words_wi.copies[ci]
					if rect_contains(cp.r, cev.x, cev.y) {
						if len(cp.text) > 0 {
							diri_os_clipboard_set(raw_data(cp.text), i32(len(cp.text)))
						}
						words_mark_copied(cp.key, cp.y_doc) // words_code.odin
						handled_chat = true
						break
					}
				}
				// 2. Links, by what they point at (file_open.odin). ⌘ opens outside Diri.
				if !handled_chat {
					for li in 0 ..< g_app.words_wi.link_count {
						lk := g_app.words_wi.links[li]
						if rect_contains(lk.r, cev.x, cev.y) {
							outside := ev.mods & MOD_CMD != 0
							if cua_rec_is_url(lk.url) {
								_ = cua_rec_modal_open(&g_app, cua_rec_id_from_url(lk.url), width, height)
							} else if file_link_is_local(lk.url) {
								link_cwd, _ := prt_thread_location(&g_app)
								if !file_link_open(&g_app, lk.url, link_cwd, .Open_Url, act = outside ? .Default_App : .Open, from = lk.r) && !strings.has_prefix(lk.url, FILE_LINK_SCHEME) {
									diri_os_open_url(strings.clone_to_cstring(lk.url, context.temp_allocator))
								}
							} else {
								page_link_open(&g_app, lk.url, ev.mods, outside)
							}
							handled_chat = true
							break
						}
					}
				}
				if !handled_chat && user_fold_click(&g_app, active_live, active_scroll, chat_vp, cev.x, cev.y) { // user_fold.odin
					chat_height_ui_rev_bump()
					handled_chat = true
				}
				// 2b. Per-message Fluid Thinking Steps disclosure toggle!
				if !handled_chat && active_live != nil {
					for si in 0 ..< g_app.steps_hit_count {
						sh := g_app.steps_hits[si]
						if sh.toggle_r.w > 0 && rect_contains(sh.toggle_r, cev.x, cev.y) {
							if sh.msg_idx >= 0 && sh.msg_idx < len(active_live.messages) {
								ms := &active_live.messages[sh.msg_idx]
								is_last := (sh.msg_idx == len(active_live.messages) - 1)
								cur_open := msg_steps_is_open(ms, active_live.running && is_last)
								if !cur_open || turn_pages_folds(ms) do turn_open_note(active_live, sh.msg_idx, ev.y) // turn_pages.odin
								ms.steps_user_toggled = true
								ms.steps_expanded = !cur_open
								chat_height_ui_rev_bump()
								chat_follow_hold(&g_app, ev.y)
								handled_chat = true
							}
							break
						}
					}
				}
				if !handled_chat && tool_drawer_handle_click(&g_app, cev.x, cev.y) { // tool_inspector.odin: Copy/Open/Changes
					chat_height_ui_rev_bump()
					chat_follow_hold(&g_app, ev.y)
					handled_chat = true
				}
				if !handled_chat && work_log_handle_click(cev.x, cev.y) { // work_log.odin: a folded group or inspectable step
					chat_height_ui_rev_bump()
					chat_follow_hold(&g_app, ev.y)
					handled_chat = true
				}
				if !handled_chat && fam_door_click(&g_app, cev.x, cev.y) do handled_chat = true // family.odin: a name opens its agent
				if !handled_chat && subagents_handle_click(cev.x, cev.y) { // subagents.odin
					chat_height_ui_rev_bump()
					chat_follow_hold(&g_app, ev.y)
					handled_chat = true
				}
				// 2c. Clickable iMessage cross-agent reply quote bar -> jump to indented child session!
				if !handled_chat {
					for ri in 0 ..< g_app.reply_hit_count {
						rh := &g_app.reply_hits[ri]
						if rh.r.w > 0 && rect_contains(rh.r, cev.x, cev.y) && rh.child_tid_len > 0 {
							target_cid := string(rh.child_tid_buf[:rh.child_tid_len])
							for ai in 0 ..< g_app.agent_count {
								if agent_id(&g_app.agents[ai]) == target_cid {
									fam_zoom_to(&g_app, ai, 1, rh.r, 13) // family_zoom.odin
									handled_chat = true
									break
								}
							}
							break
						}
					}
				}
				// 3. Single-click drag, double-click word, triple-click full line selection!
				if !handled_chat {
					clicks := int(ev.key)
					if (ev.mods & MOD_SHIFT) != 0 && chat_sel_extend(&g_app, ev.x, ev.y, active_scroll.offset) do continue // words_keep.odin
					if clicks == 1 do cgo_mouse_down(&g_app, ev.x, ev.y) // composer_go.odin
					else if clicks == 2 do cgo_double(&g_app)
					if clicks == 2 {
						_ = words_select_word_at(&g_app.words_wi, &g_app.words_sel, cev.x, cev.y)
					} else if clicks >= 3 {
						_ = words_select_line_at(&g_app.words_wi, &g_app.words_sel, cev.x, cev.y)
					} else {
						words_sel_begin(&g_app.words_sel, ev.x, ev.y, active_scroll.offset)
					}
				}
			}
		}
	}
	for &h in g_app.note_hits do h.r = {}
	row_refs_tick(&g_app) // row_refs.odin
	sling_check(&g_app, {width, height}) // slingshot.odin
	g_haptic_pointer = false // haptics.odin: what happens outside the events isn't the pointer's

	perf_lap(.Events)
	fam_memo_reset() // family_line.odin
	// ── Step All Springs & Compute Animated Geometry ─────────────────────────
	canvas_apply_pending(&g_app, cfr) // canvas.odin: ⌥⌘- / ⌥⌘= / ⌥⌘0 and the palette
	th := theme_current(&g_app)
	out_bg_rgba^ = th.surfaces[0]
	out_dark_chrome^ = th.dark

	anim := voice_fast_anim
	anim |= canvas_tick(&g_app, dt)
	ambient_anim := term_ambient_anim
	anim |= spring_step(&g_app.sidebar_open_sp, dt, 0.22)
	anim |= spring_step(&g_app.sidebar_side_sp, dt, 0.22)
	sidebar_peek_tick(&g_app, sb_toggle_r)
	anim |= spring_step(&g_app.peek_sp, dt, 0.16)
	anim |= spring_step(&g_app.overlay_scale, dt, 0.13)
	anim |= spring_step(&g_app.send_btn_scale, dt, 0.10)
	anim |= composer_height_step(dt) // composer_split.odin
	if g_app.zoom_toast_timer > 0 {
		g_app.zoom_toast_timer = max(0, g_app.zoom_toast_timer - dt)
		anim = true // and the frame that clears it
	}
	if user_fold_step(&g_app, dt) { // user_fold.odin
		anim = true
		chat_height_ui_rev_bump()
	}
	anim |= update_note_frame(&g_app, lay.sidebar_full_w - 24.0, dt) // update_ready.odin
	ft_place := g_app.sidebar_open && height >= FT_MIN_WIN_H && !update_note_up() && g_un.phase == .None && !g_app.onboarding.active && !g_ss.on
	ft_quiet := !layer_blocked(&g_app, .Sheet) && !g_app.mouse_down && !sb_drag_active(&g_app.sb_drag) && !g_app.resizing_sidebar
	anim |= feature_tips_frame(&g_app, lay.sidebar_full_w - 24.0, g_app.mouse_x, g_app.mouse_y, ft_place, ft_quiet, dt) // feature_tips.odin

	sm = size_metrics(g_app.size_tier)
	chat_sm := size_metrics_chat(g_app.size_tier)
	hdr_cy = toolbar_row_center_y()
	hdr_h = toolbar_row_height(hdr_cy)
	lay = compute_shell_layout(width, height, g_app.sidebar_side, g_app.sidebar_width, g_app.sidebar_open_sp.value, g_app.sidebar_side_sp.value)
	peek_r = compute_peek_card_rect(width, height, g_app.sidebar_side, lay.sidebar_full_w, g_app.peek_sp.value)

	home_draft_frame_sync(&g_app)
	thread_draft_bind(&g_app) // and so may an event
	anim |= spaces_frame(&g_app, g_app.sidebar_open ? lay.sidebar_full_w : peek_r.w, dt, g_app.sidebar_open ? g_app.sidebar_open_sp.value > 0.5 : g_app.peek_sp.value > 0.5) // spaces.odin
	pinned_sg := compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r)
	peek_sg := compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
	active_sg := g_app.sidebar_open ? &pinned_sg : &peek_sg
	g_app.sidebar_scroll.content_h = active_sg.content_h
	g_app.sbg.shown_vp = active_sg.list_vp_r

	sb_moving := scroll_area_step(&g_app.sidebar_scroll, active_sg.list_vp_r.h, dt) || g_app.sidebar_scroll.over != 0 // scroll_physics.odin
	anim |= sb_moving
	closed_relayout, closed_moving := sbg_closed_frame(&g_app, active_sg, dt) // sidebar_g.odin
	anim |= closed_moving
	sb_moving |= closed_relayout
	up_relayout, up_moving := sbu_frame(&g_app, active_sg, g_app.mouse_x, g_app.mouse_y, dt) // sidebar_gather.odin
	anim |= up_moving
	sb_moving |= up_relayout
	sb_moving |= sb_anchor_frame(&g_app, active_sg) // sidebar_anchor.odin
	g_app.sbg.kicked, g_app.sbg.up.kicked = {}, {}
	if sidebar_reveal_step(&g_app, active_sg) || sb_moving { // session_rename.odin
		pinned_sg = compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r)
		peek_sg = compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
	}
	anim |= g_app.sb_reveal > 0

	// Smooth top/bottom edge auto-scroll during sidebar drag (with live cross-project & sibling reorder!)
	if sb_drag_lifted(&g_app.sb_drag) {
		vel := sbg_closed_hit(active_sg, g_app.mouse_x, g_app.mouse_y) || spaces_drag_below(&g_app, active_sg, g_app.mouse_x, g_app.mouse_y) ? 0 : drag_edge_autoscroll_velocity(active_sg.list_vp_r, g_app.mouse_y)
		if vel != 0.0 {
			max_s := max(0.0, g_app.sidebar_scroll.content_h - active_sg.list_vp_r.h)
			new_off := clamp(g_app.sidebar_scroll.offset + vel * dt, 0.0, max_s)
			if abs(new_off - g_app.sidebar_scroll.offset) > 0.01 {
				g_app.sidebar_scroll.offset = new_off
				pinned_sg = compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r)
				peek_sg = compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
				active_sg = g_app.sidebar_open ? &pinned_sg : &peek_sg
				g_app.sidebar_scroll.content_h = active_sg.content_h
				sidebar_drag_update_position(&g_app, active_sg, lay, peek_r, height, g_app.mouse_x, g_app.mouse_y)
				anim = true
			}
		}
	}

	anim |= spaces_drag_frame(&g_app, active_sg, g_app.mouse_x, g_app.mouse_y, dt) // spaces_drag.odin
	spaces_edit_frame(&g_app, active_sg) // spaces_edit.odin

	// A file held over a row: its session, a folded project or the rest of one opens.
	drop_relayout, drop_anim := drop_rows_frame(&g_app, active_sg, dt) // drop_rows.odin
	anim |= drop_anim
	if drop_relayout {
		pinned_sg = compute_sidebar_geom_in_box(&g_app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, height, lay.sidebar_clip_r)
		peek_sg = compute_sidebar_geom_in_box(&g_app, peek_r.x, peek_r.y + 12, peek_r.w, peek_r.y, peek_r.h, peek_r)
		g_app.sidebar_scroll.content_h = active_sg.content_h
	}

	// Step Dia-style per-row & per-project displacement springs + split morph/drop-zone/follow-through springs!
	for gi in 0 ..< g_app.group_count {
		anim |= spring_step(&g_app.groups[gi].y_off_sp, dt, 0.16, eps = SPRING_EPS_PX)
	}
	for ai in 0 ..< g_app.agent_count {
		anim |= spring_step(&g_app.agents[ai].y_off_sp, dt, 0.15, eps = SPRING_EPS_PX)
	}
	anim |= sb_swipe_tick(&g_app, dt) // sidebar_swipe.odin: a released row springs home
	fw_anim := spring_step(&g_app.full_width_sp, dt, 0.16)
	anim |= fw_anim
	anim |= spring_step(&g_app.split_vis.morph_sp, dt, 0.15)
	split_hold_tick(&g_app, active_sg) // split_hold.odin
	anim |= split_motion_step(&g_app, dt) // split_motion.odin
	if sb_drag_active(&g_app.sb_drag) do anim |= spring_step(&g_app.sb_drag.lift_sp, dt, 0.12)
	anim |= sb_settle_step(&g_app, active_sg, &g_app.sb_settle, dt) // sidebar_drag_settle.odin
	anim |= sb_settle_step(&g_app, active_sg, &g_app.sb_drag, dt)

	sheet = lay.sheet_r
	sb_toggle_r = Rect{sheet.x + lay.sheet_hdr_x, hdr_cy - 14.0, 28, 28}
	is_home = g_app.active_agent < 0 || g_app.active_agent >= g_app.agent_count
	active_is_term = !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Terminal
	active_is_browser = !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Browser
	active_is_phone = !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Phone
	active_is_note = !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Note
	active_is_diff = !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Diff
	active_is_plugin = !is_home && row_kind(&g_app.agents[g_app.active_agent]) == .Plugin
	active_no_composer = active_is_term || active_is_browser || active_is_phone || active_is_note || active_is_diff || active_is_plugin
	active_si = split_active_index(&g_app)

	// Recompute ALL tab-dependent layout & model state AFTER events so Frame 0 of any tab switch has ZERO layout shift!
	active_tid = (!is_home && !active_no_composer) ? string(g_app.agents[g_app.active_agent].id_buf[:g_app.agents[g_app.active_agent].id_len]) : ""
	chat_sheet, comp_pane_r, comp_pane_vis = cua_computer_split_sheet(sheet, active_si < 0 ? active_tid : "")
	chat_sheet = side_chat_layout(&g_app, chat_sheet, side_chat_lane(&g_app, sheet, hdr_h, active_si), active_si >= 0, active_tid) // side_chat.odin
	composer_text_frame_begin()
	if len(g_cinline.entries) > 0 do composer_inline_sync(&g_app) // before the box is measured: a quote that left or came back changes its rows
	col_x, col_w, g_app.reply_inset = chat_column_rect(chat_sheet, is_home)
	if active_si < 0 do queue_chat_frame(&g_app, (is_home || active_no_composer) ? nil : app_active_store_thread(&g_app)) // queue_chat.odin
	if active_si < 0 do anim |= cgo_frame(&g_app, (is_home || active_no_composer) ? nil : app_active_store_thread(&g_app), true, col_x, col_w, dt) // composer_go.odin; a split's comes with its layout
	comp_h = cgo_dock_h(&g_app, composer_desired_height(&g_app.composer_field, col_w, is_home, len(g_app.composer_attachments)))
	if active_si < 0 do comp_h = composer_shown_h(comp_h, composer_h_key(is_home, g_app.active_agent, active_si))
	home_block_h = f32(32.0 + 22.0 + 112.0 + 18.0 + (32.0 * 2 + 8.0))
	home_top_y = max(sheet.y + hdr_h + 24.0, sheet.y + (sheet.h - home_block_h) * 0.44)
	comp_r = Rect{col_x, is_home ? (home_top_y + 54.0) : (sheet.y + sheet.h - comp_h - 18.0), col_w, comp_h}
	if is_home {
		sur_up, sur_down := sur_home_room() // surprise.odin
		lg = compute_launchpad_geom(&g_app, col_x, col_w, home_top_y - sur_up, comp_r.y + comp_r.h + sur_down)
	}
	cur_model = model_current(&g_app)
	active_live = (!is_home && !active_no_composer) ? app_active_store_thread(&g_app) : nil
	thread_header_pills_reset(&g_app) // drawn again below only when this page has them
	comp = thread_composer(&g_app, active_live, cur_model)
	if g_app.active_agent != pre_ev_agent && (active_live != nil || active_is_term) { // the branch is this session's from its first frame
		_, _ = ws_inspect_show(prt_thread_location(&g_app))
		prt_apply_active(&g_app)
		split_rest_ws_tick(&g_app) // split_rest.odin: and the pane it came from keeps its own
	}
	ws_btn_r, corner_r = toolbar_layout(&g_app, chat_sheet, width, sb_toggle_r, hdr_cy, -1)
	g_app.split_vis.corner_r = {}
	if active_si < 0 do g_app.split_vis.sheet = sheet // where a session brought in would make its split

	if active_si >= 0 {
		sp := &g_app.splits[active_si]
		split_compute_pane_layout(sp, &g_app.split_vis, sheet, hdr_h, comp_h)
		comp_r = g_app.split_vis.pane_comp_rects[sp.focused]
		composer_rest_heights(&g_app, sp, &g_app.split_vis) // composer_rest.odin
		comp_h = composer_shown_h(cgo_dock_h(&g_app, composer_desired_height(&g_app.composer_field, comp_r.w, false, len(g_app.composer_attachments))), composer_h_key(is_home, g_app.active_agent, active_si))
		split_compute_pane_layout(sp, &g_app.split_vis, sheet, hdr_h, comp_h)
		comp_r = g_app.split_vis.pane_comp_rects[sp.focused]
		split_hold_step(&g_app, hdr_h, comp_h) // split_hold.odin: the pane in hand
		comp_r = g_app.split_vis.pane_comp_rects[sp.focused]
		ws_btn_r, corner_r = toolbar_layout(&g_app, sheet, width, sb_toggle_r, hdr_cy, active_si)
		g_app.split_vis.corner_r = corner_r
		col_x = comp_r.x
		col_w = comp_r.w
		if active_live != nil do turn_pages_pick(active_live.id) // turn_pages.odin: the focus may have moved
		f_inset := split_pane_inset(&g_app.split_vis, sp.focused) // chat_stream.odin
		f_col_x, f_col_w := split_body_x(&g_app.split_vis, sp.focused) + f_inset, g_app.split_vis.pane_body_w[sp.focused] - f_inset
		f_is_chat := sp.panes[sp.focused] >= 0 && sp.panes[sp.focused] < g_app.agent_count && row_kind(&g_app.agents[sp.panes[sp.focused]]) == .Chat
		anim |= cgo_frame(&g_app, (is_home || active_no_composer || !f_is_chat) ? nil : active_live, true, f_col_x, f_col_w, dt) // composer_go.odin: the focused pane's lines
		notice_pad := gemini_banner(active_live, comp_r, 0, g_app.locale).pad + msg_edit_pad(active_live) + composer_cards_pad(&g_app, active_live, comp_r.w)
		g_app.split_vis.pane_vp_rects[sp.focused].h = max(0, g_app.split_vis.pane_vp_rects[sp.focused].h - notice_pad)
		chat_vp = g_app.split_vis.pane_vp_rects[sp.focused]
		pr := g_app.split_vis.pane_rects[sp.focused]
		term_vp = skin_page_rect(Rect{pr.x, pr.y + hdr_h + 1, pr.w, max(0, pr.h - hdr_h - 1)})
		if term_vp.w >= 40 && term_vp.h >= 30 do g_app.last_term_vp = term_vp

		// Pre-measure every split chat pane's exact height & scroll ONLY on tab switch, initial frame,
		// or width change (NEVER overwrite exact rendered content_h on daemon sync ticks — avoids 1-frame jump).
		need_split_measure := (g_app.active_agent != pre_ev_agent) || g_app.resizing_sidebar || g_app.split_vis.resizing_div >= 0 || split_motion_busy(&g_app.split_vis) || fw_anim
		anim |= split_motion_busy(&g_app.split_vis)
		for pi in 0 ..< sp.pane_count {
			ai := sp.panes[pi]
			if ai < 0 || ai >= g_app.agent_count || row_kind(&g_app.agents[ai]) != .Chat do continue
			pa := &g_app.agents[ai]
			p_live := app_store_thread_for_agent(&g_app, ai)
			p_scroll := &g_app.split_vis.pane_scrolls[pi]
			p_vp := g_app.split_vis.pane_vp_rects[pi]
			if g_app.split_vis.pane_auto_scroll[pi] do pa.saved_follow = true
			coasting := p_scroll.coast > 0
			anim |= scroll_area_step(p_scroll, p_vp.h, dt) // scroll_physics.odin
			if coasting && !pa.saved_follow do pa.saved_follow = chat_follow_near_bottom(p_scroll.offset, p_scroll.content_h, p_vp.h)
			p_inset := split_pane_inset(&g_app.split_vis, pi) // chat_stream.odin
			g_app.last_chat_vp_h = p_vp.h
			p_tp_mi, p_tp_h := chat_follow_tp_before(p_live)
			turn_pages_sync(&g_app, p_live, g_app.split_vis.pane_body_w[pi] - p_inset, p_vp.h, chat_sm, &th, pane = true) // turn_pages.odin
			turn_open_sync(&g_app, p_live, g_app.split_vis.pane_body_w[pi] - p_inset)
			p_lay := chat_lay(&g_split_h_cache[pi], g_app.split_vis.pane_body_w[pi], chat_sm, true, p_inset, chat_table_room(g_app.split_vis.pane_rects[pi]))
			p_measure := need_split_measure || g_app.split_vis.pane_auto_scroll[pi]
			if pa.saved_follow && !p_scroll.dragging && !p_measure && p_live != nil && (p_live.running || daemon_synced || turn_pages_thread_moving(p_live)) {
				chat_follow_sync_live_h(p_live, &p_lay, p_scroll, &th, p_tp_mi, p_tp_h, daemon_synced)
			}
			chat_place(&g_app, pa, p_live, &p_lay, p_scroll, pi == sp.focused ? &g_app.words_sel : nil, p_vp.h, &th, pa.saved_follow && !p_scroll.dragging, false, p_measure) // chat_anchor.odin
			g_app.split_vis.pane_auto_scroll[pi] = false
			pa.saved_scroll_offset = p_scroll.offset
			pa.has_saved_scroll = true
		}
		if active_live != nil && !active_no_composer do g_app.last_chat_vp_h = g_app.split_vis.pane_vp_rects[sp.focused].h
		if is_home do col_x, col_w, home_top_y, comp_h, comp_r, lg = split_draft_home_layout(&g_app, active_si, hdr_h)
	} else {
		ap_card_pad := (active_live != nil) ? composer_approval_card_height(g_app.client.state.pending_approvals[:], active_live.id, g_app.events_view.editing_appr_n > 0, comp_r.w, g_app.size_tier == .Compact) : 0.0
		if ap_card_pad > 0 do ap_card_pad += 8.0
		if !is_home do ap_card_pad += ask_dock_pad(&g_app, comp_r.w) // ask_ui.odin
		if !is_home do ap_card_pad += gemini_banner(active_live, comp_r, 0, g_app.locale).pad
		if !is_home do ap_card_pad += fam_line_pad(&g_app, active_live) // family_line.odin
		if !is_home do ap_card_pad += todo_dock_pad(active_live) // agent_events_ui.odin
		chat_vp = Rect{chat_sheet.x, sheet.y + hdr_h + 1, chat_sheet.w, max(0, comp_r.y - ap_card_pad - (sheet.y + hdr_h + 1) - 12)}
		term_vp = skin_page_rect(Rect{sheet.x, sheet.y + hdr_h + 1, sheet.w, max(0, sheet.h - hdr_h - 1)})
		if term_vp.w >= 40 && term_vp.h >= 30 do g_app.last_term_vp = term_vp

		// Pre-measure active single-pane chat height ONLY on tab switch, initial frame, or width change
		// (NEVER overwrite exact rendered content_h during scrolling or streaming ticks — eliminates bottom-bounce!)
		if !is_home && !active_no_composer {
			a := &g_app.agents[g_app.active_agent]
			g_app.last_chat_vp_h = chat_vp.h
			need_measure := (g_app.active_agent != pre_ev_agent) || g_app.chat_scroll.content_h <= 1.0 || g_app.resizing_sidebar || fw_anim
			cf := &g_app.chat_follow
			coasting := g_app.chat_scroll.coast > 0
			anim |= scroll_area_step(&g_app.chat_scroll, chat_vp.h, dt) // scroll_physics.odin
			if _, reading := cf.mode.(Chat_Read); reading && coasting && chat_follow_near_bottom(g_app.chat_scroll.offset, g_app.chat_scroll.content_h, chat_vp.h) do cf.mode = Chat_End{}
			tp_mi, tp_h := chat_follow_tp_before(active_live)
			turn_pages_sync(&g_app, active_live, col_w - g_app.reply_inset, chat_vp.h, chat_sm, &th) // turn_pages.odin
			turn_open_sync(&g_app, active_live, col_w - g_app.reply_inset)
			lay := chat_lay(&g_app.chat_h_cache, col_w, chat_sm, false, g_app.reply_inset, chat_table_room(chat_vp))
			if chat_following(cf) && !g_app.chat_scroll.dragging && !need_measure && active_live != nil && (active_live.running || daemon_synced || turn_pages_thread_moving(active_live)) {
				chat_follow_sync_live_h(active_live, &lay, &g_app.chat_scroll, &th, tp_mi, tp_h, daemon_synced)
			}
			chat_place(&g_app, a, active_live, &lay, &g_app.chat_scroll, &g_app.words_sel, chat_vp.h, &th, chat_following(cf) && !g_app.chat_scroll.dragging, chat_gliding(cf), need_measure) // chat_anchor.odin
			anim |= chat_follow_glide_step(cf, &g_app.chat_scroll, chat_vp.h, dt)
			a.saved_scroll_offset = g_app.chat_scroll.offset
			a.has_saved_scroll = true
		}
	}
	// Smooth top/bottom edge auto-scroll while dragging chat text selection, in a split's pane too.
	if words_sel_pulled(&g_app.words_sel) && !is_home && !active_no_composer {
		vel := drag_edge_autoscroll_velocity(chat_vp, g_app.mouse_y, 38.0)
		if vel < 0.0 do g_app.chat_follow.mode = Chat_Read{} // selecting upward: stop following (chat_follow.odin)
		if vel != 0.0 {
			sc := chat_active_scroll(&g_app)
			max_off := max(0.0, sc.content_h - chat_vp.h)
			new_off := clamp(sc.offset + vel * dt, 0.0, max_off)
			if abs(new_off - sc.offset) > 0.01 {
				sc.offset = new_off
				g_app.words_sel.fy = g_app.mouse_y + scroll_shown(sc)
				if active_si >= 0 do chat_follow_pane_moved(&g_app, active_si, g_app.splits[active_si].focused, -vel)
				anim = true
			}
		}
	}
	// Smooth top/bottom edge auto-scroll while dragging a local terminal selection, in a split's pane too.
	if !is_home && active_is_term && g_app.beh.overlay_count == 0 {
		if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil {
			if term_step_drag_autoscroll(ts, term_vp, g_app.mouse_x, g_app.mouse_y, dt) {
				anim = true
			}
		}
	}
	for ai in 0 ..< g_app.agent_count {
		// Elapsed labels of a thinking thread tick while it is on screen; off screen only its
		// working mark moves, and Core Animation runs that (ca_marks.odin).
		if row_working(&g_app.agents[ai]) && app_thread_on_screen(agent_id(&g_app.agents[ai])) {
			idle_label_tick_seconds() // idle_ticks.odin: the label changes once a second, not 20x
			break
		}
	}

	// The pointer, as each layer sees it (layers.odin). `mx`, `my` are the sheet's.
	raw_mx, raw_my := g_app.mouse_x, g_app.mouse_y
	glass_observe_pointer(events[:event_count], raw_mx, raw_my, width, height) // glass_experiment.odin
	mx, my := layer_mouse(&g_app, .Sheet, raw_mx, raw_my)
	if sling_pulling() do mx, my = LAYER_AWAY, LAYER_AWAY // nothing under the pull hovers
	overlay_covered := layer_blocked(&g_app, .Overlays)
	blocked := layer_blocked(&g_app, .Sheet)
	sb_layer: Layer = g_app.sidebar_open ? .Sheet : .Sidebar_Peek
	sb_mx, sb_my := layer_mouse(&g_app, sb_layer, raw_mx, raw_my)
	sb_blocked := layer_blocked(&g_app, sb_layer)
	sent_inline_frame(mx, my, blocked) // inline_images.odin: hover link between sent anchors and thumbnails
	ivid_frame_begin() // inline_video.odin
	audio_frame_begin() // audio_player.odin

	// Fluid Hover: Sidebar (pinned OR peeked!) + Dia Split Hover Popover detection
	sb_hit_r: Rect
	sb_hit := false
	sb_visible := (g_app.sidebar_open && g_app.sidebar_open_sp.value > 0.85) || (!g_app.sidebar_open && g_app.peek_sp.value > 0.7)
	if !sb_blocked && sb_visible && !sb_drag_floating(&g_app.sb_drag) && !sbu_moving(&g_app) && !spaces_moving() && !g_app.sbg.up.press && (sbg_list_hit(active_sg, sb_mx, sb_my) || rect_contains(active_sg.fixed_r, sb_mx, sb_my)) {
		for ri in 0 ..< active_sg.row_count {
			if (ri < SB_FIXED_ROWS) != rect_contains(active_sg.fixed_r, sb_mx, sb_my) do continue
			if rect_contains(active_sg.rows[ri].r, sb_mx, sb_my) {
				if !(active_sg.rows[ri].kind == .Agent && ad_dissolving(active_sg.rows[ri].agent_idx)) { // archive_dissolve.odin
					sb_hit_r = skin_row_light_rect(active_sg.rows[ri].r, active_sg.sbg.meta[ri].map_w, &th) // skin_blades.odin
					sb_hit = true
				}
				break
			}
		}
	}
	anim |= scrollbar_step(active_sg.list_vp_r, &g_app.sidebar_scroll, sb_blocked ? LAYER_AWAY : sb_mx, sb_blocked ? LAYER_AWAY : sb_my, dt)
	if sb_hit && rect_contains(active_sg.sbg.scope_r, sb_mx, sb_my) do sb_hit_r = active_sg.sbg.scope_r // project filter button
	if sb_hit && rect_contains(active_sg.sbg.sched_r, sb_mx, sb_my) do sb_hit_r = active_sg.sbg.sched_r // sched_button.odin
	fluid_hover_target(&g_app.sb_hover, sb_hit_r, sb_hit)
	anim |= fluid_hover_step(&g_app.sb_hover, dt)

	// Fluid Hover: Settings left nav rail
	if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_SETTINGS_DIALOG && settings_tab_scrolls(g_app.settings_tab) {
		anim |= scroll_area_step(&g_app.settings_scroll, settings_general_vp(set_g.pane_r).h, dt)
	}
	set_g = settings_geom_frame(&g_app, width, height)
	snav_r: Rect
	snav_on := false
	if !overlay_covered {
		if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_SETTINGS_DIALOG {
			for nr in set_g.nav_rects {
				if rect_contains(nr, raw_mx, raw_my) {
					snav_r = nr
					snav_on = true
					break
				}
			}
		}
	}
	fluid_hover_target(&g_app.settings_nav_hover, snav_r, snav_on)
	anim |= fluid_hover_step(&g_app.settings_nav_hover, dt)

	// Fluid Hover: CommandMenu (only rebuild & step while ID_CMD_MENU is actually open)
	cmd_count = 0
	if behavior_is_open(&g_app.beh, ID_CMD_MENU) {
		cmd_count = build_command_entries(&g_app, field_str(&g_app.cmd_field), &cmd_entries)
		behavior_set_roving_count(&g_app.beh, ID_CMD_MENU, i32(cmd_count))
		cmd_h = cmd_panel_height()
		cmd_r = Rect{(width - cmd_w) * 0.5, max(56.0, height * 0.18), cmd_w, cmd_h}
		cmd_input_r = skin_palette_input_rect(cmd_r)
		folder_palette_layout_input(&g_app, cmd_r, &cmd_input_r)
		remote_palette_layout_input(&g_app, cmd_r, &cmd_input_r)
		behavior_set_overlay_bounds(&g_app.beh, ID_CMD_MENU, cmd_r)
		cmd_sel_r: Rect
		cmd_sel_on := false
		if top, has_top := behavior_top_overlay(&g_app.beh); has_top && top.id == ID_CMD_MENU && top.roving_index >= 0 && int(top.roving_index) < cmd_count {
			cmd_layout_follow(int(top.roving_index))
			cmd_sel_r = cmd_row_rect(cmd_r, int(top.roving_index))
			cmd_sel_on = true
		}
		if cmd_sel_on && !g_app.cmd_hover.active {
			// Snap highlight cleanly on Frame 1 of palette open (zero 20-frame fade-in lag).
			g_app.cmd_hover.x = spring_init(cmd_sel_r.x)
			g_app.cmd_hover.y = spring_init(cmd_sel_r.y)
			g_app.cmd_hover.w = spring_init(cmd_sel_r.w)
			g_app.cmd_hover.h = spring_init(cmd_sel_r.h)
			g_app.cmd_hover.opacity = spring_init(1.0)
			g_app.cmd_hover.active = true
		} else {
			fluid_hover_target(&g_app.cmd_hover, cmd_sel_r, cmd_sel_on)
			anim |= fluid_hover_step(&g_app.cmd_hover, dt)
		}
	} else {
		cmd_pages_drop_closed(&g_app)
		g_app.cmd_hover = {}
	}

	// Tooltips (tooltips.odin): controls offer theirs while drawing; these use last frame's rects.
	sb_toggle_r = Rect{sheet.x + lay.sheet_hdr_x, hdr_cy - 14.0, 28, 28}
	sidebar_nav_sync(&g_app)
	sb_nav_r = sidebar_nav_layout(lay, sb_toggle_r, g_app.sidebar_side, hdr_cy)
	tip_frame_begin(mx, my)
	over_pages_frame_begin()
	tip(sb_toggle_r, tr(g_app.locale, .Tip_Sidebar), keys_symbols(.Sidebar_Toggle), 0, blocked || g_app.resizing_sidebar || sb_drag_active(&g_app.sb_drag) || g_app.sidebar_peeking)
	sidebar_nav_offer_tips(&g_app, sb_nav_r, blocked)
	sched_on := sched_page_active(&g_app) // sched_page.odin: the page is all the main pane shows
	launchpad_split_tooltip(&g_app, &lg, is_home && active_si < 0 && !sched_on, blocked)
	msg_actions_tooltip(&g_app, mx, my, blocked)
	limits_ctx_meter_tooltip(mx, my, blocked)
	home_prewarm_tick(&g_app, is_home && active_si < 0 && !sched_on, active_si >= 0 && !sched_on) // daemon_prewarm.odin

	// ── Draw Frame into Unified Zero-Copy Metal Buffer ───────────────────────
	dl := Draw_List{quads = out_quads, cap = max_quads, ink_shadow = skin_panel_light_ink(&th)}
	home_send_frame_begin() // home_send.odin
	sur_frame_begin() // surprise.odin
	drawn_hits_begin(&g_app, active_si, width, height) // drawn_hits.odin
	_ = skin_draw_chrome_backdrop(&dl, Rect{0, 0, width, height}, &th) // extensible OS skin window chrome
	skin_draw_frame(&dl, &g_app, width, height, &th, blocked ? -1e6 : mx, my) // skin_blades.odin
	theme_grain_draw(&dl, &th, width, height) // under everything: the window background's grain
	seam_hov := !blocked && g_app.sidebar_open && rect_contains(lay.resize_seam_r, mx, my)
	split_seam_hov := -1
	if g_app.split_vis.grab.n == 0 do g_app.split_vis.hov_n = 0
	if !blocked && active_si >= 0 {
		if split_hover_seams(&g_app.split_vis, mx, my, false) > 0 do for on, di in g_app.split_vis.hov do if on {
			split_seam_hov = di
			break
		}
	}

	visual_frame_begin(dt) // visual_render.odin: resets toggle hits & advances streaming reveal

	// Track visible native WKWebView slots this frame so overlays/peek/drag never clip under WebKit!
	vis_browser_slots := [4]i32{-1, -1, -1, -1}
	vis_browser_n := 0
	browser_obscured := wave_covers() || spaces_pane_moving() || (!g_app.sidebar_open && g_app.peek_sp.value > 0.02) || sb_drag_active(&g_app.sb_drag) || g_app.drag_hover_active

	perf_lap(.Anim)
	layers_frame_begin()
	g_perm_ui.ctrl_r, g_stash.btn_r = {}, {} // set again by the composer's footer, if it draws
	// ── 1. Pinned Frosted Sidebar (slides smoothly without squishing!) ───────
	if lay.sidebar_clip_r.w > 1.0 {
		sb_glass := glass_sidebar_enabled() && !glass_workspace_covered()
		sb_tok: Glass_Token
		if sb_glass {
			sb_card := Rect{
				lay.sidebar_clip_r.x + (g_app.sidebar_side == .Left ? 8.0 : 0.0),
				lay.sidebar_clip_r.y + 8.0,
				max(0.0, lay.sidebar_clip_r.w - 8.0),
				max(0.0, lay.sidebar_clip_r.h - 16.0),
			}
			sb_tok = glass_surface_begin(&dl, GLASS_ID_SIDEBAR, sb_card, 14.0)
		}
		old := clip_push(&dl, lay.sidebar_clip_r)
		if skin_has_glass_frame(&th) {
			// Opaque classic #F0F0F0 .window-body strictly below hdr_h so 0..hdr_h stays real translucent Aero Glass!
			draw_rect(&dl, Rect{lay.sidebar_clip_r.x, hdr_h, lay.sidebar_clip_r.w, max(0, lay.sidebar_clip_r.h - hdr_h)}, th.surfaces[5])
		}
		skin_draw_sidebar_ground(&dl, Rect{lay.sidebar_clip_r.x, hdr_h, lay.sidebar_clip_r.w, max(0, lay.sidebar_clip_r.y + lay.sidebar_clip_r.h - hdr_h)}, &th) // skin_luna.odin
		if theme_skin(&th).flush_sheet {
			_ = skin_draw_titlebar_band(&dl, Rect{lay.sidebar_clip_r.x, lay.sidebar_clip_r.y, lay.sidebar_clip_r.w, hdr_h}, &th)
		}
		sb_fa, sb_aa := draw_sidebar_contents(&dl, &pinned_sg, &g_app, &th, sm, mx, my, blocked, dt)
		anim |= sb_fa
		ambient_anim |= sb_aa
		if sp := theme_skin(&th); sp.chrome_material != .Flat && sp.flush_sheet {
			div_x := g_app.sidebar_side == .Left ? lay.sidebar_clip_r.x + lay.sidebar_clip_r.w - 1.0 : lay.sidebar_clip_r.x
			if sp.chrome_material == .Blades {
				sel_r: Rect
				for row in pinned_sg.rows[:pinned_sg.row_count] do if row.kind == .Agent && row.agent_idx == g_app.active_agent && g_app.active_agent >= 0 do sel_r = row.r
				for s in pinned_sg.sbg.splits[:pinned_sg.sbg.split_n] do if s.si == split_active_index(&g_app) do sel_r = s.r // the whole split
				blades_draw_rail(&dl, div_x, shell_top_y() + hdr_h + 8.0, height - sp.footer_band - 14.0, sel_r, &th)
			} else if sp.chrome_material == .Classic_Bevel {
				// Sunken 2px left bevel lip (#808080 outer + #000000 inner) matching the top lip of the white content well
				div_y := shell_top_y() + hdr_h - 2.0
				draw_rect(&dl, Rect{div_x - 1.0, div_y, 1.0, max(0, height - div_y)}, sp.bevel_lo_inner)
				draw_rect(&dl, Rect{div_x, div_y + 1.0, 1.0, max(0, height - div_y - 1.0)}, sp.bevel_lo)
			} else if !skin_has_list_boxes(sp) {
				div_y := skin_has_glass_frame(&th) ? hdr_h : f32(0)
				draw_rect(&dl, Rect{div_x, div_y, 1.0, max(0, lay.sidebar_clip_r.h - div_y)}, sp.divider)
			}
		}
		dl.clip = old
		sidebar_nav_draw(&dl, &g_app, sb_nav_r, &th, mx, my, blocked)
		if sb_glass do glass_surface_end(&dl, sb_tok)
	}

	perf_lap(.Sidebar)
	// ── 2. Inset Floating Translucent Workspace Sheet (`level 1`, `14pt`) ────
	// canvas.odin: with the canvas open, every session is a tile on one plane. The session you are in
	// still draws itself here, into the sheet, and is then moved onto its tile: one object at every zoom.
	canvas_on := canvas_is_open()
	if canvas_on do canvas_draw(&dl, &g_app, &th, canvas_frame_make(sheet, lay.sidebar_clip_r, width, height, hdr_h, hdr_cy, toolbar_text_x(sheet.x, sb_toggle_r), sb_toggle_r), blocked)
	live_q0 := dl.count
	chat_error_frame_begin() // chat_error_card.odin
	g_msg_act.edit_x_r = {} // message_actions.odin
	turn_resume_frame_begin() // turn_resume.odin
	setup_card_frame_begin() // setup_card.odin
	sheet_mx, sheet_my := mx, my
	tip_mx, tip_my := g_tip.mx, g_tip.my
	sheet_input_hidden := canvas_live_is_small() || split_hold_live(&g_app)
	if sheet_input_hidden { // on the canvas plane, or on a pane in hand
		mx, my = -1e6, -1e6 // the pointer is on the plane, not on the session's controls
		g_tip.mx, g_tip.my = -1e6, -1e6
		g_caret_hidden = true
	}
	if !canvas_on && spaces_pane_moving() { // nor on what is still on its way in
		mx, my = -1e6, -1e6
		g_tip.mx, g_tip.my = -1e6, -1e6
	}
	comp_stack_top := comp_r.y
	pane_q0 := dl.count
	if !canvas_on || canvas_live_visible(&g_app) {
		if skin_has_glass_frame(&th) {
			// Draw opaque #FFFFFF reading canvas strictly below hdr_h so 0..hdr_h stays real translucent Aero Glass!
			draw_surface(&dl, Rect{sheet.x, sheet.y + hdr_h, sheet.w, max(0, sheet.h - hdr_h)}, 1, 0.0, &th, 0)
		} else {
			draw_surface(&dl, sheet_drawn_rect(sheet, width, height), 1, 14.0, &th, 0)
		}
		old := clip_push(&dl, sheet)
		defer dl.clip = old
		edge_on := active_si < 0 || g_app.split_vis.gap_sp.value <= 0 // panes in hand are cards, apart from the sheet
		edge_r, edge_q0 := sheet_inside(sheet, width, height), dl.count
		pane_q0 = edge_q0
		if edge_on do _ = clip_push(&dl, edge_r) // sheet_edge.odin: a tab never covers the sheet's outline
		defer if edge_on do sheet_round_fills(&dl, edge_q0, edge_r)

		if active_si >= 0 {
			// ── Dia Multi-Pane Split Workspace (right / below tree of panes, split_panes.odin) ────
			sp := &g_app.splits[active_si]
			vis := &g_app.split_vis
			split_draw_ground(&dl, vis, sheet_drawn_rect(sheet, width, height), &th) // split_motion.odin
			chat_stream_frame_begin(&g_app) // chat_stream.odin: the hit lists every pane's chat fills
			composer_cards_gone(&g_app) // the focused chat's are drawn below
			for k in 0 ..< sp.pane_count {
				pi := split_draw_order(vis, sp, k)
				ai := sp.panes[pi]
				if !split_pane_shows(&g_app, sp, pi) do continue
				pd := split_pane_begin(&dl, vis, sp, pi, &th)
				defer split_pane_end(&dl, vis, sp, pi, pd, hdr_h, &th)
				if vis.pane_folded[pi] {
					split_draw_folded(&dl, &g_app, sp, pi, &th, blocked ? -1e6 : mx, my)
					continue
				}
				if ai < 0 {
					split_draw_draft_pane(&dl, &g_app, sp, pi, sheet, sb_toggle_r, hdr_h, hdr_cy - sheet.y, &th, sm, mx, my, blocked)
					split_draw_title_end(&dl, &g_app, active_si, pi, sheet, hdr_h, &th, mx, my, blocked)
					continue
				}
				if ai >= g_app.agent_count do continue
				pa := &g_app.agents[ai]
				pr := g_app.split_vis.pane_rects[pi]
				p_vp := g_app.split_vis.pane_vp_rects[pi]
				p_comp := g_app.split_vis.pane_comp_rects[pi]
				is_foc := (pi == sp.focused)
				sheet_hdr_cy := hdr_cy
				hdr_cy := pr.y + (hdr_cy - sheet.y) // this pane's header row (top panes share the traffic-light baseline)

				p_is_chat := row_kind(pa) != .Browser && row_kind(pa) != .Phone && row_kind(pa) != .Note && row_kind(pa) != .Diff && row_kind(pa) != .Plugin && row_kind(pa) != .Terminal
				// Each pane names its session; the focused one also carries the branch (toolbar.odin).
				// Chat panes draw their header after the chat stream so scrolled content blurs softly behind it.
				bc_x := split_pane_header_x(pr, sheet, sb_toggle_r)
				bc_right := split_title_right(vis, sp, pr, sheet, vis.corner_r)
				defer split_draw_title_end(&dl, &g_app, active_si, pi, sheet, hdr_h, &th, mx, my, blocked)
				p_body := split_body_rect(vis, pi, hdr_h) // at the width it keeps while the pane moves
				page_th := p_is_chat ? th : skin_page_theme(&th) // skin_blades.odin
				if !p_is_chat do skin_draw_page(&dl, p_body, &th)
				if !p_is_chat {
					_ = skin_draw_titlebar_band(&dl, Rect{pr.x, pr.y, pr.w, hdr_h}, &th, pr.x <= sheet.x + 1.0, pr.x + pr.w >= sheet.x + sheet.w - 1.0)
					if is_foc && ws_btn_on {
						ws_open := behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER)
						toolbar_draw_branch(&dl, &g_app, ws_btn_r, !blocked && rect_contains(ws_btn_r, mx, my), ws_open, ws_art_count, &th)
						bc_right = ws_btn_r.x - 10.0
					} else if !is_foc do bc_right = split_rest_branch(&dl, &g_app, sp, pi, sheet, sheet_hdr_cy, bc_right, &th) // split_rest.odin
					if pr.y <= sheet.y + 0.5 && pr.x + pr.w >= sheet.x + sheet.w - 0.5 do bc_right = update_note_toolbar_room(&g_app, bc_x, bc_right, hdr_cy, row_kind(pa) == .Diff ? 400 : 160) // update_ready.odin
					if row_kind(pa) == .Diff do bc_right = diff_view_draw_header(&dl, &th, bc_right, pr.y, hdr_h, mx, my, blocked) - 8.0
					anim |= toolbar_pane_header(&dl, &g_app, pi, ai, bc_x, bc_right, pr.y, hdr_h, is_foc, false, &th, mx, my, blocked, dt)
				}

				// Native WKWebView Browser preview pane!
				if row_kind(pa) == .Browser {
					p_br_vp := p_body
					bt := app_browser_for_agent(&g_app, ai)
					b_geom, b_anim := draw_browser_toolbar(&dl, p_br_vp, bt, is_foc && !blocked, &page_th, g_app.size_tier, mx, my, blocked, dt, out_ime_rect)
					anim |= b_anim
					if is_foc do g_app.browser_tb_geom = b_geom
					page_r := (bt != nil && bt.vp_preset != .Fill) ? b_geom.page_r : sheet_page_rect(b_geom.webview_r, sheet, width, height) // sheet_edge.odin
					page_bl, page_br := sheet_page_corners(page_r, sheet, width, height)
					p_away := browser_obscured || pd.on || annot_covers(bt) || layers_hide_page(&g_app, page_r) // moving: a picture of the page goes with the pane
					if bt != nil && bt.native_slot >= 0 && browser_tab_shows_page(bt) && !p_away && page_r.w > 16.0 && page_r.h > 16.0 {
						diri_os_browser_set_frame(bt.native_slot, page_r.x, page_r.y, page_r.w, page_r.h, true)
						diri_os_browser_set_corners(bt.native_slot, max(f32(0), skin_sheet_radius(&th) - 1), page_bl, page_br)
						tip_page_shown(page_r)
						if vis_browser_n < 4 {
							vis_browser_slots[vis_browser_n] = bt.native_slot
							vis_browser_n += 1
						}
					} else if bt != nil && browser_tab_shows_page(bt) && p_away && page_r.w > 16.0 && page_r.h > 16.0 {
						shown := browser_present_obscured(&dl, bt.native_slot, page_r, page_bl, page_br, &vis_browser_slots, &vis_browser_n)
						anim |= annot_draw(&dl, bt, page_r, shown, &page_th, mx, my, blocked, out_ime_rect) // browser_annotate.odin
					}
					continue
				}

				// Native Phone pane (iOS Simulator + iPhone Mirroring, paired with CUA & Reflex)!
				if row_kind(pa) == .Phone {
					p_ph_vp := p_body
					if pp := app_phone_for_agent(&g_app, ai); pp != nil {
						anim |= draw_phone_pane(&dl, p_ph_vp, pp, is_foc && !blocked, &page_th, g_app.size_tier, mx, my, blocked, g_app.elapsed_sec)
					}
					continue
				}

				// Notion-grade Block Note pane!
				if row_kind(pa) == .Note {
					p_note_vp := p_body
					if ed := app_note_for_agent(&g_app, ai); ed != nil {
						n_anim, n_cur := draw_note_editor(&dl, ed, p_note_vp, &page_th, sm, mx, my, blocked, is_foc && !blocked, dt, is_foc ? out_ime_rect : nil)
						anim |= n_anim
						if is_foc do g_app.note_cursor = n_cur
					}
					continue
				}

				if row_kind(pa) == .Diff {
					p_diff_vp := p_body
					anim |= diff_view_draw(&dl, &page_th, &g_app, p_diff_vp, mx, my, is_foc, blocked, dt, is_foc ? out_ime_rect : nil)
					continue
				}

				if row_kind(pa) == .Plugin {
					p_plug_vp := p_body
					anim |= plugin_tab_draw(&dl, &g_app, ai, p_plug_vp, &page_th, mx, my, !blocked, is_foc && !blocked, dt, is_foc ? out_ime_rect : nil)
					continue
				}

				// Terminal pane: full-height interactive VT100/xterm/OSC grid (no chat composer!)
				if row_kind(pa) == .Terminal {
					p_term_vp := p_body
					p_grid := dup_resume_pane(&dl, &g_app, ai, p_term_vp, &page_th) // dup_resume.odin
					p_mx := !blocked ? mx : f32(-1e9)
					p_my := !blocked ? my : f32(-1e9)
					g_term_draw_keep_size = split_holds_size(vis, pi)
					defer g_term_draw_keep_size = false
					anim |= draw_terminal_pane(&dl, app_term_for_agent(&g_app, ai), p_grid, is_foc && !blocked, &page_th, g_app.elapsed_sec, is_foc ? out_ime_rect : nil, p_mx, p_my)
					continue
				}

				// Pane chat stream (scrollable Markdown / LaTeX / Images / Thinking!)
				p_live := app_store_thread_for_agent(&g_app, ai)
				p_scroll := &g_app.split_vis.pane_scrolls[pi]
				p_col_x := split_body_x(vis, pi)
				p_col_w := vis.pane_body_w[pi]

				p_scroll_y := max(f32(0), scroll_shown(p_scroll))
				p_draw_vp, p_q0, vp_old, fade_old, p_blur, p_top_blur := composer_blur_chat_push(&dl, p_vp, pr.y + pr.h, canvas_live_is_small() || pd.on, COMPOSER_FLOAT_GAP_SPLIT, COMPOSER_FLOAT_FADE_SPLIT, pane_top = pr.y, scroll_y = p_scroll_y)
				if !p_top_blur do toolbar_top_fade(&dl, p_scroll_y) // toolbar.odin: fallback alpha fade when top blur is inactive
				p_mx, p_my := mx, my
				mx, my := chat_float_mouse(p_vp, mx, my)
				p_cgo_q0 := dl.count
				p_cgo_k0, p_cgo_k1: i32
				if is_foc && cgo_covers(mx, my) do mx, my = -1e6, -1e6 // composer_go.odin: the box is over the words
				cy := p_vp.y + chat_stream_top(true) + chat_find_room(p_live, p_scroll, is_foc ? &g_app.words_sel : nil) - scroll_shown(p_scroll) // chat_find.odin
				if p_live != nil {
					if is_foc do split_turns_begin(p_live.id, p_vp.h) // turn_nav.odin
					p_model := is_foc ? cur_model : model_spec_by_id(p_live.model_id)
					p_inset := split_pane_inset(vis, pi) // chat_stream.odin
					cs := Chat_Stream{
						live = p_live, a = pa, ai = ai, model = p_model, comp = is_foc ? comp : thread_composer(&g_app, p_live, p_model),
						col_x = p_col_x, col_w = p_col_w, inset = p_inset, vp = p_vp, draw_vp = p_draw_vp, sm = chat_sm,
						scroll = p_scroll, cache = &g_split_h_cache[pi],
						wi = is_foc ? &g_app.words_wi : nil, sel = is_foc ? &g_app.words_sel : nil, split = true, zoom = u64(pi + 1),
					}
					s_anim, s_ambient: bool
					cy, s_anim, s_ambient, p_cgo_k0, p_cgo_k1 = chat_draw_stream(&dl, &g_app, &cs, &th, mx, my, blocked) // chat_stream.odin
					anim |= s_anim
					ambient_anim |= s_ambient
				} else {
					for &m in row_offline_msgs(pa) {
						txt := privacy_redact_text(msg_text(&m, g_app.locale), context.temp_allocator)
						if m.from_user {
							max_bw := min(p_col_w * 0.80, 420.0)
							tw := min(measure_text(txt, sm.body_pt, .Regular), max(60.0, max_bw - 24.0))
							_, th_h := measure_text_wrapped(txt, tw + 1, sm.body_pt, 20.0, .Regular)
							bw := min(max_bw, tw + 24.0)
							bh := th_h + 16.0
							br := Rect{p_col_x + p_col_w - bw, cy, bw, bh}
							draw_surface(&dl, br, 2, 14.0, &th, 0)
							draw_text_wrapped(&dl, txt, br.x + 12, br.y + 8, max(40, br.w - 24), sm.body_pt, 20.0, th.text, .Regular)
							cy += bh + 14.0
						} else {
							_, th_h := measure_text_wrapped(txt, p_col_w, sm.body_pt, 21.0, .Regular)
							draw_text_wrapped(&dl, txt, p_col_x, cy, p_col_w, sm.body_pt, 21.0, th.text, .Regular)
							cy += th_h + 14.0
						}
					}
					if row_working(pa) {
						draw_agent_activity_row(&dl, p_col_x, cy, p_col_w, &g_app, ai, &th)
						idle_label_tick_seconds() // the mark runs in Core Animation
						cy += 32.0
					}
				}
				p_scroll.content_h = (cy + scroll_shown(p_scroll)) - p_vp.y + 12.0
				if p_live != nil && !p_scroll.dragging {
					p_lay := chat_lay(&g_split_h_cache[pi], p_col_w, chat_sm, true, split_pane_inset(vis, pi), chat_table_room(pr))
					if add := chat_open_step(&g_app, p_live, &p_lay, &th); add > 0 {
						p_scroll.content_h += add
						if is_foc {
							words_keep_shift(&g_app, add)
							split_turns_shift(add)
						}
						if !pa.saved_follow {
							p_scroll.offset += add
							scroll_anchor_shift(&pa.anchor.at, add)
						}
					}
					if chat_open_more(p_live) do anim = true
				}
				if is_foc do anim |= split_turns_glide_step(pa, p_scroll, p_vp.h, dt) // turn_nav.odin
				if is_foc do chat_follow_pane_settle(&g_app, pa, p_scroll, p_vp.h) // chat_follow.odin
				if pa.saved_follow && !p_scroll.dragging { // chat_follow.odin: the exact height is known now
					p_end := max(0.0, p_scroll.content_h - p_vp.h)
					if abs(p_scroll.offset - p_end) > 0.25 {
						p_scroll.offset = p_end
						pa.saved_scroll_offset = p_end
						anim = true
					}
				} else if !p_scroll.dragging { // content above may have shrunk past the end
					p_scroll.offset = scroll_anchor_clamp(&pa.anchor.at, p_scroll.offset, p_scroll.content_h - p_vp.h)
					pa.saved_scroll_offset = p_scroll.offset
				}
				if p_live != nil && is_foc { // chat_find.odin
					if f_off, f_move, f_again := chat_find_chat_end(&dl, &g_app, p_live, &g_app.words_wi, p_vp, p_scroll, &th); f_again {
						anim = true
						if f_move {
							p_scroll.offset = f_off
							pa.saved_follow = false
							pa.saved_scroll_offset = f_off
						}
					}
				}
				if p_live != nil && is_foc do anim |= cgo_chat_end(&dl, &g_app, p_vp, p_cgo_q0, p_cgo_k0, p_cgo_k1, &th, mx, my, blocked, dt) // composer_go.odin
				dl.fade = fade_old
				dl.clip = vp_old
				split_body_drawn(&dl, vis, sp, pi, p_q0) // split_motion.odin: lines about to break anew
				p_stack_top := p_vp.y + p_vp.h + COMPOSER_FLOAT_GAP_SPLIT
				composer_blur_chat_end(&dl, p_blur, p_q0, cy, p_vp, p_comp, sheet_drawn_rect(sheet, width, height), skin_sheet_radius(&th), pr.y + pr.h, p_stack_top, g_app.size_tier, &th, COMPOSER_BLUR_LEAD_SPLIT, pane_top = pr.y, scroll_y = p_scroll_y, top_blur = p_top_blur, top_lead = COMPOSER_BLUR_TOP_LEAD_SPLIT)
				if p_live != nil && is_foc do msg_actions_selection_bar(&dl, &g_app, p_vp, &th, mx, my, blocked) // its rows came with the chat (chat_stream.odin)
				if p_live != nil && is_foc && chat_find_targets(p_live) do chat_find_bar_draw(&dl, &g_app, p_vp, &th)
				anim |= draw_overlay_scrollbar(&dl, p_vp, p_scroll, mx, my, &th, dt)
				mx, my = p_mx, p_my // the pane's header & composer below take the real pointer
				_ = skin_draw_titlebar_band(&dl, Rect{pr.x, pr.y, pr.w, hdr_h}, &th, pr.x <= sheet.x + 1.0, pr.x + pr.w >= sheet.x + sheet.w - 1.0)
				if is_foc && ws_btn_on {
					ws_open := behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER)
					toolbar_draw_branch(&dl, &g_app, ws_btn_r, !blocked && rect_contains(ws_btn_r, mx, my), ws_open, ws_art_count, &th)
					bc_right = ws_btn_r.x - 10.0
				} else if !is_foc do bc_right = split_rest_branch(&dl, &g_app, sp, pi, sheet, sheet_hdr_cy, bc_right, &th) // split_rest.odin
				if pr.y <= sheet.y + 0.5 && pr.x + pr.w >= sheet.x + sheet.w - 0.5 do bc_right = update_note_toolbar_room(&g_app, bc_x, bc_right, hdr_cy, 160) // update_ready.odin
				anim |= toolbar_pane_header(&dl, &g_app, pi, ai, bc_x, bc_right, pr.y, hdr_h, is_foc, false, &th, mx, my, blocked, dt)

				// Bottom composer per pane (focused pane = full interactive composer; unfocused = quiet clickable card)
				if sp_sk := theme_skin(&th); sp_sk.chrome_material != .Flat && sp_sk.flush_sheet {
					tray_y := min(p_comp.y - 8.0, p_vp.y + p_vp.h)
					tray_r := Rect{pr.x, tray_y, pr.w, max(0, pr.y + pr.h - tray_y)}
					_ = skin_draw_chrome_backdrop(&dl, tray_r, &th)
					if sp_sk.chrome_material != .Blades do draw_rect(&dl, Rect{tray_r.x, tray_r.y, tray_r.w, 1.0}, sp_sk.divider)
				}
				if is_foc {
					if p_live != nil { // what stands over the box, like the single chat's
						p_edit := msg_edit_pad(p_live)
						if p_edit > 0 do msg_edit_draw_notice(&dl, p_comp, p_comp.y, &th, mx, my, blocked) // message_actions.odin
						anim |= composer_cards_draw(&dl, &g_app, p_live, {p_comp.x, p_comp.y - p_edit, p_comp.w, p_comp.h}, &th, mx, my, blocked, out_ime_rect, dt) // ask_ui.odin
						gemini_banner_draw(&dl, gemini_banner(p_live, p_comp, p_edit + composer_cards_pad(&g_app, p_live, p_comp.w), g_app.locale), &th, mx, my, blocked)
					}
					p_ph := comp.busy ? tr(g_app.locale, .Followup_Placeholder) : tr(g_app.locale, .Reply_Placeholder)
					p_suggests := !blocked && !comp.stop && prompt_suggestion_visible(&g_app, p_live) // prompt_suggestion.odin
					if p_suggests do p_ph = ""
					if aph, ok := ask_ui_placeholder(&g_app); ok do p_ph = aph // ask_ui.odin
					p_input_r: Rect
					pc_att_r, pc_mode_r, pc_send_r: Rect
					p_cgo_r, p_cgo_clip, p_cgo_anim := cgo_box_frame(&g_app, p_comp, dt) // composer_go.odin
					anim |= p_cgo_anim
					if p_live != nil && cgo_loose() { // the box is in the chat, or on its way: the same as the single chat
						_, pc_att_r, pc_mode_r, _ = draw_ff_input_message(
							&dl, p_comp, &g_app.composer_field, p_ph, model_trigger_label(cur_model, app_active_store_thread(&g_app)), cur_model.logo_id, comp.stop,
							!blocked && !mcpx_elicit_holds_focus(&g_app) && g_app.beh.focused_id == ID_COMPOSER_INPUT,
							behavior_is_open(&g_app.beh, ID_MODE_MENU) && !g_mln.side,
							g_app.send_btn_scale.value,
							&th, g_app.size_tier, mx, my, blocked, out_ime_rect,
							g_app.composer_attachments[:], &g_app.composer_att_hit,
							&g_app.voice, &g_app.composer_voice_hit,
							p_blur, model_chip(cur_model, true), .Row,
						)
						if cgo_away(&g_app) do cgo_dock_draw(&dl, &g_app, p_comp, p_ph, &th, mx, my, blocked)
						p_cgo_old := clip_push(&dl, p_cgo_clip)
						p_cgo_bg := composer_blur_bg_rgb(&th)
						draw_rect(&dl, p_cgo_r, Color{p_cgo_bg[0], p_cgo_bg[1], p_cgo_bg[2], 1}, COMPOSER_RADIUS) // solid: it passes over words
						p_input_r, _, _, pc_send_r = draw_ff_input_message(
							&dl, cgo_whole(p_cgo_r), &g_app.composer_field, cgo_placeholder(&g_app, p_ph), model_trigger_label(cur_model, app_active_store_thread(&g_app)), cur_model.logo_id, comp.stop && !cgo_away(&g_app),
							!blocked && g_app.beh.focused_id == ID_COMPOSER_INPUT,
							behavior_is_open(&g_app.beh, ID_MODE_MENU) && !g_mln.side,
							g_app.send_btn_scale.value,
							&th, g_app.size_tier, cgo_dragging() ? -1e6 : mx, my, blocked, out_ime_rect,
							g_app.composer_attachments[:], &g_app.composer_att_hit,
							&g_app.voice, &g_app.composer_voice_hit,
							false, {}, .Box,
						)
						dl.clip = p_cgo_old
					} else {
						p_input_r, pc_att_r, pc_mode_r, pc_send_r = draw_ff_input_message(
							&dl, p_comp, &g_app.composer_field, p_ph, model_trigger_label(cur_model, app_active_store_thread(&g_app)), cur_model.logo_id, comp.stop && !cgo_has_notes(),
							!blocked && !mcpx_elicit_holds_focus(&g_app) && g_app.beh.focused_id == ID_COMPOSER_INPUT,
							behavior_is_open(&g_app.beh, ID_MODE_MENU) && !g_mln.side,
							g_app.send_btn_scale.value,
							&th, g_app.size_tier, mx, my, blocked, out_ime_rect,
							g_app.composer_attachments[:], &g_app.composer_att_hit,
							&g_app.voice, &g_app.composer_voice_hit,
							p_blur, model_chip(cur_model, true),
						)
					}
					if p_suggests do prompt_suggestion_draw_over(&dl, p_input_r, p_live.suggestion, &th)
					tips_composer(&g_app, pc_att_r, pc_mode_r, pc_send_r, comp, blocked)
					composer_footer_draw(&dl, &g_app, pc_mode_r, p_comp, p_live, false, cur_model.provider, &th, mx, my, blocked) // permissions, schedule, context
				} else {
					p_cards, p_cards_anim := split_rest_cards(&dl, &g_app, pi, ai, p_live, p_comp, p_vp.h + vis.pane_rest_pad[pi], &th, dt) // split_rest.odin
					anim |= p_cards_anim
					gemini_banner_draw(&dl, gemini_banner(p_live, p_comp, p_cards, g_app.locale), &th, -1e6, -1e6, true)
					composer_rest_draw(&dl, &g_app, pi, ai, p_live, p_comp, p_blur, &th) // composer_rest.odin
				}
			}
			split_bodies_settle(vis)
			if !split_moving(vis) do split_draw_dividers(&dl, sp, vis, &th) // over the panes' edges
			_ = privacy_toolbar_draw(&dl, &g_app, vis.corner_r.x - 6.0, sheet.y, hdr_h, &th, mx, my, blocked) // privacy_mode.odin
			// Dim the panes that don't have focus so the active one reads at a glance. The veil is the
			// sheet's own rounded shape, inside its hairline, clipped to each pane: outer corners stay round,
			// seams stay square, and the sheet's edge is one line across every pane.
			if sp.pane_count > 1 && theme_skin(&th).id == .Default {
				veil := surface_color(&th, 1)
				veil[3] = th.dark ? 0.38 : 0.32
				clip_old := dl.clip
				for pi in 0 ..< sp.pane_count {
					if pi == sp.focused || !vis.pane_on[pi] || split_pane_apart(vis, sp, pi) do continue
					dl.clip = clip_old
					_ = clip_push(&dl, vis.pane_rects[pi])
					draw_rect(&dl, edge_r, veil, max(f32(0), skin_sheet_radius(&th) - 1))
				}
				dl.clip = clip_old
			}
		}
		home_pd: Split_Pane_Draw // the focused ⌘D pane moves with its launchpad
		if active_si >= 0 && is_home do home_pd = split_pane_begin(&dl, &g_app.split_vis, &g_app.splits[active_si], g_app.splits[active_si].focused, &th, again = true)
		defer if active_si >= 0 && is_home do split_pane_end(&dl, &g_app.split_vis, &g_app.splits[active_si], g_app.splits[active_si].focused, home_pd, hdr_h, &th, again = true)
		if (active_si < 0 || is_home) && !sched_on { // a focused ⌘D draft pane draws the home launchpad + composer here
			if is_home && active_si < 0 { // update_ready.odin: home's toolbar row is empty
				_ = update_note_toolbar_room(&g_app, toolbar_text_x(sheet.x, sb_toggle_r), toolbar_right(sheet, width, sb_toggle_r) - 6.0, hdr_cy, 0)
			}

			col_x, col_w, g_app.reply_inset = chat_column_rect(chat_sheet, is_home)
			comp_h = composer_desired_height(&g_app.composer_field, col_w, is_home, len(g_app.composer_attachments))
			if active_si < 0 do comp_h = composer_shown_h(comp_h, composer_h_key(is_home, g_app.active_agent, active_si))
			comp_r = Rect{col_x, is_home ? (home_top_y + 54.0) : (sheet.y + sheet.h - comp_h - 18.0), col_w, comp_h}
			sur_up, sur_down := sur_home_room() // surprise.odin
			lg = compute_launchpad_geom(&g_app, col_x, col_w, home_top_y - sur_up, comp_r.y + comp_r.h + sur_down)
			if active_si >= 0 do col_x, col_w, home_top_y, comp_h, comp_r, lg = split_draft_home_layout(&g_app, active_si, hdr_h)
			if is_home && active_si < 0 do xm_sky(&dl, chat_sheet, comp_r, &th, dt) // christmas.odin

			page_th := skin_page_theme(&th) // skin_blades.odin
			if active_is_browser || active_is_phone || active_is_note || active_is_diff || active_is_plugin || active_is_term do skin_draw_page(&dl, term_vp, &th)
			if active_is_browser {
				bt := app_browser_for_agent(&g_app, g_app.active_agent)
				b_geom, b_anim := draw_browser_toolbar(&dl, term_vp, bt, !blocked, &page_th, g_app.size_tier, mx, my, blocked, dt, out_ime_rect)
				anim |= b_anim
				g_app.browser_tb_geom = b_geom
				page_r := (bt != nil && bt.vp_preset != .Fill) ? b_geom.page_r : sheet_page_rect(b_geom.webview_r, sheet, width, height) // sheet_edge.odin
				page_bl, page_br := sheet_page_corners(page_r, sheet, width, height)
				p_away := browser_obscured || annot_covers(bt) || layers_hide_page(&g_app, page_r)
				if bt != nil && bt.native_slot >= 0 && browser_tab_shows_page(bt) && !p_away && page_r.w > 16.0 && page_r.h > 16.0 {
					diri_os_browser_set_frame(bt.native_slot, page_r.x, page_r.y, page_r.w, page_r.h, true)
					diri_os_browser_set_corners(bt.native_slot, max(f32(0), skin_sheet_radius(&th) - 1), page_bl, page_br)
					tip_page_shown(page_r)
					if vis_browser_n < 4 {
						vis_browser_slots[vis_browser_n] = bt.native_slot
						vis_browser_n += 1
					}
				} else if bt != nil && browser_tab_shows_page(bt) && p_away && page_r.w > 16.0 && page_r.h > 16.0 {
					shown := browser_present_obscured(&dl, bt.native_slot, page_r, page_bl, page_br, &vis_browser_slots, &vis_browser_n)
					anim |= annot_draw(&dl, bt, page_r, shown, &page_th, mx, my, blocked, out_ime_rect) // browser_annotate.odin
				}
			} else if active_is_phone {
				if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
					anim |= draw_phone_pane(&dl, term_vp, pp, !blocked, &page_th, g_app.size_tier, mx, my, blocked, g_app.elapsed_sec)
				}
			} else if active_is_note {
				if ed := app_note_for_agent(&g_app, g_app.active_agent); ed != nil {
					n_anim, n_cur := draw_note_editor(&dl, ed, term_vp, &page_th, sm, mx, my, blocked, !blocked, dt, out_ime_rect)
					anim |= n_anim
					g_app.note_cursor = n_cur
				}
			} else if active_is_diff {
				anim |= diff_view_draw(&dl, &page_th, &g_app, term_vp, mx, my, true, blocked, dt, out_ime_rect)
			} else if active_is_plugin {
				anim |= plugin_tab_draw(&dl, &g_app, g_app.active_agent, term_vp, &page_th, mx, my, !blocked, !blocked, dt, out_ime_rect)
			} else if active_is_term {
				t_grid := dup_resume_pane(&dl, &g_app, g_app.active_agent, term_vp, &page_th) // dup_resume.odin
				t_mx := !blocked ? mx : f32(-1e9)
				t_my := !blocked ? my : f32(-1e9)
				anim |= draw_terminal_pane(&dl, app_term_for_agent(&g_app, g_app.active_agent), t_grid, !blocked, &page_th, g_app.elapsed_sec, out_ime_rect, t_mx, t_my)
			} else {
			home_send_mark_lo(&dl) // the home that fades when its prompt is sent, the conversation that comes in (home_send.odin)
			if is_home {
				// Subtle project context pill centered cleanly above headline (always clickable to switch, pick folder, or No project!)
				{
					grp_lbl := new_session_project_label(&g_app) // remote_folders.odin
					pr := lg.project_pill_r
					p_skin := theme_skin(&th).button_style != .Flat
					if k := space_draft_index(g_app.new_chat_group); k >= 0 {
						sp_mark(&dl, k, pr.x + 17, pr.y + pr.h * 0.5, 1, &th)
						draw_text_ellipsized(&dl, grp_lbl, pr.x + 30, pr, pr.w - 30, 12, th.text, .Medium)
					} else {
						p_open := behavior_is_open(&g_app.beh, ID_PROJECT_TARGET_MENU)
						p_hov := !blocked && rect_contains(pr, mx, my)
						sur_home_plate(&dl, pr, pr.h * 0.5, &th)
						if !skin_draw_button(&dl, pr, pr.h * 0.5, &th, .Secondary, p_hov, p_open, -1.0) {
							draw_rect(&dl, pr, (p_hov || p_open) ? th.hover_fill : Color{0, 0, 0, 0}, pr.h * 0.5, (p_hov || p_open) ? th.border_strong : th.border, 1.0)
						}
						draw_files_icon(&dl, pr.x + 13.0, pr.y + pr.h * 0.5, (p_hov || p_open || p_skin) ? th.text_secondary : th.text_muted, 11.5)
						draw_text_ellipsized(&dl, grp_lbl, pr.x + 23.0, pr, max(16.0, pr.w - 45.0), 11.5, (p_hov || p_open || p_skin) ? th.text : th.text_muted, .Regular)
						draw_chevron_down(&dl, pr.x + pr.w - 12.0, pr.y + pr.h * 0.5, (p_hov || p_open || p_skin) ? th.text_secondary : th.text_muted, p_open)
						tip_hov(p_hov && !p_open, pr, tr(g_app.locale, .Tip_Project))
					}

					sur_home_plate(&dl, lg.machine_pill_r, lg.machine_pill_r.h * 0.5, &th)
					remote_machine_chip_draw(&dl, &g_app, lg.machine_pill_r, !blocked && rect_contains(lg.machine_pill_r, mx, my), &th)
					if lg.has_checkout {
						cr := lg.checkout_pill_r
						c_open := g_ckm.menu == .Branch && behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU)
						c_hov := !blocked && rect_contains(cr, mx, my)
						sur_home_plate(&dl, cr, cr.h * 0.5, &th)
						if !skin_draw_button(&dl, cr, cr.h * 0.5, &th, .Secondary, c_hov, c_open, -1.0) {
							c_fill := (c_hov || c_open) ? th.hover_fill : Color{0, 0, 0, 0}
							c_bdr := (c_hov || c_open) ? th.border_strong : th.border
							draw_rect(&dl, cr, c_fill, cr.h * 0.5, c_bdr, 1.0)
						}
						c_ic := (c_hov || c_open || p_skin) ? th.text_secondary : th.text_muted
						draw_ui_icon(&dl, .Git_Branch_02, cr.x + 13.0, cr.y + cr.h * 0.5, 11.5, c_ic)
						cbuf: [96]u8
						clbl := checkout_pill_label(&g_app.checkout, g_app.locale, cbuf[:])
						draw_text_ellipsized(&dl, clbl, cr.x + 23.0, cr, max(16.0, cr.w - 45.0), 11.5, (c_hov || c_open || p_skin) ? th.text : th.text_muted, .Regular)
						draw_chevron_down(&dl, cr.x + cr.w - 12.0, cr.y + cr.h * 0.5, (c_hov || c_open || p_skin) ? th.text_secondary : th.text_muted, c_open)
						tip_hov(c_hov && !c_open, cr, tr(g_app.locale, .Tip_Checkout))
					}
				}

				disp := type_spec(.Display, g_app.size_tier)
				title_up, _ := sur_home_room()
				title_w := measure_text(tr(g_app.locale, .Home_Title), disp.size_pt, disp.style)
				g_sur.title = {col_x + (col_w - title_w) * 0.5, home_top_y - title_up, title_w, disp.line_h}
				draw_home_title(&dl, &g_app, Rect{col_x, home_top_y - title_up, col_w, disp.line_h}, disp, &th)

				// Unified Dia-style Launchpad chips: Row 1 = Installed TUI Agents (MRU) + More, Row 2 = Workspace Surfaces
				for i in 0 ..< lg.row1_count {
					ch := lg.row1[i]
					sur_home_plate(&dl, ch.r, ch.r.h * 0.5, &th)
					draw_launchpad_chip(&dl, ch, !blocked && rect_contains(ch.r, mx, my), g_app.locale, &th)
				}
				for i in 0 ..< lg.row2_count {
					ch := lg.row2[i]
					sur_home_plate(&dl, ch.r, ch.r.h * 0.5, &th)
					draw_launchpad_chip(&dl, ch, !blocked && rect_contains(ch.r, mx, my), g_app.locale, &th)
				}
			} else {
				a := &g_app.agents[g_app.active_agent]
				ap_card_h := (active_live != nil) ? composer_approval_card_height(g_app.client.state.pending_approvals[:], active_live.id, g_app.events_view.editing_appr_n > 0, comp_r.w, g_app.size_tier == .Compact) : 0.0
				extra_above_comp := (ap_card_h > 0 ? ap_card_h + 8.0 : 0.0) + ask_dock_pad(&g_app, comp_r.w) + fam_line_pad(&g_app, active_live) + todo_dock_pad(active_live)
				stack_top := comp_r.y - extra_above_comp - gemini_banner(active_live, comp_r, 0, g_app.locale).pad
				comp_stack_top = min(comp_stack_top, stack_top)
				chat_vp = Rect{chat_sheet.x, sheet.y + hdr_h + 1, chat_sheet.w, max(0, stack_top - (sheet.y + hdr_h + 1) - 12)}
				chat_scroll_y := max(f32(0), scroll_shown(&g_app.chat_scroll))
				chat_draw_vp, chat_q0, vp_old, fade_old, chat_blur, chat_top_blur := composer_blur_chat_push(&dl, chat_vp, sheet.y + sheet.h, canvas_live_is_small(), pane_top = sheet.y, scroll_y = chat_scroll_y)
				if !chat_top_blur do toolbar_top_fade(&dl, chat_scroll_y) // toolbar.odin: fallback alpha fade when top blur is inactive
				mx, my := chat_float_mouse(chat_vp, mx, my)
				if (g_app.mention_popup.open && rect_contains(g_app.mention_popup.popup_rect, mx, my)) ||
				   (g_stash.open && rect_contains(g_stash.popover_r, mx, my)) ||
				   (g_ctx_pop.open && rect_contains(g_ctx_pop.r, mx, my)) ||
				   (g_perm_ui.menu_open && rect_contains(g_perm_ui.menu_r, mx, my)) ||
				   (g_ftips.vis.value > 0.02 && rect_contains(g_ftips.card_r, mx, my)) || cgo_covers(mx, my) {
					mx, my = -1e6, -1e6
				}
				cgo_q0 := dl.count
				cgo_k0, cgo_k1: i32
				chat_y0 := scroll_shown(&g_app.chat_scroll)
				cy := chat_vp.y + chat_stream_top(false) + chat_find_room(active_live, &g_app.chat_scroll, &g_app.words_sel) - chat_y0
				msg_scroller_begin_frame(&g_app.msg_scroller)
				chat_stream_frame_begin(&g_app) // chat_stream.odin

				if active_live != nil {
					cs := Chat_Stream{
						live = active_live, a = a, ai = g_app.active_agent, model = cur_model, comp = comp,
						col_x = col_x, col_w = col_w, inset = g_app.reply_inset, vp = chat_vp, draw_vp = chat_draw_vp, sm = chat_sm,
						scroll = &g_app.chat_scroll, cache = &g_app.chat_h_cache, follow = &g_app.chat_follow, rail = &g_app.msg_scroller,
						wi = &g_app.words_wi, sel = &g_app.words_sel,
					}
					s_anim, s_ambient: bool
					cy, s_anim, s_ambient, cgo_k0, cgo_k1 = chat_draw_stream(&dl, &g_app, &cs, &th, mx, my, blocked) // chat_stream.odin
					anim |= s_anim
					ambient_anim |= s_ambient
				} else {
					msgs := row_offline_msgs(a)
					for &m, mi in msgs {
						msg_y_start := cy
						txt := privacy_redact_text(msg_text(&m, g_app.locale), context.temp_allocator)
						if m.from_user {
							max_bw := min(col_w * 0.74, 680.0)
							tw := min(measure_text(txt, sm.body_pt, .Regular), max(60.0, max_bw - 28.0))
							_, th_h := measure_text_wrapped(txt, tw + 1, sm.body_pt, 20.0, .Regular)
							bw := min(max_bw, tw + 28.0)
							bh := th_h + 18.0
							br := Rect{col_x + col_w - bw, cy, bw, bh}
							draw_surface(&dl, br, 2, 16.0, &th, 0)
							draw_text_wrapped(&dl, txt, br.x + 14, br.y + 9, max(40, br.w - 28), sm.body_pt, 20.0, th.text, .Regular)
							cy += bh + 16.0
							paired := (mi + 1 < len(msgs) && !msgs[mi + 1].from_user) ? msg_text(&msgs[mi + 1], g_app.locale) : ""
							msg_scroller_record_item(&g_app.msg_scroller, mi, msg_y_start + chat_y0 - chat_vp.y, bh, txt, paired)
						} else {
							_, th_h := measure_text_wrapped(txt, col_w, sm.body_pt, 21.0, .Regular)
							draw_text_wrapped(&dl, txt, col_x, cy, col_w, sm.body_pt, 21.0, th.text, .Regular)
							cy += th_h + 16.0
						}
					}
					if row_working(a) {
						draw_agent_activity_row(&dl, col_x, cy, col_w, &g_app, g_app.active_agent, &th)
						idle_label_tick_seconds() // idle_ticks.odin: its loader runs in Core Animation (ca_marks_finish)
						cy += 32.0
					}
				}
				// Always keep scroll content height strictly synchronized with the rendered chat so you can NEVER
				// get stuck above a response/error banner.
				exact_h := (cy + chat_y0) - chat_vp.y + 24.0
				g_app.chat_scroll.content_h = max(0.0, exact_h)
				if active_live != nil && !g_app.chat_scroll.dragging && !chat_gliding(&g_app.chat_follow) && !search_jump_found() {
					lay := chat_lay(&g_app.chat_h_cache, col_w, chat_sm, false, g_app.reply_inset, chat_table_room(chat_vp))
					if add := chat_open_step(&g_app, active_live, &lay, &th); add > 0 {
						g_app.chat_scroll.content_h += add
						words_keep_shift(&g_app, add)
						for &it in g_app.msg_scroller.items do it.y_doc += add
						if !chat_following(&g_app.chat_follow) {
							g_app.chat_scroll.offset += add
							scroll_anchor_shift(&a.anchor.at, add)
						}
						anim = true
					}
					if chat_open_more(active_live) do anim = true
				}
				if active_live != nil && search_apply_pending_jump(&g_app, active_live.id, chat_vp.h) do anim = true
				exact_max_off := max(0.0, g_app.chat_scroll.content_h - chat_vp.h)
				_ = exact_max_off
				if chat_follow_frame(&g_app, a, active_live != nil ? active_live.id : "", active_live != nil ? len(active_live.messages) : len(row_offline_msgs(a)), &g_app.chat_scroll, chat_vp.h) do anim = true // chat_follow.odin
				if active_live != nil { // chat_find.odin: matches on screen, and scrolling to the current one
					if f_off, f_move, f_again := chat_find_chat_end(&dl, &g_app, active_live, &g_app.words_wi, chat_vp, &g_app.chat_scroll, &th); f_again {
						anim = true
						if f_move do chat_find_scroll_main(&g_app, f_off)
					}
				}
				anim |= cgo_chat_end(&dl, &g_app, chat_vp, cgo_q0, cgo_k0, cgo_k1, &th, mx, my, blocked, dt) // composer_go.odin
				dl.fade = fade_old
				chat_blur_vp := Rect{chat_sheet.x, chat_vp.y, chat_sheet.w, chat_vp.h}
				composer_blur_chat_end(&dl, chat_blur, chat_q0, cy, chat_blur_vp, comp_r, sheet_drawn_rect(sheet, width, height), skin_sheet_radius(&th), sheet.y + sheet.h, stack_top, g_app.size_tier, &th, pane_top = sheet.y, scroll_y = chat_scroll_y, top_blur = chat_top_blur)
				sur_mark_back(&dl) // surprise.odin
				fam_vp := Rect{chat_sheet.x, sheet.y + hdr_h + 1, chat_sheet.w, max(0, stack_top - sheet.y - hdr_h - 1)}
				if active_live != nil {
					anim |= fam_page_draw(&dl, &g_app, active_live, chat_q0, fam_vp, col_x, col_w, &th, mx, my, blocked, dt) // family_zoom.odin
					anim |= fam_zoom_draw(&dl, chat_q0, fam_vp, dt)
				}
				if active_live != nil && !fam_page_on(&g_app) do msg_actions_selection_bar(&dl, &g_app, chat_vp, &th, mx, my, blocked)
				dl.clip = vp_old
				if active_live != nil && chat_find_targets(active_live) do chat_find_bar_draw(&dl, &g_app, chat_vp, &th)
				// Codex-inspired Preview Rail (hover pyramid + gliding preview card) + Jump-to-Latest (`↓`)!
				// A subagent's page has its own scrollbar.
				if active_live == nil || !fam_page_on(&g_app) {
					ms_anim, _ := draw_message_scroller_overlay(&dl, &g_app.msg_scroller, chat_vp, &g_app.chat_scroll, &th, mx, my, blocked, dt, chat_gliding(&g_app.chat_follow))
					anim |= ms_anim
					if !g_app.msg_scroller.overflowing || theme_skin(&th).always_scrollbars {
						anim |= draw_overlay_scrollbar(&dl, chat_vp, &g_app.chat_scroll, mx, my, &th, dt)
					}
				}
			}

			// Classic bottom chrome tray (Aqua pinstripes / Win95 bevel bar) drawn behind any docked waiting line,
			// approval/ask cards, and composer so its divider never slices through text above the composer.
			if !is_home && theme_skin(&th).chrome_material != .Flat && theme_skin(&th).flush_sheet {
				tray_y := min(comp_r.y, comp_stack_top) - 12.0
				tray_r := Rect{chat_sheet.x, tray_y, chat_sheet.w, max(0, sheet.y + sheet.h - tray_y)}
				_ = skin_draw_chrome_backdrop(&dl, tray_r, &th)
				if !skin_is_blades(&th) do draw_rect(&dl, Rect{tray_r.x, tray_r.y, tray_r.w, 1.0}, theme_skin(&th).divider)
				if active_si < 0 && !canvas_on do sur_mark_back(&dl) // surprise.odin: over the tray, or it would hide it
			}

			// Inline Provenance Taint Pending Approval Card docked cleanly above composer!
			if !is_home && active_live != nil {
				anim |= composer_cards_draw(&dl, &g_app, active_live, comp_r, &th, mx, my, blocked, out_ime_rect, dt) // ask_ui.odin
				stack := composer_cards_pad(&g_app, active_live, comp_r.w)
				if active_live.gemini_retrying || len(active_live.last_error) > 0 || active_live.elsewhere {
					notice_below := stack + (active_si < 0 ? fam_line_pad(&g_app, active_live) : 0)
					gemini_banner_draw(&dl, gemini_banner(active_live, comp_r, notice_below, g_app.locale), &th, mx, my, blocked)
				}
				if active_si < 0 {
					sub_p := fam_line_pad(&g_app, active_live)
					fam_line_draw(&dl, &g_app, active_live, comp_r, comp_r.y - stack, &th, mx, my, blocked) // family_line.odin
					if todo_dock_draw(&dl, active_live, comp_r, stack + sub_p, &th, g_app.size_tier, mx, my, blocked) do anim = true // agent_events_ui.odin
				}
			} else {
				composer_cards_gone(&g_app)
			}

			// Polished InputMessage Composer (`maJBA`) with attachments, Voice Mic/TTS, Model Switcher, Queue/Steer & Stop button
			glass_demo_draw_backdrop(&dl, comp_r)
			ph := is_home ? tr(g_app.locale, .Composer_Placeholder) : (comp.busy ? tr(g_app.locale, .Followup_Placeholder) : tr(g_app.locale, .Reply_Placeholder))
			show_suggestion := !is_home && !blocked && !comp.stop && prompt_suggestion_visible(&g_app, active_live)
			if show_suggestion do ph = ""
			if !is_home do if aph, ok := ask_ui_placeholder(&g_app); ok do ph = aph // ask_ui.odin
			else if fph, fok := fam_placeholder(&g_app); fok do ph = fph // family_zoom.odin
			sur_here := !is_home && active_si < 0 && !canvas_on && !cgo_loose() // surprise.odin
			if sur_here do ph = sur_placeholder(ph)
			sur_box_lo(&dl)
			if is_home do sur_home_row(&dl, comp_r, composer_geom(comp_r, g_app.size_tier, 0).box, &th)
			input_r, c_att_r, drawn_mode_r, c_send_r: Rect
			cgo_r, cgo_clip: Rect
			if !is_home && active_si < 0 {
				cgo_anim: bool
				cgo_r, cgo_clip, cgo_anim = cgo_box_frame(&g_app, comp_r, dt) // composer_go.odin
				anim |= cgo_anim
			}
			if !is_home && active_si < 0 && cgo_loose() { // the box is in the chat, or on its way
				_, c_att_r, drawn_mode_r, _ = draw_ff_input_message(
					&dl, comp_r, &g_app.composer_field, ph, model_trigger_label(cur_model, app_active_store_thread(&g_app)), cur_model.logo_id, comp.stop,
					!blocked && !mcpx_elicit_holds_focus(&g_app) && g_app.beh.focused_id == ID_COMPOSER_INPUT,
					behavior_is_open(&g_app.beh, ID_MODE_MENU) && !g_mln.side,
					g_app.send_btn_scale.value,
					&th, g_app.size_tier, mx, my, blocked, out_ime_rect,
					g_app.composer_attachments[:], &g_app.composer_att_hit,
					&g_app.voice, &g_app.composer_voice_hit,
					!is_home && composer_blur_enabled(canvas_live_is_small()), model_chip(cur_model, true), .Row,
				)
				if cgo_away(&g_app) do cgo_dock_draw(&dl, &g_app, comp_r, ph, &th, mx, my, blocked)
				cgo_old := clip_push(&dl, cgo_clip)
				cgo_bg := composer_blur_bg_rgb(&th)
				draw_rect(&dl, cgo_r, Color{cgo_bg[0], cgo_bg[1], cgo_bg[2], 1}, COMPOSER_RADIUS) // solid: it passes over words
				input_r, _, _, c_send_r = draw_ff_input_message(
					&dl, cgo_whole(cgo_r), &g_app.composer_field, cgo_placeholder(&g_app, ph), model_trigger_label(cur_model, app_active_store_thread(&g_app)), cur_model.logo_id, comp.stop && !cgo_away(&g_app),
					!blocked && g_app.beh.focused_id == ID_COMPOSER_INPUT,
					behavior_is_open(&g_app.beh, ID_MODE_MENU) && !g_mln.side,
					g_app.send_btn_scale.value,
					&th, g_app.size_tier, cgo_dragging() ? -1e6 : mx, my, blocked, out_ime_rect,
					g_app.composer_attachments[:], &g_app.composer_att_hit,
					&g_app.voice, &g_app.composer_voice_hit,
					false, {}, .Box,
				)
				dl.clip = cgo_old
			} else {
				input_r, c_att_r, drawn_mode_r, c_send_r = draw_ff_input_message(
					&dl, comp_r, &g_app.composer_field, ph, model_trigger_label(cur_model, app_active_store_thread(&g_app)), cur_model.logo_id, comp.stop && !cgo_has_notes(),
					!blocked && !mcpx_elicit_holds_focus(&g_app) && g_app.beh.focused_id == ID_COMPOSER_INPUT,
					behavior_is_open(&g_app.beh, ID_MODE_MENU) && !g_mln.side,
					g_app.send_btn_scale.value,
					&th, g_app.size_tier, mx, my, blocked, out_ime_rect,
					g_app.composer_attachments[:], &g_app.composer_att_hit,
					&g_app.voice, &g_app.composer_voice_hit,
					!is_home && composer_blur_enabled(canvas_live_is_small()), model_chip(cur_model, true),
				)
			}
			if show_suggestion do prompt_suggestion_draw_over(&dl, input_r, active_live.suggestion, &th)
			tips_composer(&g_app, c_att_r, drawn_mode_r, c_send_r, comp, blocked)
			composer_footer_draw(&dl, &g_app, drawn_mode_r, comp_r, active_live, is_home, cur_model.provider, &th, mx, my, blocked) // composer_footer.odin
			home_send_mark_hi(&dl, is_home && active_si < 0)
			if is_home && active_si < 0 && !canvas_on && !sched_on && !arrive_active() { // surprise.odin
				anim |= sur_home(comp_r, composer_geom(comp_r, g_app.size_tier, 0).box, g_app.composer_field.len, out_ime_rect != nil ? out_ime_rect[0] : 0, {mx, my}, dt)
			}
			if !cgo_loose() { // christmas.odin
				bare := canvas_live_is_small() || !is_home && active_live != nil && comp_r.y - (chat_vp.y + chat_vp.h) > 16
				xm_composer(&dl, composer_geom(comp_r, g_app.size_tier, 0).box, COMPOSER_RADIUS, out_ime_rect != nil ? out_ime_rect[0] : 0, g_app.composer_field.len, xm_whose(&g_app), bare, blocked ? -1 : mx, my, &th, dt)
			}
			if sur_here || g_sur.at_home && g_sur.stay do sur_box_hi(&dl, comp_r, composer_geom(comp_r, g_app.size_tier, 0).box, g_app.composer_field.len)
			if g_sur.at_home do sur_home_front(&dl, g_hs.rec_lo)
			if comp_pane_vis {
				cua_computer_draw_pane(&dl, &th, active_tid, comp_pane_r, hdr_h, toolbar_corner_rect(sheet, width, sb_toggle_r, hdr_cy), mx, my, blocked)
			}
			}
			// Draw single-pane header ON TOP of the chat stream + top progressive blur strip.
			// In a split this is the new-session pane's page: each pane of a split has its own header.
			if active_si < 0 do _ = skin_draw_titlebar_band(&dl, Rect{sheet.x, sheet.y, sheet.w, hdr_h}, &th)
			if !is_home {
				a := &g_app.agents[g_app.active_agent]
				bc_x := toolbar_text_x(sheet.x, sb_toggle_r) // toolbar.odin
				bc_right := ws_btn_r.w > 0 ? ws_btn_r.x - 10.0 : toolbar_right(chat_sheet, width, sb_toggle_r)
				bc_right = privacy_toolbar_draw(&dl, &g_app, bc_right, sheet.y, hdr_h, &th, mx, my, blocked) // privacy_mode.odin
				if !active_no_composer && active_si < 0 {
					bc_right = cua_computer_draw_header_btn(&dl, &th, active_tid, bc_right, sheet.y, hdr_h, mx, my, blocked, comp_pane_vis)
				}
				// Subtle provenance taint pill + Reset trust button in header when thread is tainted by an external event!
				if active_live != nil && active_live.tainted {
					taint_w := draw_thread_taint_pill(&dl, bc_right, sheet.y, hdr_h, active_live.taint_source, &th, mx, my, blocked, &g_app.events_view.taint_hit)
					bc_right -= taint_w
				} else {
					g_app.events_view.taint_hit = {}
				}
				// Linked forge MRs/PRs and tracker issues (only shown when linked; forge_links.odin).
				if active_live != nil && len(active_live.links) > 0 && row_kind(a) == .Chat {
					links_max_w := max(0.0, min(320.0, bc_right - bc_x - 160.0))
					bc_right -= thread_links_header_draw(&dl, active_live.links[:], bc_right, sheet.y, hdr_h, links_max_w, &th, mx, my, blocked)
				} else {
					thread_links_header_reset()
				}
				bc_right = update_note_toolbar_room(&g_app, bc_x, bc_right, hdr_cy, row_kind(a) == .Diff ? 400 : 160) // update_ready.odin
				if row_kind(a) == .Diff do bc_right = diff_view_draw_header(&dl, &th, bc_right, sheet.y, hdr_h, mx, my, blocked) - 8.0
				// The project leads the trail only when the sidebar, which names it, is hidden.
				fam_q0 := dl.count
				anim |= toolbar_pane_header(&dl, &g_app, BC_MAIN_SLOT, g_app.active_agent, bc_x, bc_right, sheet.y, hdr_h, true, !g_app.sidebar_open, &th, mx, my, blocked, dt) // toolbar.odin
				if fam_page_on(&g_app) { // family_zoom.odin
					fam_zoom_title(&dl, fam_q0, fam_page_header(&dl, &g_app, active_live, fam_q0, bc_x + TOOLBAR_MARK_W, bc_right, sheet.y, hdr_h, &th, mx, my, blocked), &th)
				} else if bn := g_bc.slots[BC_MAIN_SLOT].lay.n; bn > 0 {
					fam_zoom_title(&dl, fam_q0, g_bc.slots[BC_MAIN_SLOT].lay.crumbs[bn - 1].r, &th)
				}

				// The branch, readable, opens the workspace popover (ws_popover.odin)
				ws_open := behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER)
				ws_hov := !blocked && rect_contains(ws_btn_r, mx, my)
				if ws_btn_on do toolbar_draw_branch(&dl, &g_app, ws_btn_r, ws_hov, ws_open, ws_art_count, &th)
			} else if active_si < 0 {
				if theme_skin(&th).etched_chrome_text {
					title_s := "Diri"
					centered := theme_skin(&th).centered_titles
					title_pt: f32 = centered ? 15.5 : 13.0
					title_st: Font_Style = centered ? .Bold : .Regular
					tw := measure_text(title_s, title_pt, title_st)
					tx := sheet.x + (sheet.w - tw) * 0.5
					skin_draw_etched_text(&dl, title_s, tx, Rect{tx, sheet.y, tw + 4, hdr_h}, tw + 4, title_pt, skin_title_fg(&th, th.text), title_st, &th)
				}
				_ = privacy_toolbar_draw(&dl, &g_app, toolbar_right(sheet, width, sb_toggle_r), sheet.y, hdr_h, &th, mx, my, blocked) // privacy_mode.odin
			}
		}
	}

	mx, my = sheet_mx, sheet_my
	g_tip.mx, g_tip.my = tip_mx, tip_my
	if sheet_input_hidden do g_caret_hidden = false
	spaces_pane_draw(&dl, pane_q0, sheet_inside(sheet, width, height), &th, canvas_on) // spaces_pane.odin

	if canvas_on {
		canvas_place_live(&dl, live_q0, &g_app)
		if canvas_live_is_small() {
			vis_browser_slots = {-1, -1, -1, -1} // a page's native view can't shrink with its tile
			vis_browser_n = 0
		}
		canvas_draw_over(&dl, &g_app, &th, blocked)
		skin_draw_frame_right(&dl, width, height, &th) // skin_blades.odin
		anim |= canvas_still_moving() // canvas_menu.odin: a tile that left during this frame's layout fades from the next
	}

	// The sidebar toggle stays pinned in the window's corner row over the sidebar or sheet (and over Canvas).
	{
		sb_t_tok := glass_sidebar_enabled() && !blocked ? glass_overlay_begin(&dl, 0) : Glass_Token{}
		t_hov := !blocked && !g_app.resizing_sidebar && !sb_drag_active(&g_app.sb_drag) && rect_contains(sb_toggle_r, mx, my)
		sb_btn_r := rect_inset(sb_toggle_r, 2.0)
		is_classic := theme_skin(&th).chrome_material == .Classic_Bevel
		if is_classic do sb_btn_r = skin_classic_titlebar_btn_rect(sb_toggle_r)
		if !skin_draw_button(&dl, sb_btn_r, 6.0, &th, .Toolbar_Icon, t_hov, false, -1.0) {
			if t_hov do draw_rect(&dl, sb_toggle_r, th.hover_fill, 7.0)
		}
		if is_classic {
			// Match exact 12pt icon weight & pixel center of the adjacent Win95 titlebar buttons
			draw_ui_icon(&dl, g_app.sidebar_side == .Right ? .Layout_Right : .Layout_Left, sb_btn_r.x + sb_btn_r.w * 0.5, sb_btn_r.y + sb_btn_r.h * 0.5, 12.0, rgba_hex(0x000000))
		} else {
			draw_sidebar_icon(&dl, sb_toggle_r.x + 14, sb_toggle_r.y + 14, skin_titlebar_fg(&th, t_hov ? th.text : th.text_muted), g_app.sidebar_side == .Right)
		}
		glass_overlay_end(&dl, sb_t_tok)
	}

	perf_lap(.Sheet)
	if !canvas_on do anim |= sched_page_draw(&dl, &g_app, sheet, sheet.y + hdr_h, &th, mx, my, blocked, dt, out_ime_rect) // sched_page.odin
	update_note_toolbar_draw(&dl, &g_app, &th, mx, my, blocked) // update_ready.odin: sidebar hidden
	anim |= sling_draw(&dl, &th, dt) // slingshot.odin: the send button pulled off its place
	anim |= home_send_draw(&dl, &th, dt) // home_send.odin: the prompt carried into its conversation
	anim |= sur_draw(&dl, &th, active_tid, width, height, sheet_drawn_rect(sheet, width, height), g_sur.stay ? Rect{y = sheet.y + hdr_h + 1} : chat_vp, dt) // surprise.odin: or it goes another way
	xm_air(&dl, &th, dt) // christmas.odin: the snow it takes along

	// The composer's popups, over everything else in the sheet (layers.odin).
	if layers_composer_on(&g_app) {
		old := clip_push(&dl, sheet)
		if side_chat_showing() {
			sc_mx, sc_my := layer_paint(&g_app, .Side_Chat, raw_mx, raw_my)
			anim |= side_chat_draw(&dl, &g_app, active_tid, &th, sc_mx, sc_my, dt, out_ime_rect) // side_chat.odin
		}
		comp_pop_anchor := cgo_box_r(comp_r)
		for l in Layer.Clip_Peek ..= Layer.Perm_Menu {
			if l != .Perm_Menu && l != .Family && layer_blocked(&g_app, l) do continue
			l_mx, l_my := layer_paint(&g_app, l, raw_mx, raw_my)
			#partial switch l {
			case .Clip_Peek:
				peek_top := cgo_away(&g_app) ? comp_pop_anchor.y : min(comp_r.y, active_si >= 0 && !is_home ? chat_vp.y + chat_vp.h + COMPOSER_FLOAT_GAP_SPLIT : comp_stack_top)
				tab_free := g_clip_peek.phase != .None && clip_peek_tab_free(&g_app, !comp.stop && prompt_suggestion_visible(&g_app, active_live))
				anim |= clip_peek_draw(&dl, &g_app, comp_pop_anchor, peek_top, tab_free, &th, l_mx, l_my, dt) // clip_peek.odin
			case .Mention:
				if g_app.mention_popup.open {
					_, m_anim := draw_mention_autocomplete_popup(&dl, &g_app.mention_popup, comp_pop_anchor, &th, l_mx, l_my, dt, false)
					anim |= m_anim
				}
			case .Stash:
				if g_stash.open || g_stash.open_sp.value > 0.02 do anim |= prompt_stash_draw_popover(&dl, &g_app, comp_pop_anchor, &th, l_mx, l_my, dt)
			case .Context:
				if g_ctx_pop.open || g_ctx_pop.sp.value > 0 do anim |= ctx_pop_draw(&dl, &g_app, is_home ? nil : active_live, comp_pop_anchor, &th, l_mx, l_my, dt) // context_popover.odin
			case .Secret_Popover:
				if composer_secrets_popover_open() || g_secret_chips.open_sp.value > 0.02 do anim |= composer_secrets_draw_popover(&dl, &g_app, comp_pop_anchor, &th, l_mx, l_my, dt, out_ime_rect)
			case .Family:
				if !is_home && active_si < 0 do anim |= fam_lines_draw(&dl, &g_app, active_live, sheet_drawn_rect(sheet, width, height), Rect{sheet.x, sheet.y + hdr_h + 1, sheet.w, comp_r.y - sheet.y - hdr_h - 1}, comp_r, &th, l_mx, l_my, dt) // family_line.odin
			case .Perm_Menu:
				anim |= perm_ui_draw_menu(&dl, &g_app, active_live, cur_model.provider, sheet, sheet_drawn_rect(sheet, width, height), &th, l_mx, l_my, dt) // approvals_ui.odin
			}
		}
		dl.clip = old
		g_tip.mx, g_tip.my = mx, my
		anim |= layers_popups_moved(&g_app) // a web page under one is hidden from the next frame on
	} else {
		g_perm_ui.menu_open = false
		g_fam.open = false
		prompt_stash_close()
		composer_secrets_close_popover()
		ctx_pop_close()
	}
	au_mx, au_my := layer_paint(&g_app, .Player, raw_mx, raw_my)
	anim |= audio_frame_end(&dl, &g_app, is_home ? sheet : active_no_composer ? term_vp : chat_vp, sheet, &th, au_mx, au_my, dt) // audio_player.odin
	g_tip.mx, g_tip.my = mx, my
	anim |= drop_frame(&dl, &g_app, &th, sheet, hdr_h, comp_r, active_si, dt) // drop_overlay.odin

	cur_box := cgo_away(&g_app) ? cgo_box_r(comp_r) : comp_g.box
	// Subtle vertical resize grip pill on hover/drag of sidebar seam
	if g_app.resizing_sidebar || seam_hov {
		seam_x := g_app.sidebar_side == .Left ? sheet.x - 1.0 : sheet.x + sheet.w
		if !skin_draw_sidebar_seam_grip(&dl, seam_x, height, g_app.resizing_sidebar, &th) {
			gx := g_app.sidebar_side == .Left ? sheet.x - 5.0 : sheet.x + sheet.w + 2.0 // beside the sheet: a web page covers all of it
			gy := (height - 44.0) * 0.5
			gcol := g_app.resizing_sidebar ? th.text_muted : th.border_strong
			draw_rect(&dl, Rect{gx, gy, 3.0, 44.0}, gcol, 1.5)
		}
	}

	// ── 3. Floating Peek-on-Hover Sidebar Card (when closed & hovering edge!) ─
	if !g_app.sidebar_open && g_app.peek_sp.value > 0.01 {
		pk_mx, pk_my := layer_paint(&g_app, .Sidebar_Peek, raw_mx, raw_my)
		pk_glass := glass_enabled() && !glass_workspace_covered()
		pk_tok: Glass_Token
		if pk_glass {
			pk_tok = glass_surface_begin(&dl, GLASS_ID_PEEK_SIDEBAR, peek_r, 14.0, alpha = clamp(g_app.peek_sp.value, 0.0, 1.0))
		} else {
			draw_surface(&dl, peek_r, 3, 14.0, &th, 2)
		}
		old := clip_push(&dl, peek_r)
		skin_draw_sidebar_ground(&dl, rect_inset(peek_r, 1.0), &th)
		pk_fa, pk_aa := draw_sidebar_contents(&dl, &peek_sg, &g_app, &th, sm, pk_mx, pk_my, sb_blocked, dt)
		anim |= pk_fa
		ambient_anim |= pk_aa
		dl.clip = old
		if pk_glass do glass_surface_end(&dl, pk_tok)
	}

	// ── 4. Floating Tooltip, Split Hover Popover & Detached Mini Tab Preview ─
	anim |= row_card_frame(&dl, &g_app, active_sg, &th, sb_mx, sb_my, sb_blocked, width, height, dt) // row_card.odin

	// Read after the sheet is drawn: the pointer's shape is for what this frame shows under it, also when
	// that came there by scrolling. Menus and dialogs drawn after this may set their own.
	// Cursor feedback (links/copy -> Pointer, selectable chat text & terminal -> IBeam!)
	chat_link_hov := !blocked && note_hit_at(&g_app, mx, my).n > 0
	chat_text_hov := false
	if !blocked && !is_home && !active_is_term && rect_contains(chat_vp, mx, my) {
		for ci in 0 ..< g_app.words_wi.copy_count {
			if rect_contains(g_app.words_wi.copies[ci].r, mx, my) { chat_link_hov = true; break }
		}
		if user_fold_hovered(mx, my) do chat_link_hov = true // user_fold.odin
		for wh in g_app.words_wi.wraps[:g_app.words_wi.wrap_count] do if rect_contains(wh.r, mx, my) do chat_link_hov = true
		if !chat_link_hov && visual_is_hovered(mx, my) {
			chat_link_hov = true
		}
		if !chat_link_hov {
			for li in 0 ..< g_app.words_wi.link_count {
				if rect_contains(g_app.words_wi.links[li].r, mx, my) { chat_link_hov = true; break }
			}
		}
		if !chat_link_hov {
			for ri in 0 ..< g_app.words_wi.run_count {
				if !g_app.words_wi.runs[ri].hidden && rect_contains(g_app.words_wi.runs[ri].r, mx, my) { chat_text_hov = true; break }
			}
		}
	}
	term_hov := false
	term_link_hov := false
	if !blocked && !is_home {
		if active_si >= 0 {
			sp := &g_app.splits[active_si]
			for pi in 0 ..< sp.pane_count {
				ai := sp.panes[pi]
				if ai >= 0 && ai < g_app.agent_count && row_kind(&g_app.agents[ai]) == .Terminal {
					pr := g_app.split_vis.pane_rects[pi]
					p_term_vp := skin_page_rect(Rect{pr.x, pr.y + hdr_h + 1, pr.w, max(0, pr.h - hdr_h - 1)})
					if rect_contains(p_term_vp, mx, my) {
						term_hov = true
						if ts := app_term_for_agent(&g_app, ai); ts != nil {
							p_grid := dup_resume_grid_rect(&g_app, ai, p_term_vp)
							if _, _, _, ok := term_hover_link_at_pos(ts, p_grid, mx, my); ok {
								term_link_hov = true
							}
						}
						break
					}
				}
			}
		} else if active_is_term && rect_contains(term_vp, mx, my) {
			term_hov = true
			if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil {
				t_grid := dup_resume_grid_rect(&g_app, g_app.active_agent, term_vp)
				if _, _, _, ok := term_hover_link_at_pos(ts, t_grid, mx, my); ok {
					term_link_hov = true
				}
			}
		}
	}

	msg_rail_hov := !blocked && !is_home && !active_is_term && active_si < 0 && !fam_page_on(&g_app) &&
		((g_app.msg_scroller.overflowing && (g_app.msg_scroller.scrubbing || rect_contains(g_app.msg_scroller.rail_rect, mx, my))) ||
		 (g_app.msg_scroller.jump_vis_sp.value > 0.25 && rect_contains(g_app.msg_scroller.jump_btn_r, mx, my)))

	term_sel_dragging := false
	if !is_home && active_is_term {
		if ts := app_term_for_agent(&g_app, g_app.active_agent); ts != nil && ts.selection.dragging {
			term_sel_dragging = true
		}
	}

	cursor := Cursor_Kind.Arrow
	if sling_pulling() {
		cursor = .Pointer
	} else if g_app.resizing_sidebar || seam_hov || g_app.split_vis.resizing_div >= 0 || split_seam_hov >= 0 {
		cursor = split_resize_cursor(&g_app.split_vis, g_app.resizing_sidebar || seam_hov, split_seam_hov)
	} else if sc_cur, on_side := side_chat_cursor(raw_mx, raw_my); on_side && layer_at(&g_app, raw_mx, raw_my) == .Side_Chat {
		cursor = sc_cur
	} else if g_app.sbg.up.press || (!sb_blocked && sb_visible && !sb_drag_active(&g_app.sb_drag) && sbu_grip_hit(active_sg, sb_mx, sb_my)) {
		cursor = .NS_Resize // sidebar_gather.odin
	} else if layer_at(&g_app, raw_mx, raw_my) == .Clip_Peek {
		cursor = .Pointer
	} else if rename_cursor_at(raw_mx, raw_my) || spaces_edit_cursor_at(raw_mx, raw_my) || (!blocked && chat_find_cursor_at(mx, my)) || (!blocked && diff_view_ibeam_at(&g_app, mx, my)) {
		cursor = .IBeam
	} else if msg_rail_hov {
		cursor = .Pointer
	} else if !blocked && diff_view_pointer_at(&g_app, mx, my) {
		cursor = .Pointer
	} else if !blocked && sched_on && rect_contains(sheet, mx, my) && !rect_contains(sb_toggle_r, mx, my) {
		cursor = sched_page_cursor(&g_app, mx, my)
	} else if !blocked && (privacy_toolbar_hover(mx, my) || thread_links_header_hover_pointer(mx, my) || composer_secrets_hover_pointer(mx, my) || (!active_no_composer && composer_quotes_button_hovered(mx, my))) {
		cursor = .Pointer
	} else if !blocked && plugin_tab_cursor(&g_app, mx, my) != .Arrow {
		cursor = plugin_tab_cursor(&g_app, mx, my)
	} else if !blocked && bc_pointer_at(&g_app, active_si, is_home, mx, my) {
		cursor = .Pointer
	} else if g_app.words_sel.dragging || term_sel_dragging || chat_text_hov || (term_hov && !term_link_hov) {
		cursor = .IBeam
	} else if !overlay_covered && behavior_is_open(&g_app.beh, ID_CMD_MENU) && rect_contains(cmd_input_r, raw_mx, raw_my) {
		cursor = .IBeam
	} else if !overlay_covered && behavior_is_open(&g_app.beh, ID_TERM_FONT_MENU) && rect_contains(tfp_field_rect(), raw_mx, raw_my) {
		cursor = .IBeam
	} else if !overlay_covered && ckm.search && behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU) && rect_contains(ckm_field_rect(checkout_popup_r, &ckm), raw_mx, raw_my) {
		cursor = .IBeam
	} else if !blocked && !active_no_composer && (rect_contains(Rect{cur_box.x + composer_text_inset_l(comp_g.btn_h), cur_box.y + COMPOSER_PAD, max(0, cur_box.w - composer_text_inset_l(comp_g.btn_h) - composer_text_inset_r(comp_g.btn_h)), max(0, cur_box.h - COMPOSER_PAD * 2)}, mx, my)) {
		cursor = .IBeam
	} else if !blocked && active_is_note && rect_contains(term_vp, mx, my) && g_app.note_cursor != .Arrow {
		cursor = g_app.note_cursor
	} else if !blocked && (chat_link_hov || term_link_hov || sb_hit || rect_contains(sb_toggle_r, mx, my) || sidebar_nav_hovered_enabled(&g_app, sb_nav_r, mx, my, blocked) || (!is_home && ws_btn_on && rect_contains(ws_btn_r, mx, my)) || split_title_button_at(&g_app, active_si, sheet, hdr_h, mx, my) || (!active_no_composer && ((model_notice.change.w > 0 && rect_contains(model_notice.change, mx, my)) || rect_contains(mode_btn_r, mx, my) || rect_contains(send_btn_r, mx, my) || (g_sched_ui.chip_r.w > 0 && rect_contains(g_sched_ui.chip_r, mx, my)) || (!dict_active(&g_cvoice.dict) && rect_contains(attach_btn_r, mx, my)) || (g_app.composer_voice_hit.mic_r.w > 0 && rect_contains(g_app.composer_voice_hit.mic_r, mx, my)) || (g_app.composer_voice_hit.cancel_r.w > 0 && rect_contains(g_app.composer_voice_hit.cancel_r, mx, my)) || (g_app.composer_voice_hit.done_r.w > 0 && rect_contains(g_app.composer_voice_hit.done_r, mx, my)) || (g_app.composer_voice_hit.settings_r.w > 0 && rect_contains(g_app.composer_voice_hit.settings_r, mx, my)) || rect_contains(g_app.composer_followup_hit.steer_r, mx, my) || rect_contains(g_app.composer_followup_hit.x_r, mx, my))) || (sb_visible && (rect_contains(active_sg.settings_r, sb_mx, sb_my) || rect_contains(active_sg.usage_r, sb_mx, sb_my) || rect_contains(active_sg.mem_r, sb_mx, sb_my)))) {
		cursor = .Pointer
	} else if !sb_blocked && sb_visible && !sb_drag_active(&g_app.sb_drag) && rect_contains(active_sg.fixed_r, sb_mx, sb_my) {
		if sb_hit do cursor = .Pointer
	} else if !sb_blocked && sb_visible && !sb_drag_active(&g_app.sb_drag) && rect_contains(active_sg.list_vp_r, sb_mx, sb_my) {
		for grp in 0 ..< active_sg.group_count {
			if rect_contains(active_sg.group_hdr_r[grp], sb_mx, sb_my) || rect_contains(active_sg.group_plus_r[grp], sb_mx, sb_my) {
				cursor = .Pointer
				break
			}
			if rect_contains(active_sg.sbg.quiet_r[grp], sb_mx, sb_my) || rect_contains(active_sg.sbg.more_r[grp], sb_mx, sb_my) do cursor = .Pointer
		}
		g := &active_sg.sbg
		if rect_contains(g.quiet_more_r, sb_mx, sb_my) || rect_contains(g.closed_more_r, sb_mx, sb_my) || sbg_closed_hit(active_sg, sb_mx, sb_my) do cursor = .Pointer
	} else if !sb_blocked && sb_visible && sbg_closed_hit(active_sg, sb_mx, sb_my) {
		cursor = .Pointer
	} else if !blocked && is_home {
		if (g_app.new_chat_group >= -2 && rect_contains(lg.project_pill_r, mx, my)) || rect_contains(lg.machine_pill_r, mx, my) || (lg.has_checkout && rect_contains(lg.checkout_pill_r, mx, my)) {
			cursor = .Pointer
		} else {
			for i in 0 ..< lg.row1_count {
				if rect_contains(lg.row1[i].r, mx, my) {
					cursor = .Pointer
					break
				}
			}
			if cursor == .Arrow {
				for i in 0 ..< lg.row2_count {
					if rect_contains(lg.row2[i].r, mx, my) {
						cursor = .Pointer
						break
					}
				}
			}
		}
	}
	if !blocked && cursor == .Arrow && zoom_hovering_thumb(mx, my) do cursor = .Pointer // attachment_zoom.odin
	if !blocked && cursor == .Arrow && audio_hovering(mx, my) do cursor = .Pointer // audio_player.odin
	if !blocked && cursor == .Arrow && update_note_back_hover(mx, my) do cursor = .Pointer // update_ready.odin: "Updated" opens What's New
	if !blocked && cursor == .Arrow && feature_tips_hover_pointer(mx, my) do cursor = .Pointer // feature_tips.odin
	if !blocked && cursor == .Arrow && first_line_hover_pointer(mx, my) do cursor = .Pointer // welcome_arrive.odin
	if !blocked && cursor == .Arrow && turn_pages_hover_pointer(mx, my) do cursor = .Pointer // turn_pages.odin: "Show more"
	if !blocked && cursor == .Arrow && setup_card_hover_pointer(mx, my) do cursor = .Pointer // setup_card.odin
	if !blocked && active_is_browser && rect_contains(term_vp, mx, my) {
		if bt := app_browser_for_agent(&g_app, g_app.active_agent); bt != nil {
			if bc := browser_toolbar_cursor(g_app.browser_tb_geom, bt, mx, my); bc != .Arrow {
				cursor = bc
			}
			if ac := annot_cursor(bt, mx, my); ac != .Arrow do cursor = ac // browser_annotate.odin
		}
	}
	if !blocked && active_is_phone && rect_contains(term_vp, mx, my) {
		if pp := app_phone_for_agent(&g_app, g_app.active_agent); pp != nil {
			if pc := phone_pane_cursor(pp, mx, my); pc != .Arrow {
				cursor = pc
			}
		}
	}
	if wk, on := whats_new_cursor(&g_app, raw_mx, raw_my); on do cursor = wk // whats_new.odin
	if ck, on := canvas_cursor(mx, my); on && !blocked do cursor = ck // canvas.odin
	if note_pick_is_open() && layer_at(&g_app, raw_mx, raw_my) == .Note_Chat do cursor = note_chat_cursor(raw_mx, raw_my)
	g_cursor_now = cursor
	diri_os_set_cursor(i32(cursor))

	mx, my = raw_mx, raw_my
	for d in ([2]^Sidebar_Drag_State{&g_app.sb_settle, &g_app.sb_drag}) do if sb_drag_floating(d) && sb_drag_as_card(&g_app, d) {
		anim |= split_draw_card(&dl, &g_app, d, &th, sm, mx, my) // split_hold.odin
	}
	sbsel_draw_drag_badge(&dl, &g_app, mx, my, &th) // sidebar_select.odin: count of a multi-row drag
	skin_draw_window_body_frame(&dl, width, height, hdr_h, &th) // skin.odin: 7.css .window-body double glass bezel
	skin_draw_caption_bar(&dl, &g_app, width, &th, raw_mx, raw_my, blocked) // skin.odin: Row 1 classic OS window titlebar
	skin_draw_traffic_lights(&dl, &th, raw_mx, raw_my) // skin.odin: classic OS window orbs / Aero caption capsule

	// ── 5. Active Overlay Stack (CommandMenu, 2-Pane Settings, Nested Selects) ─
	ov_mx, ov_my := layer_paint(&g_app, .Overlays, raw_mx, raw_my)
	for oi in 0 ..< g_app.beh.overlay_count {
		ov := g_app.beh.overlays[oi]
		top_in_stack := (oi == g_app.beh.overlay_count - 1)
		is_top := !overlay_covered && top_in_stack
		sc := top_in_stack ? g_app.overlay_scale.value : f32(1.0)
		mx, my := is_top ? ov_mx : LAYER_AWAY, is_top ? ov_my : LAYER_AWAY // only the topmost menu hovers
		g_tip.mx, g_tip.my = mx, my

		switch ov.id {
		case ID_MODE_MENU:
			mln_trigger, mln_sheet, mln_drawn, mln_veil := model_line_place(mode_btn_r, sheet, width, height)
			anim |= model_line_draw(&dl, mln_trigger, mln_sheet, mln_drawn, mx, my, &th, dt, true, out_ime_rect, mln_veil) // its own entrance, not overlay_scale

		case ID_CMD_MENU:
			draw_rect(&dl, Rect{0, 0, width, height}, th.backdrop)
			cr := rect_scale_center(cmd_r, sc)
			cmd_glass := glass_enabled()
			cmd_tok: Glass_Token
			if cmd_glass {
				cmd_tok = glass_surface_begin(&dl, GLASS_ID_CMD_PALETTE, cr, 16.0, interactive = true)
			} else {
				draw_surface(&dl, cr, 5, 16.0, &th, 3)
			}
			old := clip_push(&dl, cr)
			if skin_has_dialog_header(&th) {
				// Exact 50pt frosted Aero header + crisp white body + recessed Search well
				skin_draw_dialog_white_body(&dl, cr, Rect{cr.x, cr.y + 50.0, cr.w, max(0, cr.h - 50.0)}, &th)
				skin_draw_dialog_header(&dl, cr, 50.0, &th)
				_ = skin_draw_search_pill(&dl, Rect{cmd_r.x + 12, cmd_r.y + 12, max(80, cmd_r.w - 64), 26}, &th, g_app.beh.focused_id == ID_CMD_INPUT)
			}

			draw_search_icon(&dl, cmd_r.x + 22, cmd_r.y + 25, skin_search_icon_color(&th))
			folder_palette_draw_chip(&g_app, &dl, cmd_r, &th)
			remote_palette_draw_chip(&g_app, &dl, cmd_r, &th)
			draw_ff_text_input(&dl, cmd_input_r, &g_app.cmd_field, remote_palette_placeholder(&g_app), g_app.beh.focused_id == ID_CMD_INPUT, &th, out_ime_rect, 0, true)
			esc_r := Rect{cmd_r.x + cmd_r.w - 46, cmd_r.y + 12, 34, 26}
			if !skin_draw_button(&dl, esc_r, esc_r.h * 0.5, &th, .Secondary, false, false, -1.0) {
				draw_rect(&dl, esc_r, th.hover_fill, 11.0, th.border, 1.0)
			}
			draw_text_center(&dl, "Esc", esc_r, 10.5, theme_skin(&th).button_style != .Flat ? th.text : th.text_muted, .Regular)
			tip(esc_r, tr(g_app.locale, .Tip_Close), "Esc", 0, !is_top)
			if !skin_has_dialog_header(&th) {
				draw_rect(&dl, Rect{cmd_r.x, cmd_r.y + 50, cmd_r.w, 1}, th.border)
			}

			if cmd_count == 0 {
				er := Rect{cmd_r.x + 16, cmd_r.y + 58, cmd_r.w - 32, 30}
				skin_draw_palette_empty(&dl, remote_palette_empty_text(&g_app), cmd_r, er, &th)
			} else {
				list_old := clip_push(&dl, cmd_list_rect(cmd_r))
				cmd_fade := skin_palette_fade_push(&dl, cmd_list_rect(cmd_r), g_cmd_layout.scroll, g_cmd_layout.content_h + 4, &th)
				defer dl.fade = cmd_fade
				draw_cmd_section_headers(&dl, cmd_r, &th, g_app.locale)
				if !skin_selection_inverts(&th) do draw_fluid_hover(&dl, &g_app.cmd_hover, th.active_fill, 16.0)
				for row_i in 0 ..< cmd_count {
					e := cmd_entries[row_i]
					ir := cmd_row_rect(cmd_r, row_i)
					if vis := cmd_list_rect(cmd_r); ir.y + ir.h < vis.y || ir.y > vis.y + vis.h do continue
					sel := (ov.roving_index == i32(row_i))
					row_th := skin_palette_row(&dl, ir, 8.0, sel, &th)
					icx, icy := ir.x + 16, ir.y + 16
					icol := sel ? row_th.text : row_th.text_muted
					switch e.kind {
					case .Open_Message, .Resume_Session:
						draw_search_cmd_row(&dl, e, ir, sel, row_th)
						continue
					case .Folder_Path:
						draw_folder_cmd_row(&dl, e, ir, sel, row_th)
						continue
					case .Agent_Item:
						agents_page_draw_row(&dl, &g_app, e, ir, sel, row_th)
						continue
					case .Host_Item:
						remote_palette_draw_row(&dl, &g_app, e, ir, sel, row_th)
						continue
					case .Select_Agent:
						ag := &g_app.agents[e.agent_idx]
						if ag_st := resolve_agent_status(ag); ag_st != .Idle {
							ambient_anim |= draw_status_indicator(&dl, ag_st, icx, icy, row_th, g_app.elapsed_sec, sel)
						} else if row_kind(ag) == .Terminal {
							tui_agent_icon_draw(&dl, row_term_agent(ag), icx, icy, icol, row_th, sel)
						} else if row_kind(ag) == .Plugin {
							draw_ui_icon(&dl, plugin_ui_icon(row_plugin_id(ag)), icx, icy, 13.0, icol)
						}
					case .Open_Closed_Note: // a note row: no icon, like an open note's row
					case .New_Terminal, .New_Terminal_Split:
						draw_terminal_icon(&dl, icx, icy, icol, 13.0)
					case .Launch_Tui:
						tui_agent_icon_draw(&dl, e.tui_agent, icx, icy, icol, row_th, sel)
					case .Open_Folder:
						draw_ui_icon(&dl, .Folder, icx, icy, 13.0, icol)
					case .Connect_Host:
						draw_ui_icon(&dl, .Server, icx, icy, 13.0, icol)
					case .Cloud_Here:
						draw_ui_icon(&dl, .Cloud, icx, icy, 13.0, icol)
					case .Toggle_Privacy_Mode:
						draw_ui_icon(&dl, .Eye_Off, icx, icy, 13.0, icol)
					case .Space:
						spaces_cmd_icon(&dl, e, icx, icy, icol, row_th)
					case .Start_Screensaver:
						draw_ui_icon(&dl, .Moon_01, icx, icy, 13.0, icol)
					case .Plugin:
						draw_ui_icon(&dl, plugin_cmd_icon(e), icx, icy, 13.0, icol)
					case .Open_Help:
						draw_ui_icon(&dl, .Book_Open, icx, icy, 13.0, icol)
					case .New_Chat, .New_Browser, .New_Phone, .New_Note, .Toggle_Theme, .Flip_Sidebar, .Open_Settings, .Open_Onboarding, .Import_Diri1,
					     .Toggle_Full_Width, .Toggle_Auto_Speak, .Toggle_Chat_Speak, .Schedule, .Restart_Update, .Whats_New, .Check_Updates,
					     .Rename_Session, .Add_Agent, .Move_Session, .Show_Canvas, .Canvas_Action, .Stash_Draft, .Restore_Stash:
						draw_plus_icon(&dl, icx, icy, icol, 3.8)
					}
					sc_w := len(e.shortcut) > 0 ? (measure_text(e.shortcut, 11.0, .Regular) + 16) : 0
					draw_text_ellipsized(&dl, e.label, ir.x + 32, ir, max(0, ir.w - 44 - sc_w), 13.0, sel ? row_th.text : row_th.text_secondary, .Regular)
					if len(e.shortcut) > 0 {
						draw_text_right(&dl, e.shortcut, ir, 12, 11.0, row_th.text_muted, .Regular)
					}
				}
				dl.clip = list_old
			}
			dl.clip = old
			if cmd_glass do glass_surface_end(&dl, cmd_tok)

		case ID_RECORDING_MODAL:
			anim |= cua_rec_modal_draw(&dl, width, height, sc, &th, mx, my, is_top)

		case ID_CUA_ONBOARDING_MODAL:
			anim |= cua_onboarding_draw(&g_app, &dl, width, height, sc, &th, mx, my, is_top, dt)

		case ID_SETTINGS_DIALOG:
			draw_rect(&dl, Rect{0, 0, width, height}, th.backdrop)
			dr := rect_scale_center(set_g.dlg_r, sc)
			draw_surface(&dl, dr, 5, 16.0, &th, 3)
			old := clip_push(&dl, dr)

			// Left Navigation Sidebar Rail inside Settings (exact Fluid Functionalism 2-pane!)
			has_hdr := skin_has_dialog_header(&th)
			hdr_bar_h, hdr_dy := skin_dialog_header(theme_skin(&th))
			rail_div_y := set_g.rail_r.y + hdr_bar_h
			rail_div_h := max(0, set_g.rail_r.h - hdr_bar_h - skin_dialog_frame(theme_skin(&th)))
			if has_hdr {
				// The header bar, with the rail under it
				skin_draw_dialog_rail(&dl, dr, Rect{set_g.rail_r.x, rail_div_y, set_g.rail_r.w, rail_div_h}, &th)
				skin_draw_dialog_header(&dl, dr, hdr_bar_h, &th)
			}
			draw_rect(&dl, Rect{set_g.rail_r.x + set_g.rail_r.w, rail_div_y, 1, rail_div_h}, theme_skin(&th).chrome_material != .Flat ? theme_skin(&th).divider : th.border)
			skin_draw_dialog_title(&dl, tr(g_app.locale, .Settings_Title), set_g.rail_r.x + 20, Rect{set_g.rail_r.x + 20, set_g.rail_r.y + 18 + hdr_dy, set_g.rail_r.w - 32, 24}, set_g.rail_r.w - 32, 15.0, &th)

			draw_fluid_hover(&dl, &g_app.settings_nav_hover, th.hover_fill, theme_skin(&th).row_radius >= 0 ? theme_skin(&th).row_radius : 16.0, list_margin = 12.0)
			for nr, tab in set_g.nav_rects {
				if nr.w == 0 do continue
				sel := tab == g_app.settings_tab
				if sel {
					if !skin_draw_selection_row(&dl, skin_list_row_rect(&th, nr, 12.0), nr.h * 0.5, &th) do draw_rect(&dl, nr, th.active_fill, nr.h * 0.5)
				}
				nav_ic := sel ? skin_selection_fg(&th, true, th.text) : th.text_muted
				nav_tx := sel ? skin_selection_fg(&th, true, th.text) : th.text_secondary
				settings_tab_icon(&dl, tab, nr.x + 15.0, nr.y + nr.h * 0.5, nav_ic) // settings_tabs.odin
				draw_text_ellipsized(&dl, settings_tab_title(g_app.locale, tab), nr.x + 30, nr, max(0, nr.w - 40), 13.0, nav_tx, .Regular)
			}

			// Right Content Pane
			c_hov := is_top && rect_contains(set_g.close_r, mx, my)
			if !skin_draw_dialog_close(&dl, dr, set_g.close_r, c_hov, &th) {
				if !skin_draw_button(&dl, set_g.close_r, 13.0, &th, .Secondary, c_hov, false, -1.0) {
					if c_hov do draw_rect(&dl, set_g.close_r, th.hover_fill, 13.0)
				}
				draw_close_icon(&dl, set_g.close_r.x + 13, set_g.close_r.y + 13, (c_hov || theme_skin(&th).button_style != .Flat) ? th.text : th.text_muted)
			}
			tip_hov(c_hov, set_g.close_r, tr(g_app.locale, .Tip_Settings_Close), "Esc")

			px := set_g.pane_r.x + 28
			pw := max(100.0, set_g.pane_r.w - 56)
			settings_title_draw(&dl, settings_tab_title(g_app.locale, g_app.settings_tab), px, set_g.pane_r.y + skin_settings_title_y(theme_skin(&th)), pw - 36, &th, mx, my, is_top) // settings_simple.odin
			if sub := settings_tab_subtitle(g_app.settings_tab); len(sub) > 0 do draw_text_ellipsized(&dl, sub, px, Rect{px, set_g.pane_r.y + 44, pw, 20}, pw, 12.5, th.text_muted, .Regular)

			g_app.settings_update_btn_r = {}
			switch g_app.settings_tab {
			case .Usage:
				_ = draw_usage_settings_page(&dl, set_g.pane_r, &g_app.usage_today, &g_app.usage_view, &th, mx, my, is_top)
			case .Events:
				ev_anim, _ := draw_events_settings_page(&dl, set_g.pane_r, &g_app.client.events, &g_app.events_view, &th, mx, my, is_top, dt)
				anim |= ev_anim
			case .Accounts:
				anim |= accounts_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top) // accounts_view.odin
			case .Hosts:
				anim |= remote_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top, dt) // remote_settings.odin
			case .Phone:
				anim |= phone_settings_draw(&g_app, &dl, set_g.pane_r, &th, mx, my, is_top, dt) // phone_settings.odin
			case .Mcp:
				anim |= mcpx_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top, dt) // mcpx_settings.odin
			case .Sandboxes:
				anim |= sandbox_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top, dt) // sandbox_ui.odin
			case .Plugins:
				anim |= plugin_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top, dt) // plugin_settings.odin
			case .Computer_Use:
				anim |= cua_settings_draw(&g_app, &dl, set_g.pane_r, &th, mx, my, is_top, dt) // cua_settings.odin
			case .Notifications:
				anim |= notify_settings_draw(&g_app, &dl, set_g.pane_r, set_g.dlg_r, &th, mx, my, is_top, dt) // notify_settings.odin
			case .Keyboard:
				anim |= keys_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top, dt) // keys_settings.odin
			case .Help:
				anim |= help_settings_draw(&dl, &g_app, set_g.pane_r, &th, mx, my, is_top, dt) // help_settings.odin
			case .General, .Appearance, .About:
				// Rows: title left, select or switch right, hairline between rows.
				pitch := settings_row_pitch(g_app.settings_tab)
				row_base := settings_rows_y(&g_app, set_g.pane_r)
				g_vp := settings_general_vp(set_g.pane_r)
				tab_scrolls := g_app.settings_tab == .General || g_app.settings_tab == .Appearance
				is_top := is_top && (!tab_scrolls || rect_contains(g_vp, mx, my)) // scrolled under the title
				rows_clip := dl.clip
				rows_fade: Scroll_Fade
				if tab_scrolls {
					_ = clip_push(&dl, g_vp)
					rows_fade = scroll_fade_push(&dl, g_vp, g_app.settings_scroll.offset, g_app.settings_scroll.content_h)
				}
				grouped := tab_scrolls && (g_app.settings_tab != .General || g_set_gen.sub == .None)
				group_q := grouped ? skin_group_begin(&dl, &th) : -1
				for ri in 0 ..< set_g.row_count {
					rk := set_g.row_kinds[ri]
					sr := set_g.row_sel_r[ri]
					by := set_g.row_y[ri]
					rh := set_g.row_h[ri]
					rt, rtip := settings_row_label(&g_app, rk)
					rsub := settings_row_subtitle(&g_app, rk)
					right_edge := rk == .Terminal_Font ? (sr.x - TFP_STEPPER_GAP - TFP_STEPPER_W) : sr.x
					text_max := max(60.0, (right_edge - 16) - px)
					title_y := len(rsub) > 0 ? by + 6 : by + 7
					t_r := Rect{px, title_y, min(text_max, measure_text(rt, 13.5, .Regular) + 4), 20}
					draw_text_ellipsized(&dl, rt, px, t_r, text_max, 13.5, th.text, .Regular)
					if len(rsub) > 0 {
						s_r := Rect{px, by + 27, text_max, 18}
						draw_text_ellipsized(&dl, rsub, px, s_r, text_max, 12.0, th.text_muted, .Regular)
					}
					if len(rtip) > 0 do tip(t_r, rtip, "", ri, !is_top)
					s_hov := is_top && rect_contains(sr, mx, my)
					if rk == .Open_At_Login {
						login_row_draw(&g_app, &dl, sr, px, &th, s_hov) // login_items.odin
					} else if settings_kind_is_switch(rk) {
						draw_settings_switch(&dl, sr, settings_switch_is_on(&g_app, rk), s_hov, &th)
						anim |= settings_preview_draw(&g_app, &dl, rk, sr, &th, mx, my, is_top, dt)
					} else if rk == .Palette {
						theme_swatches_draw(&dl, &g_app, sr, &th, mx, my, is_top) // theme_editor.odin
					} else if rk == .Working_Mark {
						mark_tiles_draw(&dl, &g_app, sr, &th, mx, my, is_top) // mark_patterns.odin
					} else if rk == .Terminal_Font {
						tfp_row_draw(&dl, &g_app, sr, &th, mx, my, is_top) // term_font_picker.odin
					} else if rk == .Code_Font {
						tfp_code_row_draw(&dl, &g_app, sr, &th, mx, my, is_top) // term_font_picker.odin
					} else {
						r_open := behavior_is_open(&g_app.beh, ID_SETTINGS_SELECT_MENU) && g_app.settings_select == rk
						draw_ff_select_trigger(&dl, sr, settings_row_value(&g_app, rk), r_open, s_hov, false, &th)
					}
					if ri < set_g.row_count - 1 {
						div_y := len(rsub) > 0 ? by + rh - SETTINGS_GENERAL_GAP : by + 34 + (rh - 34) * 0.5
						if !skin_draw_groove(&dl, px, div_y, pw, &th) {
							draw_rect(&dl, Rect{px, div_y, pw, 1}, th.border)
						}
					}
				}
				if tab_scrolls {
					end := set_g.rows_end_y
					if g_app.settings_tab == .General {
						switch g_set_gen.sub { // settings_simple.odin
						case .None:           end = settings_general_extras_draw(&dl, &g_app, px, set_g.rows_end_y, pw, &th, mx, my, is_top)
						case .Always_Allowed: end = perm_settings_draw(&dl, &g_app, px, row_base, pw, &th, mx, my, is_top) // approvals_ui.odin
						case .Worktrees:      end = wtc_settings_draw(&dl, &g_app, px, row_base, pw, g_vp, &th, mx, my, is_top) // worktree_cleanup_ui.odin
						case .Agents:         end = agent_defaults_settings_draw(&dl, &g_app, px, row_base, pw, g_vp, &th, mx, my, is_top) // agent_defaults_ui.odin
						case .Browser:        end = browser_settings_draw(&dl, &g_app, px, row_base, pw, g_vp, &th, mx, my, is_top) // browser_cookies.odin
						case .Backup:         end = backup_settings_draw(&dl, &g_app, px, row_base, pw, g_vp, &th, mx, my, is_top) // machine_backup_ui.odin
						}
					}
					skin_group_end(&dl, group_q, Rect{px, row_base, pw, end - row_base + (g_app.settings_tab == .General ? 14 : 0)}, &th)
					dl.fade = rows_fade
					dl.clip = rows_clip
					sa := &g_app.settings_scroll
					sa.content_h = end + 20 - g_vp.y + scroll_shown(sa)
					if over := max(0, sa.content_h - g_vp.h); sa.offset > over { // a rule was removed, or the window grew
						sa.offset = over
						anim = true
					}
					anim |= draw_overlay_scrollbar(&dl, g_vp, sa, mx, my, &th, dt)
				}
			}
			dl.clip = old

		case ID_SETTINGS_SELECT_MENU:
			pr := rect_scale_center(set_sel_popup_r, sc)
			ss_glass := glass_enabled()
			ss_tok: Glass_Token
			if ss_glass {
				ss_tok = glass_surface_begin(&dl, GLASS_ID_CONTEXT_MENU, pr, 14.0)
			} else {
				draw_surface(&dl, pr, 4, 14.0, &th, 2)
			}
			old := clip_push(&dl, pr)
			for i in 0 ..< sel_opt_count {
				ir := Rect{set_sel_popup_r.x + 6, set_sel_popup_r.y + 6 + f32(i) * 32, set_sel_popup_r.w - 12, 30}
				rov := ov.roving_index == i32(i)
				if rov {
					if !skin_draw_selection_row(&dl, ir, 15.0, &th) do draw_rect(&dl, ir, th.hover_fill, 15.0)
				}
				tx_col := rov ? skin_selection_fg(&th, true, th.text) : (i == sel_cur_idx ? th.text : th.text_secondary)
				draw_text_ellipsized(&dl, sel_opts[i], ir.x + 12, ir, max(0, ir.w - 34), 13.0, tx_col, .Regular)
				if i == sel_cur_idx {
					draw_text_right(&dl, "✓", ir, 12, 12.0, rov ? skin_selection_fg(&th, true, th.text_secondary) : th.text_secondary, .Regular)
				}
			}
			dl.clip = old
			if ss_glass do glass_surface_end(&dl, ss_tok)

		case ID_CONTEXT_MENU:
			pr := rect_scale_center(ctx_popup_r, sc)
			cm_glass := glass_enabled()
			cm_tok: Glass_Token
			if cm_glass {
				cm_tok = glass_surface_begin(&dl, GLASS_ID_CONTEXT_MENU, pr, 12.0)
			} else {
				draw_surface(&dl, pr, 4, 12.0, &th, 2)
			}
			old := clip_push(&dl, pr)
			for i in 0 ..< ctx_count {
				item := ctx_items[i]
				ir := Rect{ctx_popup_r.x + 6, ctx_popup_r.y + 6 + f32(i) * 30, ctx_popup_r.w - 12, 28}
				rov := (ov.roving_index == i32(i))
				if rov {
					if !skin_draw_menu_row(&dl, ir, &th, true, 8.0, item.destructive) {
						fill := item.destructive ? Color{0.92, 0.32, 0.32, th.dark ? 0.16 : 0.11} : th.hover_fill
						draw_rect(&dl, ir, fill, 8.0)
					}
				}
				tcol := th.text_secondary
				if rov && skin_has_classic_selection(&th) {
					tcol = item.destructive && !skin_selection_is_dark_bg(&th) ? (th.dark ? rgba_hex(0xA11218) : skin_danger(0xC72929)) : skin_selection_fg(&th, true, th.text)
				} else if item.destructive {
					tcol = skin_danger(0xEB6161)
				} else if rov {
					tcol = th.text
				}
				draw_text_ellipsized(&dl, item.label, ir.x + 10, ir, max(0, ir.w - 20), 12.5, tcol, .Regular)
			}
			dl.clip = old
			if cm_glass do glass_surface_end(&dl, cm_tok)

		case ID_CLOSE_CONFIRM:
			sbc_confirm_draw(&dl, &g_app, &th, ov.bounds, width, height, sc, mx, my, is_top && sbc_confirm_on_top(&g_app))

		case ID_INSTALL_CONFIRM:
			chip_confirm_draw(&dl, &th, ov.bounds, width, height, sc, mx, my, is_top && chip_confirm_on_top(&g_app)) // chip_need.odin

		case ID_SBG_MENU:
			sbg_menu_draw(&dl, &g_app, &th, ov.roving_index, sc)

		case ID_PROJECT_STYLE:
			project_style_popover_draw(&dl, &g_app, &th, sc)

		case ID_SPACE_EDIT:
			spaces_edit_draw(&dl, &g_app, &th, sc, out_ime_rect) // spaces_edit.odin

		case ID_BC_MENU:
			bc_menu_draw(&dl, &g_app, &th, ov.roving_index, sc)

		case ID_PROJECT_PICKER_MENU:
			pr := rect_scale_center(picker_popup_r, sc)
			pp_glass := glass_enabled()
			pp_tok: Glass_Token
			if pp_glass {
				pp_tok = glass_surface_begin(&dl, GLASS_ID_POPOVER, pr, 12.0)
			} else {
				draw_surface(&dl, pr, 4, 12.0, &th, 2)
			}
			old := clip_push(&dl, pr)
			for i in 0 ..< picker_count {
				item := picker_items[i]
				ir := Rect{picker_popup_r.x + 6, picker_popup_r.y + 6 + f32(i) * 30, picker_popup_r.w - 12, 28}
				rov := ov.roving_index == i32(i)
				if rov {
					if !skin_draw_menu_row(&dl, ir, &th, true, 8.0) do draw_rect(&dl, ir, th.hover_fill, 8.0)
				}
				ic := rov ? skin_selection_fg(&th, true, th.text) : th.text_secondary
				draw_launcher_item_icon(&dl, item, ir.x + 15.0, ir.y + 14.0, ic, &th, 13.0)
				tcol := rov ? skin_selection_fg(&th, true, th.text) : th.text_secondary
				draw_text_ellipsized(&dl, item.label, ir.x + 28.0, ir, max(16.0, ir.w - 36.0), 12.5, tcol, .Regular)
			}
			dl.clip = old
			if pp_glass do glass_surface_end(&dl, pp_tok)

		case ID_MORE_LAUNCHERS_MENU:
			pr := rect_scale_center(more_popup_r, sc)
			ml_glass := glass_enabled()
			ml_tok: Glass_Token
			if ml_glass {
				ml_tok = glass_surface_begin(&dl, GLASS_ID_POPOVER, pr, 12.0)
			} else {
				draw_surface(&dl, pr, 4, 12.0, &th, 2)
			}
			old := clip_push(&dl, pr)
			for i in 0 ..< lg.more_count {
				item := lg.more_items[i]
				ir := Rect{more_popup_r.x + 6, more_popup_r.y + 6 + f32(i) * 30, more_popup_r.w - 12, 28}
				rov := (ov.roving_index == i32(i))
				if rov {
					if !skin_draw_menu_row(&dl, ir, &th, true, 8.0) do draw_rect(&dl, ir, th.hover_fill, 8.0)
				}
				ic := rov ? skin_selection_fg(&th, true, th.text) : th.text_muted
				draw_launcher_item_icon(&dl, item, ir.x + 15.0, ir.y + 14.0, ic, &th, 13.0)
				draw_text_ellipsized(&dl, item.label, ir.x + 28.0, ir, max(16.0, ir.w - 36.0), 12.5, rov ? skin_selection_fg(&th, true, th.text) : th.text_secondary, .Regular)
			}
			dl.clip = old
			if ml_glass do glass_surface_end(&dl, ml_tok)

		case ID_PROJECT_TARGET_MENU:
			pp_draw(&dl, &g_app, &th, int(ov.roving_index), sc, out_ime_rect) // project_picker.odin
		case ID_TERM_FONT_MENU:
			tfp_draw(&dl, &g_app, &th, int(ov.roving_index), sc, out_ime_rect) // term_font_picker.odin

		case ID_MEM_POPOVER:
			mem_pressure_draw_popup(&dl, &g_app, &th, mem_popup_r, sc, mx, my, is_top) // memory_pressure.odin

		case ID_USAGE_POPOVER:
			pr := rect_scale_center(usage_popup_r, sc)
			up_glass := glass_enabled()
			up_tok: Glass_Token
			if up_glass {
				up_tok = glass_surface_begin(&dl, GLASS_ID_POPOVER, pr, 14.0)
			} else {
				draw_surface(&dl, pr, 4, 14.0, &th, 2)
			}
			old := clip_push(&dl, pr)
			body := Rect{usage_popup_r.x + USAGE_POP_PAD, usage_popup_r.y, usage_popup_r.w - 2 * USAGE_POP_PAD, usage_popup_r.h}
			hdr_r := Rect{body.x, body.y + 10.0, body.w, 24.0}
			draw_text_ellipsized(&dl, tr(g_app.locale, .Usage_Today), hdr_r.x, hdr_r, 90.0, 12.5, th.text, .Medium)
			draw_text_right(&dl, usage_summary_label(&g_app.usage_today), hdr_r, 0.0, 12.0, th.text_secondary, .Mono)

			// 24-hour stacked today mini bar sparkline right inside the popover!
			spark_r := Rect{body.x, body.y + 42.0, body.w, 32.0}
			draw_usage_mini_sparkline(&dl, spark_r, &g_app.usage_today, &th)

			ry := body.y + USAGE_POP_ROWS_Y
			for p in Usage_Provider {
				b := g_app.usage_today.by_provider[p]
				rr := Rect{body.x, ry, body.w, USAGE_POP_ROW_H}
				lid := usage_provider_logo_id(p)
				if lid != .None {
					draw_agent_logo(&dl, lid, rr.x + 6.0, rr.y + rr.h * 0.5, 12.0, usage_provider_chart_color(p, &th))
				}
				has_u := usage_bucket_total_tokens(b) > 0 || b.cost_usd > 0.0001
				draw_text_ellipsized(&dl, usage_provider_name(p), rr.x + USAGE_POP_TEXT_X, rr, 108.0, 12.0, has_u ? th.text : th.text_muted, .Regular)
				cbuf: [20]u8
				tbuf: [20]u8
				vbuf: [40]u8
				val_s := has_u ? fmt.bprintf(vbuf[:], "%s%s · %s",
					(g_app.usage_today.total.billed_cost_usd > 0.0001 && b.billed_cost_usd <= 0.0001 && b.estimated_cost_usd > 0.0001) ? "~" : "",
					usage_format_bucket_cost(cbuf[:], b), usage_format_tokens(tbuf[:], usage_bucket_total_tokens(b))) : "—"
				draw_text_right(&dl, val_s, rr, 0.0, 11.0, has_u ? th.text_secondary : th.text_muted, .Mono)
				ry += USAGE_POP_ROW_H
			}

			ry = draw_usage_limits_section(&dl, usage_popup_r, ry, &th)
			// Footer link -> Opens full Settings > Usage Graphs modal!
			draw_rect(&dl, Rect{body.x, ry + USAGE_POP_GAP, body.w, 1.0}, th.border)
			btn_r := Rect{usage_popup_r.x + USAGE_POP_GAP, ry + 2 * USAGE_POP_GAP + 1.0, usage_popup_r.w - 2 * USAGE_POP_GAP, 28.0}
			g_app.usage_view.open_full_r = btn_r
			bhov := is_top && rect_contains(btn_r, mx, my)
			if bhov {
				if !skin_draw_menu_row(&dl, btn_r, &th, true, 8.0) do draw_rect(&dl, btn_r, th.hover_fill, 8.0)
			}
			u_fg := bhov ? skin_selection_fg(&th, true, th.text) : th.text_secondary
			draw_ui_icon(&dl, .Bar_Chart_01, body.x + 6.0, btn_r.y + 14.0, 12.5, u_fg)
			draw_text_ellipsized(&dl, "Usage details", body.x + USAGE_POP_TEXT_X, btn_r, body.w - 46.0, 12.0, u_fg, .Regular)
			draw_ui_icon(&dl, .Chevron_Right, body.x + body.w - 3.0, btn_r.y + 14.0, 12.0, bhov ? skin_selection_fg(&th, true, th.text_muted) : th.text_muted)
			dl.clip = old
			if up_glass do glass_surface_end(&dl, up_tok)

		case ID_CHECKOUT_MENU:
			pr := rect_scale_center(checkout_popup_r, sc)
			ck_rad := skin_surface_radius(&th, 4, 12.0)
			ck_glass := glass_enabled()
			ck_tok: Glass_Token
			if ck_glass {
				ck_tok = glass_surface_begin(&dl, GLASS_ID_POPOVER, pr, ck_rad)
			} else {
				draw_surface(&dl, pr, 4, 12.0, &th, 2)
				fill := surface_color(&th, 4)
				fill.a = 1 // no headline showing through behind the names, as in the project menu
				draw_rect(&dl, pr, fill, ck_rad, theme_skin(&th).id != .Default ? th.border_strong : th.border, 1.0)
			}
			old := clip_push(&dl, pr)
			ckm_draw(&dl, &g_app, checkout_popup_r, &ckm, int(ov.roving_index), &th, mx, my, out_ime_rect) // remote_checkout.odin
			dl.clip = old
			if ck_glass do glass_surface_end(&dl, ck_tok)


		case ID_WORKSPACE_POPOVER:
			pr := rect_scale_center(ws_popup_r, sc)
			ws_glass := glass_enabled()
			ws_tok: Glass_Token
			if ws_glass {
				ws_tok = glass_surface_begin(&dl, GLASS_ID_POPOVER, pr, 14.0)
			} else {
				draw_surface(&dl, pr, 4, 14.0, &th, 2)
			}
			old := clip_push(&dl, pr)

			ws_pop_draw(&dl, &g_app, &ws_pop, ws_popup_r, ws_arts[:ws_vis_arts], &th, mx, my) // ws_popover.odin
			dl.clip = old
			if ws_glass do glass_surface_end(&dl, ws_tok)

		case ID_PR_ARTIFACT_MODAL:
			pr_artifact_viewer_draw(&dl, &g_app, width, height, sc, &th, mx, my)

		case ID_BROWSER_VIEWPORT_MENU:
			browser_vp_menu_draw(&dl, &g_app, int(ov.roving_index), sc, &th)

		case ID_BROWSER_SERVERS_MENU:
			browser_srv_menu_draw(&dl, &g_app, int(ov.roving_index), sc, &th)

		case ID_PHONE_DEVICE_MENU:
			phone_device_menu_draw(&dl, &g_app, int(ov.roving_index), sc, &th)
		}
	}
	g_tip.mx, g_tip.my = raw_mx, raw_my
	anim |= chip_need_tick(&g_app, !active_no_composer, dt) // chip_need.odin
	ssh_found_tick(is_home) // ssh_config.odin
	cloud_tick(&g_app, is_home) // remote_cloud.odin
	// The model picker fades out after it closes.
	if !behavior_is_open(&g_app.beh, ID_MODE_MENU) {
		mln_trigger, mln_sheet, mln_drawn, mln_veil := model_line_place(mode_btn_r, sheet, width, height)
		anim |= model_line_draw(&dl, mln_trigger, mln_sheet, mln_drawn, LAYER_AWAY, LAYER_AWAY, &th, dt, false, nil, mln_veil)
	}

	anim |= rename_frame_end(&g_app, out_ime_rect) // session_rename.odin
	fam_ask_frame_end(&g_app, out_ime_rect) // family_ask.odin
	anim |= chat_find_frame_end(&g_app, out_ime_rect) // chat_find.odin
	for l in Layer.History ..= Layer.Mcp_Ask { // layers.odin
		l_mx, l_my := layer_paint(&g_app, l, raw_mx, raw_my)
		#partial switch l {
		case .History:      anim |= history_draw(&dl, &g_app, &th, width, height, dt, out_ime_rect)
		case .Mru_Switcher: anim |= mru_draw(&dl, &g_app, &th, width, height, l_mx, l_my)
		case .Ring:         anim |= ring_draw(&dl, &g_app, &th, dt)
		case .Whats_New:    anim |= whats_new_draw(&dl, &g_app, &th, width, height, dt)
		case .Theme_Editor: anim |= theme_editor_draw(&dl, &g_app, &th, width, height, dt, out_ime_rect)
		case .Zoom:         anim |= zoom_frame(&dl, &th, width, height, dt, l_mx, l_my)
		case .Mcp_Palette:  anim |= mcpx_palette_draw(&dl, &g_app, &th, width, height, l_mx, l_my, dt, out_ime_rect)
		case .Note_Chat:    anim |= note_chat_draw(&dl, &g_app, &th, width, height, l_mx, l_my, dt)
		case .Mcp_Ask:      _ = mcpx_ask_draw(&dl, &g_app, &th, width, height, l_mx, l_my)
		}
	}
	anim |= ivid_frame_end(dt) // inline_video.odin: after the large view, which may have just given the player back
	anim |= tip_frame_end(g_app.elapsed_sec, dt, g_app.mouse_down)
	draw_tip(&dl, width, height, &th)

	anim |= first_line_draw(&g_app, &dl, &th, sheet, mx, my, blocked) // welcome_arrive.odin: the line under a first run's new-chat page
	if !g_first.shown do anim |= wl_import_draw(&dl, &th, sheet, dt) // welcome_import.odin: "Importing…"
	anim |= move_draw(&dl, &th, sheet, sheet.y + hdr_h, dt) // machine_move.odin: "Moving to forge…"

	// Subtle floating zoom percentage pill (fades cleanly after 1.15s)
	if g_app.zoom_toast_timer > 0.0 {
		alpha := clamp(g_app.zoom_toast_timer / 0.25, 0.0, 1.0)
		zpct := int(g_app.ui_zoom * 100.0 + 0.5)
		zbuf: [16]u8
		zlbl := fmt.bprintf(zbuf[:], "%d%%", zpct)
		zw := max(54.0, measure_text(zlbl, 12.0, .Mono) + 22.0)
		zr := Rect{sheet.x + (sheet.w - zw) * 0.5, sheet.y + hdr_h + 10.0, zw, 26.0}
		tx_c := th.text; tx_c[3] *= alpha
		if glass_enabled() {
			zt_tok := glass_surface_begin(&dl, GLASS_ID_ZOOM_TOAST, zr, 13.0, alpha = alpha)
			draw_text_center(&dl, zlbl, zr, 12.0, tx_c, .Mono)
			glass_surface_end(&dl, zt_tok)
		} else {
			bg_c := th.surfaces[4]; bg_c[3] *= alpha
			bd_c := th.border_strong; bd_c[3] *= alpha
			draw_rect(&dl, zr, bg_c, 13.0, bd_c, 1.0)
			draw_text_center(&dl, zlbl, zr, 12.0, tx_c, .Mono)
		}
	}

	anim |= glass_draw_mode_toast(&dl, sheet, hdr_h, dt, &th) // glass_experiment.odin: Ctrl+Opt+G mode indicator
	anim |= keys_notice_draw(&dl, &th, sheet, sheet.y + hdr_h + 10.0, dt) // keys_settings.odin: keybindings.json has a problem
	if g_keys.notice_t <= 0 && g_app.zoom_toast_timer <= 0 do anim |= effort_toast_draw(&dl, &th, sheet, sheet.y + hdr_h + 10.0, dt) // effort.odin
	when !ODIN_TEST do if g_keys.notice_t <= 0 do anim |= store_notice_draw(&dl, &th, sheet, sheet.y + hdr_h + 10.0, dt, g_app.locale) // store_notice.odin

	anim |= arrive_frame(&g_app, &dl, &th, width, height, dt) // welcome_arrive.odin: the ribbon going to the box
	chrome_draw(&dl, &th, width) // window_chrome.odin: over everything
	seams_publish(&g_app, lay.resize_seam_r, active_si, blocked) // seams.odin
	// Keep native WKWebView subviews strictly synchronized & hidden whenever covered by overlays/peek/drag!
	diri_os_browser_hide_all_except(vis_browser_slots[0], vis_browser_slots[1], vis_browser_slots[2], vis_browser_slots[3])

	if g_ss.on { // screensaver.odin: fading in over the app
		diri_os_browser_hide_all()
		_ = ss_draw(&dl, width, height, dt)
		anim = true // working marks drawn as quads, under the black, not as layers over it
	}
	anim |= wave_playing() // wave.odin
	anim |= goal_beam_take_anim() // goal_beam.odin: the "/goal" beam spins or fades
	anim |= phone_hand_frame_end(&g_app, dt) // phone_hand.odin
	anim |= breath_frame_end(g_app.elapsed_sec) // approval_breath.odin: the next breath, at 15 Hz
	anim |= copy_sheen_frame_end(g_app.elapsed_sec) // copy_sheen.odin: 0.16 s after a copy, then nothing
	anim |= state_edge_frame_end() // state_edge.odin: a finishing run, or the next step of the working dots
	if layout_store_tick(&g_app) do diri_os_request_render_after(f64(max(0, LAYOUT_SAVE_INTERVAL - (g_app.elapsed_sec - g_app.layout_store.last_write))) * 1000.0 + 1.0) // debounced layout.json save: one later frame writes it
	if thread_drafts_tick(&g_app) do diri_os_request_render_after(f64(THREAD_DRAFT_SAVE_SEC) * 1000.0 + 1.0) // thread_drafts.odin: one later frame writes them
	anim |= ad_frame_end(&g_app, &th) // archive_dissolve.odin: crumbling rows' masks, before marks pick a layer
	sur_frame_end() // surprise.odin
	composer_blur_frame_end() // composer_blur.odin: publish scrolled chat blur strips before CA mark hosting
	glass_frame_end(g_ss.on || wave_covers() || canvas_live_is_small()) // glass_experiment.odin
	anim |= glass_demo_anim || glass_key_anim
	anim |= stream_mask_frame_end() // stream_soft_mask.odin: 120 Hz while any streaming feather settles, 0 Hz at rest
	caret_anim := composer_smooth_frame_end() // composer_smooth.odin: 120 Hz while caret glides or blinks or a letter eases in, 0 Hz at rest
	anim |= visual_frame_end() // visual_render.odin: 120 Hz while streaming inline visuals glide in, 0 Hz at rest
	// The caret moves nothing a working mark sits on, so it doesn't count as moving: otherwise every
	// keystroke pulled the sidebar's loaders off their layers and handed them back ~50 ms later, a flash.
	marks_anim := ca_marks_finish(&dl, anim) // ca_marks.odin: working marks Core Animation can't run
	anim |= caret_anim
	anim |= composer_dust_frame_end() // composer_dust.odin: nor does the dust of a deleted draft
	anim |= xm_frame_end(is_home, dt) // christmas.odin: nor does snow
	out_quad_count^ = dl.count
	update_wave_frame_end(&g_app, out_quad_count, width, height) // update_wave.odin: the empty window, then the wave
	spaces_fade_frame_end(&g_app, width, height) // spaces_pane.odin
	over_pages_frame_end(&dl, g_ss.on || wave_covers()) // over_pages.odin: tooltips above web pages
	perf_lap(.Overlays)
	perf_frame_end(&g_app, width, height, dl.count)
	plugins_tick(&g_app, &th) // plugin_page.odin: what plugins asked the window for
	phone_settings_tick(&g_app) // phone_settings.odin
	frame_wake_flush() // frame_clock.odin
	caret_frame_end() // one redraw at the next blink toggle, not a continuous display link
	width_warm_tick(&g_app) // width_warm.odin: measures other chats' words in the background
	idle_ticks_frame_end() // idle_ticks.odin: one redraw when the next drawn time label changes
	if g_ss.on {
		diri_os_set_anim_fps(SS_FPS)
		return true
	}
	if anim {
		diri_os_set_anim_fps(120)
		return true
	}
	if ambient_anim {
		// Loops Core Animation can't run just now (a menu covers one): at the display's rate too.
		diri_os_set_anim_fps(120)
		return true
	}
	if marks_anim {
		// Working marks and looping sprites drawn by frames: something covers them. A mark steps 36
		// times a cycle of 1.2 s or more, so 30 frames a second show every step; at the display's rate
		// a working agent redrew the whole window 120 times a second.
		diri_os_set_anim_fps(MARKS_FRAME_FPS)
		return true
	}
	return false
}

MARKS_FRAME_FPS :: 30

// ── Post-Frame-0 Background Startup Workers (Half-a-Bounce Cold Start!) ──────

g_bg_discovery_result:    Discovery_Result
g_bg_discovery_in_flight: bool
g_bg_launchers_installed: [Tui_Agent_Kind]bool
g_bg_launchers_in_flight: bool
g_bg_daemon_fd:           i32 = -1
g_bg_daemon_in_flight:    bool
g_daemon_needs_spawn:     bool

bg_discovery_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	run_local_discovery(&g_bg_discovery_result)
}

bg_discovery_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_discovery_in_flight = false
	g_app.onboarding.disc = g_bg_discovery_result
	diri_os_request_render()
}

trigger_bg_discovery_if_needed :: proc() {
	if g_app.onboarding.disc.scanned || g_bg_discovery_in_flight do return
	g_bg_discovery_in_flight = true
	diri_os_dispatch_async_bg(bg_discovery_work, bg_discovery_done, nil)
}

bg_launchers_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	launchers_detect_binaries(&g_bg_launchers_installed)
}

bg_launchers_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_launchers_in_flight = false
	g_app.launchers.tui_installed = g_bg_launchers_installed
	g_app.launchers.scanned = true
	diri_os_request_render()
}

bg_daemon_spawn_work :: proc "c" (p: rawptr) { // p != nil: respawn after a lost connection
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	csock := strings.clone_to_cstring(g_app.client.sock_path, context.temp_allocator)
	fd := diri_uds_connect(csock)
	if fd < 0 {
		clog := strings.clone_to_cstring(g_app.client.log_path, context.temp_allocator)
		cstate := strings.clone_to_cstring(g_app.client.state_path, context.temp_allocator)
		g_daemon_spawned_ms = time.to_unix_nanoseconds(time.now()) / 1_000_000
		if daemon_spawn(clog, csock, cstate, p != nil ? "app-reconnect" : "app") == 0 {
			for _ in 0 ..< 60 {
				diri_sleep_ms(20)
				fd = diri_uds_connect(csock)
				if fd >= 0 do break
			}
		}
	}
	g_bg_daemon_fd = fd
}

bg_daemon_spawn_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_daemon_in_flight = false
	fd := g_bg_daemon_fd
	g_bg_daemon_fd = -1
	if fd >= 0 && !daemon_client_connected(&g_app.client) {
		g_app.client.fd = fd
		clear(&g_app.client.rx_buf)
		g_app.client.history_busy = false
		daemon_client_write_line(&g_app.client, STATE_GET_LINE)
		daemon_client_send_hello(&g_app.client) // daemon_handoff.odin: newer install upgrades the daemon
		diri_os_watch_fd(fd)
		diri_os_request_render()
	} else if fd >= 0 {
		diri_fd_close(fd)
	} else {
		diri_os_request_render_after(2000) // an idle window draws nothing: daemon_reconnect_tick needs a frame
	}
}

g_bg_usage_result:        Usage_Today_Summary
g_bg_usage_in_flight:     bool
g_bg_usage_scanned_ver:   u64
g_bg_diri1_scan:          Diri1_Migration_Scan
g_bg_diri1_in_flight:     bool

bg_usage_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	tmp: Usage_Today_Summary
	usage_scan_today_with_prices(&tmp, g_app.elapsed_sec)
	g_bg_usage_result = tmp
}

bg_usage_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_usage_in_flight = false
	g_bg_usage_scanned_ver = g_app.client.dirty_version
	prev_lbl := string(g_app.usage_today.label_buf[:g_app.usage_today.label_len])
	next_lbl := string(g_bg_usage_result.label_buf[:g_bg_usage_result.label_len])
	changed := !g_app.usage_today.scanned || prev_lbl != next_lbl ||
		g_app.usage_today.total != g_bg_usage_result.total ||
		g_app.usage_today.model_count != g_bg_usage_result.model_count
	g_app.usage_today = g_bg_usage_result
	g_app.usage_today.last_scan_sec = g_app.elapsed_sec
	if changed do diri_os_request_render()
}

trigger_bg_usage_scan :: proc() {
	if g_bg_usage_in_flight do return
	g_bg_usage_in_flight = true
	diri_os_dispatch_async_bg(bg_usage_work, bg_usage_done, nil)
}

bg_diri1_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_diri1_scan = diri1_scan_default()
}

bg_diri1_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_diri1_in_flight = false
	g_app.diri1_migrated_once = true
	d1_rows_take_scan(&g_app, &g_bg_diri1_scan) // diri1_rows.odin
	ui_imported_done(&g_app) // diri1_earlier.odin
	diri_os_request_render()
}

trigger_bg_diri1_migration :: proc() {
	if g_bg_diri1_in_flight do return
	g_bg_diri1_in_flight = true
	diri_os_dispatch_async_bg(bg_diri1_work, bg_diri1_done, nil)
}

// ── Async 0ms Worktree Creation Worker (Eliminates Main-Thread Beachball!) ───

Async_Wt_Job :: struct {
	is_term:         bool,
	term_id:         string,
	term_agent:      Tui_Agent_Kind,
	group_idx:       int,
	model_id:        string,
	prompt:          string,
	base_path:       string,
	base_branch:     string,
	wt_seq:          int,
	wt_path:         string,
	wt_ok:           bool,
	wt_why:          string, // git's reason when it couldn't
	is_git_repo:     bool,
	tid:             string, // provisional session waiting for this worktree (send_instant.odin)
	// Optional local sandbox launch (Apple Container / Tart VM)
	use_sandbox:     bool,
	sandbox_profile: Sandbox_Profile,
	sandbox_id:      string,
	sandbox_argv:    []string,
	sandbox_ok:      bool,
}

bg_wt_launch_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	job := cast(^Async_Wt_Job)ctx
	if job == nil do return
	if !job.wt_ok && (job.is_git_repo || !job.use_sandbox) {
		job.wt_path, job.wt_ok = checkout_create_worktree_direct(job.base_path, job.base_branch, job.wt_seq, context.allocator, why = &job.wt_why)
		if !job.wt_ok do return // nothing starts in the project folder instead
	}
	if job.use_sandbox {
		mount_dir := (job.wt_ok && len(job.wt_path) > 0) ? job.wt_path : job.base_path
		job.sandbox_argv, job.sandbox_id, job.sandbox_ok = sandbox_prepare_launch_argv(&job.sandbox_profile, mount_dir, job.term_agent, context.allocator)
	}
}

bg_wt_launch_done :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	job := cast(^Async_Wt_Job)ctx
	if job == nil do return
	defer {
		delete(job.term_id)
		delete(job.model_id)
		delete(job.prompt)
		delete(job.base_path)
		delete(job.base_branch)
		delete(job.wt_path)
		delete(job.wt_why)
		delete(job.tid)
		sandbox_profile_destroy(&job.sandbox_profile)
		delete(job.sandbox_id)
		sandbox_argv_free(job.sandbox_argv)
		free(job)
	}

	final_cwd := (job.wt_ok && len(job.wt_path) > 0) ? job.wt_path : job.base_path
	if !job.wt_ok && (job.is_git_repo || !job.use_sandbox) { // a worktree was asked for: say so, never use the project folder
		analytics_usage(.Fail_Worktree)
		if job.is_term {
			term_end_worktree_failed(&g_app, job.term_id, job.base_branch, job.wt_why, job.use_sandbox) // term_end.odin
		} else {
			send_instant_worktree_failed(&g_app.client, job.tid, job.base_branch, job.wt_why) // send_instant.odin
		}
		diri_os_request_render()
		return
	}
	if job.is_term {
		for ai in 0 ..< g_app.agent_count {
			a := &g_app.agents[ai]
			if td := row_terminal(a); td != nil && agent_id(a) == job.term_id {
				td.wt_pending = false
				a.turn = .Idle
				if len(final_cwd) > 0 do td.cwd_len = copy(td.cwd_buf[:], final_cwd)
				if job.use_sandbox && job.sandbox_ok && len(job.sandbox_argv) > 0 {
					sandbox_ensure_loaded()
					_ = sandbox_register_instance(&g_sandbox.cfg, Sandbox_Instance{
						sandbox_id   = job.sandbox_id,
						session_id   = job.term_id,
						profile_id   = job.sandbox_profile.id,
						profile_name = job.sandbox_profile.name,
						runtime      = job.sandbox_profile.runtime,
						image        = job.sandbox_profile.image,
						worktree_dir = job.wt_ok ? job.wt_path : "",
						repo_path    = job.wt_ok ? job.base_path : "",
						branch       = job.base_branch,
						running      = true,
					})
					sandbox_save_global()
					g_open_argv = job.sandbox_argv
					defer g_open_argv = nil
					_ = ensure_terminal_spawned(&g_app, ai)
				} else {
					_ = ensure_terminal_spawned(&g_app, ai)
				}
				break
			}
		}
	} else {
		undo_worktree_made(&g_app.client, job.tid, final_cwd) // undo_send.odin
		send_instant_ready(&g_app.client, job.tid, final_cwd)
	}
	diri_os_request_render()
}

dispatch_async_worktree_chat :: proc(app: ^App_State, gidx: int, model_id, prompt, base_path, branch, tid: string) {
	app.checkout.next_wt_seq += 1
	job := new(Async_Wt_Job)
	job^ = Async_Wt_Job{
		is_term     = false,
		group_idx   = gidx,
		model_id    = strings.clone(model_id),
		prompt      = strings.clone(prompt),
		base_path   = strings.clone(base_path),
		base_branch = strings.clone(branch),
		wt_seq      = app.checkout.next_wt_seq,
		is_git_repo = true,
		tid         = strings.clone(tid),
	}
	job.wt_path = undo_worktree_take(&app.client, base_path, branch) // undo_send.odin
	job.wt_ok = len(job.wt_path) > 0
	undo_worktree_asked(&app.client, tid, base_path, branch)
	diri_os_dispatch_async_bg(bg_wt_launch_work, bg_wt_launch_done, job)
}

dispatch_async_worktree_term :: proc(app: ^App_State, term_id, base_path, branch: string, agent: Tui_Agent_Kind = .Shell, use_sandbox := false, is_git_repo := true) {
	app.checkout.next_wt_seq += 1
	job := new(Async_Wt_Job)
	job^ = Async_Wt_Job{
		is_term     = true,
		term_id     = strings.clone(term_id),
		term_agent  = agent,
		base_path   = strings.clone(base_path),
		base_branch = strings.clone(branch),
		wt_seq      = app.checkout.next_wt_seq,
		is_git_repo = is_git_repo,
		use_sandbox = use_sandbox,
	}
	if use_sandbox {
		sandbox_ensure_loaded()
		if p := sandbox_selected_profile(&g_sandbox.cfg); p != nil {
			job.sandbox_profile = sandbox_profile_clone(p)
		} else {
			job.use_sandbox = false
		}
	}
	diri_os_dispatch_async_bg(bg_wt_launch_work, bg_wt_launch_done, job)
}

// ── Async Workspace Inspector Worker (Git Diff + PR/CI + Editor Detection) ───

active_session_cwd :: proc(app: ^App_State) -> string {
	if app == nil || app.active_agent < 0 || app.active_agent >= app.agent_count do return ""
	a := &app.agents[app.active_agent]
	if row_kind(a) == .Terminal {
		if ts := app_term_for_agent(app, app.active_agent); ts != nil {
			if oc := term_osc_cwd(ts); len(oc) > 0 do return oc
		}
		if len(row_cwd(a)) > 0 do return row_cwd(a)
	} else if st := app_store_thread_for_agent(app, app.active_agent); st != nil {
		if len(st.cwd) > 0 do return st.cwd
	}
	if a.group >= 0 && a.group < app.group_count && app.groups[a.group].path_len > 0 {
		return sidebar_group_path(&app.groups[a.group])
	}
	return ""
}

g_bg_ws_cwd, g_bg_ws_full_key, g_ws_shown_full_key: string
g_bg_ws_project: bool
g_bg_ws_pr_buf:    [256]u8 // the thread's newest PR link, if any
g_bg_ws_pr_len:    int
g_bg_ws_tid_buf:   [64]u8  // thread whose changes are counted
g_bg_ws_tid_len:   int
g_ws_inspect_key:  [640]u8 // cwd + PR + thread the shown values belong to
g_ws_inspect_key_len: int

// Per-thread results, so switching back to a conversation shows its details instantly.
WS_CACHE_CAP :: 16
WS_Cache_Entry :: struct {
	key_buf: [640]u8,
	key_len: int,
	state:   Workspace_Inspect_State,
}
g_ws_cache:      [WS_CACHE_CAP]WS_Cache_Entry
g_ws_cache_next: int

ws_cache_find :: proc(key: string) -> ^WS_Cache_Entry {
	for &e in g_ws_cache {
		if e.key_len > 0 && string(e.key_buf[:e.key_len]) == key do return &e
	}
	return nil
}

ws_cache_put :: proc(key: string, st: ^Workspace_Inspect_State) {
	if len(key) > len(g_ws_cache[0].key_buf) do return
	e := ws_cache_find(key)
	if e == nil {
		e = &g_ws_cache[g_ws_cache_next]
		g_ws_cache_next = (g_ws_cache_next + 1) % WS_CACHE_CAP
		ws_set(e.key_buf[:], &e.key_len, key)
	}
	e.state = st^
}

// Prefetch: inspect the focused conversation as soon as it is focused, and again when a run
// ends or a message lands, so the popover opens on ready values. Per frame this costs one id
// compare; links are only rescanned when the thread or its message count changes.
g_ws_pf_agent:   [64]u8
g_ws_pf_agent_len: int
g_ws_pf_msgs:    int
g_ws_pf_running: bool

ws_prefetch_tick :: proc(is_home: bool) {
	if is_home do return
	a := &g_app.agents[g_app.active_agent]
	if row_kind(a) == .Browser || row_kind(a) == .Phone || row_kind(a) == .Note || row_kind(a) == .Diff || row_kind(a) == .Plugin do return
	id := agent_id(a)
	msgs, running := len(row_offline_msgs(a)), false
	if st := app_store_thread_for_agent(&g_app, g_app.active_agent); st != nil {
		msgs, running = len(st.messages), st.running
	}
	same_agent := id == string(g_ws_pf_agent[:g_ws_pf_agent_len])
	if same_agent && msgs == g_ws_pf_msgs && running == g_ws_pf_running do return
	if g_bg_ws_in_flight {
		// Scanned next frame, but the toolbar stops showing the last thread's branch and PR now.
		if !same_agent {
			cwd, pr := prt_thread_location(&g_app)
			_, _ = ws_inspect_show(cwd, pr)
		}
		return
	}
	run_ended := same_agent && g_ws_pf_running && !running
	arts: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	n := workspace_collect_session_artifacts(&g_app, g_app.active_agent, &arts)
	if n > 0 do pr_meta_request(arts[:n])
	// While a run streams, wait for it to end instead of re-running git on every message.
	if !(same_agent && running) {
		pf_cwd, pr := prt_thread_location(&g_app) // the thread's own worktree + PR (pr_tracking.odin)
		trigger_bg_ws_inspect(pf_cwd, pr, force = run_ended)
	}
	ws_set(g_ws_pf_agent[:], &g_ws_pf_agent_len, id)
	g_ws_pf_msgs, g_ws_pf_running = msgs, running
}
g_bg_ws_result:    Workspace_Inspect_State
g_bg_ws_in_flight: bool

bg_ws_inspect_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	cwd := g_bg_ws_cwd
	tmp: Workspace_Inspect_State
	if g_bg_ws_project {
		hint := changes_discover(cwd, true)
		tmp.changes = hint.kind
		changes_release(hint)
	}
	kind := tmp.changes
	if kind == .Parent || kind == .Empty {
		// The parent has no branch, PR or diff of its own.
		workspace_inspect_cwd_bg(cwd, &tmp, skip_git = true)
	} else {
		workspace_inspect_session_bg(cwd, string(g_bg_ws_pr_buf[:g_bg_ws_pr_len]), string(g_bg_ws_tid_buf[:g_bg_ws_tid_len]), &tmp)
	}
	tmp.changes = kind
	g_bg_ws_result = tmp
}

bg_ws_inspect_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_ws_in_flight = false
	g_bg_ws_result.scanned_at_sec = g_app.elapsed_sec
	g_bg_ws_result.loading = false
	key := g_bg_ws_full_key
	defer changes_own(&g_bg_ws_full_key,"")
	changes_own(&g_bg_ws_cwd,"")
	ws_cache_put(key, &g_bg_ws_result)
	// The user may have moved to another thread while this ran: only show it if it is still theirs.
	if key == ws_shown_key() {
		prev := g_app.ws_inspect
		changed := prev.changes != g_bg_ws_result.changes || prev.is_git_repo != g_bg_ws_result.is_git_repo ||
			prev.additions != g_bg_ws_result.additions ||
			prev.deletions != g_bg_ws_result.deletions ||
			prev.changed_files != g_bg_ws_result.changed_files ||
			prev.has_pr != g_bg_ws_result.has_pr ||
			prev.pr_number != g_bg_ws_result.pr_number ||
			prev.pr_checks_failed != g_bg_ws_result.pr_checks_failed ||
			prev.pr_checks_passed != g_bg_ws_result.pr_checks_passed ||
			prev.pr_checks_pend != g_bg_ws_result.pr_checks_pend ||
			string(prev.branch_buf[:prev.branch_len]) != string(g_bg_ws_result.branch_buf[:g_bg_ws_result.branch_len]) ||
			behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER)
		if g_bg_ws_result.is_git_repo && !prev.is_git_repo do g_dv.pf_agent_len = 0
		g_app.ws_inspect = g_bg_ws_result
		if behavior_is_open(&g_app.beh, ID_WORKSPACE_POPOVER) && g_app.ws_inspect.has_pr {
			pr_artifacts_request_on_open(&g_app.ws_inspect)
		}
		if changed do diri_os_request_render()
	} else if split_rest_ws_shows(key) do diri_os_request_render() // split_rest.odin
}

// The focused conversation's id; "" for a terminal, whose folder is all there is to show.
ws_inspect_thread_id :: proc() -> string {
	st := app_store_thread_for_agent(&g_app, g_app.active_agent)
	return st != nil ? st.id : ""
}

// What one scan is of: a folder, the PR its thread is known to have, and the thread.
ws_inspect_key :: proc(cwd, thread_pr: string) -> string {
	return fmt.tprintf("%s\x00%s\x00%s", strings.trim_right(strings.trim_space(cwd), "/"), thread_pr, ws_inspect_thread_id())
}

// Puts this thread's values on screen: its last scan, or blanks until one lands. Returns its key.
ws_shown_key :: proc() -> string {
	if g_ws_shown_full_key != "" do return g_ws_shown_full_key
	return string(g_ws_inspect_key[:g_ws_inspect_key_len])
}

ws_inspect_show :: proc(cwd, thread_pr: string) -> (key: string, switched: bool) {
	key = ws_inspect_key(cwd, thread_pr)
	if key == ws_shown_key() do return key, false
	changes_own(&g_ws_shown_full_key,len(key) > len(g_ws_inspect_key) ? key : "")
	ws_set(g_ws_inspect_key[:], &g_ws_inspect_key_len, g_ws_shown_full_key == "" ? key : "")
	if c := ws_cache_find(key); c != nil {
		g_app.ws_inspect = c.state // seen before: show it at once
		return key, true
	}
	// Another thread: never show the previous thread's numbers while this one loads.
	keep := g_app.ws_inspect
	g_app.ws_inspect = {}
	g_app.ws_inspect.device_buf, g_app.ws_inspect.device_len = keep.device_buf, keep.device_len
	g_app.ws_inspect.editor_label_buf, g_app.ws_inspect.editor_label_len = keep.editor_label_buf, keep.editor_label_len
	g_app.ws_inspect.editor_app_buf, g_app.ws_inspect.editor_app_len = keep.editor_app_buf, keep.editor_app_len
	g_app.ws_inspect.editor_id_buf, g_app.ws_inspect.editor_id_len = keep.editor_id_buf, keep.editor_id_len
	return key, true
}

trigger_bg_ws_inspect :: proc(cwd: string, thread_pr: string = "", force: bool = false) {
	key, switched := ws_inspect_show(cwd, thread_pr)
	if g_bg_ws_in_flight do return
	scanned := g_app.ws_inspect.scanned_at_sec // 0: never
	if !force && scanned > 0 && (g_app.elapsed_sec - scanned) < (switched ? 30.0 : 15.0) do return
	g_app.ws_inspect.loading = true
	ws_inspect_start(key, g_app.active_agent)
}

// Scans in the background what `key` (ws_inspect_key) names. One at a time: not while g_bg_ws_in_flight.
ws_inspect_start :: proc(key: string, ai: int) {
	cwd, _, rest := strings.partition(key, "\x00")
	pr, _, tid := strings.partition(rest, "\x00")
	changes_own(&g_bg_ws_full_key,key)
	changes_own(&g_bg_ws_cwd,cwd)
	g_bg_ws_project = changes_source(&g_app,ai,cwd)
	ws_set(g_bg_ws_pr_buf[:], &g_bg_ws_pr_len, pr)
	ws_set(g_bg_ws_tid_buf[:], &g_bg_ws_tid_len, tid)
	g_bg_ws_in_flight = true
	diri_os_dispatch_async_bg(bg_ws_inspect_work, bg_ws_inspect_done, nil)
}

// Background Sparkle Appcast fallback & Computer Use driver installer workers
g_bg_updater_xml:   [65536]u8
g_bg_updater_len:   i32
g_bg_cua_res:       Computer_Use_State

bg_updater_check_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	url := updater_feed_url(&g_app.updater)
	cu := strings.clone_to_cstring(url, context.temp_allocator)
	g_bg_updater_len = diri_os_updater_fetch_appcast(cu, raw_data(g_bg_updater_xml[:]), i32(len(g_bg_updater_xml)))
}

bg_updater_check_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	if g_bg_updater_len > 0 {
		_ = updater_apply_appcast_xml(&g_app.updater, string(g_bg_updater_xml[:g_bg_updater_len]), diri_now_unix())
	} else {
		updater_set_error(&g_app.updater, "Could not reach release feed", diri_now_unix())
	}
	diri_os_request_render()
}

// A second press during a check, or with an update already waiting, starts nothing.
trigger_check_for_updates :: proc() {
	if diri_os_updater_has_sparkle() {
		diri_os_updater_check_for_updates()
		return
	}
	if desk_updater_active() { // Linux and Windows (updater_desktop.odin)
		desk_check_now()
		return
	}
	if g_app.updater.check_in_flight do return
	updater_begin_check(&g_app.updater)
	diri_os_dispatch_async_bg(bg_updater_check_work, bg_updater_check_done, nil)
}

bg_cua_install_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_bg_cua_res = g_app.computer_use
	cfg := computer_use_default_download_config()
	_ = computer_use_download_blocking(&g_bg_cua_res, cfg)
}

bg_cua_install_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	g_app.computer_use = g_bg_cua_res
	g_app.computer_use.install_in_flight = false
	diri_os_request_render()
}

trigger_bg_cua_install :: proc() {
	when ODIN_OS != .Darwin do return
	if g_app.computer_use.install_in_flight || g_app.computer_use.status == .Ready do return
	g_app.computer_use.install_in_flight = true
	g_app.computer_use.status = .Downloading
	diri_os_dispatch_async_bg(bg_cua_install_work, bg_cua_install_done, nil)
}

on_after_first_frame :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	analytics_usage(usage_launch_event(f64(diri_os_first_frame_ms()))) // analytics_usage.odin
	computer_use_refresh_local(&g_app.computer_use)
	cua_device_hub_mute_init() // cua_settings.odin: apply persisted Device Hub mute if enabled
	crash_test_from_env("app") // crash_reports.odin: end-to-end test only
	perf_prune_start() // perf_recorder.odin
	if g_daemon_needs_spawn && !daemon_client_connected(&g_app.client) && !g_bg_daemon_in_flight {
		g_daemon_needs_spawn = false
		g_app.client.expected = true // however long it takes to come up (daemon_reconnect_tick)
		g_bg_daemon_in_flight = true
		diri_os_dispatch_async_bg(bg_daemon_spawn_work, bg_daemon_spawn_done, nil)
	}
	if !g_app.launchers.scanned && !g_bg_launchers_in_flight {
		g_bg_launchers_in_flight = true
		diri_os_dispatch_async_bg(bg_launchers_work, bg_launchers_done, nil)
	}
	shell_env_prewarm()
	trigger_bg_usage_scan()
	models_check_acp() // model_catalog.odin
	models_refresh_maybe()
	// While the welcome is open its Done brings Diri 1.0 over (if ticked); unticked stays off.
	if !g_app.diri1_migrated_once && !g_app.onboarding.active && !wl_diri1_import_off() {
		trigger_bg_diri1_migration()
	}
	if !g_app.onboarding.active do welcome_launch_imports()
	odin_copies_start(g_app.client.sock_path) // odin_copies.odin: the newer copy's daemon serves both
	ui_imported_done(&g_app) // diri1_earlier.odin: no import to wait for
	cua_onboarding_check_launch(&g_app, g_app.win_w > 0 ? g_app.win_w : 1280, g_app.win_h > 0 ? g_app.win_h : 800)
}

main :: proc() {
	when WAVE_DEV { // wave_dev.odin: a build for trying the wave, never shipped
		if !wave_dev_enter() do os.exit(1)
	}
	when UPDATE_NOTE_DEV do un_dev_enter() // update_note_dev.odin: its own home, before anything reads a path
	d1_raise_file_limit() // diri1_auto.odin
	is_daemon := false
	is_daemon_stop := false
	is_hand_back := false
	is_tui := false
	is_mcp := false
	custom_sock := ""
	custom_state := ""

	for i := 1; i < len(os.args); i += 1 {
		when UPDATE_NOTE_DEV {
			if os.args[i] == "--render-update-note" do os.exit(un_render_main(os.args[i + 1:])) // update_note_render.odin
		}
		if os.args[i] == "--perf-replay" {
			os.exit(perf_replay_main(os.args[1:]))
		}
		if os.args[i] == "--render-welcome" && i + 1 < len(os.args) { // welcome_render.odin
			os.exit(wl_render_main(os.args[i + 1]))
		}
		if os.args[i] == "--render-cua-onboarding" && i + 1 < len(os.args) { // welcome_render.odin
			os.exit(cua_ob_render_main(os.args[i + 1]))
		}
		if os.args[i] == "--render-backup-flow" && i + 1 < len(os.args) { // welcome_render.odin
			os.exit(backup_flow_render_main(os.args[i + 1]))
		}
		if os.args[i] == "--render-screensaver" && i + 1 < len(os.args) { // screensaver_render.odin
			os.exit(screensaver_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-mcp-settings" && i + 1 < len(os.args) { // mcpx_settings_render.odin
			os.exit(mcpx_settings_render_main(os.args[i + 1]))
		}
		if os.args[i] == "--render-resource-doctor" && i + 1 < len(os.args) { // proc_resources_render.odin
			os.exit(resource_doctor_render_main(os.args[i + 1]))
		}
		if os.args[i] == "--render-wave" && i + 1 < len(os.args) { // wave_render.odin
			os.exit(wave_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-archive-dissolve" && i + 1 < len(os.args) { // archive_dissolve_render.odin
			os.exit(archive_dissolve_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-feature-tips" && i + 1 < len(os.args) { // feature_tips_render.odin
			os.exit(feature_tips_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-tool-ui" && i + 1 < len(os.args) { // tool_ui_render.odin
			os.exit(tool_ui_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-codex-plan" && i + 1 < len(os.args) { // codex_plan_render.odin
			os.exit(codex_plan_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-soft-mask" && i + 1 < len(os.args) { // stream_soft_mask_render.odin
			os.exit(stream_soft_mask_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-drop-lens" && i + 1 < len(os.args) { // drop_lens_render.odin
			os.exit(drop_lens_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-inline-video" && i + 1 < len(os.args) { // inline_video_render.odin
			os.exit(inline_video_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-composer-blur" && i + 1 < len(os.args) { // composer_blur_render.odin
			os.exit(composer_blur_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-glass-demo" && i + 1 < len(os.args) { // glass_experiment.odin
			os.exit(glass_demo_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--glass-sandbox" && i + 1 < len(os.args) { // glass_experiment.odin
			os.exit(glass_sandbox_main(os.args[i + 1:]))
		}
		if os.args[i] == "--liquid-glass" { // glass_experiment.odin
			glass_set_mode(.Regular)
		} else if strings.has_prefix(os.args[i], "--liquid-glass=") {
			glass_set_mode(glass_parse_mode(os.args[i][len("--liquid-glass="):]))
		}
		if os.args[i] == "--render-code-blocks" && i + 1 < len(os.args) { // code_block_render.odin
			os.exit(code_block_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-wide-table" && i + 1 < len(os.args) { // wide_table_render.odin
			os.exit(wide_table_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-visual" && i + 1 < len(os.args) { // visual_tests.odin
			os.exit(visual_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-surprise" && i + 1 < len(os.args) { // surprise_render.odin
			os.exit(surprise_render_main(os.args[i + 1:]))
		}
		when ODIN_OS == .Darwin {
			if os.args[i] == "--render-christmas" && i + 1 < len(os.args) { // christmas_render.odin
				os.exit(christmas_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-voice-rim" && i + 1 < len(os.args) { // composer_voice_rim_render.odin
				os.exit(voice_rim_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-clip-peek" && i + 1 < len(os.args) { // clip_peek_render.odin
				os.exit(clip_peek_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-copy-sheen" && i + 1 < len(os.args) { // copy_sheen_render.odin
				os.exit(copy_sheen_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-message-note" && i + 1 < len(os.args) { // message_note_render.odin
				os.exit(message_note_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-composer-dust" && i + 1 < len(os.args) { // composer_dust_render.odin
				os.exit(composer_dust_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-phone-hand" && i + 1 < len(os.args) { // phone_hand_render.odin
				os.exit(phone_hand_render_main(os.args[i + 1:]))
			}
			if os.args[i] == "--render-home-send" && i + 1 < len(os.args) { // home_send_render.odin
				os.exit(home_send_render_main(os.args[i + 1:]))
			}
		}
		if os.args[i] == "--render-whats-new" && i + 2 < len(os.args) { // whats_new_render.odin
			os.exit(whats_new_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--render-update-wave" && i + 1 < len(os.args) { // update_wave_render.odin
			os.exit(update_wave_render_main(os.args[i + 1:]))
		}
		if os.args[i] == "--bench" {
			os.exit(bench_main(os.args[1:])) // bench.odin
		}
		if os.args[i] == "--crash-test" && i + 1 < len(os.args) {
			os.exit(crash_test_main(os.args[i + 1])) // crash_reports.odin
		}
		if os.args[i] == "--cua-report" {
			os.exit(cua_report_main(os.args[i + 1:])) // cua_report.odin
		}
		if os.args[i] == "--daemon-relay" { // daemon_launchd.odin
			os.exit(daemon_relay_main(os.args[i + 1:]))
		}
		if os.args[i] == "--remote-soak" { // remote_soak.odin
			os.exit(remote_soak_main(os.args[i + 1:]))
		}
		if os.args[i] == "--plugin-host" { // plugin_host.odin: a plugin's own process
			os.exit(plugin_host_main())
		}
		if os.args[i] == "--plugin" { // plugin_install.odin
			os.exit(plugin_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--mcp-proxy" { // mcpx_inject.odin: an agent's stdio bridge to shared MCP servers
			os.exit(mcpx_bridge_main(i + 1 < len(os.args) ? os.args[i + 1] : ""))
		}
		if os.args[i] == "--agent-defaults" { // agent_cli.odin
			os.exit(agent_defaults_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--schedule" { // agent_cli.odin
			os.exit(schedule_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--open-session" { // agent_cli.odin
			os.exit(open_session_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--doctor" || (i == 1 && os.args[i] == "doctor") { // doctor.odin
			os.exit(doctor_cli_main(os.args[1:]))
		}
		if os.args[i] == "--open-url" { // term_browser.odin
			os.exit(term_browser_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--export" { // machine_backup.odin
			os.exit(backup_export_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--import" { // machine_backup.odin
			os.exit(backup_import_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--inspect-backup" { // machine_backup.odin
			os.exit(backup_inspect_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--apply-worktrees" { // machine_backup.odin
			os.exit(backup_apply_worktrees_cli_main(os.args[i + 1:]))
		}
		if os.args[i] == "--handoff-caps" { // daemon_handoff.odin
			daemon_handoff_print_caps()
			os.exit(0)
		}
	}
	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		switch arg {
		case "--daemon":
			is_daemon = true
		case "--daemon-stop":
			is_daemon_stop = true
		case "--hand-back": // hand_back.odin
			is_hand_back = true
		case "--daemon-status", "--daemon-upgrade", "--force", "--wait", "--daemon-spawn": // daemon_handoff.odin, daemon_launchd.odin
			daemon_cli_flags[arg] = true
		case "--started-by": // daemon_life.odin
			if i + 1 < len(os.args) {
				i += 1
				g_daemon_started_by = os.args[i]
			}
		case "--resume-handoff":
			if i + 1 < len(os.args) {
				i += 1
				g_daemon_resume_handoff = os.args[i]
			}
		case "--tui":
			is_tui = true
		case "--mcp":
			is_mcp = true
		case "--sock":
			if i + 1 < len(os.args) {
				i += 1
				custom_sock = os.args[i]
			}
		case "--state":
			if i + 1 < len(os.args) {
				i += 1
				custom_state = os.args[i]
			}
		}
	}

	sock_path := len(custom_sock) > 0 ? strings.clone(custom_sock) : diri_default_sock_path()
	state_path := len(custom_state) > 0 ? strings.clone(custom_state) : diri_default_state_path()
	log_path := daemon_log_path_for(custom_sock) // daemon_life.odin: a scratch --sock logs next to it
	defer {
		delete(sock_path)
		delete(state_path)
		delete(log_path)
	}

	if is_daemon {
		code := daemon_run(sock_path, state_path)
		delete(sock_path); delete(state_path); delete(log_path)
		os.exit(code)
	}
	if is_hand_back do os.exit(hand_back_main(sock_path, state_path))
	if daemon_cli_flags["--daemon-spawn"] do os.exit(daemon_spawn_cli(sock_path, state_path, log_path))
	if is_daemon_stop || daemon_cli_flags["--daemon-status"] || daemon_cli_flags["--daemon-upgrade"] {
		os.exit(daemon_cli_main(is_daemon_stop, sock_path, state_path, log_path))
	}
	if is_tui {
		code := tui_run(sock_path, state_path, log_path)
		delete(sock_path); delete(state_path); delete(log_path)
		os.exit(code)
	}
	if is_mcp {
		code := mcp_diri_run_stdio(sock_path)
		delete(sock_path); delete(state_path); delete(log_path)
		os.exit(code)
	}

	if odin_copies_yield(len(custom_sock) > 0) do return // odin_copies.odin: the cut-over build already runs
	when ODIN_OS == .Windows do diri_os_warm_gfx() // plat_d3d.cpp: the driver's slow device, made while the app loads
	g_model_acp_later = true // model_catalog.odin: on_after_first_frame looks
	crash_app_launch() // crash_reports.odin; also starts analytics.odin
	app_init()
	ui_view_enable(&g_app, ui_view_default_path())
	g_app.layout_store.path = layout_default_path()
	thread_drafts_init(&g_app, thread_drafts_default_path())
	g_app.d1_rows.path = d1_rows_default_path()
	themes_store_init(themes_default_path()) // ~/.diri-odin/themes.json
	update_note_init() // update_ready.odin: are we back from "Restart"?
	feature_tips_init() // feature_tips.odin: load used/dismissed tips
	project_collapse_load() // project_collapse.odin: which projects are collapsed
	spaces_load() // spaces.odin
	diri1_rest_seed_window() // diri1_import_rest.odin: Diri 1.0's window frame, once, before the window opens
	defer destroy_all_terminals(&g_app)
	defer destroy_all_browsers(&g_app)
	defer destroy_all_phones(&g_app)
	defer destroy_all_notes(&g_app)
	defer diff_picture_shutdown()
	defer changes_close(&g_dv)
	defer plugin_page_destroy_all()
	{
		vbuf: [32]u8
		bbuf: [32]u8
		vn := diri_os_app_version(raw_data(vbuf[:]), i32(len(vbuf)))
		bn := diri_os_app_build(raw_data(bbuf[:]), i32(len(bbuf)))
		updater_init(
			&g_app.updater,
			vn > 0 ? string(vbuf[:vn]) : DEFAULT_APP_VERSION,
			bn > 0 ? string(bbuf[:bn]) : DEFAULT_APP_BUILD,
			DEFAULT_APPCAST_URL,
			diri_os_updater_has_sparkle(),
		)
		desk_updater_init(updater_current_version(&g_app.updater))
		lbuf: [64]u8
		if ln := diri_os_app_build_label(raw_data(lbuf[:]), i32(len(lbuf))); ln > 0 do updater_set_display_label(&g_app.updater, string(lbuf[:ln]))
		voice_init(&g_app.voice)
		computer_use_init(&g_app.computer_use, true)
	}
	daemon_client_init(&g_app.client, sock_path, state_path, log_path)
	g_app.client.on_screen = app_thread_on_screen // whose older messages come first (state_tail.odin)
	defer daemon_client_destroy(&g_app.client)
	defer pocket_tts_shutdown()
	dterm_client_set_daemon_sock(sock_path) // dterm_client.odin: terminals run in the daemon

	// Half-a-bounce startup: instant non-blocking fast-path if daemon is already alive (<= 20ms poll cap),
	// otherwise pre-warm prefs/state locally from disk (<1ms) and spawn+connect daemon right AFTER Frame 0!
	if daemon_client_try_connect_fast(&g_app.client, 20) {
		daemon_client_send_hello(&g_app.client) // daemon_handoff.odin
		diri_os_watch_fd(g_app.client.fd.? or_else -1)
		boot_first_state(&g_app, state_path, true)
	} else {
		boot_first_state(&g_app, state_path, false)
		g_daemon_needs_spawn = true
	}

	when WAVE_DEV do wave_dev_last_chapter(&g_app)
	perf_init()
	width_warm_load() // width_warm.odin: before Frame 0 measures anything
	diri_os_set_after_first_frame_cb(on_after_first_frame, nil)
	diri_os_set_pump_fn(app_daemon_pump) // client_pump.odin: daemon lines between frames
	diri_os_set_term_pump_fn(app_term_pump) // term_pump.odin: hidden terminals between frames
	diri_os_run("Diri", 1080, 720, app_frame)
}

// What Frame 0 draws. A daemon that is up but hasn't answered yet (it hands itself over right after an
// update) must not leave the app in default settings: the saved state is current, the daemon writes
// it on every change, so it stands in until the daemon's own copy replaces it.
boot_first_state :: proc(app: ^App_State, state_path: string, daemon_up: bool) {
	c := &app.client
	if !c.has_state {
		if store_state_load(state_path, &c.state) {
			if !daemon_up do store_state_clear_running(&c.state) // no daemon answered: nothing is running
			c.has_state = true
		} else if !daemon_up && !os.exists(state_path) && !os.exists(fmt.tprintf("%s.unreadable", state_path)) {
			// Nothing saved yet: a true first run, so the welcome plays from Frame 0.
			if !diri1_auto_waits(app) do welcome_open(app, false)
		}
	}
	if !c.has_state do return
	app.daemon_sync_ver = c.roster_version
	app.daemon_stream_ver = c.dirty_version
	sync_app_from_daemon(app)
}

// ── Automated Layout, Resize, Peek & New-Chat Proofs ─────────────────────────

@(test)
test_sidebar_left_right_resize_and_peek :: proc(t: ^testing.T) {
	l := compute_shell_layout(1080, 720, .Left, 280.0, 1.0)
	testing.expect_value(t, l.sidebar_clip_r.w, f32(280.0))
	testing.expect(t, l.sheet_r.x >= l.sidebar_clip_r.w, "inset sheet must sit cleanly beside resized left sidebar")

	r := compute_shell_layout(1080, 720, .Right, 300.0, 1.0)
	testing.expect_value(t, r.sidebar_clip_r.w, f32(300.0))
	testing.expect(t, r.sheet_r.x + r.sheet_r.w <= r.sidebar_clip_r.x, "inset sheet must sit cleanly beside resized right sidebar")

	c := compute_shell_layout(1080, 720, .Left, 244.0, 0.0)
	testing.expect_value(t, c.sidebar_clip_r.w, f32(0))
	testing.expect_value(t, c.sheet_r.w, 1080 - shell_inset() * 2)

	pk := compute_peek_card_rect(1080, 720, .Left, 244.0, 1.0)
	testing.expect_value(t, pk.x, f32(10.0))
	testing.expect_value(t, pk.w, f32(244.0))
}

@(test)
test_home_submit_creates_agent_and_new_chat_resets_home :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.active_agent = -1
	app.beh.focused_id = ID_COMPOSER_INPUT

	submit_prompt(app, "Plan a weekend trip")
	testing.expect_value(t, app.agent_count, 1)
	testing.expect_value(t, app.active_agent, 0)
	testing.expect_value(t, agent_title(&app.agents[0], .EN), "Plan a weekend trip")
	testing.expect_value(t, len(row_offline_msgs(&app.agents[0])), 2)

	start_new_chat_home(app)
	testing.expect_value(t, app.active_agent, -1)
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
}

@(test)
test_sidebar_reorder_projects_sessions_close_and_context_menu :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.group_count = 3
	app.groups[0] = Sidebar_Group{name_len = 1}; app.groups[0].name_buf[0] = 'A'
	app.groups[1] = Sidebar_Group{name_len = 1}; app.groups[1].name_buf[0] = 'B'
	app.groups[2] = Sidebar_Group{name_len = 1}; app.groups[2].name_buf[0] = 'C'

	app.agent_count = 3
	app.agents[0] = Agent_Thread{group = 0, title_len = 2, unread = .Reply}; copy(app.agents[0].title_buf[:2], "s0")
	app.agents[1] = Agent_Thread{group = 0, title_len = 2, turn = .Working}; copy(app.agents[1].title_buf[:2], "s1")
	app.agents[2] = Agent_Thread{group = 2, title_len = 2, unread = .Reply}; copy(app.agents[2].title_buf[:2], "s2")
	app.active_agent = 0

	// 1. Reorder project A (0) -> end (2): order becomes [B, C, A] and every session follows its project!
	reorder_project_group(app, 0, 2)
	testing.expect_value(t, group_label(&app.groups[0], .EN), "B")
	testing.expect_value(t, group_label(&app.groups[1], .EN), "C")
	testing.expect_value(t, group_label(&app.groups[2], .EN), "A")
	testing.expect_value(t, app.agents[0].group, 2)
	testing.expect_value(t, app.agents[1].group, 2)
	testing.expect_value(t, app.agents[2].group, 1)

	// 2. Reorder session s0 after s1 within project A: s1 becomes 0, s0 becomes 1, active_agent follows s0!
	reorder_session_to(app, 0, 1, true)
	testing.expect_value(t, agent_title(&app.agents[0], .EN), "s1")
	testing.expect_value(t, agent_title(&app.agents[1], .EN), "s0")
	testing.expect_value(t, app.active_agent, 1)

	// 3. Context menu for running session s1 (index 0): Stop running, Pin, Close session.
	app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = 0}
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	cnt := build_ctx_menu_items(app, &items)
	testing.expect_value(t, cnt, 3)
	testing.expect_value(t, items[0].action, Ctx_Action.Stop_Run)
	testing.expect_value(t, items[1].action, Ctx_Action.Pin_Session)
	testing.expect_value(t, items[2].action, Ctx_Action.Close_Session)

	// 4. Close session s1 (index 0): s0 shifts to index 0, active_agent shifts cleanly from 1 -> 0!
	close_session_at(app, 0)
	testing.expect_value(t, app.agent_count, 2)
	testing.expect_value(t, agent_title(&app.agents[0], .EN), "s0")
	testing.expect_value(t, app.active_agent, 0)

	// 5. Close active session s0 -> active_agent resets to -1 (Home)
	close_session_at(app, 0)
	testing.expect_value(t, app.agent_count, 1)
	testing.expect_value(t, app.active_agent, -1)
}

@(test)
test_dia_split_tabs_create_sidebar_merge_and_unsplit :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.group_count = 1
	app.groups[0] = Sidebar_Group{name_len = 4}; copy(app.groups[0].name_buf[:4], "anara")

	app.agent_count = 3
	for i in 0 ..< 3 {
		app.agents[i] = Agent_Thread{group = 0, id_len = 2, title_len = 2}
		app.agents[i].id_buf[0] = 't'; app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 's'; app.agents[i].title_buf[1] = u8('0' + i)
	}
	app.active_agent = 0

	// 1. Drop session 1 on RIGHT of active session 0 -> creates split [0 | 1] focused on 1
	testing.expect(t, split_put(app, 1, app.active_agent, .Right, true), "right split must succeed")
	si, pi := find_split_for_agent(app, 1)
	testing.expect(t, si >= 0, "session 1 must belong to split")
	testing.expect_value(t, pi, 1)
	testing.expect_value(t, app.splits[si].pane_count, 2)
	testing.expect_value(t, app.splits[si].panes[0], 0)
	testing.expect_value(t, app.splits[si].panes[1], 1)

	// 2. Every session has a row; the two of the split are listed together.
	sg := compute_sidebar_geom_in_box(app, 0, 52, 244, 0, 720, Rect{0, 0, 244, 720})
	agent_rows := 0
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent do agent_rows += 1
	}
	testing.expect_value(t, agent_rows, 3)
	testing.expect_value(t, sg.sbg.split_n, 1)
	testing.expect_value(t, sg.sbg.splits[0].n, 2)

	// 3. Drop session 2 on LEFT of split -> extends to 3 panes [2 | 0 | 1]
	testing.expect(t, split_put(app, 2, app.active_agent, .Left, true), "left split extends existing split")
	testing.expect_value(t, app.splits[si].pane_count, 3)
	testing.expect_value(t, app.splits[si].panes[0], 2)

	// 4. Remove 2 panes -> dissolves split cleanly when 1 pane remains!
	split_remove_pane(app, si, 0)
	testing.expect_value(t, app.splits[si].pane_count, 2)
	split_remove_pane(app, si, 0)
	testing.expect(t, !app.splits[si].active, "split with < 2 panes must dissolve cleanly")
}

@(test)
test_split_resize_weights_and_undo_redo_close_shortcuts :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.locale = .EN
	app.group_count = 1
	app.groups[0] = Sidebar_Group{name_len = 4}; copy(app.groups[0].name_buf[:4], "diri")
	app.agent_count = 3
	for i in 0 ..< 3 {
		app.agents[i] = Agent_Thread{group = 0, id_len = 2, title_len = 2}
		app.agents[i].id_buf[0] = 't'; app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 's'; app.agents[i].title_buf[1] = u8('0' + i)
	}
	app.active_agent = 0
	testing.expect(t, split_put(app, 1, app.active_agent, .Right, true))
	si, _ := find_split_for_agent(app, 0)
	sheet := Rect{244, 8, 800, 704}

	// 1. Resize divider 0 to 70% left / 30% right and verify pane rects reflect exact proportion!
	split_resize_divider(&app.splits[si], sheet, 0, sheet.x + 560.0)
	split_compute_pane_layout(&app.splits[si], &app.split_vis, sheet, 36.0, 96.0)
	testing.expect(t, app.split_vis.pane_rects[0].w > 540.0 && app.split_vis.pane_rects[0].w < 580.0, "left pane resized to ~70%")
	testing.expect(t, app.split_vis.pane_rects[1].w > 220.0 && app.split_vis.pane_rects[1].w < 260.0, "right pane resized to ~30%")

	// 2. Double-click equal-reset restores 50/50
	split_reset_weights(&app.splits[si])
	split_compute_pane_layout(&app.splits[si], &app.split_vis, sheet, 36.0, 96.0)
	testing.expect_value(t, app.split_vis.pane_rects[0].w, f32(400.0))

	// 3. Close session 2 -> Undo restores it at index 2 & selects it -> Redo closes it again!
	close_session_at(app, 2)
	testing.expect_value(t, app.agent_count, 2)
	testing.expect(t, undo_close_session(app), "undo must restore closed session")
	testing.expect_value(t, app.agent_count, 3)
	testing.expect_value(t, agent_title(&app.agents[2], .EN), "s2")
	testing.expect_value(t, app.active_agent, 2)

	testing.expect(t, redo_close_session(app), "redo must re-close restored session")
	testing.expect_value(t, app.agent_count, 2)

	// 4. ⌘1 / ⌘9 sidebar slot jump works across combined split pill + standalone sessions!
	sg := compute_sidebar_geom_in_box(app, 0, 52, 244, 0, 720, Rect{0, 0, 244, 720})
	select_sidebar_slot(app, &sg, 1)
	testing.expect_value(t, app.new_chat_group, space_chat_draft(0))
	select_sidebar_slot(app, &sg, 2)
	testing.expect(t, app.active_agent == 0 || app.active_agent == 1, "Cmd+2 focuses the split below the Space Agent")
}

@(test)
test_tab_switch_preserves_scroll_position_without_layout_shift :: proc(t: ^testing.T) {
	app := new(App_State)
	defer {
		destroy_all_terminals(app)
		free(app)
	}
	app.locale = .EN
	app.group_count = 1
	app.groups[0] = Sidebar_Group{name_len = 4}; copy(app.groups[0].name_buf[:4], "diri")
	app.agent_count = 2
	for i in 0 ..< 2 {
		app.agents[i] = Agent_Thread{group = 0, id_len = 2, title_len = 2}
		app.agents[i].id_buf[0] = 't'; app.agents[i].id_buf[1] = u8('0' + i)
		app.agents[i].title_buf[0] = 'c'; app.agents[i].title_buf[1] = u8('0' + i)
	}

	// 1. Open Chat 0 and scroll to 342.5pt
	select_agent(app, 0)
	app.chat_scroll.offset = 342.5
	app.chat_scroll.content_h = 2000
	app.chat_follow.mode = Chat_Read{}

	// 2. Switch to Chat 1 (first visit -> its end), then scroll Chat 1 to 128.0pt
	select_agent(app, 1)
	testing.expect_value(t, app.agents[0].saved_scroll_offset, f32(342.5))
	testing.expect(t, app.agents[0].has_saved_scroll, "Chat 0 scroll must be saved on switch")
	testing.expect(t, chat_following(&app.chat_follow), "first visit to Chat 1 starts at bottom")
	app.chat_scroll.offset = 128.0
	app.chat_scroll.content_h = 2000
	app.chat_follow.mode = Chat_Read{}

	// 3. Switch to Home, then back to Chat 0 -> exact 342.5pt restored, not following
	start_new_chat_home(app)
	testing.expect_value(t, app.agents[1].saved_scroll_offset, f32(128.0))
	select_agent(app, 0)
	testing.expect_value(t, app.chat_scroll.offset, f32(342.5))
	testing.expect(t, !chat_following(&app.chat_follow), "returning to Chat 0 must NOT snap to bottom")

	// 4. Switch back to Chat 1 -> exact 128.0pt restored!
	select_agent(app, 1)
	testing.expect_value(t, app.chat_scroll.offset, f32(128.0))
	testing.expect(t, !chat_following(&app.chat_follow), "returning to Chat 1 must NOT snap to bottom")

	// 5. Split Chat 0 + Chat 1 -> BOTH panes inherit their exact saved scroll offsets!
	testing.expect(t, split_put(app, 0, app.active_agent, .Left, true))
	si, _ := find_split_for_agent(app, 0)
	testing.expect_value(t, app.split_vis.pane_scrolls[0].offset, f32(342.5))
	testing.expect_value(t, app.split_vis.pane_scrolls[1].offset, f32(128.0))
	testing.expect(t, !app.split_vis.pane_auto_scroll[0] && !app.split_vis.pane_auto_scroll[1], "split panes keep exact scroll")
	_ = si
}

@(test)
test_window_frame_persistence_json_and_screen_clamping :: proc(t: ^testing.T) {
	// 1. JSON format + parse roundtrip
	buf: [256]u8
	orig := Screen_Rect{x = 240, y = 140, w = 1280, h = 820}
	n := diri_format_window_frame_json(orig, true, false, raw_data(buf[:]), i32(len(buf)))
	testing.expect(t, n > 10, "window JSON serialized")

	parsed: Screen_Rect
	zoomed, fs: bool
	ok := diri_parse_window_frame_json(cstring(raw_data(buf[:])), &parsed, &zoomed, &fs)
	testing.expect(t, ok, "window JSON parsed cleanly")
	testing.expect_value(t, parsed.x, f32(240))
	testing.expect_value(t, parsed.y, f32(140))
	testing.expect_value(t, parsed.w, f32(1280))
	testing.expect_value(t, parsed.h, f32(820))
	testing.expect_value(t, zoomed, true)
	testing.expect_value(t, fs, false)

	// Malformed or degenerate JSON must be rejected cleanly
	testing.expect(t, !diri_parse_window_frame_json("{}", &parsed, &zoomed, &fs))
	testing.expect(t, !diri_parse_window_frame_json(`{"x":0,"y":0,"w":50,"h":50}`, &parsed, &zoomed, &fs))

	// 2. Multi-monitor clamping: window on connected secondary monitor stays there
	screens := [2]Screen_Rect{
		{x = 0, y = 0, w = 1512, h = 944},
		{x = 1512, y = 0, w = 2560, h = 1415},
	}
	on_ext := Screen_Rect{x = 1700, y = 120, w = 1200, h = 800}
	c1 := diri_clamp_window_frame(on_ext, raw_data(screens[:]), 2, 640, 420)
	testing.expect_value(t, c1.x, f32(1700))
	testing.expect_value(t, c1.y, f32(120))
	testing.expect_value(t, c1.w, f32(1200))
	testing.expect_value(t, c1.h, f32(800))

	// 3. Unplugged external monitor: off-screen frame centers safely back onto primary laptop screen!
	primary_only := [1]Screen_Rect{{x = 0, y = 0, w = 1512, h = 944}}
	c2 := diri_clamp_window_frame(on_ext, raw_data(primary_only[:]), 1, 640, 420)
	testing.expect(t, c2.x >= 0 && c2.x + c2.w <= 1512, "unplugged monitor window clamped horizontally onto primary")
	testing.expect(t, c2.y >= 0 && c2.y + c2.h <= 944, "unplugged monitor window clamped vertically onto primary")
	testing.expect_value(t, c2.w, f32(1200))
	testing.expect_value(t, c2.h, f32(800))

	// 4. Oversized window shrinks cleanly to visibleFrame; undersized expands to min_w/min_h
	huge := Screen_Rect{x = -500, y = -300, w = 3000, h = 2000}
	c3 := diri_clamp_window_frame(huge, raw_data(primary_only[:]), 1, 640, 420)
	testing.expect_value(t, c3.x, f32(0))
	testing.expect_value(t, c3.y, f32(0))
	testing.expect_value(t, c3.w, f32(1512))
	testing.expect_value(t, c3.h, f32(944))

	tiny := Screen_Rect{x = 100, y = 100, w = 200, h = 150}
	c4 := diri_clamp_window_frame(tiny, raw_data(primary_only[:]), 1, 640, 420)
	testing.expect_value(t, c4.w, f32(640))
	testing.expect_value(t, c4.h, f32(420))
}

@(test)
test_collapsible_projects_and_no_project_mode :: proc(t: ^testing.T) {
	test_app_wide_lock() // the collapsed list is app-wide state (diri1_rows_tests.odin)
	defer test_app_wide_unlock()
	app := new(App_State)
	defer free(app)

	app.group_count = 1
	copy(app.groups[0].name_buf[:], "anara")
	app.groups[0].name_len = 5
	copy(app.groups[0].path_buf[:], "/tmp/anara")
	app.groups[0].path_len = 10

	// 1 ungrouped ("No project") session + 1 project session
	app.agent_count = 2
	app.agents[0].group = -1
	copy(app.agents[0].title_buf[:], "Quick question")
	app.agents[0].title_len = 14
	app.agents[1].group = 0
	copy(app.agents[1].title_buf[:], "Refactor auth")
	app.agents[1].title_len = 13

	clip := Rect{0, 0, 240, 900}
	// Expanded: Search + New_Chat + Space Agent + ungrouped agent 0 + grouped agent 1
	sg := compute_sidebar_geom_in_box(app, 0, 52, 240, 0, 900, clip)
	testing.expect_value(t, sg.row_count, 5)
	testing.expect_value(t, sg.rows[3].kind, Sidebar_Item_Kind.Agent)
	testing.expect_value(t, sg.rows[3].agent_idx, 0)
	testing.expect_value(t, sg.rows[2].kind, Sidebar_Item_Kind.Space_Chat)
	testing.expect_value(t, sg.rows[4].kind, Sidebar_Item_Kind.Agent)
	testing.expect_value(t, sg.rows[4].agent_idx, 1)

	// Collapse project 0: child hides, ungrouped "No project" session remains visible!
	toggle_project_collapsed(app, 0)
	testing.expect_value(t, app.groups[0].collapsed, true)
	sg2 := compute_sidebar_geom_in_box(app, 0, 52, 240, 0, 900, clip)
	testing.expect_value(t, sg2.row_count, 4)
	testing.expect_value(t, sg2.rows[3].kind, Sidebar_Item_Kind.Agent)
	testing.expect_value(t, sg2.rows[3].agent_idx, 0)

	// Selecting/expanding re-expands project 0 cleanly
	expand_project_if_valid(app, 0)
	testing.expect_value(t, app.groups[0].collapsed, false)
	sg3 := compute_sidebar_geom_in_box(app, 0, 52, 240, 0, 900, clip)
	testing.expect_value(t, sg3.row_count, 5)

	// Project target popover must always offer "No project" first!
	entries: [MAX_PROJECT_TARGETS]Project_Target_Entry
	ec := build_project_target_entries(app, &entries)
	testing.expect(t, ec >= 2, "target menu must contain No project + existing project")
	testing.expect_value(t, entries[0].kind, Project_Target_Kind.No_Project)
	testing.expect_value(t, entries[0].group_idx, -1)
}

@(test)
test_daemon_sync_preserves_pending_terminal_project_groups :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer store_state_destroy(&app.client.state)

	app.onboarding_completed = true
	app.client.has_state = true
	app.client.state.prefs.onboarding_completed = true

	// Initial local state: group 0 = anara, group 1 = dirijor (async Add_Group still in flight!)
	app.group_count = 2
	copy(app.groups[0].name_buf[:], "anara")
	app.groups[0].name_len = 5
	copy(app.groups[0].path_buf[:], "/Users/giga/fun/anara")
	app.groups[0].path_len = 21
	copy(app.groups[1].name_buf[:], "dirijor")
	app.groups[1].name_len = 7
	copy(app.groups[1].path_buf[:], "/Users/giga/fun/dirijor")
	app.groups[1].path_len = 23

	app.agent_count = 1
	app.agents[0] = Agent_Thread{data = Terminal_Data{agent = .Antigravity}, group = 1}
	copy(app.agents[0].title_buf[:], "agy --dangerously-sk ~/f/dirijor")
	app.agents[0].title_len = 32
	copy(app.agents[0].project_path_buf[:], "/Users/giga/fun/dirijor")
	app.agents[0].project_path_len = 23

	// 1. Stale daemon State arrives with ONLY group 0 (anara) before Add_Group(dirijor) echoes!
	append(&app.client.state.groups, Store_Group{name = strings.clone("anara"), path = strings.clone("/Users/giga/fun/anara")})
	sync_app_from_daemon(app)

	// MUST NOT clamp dirijor session into anara (group 0)!
	testing.expect_value(t, app.group_count, 2)
	testing.expect_value(t, app.agent_count, 1)
	testing.expect_value(t, app.agents[0].group, 1)

	// 2. Later daemon State arrives with [anara, huggy, dirijor] -> session remaps cleanly to group 2!
	append(&app.client.state.groups, Store_Group{name = strings.clone("huggy"), path = strings.clone("/Users/giga/fun/huggy")})
	append(&app.client.state.groups, Store_Group{name = strings.clone("dirijor"), path = strings.clone("/Users/giga/fun/dirijor")})
	sync_app_from_daemon(app)

	testing.expect_value(t, app.group_count, 3)
	testing.expect_value(t, app.agents[0].group, 2)
}

@(test)
test_shape_cache_eviction_never_corrupts_widths :: proc(t: ^testing.T) {
	// Force >2,500 distinct strings through g_shape_cache (2048 slots) so evictions occur!
	short_w := measure_text("hi", 14.0, .Regular)
	long_w := measure_text("Anara work recap (Mon/Wed/Fri) long title", 14.0, .Regular)
	testing.expect(t, long_w > short_w * 5.0, "long string must measure wider than short string")

	buf: [64]u8
	for i in 0 ..< 2600 {
		s := fmt.bprintf(buf[:], "word-%d-padding-%d", i, i * 17)
		w := measure_text(s, 14.0, .Regular)
		testing.expect(t, w > short_w * 2.0, "each distinct string must measure accurately under eviction")
	}

	// Re-measure original strings after full cache eviction cycle!
	short_w2 := measure_text("hi", 14.0, .Regular)
	long_w2 := measure_text("Anara work recap (Mon/Wed/Fri) long title", 14.0, .Regular)
	testing.expect(t, abs(short_w2 - short_w) < 0.01, "short width must remain exact after cache eviction")
	testing.expect(t, abs(long_w2 - long_w) < 0.01, "long width must remain exact after cache eviction")
}

@(test)
test_ui_zoom_clamp_and_prefs_persistence :: proc(t: ^testing.T) {
	diri_os_set_ui_zoom(1.20)
	testing.expect(t, abs(diri_os_get_ui_zoom() - 1.20) < 0.001, "zoom 1.20 applied")
	diri_os_set_ui_zoom(2.50)
	testing.expect(t, abs(diri_os_get_ui_zoom() - 1.60) < 0.001, "zoom clamps at 1.60")
	diri_os_set_ui_zoom(0.20)
	testing.expect(t, abs(diri_os_get_ui_zoom() - 0.70) < 0.001, "zoom clamps at 0.70")
	diri_os_set_ui_zoom(1.0)
	testing.expect(t, abs(diri_os_get_ui_zoom() - 1.0) < 0.001, "zoom resets cleanly to 1.0")

	// Roundtrip Store_Prefs.ui_zoom through JSON
	st := Store_State{}
	store_state_init(&st)
	defer store_state_destroy(&st)
	st.prefs.ui_zoom = 1.30
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	store_state_write_json(&sb, &st)

	st2 := Store_State{}
	store_state_init(&st2)
	defer store_state_destroy(&st2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &st2), "state JSON parses")
	testing.expect(t, abs(st2.prefs.ui_zoom - 1.30) < 0.001, "ui_zoom roundtrips cleanly")
}

@(test)
test_close_all_pin_archive_and_drag_autoscroll :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)

	app.group_count = 2
	copy(app.groups[0].name_buf[:], "anara"); app.groups[0].name_len = 5
	copy(app.groups[1].name_buf[:], "dirijor"); app.groups[1].name_len = 7

	app.agent_count = 3
	app.agents[0] = Agent_Thread{group = 0}
	app.agents[1] = Agent_Thread{group = 0}
	app.agents[2] = Agent_Thread{group = 1}
	app.active_agent = 0

	// 1. Pin session 1 -> sorts ABOVE unpinned session 0 in sidebar!
	toggle_pin_session(app, 1)
	testing.expect_value(t, app.agents[1].pinned, true)
	clip := Rect{0, 0, 240, 900}
	sg1 := compute_sidebar_geom_in_box(app, 0, 52, 240, 0, 900, clip)
	// rows: [0]=Search, [1]=New_Chat, [2]=Space Agent, [3]=agent 1 (pinned!), [4]=agent 0, [5]=agent 2
	testing.expect_value(t, sg1.row_count, 6)
	testing.expect_value(t, sg1.rows[3].agent_idx, 1)
	testing.expect_value(t, sg1.rows[2].kind, Sidebar_Item_Kind.Space_Chat)
	testing.expect_value(t, sg1.rows[4].agent_idx, 0)

	// 2. An archived session 1 (older state) -> pin cleared, listed in Closed, which is shut.
	toggle_archive_session(app, 1)
	testing.expect_value(t, app.agents[1].archived, true)
	testing.expect_value(t, app.agents[1].pinned, false)
	sg2 := compute_sidebar_geom_in_box(app, 0, 52, 240, 0, 900, clip)
	testing.expect_value(t, sg2.row_count, 5) // Search, New_Chat, Space_Chat, agent 0, agent 2

	// Opening Closed reveals session 1.
	app.sbg.closed_open = true
	sg3 := compute_sidebar_geom_in_box(app, 0, 52, 240, 0, 900, clip)
	testing.expect_value(t, sg3.row_count, 6)
	testing.expect_value(t, sg3.rows[5].agent_idx, 1)

	// 3. Project context menu includes Close all sessions when project has active sessions!
	app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = 0}
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	ic := build_ctx_menu_items(app, &items)
	has_close_all := false
	for i in 0 ..< ic {
		if items[i].action == .Close_All_Sessions do has_close_all = true
	}
	testing.expect(t, has_close_all, "project context menu must offer Close all sessions")

	// Closing all sessions in project 0 closes non-archived agent 0, preserves archived agent 1 & project 1's agent 2!
	closed := close_all_sessions_in_project(app, 0)
	testing.expect_value(t, closed, 1)
	testing.expect_value(t, app.group_count, 2)
	testing.expect_value(t, app.agent_count, 2)
	testing.expect_value(t, app.active_agent, -1)

	// 4. Drag edge auto-scroll velocity: negative near top, positive near bottom, 0 in middle!
	vp := Rect{0, 50, 240, 600}
	testing.expect(t, drag_edge_autoscroll_velocity(vp, 55.0) < -100.0, "near top edge auto-scrolls up")
	testing.expect(t, drag_edge_autoscroll_velocity(vp, 645.0) > 100.0, "near bottom edge auto-scrolls down")
	testing.expect_value(t, drag_edge_autoscroll_velocity(vp, 350.0), f32(0.0))
}

@(test)
test_composer_attachment_rejects_root_and_parses_paths :: proc(t: ^testing.T) {
	app := new(App_State)
	defer {
		composer_clear_attachments(app)
		delete(app.composer_attachments)
		free(app)
	}

	// Bare "/" (symptom of length/count mismatch) must be rejected cleanly
	testing.expect(t, !composer_add_attachment(app, "/"), "bare root slash must never be attached")
	testing.expect(t, !composer_add_attachment(app, "  /  "), "trimmed root slash must never be attached")
	testing.expect_value(t, len(app.composer_attachments), 0)

	// Newline-separated real paths from clipboard / picker blob must all attach intact
	blob := "/tmp\n/etc/hosts"
	added := composer_attach_files_from_blob(app, blob)
	testing.expect_value(t, added, 2)
	testing.expect_value(t, len(app.composer_attachments), 2)
	testing.expect_value(t, app.composer_attachments[0], "/tmp/") // a folder
	testing.expect_value(t, app.composer_attachments[1], "/etc/hosts")
}

@(test)
test_composer_attachment_allows_up_to_100_files :: proc(t: ^testing.T) {
	dir := fmt.aprintf("%s/../build/test-homes/att-cap-%d", #directory, os.get_pid())
	_ = os.make_directory_all(dir)
	defer {wl_remove_tree(dir); delete(dir)}

	app := new(App_State)
	defer {
		composer_clear_attachments(app)
		delete(app.composer_attachments)
		free(app)
	}

	for i in 0 ..< COMPOSER_MAX_ATTACHMENTS {
		p := fmt.tprintf("%s/f-%03d.txt", dir, i)
		_ = os.write_entire_file(p, transmute([]u8)string("ok"))
		testing.expectf(t, composer_add_attachment(app, p, false), "attachment %d should succeed", i + 1)
	}
	testing.expect_value(t, len(app.composer_attachments), COMPOSER_MAX_ATTACHMENTS)

	extra := fmt.tprintf("%s/f-over.txt", dir)
	_ = os.write_entire_file(extra, transmute([]u8)string("no"))
	testing.expect(t, !composer_add_attachment(app, extra, false), "attachment 101 must be rejected")
	testing.expect_value(t, len(app.composer_attachments), COMPOSER_MAX_ATTACHMENTS)
}
