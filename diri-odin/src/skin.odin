package diri

// First-class extensible OS Skin architecture.
//
// Skins sit cleanly on top of Theme without scattering per-skin conditionals across the UI:
// every visual surface (chrome backdrop, titlebar, buttons, inset text fields, scrollbars,
// indeterminate progress bars, list selections, traffic lights, typography) is described
// declaratively by `Skin_Spec` and rendered through `skin_draw_*` helpers backed by procedural
// shader materials (Kinds 33..36 in shader.metal and plat/quad.shader).
//
// Adding future OS skins (Macintosh System 1, NeXTSTEP):
//   1. Add an enum member to `Skin_Id`
//   2. Add its declarative `Skin_Spec` entry in `SKIN_SPECS` and palette in `skin_apply_theme`
//   3. Add any new shader material variant in Kinds 33..36 if needed.

import "core:math"
import "core:os"
import "core:strings"

Skin_Id :: enum u8 {
	Default        = 0, // Modern Fluid Functionalism
	Mac_OS_X_Aqua  = 1, // Built-in "Pinstripe 02"
	Windows_7_Aero = 2, // Built-in "Glass 09"
	Plugin         = 3, // Loaded dynamically from an installed skin plugin (`skin.json`)
	Classic_95     = 4, // Built-in "Classic 95"
	Linen_06       = 5, // Built-in "Linen 06"
	Blades_05      = 6, // Built-in "Blades 05"
	Cobalt_01      = 7, // Built-in "Cobalt 01" (skin_luna.odin)
}

// Display order in Settings > Appearance > Skin (followed by any installed skin plugins).
SKIN_BUILTIN_ORDER :: [7]Skin_Id{
	.Default,
	.Mac_OS_X_Aqua,
	.Classic_95,
	.Cobalt_01,
	.Windows_7_Aero,
	.Linen_06,
	.Blades_05,
}

Skin_Surface_Material :: enum u8 {
	Flat,           // Standard translucent/solid surface
	Aqua_Pinstripe, // Luminous 4pt-period horizontal white/pale-grey Jaguar pinstripes
	Classic_Bevel,  // Solid classic 3D chrome (#C0C0C0) + horizontal gradient titlebar (#000080 -> #1084D0)
	Aero_Glass,     // Windows 7 DWM frosted sky-blue glass + Explorer navigation/command chrome
	IOS6_Linen,     // Woven linen canvas, graded silver bars, dark-framed popovers
	Blades,         // One coloured panel held between silver blades (skin_blades.odin)
	Luna,           // A blue window with a task pane down its left (skin_luna.odin)
}

Skin_Button_Style :: enum u8 {
	Flat,
	Aqua_Gel,         // Multi-stop glass capsule with top specular cap, bottom caustic & pulse
	Classic_3D_Bevel, // Authentic 2px raised/sunken Win95/98 chiseled 3D button
	Aero_Split,       // Windows 7 2-half glossy split-horizon push button with cyan hover & pulsing default glow
	IOS6_Bezel,       // Recessed bar button: graded face, dark rim, light under its lower edge
	Blades_Gloss,     // Framed button lit from above; the primary one is a round button when it is round
	Luna_Push,        // Pale rounded button, ringed blue when it is the main one and orange when pointed at
}

Skin_Input_Style :: enum u8 {
	Flat,
	Inset_Bevel,    // Pure white recessed well with top/left inner shadow + outer focus halo
	Classic_Sunken, // Crisp 0px square pure-white well with 2px sunken 3D Win95 border
	Aero_Box,       // Crisp 2px-radius recessed white box with asymmetric border shifting icy blue on hover/focus
	IOS6_Field,     // White rounded field with a soft shadow under its top edge
	Blades_Field,   // Pale field sunk into the panel, dark outline, light line when focused
	Luna_Box,       // Square white field in one thin blue-grey line
}

// What a chat message sits on.
Skin_Bubble_Style :: enum u8 {
	Flat,    // The person's messages on a plain rounded fill; replies on the canvas
	Balloon, // Glossy speech balloons with tails, for both sides
}

// What the sidebar's lists look like.
Skin_List_Style :: enum u8 {
	Inset, // Rows float inside the sidebar's margins
	Ruled, // Rows run edge to edge with hairlines between them, under banded section headers
}

Skin_Scrollbar_Style :: enum u8 {
	Overlay,          // Modern slim overlay thumb
	Aqua_Gel_Track,   // Always-visible recessed track + glossy Aqua blue gel thumb capsule
	Classic_3D_Track, // Classic dithered track + raised 3D bevel thumb + square arrow caps
	Aero_Track,       // Always-visible recessed light-silver track + split glossy Aero thumb with grip lines
	Luna_Track,       // Pale track, light-blue thumb with a grip, and a button at each end
}

Skin_Progress_Style :: enum u8 {
	Matrix_Dots,      // Default animated dot pattern
	Aqua_Barber_Pole, // Animated diagonal glossy blue-and-white glass cylinder
	Classic_Blocks,   // Sunken 3D trough with animated marching navy-blue blocks
	Aero_Green_Sweep, // Glossy emerald-green cylinder inside recessed trough with sweeping light highlight
	Blades_Tube,      // Rounded tube with a pale part running through it, in the palette's colours
	Luna_Blocks,      // Green blocks that run through a white tube
}

Skin_Selection_Style :: enum u8 {
	Pill,           // Soft translucent pill highlight
	Full_Row_Gloss, // Saturated OS selection bar with inverted crisp white text
	Classic_Solid,  // Crisp 0px solid OS selection bar (Win95 #000080 navy + white ink)
	Aero_Glass_Row, // Translucent icy-blue Explorer glass selection pill with dark ink & inner white bevel
	Blades_Light,   // Light across the row that fades into the panel, a rule under every row
}

Skin_Traffic_Style :: enum u8 {
	Native_OS,     // Platform default window controls
	Aqua_Orb,      // Classic 2001 glossy red/yellow/green glass orbs with hover symbols
	Classic_Win95, // Classic raised 3D square bevelled [ _ ] [ □ ] [ × ] caption buttons
	Aero_Caption,  // Joined Windows 7 Aero glass Minimize/Maximize + wider Ruby-Red Close capsule
	Blades_Orb,    // Gamepad buttons: red, yellow and green, lettered on hover
	Luna_Caption,  // Two blue tiles and a red one, at the right of the caption on every system
}

Skin_Screensaver_Style :: enum u8 {
	Diri_Ribbon,     // Default: Diri's flying ribbon
	Aqua_Flurry,     // Mac OS X 10.2 Jaguar Flurry luminous swirling streams
	Win95_Mystify,   // Windows 95 Mystify Your Mind bouncing neon wireframes
	Win95_Starfield, // Windows 95 3D Starfield Simulation warp stars
	Win7_Bubbles,    // Windows 7 Aero iridescent floating soap bubbles
}

Skin_Button_Kind :: enum u8 {
	Primary,      // Primary pulsing action (e.g. Send, OK)
	Secondary,    // Clear/white gel button (Stop, Cancel, toolbar controls)
	Select_Cap,   // Clear gel body with blue right-hand popup arrows cap
	Toolbar_Icon, // Subtle chrome icon pill
}

Skin_Spec :: struct {
	id:                  Skin_Id,
	name:                string,
	chrome_material:     Skin_Surface_Material,
	button_style:        Skin_Button_Style,
	input_style:         Skin_Input_Style,
	scrollbar_style:     Skin_Scrollbar_Style,
	progress_style:      Skin_Progress_Style,
	selection_style:     Skin_Selection_Style,
	traffic_style:       Skin_Traffic_Style,
	screensaver:         Skin_Screensaver_Style,
	bubble_style:        Skin_Bubble_Style,
	list_style:          Skin_List_Style,
	centered_titles:     bool, // A pane's title sits in the middle of its bar, in bold
	opaque_window:       bool, // Disables modern frosted translucency / Liquid Glass / composer blur
	owns_palette:        bool, // Skin owns its full OS color palette (hides conflicting Mode/Theme/Tint controls)
	dark:                bool, // Skin uses a dark palette (white/light ink on dark surfaces)
	flush_sheet:         bool, // Flush classic panes separated by 1px dividers (no floating sheet gap)
	always_scrollbars:   bool, // Classic non-overlay always-visible scrollbars when overflowing
	etched_chrome_text:  bool, // Subtle 0 1px 0 white etch under chrome headers
	titlebar_halo:       bool, // Strong soft white DWM Aero glass glow cloud behind dark titlebar text
	pulse_primary_btn:   bool, // Classic breathing/pulsing primary button
	window_frame_px:     f32,  // Outer translucent OS glass frame width (6pt for Windows 7 Aero; 0 otherwise)
	frame_left:          f32,  // Room kept at the window's left and right for a skin's own frame (Blades)
	frame_right:         f32,
	footer_band:         f32,  // Height of the band along the panel's bottom (0 = none)
	sheet_radius:        f32,
	dialog_radius:       f32,
	menu_radius:         f32,
	popover_radius:      f32,
	card_radius:         f32,
	tooltip_radius:      f32,
	input_radius:        f32,
	control_radius:      f32,
	row_radius:          f32,
	group_radius:        f32,
	pane_radius:         f32,
	traffic_orb_diam:    f32,
	idle_logo_alpha:     f32,
	caption_bar_h:       f32, // >0: dedicated classic OS window caption bar above Diri's toolbar row (e.g. 26pt Win95)
	ui_font:             string, // "" = system default; "Lucida Grande" for Aqua; "Segoe UI" for Win7
	title_font:          string, // what Font_Style.Title is set in: a window's caption. "" = ui_font
	pinstripe_hi:        Color,
	pinstripe_lo:        Color,
	selection_top:       Color,
	selection_bot:       Color,
	selection_border:    Color,
	selection_fg:        Color,
	selection_sub_fg:    Color,
	hover_top:           Color,
	hover_bot:           Color,
	hover_border:        Color,
	divider:             Color,
	focus_halo:          Color,
	text_sel_bg:         Color,
	user_bubble_bg:      Color,
	user_bubble_border:  Color,
	reply_bubble_bg:     Color,
	reply_bubble_border: Color,
	section_top:         Color, // Ruled lists: the section headers' band
	section_bot:         Color,
	title_fg:            Color, // Bar titles; zero = the text colour
	chrome_bg:           Color,
	titlebar_left:       Color,
	titlebar_right:      Color,
	danger:              Color, // ink for errors and what removes something, where the usual red is too light
	panel_bg:            Color, // canvas_bg: the panel between the blades, whatever ground a page in it has
	titlebar_fg:         Color,
	bevel_hi:            Color,
	bevel_hi_inner:      Color,
	bevel_lo_inner:      Color,
	bevel_lo:            Color,
	progress_fill:       Color,
	primary_btn_fg:      Color,
	primary_btn_etch:    Color,
}

QUAD_SKIN_SURFACE     :: f32(33.0)
QUAD_SKIN_GEL         :: f32(34.0)
QUAD_SKIN_BARBER_POLE :: f32(35.0)
QUAD_SKIN_INSET_WELL  :: f32(36.0)

@(rodata)
SKIN_SPECS := [Skin_Id]Skin_Spec {
	.Default = {
		id              = .Default,
		name            = "Default",
		chrome_material = .Flat,
		button_style    = .Flat,
		input_style     = .Flat,
		scrollbar_style = .Overlay,
		progress_style  = .Matrix_Dots,
		selection_style = .Pill,
		traffic_style   = .Native_OS,
		sheet_radius    = 14.0,
		dialog_radius   = 16.0,
		menu_radius     = 12.0,
		popover_radius  = 12.0,
		card_radius     = 12.0,
		tooltip_radius  = 7.0,
		input_radius    = 16.0,
		control_radius  = 14.0,
		row_radius      = -1.0, // full pill
		group_radius    = 16.0,
		pane_radius     = 12.0,
		traffic_orb_diam = 12.0,
		idle_logo_alpha = 0.50,
		ui_font         = "",
	},
	.Mac_OS_X_Aqua = {
		id                 = .Mac_OS_X_Aqua,
		name               = "Pinstripe 02",
		chrome_material    = .Aqua_Pinstripe,
		button_style       = .Aqua_Gel,
		input_style        = .Inset_Bevel,
		scrollbar_style    = .Aqua_Gel_Track,
		progress_style     = .Aqua_Barber_Pole,
		selection_style    = .Full_Row_Gloss,
		traffic_style      = .Aqua_Orb,
		screensaver        = .Aqua_Flurry,
		opaque_window      = true,
		owns_palette       = true,
		flush_sheet        = true,
		always_scrollbars  = true,
		etched_chrome_text = true,
		pulse_primary_btn  = true,
		sheet_radius       = 0.0,
		dialog_radius      = 6.0,
		menu_radius        = 3.0,
		popover_radius     = 5.0,
		card_radius        = 5.0,
		tooltip_radius     = 2.0,
		input_radius       = 2.0,
		control_radius     = 14.0,
		row_radius         = 2.0,
		group_radius       = 5.0,
		pane_radius        = 4.0,
		traffic_orb_diam   = 15.5,
		idle_logo_alpha    = 0.95,
		ui_font            = "Lucida Grande",
		// Sampled 1:1 from genuine Mac OS X 10.2 Jaguar PNGs (light #FCFCFC / dark #EFEFF1, ~5% airy milk-glass delta):
		pinstripe_hi       = Color{0xFC / 255.0, 0xFC / 255.0, 0xFC / 255.0, 1.0},
		pinstripe_lo       = Color{0xEF / 255.0, 0xEF / 255.0, 0xF1 / 255.0, 1.0},
		selection_top      = Color{0x52 / 255.0, 0x90 / 255.0, 0xE3 / 255.0, 1.0},
		selection_bot      = Color{0x38 / 255.0, 0x75 / 255.0, 0xD7 / 255.0, 1.0},
		selection_border   = Color{0x2A / 255.0, 0x5E / 255.0, 0xB5 / 255.0, 1.0},
		selection_fg       = Color{1.0, 1.0, 1.0, 1.0},
		selection_sub_fg   = Color{1.0, 1.0, 1.0, 0.84},
		hover_top          = Color{0.22, 0.46, 0.84, 0.14},
		hover_bot          = Color{0.22, 0.46, 0.84, 0.14},
		hover_border       = Color{0.22, 0.46, 0.84, 0.34},
		divider            = Color{0xA1 / 255.0, 0xA1 / 255.0, 0xA1 / 255.0, 1.0},
		focus_halo         = Color{0x6C / 255.0, 0xA6 / 255.0, 0xEB / 255.0, 0.90},
		text_sel_bg        = Color{0xB5 / 255.0, 0xD5 / 255.0, 0xFF / 255.0, 0.85},
		user_bubble_bg     = Color{0xED / 255.0, 0xF4 / 255.0, 0xFC / 255.0, 1.0},
		user_bubble_border = Color{0xBD / 255.0, 0xD2 / 255.0, 0xE8 / 255.0, 1.0},
		primary_btn_fg     = Color{1.0, 1.0, 1.0, 1.0},
		primary_btn_etch   = Color{0.06, 0.20, 0.48, 0.65},
	},
	.Windows_7_Aero = {
		id                 = .Windows_7_Aero,
		name               = "Glass 09",
		chrome_material    = .Aero_Glass,
		button_style       = .Aero_Split,
		input_style        = .Aero_Box,
		scrollbar_style    = .Aero_Track,
		progress_style     = .Aero_Green_Sweep,
		selection_style    = .Aero_Glass_Row,
		traffic_style      = .Aero_Caption,
		screensaver        = .Win7_Bubbles,
		opaque_window      = false, // Keeps real macOS NSVisualEffectView & Metal glass alive like main Diri!
		owns_palette       = true,
		flush_sheet        = false, // Floating workspace sheet surrounded by real translucent Aero Glass!
		always_scrollbars  = true,
		etched_chrome_text = false,
		titlebar_halo      = true,
		pulse_primary_btn  = true,
		window_frame_px    = 0.0,
		sheet_radius       = 6.0,
		dialog_radius      = 6.0,
		menu_radius        = 4.0,
		popover_radius     = 5.0,
		card_radius        = 4.0,
		tooltip_radius     = 3.0,
		input_radius       = 3.0,
		control_radius     = 3.0,
		row_radius         = 3.0,
		group_radius       = 4.0,
		pane_radius        = 4.0,
		traffic_orb_diam   = 18.0,
		idle_logo_alpha    = 0.92,
		ui_font            = "Segoe UI",
		// Exact Windows 7 Aero (2009) optical tokens over real translucent glass:
		pinstripe_hi       = Color{0x45 / 255.0, 0x80 / 255.0, 0xC4 / 255.0, 1.0}, // Aero sky-cobalt glass tint
		pinstripe_lo       = Color{0x96 / 255.0, 0xC6 / 255.0, 0xF0 / 255.0, 1.0}, // Aero frosted sky reflection
		selection_top      = Color{0xE5 / 255.0, 0xF3 / 255.0, 0xFF / 255.0, 1.0},
		selection_bot      = Color{0xC4 / 255.0, 0xDF / 255.0, 0xFA / 255.0, 1.0},
		selection_border   = Color{0x7D / 255.0, 0xA2 / 255.0, 0xCE / 255.0, 1.0},
		selection_fg       = Color{0.0, 0.0, 0.0, 1.0},
		selection_sub_fg   = Color{0x2B / 255.0, 0x3B / 255.0, 0x4E / 255.0, 0.92},
		hover_top          = Color{0x5A / 255.0, 0xA6 / 255.0, 0xEE / 255.0, 0.16},
		hover_bot          = Color{0x38 / 255.0, 0x8E / 255.0, 0xE6 / 255.0, 0.22},
		hover_border       = Color{0x5A / 255.0, 0xA2 / 255.0, 0xDC / 255.0, 0.58},
		divider            = Color{0xC2 / 255.0, 0xCE / 255.0, 0xDC / 255.0, 1.0},
		focus_halo         = Color{0x3C / 255.0, 0x7F / 255.0, 0xB1 / 255.0, 0.95},
		text_sel_bg        = Color{0x33 / 255.0, 0x99 / 255.0, 0xFF / 255.0, 0.32},
		user_bubble_bg     = Color{0xEE / 255.0, 0xF5 / 255.0, 0xFD / 255.0, 1.0},
		user_bubble_border = Color{0xA8 / 255.0, 0xC8 / 255.0, 0xE8 / 255.0, 1.0},
		primary_btn_fg     = Color{0x0A / 255.0, 0x20 / 255.0, 0x3B / 255.0, 1.0},
		primary_btn_etch   = Color{1.0, 1.0, 1.0, 0.78},
	},
	.Plugin = {
		id              = .Default,
		name            = "Default",
		sheet_radius    = 14.0,
		dialog_radius   = 16.0,
		menu_radius     = 12.0,
		popover_radius  = 12.0,
		card_radius     = 12.0,
		tooltip_radius  = 7.0,
		input_radius    = 16.0,
		control_radius  = 14.0,
		row_radius      = -1.0,
		group_radius    = 16.0,
		pane_radius     = 12.0,
		traffic_orb_diam = 12.0,
		idle_logo_alpha = 0.50,
	},
	.Classic_95 = {
		id                 = .Classic_95,
		name               = "Classic 95",
		chrome_material    = .Classic_Bevel,
		button_style       = .Classic_3D_Bevel,
		input_style        = .Classic_Sunken,
		scrollbar_style    = .Classic_3D_Track,
		progress_style     = .Classic_Blocks,
		selection_style    = .Classic_Solid,
		traffic_style      = .Classic_Win95,
		screensaver        = .Win95_Mystify,
		opaque_window      = true,
		owns_palette       = true,
		flush_sheet        = true,
		always_scrollbars  = true,
		etched_chrome_text = false,
		pulse_primary_btn  = false,
		sheet_radius       = 0.0,
		dialog_radius      = 0.0,
		menu_radius        = 0.0,
		popover_radius     = 0.0,
		card_radius        = 0.0,
		tooltip_radius     = 0.0,
		input_radius       = 0.0,
		control_radius     = 0.0,
		row_radius         = 0.0,
		group_radius       = 0.0,
		pane_radius        = 0.0,
		traffic_orb_diam   = 16.0,
		idle_logo_alpha    = 1.0,
		caption_bar_h      = 26.0,
		ui_font            = "Tahoma",
		chrome_bg          = Color{0xC0 / 255.0, 0xC0 / 255.0, 0xC0 / 255.0, 1.0},
		pinstripe_hi       = Color{0xC0 / 255.0, 0xC0 / 255.0, 0xC0 / 255.0, 1.0},
		pinstripe_lo       = Color{0xC0 / 255.0, 0xC0 / 255.0, 0xC0 / 255.0, 1.0},
		titlebar_left      = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		titlebar_right     = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		titlebar_fg        = Color{1.0, 1.0, 1.0, 1.0},
		bevel_hi           = Color{1.0, 1.0, 1.0, 1.0},
		bevel_hi_inner     = Color{0xDF / 255.0, 0xDF / 255.0, 0xDF / 255.0, 1.0},
		bevel_lo_inner     = Color{0x80 / 255.0, 0x80 / 255.0, 0x80 / 255.0, 1.0},
		bevel_lo           = Color{0.0, 0.0, 0.0, 1.0},
		progress_fill      = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		selection_top      = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		selection_bot      = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		selection_border   = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		selection_fg       = Color{1.0, 1.0, 1.0, 1.0},
		selection_sub_fg   = Color{1.0, 1.0, 1.0, 0.84},
		hover_top          = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 0x1F / 255.0},
		hover_bot          = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 0x1F / 255.0},
		hover_border       = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 0.35},
		divider            = Color{0x80 / 255.0, 0x80 / 255.0, 0x80 / 255.0, 1.0},
		focus_halo         = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 1.0},
		text_sel_bg        = Color{0x00 / 255.0, 0x00 / 255.0, 0x80 / 255.0, 0x3A / 255.0},
		user_bubble_bg     = Color{0xE8 / 255.0, 0xE8 / 255.0, 0xE8 / 255.0, 1.0},
		user_bubble_border = Color{0x80 / 255.0, 0x80 / 255.0, 0x80 / 255.0, 1.0},
		primary_btn_fg     = Color{0.0, 0.0, 0.0, 1.0},
	},
	.Linen_06 = {
		id                  = .Linen_06,
		name                = "Linen 06",
		chrome_material     = .IOS6_Linen,
		button_style        = .IOS6_Bezel,
		input_style         = .IOS6_Field,
		scrollbar_style     = .Overlay,
		progress_style      = .Matrix_Dots,
		selection_style     = .Full_Row_Gloss,
		traffic_style       = .Native_OS,
		screensaver         = .Diri_Ribbon,
		bubble_style        = .Balloon,
		list_style          = .Ruled,
		centered_titles     = true,
		opaque_window       = true,
		owns_palette        = true,
		flush_sheet         = true,
		always_scrollbars   = false,
		etched_chrome_text  = true,
		pulse_primary_btn   = false,
		sheet_radius        = 0.0,
		dialog_radius       = 8.0,
		menu_radius         = 6.0,
		popover_radius      = 6.0,
		card_radius         = 8.0,
		tooltip_radius      = 7.0,
		input_radius        = 16.0,
		control_radius      = 5.0,
		row_radius          = 0.0,
		group_radius        = 8.0,
		pane_radius         = 0.0,
		traffic_orb_diam    = 12.0,
		idle_logo_alpha     = 1.0,
		ui_font             = "Helvetica Neue",
		chrome_bg           = Color{1.0, 1.0, 1.0, 1.0},
		pinstripe_hi        = Color{0xF3 / 255.0, 0xF3 / 255.0, 0xF7 / 255.0, 1.0},
		pinstripe_lo        = Color{0xAA / 255.0, 0xAC / 255.0, 0xB9 / 255.0, 1.0},
		selection_top       = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 1.0},
		selection_bot       = Color{0x32 / 255.0, 0x62 / 255.0, 0xE2 / 255.0, 1.0},
		selection_border    = Color{0x32 / 255.0, 0x62 / 255.0, 0xE2 / 255.0, 1.0},
		selection_fg        = Color{1.0, 1.0, 1.0, 1.0},
		selection_sub_fg    = Color{1.0, 1.0, 1.0, 0.84},
		hover_top           = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 0x1F / 255.0},
		hover_bot           = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 0x1F / 255.0},
		hover_border        = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 0.35},
		divider             = Color{0x82 / 255.0, 0x84 / 255.0, 0x91 / 255.0, 1.0},
		focus_halo          = Color{0x6E / 255.0, 0x8F / 255.0, 0xD0 / 255.0, 1.0},
		text_sel_bg         = Color{0x55 / 255.0, 0x8E / 255.0, 0xC3 / 255.0, 0x4D / 255.0},
		user_bubble_bg      = Color{0xA0 / 255.0, 0xC0 / 255.0, 0xFF / 255.0, 1.0},
		user_bubble_border  = Color{0x8A / 255.0, 0x9B / 255.0, 0xC4 / 255.0, 1.0},
		reply_bubble_bg     = Color{0xE9 / 255.0, 0xEA / 255.0, 0xEE / 255.0, 1.0},
		reply_bubble_border = Color{0xA9 / 255.0, 0xAC / 255.0, 0xB4 / 255.0, 1.0},
		section_top         = Color{0x90 / 255.0, 0x9F / 255.0, 0xAA / 255.0, 1.0},
		section_bot         = Color{0xB8 / 255.0, 0xC1 / 255.0, 0xC8 / 255.0, 1.0},
		title_fg            = Color{0x4B / 255.0, 0x52 / 255.0, 0x5B / 255.0, 1.0},
		primary_btn_fg      = Color{1.0, 1.0, 1.0, 1.0},
		primary_btn_etch    = Color{0.06, 0.16, 0.42, 0.65},
	},
	.Blades_05 = {
		id                 = .Blades_05,
		name               = "Blades 05",
		chrome_material    = .Blades,
		button_style       = .Blades_Gloss,
		input_style        = .Blades_Field,
		scrollbar_style    = .Overlay,
		progress_style     = .Blades_Tube,
		selection_style    = .Blades_Light,
		traffic_style      = .Blades_Orb,
		screensaver        = .Aqua_Flurry,
		opaque_window      = true,
		owns_palette       = true,
		dark               = false,
		flush_sheet        = true,
		always_scrollbars  = false,
		etched_chrome_text = false,
		pulse_primary_btn  = false,
		frame_left         = 130.0,
		frame_right        = 36.0,
		footer_band        = 43.0,
		sheet_radius       = 0.0,
		dialog_radius      = 10.0,
		menu_radius        = 7.0,
		popover_radius     = 8.0,
		card_radius        = 8.0,
		tooltip_radius     = 5.0,
		input_radius       = 8.0,
		control_radius     = 7.0,
		row_radius         = 0.0,
		group_radius       = 8.0,
		pane_radius        = 8.0,
		traffic_orb_diam   = 16.0,
		idle_logo_alpha    = 1.0,
		ui_font            = "Monda, Trebuchet MS",
		chrome_bg          = Color{0xE5 / 255.0, 0xE5 / 255.0, 0xE5 / 255.0, 1.0},
		panel_bg           = Color{0x46 / 255.0, 0x99 / 255.0, 0x3B / 255.0, 1.0},
		pinstripe_hi       = Color{0xE5 / 255.0, 0xE5 / 255.0, 0xE5 / 255.0, 1.0},
		pinstripe_lo       = Color{0xD9 / 255.0, 0xD9 / 255.0, 0xD9 / 255.0, 1.0},
		titlebar_left      = Color{0x4D / 255.0, 0x9F / 255.0, 0x42 / 255.0, 1.0},
		titlebar_right     = Color{0x2D / 255.0, 0x6B / 255.0, 0x24 / 255.0, 1.0},
		titlebar_fg        = Color{0xFF / 255.0, 0xFF / 255.0, 0xFF / 255.0, 1.0},
		bevel_hi           = Color{1.0, 1.0, 1.0, 1.0},
		bevel_hi_inner     = Color{0xE9 / 255.0, 0xE9 / 255.0, 0xE9 / 255.0, 1.0},
		bevel_lo_inner     = Color{0xB7 / 255.0, 0xB7 / 255.0, 0xB7 / 255.0, 1.0},
		bevel_lo           = Color{0x6C / 255.0, 0x6C / 255.0, 0x6C / 255.0, 1.0},
		progress_fill      = Color{0xD4 / 255.0, 0xE7 / 255.0, 0xD1 / 255.0, 1.0},
		selection_top      = Color{0xEE / 255.0, 0xF7 / 255.0, 0xEC / 255.0, 1.0},
		selection_bot      = Color{0xD4 / 255.0, 0xE8 / 255.0, 0xD0 / 255.0, 1.0},
		selection_border   = Color{0xD4 / 255.0, 0xE8 / 255.0, 0xD0 / 255.0, 1.0},
		selection_fg       = Color{0x00 / 255.0, 0x15 / 255.0, 0x00 / 255.0, 1.0},
		selection_sub_fg   = Color{0x00 / 255.0, 0x15 / 255.0, 0x00 / 255.0, 0.84},
		hover_top          = Color{0xF4 / 255.0, 0xF4 / 255.0, 0xF4 / 255.0, 0x4D / 255.0},
		hover_bot          = Color{0xF4 / 255.0, 0xF4 / 255.0, 0xF4 / 255.0, 0x4D / 255.0},
		hover_border       = Color{0x4A / 255.0, 0x7C / 255.0, 0x41 / 255.0, 0.60},
		divider            = Color{0x2D / 255.0, 0x6B / 255.0, 0x24 / 255.0, 1.0},
		focus_halo         = Color{0x50 / 255.0, 0xA8 / 255.0, 0x40 / 255.0, 1.0},
		text_sel_bg        = Color{0x65 / 255.0, 0xCE / 255.0, 0x4E / 255.0, 0x73 / 255.0},
		user_bubble_bg     = Color{0xD4 / 255.0, 0xE7 / 255.0, 0xD1 / 255.0, 1.0},
		user_bubble_border = Color{0x39 / 255.0, 0x6E / 255.0, 0x32 / 255.0, 1.0},
		danger             = Color{0xA1 / 255.0, 0x12 / 255.0, 0x18 / 255.0, 1.0},
		primary_btn_fg     = Color{0xFF / 255.0, 0xFF / 255.0, 0xFF / 255.0, 1.0},
	},
	.Cobalt_01 = {
		id                 = .Cobalt_01,
		name               = "Cobalt 01",
		chrome_material    = .Luna,
		button_style       = .Luna_Push,
		input_style        = .Luna_Box,
		scrollbar_style    = .Luna_Track,
		progress_style     = .Luna_Blocks,
		selection_style    = .Classic_Solid,
		traffic_style      = .Luna_Caption,
		screensaver        = .Win95_Mystify,
		opaque_window      = true,
		owns_palette       = true,
		flush_sheet        = true,
		always_scrollbars  = true,
		window_frame_px    = 4.0,
		sheet_radius       = 0.0,
		dialog_radius      = 7.0,
		menu_radius        = 0.0,
		popover_radius     = 0.0,
		card_radius        = 3.0,
		tooltip_radius     = 0.0,
		input_radius       = 0.0,
		control_radius     = 3.0,
		row_radius         = 0.0,
		group_radius       = 0.0,
		pane_radius        = 0.0,
		traffic_orb_diam   = 21.0,
		idle_logo_alpha    = 1.0,
		caption_bar_h      = 30.0,
		ui_font            = "Tahoma",
		title_font         = "Trebuchet MS",
		chrome_bg          = Color{0xEC / 255.0, 0xE9 / 255.0, 0xD8 / 255.0, 1.0},
		pinstripe_hi       = Color{0xF1 / 255.0, 0xF2 / 255.0, 0xEE / 255.0, 1.0},
		pinstripe_lo       = Color{0xED / 255.0, 0xEA / 255.0, 0xDB / 255.0, 1.0},
		titlebar_left      = Color{0x00 / 255.0, 0x54 / 255.0, 0xE3 / 255.0, 1.0},
		titlebar_right     = Color{0x00 / 255.0, 0x54 / 255.0, 0xE3 / 255.0, 1.0},
		titlebar_fg        = Color{1.0, 1.0, 1.0, 1.0},
		bevel_hi           = Color{1.0, 1.0, 1.0, 1.0},
		bevel_hi_inner     = Color{0xF1 / 255.0, 0xEF / 255.0, 0xE2 / 255.0, 1.0},
		bevel_lo_inner     = Color{0xAC / 255.0, 0xA8 / 255.0, 0x99 / 255.0, 1.0},
		bevel_lo           = Color{0x71 / 255.0, 0x6F / 255.0, 0x64 / 255.0, 1.0},
		progress_fill      = Color{0x2E / 255.0, 0xD3 / 255.0, 0x30 / 255.0, 1.0},
		selection_top      = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 1.0},
		selection_bot      = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 1.0},
		selection_border   = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 1.0},
		selection_fg       = Color{1.0, 1.0, 1.0, 1.0},
		selection_sub_fg   = Color{1.0, 1.0, 1.0, 0.90},
		hover_top          = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 0x1F / 255.0},
		hover_bot          = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 0x1F / 255.0},
		hover_border       = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 0.35},
		divider            = Color{0xAC / 255.0, 0xA8 / 255.0, 0x99 / 255.0, 1.0},
		focus_halo         = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 1.0},
		text_sel_bg        = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 0x48 / 255.0},
		user_bubble_bg     = Color{0xEF / 255.0, 0xF3 / 255.0, 0xFF / 255.0, 1.0},
		user_bubble_border = Color{0x9D / 255.0, 0xB4 / 255.0, 0xE6 / 255.0, 1.0},
		danger             = Color{0xC4 / 255.0, 0x1E / 255.0, 0x0C / 255.0, 1.0},
		primary_btn_fg     = Color{0.0, 0.0, 0.0, 1.0},
	},
}

