package diri

// What the welcome asks. Each answer maps onto an existing app setting (wl_apply_live in
// welcome.odin); imports map onto welcome_import.odin.

Wl_Start_In :: enum u8 {
	Chat,
	Terminal,
}

Wl_Cu_Choice :: enum u8 {
	Unset,
	Set_Up,
	Not_Now,
}

Wl_Choices :: struct {
	preset:        Theme_Preset,
	mode:          Theme_Mode,
	custom:        bool, // "Your theme" is chosen
	custom_idx:    int,  // its entry in g_themes; -1 until one exists
	sidebar_right: bool,
	compact:       bool,
	locale:        Locale,
	start_in:      Wl_Start_In,
	computer_use:  Wl_Cu_Choice,
	import_on:     [Wl_Source]bool,
}

wl_choices_default :: proc() -> Wl_Choices {
	return Wl_Choices{mode = .Auto, custom_idx = -1, import_on = {.Diri1 = true, .History = true, .Herdr = true, .Rex = true}}
}
