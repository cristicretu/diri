package diri

// The Settings pages. Adding a page here makes every switch below, and the ones in main.odin
// (compute_settings_geom, the page drawing), fail to compile until the page is in them.

Settings_Tab :: enum {
	General,
	Appearance,
	Usage,
	Events,
	Notifications,
	About, // no page of its own: the version closes out General (settings_simple.odin)
	Hosts,
	Accounts,
	Phone,
	Computer_Use,
	Keyboard,
	Mcp,
	Sandboxes,
	Plugins,
	Help,
}

// Rail position of a page among the ones this system has.
settings_nav_pos :: proc(tab: Settings_Tab) -> int {
	pos := settings_nav_order(tab)
	above := pos
	for t in Settings_Tab do if !settings_tab_here(t) && settings_nav_order(t) < pos do above -= 1
	return above
}

// Whether this system has what the page is for (platform.odin).
settings_tab_here :: proc(tab: Settings_Tab) -> bool {
	#partial switch tab {
	case .Computer_Use: return HAS_COMPUTER_USE
	case .Phone:        return HAS_PHONE
	case .About:        return false
	}
	return true
}

settings_nav_order :: proc(tab: Settings_Tab) -> int {
	switch tab {
	case .General:       return 0
	case .Appearance:    return 1
	case .Computer_Use:  return 2
	case .Usage:         return 3
	case .Accounts:      return 4
	case .Mcp:           return 5
	case .Plugins:       return 6
	case .Events:        return 7
	case .Notifications: return 8
	case .Hosts:         return 9
	case .Sandboxes:     return 10
	case .Phone:         return 11
	case .Keyboard:      return 12
	case .Help:          return 13
	case .About:         return 14
	}
	return 0
}

settings_tab_title :: proc(loc: Locale, tab: Settings_Tab) -> string {
	switch tab {
	case .General:       return tr(loc, .Settings_General)
	case .Appearance:    return tr(loc, .Appearance)
	case .Usage:         return tr(loc, .Settings_Usage)
	case .Events:        return tr(loc, .Settings_Events)
	case .Notifications: return tr(loc, .Settings_Notifications)
	case .About:         return tr(loc, .Settings_About)
	case .Hosts:         return rtr(loc, .Chip) // remote_settings.odin
	case .Accounts:      return atr(loc, .Title) // accounts_view.odin
	case .Phone:         return phone_settings_title(loc) // phone_settings.odin
	case .Computer_Use:  return tr(loc, .Computer_Use) // cua_settings.odin
	case .Keyboard:      return ktr(loc, .Title) // keys_settings.odin
	case .Mcp:           return mtr(loc, .Title) // mcpx_settings.odin
	case .Sandboxes:     return sbtr(loc, .Title) // sandbox_ui.odin
	case .Plugins:       return pltr(loc, .Title) // plugin_settings.odin
	case .Help:          return tr(loc, .Settings_Help) // help_settings.odin
	}
	return ""
}

settings_tab_icon :: proc(dl: ^Draw_List, tab: Settings_Tab, x, y: f32, col: Color) {
	switch tab {
	case .General:       draw_gear_icon(dl, x, y, col)
	case .Appearance:    draw_palette_icon(dl, x, y, col)
	case .Usage:         draw_ui_icon(dl, .Bar_Chart_01, x, y, 13.5, col)
	case .Events:        draw_ui_icon(dl, .Switch_Horizontal_01, x, y, 13.5, col)
	case .Notifications: draw_bell_icon(dl, x, y, col)
	case .About:         draw_info_icon(dl, x, y, col)
	case .Hosts:         draw_ui_icon(dl, .Server, x, y, 13.0, col)
	case .Accounts:      draw_account_icon(dl, x, y, col)
	case .Phone:         draw_phone_icon(dl, x, y, col)
	case .Computer_Use:  draw_ui_icon(dl, .Mouse_Pointer, x, y, 13.0, col)
	case .Keyboard:      draw_ui_icon(dl, .Keyboard, x, y, 13.5, col)
	case .Mcp:           draw_mcp_icon(dl, x, y, col)
	case .Sandboxes:     draw_ui_icon(dl, .Package, x, y, 13.0, col)
	case .Plugins:       draw_ui_icon(dl, .Puzzle, x, y, 13.0, col)
	case .Help:          draw_ui_icon(dl, .Book_Open, x, y, 13.5, col)
	}
}