skin_spec :: #force_inline proc(id: Skin_Id) -> Skin_Spec {
	if id == .Plugin {
		if e := skin_plugin_at(g_app.skin_plugin_slot); e != nil do return e.spec
		return SKIN_SPECS[.Default]
	}
	if int(id) < 0 || int(id) >= len(Skin_Id) do return SKIN_SPECS[.Default]
	return SKIN_SPECS[id]
}

active_skin_spec :: #force_inline proc() -> Skin_Spec {
	return app_skin_spec(&g_app)
}

skin_danger :: proc(usual: u32 = 0xEF4444) -> Color {
	if c := active_skin_spec().danger; c[3] > 0.01 do return c
	return rgba_hex(usual)
}

app_skin_spec :: #force_inline proc(app: ^App_State) -> Skin_Spec {
	if app == nil do return SKIN_SPECS[.Default]
	if app.skin == .Plugin {
		if e := skin_plugin_at(app.skin_plugin_slot); e != nil do return e.spec
		return SKIN_SPECS[.Default]
	}
	return skin_spec(app.skin)
}

theme_skin :: #force_inline proc(th: ^Theme) -> Skin_Spec {
	if th == nil do return SKIN_SPECS[.Default]
	if th.skin == .Plugin {
		if e := skin_plugin_at(th.skin_plugin_slot); e != nil do return e.spec
		return SKIN_SPECS[.Default]
	}
	return skin_spec(th.skin)
}

skin_is_classic_selection :: #force_inline proc(th: ^Theme) -> bool {
	st := theme_skin(th).selection_style
	return st == .Full_Row_Gloss || st == .Classic_Solid
}

skin_toolbar_has_dark_bg :: #force_inline proc(th: ^Theme) -> bool {
	sp := theme_skin(th)
	return sp.caption_bar_h <= 0.5 && sp.titlebar_fg[3] > 0.01
}

// A skin in small, to pick it by: its bar over its ground, or its accent on it when the bar has no colour.
skin_draw_swatch :: proc(dl: ^Draw_List, r: Rect, id: Skin_Id, slot: u16, th: ^Theme) {
	sp := themes_skin_spec(id, slot)
	bar, ground := sp.titlebar_left, sp.chrome_bg
	if bar[3] < 0.01 do ground = sp.pinstripe_lo
	if ground[3] < 0.01 do ground = surface_color(th, 3)
	ground[3] = 1
	draw_rect(dl, r, ground, 5)
	if bar[3] >= 0.01 {
		old := clip_push(dl, Rect{r.x, r.y, r.w, r.h * 0.4})
		draw_rect(dl, r, opaque_color(bar), 5)
		dl.clip = old
	} else {
		acc := sp.selection_top[3] > 0.01 ? sp.selection_top : th.primary_bg
		draw_rect(dl, rect_inset(r, r.w * 0.3), opaque_color(acc), 2)
	}
	draw_rect(dl, r, {}, 5, th.border_strong, 1)
}

skin_titlebar_fg :: #force_inline proc(th: ^Theme, fallback: Color) -> Color {
	if skin_toolbar_has_dark_bg(th) do return theme_skin(th).titlebar_fg
	return fallback
}

skin_caption_bar_h :: #force_inline proc() -> f32 {
	return active_skin_spec().caption_bar_h
}

skin_name :: proc(id: Skin_Id) -> string {
	return skin_spec(id).name
}

skin_is_opaque :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).opaque_window
}

skin_is_active_opaque :: #force_inline proc() -> bool {
	return skin_spec(g_app.skin).opaque_window
}

skin_flush_sheet :: #force_inline proc() -> bool {
	return skin_spec(g_app.skin).flush_sheet
}

// Outer translucent OS glass frame margin (6pt for Windows 7 Aero; 0 otherwise).
skin_window_frame_px :: #force_inline proc() -> f32 {
	return skin_spec(g_app.skin).window_frame_px
}

skin_has_glass_frame :: #force_inline proc(th: ^Theme) -> bool {
	sp := theme_skin(th)
	return sp.window_frame_px > 0.5 && sp.chrome_material == .Aero_Glass
}

// Width of the classic non-overlay scrollbar track reserved on the right edge (0 for overlay skins).
skin_scrollbar_gutter :: #force_inline proc() -> f32 {
	sp := skin_spec(g_app.skin)
	if !sp.always_scrollbars do return 0
	return sp.scrollbar_style == .Luna_Track ? LUNA_BAR_W : 15.0
}

skin_sheet_radius :: #force_inline proc(th: ^Theme) -> f32 {
	return theme_skin(th).sheet_radius
}

// Universal skin-resolved corner radius for any surface elevation level (0..7).
// Every menu, popover, card, dialog, and sheet automatically adapts to the active OS skin.
skin_surface_radius :: #force_inline proc(th: ^Theme, level: int, fallback: f32) -> f32 {
	sp := theme_skin(th)
	if sp.id == .Default do return fallback
	switch level {
	case 1: return sp.sheet_radius
	case 2: return min(fallback, sp.card_radius)
	case 3: return min(fallback, sp.popover_radius)
	case 4: return min(fallback, sp.menu_radius)
	case 5: return sp.dialog_radius
	}
	return min(fallback, sp.popover_radius)
}

skin_input_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.input_style != .Flat ? min(fallback, sp.input_radius) : fallback
}

skin_row_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.row_radius >= 0 ? sp.row_radius : fallback
}

skin_group_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.id != .Default ? min(fallback, sp.group_radius) : fallback
}

skin_pane_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.id != .Default ? min(fallback, sp.pane_radius) : fallback
}

skin_tooltip_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	return sp.id != .Default ? sp.tooltip_radius : fallback
}

// Optional environment override for testing, screenshots, and recording (`DIRI_SKIN=aqua`).
// Applied only on initial boot so the user can still switch skins live in Settings > Appearance.
@(private = "file")
g_skin_env_boot_done := false
@(private = "file")
g_skin_user_overrode := false

skin_mark_user_chosen :: proc() {
	g_skin_user_overrode = true
	g_skin_env_boot_done = true
}

skin_apply_env_once :: proc(app: ^App_State, force_boot: bool = false) {
	when !ODIN_TEST {
		if g_skin_user_overrode do return
		if !force_boot && g_skin_env_boot_done do return
		g_skin_env_boot_done = true
		raw := os.get_env("DIRI_SKIN", context.temp_allocator)
		if len(raw) == 0 do return
		if env_skin, has_env := skin_parse_name(raw); has_env {
			app.skin = env_skin
			app.skin_plugin_len = 0
			app.skin_plugin_slot = 0
			return
		}
		skin_plugins_sync()
		if slot, ok := skin_plugin_find(raw); ok {
			if e := skin_plugin_at(slot); e != nil {
				app.skin = .Plugin
				app.skin_plugin_slot = slot
				app.skin_plugin_len = copy(app.skin_plugin_buf[:], e.plugin_id)
			}
		}
	}
}

skin_from_env :: proc() -> (Skin_Id, bool) {
	raw := os.get_env("DIRI_SKIN", context.temp_allocator)
	if len(raw) == 0 do return .Default, false
	return skin_parse_name(raw)
}

skin_parse_name :: proc(raw: string) -> (Skin_Id, bool) {
	s := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	switch s {
	case "default", "modern", "fluid", "0":
		return .Default, true
	case "pinstripe", "pinstripe_02", "pinstripe-02", "pinstripe 02", "aqua", "macosx", "mac_os_x_aqua", "mac-os-x-aqua", "jaguar", "cheetah", "1":
		return .Mac_OS_X_Aqua, true
	case "glass", "glass_09", "glass-09", "glass 09", "win7", "aero", "windows7", "windows_7", "windows_7_aero", "windows-7-aero", "win7_aero", "win7-aero", "2":
		return .Windows_7_Aero, true
	case "classic", "classic_95", "classic-95", "classic 95", "win95", "win98", "windows95", "windows98", "windows-95", "windows-95-classic", "windows_95_classic", "4":
		return .Classic_95, true
	case "linen", "linen_06", "linen-06", "linen 06", "ios6", "ios-6", "ios_6", "5":
		return .Linen_06, true
	case "blades", "blades_05", "blades-05", "blades 05", "xbox360", "xbox-360", "xbox_360", "6":
		return .Blades_05, true
	case "cobalt", "cobalt_01", "cobalt-01", "cobalt 01", "xp", "winxp", "windowsxp", "windows-xp", "windows_xp", "windows xp", "luna", "7":
		return .Cobalt_01, true
	}
	return .Default, false
}

