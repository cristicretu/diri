package diri

// What the welcome keeps: the language of its words, and which sources to bring over (all of
// them; the first line under the new-chat page takes one back, welcome_arrive.odin).

Wl_Choices :: struct {
	locale:    Locale,
	import_on: [Wl_Source]bool,
}

wl_choices_default :: proc() -> Wl_Choices {
	return Wl_Choices{import_on = {.Diri1 = true, .History = true, .T3 = true, .Herdr = true, .Rex = true}}
}