// Pages whose content scrolls in the pane, under the title.
settings_tab_scrolls :: proc(tab: Settings_Tab) -> bool {
	switch tab {
	case .General, .Appearance, .Computer_Use, .Keyboard, .Mcp, .Sandboxes, .Plugins, .Phone, .Help:
		return true
	case .Hosts:
		return g_rsetup.open // remote_setup.odin
	case .Notifications:
		return HAS_SOUNDS // the sound and voice rows can extend past the bottom
	case .Usage, .Events, .About, .Accounts:
		return false
	}
	return false
}

// ── Input ────────────────────────────────────────────────────────────────────
// A page only has the keys while the dialog is the top overlay: a menu, a font picker or a
// recording opened from it is above it, and takes them first.

settings_on_top :: proc(app: ^App_State) -> bool {
	top, ok := behavior_top_overlay(&app.beh)
	return ok && top.id == ID_SETTINGS_DIALOG && !layer_blocked(app, .Overlays)
}

// The page's fields and, for Esc, what it has open. False: the key goes on to the dialog.
settings_page_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !settings_on_top(app) do return false
	esc := ev.key == .Escape
	switch app.settings_tab {
	case .General:
		if esc && wtc_settings_escape() do return true // worktree_cleanup_ui.odin
		if agent_defaults_settings_key(app, ev) do return true // agent_defaults_ui.odin
		return esc && (agent_defaults_settings_escape(app) || settings_general_escape(app))
	case .Events:
		return settings_events_key(app, ev) || (esc && settings_events_escape(app))
	case .Notifications:
		return notify_settings_key(app, ev.key)
	case .Hosts:
		return remote_setup_key(app, ev) || (esc && remote_settings_escape())
	case .Mcp:
		return mcpx_settings_key(app, ev) || (esc && mcpx_settings_escape(app))
	case .Sandboxes:
		return sandbox_settings_key(app, ev) || (esc && sandbox_settings_escape(app))
	case .Plugins:
		return plugin_settings_key(app, ev) || (esc && plugin_settings_escape(app))
	case .Help:
		return help_settings_key(app, ev)
	case .Phone:
		return phone_settings_key(app, ev)
	case .Appearance, .Usage, .About, .Accounts, .Computer_Use, .Keyboard:
		return false
	}
	return false
}

settings_page_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !settings_on_top(app) do return false
	switch app.settings_tab {
	case .General:
		return agent_defaults_settings_text(app, ev)
	case .Events:
		return settings_events_text(app, ev)
	case .Mcp:
		return mcpx_settings_text(app, ev)
	case .Sandboxes:
		return sandbox_settings_text(app, ev)
	case .Plugins:
		return plugin_settings_text(app, ev)
	case .Hosts:
		return remote_setup_text(app, ev)
	case .Phone:
		return phone_settings_text(app, ev)
	case .Appearance, .Usage, .Notifications, .About, .Accounts, .Computer_Use, .Keyboard, .Help:
		return false
	}
	return false
}

// A press on the page's own controls. False: the dialog's rows and rail look at it.
settings_page_click :: proc(app: ^App_State, x, y: f32) -> bool {
	switch app.settings_tab {
	case .General:
		switch g_set_gen.sub {
		case .None:           return false
		case .Always_Allowed: return perm_settings_click(app, x, y) // approvals_ui.odin
		case .Worktrees:      return wtc_settings_click(app, x, y) // worktree_cleanup_ui.odin
		case .Agents:         return agent_defaults_settings_click(app, x, y) // agent_defaults_ui.odin
		case .Browser:        return browser_settings_click(app, x, y) // browser_cookies.odin
		case .Backup:         return backup_settings_click(app, x, y) // machine_backup_ui.odin
		}
	case .Usage:
		return usage_view_handle_click(&app.usage_view, x, y)
	case .Events:
		return events_view_handle_click(&app.events_view, &app.client, x, y)
	case .Notifications:
		return notify_settings_click(app, x, y) || settings_preview_click(app.locale, app.voice.tts_rate, x, y)
	case .Hosts:
		return remote_settings_click(app, x, y)
	case .Accounts:
		return accounts_settings_click(app, x, y)
	case .Phone:
		return phone_settings_click(app, x, y)
	case .Computer_Use:
		return cua_settings_click(x, y)
	case .Keyboard:
		return keys_settings_click(app, x, y)
	case .Mcp:
		return mcpx_settings_click(app, x, y)
	case .Sandboxes:
		return sandbox_settings_click(app, x, y)
	case .Plugins:
		return plugin_settings_click(app, x, y)
	case .Help:
		return help_settings_click(app, x, y)
	case .Appearance, .About:
		return false
	}
	return false
}