// Applies an OS skin's authentic palette & tokens onto a Theme (additive over theme_light/dark).
skin_apply_theme :: proc(th: ^Theme, id: Skin_Id) {
	th.skin = id
	if id == .Default do return
	sp := skin_spec(id)
	switch id {
	case .Default, .Plugin:
		return
	case .Mac_OS_X_Aqua:
		th.dark = false
		th.custom = true
		th.grain = 0
		// Crisp opaque 2001 Jaguar balance: luminous pinstripe chrome + pure white reading canvas.
		th.surfaces = {
			0 = rgba_hex(0xEFEFEF, 1.0), // Window frame / sidebar chrome (pinstriped by shader)
			1 = rgba_hex(0xFFFFFF, 1.0), // Crisp pure-white reading canvas
			2 = rgba_hex(0xF5F7FA, 1.0), // Subtle recessed code blocks / wells
			3 = rgba_hex(0xFFFFFF, 1.0), // Floating peek / inputs / cards
			4 = rgba_hex(0xFFFFFF, 0.99), // Menus / popovers (crisp white Aqua menu)
			5 = rgba_hex(0xEFEFEF, 1.0), // Dialogs / Settings (pinstriped by shader)
			6 = rgba_hex(0xFFFFFF, 1.0),
			7 = rgba_hex(0xFFFFFF, 1.0),
		}
		th.border         = rgba_hex(0xB8B8B8)
		th.border_strong  = rgba_hex(0x888888)
		th.hover_fill     = Color{0.22, 0.46, 0.84, 0.11}
		th.active_fill    = sp.selection_bot
		th.pressed_fill   = Color{0.22, 0.46, 0.84, 0.22}
		th.text           = rgba_hex(0x000000)
		th.text_secondary = rgba_hex(0x2B2B2B)
		th.text_muted     = rgba_hex(0x5E5E5E)
		th.primary_bg     = rgba_hex(0x2B72D6)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0, 0, 0, 0.22}
		th.tooltip_bg     = rgba_hex(0xFFFFD8) // Classic Mac OS X pale buttercream yellow tooltip!
		th.tooltip_fg     = rgba_hex(0x000000)
		th.status_active  = rgba_hex(0x2EA043)
		th.status_waiting = rgba_hex(0xD9820B)
		th.status_ready   = rgba_hex(0x6E6E73)
		// Authentic Aqua text selection (#B5D5FF) & high-contrast syntax colors on light code wells
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = rgba_hex(0x1655B8),
			.Kw             = rgba_hex(0x7C218C),
			.Str            = rgba_hex(0xA31515),
			.Num            = rgba_hex(0x1C00CF),
			.Typ            = rgba_hex(0x1B5E8A),
			.Fn             = rgba_hex(0x2E5D2B),
			.Tag            = rgba_hex(0x881280),
		}
		// Classic Mac OS X Terminal.app light palette (crisp ink on white)
		th.term_ansi = {
			0x000000, 0x990000, 0x008800, 0x996600, 0x0000B2, 0x990099, 0x008899, 0xBFBFBF,
			0x666666, 0xD92B2B, 0x00A600, 0xB27D00, 0x1E5FD9, 0xCC00CC, 0x00A6B2, 0x222222,
		}
	case .Windows_7_Aero:
		th.dark = false
		th.custom = true
		th.grain = 0
		// Authentic Windows 7 Aero glass layered directly onto main Diri's real macOS NSVisualEffectView
		// behind-window blur (NSVisualEffectMaterialSidebar) + floating workspace sheet:
		// Pure 16% Aero sky-blue glass tint over 84% real live OS behind-window frosted glass (zero fake stripes!).
		glass_tint_a: f32 = 1.0
		when ODIN_OS == .Darwin {
			glass_tint_a = 0.16
		}
		th.surfaces = {
			0 = Color{0x74 / 255.0, 0xB8 / 255.0, 0xF0 / 255.0, glass_tint_a}, // Real NSVisualEffectView behind-window Aero Glass
			1 = rgba_hex(0xFFFFFF, 0.96), // Crisp floating workspace sheet over real Aero Glass
			2 = rgba_hex(0xF6F8FC, 0.98), // Subtle recessed code blocks / wells
			3 = rgba_hex(0xFFFFFF, 0.96), // Floating peek / inputs / cards
			4 = rgba_hex(0xF0F0F0, 0.99), // Exact 7.css --w7-surface (#F0F0F0) menus & popovers
			5 = rgba_hex(0xF0F0F0, 1.0),  // Settings dialog: 100% opaque so background never bleeds through
			6 = rgba_hex(0xFFFFFF, 0.98),
			7 = rgba_hex(0xFFFFFF, 0.99),
		}
		th.border         = rgba_hex(0xC6D2E0)
		th.border_strong  = rgba_hex(0x8E8F8F)
		th.hover_fill     = Color{0x38 / 255.0, 0x8E / 255.0, 0xE6 / 255.0, 0.14}
		th.active_fill    = sp.selection_bot
		th.pressed_fill   = Color{0x38 / 255.0, 0x8E / 255.0, 0xE6 / 255.0, 0.24}
		th.text           = rgba_hex(0x000000)
		th.text_secondary = rgba_hex(0x1E2630)
		th.text_muted     = rgba_hex(0x525F6E)
		th.primary_bg     = rgba_hex(0x3399FF)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0.02, 0.06, 0.12, 0.26}
		th.tooltip_bg     = rgba_hex(0xF3F5FA)
		th.tooltip_fg     = rgba_hex(0x000000)
		th.status_active  = rgba_hex(0x0BD82C)
		th.status_waiting = rgba_hex(0xE6DF1B)
		th.status_ready   = rgba_hex(0x5E6873)
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = rgba_hex(0x0066CC),
			.Kw             = rgba_hex(0x0000FF),
			.Str            = rgba_hex(0xA31515),
			.Num            = rgba_hex(0x098658),
			.Typ            = rgba_hex(0x2B91AF),
			.Fn             = rgba_hex(0x2B547E),
			.Tag            = rgba_hex(0x800000),
		}
		th.term_ansi = {
			0x000000, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xC0C0C0,
			0x606060, 0xCC0000, 0x06B025, 0xB58900, 0x0066CC, 0xA020F0, 0x008B8B, 0x1E1E1E,
		}
	case .Classic_95:
		th.dark = false
		th.custom = true
		th.grain = 0
		th.surfaces = {
			0 = rgba_hex(0xC0C0C0, 1.0),
			1 = rgba_hex(0xFFFFFF, 1.0),
			2 = rgba_hex(0xF4F4F4, 1.0),
			3 = rgba_hex(0xC0C0C0, 1.0),
			4 = rgba_hex(0xC0C0C0, 1.0),
			5 = rgba_hex(0xC0C0C0, 1.0),
			6 = rgba_hex(0xC0C0C0, 1.0),
			7 = rgba_hex(0xC0C0C0, 1.0),
		}
		th.border         = rgba_hex(0x808080)
		th.border_strong  = rgba_hex(0x000000)
		th.hover_fill     = Color{0.0, 0.0, 0x80 / 255.0, 0x1F / 255.0}
		th.active_fill    = sp.selection_bot
		th.pressed_fill   = Color{0.0, 0.0, 0x80 / 255.0, 0x33 / 255.0}
		th.text           = rgba_hex(0x000000)
		th.text_secondary = rgba_hex(0x1A1A1A)
		th.text_muted     = rgba_hex(0x4B4B4B)
		th.primary_bg     = rgba_hex(0x000080)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0, 0, 0, 0.28}
		th.tooltip_bg     = rgba_hex(0xFFFFE1)
		th.tooltip_fg     = rgba_hex(0x000000)
		th.status_active  = rgba_hex(0x008000)
		th.status_waiting = rgba_hex(0x9A6700)
		th.status_ready   = rgba_hex(0x555555)
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = rgba_hex(0x0000EE),
			.Kw             = rgba_hex(0x000080),
			.Str            = rgba_hex(0x800000),
			.Num            = rgba_hex(0x008080),
			.Typ            = rgba_hex(0x006666),
			.Fn             = rgba_hex(0x004080),
			.Tag            = rgba_hex(0x800080),
		}
		th.term_ansi = {
			0x000000, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xC0C0C0,
			0x808080, 0xFF0000, 0x00FF00, 0xFFFF00, 0x0000FF, 0xFF00FF, 0x00FFFF, 0xFFFFFF,
		}
	case .Linen_06:
		th.dark = false
		th.custom = true
		th.grain = 0
		th.surfaces = {
			0 = rgba_hex(0xFFFFFF, 1.0),
			1 = rgba_hex(0xD5D9E4, 1.0),
			2 = rgba_hex(0xF7F7F7, 1.0),
			3 = rgba_hex(0xFFFFFF, 1.0),
			4 = rgba_hex(0xFFFFFF, 1.0),
			5 = rgba_hex(0xDFE1E8, 1.0),
			6 = rgba_hex(0xFFFFFF, 1.0),
			7 = rgba_hex(0xFFFFFF, 1.0),
		}
		th.border         = rgba_hex(0xC8CBD3)
		th.border_strong  = rgba_hex(0x8A8D97)
		th.hover_fill     = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 0x1F / 255.0}
		th.active_fill    = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 0x38 / 255.0}
		th.pressed_fill   = Color{0x4F / 255.0, 0x8A / 255.0, 0xF2 / 255.0, 0x38 / 255.0}
		th.text           = rgba_hex(0x000000)
		th.text_secondary = rgba_hex(0x313131)
		th.text_muted     = rgba_hex(0x51545B)
		th.primary_bg     = rgba_hex(0x2260DD)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0, 0, 0, 0.28}
		th.tooltip_bg     = rgba_hex(0x161616)
		th.tooltip_fg     = rgba_hex(0xFFFFFF)
		th.status_active  = rgba_hex(0x007400)
		th.status_waiting = rgba_hex(0xAC5944)
		th.status_ready   = rgba_hex(0x5E6168)
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = rgba_hex(0x2F5BC4),
			.Kw             = rgba_hex(0xAA0D91),
			.Str            = rgba_hex(0xC41A16),
			.Num            = rgba_hex(0x1C00CF),
			.Typ            = rgba_hex(0x5C2699),
			.Fn             = rgba_hex(0x26474B),
			.Tag            = rgba_hex(0x643820),
		}
		th.term_ansi = {
			0x000000, 0xC01216, 0x024E10, 0x643820, 0x385487, 0x5C2699, 0x26474B, 0x5E6168,
			0x6C6C6C, 0xC41A16, 0x007400, 0xAC5944, 0x2F5BC4, 0xAA0D91, 0x3F6E74, 0x1C1C1C,
		}
	case .Blades_05:
		th.dark = false
		th.custom = true
		th.grain = 0
		th.surfaces = {
			0 = rgba_hex(0xE5E5E5, 1.0),
			1 = rgba_hex(0x46993B, 1.0),
			2 = rgba_hex(0xD4E7D1, 1.0),
			3 = rgba_hex(0xDFECDC, 1.0),
			4 = rgba_hex(0xCBE2C8, 1.0),
			5 = rgba_hex(0xD4E7D1, 1.0),
			6 = rgba_hex(0xDFECDC, 1.0),
			7 = rgba_hex(0xDFECDC, 1.0),
		}
		th.border         = rgba_hex(0x4A7C41)
		th.border_strong  = rgba_hex(0x3F7036)
		th.hover_fill     = Color{0xF4 / 255.0, 0xF4 / 255.0, 0xF4 / 255.0, 0x4D / 255.0}
		th.active_fill    = sp.selection_bot
		th.pressed_fill   = Color{0xF4 / 255.0, 0xF4 / 255.0, 0xF4 / 255.0, 0x80 / 255.0}
		th.text           = rgba_hex(0x001500)
		th.text_secondary = rgba_hex(0x041C02)
		th.text_muted     = rgba_hex(0x163612)
		th.primary_bg     = rgba_hex(0x44A834)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0, 0, 0, 0.28}
		th.tooltip_bg     = rgba_hex(0x223620)
		th.tooltip_fg     = rgba_hex(0xF5F5F5)
		th.status_active  = rgba_hex(0x2C5E21)
		th.status_waiting = rgba_hex(0x6E4503)
		th.status_ready   = rgba_hex(0x0D5384)
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = rgba_hex(0x002052),
			.Kw             = rgba_hex(0x593C8C),
			.Str            = rgba_hex(0x7B4312),
			.Num            = rgba_hex(0xA11218),
			.Typ            = rgba_hex(0x0D5384),
			.Fn             = rgba_hex(0x24511A),
			.Tag            = rgba_hex(0x6E4C04),
		}
		th.term_ansi = {
			0x001500, 0xB40E1C, 0x386A2F, 0x875307, 0x0D5C9E, 0x734AA8, 0x2B5E7D, 0x665C65,
			0x595959, 0xB00D22, 0x3D6936, 0x8B5028, 0x306090, 0x634792, 0x105D89, 0x363638,
		}
	case .Cobalt_01:
		th.dark = false
		th.custom = true
		th.grain = 0
		th.surfaces = {
			0 = LUNA_FACE,
			1 = rgba_hex(0xFFFFFF, 1.0),
			2 = rgba_hex(0xF7F6F0, 1.0),
			3 = rgba_hex(0xFFFFFF, 1.0),
			4 = rgba_hex(0xFFFFFF, 1.0),
			5 = LUNA_FACE,
			6 = rgba_hex(0xFFFFFF, 1.0),
			7 = rgba_hex(0xFFFFFF, 1.0),
		}
		th.border         = rgba_hex(0xD0CDBE)
		th.border_strong  = LUNA_SHADE
		th.hover_fill     = sp.hover_bot
		th.active_fill    = sp.selection_bot
		th.pressed_fill   = Color{0x31 / 255.0, 0x6A / 255.0, 0xC5 / 255.0, 0x38 / 255.0}
		th.text           = rgba_hex(0x000000)
		th.text_secondary = rgba_hex(0x1F1F1F)
		th.text_muted     = rgba_hex(0x5A594F)
		th.primary_bg     = rgba_hex(0x316AC5)
		th.primary_fg     = rgba_hex(0xFFFFFF)
		th.focus_ring     = sp.focus_halo
		th.backdrop       = Color{0, 0, 0, 0.28}
		th.tooltip_bg     = rgba_hex(0xFFFFE1)
		th.tooltip_fg     = rgba_hex(0x000000)
		th.status_active  = rgba_hex(0x187818)
		th.status_waiting = rgba_hex(0x9A5700)
		th.status_ready   = rgba_hex(0x4A5F99)
		th.tok = {
			.Selection      = sp.text_sel_bg,
			.Term_Selection = sp.text_sel_bg,
			.Link           = LUNA_LINK,
			.Kw             = rgba_hex(0x0000FF),
			.Str            = rgba_hex(0xA31515),
			.Num            = rgba_hex(0x0B6E4A),
			.Typ            = rgba_hex(0x1F6F88),
			.Fn             = rgba_hex(0x7A3E00),
			.Tag            = rgba_hex(0x800000),
		}
		th.term_ansi = {
			0x000000, 0x800000, 0x007A00, 0x7A6A00, 0x000080, 0x800080, 0x007A7A, 0x6E6E6E,
			0x606060, 0xD00000, 0x0A7F0A, 0x946200, 0x0046D5, 0xB000B0, 0x007E8C, 0x1E1E1E,
		}
	}
}

@(private = "file")
BLADES_FONT_REGULAR := #load("../assets/fonts/Monda-Regular.ttf")
@(private = "file")
BLADES_FONT_BOLD := #load("../assets/fonts/Monda-Bold.ttf")
@(private = "file")
g_blades_fonts_loaded := false

skin_ensure_blades_fonts :: proc() {
	if g_blades_fonts_loaded do return
	g_blades_fonts_loaded = true
	_ = diri_os_add_ui_font(raw_data(BLADES_FONT_REGULAR), i32(len(BLADES_FONT_REGULAR)))
	_ = diri_os_add_ui_font(raw_data(BLADES_FONT_BOLD), i32(len(BLADES_FONT_BOLD)))
}

@(private = "file")
g_synced_skin_font: [128]u8
@(private = "file")
g_synced_skin_font_len: int
@(private = "file")
g_synced_skin_custom_tl := false
@(private = "file")
g_synced_skin_hide_tl := false
@(private = "file")
g_synced_skin_init := false

@(private = "file")
g_synced_bubble: Skin_Bubble_Style

// What diri_os_set_ui_font takes: the interface's families, then after a semicolon those of its titles.
skin_font_families :: proc(sp: Skin_Spec) -> string {
	pick :: proc(families: string) -> string {
		when ODIN_OS == .Darwin do return families
		else do return strings.trim_space(families[strings.last_index_byte(families, ',') + 1:]) // one family there: the last, which is the one most likely installed
	}
	if len(sp.title_font) == 0 do return pick(sp.ui_font)
	return strings.concatenate({pick(sp.ui_font), ";", pick(sp.title_font)}, context.temp_allocator)
}

// Pushes skin-level platform state (UI font, custom/hidden traffic lights) only on change.
skin_sync_platform :: proc(sp: Skin_Spec) {
	if g_synced_bubble != sp.bubble_style { // a reply on a balloon is taller: measure the chats again
		g_synced_bubble = sp.bubble_style
		chat_height_ui_rev_bump()
	}
	want_hide := sp.caption_bar_h > 0.5
	want_tl := !want_hide && sp.traffic_style != .Native_OS
	families := skin_font_families(sp)
	same_font := string(g_synced_skin_font[:g_synced_skin_font_len]) == families
	if g_synced_skin_init && same_font && g_synced_skin_custom_tl == want_tl && g_synced_skin_hide_tl == want_hide do return
	g_synced_skin_font_len = copy(g_synced_skin_font[:], families)
	g_synced_skin_custom_tl = want_tl
	g_synced_skin_hide_tl = want_hide
	g_synced_skin_init = true
	if !same_font do ui_font_gen_bump()
	when !ODIN_TEST {
		if sp.id == .Blades_05 do skin_ensure_blades_fonts()
		cfont := strings.clone_to_cstring(families, context.temp_allocator)
		diri_os_set_ui_font(cfont)
		diri_os_set_hide_traffic_lights(want_hide)
		diri_os_set_custom_traffic_lights(want_tl)
	}
}

// ── Procedural Skin Drawing Primitives ───────────────────────────────────────

// iOS 6 materials: `ios6_shade` in shader.metal and plat/quad.shader, picked by uv.x.
IOS6_LINEN   :: f32(20.0)
IOS6_BAR     :: f32(21.0)
IOS6_BUTTON  :: f32(22.0)
IOS6_TRACK   :: f32(23.0)
IOS6_BALLOON :: f32(24.0)
IOS6_ALERT   :: f32(25.0)
IOS6_WEAVE   :: f32(0.017) // how far a thread strays from the cloth's colour
IOS6_TAIL    :: f32(8.0)   // room beside a balloon for its tail
IOS6_FACE_HI :: Color{0xFD / 255.0, 0xFD / 255.0, 0xFE / 255.0, 1.0}
IOS6_FACE_LO :: Color{0xD2 / 255.0, 0xD4 / 255.0, 0xDB / 255.0, 1.0}

skin_draw_ios6 :: proc(dl: ^Draw_List, r: Rect, mode, param: f32, hi, lo: Color, radius: f32 = 0, amount: f32 = 0) {
	if r.w <= 0 || r.h <= 0 do return
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = hi[0], g = hi[1], b = hi[2], a = hi[3],
		border_r = lo[0], border_g = lo[1], border_b = lo[2], border_a = lo[3],
		corner_radius = radius,
		border_width = amount,
		shadow_blur = mode == IOS6_BALLOON ? IOS6_TAIL : 0,
		kind = mode == IOS6_BALLOON ? QUAD_SKIN_INSET_WELL : QUAD_SKIN_SURFACE,
		u0 = mode, v0 = param, u1 = mode, v1 = param,
	})
}

// The iPad's popover: a dark glossy frame around a plain page. The frame is outside `r`, so the
// content keeps its layout.
@(private = "file")
skin_draw_ios6_popover :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, level: int, rad, alpha: f32) {
	f := rect_inset(r, -5.0)
	draw_shadow(dl, f, rad + 4.0, 16.0, 7.0, Color{0, 0, 0, 0.42 * alpha})
	skin_draw_ios6(dl, f, IOS6_BUTTON, 0, rgba_hex(0x59627A, 0.97 * alpha), rgba_hex(0x111A2E, 0.97 * alpha), rad + 4.0)
	bg := surface_color(th, level)
	bg[3] *= alpha
	draw_rect(dl, r, bg, rad, Color{0, 0, 0, 0.55 * alpha}, 1.0)
}

skin_has_balloons :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).bubble_style == .Balloon
}

SKIN_BALLOON_R :: f32(14.0)

// A message's corner radius, for what draws or carries one.
skin_bubble_radius :: #force_inline proc(th: ^Theme, fallback: f32) -> f32 {
	sp := theme_skin(th)
	if sp.id == .Default do return fallback
	return sp.bubble_style == .Balloon ? SKIN_BALLOON_R : min(8.0, sp.card_radius)
}

// One of the person's messages.
skin_draw_user_bubble :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	rad := skin_bubble_radius(th, 0)
	if sp.bubble_style == .Balloon {
		skin_draw_ios6(dl, r, IOS6_BALLOON, 0, sp.user_bubble_bg, sp.user_bubble_border, rad, 1.0)
		return true
	}
	if sp.chrome_material == .Blades {
		blades_draw_box(dl, r, sp.card_radius, sp.user_bubble_bg, th) // skin_blades.odin
		return true
	}
	draw_rect(dl, r, sp.user_bubble_bg, rad, sp.user_bubble_border, 1.0)
	if sp.chrome_material == .Aero_Glass && r.w > 6 && r.h > 6 {
		draw_rect(dl, rect_inset(r, 1.0), Color{}, max(0, rad - 1.0), Color{1, 1, 1, 0.85}, 1.0)
	}
	return true
}

SKIN_WAIT_FILL :: f32(0.5) // how much of a message's colour one that isn't sent yet has

// A message that waits to be sent (queue_chat.odin): the skin's own, half there. Its dashes are the
// caller's. False where it is only the dashes.
skin_draw_waiting_bubble :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	fill, none := sp.user_bubble_bg, Color{}
	fill[3] *= SKIN_WAIT_FILL
	rad := skin_bubble_radius(th, 0)
	if sp.bubble_style == .Balloon {
		skin_draw_ios6(dl, r, IOS6_BALLOON, 2.0, fill, sp.user_bubble_border, rad, 1.0) // no tail: nobody has said it yet
		return true
	}
	draw_rect(dl, r, fill, rad, none, 0)
	if sp.chrome_material == .Aero_Glass && r.w > 6 && r.h > 6 {
		draw_rect(dl, rect_inset(r, 1.0), none, max(0, rad - 1.0), Color{1, 1, 1, 0.85}, 1.0)
	}
	return true
}

// Its dashes: the hue of a message's border, as dark (or light) as it takes to see them both on the
// chat and on the fill.
skin_waiting_edge :: proc(th: ^Theme) -> Color {
	sp := theme_skin(th)
	ground := surface_color(th, 1)
	fill := sp.user_bubble_bg
	fill[3] *= SKIN_WAIT_FILL
	fill = color_over(fill, ground)
	h, c, l := color_hue_chroma(sp.user_bubble_border)
	edge, _ := contrast_fit(l, c, h, {ground, fill}, 3.6, rel_luminance(th.text) > rel_luminance(fill))
	return edge
}

// Its words: quieter than a sent message's where that can still be read on the fill, gloss and all.
skin_waiting_ink :: proc(th: ^Theme) -> Color {
	sp := theme_skin(th)
	if sp.id == .Default do return th.text_secondary
	fill := sp.user_bubble_bg
	if sp.bubble_style == .Balloon do fill = mix_rgb(fill, Color{1, 1, 1, 1}, 0.5, fill[3]) // its cap (ios6_shade)
	for f in ([2]Color{sp.user_bubble_bg, fill}) {
		c := f
		c[3] *= SKIN_WAIT_FILL
		c = color_over(c, surface_color(th, 1))
		if contrast_ratio(color_over(th.text_secondary, c), c) < 4.5 do return th.text
	}
	return th.text_secondary
}

// The theme for words on the chat itself, and the quietest of its inks that can be read there.
skin_chat_label :: proc(th: ^Theme) -> (on: Theme, ink: Color) {
	on = blades_panel_theme(th)
	if theme_skin(th).id == .Default do return on, on.text_muted
	ground := surface_color(th, 1)
	for c in ([2]Color{on.text_muted, on.text_secondary}) do if contrast_ratio(color_over(c, ground), ground) >= 4.5 do return on, c
	return on, on.text
}

SKIN_REPLY_PAD_X :: f32(14.0) // how far a reply's balloon reaches past its words
SKIN_REPLY_MARK  :: f32(12.0) // the agent's mark moves out by this, clear of the balloon and its tail
SKIN_REPLY_META_GAP :: f32(5.0) // from a balloon down to its hover row
SKIN_REPLY_PAD_T :: f32(10.0)
SKIN_REPLY_PAD_B :: f32(2.0) // the words end with a line's gap of their own

// The room a reply's balloon takes above its words and below them. 0 without balloons.
skin_reply_pad :: #force_inline proc(th: ^Theme) -> (top, bot: f32) {
	if !skin_has_balloons(th) do return 0, 0
	return SKIN_REPLY_PAD_T, SKIN_REPLY_PAD_B
}

// A one-line reply's balloon is as wide as its words; a longer one's takes the column.
skin_reply_words_w :: proc(text: string, col_w, pt: f32, th: ^Theme) -> f32 {
	if !skin_has_balloons(th) || len(text) > 200 || strings.contains_any(text, "\n`|$") do return col_w
	return min(col_w, measure_text(text, pt, .Regular) + 4.0)
}

// A reply's balloon goes under words that are not laid out yet: keep a quad for it, then fill it in.
skin_reply_balloon_begin :: proc(dl: ^Draw_List, th: ^Theme) -> i32 {
	if dl == nil || !skin_has_balloons(th) do return -1
	q := dl.count
	draw_push(dl, Quad{x = dl.clip.x, y = dl.clip.y, w = 1, h = 1}) // inside the clip, or it is dropped
	return dl.count > q ? q : -1
}

skin_reply_balloon_end :: proc(dl: ^Draw_List, q: i32, words: Rect, th: ^Theme) {
	if q < 0 || dl == nil || q >= dl.count do return
	sp := theme_skin(th)
	r := Rect{words.x - SKIN_REPLY_PAD_X, words.y - SKIN_REPLY_PAD_T, words.w + SKIN_REPLY_PAD_X * 2, words.h + SKIN_REPLY_PAD_T + SKIN_REPLY_PAD_B}
	b := &dl.quads[q]
	b.x, b.y, b.w, b.h = r.x, r.y, r.w, r.h
	b.r, b.g, b.b, b.a = sp.reply_bubble_bg[0], sp.reply_bubble_bg[1], sp.reply_bubble_bg[2], sp.reply_bubble_bg[3]
	b.border_r, b.border_g, b.border_b, b.border_a = sp.reply_bubble_border[0], sp.reply_bubble_border[1], sp.reply_bubble_border[2], sp.reply_bubble_border[3]
	b.corner_radius, b.border_width, b.shadow_blur = SKIN_BALLOON_R, 1.0, IOS6_TAIL
	b.kind, b.u0, b.v0, b.u1, b.v1 = QUAD_SKIN_INSET_WELL, IOS6_BALLOON, 1.0, IOS6_BALLOON, 1.0
}

SKIN_GROUP_PAD :: f32(14.0) // how far a group reaches past its rows' words

// A ruled skin sets a page's rows on one white card. Like a reply's balloon, it is under rows whose
// height is known only once they are drawn.
skin_group_begin :: proc(dl: ^Draw_List, th: ^Theme) -> i32 {
	if !skin_has_ruled_lists(th) do return -1
	q := dl.count
	draw_push(dl, Quad{x = dl.clip.x, y = dl.clip.y, w = 1, h = 1})
	return dl.count > q ? q : -1
}

skin_group_end :: proc(dl: ^Draw_List, q: i32, rows: Rect, th: ^Theme) {
	if q < 0 || q >= dl.count do return
	bg, edge := surface_color(th, 3), th.border_strong
	b := &dl.quads[q]
	b.x, b.y, b.w, b.h = rows.x - SKIN_GROUP_PAD, rows.y - 8.0, rows.w + SKIN_GROUP_PAD * 2, rows.h + 1.0
	b.r, b.g, b.b, b.a = bg[0], bg[1], bg[2], bg[3]
	b.border_r, b.border_g, b.border_b, b.border_a = edge[0], edge[1], edge[2], edge[3] * 0.8
	b.corner_radius, b.border_width = theme_skin(th).card_radius, 1.0
}

// A small question's panel. iOS 6 asks on dark blue glass, so what goes on it is drawn with the
// theme this returns. `opaque`: nothing from behind may show through.
skin_draw_alert :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, opaque: bool = false) -> ^Theme {
	rad := skin_surface_radius(th, 5, 16.0)
	if theme_skin(th).chrome_material != .IOS6_Linen {
		if opaque {
			under := th.surfaces[0]
			under.a = 1
			draw_rect(dl, r, under, rad)
		}
		draw_surface(dl, r, 5, 16.0, th, 3)
		skin_draw_dialog_caption(dl, r, th)
		return th
	}
	glass := new_clone(th^, context.temp_allocator)
	glass.dark = true
	glass.text = Color{1, 1, 1, 1}
	glass.text_secondary = Color{1, 1, 1, 0.92}
	glass.text_muted = Color{1, 1, 1, 0.70}
	glass.hover_fill = Color{0, 0, 0, 0.28} // a well for a command
	draw_shadow(dl, r, rad, 22.0, 9.0, Color{0, 0, 0, 0.50})
	skin_draw_ios6(dl, r, IOS6_ALERT, 0, rgba_hex(0x142346, opaque ? 1.0 : 0.93), rgba_hex(0xD7D8E2), max(rad, 10.0))
	return glass
}

skin_on_alert :: #force_inline proc(th: ^Theme) -> bool {
	return th.dark && theme_skin(th).chrome_material == .IOS6_Linen
}

// One line on that panel: centred on iOS 6's, where it is lit from below, else from the left.
skin_draw_alert_line :: proc(dl: ^Draw_List, text: string, r: Rect, pt: f32, col: Color, style: Font_Style, th: ^Theme) {
	if !skin_on_alert(th) {
		draw_text_ellipsized(dl, text, r.x, r, r.w, pt, col, style)
		return
	}
	style := style == .Medium ? Font_Style.Bold : style
	x := r.x + max(0, r.w - measure_text(text, pt, style)) * 0.5
	draw_text_ellipsized(dl, text, x, Rect{r.x, r.y - 1.0, r.w, r.h}, r.w, pt, Color{0, 0, 0, 0.55}, style)
	draw_text_ellipsized(dl, text, x, r, r.w, pt, col, style)
}

// Its two answers: side by side at the right, or on iOS 6 sharing the whole width.
skin_alert_buttons :: proc(r: Rect, no, ok: string, th: ^Theme) -> (no_r, ok_r: Rect) {
	by := r.y + r.h - 14 - 28
	if skin_on_alert(th) {
		w := (r.w - 12 * 2 - 8) * 0.5
		return Rect{r.x + 12, by - 3, w, 32}, Rect{r.x + 12 + w + 8, by - 3, w, 32}
	}
	ok_w := max(72, measure_text(ok, 12.5, .Regular) + 30)
	no_w := max(72, measure_text(no, 12.5, .Regular) + 30)
	ok_r = Rect{r.x + r.w - 18 - ok_w, by, ok_w, 28}
	no_r = Rect{ok_r.x - 8 - no_w, by, no_w, 28}
	return
}

// The canvas a chat is read on, where it is more than a flat colour.
skin_draw_canvas :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material != .IOS6_Linen do return false
	skin_draw_ios6(dl, r, IOS6_LINEN, 0, surface_color(th, 1), {}, sp.sheet_radius, IOS6_WEAVE)
	return true
}

skin_has_ruled_lists :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).list_style == .Ruled
}

// A sidebar row's highlight: the whole width of the list in a ruled one, else the row itself.
skin_list_row_rect :: #force_inline proc(th: ^Theme, r: Rect, margin: f32) -> Rect {
	if !skin_has_ruled_lists(th) do return r
	return Rect{r.x - margin, r.y - 1.0, r.w + margin * 2, r.h + 2.0}
}

// A palette's row under its words: the line below it, or the highlight when it is the chosen one. Returns
// the theme for what goes on it. A dark highlight is drawn here and does not glide, as the words on it
// are white; skins with a pale one keep draw_fluid_hover's.
skin_palette_row :: proc(dl: ^Draw_List, r: Rect, margin: f32, sel: bool, th: ^Theme) -> ^Theme {
	if !sel || !skin_selection_inverts(th) {
		skin_draw_list_rule(dl, r, margin, th)
		return th
	}
	_ = skin_draw_selection_row(dl, skin_list_row_rect(th, r, margin), r.h * 0.5, th)
	on := new_clone(th^, context.temp_allocator)
	on.dark = skin_selection_is_dark_bg(th)
	on.text = theme_skin(th).selection_fg
	on.text_secondary = on.text
	on.text_muted = skin_selection_sub_fg(th, true, on.text)
	return on
}

// An agent's mark in a palette's row.
skin_palette_logo_tint :: proc(id: Logo_Kind, sel: bool, th: ^Theme) -> Color {
	return sel && skin_selection_inverts(th) ? th.text : agent_logo_tint(id, th)
}

// A palette is a 50pt bar with a search field over a list. A ruled list starts at the bar.
skin_palette_list_top :: proc() -> f32 {
	return active_skin_spec().list_style == .Ruled ? 50.0 : 56.0
}

// A palette's list fades at its ends, unless its highlight is dark: white words would fade into white.
skin_palette_fade_push :: proc(dl: ^Draw_List, vp: Rect, offset, content_h: f32, th: ^Theme) -> Scroll_Fade {
	if skin_selection_inverts(th) do return dl.fade
	return scroll_fade_push(dl, vp, offset, content_h)
}

// The list's own place in a palette: a ruled one is inside the panel's rim, others reach over the top.
skin_palette_clip :: proc(list: Rect) -> Rect {
	if active_skin_spec().list_style == .Ruled do return Rect{list.x + 1, list.y, list.w - 2, list.h}
	return Rect{list.x, list.y - 4, list.w, list.h + 4}
}

// Where the words go in that field.
skin_palette_input_rect :: proc(panel: Rect) -> Rect {
	if active_skin_spec().input_style == .IOS6_Field do return Rect{panel.x + 38, panel.y + 7, panel.w - 100, 36}
	if active_skin_spec().input_style == .Luna_Box do return Rect{panel.x + 38, panel.y + 7, panel.w - 88, 36}
	return Rect{panel.x + 38, panel.y + 8, panel.w - 88, 36}
}

// The page's name in the field, before the words.
skin_draw_palette_chip :: proc(dl: ^Draw_List, panel: Rect, label: string, w: f32, th: ^Theme) {
	if r := (Rect{panel.x + 36, panel.y + 15, w, 20}); skin_draw_token(dl, r, false) {
		draw_text_center(dl, label, r, 11.5, th.text, .Regular)
	} else if theme_skin(th).input_style == .Aero_Box {
		draw_rect(dl, r, rgba_hex(0xDCEBFC), 2.0, rgba_hex(0x7DA2CE), 1.0)
		draw_text_center(dl, label, r, 11.0, rgba_hex(0x1E395B), .Medium)
	} else if theme_skin(th).input_style == .Luna_Box { // square, clear of the field's edge
		r = Rect{math.round(panel.x + 38), math.round(panel.y + 16), math.round(w), 18}
		draw_rect(dl, r, LUNA_BOX, 0, LUNA_FIELD, 1.0)
		draw_text_center(dl, label, r, 11.0, th.text, .Regular)
	} else {
		r = Rect{panel.x + 38, panel.y + 15, w, 22}
		draw_rect(dl, r, th.hover_fill, 11.0, th.border, 1.0)
		draw_text_center(dl, label, r, 11.5, th.text_secondary, .Medium)
	}
}

// A section's name in a palette's list. `r` is the full width of the list.
skin_draw_palette_section :: proc(dl: ^Draw_List, label: string, r, words: Rect, th: ^Theme) {
	if skin_draw_section_band(dl, Rect{r.x, r.y + 1.0, r.w, r.h - 2.0}, 0, false, th) {
		x := r.x + 14
		draw_text_ellipsized(dl, label, x, Rect{r.x, r.y + 1.0, r.w, r.h}, r.w - 28, 12.0, Color{0, 0, 0, 0.35}, .Semibold)
		draw_text_ellipsized(dl, label, x, r, r.w - 28, 12.0, Color{1, 1, 1, 1}, .Semibold)
		return
	}
	draw_text_ellipsized(dl, label, words.x, words, words.w, 11.0, th.text_muted, .Medium)
}

// What an empty list says: in the middle of it when the list is ruled.
skin_draw_palette_empty :: proc(dl: ^Draw_List, text: string, panel, words: Rect, th: ^Theme) {
	if skin_has_ruled_lists(th) {
		draw_text_center(dl, text, Rect{panel.x, panel.y + 50.0, panel.w, panel.h - 50.0}, 15.0, th.text_muted, .Semibold)
		return
	}
	draw_text_ellipsized(dl, text, words.x, words, words.w, 13.0, th.text_muted, .Regular)
}

skin_draw_list_rule :: proc(dl: ^Draw_List, r: Rect, margin: f32, th: ^Theme) {
	if !skin_has_ruled_lists(th) do return
	draw_rect(dl, Rect{r.x - margin, r.y + r.h + 0.5, r.w + margin * 2, 1.0}, Color{0, 0, 0, 0.12})
}

// A ruled list's section header.
skin_draw_section_band :: proc(dl: ^Draw_List, r: Rect, margin: f32, hovered: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.list_style != .Ruled do return false
	b := skin_list_row_rect(th, r, margin)
	k: f32 = hovered ? 0.10 : 0
	up := proc(c: Color, k: f32) -> Color { return Color{c[0] + (1 - c[0]) * k, c[1] + (1 - c[1]) * k, c[2] + (1 - c[2]) * k, c[3]} }
	draw_push(dl, skin_gradient_quad(b, up(sp.section_top, k), up(sp.section_bot, k)))
	draw_rect(dl, Rect{b.x, b.y, b.w, 1.0}, Color{sp.section_top[0] * 0.78, sp.section_top[1] * 0.78, sp.section_top[2] * 0.78, 1.0})
	draw_rect(dl, Rect{b.x, b.y + 1.0, b.w, 1.0}, Color{1, 1, 1, 0.26})
	draw_rect(dl, Rect{b.x, b.y + b.h - 1.0, b.w, 1.0}, Color{sp.section_bot[0] * 0.80, sp.section_bot[1] * 0.80, sp.section_bot[2] * 0.80, 1.0})
	return true
}

// One segment of a control `skin_draw_segmented_bar` drew at `bar`. iOS 6 joins them: the chosen one is
// pushed in, the others are the bar itself with a line between.
skin_draw_segment :: proc(dl: ^Draw_List, bar, r: Rect, first, last, active, hovered: bool, th: ^Theme, radius: f32 = 4.0, gap: f32 = 0) -> bool {
	sp := theme_skin(th)
	if sp.button_style != .IOS6_Bezel do return skin_draw_tab(dl, r, active, hovered, th, radius)
	x0 := first ? bar.x : r.x - gap * 0.5
	x1 := last ? bar.x + bar.w : r.x + r.w + gap * 0.5
	if active {
		old := clip_push(dl, Rect{x0, bar.y, x1 - x0, bar.h + 1.0})
		_ = skin_draw_tab(dl, bar, true, hovered, th, sp.control_radius)
		dl.clip = old
	}
	if !first do draw_rect(dl, Rect{x0, bar.y + 1.0, 1.0, max(0, bar.h - 2.0)}, rgba_hex(0x7F838D))
	return true
}

// A name set as a token in a text, as in Mail's To field. `hot`: pointed at or linked, so chosen.
skin_draw_token :: proc(dl: ^Draw_List, r: Rect, hot: bool, alpha: f32 = 1.0) -> bool {
	if active_skin_spec().input_style != .IOS6_Field do return false
	rad := r.h * 0.5
	draw_rect(dl, r, hot ? rgba_hex(0x355EFF, alpha) : rgba_hex(0xA1BBEC, alpha), rad)
	hi := hot ? rgba_hex(0x4F90FF, alpha) : rgba_hex(0xDDE7F8, alpha)
	lo := hot ? rgba_hex(0x315AFF, alpha) : rgba_hex(0xBCCEF1, alpha)
	skin_draw_ios6(dl, rect_inset(r, 1.0), IOS6_BAR, 0, hi, lo, max(0, rad - 1.0))
	return true
}

skin_token_fg :: proc(hot: bool, fallback: Color) -> Color {
	if !hot || active_skin_spec().input_style != .IOS6_Field do return fallback
	return Color{1, 1, 1, fallback[3]}
}

// The round delete badge at a thumbnail's corner.
skin_draw_remove_badge :: proc(dl: ^Draw_List, r: Rect, hovered: bool, th: ^Theme) -> bool {
	if theme_skin(th).button_style != .IOS6_Bezel do return false
	draw_shadow(dl, r, r.h * 0.5, 4.0, 1.0, Color{0, 0, 0, 0.45})
	draw_rect(dl, r, hovered ? rgba_hex(0x4A4A4A) : rgba_hex(0x111111), r.h * 0.5, Color{1, 1, 1, 1}, 1.5)
	draw_ui_icon(dl, .X_Close, r.x + r.w * 0.5, r.y + r.h * 0.5, r.h * 0.56, Color{1, 1, 1, 1})
	return true
}

// The small picture at the left of a card, as an app's icon.
skin_draw_card_icon :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, alpha: f32) -> bool {
	if theme_skin(th).button_style != .IOS6_Bezel do return false
	skin_draw_ios6(dl, r, IOS6_BUTTON, 0, rgba_hex(0xFFFFFF, alpha), rgba_hex(0xD6DCE8, alpha), 9.0)
	return true
}

// The bar a ruled sidebar's footer is on, down to the end of the clip.
skin_draw_list_footer :: proc(dl: ^Draw_List, r: Rect, margin: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Luna {
		luna_draw_status(dl, Rect{r.x, r.y, r.w, dl.clip.y + dl.clip.h - r.y})
		return true
	}
	if sp.chrome_material != .IOS6_Linen || sp.list_style != .Ruled do return false
	b := Rect{r.x - margin, r.y, r.w + margin * 2, dl.clip.y + dl.clip.h - r.y}
	skin_draw_ios6(dl, b, IOS6_BAR, 0, sp.pinstripe_hi, sp.pinstripe_lo)
	draw_rect(dl, Rect{b.x, b.y, b.w, 1.0}, sp.divider)
	draw_rect(dl, Rect{b.x, b.y + 1.0, b.w, 1.0}, Color{1, 1, 1, 0.75})
	return true
}

@(private = "file")
skin_gradient_quad :: proc(r: Rect, top, bot: Color) -> Quad {
	return Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = top[0], g = top[1], b = top[2], a = top[3],
		border_r = bot[0], border_g = bot[1], border_b = bot[2], border_a = 1.0,
		kind = QUAD_SKIN_SURFACE, u0 = 3.0, u1 = 3.0,
	}
}

// A switch's width: some skins write ON and OFF in theirs.
skin_switch_w :: #force_inline proc() -> f32 {
	return active_skin_spec().button_style == .IOS6_Bezel ? 54.0 : 34.0
}

// The bar a ruled list's search field and its New button are on, down to the first section.
skin_draw_list_bar :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	sp := theme_skin(th)
	if sp.chrome_material != .IOS6_Linen || sp.list_style != .Ruled || r.h <= 1 do return
	skin_draw_ios6(dl, r, IOS6_BAR, 0, sp.pinstripe_hi, sp.pinstripe_lo)
	draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.divider)
}

skin_caret_color :: #force_inline proc(th: ^Theme) -> Color {
	if theme_skin(th).input_style == .IOS6_Field do return rgba_hex(0x426BF2)
	return Color{th.text[0], th.text[1], th.text[2], 0.80}
}

skin_title_fg :: #force_inline proc(th: ^Theme, fallback: Color) -> Color {
	sp := theme_skin(th)
	return sp.title_fg[3] > 0.01 ? sp.title_fg : fallback
}

// Crisp pixel-exact 2px chiseled 3D bevel rectangle (raised or sunken, Win95 / NeXTSTEP / Classic).
skin_draw_bevel_box :: proc(dl: ^Draw_List, r_in: Rect, fill: Color, sp: Skin_Spec, sunken: bool = false, soft: bool = false) {
	rx := math.round(r_in.x)
	ry := math.round(r_in.y)
	rw := math.round(r_in.x + r_in.w) - rx
	rh := math.round(r_in.y + r_in.h) - ry
	if rw < 2 || rh < 2 do return
	r := Rect{rx, ry, rw, rh}
	draw_rect(dl, r, fill, 0)
	tl_out := sunken ? sp.bevel_lo_inner : sp.bevel_hi
	tl_in  := sunken ? sp.bevel_lo : sp.bevel_hi_inner
	br_in  := sunken ? sp.bevel_hi_inner : sp.bevel_lo_inner
	br_out := sunken ? sp.bevel_hi : sp.bevel_lo
	if soft {
		tl_in = sunken ? sp.bevel_lo_inner : sp.bevel_hi
		br_out = sunken ? sp.bevel_hi : sp.bevel_lo_inner
	}
	// Outer 1px frame
	draw_rect(dl, Rect{r.x, r.y, r.w, 1}, tl_out)
	draw_rect(dl, Rect{r.x, r.y, 1, r.h}, tl_out)
	draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, br_out)
	draw_rect(dl, Rect{r.x + r.w - 1, r.y, 1, r.h}, br_out)
	// Inner 1px bevel
	if !soft && r.w > 4 && r.h > 4 {
		draw_rect(dl, Rect{r.x + 1, r.y + 1, r.w - 2, 1}, tl_in)
		draw_rect(dl, Rect{r.x + 1, r.y + 1, 1, r.h - 2}, tl_in)
		draw_rect(dl, Rect{r.x + 1, r.y + r.h - 2, r.w - 2, 1}, br_in)
		draw_rect(dl, Rect{r.x + r.w - 2, r.y + 1, 1, r.h - 2}, br_in)
	}
}

// Draws an OS chrome surface backdrop (Aqua pinstripes, Classic 3D grey, or Win7 Aero Glass).
skin_draw_chrome_backdrop :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, radius: f32 = 0, border_w: f32 = 0) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	if sp.chrome_material == .Blades {
		if border_w > 0 { // a dialog
			bg := surface_color(th, 5)
			bg[3] = 1
			blades_draw_box(dl, r, radius, bg, th, panel = true)
		} else if r.x > 0.5 && r.h <= 42.0 { // the strip a box's heading sits on
			c := sp.titlebar_right
			old := clip_push(dl, r)
			draw_rect(dl, Rect{r.x, r.y, r.w, r.h + 12.0}, Color{c[0], c[1], c[2], 0.26}, max(f32(0), sp.card_radius - 1.0))
			dl.clip = old
		} else {
			blades_draw_panel(dl, r, th)
		}
		return true
	}
	if sp.chrome_material == .Luna {
		if border_w > 0 do luna_draw_dialog(dl, r, surface_color(th, 5))
		else if r.h <= 42.0 do luna_draw_bar(dl, r)
		else do draw_rect(dl, r, LUNA_FACE)
		return true
	}
	if sp.chrome_material == .Classic_Bevel {
		bg := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if border_w > 0 {
			skin_draw_bevel_box(dl, r, bg, sp, sunken = false)
		} else {
			draw_rect(dl, r, bg, 0)
		}
		return true
	}
	if sp.chrome_material == .IOS6_Linen {
		if border_w > 0 { // a sheet: linen, with a rim
			skin_draw_ios6(dl, r, IOS6_LINEN, 0, surface_color(th, 5), {}, radius, IOS6_WEAVE)
			draw_rect(dl, r, Color{}, radius, Color{0, 0, 0, 0.42}, 1.0)
		} else if r.x <= 0.5 && r.y <= 0.5 && r.h > 260.0 { // the window: what the sidebar's list is on
			draw_rect(dl, r, surface_color(th, 0))
		} else {
			skin_draw_ios6(dl, r, IOS6_BAR, 0, sp.pinstripe_hi, sp.pinstripe_lo)
			draw_rect(dl, Rect{r.x, r.y + 1.0, r.w, 1.0}, Color{1, 1, 1, 0.80})
		}
		return true
	}
	if sp.chrome_material == .Aero_Glass {
		// 1. Short horizontal strips (code-block headers) -> crisp 7.css #menubar periwinkle-silver sheen!
		if r.h <= 42.0 && border_w == 0 {
			return skin_draw_toolbar_strip(dl, r, th)
		}
		// 2. Modal Dialog / Task Dialog (level == 5, border_w > 0): 100% opaque clean Windows 7 Task Dialog shell
		if border_w > 0 {
			draw_rect(dl, r, rgba_hex(0xFFFFFF, 1.0), radius)
			draw_rect(dl, rect_inset(r, 1.0), Color{}, max(0, radius - 1.0), Color{1, 1, 1, 0.85}, 1.0)
			draw_rect(dl, r, Color{}, radius, Color{0.10, 0.18, 0.28, 0.62}, 1.0)
			return true
		}
		// 3. Full-window background (x==0, y==0):
		if r.x <= 0.5 && r.y <= 0.5 && r.h > 260.0 {
			when ODIN_OS == .Darwin {
				draw_rect(dl, Rect{r.x, r.y, r.w, 1.0}, Color{1.0, 1.0, 1.0, 0.45})
				return true
			} else {
				draw_push(dl, Quad{
					x = r.x, y = r.y, w = r.w, h = r.h,
					r = sp.pinstripe_hi[0], g = sp.pinstripe_hi[1], b = sp.pinstripe_hi[2], a = 1.0,
					border_r = sp.pinstripe_lo[0], border_g = sp.pinstripe_lo[1], border_b = sp.pinstripe_lo[2], border_a = 1.0,
					corner_radius = 0,
					border_width = 0,
					kind = QUAD_SKIN_SURFACE,
					u0 = 4.0, v0 = 0.0, u1 = 4.0, v1 = 0.0,
				})
				return true
			}
		}
		// 4. Recessed bottom tray (when flush): classic #F0F0F0 status bar with 2px etched groove
		if !sp.flush_sheet do return false
		draw_rect(dl, r, rgba_hex(0xF0F0F0, 1.0))
		draw_rect(dl, Rect{r.x, r.y, r.w, 1.0}, Color{0, 0, 0, 0.24})
		draw_rect(dl, Rect{r.x, r.y + 1.0, r.w, 1.0}, Color{1, 1, 1, 0.90})
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = sp.pinstripe_hi[0], g = sp.pinstripe_hi[1], b = sp.pinstripe_hi[2], a = 1.0,
		border_r = sp.pinstripe_lo[0], border_g = sp.pinstripe_lo[1], border_b = sp.pinstripe_lo[2], border_a = border_w > 0 ? 1.0 : 0.0,
		corner_radius = radius,
		border_width = border_w,
		kind = QUAD_SKIN_SURFACE,
		u0 = 0.0, v0 = 0.0, u1 = 0.0, v1 = 0.0,
	})
	return true
}

// Draws the iconic 7.css .window-body crisp double bezel (outer 1px #fff9 white glass rim + inner 1px #000000b3 border)
// separating the real translucent 6px Aero Glass shell from the opaque client interior.
skin_draw_window_body_frame :: proc(dl: ^Draw_List, width, height, hdr_h: f32, th: ^Theme) {
	sp := theme_skin(th)
	if !skin_has_glass_frame(th) do return
	fw := sp.window_frame_px
	body := Rect{fw, hdr_h, max(0, width - fw * 2), max(0, height - hdr_h - fw)}
	if body.w <= 4 || body.h <= 4 do return
	old := dl.clip
	dl.clip = {}
	defer dl.clip = old
	draw_rect(dl, rect_inset(body, -1.0), Color{}, 0, Color{1, 1, 1, 0.62}, 1.0)
	draw_rect(dl, body, Color{}, 0, Color{0, 0, 0, 0.70}, 1.0)
}

// Draws a classic Windows 7 Aero Glass dialog close button (glossy Ruby-Red capsule) centered cleanly on close_r.
skin_draw_dialog_close :: proc(dl: ^Draw_List, dlg_r, close_r: Rect, hov: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.traffic_style == .Luna_Caption {
		if close_r.y + close_r.h * 0.5 - dlg_r.y > LUNA_CAP * 0.6 do return false // not on a caption
		luna_draw_tile(dl, luna_dialog_close_rect(dlg_r), .Red, .Close, hov)
		return true
	}
	if sp.traffic_style != .Aero_Caption do return false
	z := (g_app.ui_zoom >= 0.70 && g_app.ui_zoom <= 1.60) ? g_app.ui_zoom : f32(1.0)
	scale := max(diri_os_pixel_scale(), 1.0)
	w_cls := f32(42.0)
	h_cls := f32(22.0)
	rx := close_r.x + close_r.w - w_cls
	ry := close_r.y + (close_r.h - h_cls) * 0.5
	cap_r := [1]Rect{{rx, ry, w_cls, h_cls}}
	ord := [1]Caption_Button{.Close}
	skin_draw_aero_caption_cluster(dl, cap_r[:], ord[:], true, hov ? 0 : -1, -1, false, z, scale, flush_top = false)
	return true
}

// Draws the OS titlebar/toolbar band across the top of a pane (Aqua pinstripes, Classic Win95, or Aero frosted header).
skin_draw_titlebar_band :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, round_tl: bool = true, round_tr: bool = true) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	if sp.chrome_material == .Blades {
		blades_draw_panel(dl, r, th)
		if r.y > shell_top_y() + 1.0 { // a pane lower down: the strip a box's heading sits on
			c := sp.titlebar_right
			draw_rect(dl, r, Color{c[0], c[1], c[2], 0.82})
			skin_draw_row_rule(dl, r.x, r.y + r.h - 1.0, r.w, th)
		}
		return true
	}
	if sp.chrome_material == .Luna {
		luna_draw_bar(dl, r)
		return true
	}
	if sp.chrome_material == .Classic_Bevel {
		win_w := max(f32(320.0), g_app.win_w)
		bg := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if sp.caption_bar_h > 0.5 && r.y <= sp.caption_bar_h + 0.5 {
			is_sidebar := r.x <= 1.0 && r.w < win_w - 2.0
			draw_rect(dl, r, bg, 0)
			draw_rect(dl, Rect{r.x, r.y, r.w, 1.0}, sp.bevel_hi)
			if is_sidebar {
				draw_rect(dl, Rect{r.x, r.y + r.h - 2.0, r.w, 1.0}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_hi)
				sx := r.x + r.w - 2.0
				draw_rect(dl, Rect{sx, r.y + 5.0, 1.0, max(0, r.h - 10.0)}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{sx + 1.0, r.y + 5.0, 1.0, max(0, r.h - 10.0)}, sp.bevel_hi)
			} else {
				draw_rect(dl, Rect{r.x, r.y + r.h - 2.0, r.w, 1.0}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_lo)
			}
			return true
		}
		is_top_window := r.y <= 0.5
		is_sidebar := is_top_window && r.x <= 1.0 && r.w < win_w - 2.0
		draw_bar :: proc(dl: ^Draw_List, bar: Rect, sp: Skin_Spec, win_w: f32, span_window: bool) {
			if bar.w <= 1 || bar.h <= 1 do return
			if sp.titlebar_left == sp.titlebar_right {
				draw_rect(dl, bar, sp.titlebar_left, 0)
				return
			}
			c0, c1 := sp.titlebar_left, sp.titlebar_right
			if span_window {
				t0 := clamp(bar.x / max(f32(1.0), win_w), f32(0.0), f32(1.0))
				t1 := clamp((bar.x + bar.w) / max(f32(1.0), win_w), f32(0.0), f32(1.0))
				lerp_c :: #force_inline proc(a, b: Color, t: f32) -> Color {
					return Color{a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, 1.0}
				}
				c0 = lerp_c(sp.titlebar_left, sp.titlebar_right, t0)
				c1 = lerp_c(sp.titlebar_left, sp.titlebar_right, t1)
			}
			draw_push(dl, Quad{
				x = bar.x, y = bar.y, w = bar.w, h = bar.h,
				r = c0[0], g = c0[1], b = c0[2], a = 1.0,
				border_r = c1[0], border_g = c1[1], border_b = c1[2], border_a = 1.0,
				corner_radius = 0,
				kind = QUAD_SKIN_SURFACE,
				u0 = 9.0, v0 = 0.0, u1 = 9.0, v1 = 0.0,
			})
		}
		if is_top_window {
			lip_h := is_sidebar ? f32(1.0) : f32(2.0)
			bar := Rect{r.x, r.y, r.w, max(0, r.h - lip_h)}
			draw_bar(dl, bar, sp, win_w, true)
			if is_sidebar {
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_lo_inner)
			} else {
				draw_rect(dl, Rect{r.x, r.y + r.h - 2.0, r.w, 1.0}, sp.bevel_lo_inner)
				draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.bevel_lo)
			}
			return true
		}
		draw_rect(dl, r, bg, 0)
		bar := Rect{r.x + 3.0, r.y + 3.0, max(0, r.w - 6.0), max(0, r.h - 6.0)}
		draw_bar(dl, bar, sp, win_w, false)
		return true
	}
	if sp.chrome_material == .IOS6_Linen {
		skin_draw_ios6(dl, r, IOS6_BAR, 0, sp.pinstripe_hi, sp.pinstripe_lo)
		draw_rect(dl, Rect{r.x, r.y, r.w, 1.0}, Color{1, 1, 1, 0.85})
		draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.divider)
		for a, i in ([3]f32{0.20, 0.09, 0.03}) do draw_rect(dl, Rect{r.x, r.y + r.h + f32(i), r.w, 1.0}, Color{0, 0, 0, a})
		return true
	}
	if sp.chrome_material == .Aero_Glass {
		if !sp.flush_sheet && sp.sheet_radius > 1.0 && r.y > 1.0 {
			rad := max(f32(0), sp.sheet_radius - 1.0)
			in_l := round_tl ? f32(1.0) : f32(0.0)
			in_r := round_tr ? f32(1.0) : f32(0.0)
			hdr := Rect{r.x + in_l, r.y + 1.0, max(0, r.w - in_l - in_r), max(0, r.h - 1.0)}
			old := clip_push(dl, hdr)
			ext_l := round_tl ? f32(0.0) : rad
			ext_r := round_tr ? f32(0.0) : rad
			top_c := rgba_hex(0xF1F5FB)
			bot_c := rgba_hex(0xE4ECF7)
			draw_push(dl, Quad{
				x = hdr.x - ext_l, y = hdr.y, w = hdr.w + ext_l + ext_r, h = hdr.h + rad,
				r = top_c[0], g = top_c[1], b = top_c[2], a = 1.0,
				border_r = bot_c[0], border_g = bot_c[1], border_b = bot_c[2], border_a = 1.0,
				corner_radius = rad,
				kind = QUAD_SKIN_SURFACE,
				u0 = 5.0, v0 = 0.0, u1 = 5.0, v1 = 0.0,
			})
			dl.clip = old
			draw_rect(dl, Rect{hdr.x, r.y + r.h - 1.0, hdr.w, 1.0}, rgba_hex(0xB5BDCC))
			return true
		}
		return skin_draw_toolbar_strip(dl, r, th)
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = sp.pinstripe_hi[0], g = sp.pinstripe_hi[1], b = sp.pinstripe_hi[2], a = 1.0,
		border_r = sp.pinstripe_lo[0], border_g = sp.pinstripe_lo[1], border_b = sp.pinstripe_lo[2], border_a = 1.0,
		corner_radius = 0,
		kind = QUAD_SKIN_SURFACE,
		u0 = 1.0, v0 = 0.0, u1 = 1.0, v1 = 0.0,
	})
	// Subtle 2pt cast drop shadow onto the crisp white reading canvas below
	draw_rect(dl, Rect{r.x, r.y + r.h, r.w, 1.0}, Color{0, 0, 0, 0.10})
	draw_rect(dl, Rect{r.x, r.y + r.h + 1.0, r.w, 1.0}, Color{0, 0, 0, 0.04})
	return true
}

// Pixel-snapped 20x18 Win95 titlebar button rect, vertically locked to the exact same
// baseline as `skin_draw_traffic_lights` (`toolbar_row_center_y()`).
skin_classic_titlebar_btn_rect :: proc(r: Rect, align_right: bool = false) -> Rect {
	bw := math.round(min(r.w, f32(20.0)))
	bh := math.round(min(r.h, f32(18.0)))
	bx := math.round(align_right ? (r.x + r.w - bw) : (r.x + (r.w - bw) * 0.5))
	by := math.round(math.round(r.y + r.h * 0.5) - bh * 0.5)
	return Rect{bx, by, bw, bh}
}

// Draws a skin-styled button (Aqua Gel, Classic Win95 3D Bevel, or Windows 7 Aero Split-Horizon Push Button).
// Returns true if the skin rendered the button; callers fall back to flat `draw_rect` for `.Default`.
skin_draw_button :: proc(
	dl: ^Draw_List,
	r: Rect,
	radius: f32,
	th: ^Theme,
	kind: Skin_Button_Kind,
	hovered: bool = false,
	pressed: bool = false,
	pulse: f32 = -1.0, // how fast a pulsing skin's main button breathes, 1 = its own pace; < 0 not at all
) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	pulses := kind == .Primary && sp.pulse_primary_btn && pulse > 0
	q0 := dl.count
	if sp.button_style == .Blades_Gloss {
		edge := sp.titlebar_right
		edge = Color{edge[0] * 0.62, edge[1] * 0.62, edge[2] * 0.62, 1}
		state: f32 = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
		if kind == .Toolbar_Icon || skin_on_footer(r, th) { // bare until the pointer is on it, as icons on the header are
			if hovered || pressed do draw_rect(dl, r, Color{1, 1, 1, pressed ? 0.16 : 0.26}, min(radius, 6.0), Color{1, 1, 1, 0.34}, 1.0)
			return true
		}
		if kind == .Primary && abs(r.w - r.h) < 1.5 && radius >= r.h * 0.5 - 1.0 {
			draw_shadow(dl, r, r.h * 0.5, 2.5, 1.0, Color{0, 0, 0, 0.34})
			fill := th.primary_bg
			if hovered do fill = mix_rgb(fill, Color{1, 1, 1, 1}, 0.18, 1)
			blades_push(dl, r, .Orb, fill, edge, {r.h * 0.5, 0, 0})
			return true
		}
		rad := min(radius > 0 ? radius : r.h * 0.5, sp.control_radius, r.h * 0.5)
		fill := kind == .Primary ? th.primary_bg : mix_rgb(surface_color(th, 1), surface_color(th, 3), 0.45, 1)
		fill[3] = 1
		blades_push(dl, r, .Button, fill, edge, {rad, 0, 0}, state)
		return true
	}
	if sp.button_style == .Luna_Push {
		luna_draw_button(dl, r, kind, hovered, pressed)
		return true
	}
	if sp.button_style == .Classic_3D_Bevel {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if hovered && !pressed {
			face = Color{min(1.0, face[0] + 0.03), min(1.0, face[1] + 0.03), min(1.0, face[2] + 0.03), 1.0}
		}
		if kind == .Select_Cap {
			skin_draw_bevel_box(dl, r, rgba_hex(0xFFFFFF), sp, sunken = true)
			cw := min(f32(18.0), max(12.0, r.h - 4.0))
			cap := Rect{r.x + r.w - cw - 2.0, r.y + 2.0, cw, max(4.0, r.h - 4.0)}
			skin_draw_bevel_box(dl, cap, face, sp, sunken = pressed)
			return true
		}
		if kind == .Primary {
			draw_rect(dl, r, rgba_hex(0x000000), 0)
			inner := rect_inset(r, 1.0)
			skin_draw_bevel_box(dl, inner, face, sp, sunken = pressed)
			return true
		}
		skin_draw_bevel_box(dl, r, face, sp, sunken = pressed)
		return true
	}
	if sp.button_style == .IOS6_Bezel {
		rad := max(min(radius > 0 ? radius : sp.control_radius, r.h * 0.5), 0)
		if r.w > r.h * 1.3 do rad = min(rad, sp.control_radius) // only the round ones stay round
		down := pressed ? f32(10.0) : 0.0
		lift := hovered && !pressed ? f32(0.05) : 0.0
		up :: #force_inline proc(c: Color, k: f32) -> Color {
			return Color{c[0] + (1 - c[0]) * k, c[1] + (1 - c[1]) * k, c[2] + (1 - c[2]) * k, c[3]}
		}
		if skin_on_alert(th) { // slate glass; the answer that does it is the paler one
			lo := kind == .Primary ? rgba_hex(0x56628A) : rgba_hex(0x3A4668)
			hi := kind == .Primary ? rgba_hex(0xBCC1D2) : rgba_hex(0x8E97AF)
			skin_draw_ios6(dl, r, IOS6_BUTTON, 1.0 + down, up(hi, lift), up(lo, lift), rad)
			return true
		}
		switch kind {
		case .Primary:
			lo := up(th.primary_bg, lift)
			skin_draw_ios6(dl, r, IOS6_BUTTON, 1.0 + down, up(lo, 0.41), lo, rad)
		case .Toolbar_Icon: // bare glyphs on the bar until they are pointed at
			if hovered || pressed do skin_draw_ios6(dl, r, IOS6_BUTTON, down, IOS6_FACE_HI, IOS6_FACE_LO, rad)
		case .Secondary, .Select_Cap:
			skin_draw_ios6(dl, r, IOS6_BUTTON, down, up(IOS6_FACE_HI, lift * 4), up(IOS6_FACE_LO, lift * 4), rad)
		}
		return true
	}
	if sp.button_style == .Aero_Split {
		rad := min(radius > 0 ? radius : sp.control_radius, sp.control_radius)
		variant: f32 = (kind == .Select_Cap) ? 6.0 : 5.0
		period := 2.0 / max(pulse, 0.01)
		param: f32
		switch kind {
		case .Primary:
			if pressed {
				param = 2.0
			} else if hovered {
				param = 5.0 + (pulses ? film_breath(film_phase(period)) : 0.6)
			} else if pulses {
				param = 3.0 + film_breath(film_phase(period))
			} else {
				param = 3.6
			}
		case .Secondary, .Toolbar_Icon:
			param = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
		case .Select_Cap:
			param = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
		}
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1, g = 1, b = 1, a = 1,
			corner_radius = rad,
			border_width = 1.0,
			kind = QUAD_SKIN_GEL,
			u0 = variant, v0 = param, u1 = variant, v1 = param,
		})
		if pulses && !pressed do film_record(dl, q0, Film{kind = .Pulse, r = r, period = period, base = hovered ? 5.0 : 3.0})
		return true
	}
	rad := radius > 0 ? radius : r.h * 0.5
	period := f32(math.TAU / 3.8) / max(pulse, 0.01) // the Jaguar button's 1.65 s
	// Crisp 1pt Jaguar gel drop shadow beneath pill
	draw_shadow(dl, r, rad, 2.5, 1.0, Color{0, 0, 0, kind == .Primary ? 0.24 : 0.14})
	variant: f32
	param: f32
	switch kind {
	case .Primary:
		variant = 0.0
		if pulses {
			param = film_breath(film_phase(period))
		} else if pressed {
			param = 1.0
		} else if hovered {
			param = 0.65
		}
	case .Secondary, .Toolbar_Icon:
		variant = 1.0
		param = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
	case .Select_Cap:
		variant = 4.0
		param = pressed ? 2.0 : (hovered ? 1.0 : 0.0)
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = rad,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = variant, v0 = param, u1 = variant, v1 = param,
	})
	if pulses do film_record(dl, q0, Film{kind = .Pulse, r = r, period = period})
	return true
}

// What is behind the lower half of a plain button at `r`, for what has to stand clear of its icon. `flat`
// where the skin draws no button.
skin_button_ground :: proc(th: ^Theme, r: Rect, flat: Color) -> Color {
	sp := theme_skin(th)
	switch sp.button_style {
	case .Flat: return flat
	case .Blades_Gloss:
		if skin_on_footer(r, th) do return mix_rgb(flat, {0, 0, 0, 1}, 0.18, 1) // bare, on the band
		return mix_rgb(surface_color(th, 1), surface_color(th, 3), 0.45, 1)
	case .Luna_Push: return {0.945, 0.94, 0.915, 1}
	case .Classic_3D_Bevel:
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		return {face[0], face[1], face[2], 1}
	case .IOS6_Bezel: return mix_rgb(IOS6_FACE_HI, IOS6_FACE_LO, 0.7, 1)
	case .Aero_Split: return {0.86, 0.86, 0.86, 1}
	case .Aqua_Gel: return {0.91, 0.91, 0.925, 1}
	}
	return flat
}

// How far a floating panel's frame stands out of its rect (`skin_draw_popover_box`, tier 2).
skin_popover_rim :: proc(th: ^Theme) -> f32 {
	return theme_skin(th).chrome_material == .IOS6_Linen ? 5 : 0
}

skin_primary_btn_fg :: #force_inline proc(th: ^Theme) -> Color {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return th.primary_fg
	if sp.button_style == .Classic_3D_Bevel do return th.text
	if sp.button_style == .Blades_Gloss do return th.primary_fg
	if sp.primary_btn_fg[3] > 0.01 do return sp.primary_btn_fg
	return th.primary_fg
}

skin_primary_btn_etch :: #force_inline proc(th: ^Theme) -> Color {
	return theme_skin(th).primary_btn_etch
}

// The colour of the well below, for what is drawn over or in place of it.
skin_input_fill :: proc(th: ^Theme, flat: Color) -> Color {
	#partial switch theme_skin(th).input_style {
	case .Flat: return flat
	case .Blades_Field:
		c := surface_color(th, 3)
		return {c[0], c[1], c[2], 1}
	}
	return {1, 1, 1, 1}
}

// Draws a crisp recessed pure-white input/composer well (Aqua inset bevel, Win95 sunken 3D, or Win7 Aero box).
skin_draw_input_well :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, focused: bool, allow_pill: bool = false) -> bool {
	sp := theme_skin(th)
	if sp.input_style == .Flat do return false
	if sp.input_style == .Blades_Field {
		edge := sp.titlebar_right
		fill := surface_color(th, 3)
		if allow_pill do fill = mix_rgb(surface_color(th, 1), fill, 0.55, 1) // search: quieter than where you write
		fill[3] = 1
		blades_push(dl, r, .Field, fill, Color{edge[0] * 0.55, edge[1] * 0.55, edge[2] * 0.55, 1}, {allow_pill ? radius : min(radius, sp.input_radius), 0, 0}, focused ? 1.0 : 0.0)
		return true
	}
	if sp.input_style == .Luna_Box {
		luna_draw_field(dl, r, focused)
		return true
	}
	if sp.input_style == .Classic_Sunken {
		skin_draw_bevel_box(dl, r, rgba_hex(0xFFFFFF), sp, sunken = true)
		if focused && r.w > 4 && r.h > 4 {
			draw_rect(dl, rect_inset(r, 1.0), {}, 0, sp.focus_halo, 1.0)
		}
		return true
	}
	if sp.input_style == .Aero_Box {
		rad := min(radius, sp.input_radius)
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1.0, g = 1.0, b = 1.0, a = 1.0,
			border_r = sp.focus_halo[0], border_g = sp.focus_halo[1], border_b = sp.focus_halo[2], border_a = sp.focus_halo[3],
			corner_radius = rad,
			border_width = focused ? 2.0 : 0.0,
			shadow_blur = 0.0,
			kind = QUAD_SKIN_INSET_WELL,
			u0 = 1.0, v0 = focused ? 2.0 : 0.0, u1 = 1.0, v1 = focused ? 2.0 : 0.0,
		})
		return true
	}
	rad := allow_pill ? radius : min(radius, sp.input_radius)
	if sp.input_style == .IOS6_Field {
		rim := focused ? sp.focus_halo : th.border_strong
		skin_draw_ios6(dl, r, IOS6_TRACK, 1.0, rgba_hex(0xFFFFFF), rim, min(rad, r.h * 0.5))
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1.0, g = 1.0, b = 1.0, a = 1.0,
		border_r = sp.focus_halo[0], border_g = sp.focus_halo[1], border_b = sp.focus_halo[2], border_a = sp.focus_halo[3],
		corner_radius = rad,
		border_width = focused ? 1.0 : 0.0,
		shadow_blur = focused ? 4.0 : 0.0,
		kind = QUAD_SKIN_INSET_WELL,
		u0 = 0.0, v0 = 0.0, u1 = 0.0, v1 = 0.0,
	})
	return true
}

// Draws a classic OS tooltip (7.css / Windows 7 Aero white-to-lavender-silver gradient + #767676 border + offset shadow).
skin_draw_tooltip :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, alpha: f32) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .IOS6_Linen { // the black Cut | Copy | Paste callout
		hi, lo := rgba_hex(0x6A6A6A, 0.96 * alpha), rgba_hex(0x161616, 0.96 * alpha)
		draw_shadow(dl, r, sp.tooltip_radius, 5.0, 2.0, Color{0, 0, 0, 0.36 * alpha})
		skin_draw_ios6(dl, r, IOS6_BUTTON, 1.0, hi, lo, sp.tooltip_radius)
		return true
	}
	if sp.chrome_material == .Luna {
		draw_shadow(dl, Rect{r.x + 2, r.y + 2, r.w, r.h}, 0, 4.0, 0, Color{0, 0, 0, 0.30 * alpha})
		draw_rect(dl, r, Color{1, 1, 0xE1 / 255.0, alpha}, 0, Color{0, 0, 0, alpha}, 1.0)
		return true
	}
	if sp.chrome_material != .Aero_Glass do return false
	rad := sp.tooltip_radius
	// Exact 7.css [role="tooltip"] drop shadow + crisp vertical #FFFFFF -> #E5E7F1 sheen + #767676 border
	draw_shadow(dl, Rect{r.x + 2.0, r.y + 2.0, r.w, r.h}, rad, 5.0, 2.0, Color{0, 0, 0, 0.30 * alpha})
	draw_rect(dl, r, Color{0xE5 / 255.0, 0xE7 / 255.0, 0xF1 / 255.0, alpha}, rad)
	// Upper bright white sheen half
	top_h := max(1.0, r.h * 0.52)
	old := clip_push(dl, Rect{r.x, r.y, r.w, top_h})
	draw_rect(dl, r, Color{1.0, 1.0, 1.0, 0.92 * alpha}, rad)
	dl.clip = old
	// Inner 1px crisp white bevel + outer 1px #767676 hairline
	if r.w > 6 && r.h > 6 {
		draw_rect(dl, rect_inset(r, 1.0), Color{}, max(0, rad - 1.0), Color{1.0, 1.0, 1.0, 0.90 * alpha}, 1.0)
	}
	draw_rect(dl, r, Color{}, rad, Color{0x76 / 255.0, 0x76 / 255.0, 0x76 / 255.0, alpha}, 1.0)
	return true
}

// Draws iconic Windows 7 Explorer circular blue glass Back / Forward navigation orbs.
skin_draw_nav_orb :: proc(dl: ^Draw_List, r: Rect, icon: UI_Icon, enabled, hov, pressed: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Luna_Push && (icon == .Chevron_Left || icon == .Chevron_Right) {
		luna_draw_orb(dl, r, icon == .Chevron_Right, enabled, hov, pressed)
		return true
	}
	if sp.button_style != .Aero_Split do return false
	d := min(r.w, r.h) - 4.0 // 24pt diameter: exact pixel match with [×|_|□], [|], and [::] in the toolbar row
	if d < 12.0 do return false
	orb := Rect{r.x + (r.w - d) * 0.5, r.y + (r.h - d) * 0.5, d, d}
	cx := orb.x + d * 0.5
	cy := orb.y + d * 0.5
	// Authentic Windows 7 Explorer Back/Forward orbs use horizontal stem arrows (← / →)
	orb_icon := icon
	if icon == .Chevron_Left do orb_icon = .Arrow_Left
	else if icon == .Chevron_Right do orb_icon = .Arrow_Right
	if enabled {
		if hov {
			draw_shadow(dl, orb, d * 0.5, 6.0, 0.5, Color{0.25, 0.72, 0.98, 0.55})
		} else {
			draw_shadow(dl, orb, d * 0.5, 2.5, 0.8, Color{0.05, 0.16, 0.34, 0.28})
		}
		fill := pressed ? rgba_hex(0x1E5CA8) : (hov ? rgba_hex(0x3B9DF2) : rgba_hex(0x2878CE))
		rim  := pressed ? rgba_hex(0x123868) : (hov ? rgba_hex(0x1C5A9C) : rgba_hex(0x194B84))
		draw_push(dl, Quad{
			x = orb.x, y = orb.y, w = d, h = d,
			r = fill[0], g = fill[1], b = fill[2], a = 1.0,
			border_r = rim[0], border_g = rim[1], border_b = rim[2], border_a = 1.0,
			corner_radius = d * 0.5,
			kind = QUAD_SKIN_GEL,
			u0 = 3.0, v0 = 0.0, u1 = 3.0, v1 = 0.0,
		})
		isz := pressed ? f32(13.0) : f32(14.0)
		draw_ui_icon(dl, orb_icon, cx, cy + 0.8, isz, Color{0.05, 0.16, 0.36, 0.72})
		draw_ui_icon(dl, orb_icon, cx - 0.3, cy, isz, rgba_hex(0xFFFFFF))
		draw_ui_icon(dl, orb_icon, cx + 0.3, cy, isz, rgba_hex(0xFFFFFF))
	} else {
		// Disabled Windows 7 Explorer frosted silver-glass circular orb
		draw_push(dl, Quad{
			x = orb.x, y = orb.y, w = d, h = d,
			r = 0.86, g = 0.90, b = 0.94, a = 0.78,
			border_r = 0.54, border_g = 0.60, border_b = 0.68, border_a = 0.82,
			corner_radius = d * 0.5,
			kind = QUAD_SKIN_GEL,
			u0 = 3.0, v0 = 1.0, u1 = 3.0, v1 = 1.0,
		})
		draw_ui_icon(dl, orb_icon, cx, cy, 13.5, Color{0.44, 0.50, 0.58, 0.72})
	}
	return true
}

// Classic Windows 7 Explorer steel-blue search magnifying glass ink (#3B6EA5).
skin_search_icon_color :: #force_inline proc(th: ^Theme) -> Color {
	if theme_skin(th).input_style == .Aero_Box do return rgba_hex(0x3B6EA5)
	return th.text_muted
}

// Classic Windows 7 Explorer section heading navy blue (#003399) for autocomplete & listview group titles.
skin_section_heading_color :: #force_inline proc(th: ^Theme, fallback: Color) -> Color {
	if theme_skin(th).chrome_material == .Aero_Glass do return rgba_hex(0x1E395B)
	return fallback
}

// Classic Windows 7 Task Dialog main instruction heading blue (#003399).
skin_task_title_color :: #force_inline proc(th: ^Theme) -> Color {
	if theme_skin(th).chrome_material == .Aero_Glass do return rgba_hex(0x003399)
	return th.text
}

// Draws a classic Windows 7 Task Dialog recessed #F0F0F0 footer tray (`7.css` `.window.is-bright footer`)
// rounded cleanly inside the dialog's bottom corners.
skin_draw_dialog_footer :: proc(dl: ^Draw_List, dlg_r: Rect, footer_top_y: f32, th: ^Theme) {
	sp := theme_skin(th)
	if sp.chrome_material != .Aero_Glass do return
	inner := rect_inset(dlg_r, 1.0)
	fy := max(inner.y, footer_top_y)
	fh := (inner.y + inner.h) - fy
	if fh <= 2.0 do return
	rad := max(f32(0), sp.dialog_radius - 1.0)
	old := clip_push(dl, Rect{inner.x, fy, inner.w, fh})
	draw_rect(dl, inner, rgba_hex(0xF0F0F0, 1.0), rad)
	dl.clip = old
	draw_rect(dl, Rect{inner.x, fy, inner.w, 1.0}, rgba_hex(0xDFDFDF))
	draw_rect(dl, Rect{inner.x, fy + 1.0, inner.w, 1.0}, Color{1.0, 1.0, 1.0, 0.90})
}

// Whether a dialog with a header (Settings, the command palette, What's new) has it on a bar of its own.
skin_has_dialog_header :: #force_inline proc(th: ^Theme) -> bool {
	m := theme_skin(th).chrome_material
	return m == .Aero_Glass || m == .IOS6_Linen || m == .Luna
}

// How tall that bar is in Settings, and how far what is on it moves for it. 0, 0 without one.
skin_dialog_header :: proc(sp: Skin_Spec) -> (h, dy: f32) {
	#partial switch sp.chrome_material {
	case .Aero_Glass: return 54, 0
	case .IOS6_Linen: return 44, -8 // a navigation bar
	case .Luna: return LUNA_CAP, -15 // a window's caption
	}
	return 0, 0
}

// Where Settings writes the page's name: beside the dialog's own, or under a caption that has room for one.
skin_settings_title_y :: proc(sp: Skin_Spec) -> f32 {
	if sp.chrome_material == .Luna do return LUNA_CAP + 6
	_, dy := skin_dialog_header(sp)
	return 18 + dy
}

// The caption over a dialog that has none of its own. Its close button answers where a press outside
// the dialog closes it, and is grey where the question has to be answered.
skin_draw_dialog_caption :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	if theme_skin(th).chrome_material != .Luna do return
	top, ok := behavior_top_overlay(&g_app.beh)
	luna_draw_dialog_caption(dl, r, ok && rect_contains(top.bounds, r.x + r.w * 0.5, r.y + r.h * 0.5))
}

// How far a dialog's own frame reaches in from its sides.
skin_dialog_frame :: #force_inline proc(sp: Skin_Spec) -> f32 {
	return sp.chrome_material == .Luna ? LUNA_FRAME : 0
}

skin_dialog_close_rect :: proc(dlg, usual: Rect) -> Rect {
	return active_skin_spec().traffic_style == .Luna_Caption ? luna_dialog_close_rect(dlg) : usual
}

skin_draw_dialog_title :: proc(dl: ^Draw_List, text: string, x: f32, r: Rect, max_w, pt: f32, th: ^Theme) {
	sp := theme_skin(th)
	if sp.chrome_material == .Luna {
		luna_draw_caption_text(dl, text, r.x - 10, r, max_w, true)
		return
	}
	skin_draw_etched_text(dl, text, x, r, max_w, pt, skin_title_fg(th, th.text), sp.etched_chrome_text ? .Semibold : .Medium, th)
}

// The fill of a 2-pane dialog's navigation rail, below its header.
skin_draw_dialog_rail :: proc(dl: ^Draw_List, dlg_r, rail_r: Rect, th: ^Theme) {
	sp := theme_skin(th)
	if !skin_has_dialog_header(th) do return
	if sp.chrome_material == .Luna { // the task pane's blue
		body := rect_intersect(rail_r, rect_inset(dlg_r, LUNA_FRAME))
		draw_rect(dl, body, LUNA_BOX)
		return
	}
	inner := rect_inset(dlg_r, 1.0)
	clip_r := rect_intersect(rail_r, inner)
	if clip_r.w <= 0 || clip_r.h <= 0 do return
	rad := max(f32(0), sp.dialog_radius - 1.0)
	old := clip_push(dl, clip_r)
	draw_rect(dl, inner, sp.list_style == .Ruled ? surface_color(th, 3) : rgba_hex(0xF4F6FA, 1.0), rad)
	dl.clip = old
}

// The header bar across the top of a level-5 dialog: frosted sky-blue glass on Aero, silver on iOS 6.
skin_draw_dialog_header :: proc(dl: ^Draw_List, r: Rect, hdr_h: f32, th: ^Theme) {
	sp := theme_skin(th)
	if !skin_has_dialog_header(th) do return
	if sp.chrome_material == .Luna {
		luna_draw_dialog_header(dl, r, min(hdr_h, r.h))
		return
	}
	radius := sp.dialog_radius
	hh := min(hdr_h, r.h)
	hdr_r := Rect{r.x, r.y, r.w, hh}
	if sp.chrome_material == .IOS6_Linen {
		// Taller than the bar, so its lower corners stay square under the clip.
		bar := clip_push(dl, hdr_r)
		skin_draw_ios6(dl, Rect{r.x + 1.0, r.y + 1.0, max(0, r.w - 2.0), hh + radius}, IOS6_BAR, 0, sp.pinstripe_hi, sp.pinstripe_lo, max(0, radius - 1.0)) // inside the sheet's rim
		dl.clip = bar
		draw_rect(dl, Rect{r.x + radius, r.y + 1.0, max(0, r.w - radius * 2), 1.0}, Color{1, 1, 1, 0.85})
		draw_rect(dl, Rect{r.x + 1.0, r.y + hh - 1.0, max(0, r.w - 2.0), 1.0}, sp.divider)
		return
	}
	old := clip_push(dl, hdr_r)
	draw_rect(dl, r, rgba_hex(0xF4F6FA, 1.0), radius)
	draw_push(dl, Quad{
		x = hdr_r.x, y = hdr_r.y, w = hdr_r.w, h = hdr_r.h + radius,
		r = sp.pinstripe_hi[0], g = sp.pinstripe_hi[1], b = sp.pinstripe_hi[2], a = 0.56,
		border_r = sp.pinstripe_lo[0], border_g = sp.pinstripe_lo[1], border_b = sp.pinstripe_lo[2], border_a = 1.0,
		corner_radius = radius,
		border_width = 0,
		kind = QUAD_SKIN_SURFACE,
		u0 = 4.0, v0 = 0.0, u1 = 4.0, v1 = 0.0,
	})
	dl.clip = old
	draw_rect(dl, Rect{r.x + 1.0, r.y + hh - 1.0, max(0, r.w - 2.0), 1.0}, rgba_hex(0x9FB5CE, 1.0))
	draw_rect(dl, Rect{r.x + 1.0, r.y + hh, max(0, r.w - 2.0), 1.0}, Color{1, 1, 1, 0.85})
	// Crisp outer dark glass hairline + inner 1px white bevel
	draw_rect(dl, rect_inset(r, 1.0), Color{}, max(0, radius - 1.0), Color{1, 1, 1, 0.78}, 1.0)
	draw_rect(dl, r, Color{}, radius, Color{0.10, 0.18, 0.28, 0.62}, 1.0)
}

// Helper for crisp pure-white dialog body fill below the Aero glass header without overwriting rounded dialog corners.
skin_draw_dialog_white_body :: proc(dl: ^Draw_List, dlg_r, body_r: Rect, th: ^Theme) {
	sp := theme_skin(th)
	if !skin_has_dialog_header(th) do return
	if sp.chrome_material == .Luna {
		draw_rect(dl, rect_intersect(body_r, rect_inset(dlg_r, LUNA_FRAME)), Color{1, 1, 1, 1})
		return
	}
	rad := max(f32(0), sp.dialog_radius - 1.0)
	clip_r := rect_intersect(body_r, rect_inset(dlg_r, 1.0))
	if clip_r.w <= 0 || clip_r.h <= 0 do return
	old := clip_push(dl, clip_r)
	draw_rect(dl, rect_inset(dlg_r, 1.0), rgba_hex(0xFFFFFF, 1.0), rad)
	dl.clip = old
}

// Unified popover/menu/toast container for components that don't go through `draw_surface`.
skin_draw_popover_box :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, level: int = 4, fallback_r: f32 = 12.0, alpha: f32 = 1.0, shadow_tier: int = 2) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		bg := surface_color(th, level)
		bg[3] *= alpha
		skin_draw_bevel_box(dl, r, bg, sp, sunken = false)
		return true
	}
	if sp.chrome_material == .Luna {
		luna_draw_menu(dl, r, surface_color(th, level), alpha, shadow_tier >= 1)
		return true
	}
	rad := skin_surface_radius(th, level, fallback_r)
	if sp.chrome_material == .IOS6_Linen && shadow_tier >= 2 {
		skin_draw_ios6_popover(dl, r, th, level, rad, alpha)
		return true
	}
	if sp.chrome_material == .Blades {
		if shadow_tier >= 1 do draw_shadow(dl, r, rad, 14.0, 4.0, Color{0, 0, 0, 0.34 * alpha})
		blades_draw_box(dl, r, rad, surface_color(th, level), th, 0, alpha, level >= 5)
		return true
	}
	if sp.chrome_material == .Aero_Glass {
		// Exact 7.css [role="menu"]: #F0F0F0 surface, crisp 1px #0006 border, classic drop shadow 4px 4px 3px
		if shadow_tier >= 1 {
			draw_shadow(dl, Rect{r.x + 2.0, r.y + 2.0, r.w, r.h}, rad, 5.0, 2.0, Color{0, 0, 0, 0.34 * alpha})
		}
		bg := surface_color(th, level)
		bg[3] *= alpha
		draw_rect(dl, r, bg, rad, Color{0, 0, 0, 0.42 * alpha}, 1.0)
		if r.w > 8 && r.h > 8 {
			draw_rect(dl, rect_inset(r, 1.0), Color{}, max(0, rad - 1.0), Color{1, 1, 1, 0.85 * alpha}, 1.0)
		}
		return true
	}
	if shadow_tier >= 2 {
		draw_shadow(dl, r, rad, 18.0, 6.0, Color{0, 0, 0, 0.22 * alpha})
		draw_shadow(dl, r, rad, 3.0, 1.0, Color{0, 0, 0, 0.12 * alpha})
	} else if shadow_tier == 1 {
		draw_shadow(dl, r, rad, 10.0, 3.0, Color{0, 0, 0, 0.14 * alpha})
	}
	bg := surface_color(th, level)
	bg[3] *= alpha
	bdr := th.border_strong
	bdr[3] *= alpha
	draw_rect(dl, r, bg, rad, bdr, 1.0)
	// Subtle crisp inner white highlight along top edge for classic Aqua/OS polish
	if r.w > 8 && r.h > 8 {
		draw_rect(dl, Rect{r.x + 1, r.y + 1, r.w - 2, 1}, Color{1, 1, 1, 0.72 * alpha})
	}
	return true
}

// Draws a skin-styled inset/etched sidebar or inline card (Feature Tips, Update Note, etc.).
skin_draw_card :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, hovered: bool = false, alpha: f32 = 1.0, fallback_r: f32 = 12.0) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		bg := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		if hovered do bg = Color{min(1.0, bg[0] + 0.04), min(1.0, bg[1] + 0.04), min(1.0, bg[2] + 0.04), alpha}
		else do bg[3] = alpha
		skin_draw_bevel_box(dl, r, bg, sp, sunken = false)
		return true
	}
	rad := min(fallback_r, sp.card_radius)
	if sp.chrome_material == .Luna { // a group box
		draw_rect(dl, r, hovered ? rgba_hex(0xF3F6FE, alpha) : rgba_hex(0xFFFFFF, alpha), rad, rgba_hex(0xD0D0BF, alpha), 1.0)
		return true
	}
	if sp.chrome_material == .IOS6_Linen { // a grouped cell, etched into what it is on
		draw_rect(dl, Rect{r.x, r.y + 1.0, r.w, r.h}, Color{1, 1, 1, 0.85 * alpha}, rad)
		edge := rgba_hex(0xA6A9B1, alpha)
		draw_rect(dl, r, edge, rad)
		lo := hovered ? rgba_hex(0xDCE6F8, alpha) : rgba_hex(0xEEF0F4, alpha)
		skin_draw_ios6(dl, rect_inset(r, 1.0), IOS6_BAR, 0, Color{1, 1, 1, alpha}, lo, max(0, rad - 1.0))
		return true
	}
	if sp.chrome_material == .Blades {
		c := surface_color(th, 3)
		c[3] = hovered ? 0.62 : 0.40
		blades_draw_box(dl, r, rad, c, th, 0, alpha)
		return true
	}
	draw_shadow(dl, r, rad, 3.0, 1.0, Color{0, 0, 0, 0.08 * alpha})
	bg := hovered ? Color{0.93, 0.96, 1.0, 0.96 * alpha} : Color{0.985, 0.985, 0.99, 0.94 * alpha}
	bdr := hovered ? Color{0.34, 0.56, 0.85, 0.85 * alpha} : Color{0.66, 0.66, 0.68, 0.90 * alpha}
	draw_rect(dl, r, bg, rad, bdr, 1.0)
	if r.w > 6 && r.h > 6 {
		// Subtle recessed/etched Aqua top sheen inside the card
		draw_rect(dl, Rect{r.x + 1.5, r.y + 1.0, r.w - 3.0, 1.0}, Color{1, 1, 1, 0.85 * alpha})
	}
	return true
}

// Draws a classic recessed group box for grouped sidebar rows (e.g., split-pane session groups).
skin_draw_split_group :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.list_style == .Ruled { // its rows on one tint, from edge to edge
		draw_rect(dl, Rect{r.x - SBG_MARGIN, r.y - 1.0, r.w + SBG_MARGIN * 2, r.h + 2.0}, rgba_hex(0xE8EDF6))
		return true
	}
	if sp.chrome_material == .Classic_Bevel {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		skin_draw_bevel_box(dl, r, face, sp, sunken = true, soft = true)
		return true
	}
	if sp.chrome_material == .Luna {
		draw_rect(dl, r, Color{1, 1, 1, 0.45}, 0, rgba_hex(0x9DB4E6), 1.0)
		return true
	}
	rad := sp.group_radius
	if sp.chrome_material == .Blades {
		blades_draw_split_ground(dl, r, th) // skin_blades.odin
		return true
	}
	// Authentic Mac OS X NSBox recessed group well over pinstripes (cleanly frames sharp r=2 selected rows)
	draw_rect(dl, r, Color{0, 0, 0, 0.045}, rad, Color{0.72, 0.72, 0.75, 0.85}, 1.0)
	if r.w > 8 && r.h > 6 {
		draw_rect(dl, Rect{r.x + 2, r.y + r.h, r.w - 4, 1.0}, Color{1, 1, 1, 0.72})
	}
	return true
}

// Draws a classic OS split-pane divider + authentic handle on hover/drag.
skin_draw_split_divider :: proc(dl: ^Draw_List, ln: Rect, is_col, active, hovered: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	if sp.chrome_material == .Classic_Bevel {
		line_col := active ? sp.selection_top : (hovered ? sp.bevel_lo : sp.bevel_lo_inner)
		draw_rect(dl, ln, line_col)
		if is_col {
			draw_rect(dl, Rect{ln.x, ln.y + 1.0, ln.w, 1.0}, sp.bevel_hi)
		} else {
			draw_rect(dl, Rect{ln.x + 1.0, ln.y, 1.0, ln.h}, sp.bevel_hi)
		}
		if active || hovered {
			cx := ln.x + ln.w * 0.5
			cy := ln.y + ln.h * 0.5
			grip := is_col ? Rect{cx - 16.0, cy - 3.0, 32.0, 6.0} : Rect{cx - 3.0, cy - 16.0, 6.0, 32.0}
			face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
			skin_draw_bevel_box(dl, grip, active ? sp.selection_top : face, sp, sunken = active, soft = true)
		}
		return true
	}
	if sp.chrome_material == .Blades {
		c := sp.titlebar_right
		if is_col do skin_draw_row_rule(dl, ln.x, ln.y, ln.w, th)
		else { // between the header and the footer band
			_, h := blades_window()
			top := max(ln.y, blades_header_h() + 6.0)
			bot := min(ln.y + ln.h, h - sp.footer_band - 6.0)
			draw_rect(dl, Rect{ln.x, top, 1.0, max(0, bot - top)}, Color{c[0], c[1], c[2], active || hovered ? 1.0 : 0.80})
			draw_rect(dl, Rect{ln.x + 1.0, top, 1.0, max(0, bot - top)}, Color{1, 1, 1, active || hovered ? 0.60 : 0.20})
		}
		return true
	}
	if sp.chrome_material == .Luna { // the face between two fields, as wide as it is grabbed
		if is_col do draw_rect(dl, Rect{ln.x, ln.y - 1, ln.w, 3}, LUNA_FACE)
		else do draw_rect(dl, Rect{ln.x - 1, ln.y, 3, ln.h}, LUNA_FACE)
		draw_rect(dl, ln, active || hovered ? sp.focus_halo : sp.divider)
		return true
	}
	line_col := active ? sp.focus_halo : (hovered ? rgba_hex(0x6C6C70) : sp.divider)
	draw_rect(dl, ln, line_col)
	// Subtle bright bevel edge beside the 1px divider rule
	if is_col {
		draw_rect(dl, Rect{ln.x, ln.y + 1.0, ln.w, 1.0}, Color{1, 1, 1, 0.65})
	} else {
		draw_rect(dl, Rect{ln.x + 1.0, ln.y, 1.0, ln.h}, Color{1, 1, 1, 0.65})
	}
	if !active && !hovered do return true
	// Classic OS split-pane centered dimple dot cluster / grab pill
	cx := ln.x + ln.w * 0.5
	cy := ln.y + ln.h * 0.5
	pill := is_col ? Rect{cx - 18.0, cy - 3.0, 36.0, 6.0} : Rect{cx - 3.0, cy - 18.0, 6.0, 36.0}
	_ = skin_draw_button(dl, pill, 3.0, th, active ? .Primary : .Secondary, hovered, active, -1.0)
	dot_col := active ? skin_primary_btn_fg(th) : Color{0.36, 0.36, 0.40, 0.85}
	for off in ([3]f32{-6.0, 0.0, 6.0}) {
		dx := is_col ? cx + off - 1.0 : cx - 1.0
		dy := is_col ? cy - 1.0 : cy + off - 1.0
		draw_rect(dl, Rect{dx, dy, 2.0, 2.0}, dot_col, 1.0)
	}
	return true
}

// Draws a classic OS sidebar resize handle along the sidebar/workspace seam when hovered or dragged.
skin_draw_sidebar_seam_grip :: proc(dl: ^Draw_List, x, height: f32, active: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.id == .Default do return false
	return skin_draw_split_divider(dl, Rect{x, 0, 1.0, height}, false, active, true, th)
}

// Unified menu/popover row highlight (full-row glossy, Win95 solid, or Aero icy-blue glass selection bar).
skin_draw_menu_row :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, active: bool, fallback_r: f32 = 8.0, destructive: bool = false) -> bool {
	if !active do return false
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	if destructive && sp.selection_style != .Blades_Light { // there the row is lit as any other, and its ink is red
		if sp.selection_style == .Aero_Glass_Row {
			draw_rect(dl, r, Color{0.99, 0.88, 0.88, 0.96}, max(f32(0), sp.row_radius), Color{0.82, 0.42, 0.42, 0.95}, 1.0)
		} else {
			draw_rect(dl, r, Color{0.80, 0.16, 0.16, 0.96}, max(f32(0), sp.row_radius))
		}
		return true
	}
	return skin_draw_selection_row(dl, r, max(f32(0), sp.row_radius), th)
}

// Draws a crisp secondary sub-toolbar strip (Browser, Phone, Diff/Files, Plugin toolbars).
skin_draw_toolbar_strip :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	if sp.chrome_material == .IOS6_Linen {
		skin_draw_ios6(dl, r, IOS6_BAR, 0, sp.pinstripe_hi, sp.pinstripe_lo)
		draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.divider)
		return true
	}
	if sp.chrome_material == .Luna {
		luna_draw_bar(dl, r)
		return true
	}
	if sp.chrome_material == .Aero_Glass {
		// Authentic Windows 7 Explorer glossy teal-blue/silver Command Bar (#F1F5FB -> #E4ECF7 + #CCD9EA rule)
		top_c := rgba_hex(0xF1F5FB)
		bot_c := rgba_hex(0xE4ECF7)
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = top_c[0], g = top_c[1], b = top_c[2], a = 1.0,
			border_r = bot_c[0], border_g = bot_c[1], border_b = bot_c[2], border_a = 1.0,
			corner_radius = 0,
			kind = QUAD_SKIN_SURFACE,
			u0 = 5.0, v0 = 0.0, u1 = 5.0, v1 = 0.0,
		})
		return true
	}
	if sp.chrome_material == .Blades {
		c := sp.titlebar_right
		draw_rect(dl, r, surface_color(th, 1))
		draw_rect(dl, r, Color{c[0], c[1], c[2], 0.24})
		skin_draw_row_rule(dl, r.x, r.y + r.h - 2.0, r.w, th)
		return true
	}
	_ = skin_draw_chrome_backdrop(dl, r, th, 0, 0)
	if !skin_draw_groove(dl, r.x, r.y + r.h - 2.0, r.w, th) {
		draw_rect(dl, Rect{r.x, r.y + r.h - 1.0, r.w, 1.0}, sp.divider)
	}
	return true
}

// Draws a skin-styled tab / segment button (Blue Gel, Classic 3D Bevel, or Aero Split).
skin_draw_tab :: proc(dl: ^Draw_List, r: Rect, active, hovered: bool, th: ^Theme, radius: f32 = -1.0) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Luna_Push {
		luna_draw_tab(dl, r, active, hovered)
		return true
	}
	if sp.button_style == .Classic_3D_Bevel {
		if active {
			draw_rect(dl, r, sp.selection_top, 0)
			skin_draw_bevel_box(dl, r, sp.selection_top, sp, sunken = true, soft = true)
		} else {
			face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
			if hovered do face = Color{min(1.0, face[0] + 0.04), min(1.0, face[1] + 0.04), min(1.0, face[2] + 0.04), 1.0}
			skin_draw_bevel_box(dl, r, face, sp, sunken = false)
		}
		return true
	}
	rad := radius >= 0 ? radius : r.h * 0.5
	if sp.button_style == .IOS6_Bezel { // the chosen segment is pushed in
		if active do skin_draw_ios6(dl, r, IOS6_BUTTON, 10.0, rgba_hex(0x949AA5), rgba_hex(0xA3A9B4), min(rad, sp.control_radius))
		else do return skin_draw_button(dl, r, min(rad, sp.control_radius), th, .Secondary, hovered, false, -1.0)
		return true
	}
	if active {
		return skin_draw_button(dl, r, rad, th, .Primary, hovered, false, -1.0)
	}
	return skin_draw_button(dl, r, rad, th, .Secondary, hovered, false, -1.0)
}

// High-contrast label color for skin-styled tabs/segments.
skin_tab_fg :: #force_inline proc(th: ^Theme, active, hovered: bool, fallback: Color) -> Color {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return fallback
	if sp.button_style == .Luna_Push do return th.text
	if active do return sp.button_style == .IOS6_Bezel ? rgba_hex(0xFFFFFF) : sp.primary_btn_fg
	return hovered ? th.text : th.text_secondary
}

// Outer frame for segmented controls (Interact|Pin, Unified|Split, Last turn|Uncommitted|Branch|Commits).
skin_draw_segmented_bar :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		skin_draw_bevel_box(dl, r, sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0), sp, sunken = true, soft = true)
		return true
	}
	if sp.button_style == .IOS6_Bezel do return skin_draw_button(dl, r, sp.control_radius, th, .Secondary, false, false, -1.0)
	if sp.button_style == .Luna_Push { // the line its tabs stand on
		draw_rect(dl, Rect{r.x, r.y + r.h - 1, r.w, 1}, rgba_hex(0x919B9C))
		return true
	}
	rad := min(r.h * 0.5, 6.0)
	draw_rect(dl, r, Color{0, 0, 0, 0.04}, rad, Color{0.68, 0.68, 0.70, 0.85}, 1.0)
	return true
}

// Draws a glossy Aqua jewel orb dot (e.g. recording dot, status jewel, or color swatch) reusing Kind 34 variant 3.
skin_draw_jewel_dot :: proc(dl: ^Draw_List, r: Rect, fill, rim: Color, alpha: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Luna_Push do return skin_draw_tinted_tile(dl, r, Color{fill[0], fill[1], fill[2], 1}, r.h, th, alpha)
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = fill[0], g = fill[1], b = fill[2], a = alpha,
		border_r = rim[0], border_g = rim[1], border_b = rim[2], border_a = alpha,
		corner_radius = min(r.w, r.h) * 0.5,
		kind = QUAD_SKIN_GEL,
		u0 = 3.0, v0 = 0.0, u1 = 3.0, v1 = 0.0,
	})
	return true
}

// Draws a glossy colored rounded tile (e.g. custom project folder badge or selected color icon tile).
skin_draw_tinted_tile :: proc(dl: ^Draw_List, r: Rect, fill: Color, radius: f32, th: ^Theme, alpha: f32 = 1.0) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	rad := min(radius, min(r.w, r.h) * 0.32)
	base := Color{fill[0], fill[1], fill[2], fill[3] * alpha}
	if sp.button_style == .Luna_Push { // as the caption's tiles: lit at the upper left, a white line round it
		draw_rect(dl, r, mix_rgb(base, {1, 1, 1, 1}, 0.62, base[3]), 3.0)
		luna_push(dl, rect_inset(r, 1), LUNA_GRAD, 0, mix_rgb(base, {1, 1, 1, 1}, 0.34, base[3]), base, 2)
		return true
	}
	rim  := Color{fill[0] * 0.52, fill[1] * 0.52, fill[2] * 0.52, 0.92 * alpha}
	draw_rect(dl, r, base, rad, rim, 1.0)
	// Upper glass specular reflection cap
	gloss := Rect{r.x + 1.5, r.y + 1.0, max(1.0, r.w - 3.0), max(1.0, r.h * 0.44)}
	draw_rect(dl, gloss, Color{1, 1, 1, 0.34 * alpha}, max(1.0, rad - 1.0))
	// Subtle lower internal caustic brighten
	bot := Rect{r.x + 2.0, r.y + r.h * 0.64, max(1.0, r.w - 4.0), max(1.0, r.h * 0.28)}
	draw_rect(dl, bot, Color{1, 1, 1, 0.14 * alpha}, max(1.0, rad - 1.0))
	return true
}

// Draws a skin-appropriate selection/hover halo ring around circular color swatches.
skin_draw_swatch_ring :: proc(dl: ^Draw_List, ring: Rect, selected, hovered: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	accent := sp.selection_style == .Aero_Glass_Row ? sp.focus_halo : sp.selection_bot
	if selected {
		draw_rect(dl, rect_inset(ring, -1.0), {}, (ring.w + 2.0) * 0.5, Color{sp.focus_halo[0], sp.focus_halo[1], sp.focus_halo[2], 0.50}, 2.0)
		draw_rect(dl, ring, {}, ring.w * 0.5, accent, 1.5)
		return true
	}
	if hovered {
		draw_rect(dl, ring, {}, ring.w * 0.5, Color{accent[0], accent[1], accent[2], 0.55}, 1.5)
		return true
	}
	return false
}

// Classic OS search field well (Jaguar recessed capsule pill, Win95 sunken box, or Win7 Aero recessed box).
skin_draw_search_pill :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, hovered: bool = false) -> bool {
	sp := theme_skin(th)
	if sp.input_style == .Classic_Sunken || sp.input_style == .Luna_Box {
		return skin_draw_input_well(dl, r, 0, th, hovered, allow_pill = false)
	}
	if sp.input_style == .Aero_Box {
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1.0, g = 1.0, b = 1.0, a = 1.0,
			border_r = sp.focus_halo[0], border_g = sp.focus_halo[1], border_b = sp.focus_halo[2], border_a = sp.focus_halo[3],
			corner_radius = sp.input_radius,
			border_width = hovered ? 1.0 : 0.0,
			shadow_blur = 0.0,
			kind = QUAD_SKIN_INSET_WELL,
			u0 = 1.0, v0 = hovered ? 1.0 : 0.0, u1 = 1.0, v1 = hovered ? 1.0 : 0.0,
		})
		return true
	}
	return skin_draw_input_well(dl, r, r.h * 0.5, th, hovered, allow_pill = true)
}

// Draws a translucent skin hover highlight with hairline edge (used on list rows).
skin_draw_hover_row :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, opacity: f32 = 1.0) -> bool {
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	rad := sp.row_radius >= 0 ? sp.row_radius : radius
	if sp.selection_style == .Classic_Solid {
		fill := Color{sp.selection_top[0], sp.selection_top[1], sp.selection_top[2], 0.14 * opacity}
		bdr  := Color{sp.selection_top[0], sp.selection_top[1], sp.selection_top[2], 0.42 * opacity}
		draw_rect(dl, r, fill, rad, bdr, 1.0)
		return true
	}
	if sp.selection_style == .Blades_Light {
		if th.text[0] > 0.5 { // on the panel, under light words: a shade, as more light would take the words away
			draw_rect(dl, r, dim(th.hover_fill, opacity))
			return true
		}
		blades_draw_row_light(dl, r, th, 0.42 * opacity)
		return true
	}
	if sp.selection_style == .Aero_Glass_Row {
		fill := Color{sp.hover_bot[0], sp.hover_bot[1], sp.hover_bot[2], sp.hover_bot[3] * opacity}
		bdr  := Color{sp.hover_border[0], sp.hover_border[1], sp.hover_border[2], sp.hover_border[3] * opacity}
		draw_rect(dl, r, fill, rad, bdr, 1.0)
		if r.w > 6 && r.h > 6 {
			draw_rect(dl, Rect{r.x + 1.5, r.y + 1.0, r.w - 3.0, 1.0}, Color{1.0, 1.0, 1.0, 0.45 * opacity})
		}
		return true
	}
	fill := Color{sp.hover_top[0], sp.hover_top[1], sp.hover_top[2], sp.hover_top[3] * opacity}
	bdr  := Color{sp.hover_border[0], sp.hover_border[1], sp.hover_border[2], sp.hover_border[3] * opacity}
	draw_rect(dl, r, fill, rad, bdr, 1.0)
	return true
}

// Draws a classic 2px etched horizontal groove (1px dark line + 1px white bottom highlight).
skin_draw_groove :: proc(dl: ^Draw_List, x, y, w: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material == .Flat do return false
	if sp.chrome_material == .Blades {
		if sp.footer_band <= 0.5 do skin_draw_row_rule(dl, x, y, w, th) // the footer band has its own edge
		return true
	}
	line_c := sp.chrome_material == .Classic_Bevel || sp.chrome_material == .Luna ? sp.bevel_lo_inner : (sp.chrome_material == .Aero_Glass ? Color{0, 0, 0, 0.22} : (sp.chrome_material == .IOS6_Linen ? th.border : rgba_hex(0xB4B4B4)))
	draw_rect(dl, Rect{x, y, w, 1.0}, line_c)
	draw_rect(dl, Rect{x, y + 1.0, w, 1.0}, Color{1, 1, 1, 0.90})
	return true
}

// Draws a project badge tile (Aqua Blue Gel, Classic Win95 3D folder badge, or Win7 Aero sky tile).
skin_draw_folder_badge :: proc(dl: ^Draw_List, r: Rect, label: string, th: ^Theme, alpha: f32) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Classic_3D_Bevel {
		skin_draw_bevel_box(dl, r, rgba_hex(0xE8C96A, alpha), sp, sunken = false, soft = true)
		if len(label) > 0 {
			lw := measure_text(label, 8.5, .Bold)
			draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, Color{0, 0, 0, alpha}, .Bold)
		}
		return true
	}
	if sp.button_style == .Luna_Push { // a yellow folder
		luna_draw_folder(dl, r, alpha)
		if len(label) > 0 {
			lw := measure_text(label, 8.5, .Bold)
			draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, Rect{r.x, r.y + r.h * 0.12, r.w, r.h * 0.88}, 8.5, rgba_hex(0x4A3200, alpha), .Bold)
		}
		return true
	}
	if sp.button_style == .Blades_Gloss {
		c := sp.titlebar_right
		silver := sp.chrome_bg
		silver[3] = alpha
		blades_push(dl, r, .Button, silver, Color{c[0] * 0.62, c[1] * 0.62, c[2] * 0.62, 1}, {3.5, 0, 0})
		if len(label) > 0 {
			lw := measure_text(label, 8.5, .Bold)
			ink := Color{0x08 / 255.0, 0x16 / 255.0, 0x08 / 255.0, alpha}
			draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, ink, .Bold)
		}
		return true
	}
	if sp.button_style == .Aero_Split {
		top_c := Color{0xDC / 255.0, 0xEB / 255.0, 0xFC / 255.0, alpha}
		bot_c := Color{0xA8 / 255.0, 0xCE / 255.0, 0xF5 / 255.0, alpha}
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = top_c[0], g = top_c[1], b = top_c[2], a = alpha,
			border_r = bot_c[0], border_g = bot_c[1], border_b = bot_c[2], border_a = alpha,
			corner_radius = 2.5,
			kind = QUAD_SKIN_SURFACE,
			u0 = 6.0, v0 = 0.0, u1 = 6.0, v1 = 0.0,
		})
		if len(label) > 0 {
			lw := measure_text(label, 8.5, .Semibold)
			draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, Color{0x12 / 255.0, 0x35 / 255.0, 0x62 / 255.0, alpha}, .Semibold)
		}
		return true
	}
	if sp.button_style == .IOS6_Bezel { // a small Home screen icon
		c := th.primary_bg
		hi := Color{c[0] + (1 - c[0]) * 0.45, c[1] + (1 - c[1]) * 0.45, c[2] + (1 - c[2]) * 0.45, alpha}
		skin_draw_ios6(dl, r, IOS6_BUTTON, 1.0, hi, Color{c[0], c[1], c[2], alpha}, 3.5)
		if len(label) > 0 {
			lw := measure_text(label, 8.5, .Bold)
			draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, Color{1, 1, 1, alpha}, .Bold)
		}
		return true
	}
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = 1, g = 1, b = 1, a = alpha,
		corner_radius = 4.0,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = 0.0, v0 = 0.25, u1 = 0.0, v1 = 0.25,
	})
	if len(label) > 0 {
		lw := measure_text(label, 8.5, .Bold)
		draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, Rect{r.x, r.y + 0.5, r.w, r.h}, 8.5, Color{0.06, 0.20, 0.46, 0.65 * alpha}, .Bold)
		draw_text_centered_y(dl, label, r.x + (r.w - lw) * 0.5, r, 8.5, Color{1, 1, 1, alpha}, .Bold)
	}
	return true
}

// Draws a standalone classic scrollbar thumb (used by skin_draw_scrollbar and compact popups like notes slash menu).
skin_draw_scrollbar_thumb :: proc(dl: ^Draw_List, thumb_r: Rect, th: ^Theme, hover_t: f32 = 0.0, pressed: bool = false) -> bool {
	sp := theme_skin(th)
	switch sp.scrollbar_style {
	case .Overlay:
		return false
	case .Aqua_Gel_Track:
		draw_push(dl, Quad{
			x = thumb_r.x, y = thumb_r.y, w = thumb_r.w, h = thumb_r.h,
			r = 1, g = 1, b = 1, a = 1,
			corner_radius = thumb_r.w * 0.5,
			border_width = 1.0,
			kind = QUAD_SKIN_GEL,
			u0 = 2.0, v0 = 0.0, u1 = 2.0, v1 = 0.0,
		})
		return true
	case .Classic_3D_Track:
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		skin_draw_bevel_box(dl, thumb_r, face, sp, sunken = false)
		return true
	case .Luna_Track:
		luna_draw_thumb(dl, thumb_r, hover_t > 0.5, pressed)
		return true
	case .Aero_Track:
		state := pressed ? f32(2.0) : clamp(hover_t, 0.0, 1.0)
		draw_push(dl, Quad{
			x = thumb_r.x, y = thumb_r.y, w = thumb_r.w, h = thumb_r.h,
			r = 1, g = 1, b = 1, a = 1,
			corner_radius = min(thumb_r.w * 0.5, 2.5),
			border_width = 1.0,
			kind = QUAD_SKIN_GEL,
			u0 = 7.0, v0 = state, u1 = 7.0, v1 = state,
		})
		return true
	}
	return false
}

// Draws an authentic classic scrollbar track + thumb (Aqua Gel, Win95 3D, or Windows 7 Aero).
skin_draw_scrollbar :: proc(dl: ^Draw_List, vp: Rect, sa: ^Scroll_Area, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.scrollbar_style == .Overlay do return false
	if sa.content_h <= vp.h + 1.0 do return true
	if sp.scrollbar_style == .Luna_Track {
		luna_draw_scrollbar(dl, vp, sa)
		return true
	}
	is_aero := sp.scrollbar_style == .Aero_Track
	track_w: f32 = is_aero ? 16.0 : 15.0
	track_r := Rect{vp.x + vp.w - track_w, vp.y, track_w, vp.h}
	if sp.scrollbar_style == .Classic_3D_Track {
		draw_rect(dl, track_r, sp.bevel_hi_inner, 0)
		draw_rect(dl, Rect{track_r.x, track_r.y, 1, track_r.h}, sp.bevel_lo_inner)
		cap_h := min(track_w, vp.h * 0.25)
		top_cap := Rect{track_r.x, track_r.y, track_w, cap_h}
		bot_cap := Rect{track_r.x, track_r.y + track_r.h - cap_h, track_w, cap_h}
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		skin_draw_bevel_box(dl, top_cap, face, sp, sunken = false)
		skin_draw_bevel_box(dl, bot_cap, face, sp, sunken = false)
		draw_ui_icon(dl, .Chevron_Up, top_cap.x + top_cap.w * 0.5, top_cap.y + top_cap.h * 0.5, 9.0, th.text)
		draw_ui_icon(dl, .Chevron_Down, bot_cap.x + bot_cap.w * 0.5, bot_cap.y + bot_cap.h * 0.5, 9.0, th.text)
		inner_y := track_r.y + cap_h
		usable_h := max(1.0, track_r.h - cap_h * 2.0)
		max_scroll := max(1.0, sa.content_h - vp.h)
		thumb_h := clamp((vp.h / sa.content_h) * usable_h, 24.0, usable_h)
		travel := max(1.0, usable_h - thumb_h)
		frac := clamp(sa.offset / max_scroll, 0.0, 1.0)
		thumb_r := Rect{track_r.x, inner_y + frac * travel, track_w, thumb_h}
		skin_draw_bevel_box(dl, thumb_r, face, sp, sunken = false)
		return true
	}
	track_mode := is_aero ? f32(7.0) : f32(2.0)
	draw_push(dl, Quad{
		x = track_r.x, y = track_r.y, w = track_r.w, h = track_r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = 0,
		kind = QUAD_SKIN_SURFACE,
		u0 = track_mode, v0 = 1.0, u1 = track_mode, v1 = 1.0,
	})
	cap_h: f32 = (is_aero && vp.h >= 72.0) ? 16.0 : 0.0
	if cap_h > 0 {
		// Exact 7.css Windows 7 scrollbar up/down arrow end-cap buttons
		top_cap := Rect{track_r.x + 1.0, vp.y + 1.0, track_w - 2.0, cap_h - 1.0}
		bot_cap := Rect{track_r.x + 1.0, vp.y + vp.h - cap_h, track_w - 2.0, cap_h - 1.0}
		if sa.hover_t.value > 0.08 {
			ha := clamp(sa.hover_t.value, 0.0, 1.0)
			cap_bg := Color{0xEA / 255.0, 0xF6 / 255.0, 0xFD / 255.0, 0.72 * ha}
			cap_bd := Color{0x3C / 255.0, 0x7F / 255.0, 0xB1 / 255.0, 0.62 * ha}
			draw_rect(dl, top_cap, cap_bg, 2.0, cap_bd, 1.0)
			draw_rect(dl, bot_cap, cap_bg, 2.0, cap_bd, 1.0)
		}
		arr_col := sa.hover_t.value > 0.25 ? rgba_hex(0x1E395B) : rgba_hex(0x525A62)
		cx := math.round(track_r.x + track_w * 0.5)
		// Crisp pixel-snapped Windows 7 ▲ triangle (top cap)
		ty := math.round(top_cap.y + top_cap.h * 0.5) - 2.0
		draw_rect(dl, Rect{cx - 0.5, ty, 1.0, 1.0}, arr_col)
		draw_rect(dl, Rect{cx - 1.5, ty + 1.0, 3.0, 1.0}, arr_col)
		draw_rect(dl, Rect{cx - 2.5, ty + 2.0, 5.0, 1.0}, arr_col)
		draw_rect(dl, Rect{cx - 3.5, ty + 3.0, 7.0, 1.0}, arr_col)
		// Crisp pixel-snapped Windows 7 ▼ triangle (bottom cap)
		by := math.round(bot_cap.y + bot_cap.h * 0.5) - 2.0
		draw_rect(dl, Rect{cx - 3.5, by, 7.0, 1.0}, arr_col)
		draw_rect(dl, Rect{cx - 2.5, by + 1.0, 5.0, 1.0}, arr_col)
		draw_rect(dl, Rect{cx - 1.5, by + 2.0, 3.0, 1.0}, arr_col)
		draw_rect(dl, Rect{cx - 0.5, by + 3.0, 1.0, 1.0}, arr_col)
	}
	max_scroll := max(1.0, sa.content_h - vp.h)
	pad_y := cap_h > 0 ? cap_h + 1.0 : f32(3.0)
	usable_h := max(1.0, vp.h - pad_y * 2.0)
	thumb_h := clamp((vp.h / sa.content_h) * usable_h, 28.0, usable_h)
	travel := max(1.0, usable_h - thumb_h)
	frac := clamp(sa.offset / max_scroll, 0.0, 1.0)
	inset_x := is_aero ? f32(1.0) : f32(1.5)
	thumb_r := Rect{track_r.x + inset_x, vp.y + pad_y + frac * travel, track_w - inset_x * 2.0, thumb_h}
	_ = skin_draw_scrollbar_thumb(dl, thumb_r, th, sa.hover_t.value, sa.dragging)
	return true
}

skin_has_progress_bar :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).progress_style != .Matrix_Dots
}

// What a progress bar is drawn from, without the theme: ca_film.odin draws the steps of its cycle later.
Skin_Bar :: struct {
	style:      Skin_Progress_Style,
	fill, edge: Color,
	bevel:      [4]Color, // hi, hi_inner, lo_inner, lo
}

// Seconds for a bar `w` points wide to come round to where it was.
skin_bar_period :: proc(style: Skin_Progress_Style, w: f32) -> f32 {
	switch style {
	case .Matrix_Dots:
	case .Classic_Blocks: return (w - 4.0 + 40.0) / 68.0
	case .Aqua_Barber_Pole: return 1.0 / 1.45
	case .Aero_Green_Sweep: return 1.0 / 0.38
	case .Blades_Tube: return 1.0 / 0.55
	case .Luna_Blocks: return (w - 6.0 + LUNA_BLOCK_W * LUNA_BLOCKS) / 90.0
	}
	return 1
}

// A bar at `u`, 0..1 through its cycle.
skin_bar_quads :: proc(dl: ^Draw_List, r: Rect, b: Skin_Bar, u: f32) {
	phase := u * skin_bar_period(b.style, r.w)
	switch b.style {
	case .Matrix_Dots:
	case .Classic_Blocks:
		sp := Skin_Spec{bevel_hi = b.bevel[0], bevel_hi_inner = b.bevel[1], bevel_lo_inner = b.bevel[2], bevel_lo = b.bevel[3]}
		skin_draw_bevel_box(dl, r, b.edge, sp, sunken = true, soft = true)
		inner := rect_inset(r, 2.0)
		if inner.w <= 4 || inner.h <= 2 do return
		old := clip_push(dl, inner)
		defer dl.clip = old
		pitch :: f32(10.0)
		head := u * (inner.w + 4.0 * pitch) - 4.0 * pitch
		for k in 0 ..< 4 do draw_rect(dl, Rect{inner.x + head + f32(k) * pitch, inner.y, 8.0, inner.h}, b.fill, 0)
	case .Aqua_Barber_Pole:
		rad := r.h * 0.5
		draw_shadow(dl, r, rad, 2.0, 0.5, Color{0, 0, 0, 0.14})
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1, g = 1, b = 1, a = 1,
			corner_radius = rad,
			border_width = 1.0,
			kind = QUAD_SKIN_BARBER_POLE,
			u0 = phase, v0 = 14.0, u1 = phase, v1 = 14.0,
		})
	case .Luna_Blocks:
		luna_draw_progress(dl, r, u)
	case .Blades_Tube:
		blades_push(dl, r, .Tube, b.fill, b.edge, {r.h * 0.5, 0, 0}, phase)
	case .Aero_Green_Sweep:
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1, g = 1, b = 1, a = 1,
			corner_radius = min(r.h * 0.5, 3.0),
			border_width = 1.0,
			kind = QUAD_SKIN_BARBER_POLE,
			u0 = phase, v0 = -1.0, u1 = phase, v1 = -1.0,
		})
	}
}

// A skin's bar for work of unknown length. Its motion needs no frames (ca_film.odin).
skin_draw_progress_bar :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	bar := Skin_Bar{style = sp.progress_style, fill = sp.progress_fill}
	#partial switch sp.progress_style {
	case .Matrix_Dots:
		return false
	case .Classic_Blocks:
		if bar.fill[3] <= 0.01 do bar.fill = rgba_hex(0x000080)
		bar.edge = sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		bar.bevel = {sp.bevel_hi, sp.bevel_hi_inner, sp.bevel_lo_inner, sp.bevel_lo}
	case .Blades_Tube:
		c := sp.titlebar_right
		bar.edge = Color{c[0] * 0.8, c[1] * 0.8, c[2] * 0.8, 1}
	}
	q0 := dl.count
	period := skin_bar_period(bar.style, r.w)
	skin_bar_quads(dl, r, bar, film_phase(period))
	film_record(dl, q0, Film{kind = .Bar, r = r, period = period, bar = bar})
	return true
}

// Draws a classic OS list selection row (Aqua cobalt gloss, Win95 solid navy, or Win7 Aero icy-blue glass pill).
skin_draw_selection_row :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.selection_style == .Pill do return false
	rad := sp.row_radius >= 0 ? sp.row_radius : radius
	if sp.selection_style == .Classic_Solid {
		draw_rect(dl, r, sp.selection_top, rad)
		return true
	}
	if sp.selection_style == .Blades_Light {
		blades_draw_row_light(dl, r, th, 1.0)
		return true
	}
	mode := sp.selection_style == .Aero_Glass_Row ? f32(6.0) : f32(3.0)
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = sp.selection_top[0], g = sp.selection_top[1], b = sp.selection_top[2], a = 1.0,
		border_r = sp.selection_bot[0], border_g = sp.selection_bot[1], border_b = sp.selection_bot[2], border_a = 1.0,
		corner_radius = rad,
		kind = QUAD_SKIN_SURFACE,
		u0 = mode, v0 = 0.0, u1 = mode, v1 = 0.0,
	})
	return true
}

skin_has_classic_selection :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).selection_style != .Pill
}

// True when the marks of a list are measured against what is under them (row_ink.odin).
skin_measures_marks :: #force_inline proc(th: ^Theme) -> bool {
	return th.skin != .Default
}

// The light a state puts on a whole row (`fill` from row_band_color), as wide and as round as the skin's
// highlight. `r` is the highlight's rect. False under the default skin, which lights the row's edge instead.
skin_draw_state_band :: proc(dl: ^Draw_List, r: Rect, radius: f32, fill: Color, k: f32, th: ^Theme) -> bool {
	if !skin_measures_marks(th) do return false
	if k <= 0.002 do return true
	sp := theme_skin(th)
	c := dim(fill, k)
	edge := Color{fill[0] * 0.62, fill[1] * 0.62, fill[2] * 0.62, 0.55 * k}
	framed := sp.list_style != .Ruled && sp.selection_style != .Blades_Light // rows between rules have their edges already
	draw_rect(dl, r, c, skin_row_radius(th, radius), framed ? edge : Color{}, framed ? 1.0 : 0)
	return true
}

// True when selected rows sit on a saturated dark background (e.g. Aqua/Win95 blue) and invert glyphs/logos to white.
// False for Windows 7 Aero or Blades 05 where selection is bright with dark ink.
skin_selection_is_dark_bg :: #force_inline proc(th: ^Theme) -> bool {
	sp := theme_skin(th)
	return sp.selection_style != .Pill && sp.selection_fg[0] > 0.5
}

// True when a selected row flips foreground polarity relative to the surrounding theme (dark bar on a light skin, or bright beam on a dark skin).
skin_selection_inverts :: #force_inline proc(th: ^Theme) -> bool {
	sp := theme_skin(th)
	return sp.selection_style != .Pill && ((sp.selection_fg[0] > 0.5) != th.dark)
}

// Returns crisp skin-authentic foreground color for selected rows (white for Aqua/Win95, dark ink for Win7 Aero).
skin_selection_fg :: #force_inline proc(th: ^Theme, sel: bool, fallback: Color) -> Color {
	if !sel do return fallback
	sp := theme_skin(th)
	if sp.selection_style != .Pill do return sp.selection_fg
	return fallback
}

// Returns readable secondary/muted ink color on a selected row.
skin_selection_sub_fg :: #force_inline proc(th: ^Theme, sel: bool, fallback: Color) -> Color {
	if !sel do return fallback
	sp := theme_skin(th)
	if sp.selection_style != .Pill {
		if sp.selection_sub_fg[3] > 0.01 do return sp.selection_sub_fg
		return Color{sp.selection_fg[0], sp.selection_fg[1], sp.selection_fg[2], 0.82}
	}
	return fallback
}

// Caption button rects (`[×]` `[_]` `[□]` on top-left on macOS; `[_]` `[□]` `[×]` on top-right on Windows/Linux).
skin_caption_btn_rects :: proc(win_w: f32) -> (mini_r, max_r, close_r: Rect) {
	cap_h := skin_caption_bar_h()
	if cap_h <= 0.5 do return
	if active_skin_spec().traffic_style == .Luna_Caption do return luna_caption_btn_rects(win_w)
	bw := f32(18.0)
	bh := f32(16.0)
	by := math.round((cap_h - bh) * 0.5)
	if chrome_mac() {
		x0 := f32(12.0)
		close_r = Rect{x0, by, bw, bh}
		mini_r = Rect{x0 + bw + 2.0, by, bw, bh}
		max_r = Rect{mini_r.x + bw + 2.0, by, bw, bh}
		return
	}
	cx := math.round(win_w - 8.0 - bw)
	close_r = Rect{cx, by, bw, bh}
	max_r = Rect{cx - 2.0 - bw, by, bw, bh}
	mini_r = Rect{max_r.x - bw, by, bw, bh}
	return
}

// Draws the dedicated Row 1 classic OS window titlebar (26pt solid #000080 Windows 95 caption bar).
skin_draw_caption_bar :: proc(dl: ^Draw_List, app: ^App_State, width: f32, th: ^Theme, mx, my: f32, blocked: bool) {
	sp := theme_skin(th)
	if sp.caption_bar_h <= 0.5 do return
	old_clip := dl.clip
	dl.clip = {}
	defer dl.clip = old_clip

	if sp.chrome_material == .Luna {
		luna_draw_window(dl, width, app.win_h, mx, my, blocked)
		return
	}
	cap_h := sp.caption_bar_h
	bar := Rect{0, 0, width, cap_h}
	if sp.titlebar_left == sp.titlebar_right {
		draw_rect(dl, bar, sp.titlebar_left, 0)
	} else {
		draw_push(dl, Quad{
			x = bar.x, y = bar.y, w = bar.w, h = bar.h,
			r = sp.titlebar_left[0], g = sp.titlebar_left[1], b = sp.titlebar_left[2], a = 1.0,
			border_r = sp.titlebar_right[0], border_g = sp.titlebar_right[1], border_b = sp.titlebar_right[2], border_a = 1.0,
			corner_radius = 0,
			kind = QUAD_SKIN_SURFACE,
			u0 = 9.0, v0 = 0.0, u1 = 9.0, v1 = 0.0,
		})
	}
	draw_rect(dl, Rect{0, cap_h - 1.0, width, 1.0}, rgba_hex(0x000040))

	mini_r, max_r, close_r := skin_caption_btn_rects(width)
	fg := sp.titlebar_fg[3] > 0.01 ? sp.titlebar_fg : rgba_hex(0xFFFFFF)

	face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
	ink := rgba_hex(0x000000)
	btns := [3]Rect{mini_r, max_r, close_r}
	for i in 0 ..< 3 {
		br := btns[i]
		hov := !blocked && rect_contains(br, mx, my)
		c := hov ? Color{min(1.0, face[0] + 0.05), min(1.0, face[1] + 0.05), min(1.0, face[2] + 0.05), 1.0} : face
		skin_draw_bevel_box(dl, br, c, sp, sunken = false)
		icx := br.x + br.w * 0.5
		icy := br.y + br.h * 0.5
		switch i {
		case 0:
			mx0 := math.round(br.x + (br.w - 8.0) * 0.5)
			my0 := math.round(br.y + br.h - 6.0)
			draw_rect(dl, Rect{mx0, my0, 8.0, 2.0}, ink, 0)
		case 1:
			mx0 := math.round(br.x + (br.w - 8.0) * 0.5)
			my0 := math.round(br.y + (br.h - 8.0) * 0.5)
			draw_rect(dl, Rect{mx0, my0, 8.0, 2.0}, ink, 0)
			draw_rect(dl, Rect{mx0, my0 + 7.0, 8.0, 1.0}, ink, 0)
			draw_rect(dl, Rect{mx0, my0, 1.0, 8.0}, ink, 0)
			draw_rect(dl, Rect{mx0 + 7.0, my0, 1.0, 8.0}, ink, 0)
		case 2:
			draw_ui_icon(dl, .X_Close, icx, icy, 11.0, ink)
		}
	}

	ix := chrome_mac() ? (max_r.x + max_r.w + 10.0) : f32(10.0)
	iy := math.round((cap_h - 12.0) * 0.5)
	draw_rect(dl, Rect{ix, iy, 12, 12}, rgba_hex(0xC0C0C0), 0)
	draw_rect(dl, Rect{ix, iy, 12, 1}, rgba_hex(0xFFFFFF), 0)
	draw_rect(dl, Rect{ix, iy, 1, 12}, rgba_hex(0xFFFFFF), 0)
	draw_rect(dl, Rect{ix, iy + 11, 12, 1}, rgba_hex(0x000000), 0)
	draw_rect(dl, Rect{ix + 11, iy, 1, 12}, rgba_hex(0x000000), 0)
	draw_rect(dl, Rect{ix + 2, iy + 2, 8, 2}, rgba_hex(0x000080), 0)
	draw_rect(dl, Rect{ix + 2, iy + 5, 8, 5}, rgba_hex(0xFFFFFF), 0)

	tx := ix + 18.0
	right_lim := chrome_mac() ? (width - 12.0) : (mini_r.x - 12.0)
	draw_text_ellipsized(dl, "Diri", tx, bar, max(f32(40.0), right_lim - tx), 12.0, fg, .Bold)
}

// Draws one joined Windows 7 Aero glass caption capsule (Minimize _, Maximize □, Ruby-Red Close ×).
skin_draw_aero_caption_cluster :: proc(
	dl: ^Draw_List,
	rects: []Rect,
	order: []Caption_Button,
	active: bool,
	hov_idx: int,
	press_idx: int,
	maximized: bool,
	z: f32,
	scale: f32,
	flush_top: bool,
) {
	n := min(len(rects), len(order))
	if n <= 0 do return
	snap :: proc(v, sc: f32) -> f32 { return math.round(v * sc) / sc }
	outer_r := f32(3.5) / z
	first, last := rects[0], rects[n - 1]
	cap_r := Rect{first.x, first.y, (last.x + last.w) - first.x, first.h}
	draw_rect(dl, Rect{cap_r.x - 1.0 / z, cap_r.y, cap_r.w + 2.0 / z, cap_r.h + 1.0 / z}, Color{1.0, 1.0, 1.0, active ? 0.55 : 0.30}, outer_r + 0.5 / z)

	if hov_idx >= 0 && hov_idx < n {
		hr := rects[hov_idx]
		hb := order[hov_idx]
		glow := hb == .Close ? Color{0.92, 0.42, 0.30, 0.58} : Color{0.34, 0.78, 0.96, 0.58}
		draw_shadow(dl, hr, outer_r, 7.0 / z, 0.5 / z, glow)
	}

	for i in 0 ..< n {
		b := order[i]
		r := rects[i]
		if b == .None do continue
		is_close := (b == .Close)
		state: f32
		if !active && hov_idx != i {
			state = 3.0
		} else if press_idx == i {
			state = 2.0
		} else if hov_idx == i {
			state = 1.0
		} else {
			state = 0.0
		}
		tl := (!flush_top && i == 0) ? f32(1.0) : f32(0.0)
		tr := (!flush_top && i == n - 1) ? f32(1.0) : f32(0.0)
		br := (i == n - 1) ? f32(1.0) : f32(0.0)
		bl := (i == 0) ? f32(1.0) : f32(0.0)
		param := (is_close ? f32(10.0) : f32(0.0)) + state
		draw_push(dl, Quad{
			x = r.x, y = r.y, w = r.w, h = r.h,
			r = 1.0, g = 1.0, b = 1.0, a = 1.0,
			border_r = tl, border_g = tr, border_b = br, border_a = bl,
			corner_radius = outer_r,
			border_width = 1.0 / z,
			kind = QUAD_SKIN_GEL,
			u0 = 8.0, v0 = param, u1 = 8.0, v1 = param,
		})
		cx := r.x + r.w * 0.5
		cy := r.y + r.h * 0.5
		px := max(1.0, math.round(scale / z)) / scale
		fg := active || hov_idx == i ? Color{1.0, 1.0, 1.0, 0.96} : Color{0.28, 0.34, 0.42, 0.80}
		sh := active || hov_idx == i ? Color{0.08, 0.14, 0.22, 0.72} : Color{1.0, 1.0, 1.0, 0.50}
		switch b {
		case .Minimize:
			bw := snap(8.0 / z, scale)
			bh := snap(2.0 / z, scale)
			bx := snap(cx - bw * 0.5, scale)
			by := snap(cy + 2.5 / z, scale)
			draw_rect(dl, Rect{bx - px, by - px, bw + px * 2, bh + px * 2}, sh, 0.5 / z)
			draw_rect(dl, Rect{bx, by, bw, bh}, fg, 0.0)
		case .Maximize:
			sw := snap(8.5 / z, scale)
			sh_h := snap(7.5 / z, scale)
			bx := snap(cx - sw * 0.5, scale)
			by := snap(cy - sh_h * 0.5, scale)
			if maximized {
				o := snap(2.0 / z, scale)
				draw_rect(dl, Rect{bx - px, by + o - px, sw - o + px * 2, sh_h - o + px * 2}, Color{}, 0, sh, px * 2)
				draw_rect(dl, Rect{bx, by + o, sw - o, sh_h - o}, Color{}, 0, fg, px * 1.4)
				draw_rect(dl, Rect{bx + o, by, sw - o, px * 1.5}, fg, 0)
				draw_rect(dl, Rect{bx + sw - px * 1.4, by, px * 1.4, sh_h - o}, fg, 0)
			} else {
				draw_rect(dl, Rect{bx - px, by - px, sw + px * 2, sh_h + px * 2}, Color{}, 0, sh, px)
				draw_rect(dl, Rect{bx, by, sw, sh_h}, Color{}, 0, fg, px * 1.4)
				draw_rect(dl, Rect{bx, by, sw, px * 2.2}, fg, 0)
			}
		case .Close:
			isz := f32(11.5) / z
			draw_ui_icon(dl, .X_Close, cx, cy + px * 0.9, isz, Color{0.12, 0.04, 0.02, 0.72})
			draw_ui_icon(dl, .X_Close, cx - px * 0.35, cy, isz, fg)
			draw_ui_icon(dl, .X_Close, cx + px * 0.35, cy, isz, fg)
		case .None:
		}
	}
}

// Draws authentic OS window controls on macOS right at the native button positions:
// Aqua 2001 glossy glass orbs, Win95 3D buttons (when single-row), or joined Windows 7 Aero capsule.
skin_draw_traffic_lights :: proc(dl: ^Draw_List, th: ^Theme, mx, my: f32) {
	sp := theme_skin(th)
	if sp.caption_bar_h > 0.5 do return // Row 1 caption bar draws its own buttons
	if sp.traffic_style == .Native_OS do return
	if !chrome_mac() do return
	right := traffic_lights_right()
	if right <= 0 do return // full screen: no traffic lights
	z := (g_app.ui_zoom >= 0.70 && g_app.ui_zoom <= 1.60) ? g_app.ui_zoom : f32(1.0)
	cy := toolbar_row_center_y()
	// Exact alignment with position_traffic_lights in platform_macos.m (14pt box, 20pt pitch)
	x0 := (traffic_lights_left() + 7.0) / z
	pitch := f32(20.0) / z
	active := diri_os_window_is_key()
	when ODIN_TEST do active = true

	old_clip := dl.clip
	dl.clip = {}
	defer dl.clip = old_clip

	if sp.traffic_style == .Aero_Caption {
		// Joined Windows 7 Aero caption capsule centered cleanly on the toolbar baseline `cy`
		// with exact 24pt height matching [|] (sb_toggle_r), (←)/(→) orbs, and [::] (canvas_r)!
		h := f32(24.0) / z
		top_y := cy - h * 0.5
		w_close := f32(22.0) / z
		w_btn := f32(19.0) / z
		left_x := x0 - w_close * 0.5
		rects := [3]Rect{
			{left_x, top_y, w_close, h},
			{left_x + w_close, top_y, w_btn, h},
			{left_x + w_close + w_btn, top_y, w_btn, h},
		}
		order := [3]Caption_Button{.Close, .Minimize, .Maximize}
		hov_idx := -1
		for i in 0 ..< 3 {
			if rect_contains(rects[i], mx, my) {
				hov_idx = i
				break
			}
		}
		scale := max(diri_os_pixel_scale(), 1.0)
		skin_draw_aero_caption_cluster(dl, rects[:], order[:], active, hov_idx, -1, false, z, scale, flush_top = false)
		return
	}

	diam := (sp.traffic_orb_diam > 0 ? sp.traffic_orb_diam : 15.5) / z
	r_half := diam * 0.5

	if sp.traffic_style == .Classic_Win95 {
		face := sp.chrome_bg[3] > 0.01 ? sp.chrome_bg : surface_color(th, 0)
		bw := math.round(f32(18.0) / z)
		bh := math.round(f32(18.0) / z)
		cy_r := math.round(cy)
		by := math.round(cy_r - bh * 0.5)
		for i in 0 ..< 3 {
			bx := math.round(x0 + f32(i) * pitch - bw * 0.5)
			br := Rect{bx, by, bw, bh}
			// Optical center inside the 2px bevel (bevel is 2px TL light, 2px BR dark -> center = bx + bw/2, by + bh/2)
			icx := bx + bw * 0.5
			icy := by + bh * 0.5
			hov := rect_contains(br, mx, my)
			c := hov ? Color{min(1.0, face[0] + 0.05), min(1.0, face[1] + 0.05), min(1.0, face[2] + 0.05), 1.0} : face
			skin_draw_bevel_box(dl, br, c, sp, sunken = false)
			ink := Color{0, 0, 0, 1}
			switch i {
			case 0: // Crisp Win95 Close × at exact same 12pt icon weight as adjacent toolbar buttons
				draw_ui_icon(dl, .X_Close, icx, icy, 12.0 / z, ink)
			case 1: // Crisp Win95 Minimize _ (even 8x2 inside 18x18 -> exact 3px side & bottom inner margin)
				mw := math.round(8.0 / z)
				mh := max(f32(2.0), math.round(2.0 / z))
				mx0 := math.round(bx + (bw - mw) * 0.5)
				my0 := math.round(by + bh - 5.0 / z - mh)
				draw_rect(dl, Rect{mx0, my0, mw, mh}, ink, 0)
			case 2: // Crisp Win95 Maximize □ (even 8x8 inside 18x18 -> exact 3px inner margin on all 4 sides)
				mw := math.round(8.0 / z)
				mh := math.round(8.0 / z)
				mx0 := math.round(bx + (bw - mw) * 0.5)
				my0 := math.round(by + (bh - mh) * 0.5)
				draw_rect(dl, Rect{mx0, my0, mw, max(f32(2.0), math.round(2.0 / z))}, ink, 0)
				draw_rect(dl, Rect{mx0, my0 + mh - 1.0, mw, 1.0}, ink, 0)
				draw_rect(dl, Rect{mx0, my0, 1.0, mh}, ink, 0)
				draw_rect(dl, Rect{mx0 + mw - 1.0, my0, 1.0, mh}, ink, 0)
			}
		}
		return
	}

	cluster := Rect{x0 - r_half - 2.0, cy - r_half - 2.0, pitch * 2.0 + diam + 4.0, diam + 4.0}
	hov_group := rect_contains(cluster, mx, my)
	inactive_f: f32 = (active || hov_group) ? 0.0 : 1.0

	orbs := [3]struct {
		fill, rim: Color,
	}{
		{rgba_hex(0xEE4B44), rgba_hex(0x8E251F)}, // Close (Red jewel)
		{rgba_hex(0xF6B635), rgba_hex(0x9A6A16)}, // Minimize (Amber/Gold jewel)
		{rgba_hex(0x66C949), rgba_hex(0x2F791F)}, // Zoom (Emerald jewel)
	}

	for i in 0 ..< 3 {
		cx := x0 + f32(i) * pitch
		orb_r := Rect{cx - r_half, cy - r_half, diam, diam}
		// Subtle 1pt recessed drop shadow under each orb
		draw_shadow(dl, orb_r, r_half, 2.0, 0.9, Color{0, 0, 0, 0.24})
		if sp.traffic_style == .Blades_Orb {
			face := [3]Color{rgba_hex(0xE8211B), rgba_hex(0xF7DD15), rgba_hex(0x4FAF3C)}
			letters := [3]string{"B", "Y", "A"}
			blades_push(dl, orb_r, .Orb, face[i], {}, {r_half, 0, 0}, inactive_f)
			if hov_group {
				pt := diam * 0.68
				lw := measure_text(letters[i], pt, .Semibold)
				draw_text_centered_y(dl, letters[i], cx - lw * 0.5, orb_r, pt, rgba_hex(0x101010, 0.92), .Semibold)
			}
			continue
		}
		draw_push(dl, Quad{
			x = orb_r.x, y = orb_r.y, w = orb_r.w, h = orb_r.h,
			r = orbs[i].fill[0], g = orbs[i].fill[1], b = orbs[i].fill[2], a = 1.0,
			border_r = orbs[i].rim[0], border_g = orbs[i].rim[1], border_b = orbs[i].rim[2], border_a = 1.0,
			corner_radius = r_half,
			kind = QUAD_SKIN_GEL,
			u0 = 3.0, v0 = inactive_f, u1 = 3.0, v1 = inactive_f,
		})
		if hov_group {
			sym := Color{0.18, 0.08, 0.06, 0.80}
			if i == 1 do sym = Color{0.34, 0.22, 0.02, 0.82}
			if i == 2 do sym = Color{0.06, 0.28, 0.04, 0.82}
			bar_w := diam * 0.48
			bar_t := max(1.3 / z, diam * 0.105)
			switch i {
			case 0: // ×
				draw_ui_icon(dl, .X_Close, cx, cy, diam * 0.56, sym)
			case 1: // −
				draw_rect(dl, Rect{cx - bar_w * 0.5, cy - bar_t * 0.5, bar_w, bar_t}, sym, 0.5)
			case 2: // +
				draw_rect(dl, Rect{cx - bar_w * 0.5, cy - bar_t * 0.5, bar_w, bar_t}, sym, 0.5)
				draw_rect(dl, Rect{cx - bar_t * 0.5, cy - bar_w * 0.5, bar_t, bar_w}, sym, 0.5)
			}
		}
	}
}

// Draws a classic OS toggle/checkbox for Settings switches (Aqua gel pill, Win95 3D checkbox, or 7.css Aero checkbox).
skin_draw_switch :: proc(dl: ^Draw_List, r: Rect, on, hov: bool, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.button_style == .Flat do return false
	if sp.button_style == .Luna_Push {
		luna_draw_checkbox(dl, r, on, hov)
		return true
	}
	if sp.button_style == .Classic_3D_Bevel {
		sz := min(f32(15.0), r.h)
		box := Rect{r.x + r.w - sz, r.y + (r.h - sz) * 0.5, sz, sz}
		skin_draw_bevel_box(dl, box, hov ? rgba_hex(0xF8F8F8) : rgba_hex(0xFFFFFF), sp, sunken = true)
		if on {
			draw_ui_icon(dl, .Check, box.x + box.w * 0.5, box.y + box.h * 0.5, 10.5, Color{0, 0, 0, 1})
		}
		return true
	}
	if sp.button_style == .Aero_Split {
		cb_sz: f32 = 15.0
		cb_r := Rect{r.x + r.w - cb_sz, r.y + (r.h - cb_sz) * 0.5, cb_sz, cb_sz}
		bg := hov ? rgba_hex(0xE9F7FE) : rgba_hex(0xF6F6F6)
		bdr := hov ? rgba_hex(0x3C7FB1) : rgba_hex(0x8E8F8F)
		draw_rect(dl, cb_r, bg, 1.0, bdr, 1.0)
		in_top := hov ? rgba_hex(0x79C6F9) : rgba_hex(0xAEAEAE)
		in_bot := hov ? rgba_hex(0xC6E9FC) : rgba_hex(0xDDDDDD)
		draw_rect(dl, Rect{cb_r.x + 2, cb_r.y + 2, cb_r.w - 4, 1.0}, in_top)
		draw_rect(dl, Rect{cb_r.x + 2, cb_r.y + 2, 1.0, cb_r.h - 4}, in_top)
		draw_rect(dl, Rect{cb_r.x + 2, cb_r.y + cb_r.h - 3, cb_r.w - 4, 1.0}, in_bot)
		draw_rect(dl, Rect{cb_r.x + cb_r.w - 3, cb_r.y + 2, 1.0, cb_r.h - 4}, in_bot)
		if on {
			cx, cy := cb_r.x + cb_r.w * 0.5, cb_r.y + cb_r.h * 0.5
			draw_ui_icon(dl, .Check, cx, cy, 11.5, rgba_hex(0x2E4785))
			draw_ui_icon(dl, .Check, cx + 0.4, cy, 11.5, rgba_hex(0x4A5F97))
		}
		return true
	}
	if sp.button_style == .IOS6_Bezel {
		h2 := r.h * 0.5
		skin_draw_ios6(dl, r, IOS6_TRACK, 0, on ? rgba_hex(0x007FEA) : rgba_hex(0xEEEEEE), on ? rgba_hex(0x2C5F92) : rgba_hex(0x8E8E8E), h2)
		if r.w >= 48.0 {
			label := on ? "ON" : "OFF"
			lw := measure_text(label, 10.5, .Bold)
			mid := on ? r.x + (r.w - r.h) * 0.5 + 1.5 : r.x + r.h + (r.w - r.h) * 0.5 - 2.0
			draw_text_centered_y(dl, label, mid - lw * 0.5, r, 10.5, on ? rgba_hex(0xFFFFFF) : rgba_hex(0x6E6E6E), .Bold)
		}
		knob := Rect{on ? r.x + r.w - r.h : r.x, r.y, r.h, r.h}
		draw_shadow(dl, knob, h2, 2.5, 0.5, Color{0, 0, 0, 0.34})
		draw_push(dl, Quad{
			x = knob.x, y = knob.y, w = knob.w, h = knob.h,
			r = 0.80, g = 0.80, b = 0.80, a = 1, border_r = 0.99, border_g = 0.99, border_b = 0.99, border_a = 1,
			corner_radius = h2, kind = QUAD_SKIN_SURFACE, u0 = IOS6_BAR, u1 = IOS6_BAR,
		})
		draw_rect(dl, rect_inset(knob, 1.0), {}, h2 - 1.0, Color{1, 1, 1, hov ? 1.0 : 0.75}, 1.0)
		draw_rect(dl, knob, {}, h2, rgba_hex(0x7C7C7C), 1.0)
		return true
	}
	rad := r.h * 0.5
	// Glossy Aqua pill track (Blue Gel when on, Clear Gel when off)
	_ = skin_draw_button(dl, r, rad, th, on ? .Primary : .Secondary, hov, false, -1.0)
	// Crisp glossy silver/white knob
	d := r.h - 4.0
	kx := on ? r.x + r.w - 2.0 - d : r.x + 2.0
	knob_r := Rect{kx, r.y + 2.0, d, d}
	draw_shadow(dl, knob_r, d * 0.5, 2.0, 0.5, Color{0, 0, 0, 0.25})
	draw_push(dl, Quad{
		x = knob_r.x, y = knob_r.y, w = knob_r.w, h = knob_r.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = d * 0.5,
		border_width = 1.0,
		kind = QUAD_SKIN_GEL,
		u0 = 1.0, v0 = 0.0, u1 = 1.0, v1 = 0.0,
	})
	return true
}

// Draws chrome label text with Aqua's 0 1px 0 white etch OR Windows 7 Aero's soft white DWM glass halo.
skin_draw_etched_text :: proc(dl: ^Draw_List, text: string, x: f32, r: Rect, max_w, pt: f32, col: Color, style: Font_Style, th: ^Theme) {
	sp := theme_skin(th)
	if sp.chrome_material == .Blades {
		blades_draw_ink(dl, text, x, r, max_w, pt, col, style)
		return
	}
	if sp.titlebar_halo && len(text) > 0 {
		// Refined soft white Aero glass halo (clean readability without harsh fuzzy sticker boxes)
		tw := min(max_w, measure_text(text, pt, style))
		cy := r.y + r.h * 0.5
		glow_r := Rect{x - 3.0, cy - pt * 0.36, max(6.0, tw + 6.0), pt * 0.72}
		draw_shadow(dl, glow_r, pt * 0.36, 9.0, 0.0, Color{1.0, 1.0, 1.0, 0.65})
		halo := Color{1.0, 1.0, 1.0, 0.62}
		for off in ([4][2]f32{{-0.8, 0.0}, {0.8, 0.0}, {0.0, -0.8}, {0.0, 0.8}}) {
			hr := Rect{r.x + off[0], r.y + off[1], r.w, r.h}
			draw_text_ellipsized(dl, text, x + off[0], hr, max_w, pt, halo, style)
		}
	} else if sp.etched_chrome_text {
		etch_r := Rect{r.x, r.y + 1.0, r.w, r.h}
		draw_text_ellipsized(dl, text, x, etch_r, max_w, pt, Color{1, 1, 1, 0.75}, style)
	}
	draw_text_ellipsized(dl, text, x, r, max_w, pt, col, style)
}
