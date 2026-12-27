package diri

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"

// ── Inline pasted API key / secret chips & secure-file storage ───────────────
//
// Pasting API keys, bearer tokens, or .env secret assignments into the composer
// turns each detected secret into a compact review chip instead of dropping raw
// credentials into the editor or chat history.
//
// Clicking a chip opens an inline review popover (Reveal / Hide, Rename,
// Secure to file, Paste as text, Remove). "Secure all" (and auto-secure on
// send) writes each key to an owner-only (0700 dir, 0600 file) path under
// ~/.diri-odin/secrets/<name>.secret without overwriting existing files, and
// attaches only the path reference to the outgoing prompt.

SECRET_CHIP_CAP       :: 256
SECRET_SCAN_MAX       :: 64 * 1024
SECRET_CHIP_H         :: f32(24.0)
SECRET_CHIP_GAP       :: f32(6.0)
SECRET_TAG_OPEN       :: "<diri-secrets>"
SECRET_TAG_CLOSE      :: "</diri-secrets>"

Secret_Match :: struct {
	span_start: int,    // byte span in source text to replace (for .env: value span; for standalone: token span)
	span_end:   int,
	val_start:  int,    // exact secret value bytes inside source text
	val_end:    int,
	line_start: int,    // containing line bounds (used to decide if paste is secrets-only)
	line_end:   int,
	label:      string, // inferred env-style label (e.g. "ANTHROPIC_API_KEY")
	prefix:     string, // recognizable prefix for masked preview (e.g. "sk-ant-")
}

Composer_Secret_Chip :: struct {
	value:          string, // heap: raw secret bytes (zeroed before free; cleared once secured)
	label_buf:      [64]u8,
	label_len:      int,
	preview_buf:    [48]u8, // masked preview e.g. "sk-ant-••••9f2a"
	preview_len:    int,
	prefix_buf:     [24]u8,
	prefix_len:     int,
	secured:        bool,
	file_path:      string, // heap: actual path on disk when secured
	display_path:   string, // heap: "~/.diri-odin/secrets/<slug>.secret"
}

Composer_Secret_Chips :: struct {
	chips:        [SECRET_CHIP_CAP]Composer_Secret_Chip,
	n:            int,
	pill_r:       [SECRET_CHIP_CAP]Rect,
	x_r:          [SECRET_CHIP_CAP]Rect,
	secure_all_r: Rect,
	// Inline review popover (Layer.Secret_Popover)
	open1:        int, // 1-based index of chip whose popover is open (0 = closed)
	revealed:     bool,
	renaming:     bool,
	rename_field: Text_Field,
	open_sp:      Spring,
	hover:        Fluid_Hover,
	popover_r:    Rect,
	rename_btn_r: Rect,
	rename_in_r:  Rect,
	reveal_btn_r: Rect,
	secure_one_r: Rect,
	paste_raw_r:  Rect,
	remove_btn_r: Rect,
}

g_secret_chips: Composer_Secret_Chips

// ── Pure secret detection helpers ────────────────────────────────────────────

@(private = "file")
Secret_Prefix_Rule :: struct {
	prefix:  string,
	min_len: int,
	label:   string,
	alnum_only: bool, // true: [A-Za-z0-9], false: [A-Za-z0-9_-]
	upper_num:  bool, // true: [A-Z0-9] only (AWS AKIA/ASIA)
	exact_len:  int,  // > 0: require exact token length
}

@(rodata)
SECRET_PREFIX_RULES := [?]Secret_Prefix_Rule{
	{"sk-ant-",     24, "ANTHROPIC_API_KEY",     false, false, 0},
	{"sk-proj-",    24, "OPENAI_API_KEY",        false, false, 0},
	{"sk-svcacct-", 24, "OPENAI_API_KEY",        false, false, 0},
	{"sk-admin-",   24, "OPENAI_API_KEY",        false, false, 0},
	{"sk-org-",     24, "OPENAI_API_KEY",        false, false, 0},
	{"sk_live_",    20, "STRIPE_SECRET_KEY",     true,  false, 0},
	{"sk_test_",    20, "STRIPE_SECRET_KEY",     true,  false, 0},
	{"rk_live_",    20, "STRIPE_SECRET_KEY",     true,  false, 0},
	{"rk_test_",    20, "STRIPE_SECRET_KEY",     true,  false, 0},
	{"github_pat_", 24, "GITHUB_TOKEN",          false, false, 0},
	{"ghp_",        24, "GITHUB_TOKEN",          true,  false, 0},
	{"gho_",        24, "GITHUB_TOKEN",          true,  false, 0},
	{"ghu_",        24, "GITHUB_TOKEN",          true,  false, 0},
	{"ghs_",        24, "GITHUB_TOKEN",          true,  false, 0},
	{"ghr_",        24, "GITHUB_TOKEN",          true,  false, 0},
	{"xoxb-",       20, "SLACK_BOT_TOKEN",       false, false, 0},
	{"xapp-",       20, "SLACK_APP_TOKEN",       false, false, 0},
	{"xoxp-",       20, "SLACK_TOKEN",           false, false, 0},
	{"xoxa-",       20, "SLACK_TOKEN",           false, false, 0},
	{"xoxr-",       20, "SLACK_TOKEN",           false, false, 0},
	{"AIza",        32, "GOOGLE_API_KEY",        false, false, 0},
	{"AKIA",        20, "AWS_ACCESS_KEY_ID",     false, true,  20},
	{"ASIA",        20, "AWS_ACCESS_KEY_ID",     false, true,  20},
	{"glpat-",      20, "GITLAB_TOKEN",          false, false, 0},
	{"hf_",         22, "HF_TOKEN",              true,  false, 0},
	{"gsk_",        24, "GROQ_API_KEY",          true,  false, 0},
	{"lin_api_",    24, "LINEAR_API_KEY",        true,  false, 0},
	{"re_",         22, "RESEND_API_KEY",        false, false, 0},
	{"npm_",        24, "NPM_TOKEN",             true,  false, 0},
	{"pypi-",       28, "PYPI_TOKEN",            false, false, 0},
	{"sbp_",        24, "SUPABASE_ACCESS_TOKEN", true,  false, 0},
	{"sk-",         26, "OPENAI_API_KEY",        false, false, 0},
}

@(private = "file")
sec_is_ident_char :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-'
}

@(private = "file")
sec_is_token_char :: proc(b: u8, alnum_only, upper_num: bool) -> bool {
	if upper_num do return (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
	if alnum_only do return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
	return sec_is_ident_char(b)
}

@(private = "file")
sec_is_bearer_char :: proc(b: u8) -> bool {
	return sec_is_ident_char(b) || b == '.' || b == '+' || b == '/' || b == '='
}

@(private = "file")
sec_is_hex :: proc(b: u8) -> bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')
}

@(private = "file")
sec_is_uuid :: proc(s: string) -> bool {
	if len(s) != 36 do return false
	for i in 0 ..< 36 {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if s[i] != '-' do return false
		} else if !sec_is_hex(s[i]) {
			return false
		}
	}
	return true
}

@(private = "file")
sec_shannon_entropy :: proc(s: string) -> f64 {
	if len(s) == 0 do return 0
	counts: [256]int
	for i in 0 ..< len(s) do counts[s[i]] += 1
	n := f64(len(s))
	h: f64 = 0
	for c in counts {
		if c == 0 do continue
		p := f64(c) / n
		h -= p * math.log2(p)
	}
	return h
}

@(private = "file")
sec_char_classes :: proc(s: string) -> int {
	lo, up, dig, sym := false, false, false, false
	for i in 0 ..< len(s) {
		b := s[i]
		switch {
		case b >= 'a' && b <= 'z': lo = true
		case b >= 'A' && b <= 'Z': up = true
		case b >= '0' && b <= '9': dig = true
		case:                      sym = true
		}
	}
	return (lo ? 1 : 0) + (up ? 1 : 0) + (dig ? 1 : 0) + (sym ? 1 : 0)
}

@(private = "file")
sec_looks_placeholder :: proc(s: string) -> bool {
	if len(s) < 8 do return true
	// All one repeated char or > 65% single char (e.g. xxxxxxxxxxxx, 000000000000).
	counts: [256]int
	max_c := 0
	for i in 0 ..< len(s) {
		c := counts[s[i]] + 1
		counts[s[i]] = c
		if c > max_c do max_c = c
	}
	if max_c * 100 >= len(s) * 65 do return true
	if strings.has_prefix(s, "<") || strings.has_prefix(s, "${") || strings.has_prefix(s, "{{") do return true
	if strings.contains(s, "...") || strings.contains(s, "••") || strings.contains(s, "***") do return true
	low := strings.to_lower(s, context.temp_allocator)
	for bad in ([]string{"your_", "your-", "example", "placeholder", "changeme", "change_me", "replace_me", "redacted", "dummy", "xxxxxx", "test_key_here", "insert_"}) {
		if strings.contains(low, bad) do return true
	}
	return false
}

@(private = "file")
sec_is_secret_env_name :: proc(name: string) -> bool {
	if len(name) < 3 || len(name) > 64 do return false
	if name[0] < 'A' || name[0] > 'Z' do return false
	for i in 0 ..< len(name) {
		b := name[i]
		if !((b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_') do return false
	}
	for kw in ([]string{"SECRET", "TOKEN", "API_KEY", "APIKEY", "PASSWORD", "PASSWD", "PWD", "PRIVATE_KEY", "AUTH_KEY", "ACCESS_KEY", "SIGNING_KEY", "CLIENT_SECRET", "WEBHOOK_SECRET", "BEARER", "CREDENTIAL", "ENCRYPTION_KEY", "MASTER_KEY", "DATABASE_URL", "DSN"}) {
		if strings.contains(name, kw) do return true
	}
	// Trailing _KEY (e.g. STRIPE_KEY, OPENAI_KEY) but not PUBLIC_KEY / CACHE_KEY / SORT_KEY.
	if strings.has_suffix(name, "_KEY") && !strings.contains(name, "PUBLIC") && !strings.contains(name, "CACHE") && !strings.contains(name, "SORT") && !strings.contains(name, "PRIMARY") {
		return true
	}
	return false
}

@(private = "file")
sec_match_prefix_at :: proc(text: string, pos: int) -> (rule: Secret_Prefix_Rule, end: int, ok: bool) {
	if pos > 0 && sec_is_ident_char(text[pos - 1]) do return {}, pos, false
	rest := text[pos:]
	for r in SECRET_PREFIX_RULES {
		if len(rest) < r.min_len || !strings.has_prefix(rest, r.prefix) do continue
		j := pos + len(r.prefix)
		for j < len(text) && sec_is_token_char(text[j], r.alnum_only, r.upper_num) do j += 1
		tok_len := j - pos
		if r.exact_len > 0 {
			if tok_len != r.exact_len do continue
			// Must end at a token boundary too.
			if j < len(text) && sec_is_ident_char(text[j]) do continue
		} else if tok_len < r.min_len {
			continue
		}
		tail := text[pos + len(r.prefix):j]
		if sec_looks_placeholder(tail) do continue
		if r.exact_len == 0 && sec_shannon_entropy(tail) < 2.6 do continue
		return r, j, true
	}
	return {}, pos, false
}

@(private = "file")
sec_overlaps :: proc(matches: []Secret_Match, a, b: int) -> bool {
	for m in matches {
		if a < m.val_end && b > m.val_start do return true
	}
	return false
}

@(private = "file")
sec_line_bounds :: proc(text: string, pos: int) -> (ls, le: int) {
	ls = pos
	for ls > 0 && text[ls - 1] != '\n' do ls -= 1
	le = pos
	for le < len(text) && text[le] != '\n' do le += 1
	return
}

// Scans `text` for API keys, bearer tokens, and .env secret assignments.
// Pure and deterministic; returns matches sorted by byte offset.
secret_detect_spans :: proc(text: string, allocator := context.temp_allocator) -> []Secret_Match {
	if len(text) < 16 || len(text) > SECRET_SCAN_MAX do return nil
	matches := make([dynamic]Secret_Match, 0, 8, allocator)

	// Pass 1: .env-style `KEY=value` lines (capturing the env var name as the label!).
	pos := 0
	for pos < len(text) {
		ls := pos
		nl := strings.index_byte(text[pos:], '\n')
		le := nl < 0 ? len(text) : pos + nl
		pos = nl < 0 ? len(text) : le + 1

		line := text[ls:le]
		trim_l := 0
		for trim_l < len(line) && (line[trim_l] == ' ' || line[trim_l] == '\t') do trim_l += 1
		if trim_l >= len(line) || line[trim_l] == '#' do continue
		sub := line[trim_l:]
		if strings.has_prefix(sub, "export ") || strings.has_prefix(sub, "export\t") {
			trim_l += 7
			for trim_l < len(line) && (line[trim_l] == ' ' || line[trim_l] == '\t') do trim_l += 1
		}
		eq := strings.index_byte(line[trim_l:], '=')
		if eq <= 1 do continue
		key_raw := strings.trim_space(line[trim_l:trim_l + eq])
		if len(key_raw) < 2 || len(key_raw) > 64 do continue
		valid_key := key_raw[0] >= 'A' && key_raw[0] <= 'Z'
		if valid_key {
			for k in 0 ..< len(key_raw) {
				b := key_raw[k]
				if !((b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_') {
					valid_key = false
					break
				}
			}
		}
		if !valid_key do continue

		v_off := ls + trim_l + eq + 1
		for v_off < le && (text[v_off] == ' ' || text[v_off] == '\t') do v_off += 1
		v_end := le
		for v_end > v_off && (text[v_end - 1] == ' ' || text[v_end - 1] == '\t' || text[v_end - 1] == '\r') do v_end -= 1
		if v_end <= v_off do continue

		// Strip optional matching quotes around value.
		span_s, span_e := v_off, v_end
		if v_end - v_off >= 2 && ((text[v_off] == '"' && text[v_end - 1] == '"') || (text[v_off] == '\'' && text[v_end - 1] == '\'')) {
			v_off += 1
			v_end -= 1
		}
		val := text[v_off:v_end]
		if len(val) < 16 do continue

		// Case 1a: value itself starts with a known secret prefix.
		if rule, rend, ok := sec_match_prefix_at(text, v_off); ok && rend == v_end {
			append(&matches, Secret_Match{
				span_start = span_s, span_end = span_e,
				val_start = v_off, val_end = v_end,
				line_start = ls, line_end = le,
				label = key_raw, prefix = rule.prefix,
			})
			continue
		}

		// Case 1b: secret-named env var with high-entropy value.
		if !sec_is_secret_env_name(key_raw) do continue
		if strings.index_any(val, " \t\r\n") >= 0 do continue
		if sec_is_uuid(val) || sec_looks_placeholder(val) do continue
		if strings.has_prefix(val, "/") || strings.has_prefix(val, "./") || strings.has_prefix(val, "~/") do continue
		// Skip plain URLs without embedded credentials (`scheme://user:pass@host` IS secret; `https://example.com` is not).
		if strings.contains(val, "://") && strings.index_byte(val, '@') < 0 do continue
		if sec_char_classes(val) < 2 || sec_shannon_entropy(val) < 3.1 do continue

		append(&matches, Secret_Match{
			span_start = span_s, span_end = span_e,
			val_start = v_off, val_end = v_end,
			line_start = ls, line_end = le,
			label = key_raw, prefix = "",
		})
	}

	// Pass 2: Standalone prefixed API keys & Bearer tokens anywhere in `text`.
	i := 0
	for i < len(text) {
		b := text[i]
		// Check "Bearer <token>" (case-insensitive).
		if (b == 'B' || b == 'b') && i + 27 <= len(text) && (i == 0 || !sec_is_ident_char(text[i - 1])) {
			if strings.equal_fold(text[i:i + 6], "Bearer") && (text[i + 6] == ' ' || text[i + 6] == '\t') {
				t0 := i + 7
				for t0 < len(text) && (text[t0] == ' ' || text[t0] == '\t') do t0 += 1
				t1 := t0
				for t1 < len(text) && sec_is_bearer_char(text[t1]) do t1 += 1
				tok := text[t0:t1]
				if len(tok) >= 20 && !sec_is_uuid(tok) && !sec_looks_placeholder(tok) && !sec_overlaps(matches[:], t0, t1) {
					pref := ""
					lbl := "BEARER_TOKEN"
					if rule, rend, ok := sec_match_prefix_at(text, t0); ok && rend == t1 {
						pref = rule.prefix
						lbl = rule.label
					} else if sec_char_classes(tok) < 2 || sec_shannon_entropy(tok) < 3.0 {
						i += 6
						continue
					}
					ls, le := sec_line_bounds(text, t0)
					append(&matches, Secret_Match{
						span_start = t0, span_end = t1,
						val_start = t0, val_end = t1,
						line_start = ls, line_end = le,
						label = lbl, prefix = pref,
					})
					i = t1
					continue
				}
			}
		}

		// Quick leading-byte filter for all known prefixes.
		switch b {
		case 's', 'r', 'g', 'x', 'A', 'h', 'l', 'n', 'p':
			if rule, end, ok := sec_match_prefix_at(text, i); ok {
				if !sec_overlaps(matches[:], i, end) {
					ls, le := sec_line_bounds(text, i)
					append(&matches, Secret_Match{
						span_start = i, span_end = end,
						val_start = i, val_end = end,
						line_start = ls, line_end = le,
						label = rule.label, prefix = rule.prefix,
					})
				}
				i = end
				continue
			}
		}
		i += 1
	}

	if len(matches) == 0 do return nil
	// Insertion sort by span_start.
	for k in 1 ..< len(matches) {
		key := matches[k]
		j := k - 1
		for j >= 0 && matches[j].span_start > key.span_start {
			matches[j + 1] = matches[j]
			j -= 1
		}
		matches[j + 1] = key
	}
	return matches[:]
}

// Formats a masked preview like "sk-ant-••••9f2a" or "ghp_••••8b1c".
secret_mask_preview :: proc(value: string, prefix := "", allocator := context.temp_allocator) -> string {
	if len(value) == 0 do return strings.clone("••••", allocator)
	last_n := min(4, len(value))
	tail := value[len(value) - last_n:]
	if len(prefix) > 0 && strings.has_prefix(value, prefix) && len(value) > len(prefix) + last_n {
		return fmt.aprintf("%s••••%s", prefix, tail, allocator = allocator)
	}
	if len(value) >= 12 {
		return fmt.aprintf("%s••••%s", value[:3], tail, allocator = allocator)
	}
	return fmt.aprintf("••••%s", tail, allocator = allocator)
}

// ── State management ─────────────────────────────────────────────────────────

@(private = "file")
secret_zero_string :: proc(s: string) {
	if len(s) == 0 do return
	mem.zero_explicit(raw_data(s), len(s))
}

secret_chip_free :: proc(c: ^Composer_Secret_Chip, allocator := context.allocator) {
	secret_zero_string(c.value)
	delete(c.value, allocator)
	delete(c.file_path, allocator)
	delete(c.display_path, allocator)
	c^ = {}
}

secret_chip_clone :: proc(c: ^Composer_Secret_Chip, allocator := context.allocator) -> Composer_Secret_Chip {
	n := c^
	n.value = strings.clone(c.value, allocator)
	n.file_path = strings.clone(c.file_path, allocator)
	n.display_path = strings.clone(c.display_path, allocator)
	return n
}

// A copy of a chip a draft kept (prompt_stash.odin) goes in the box, unless it is there already.
composer_secret_chip_put :: proc(c: ^Composer_Secret_Chip) {
	if g_secret_chips.n >= SECRET_CHIP_CAP do return
	for i in 0 ..< g_secret_chips.n {
		o := &g_secret_chips.chips[i]
		if o.secured == c.secured && o.value == c.value && o.display_path == c.display_path do return
	}
	g_secret_chips.chips[g_secret_chips.n] = secret_chip_clone(c)
	g_secret_chips.n += 1
}

// A sent prompt back in the box: the files its secrets are in become chips again. Returns the rest.
composer_take_secrets :: proc(prompt: string) -> string {
	body, inner, ok := prompt_secrets_block(prompt)
	if !ok do return prompt
	for pass in 0 ..< 2 { // all of them, or it stays text
		rest := inner
		for line in strings.split_lines_iterator(&rest) {
			l := strings.trim_space(line)
			if len(l) == 0 do continue
			col := strings.index(l, ": ")
			if !strings.has_prefix(l, "- ") || col < 3 || col + 2 >= len(l) do return prompt
			if pass == 0 do continue
			c := Composer_Secret_Chip{secured = true, file_path = l[col + 2:], display_path = l[col + 2:]}
			secret_chip_set_label(&c, l[2:col])
			composer_secret_chip_put(&c)
		}
	}
	return body
}

secret_chip_label :: proc(c: ^Composer_Secret_Chip) -> string {
	return string(c.label_buf[:c.label_len])
}

secret_chip_preview :: proc(c: ^Composer_Secret_Chip) -> string {
	return string(c.preview_buf[:c.preview_len])
}

@(private = "file")
secret_chip_set_label :: proc(c: ^Composer_Secret_Chip, label: string) {
	clean := strings.trim_space(label)
	if len(clean) == 0 do clean = "SECRET"
	n := utf8_prefix_len(clean, len(c.label_buf))
	c.label_len = n
	copy(c.label_buf[:n], clean[:n])
}

// Returns a unique label among currently attached chips (e.g. OPENAI_API_KEY, OPENAI_API_KEY_2).
@(private = "file")
secret_disambiguate_label :: proc(base: string, skip_idx := -1, allocator := context.temp_allocator) -> string {
	taken :: proc(name: string, skip_idx: int) -> bool {
		for i in 0 ..< g_secret_chips.n {
			if i == skip_idx do continue
			if strings.equal_fold(secret_chip_label(&g_secret_chips.chips[i]), name) do return true
		}
		return false
	}
	if !taken(base, skip_idx) do return strings.clone(base, allocator)
	for suffix in 2 ..= SECRET_CHIP_CAP + 1 {
		cand := fmt.tprintf("%s_%d", base, suffix)
		if !taken(cand, skip_idx) do return strings.clone(cand, allocator)
	}
	return strings.clone(base, allocator)
}

composer_secret_chip_add :: proc(label, value: string, prefix := "") -> (idx: int, ok: bool) {
	if len(value) == 0 do return -1, false
	// Deduplicate exact same secret already attached.
	for i in 0 ..< g_secret_chips.n {
		if !g_secret_chips.chips[i].secured && g_secret_chips.chips[i].value == value {
			return i, true
		}
	}
	if g_secret_chips.n >= SECRET_CHIP_CAP do return -1, false
	uniq := secret_disambiguate_label(len(label) > 0 ? label : "SECRET", -1, context.temp_allocator)
	prev := secret_mask_preview(value, prefix, context.temp_allocator)
	idx = g_secret_chips.n
	c := &g_secret_chips.chips[idx]
	c^ = Composer_Secret_Chip{
		value = strings.clone(value),
	}
	secret_chip_set_label(c, uniq)
	c.preview_len = min(len(prev), len(c.preview_buf))
	copy(c.preview_buf[:c.preview_len], prev[:c.preview_len])
	c.prefix_len = min(len(prefix), len(c.prefix_buf))
	if c.prefix_len > 0 do copy(c.prefix_buf[:c.prefix_len], prefix[:c.prefix_len])
	g_secret_chips.n += 1
	return idx, true
}

composer_secret_chip_remove :: proc(idx: int) {
	if idx < 0 || idx >= g_secret_chips.n do return
	secret_chip_free(&g_secret_chips.chips[idx])
	copy(g_secret_chips.chips[idx:g_secret_chips.n - 1], g_secret_chips.chips[idx + 1:g_secret_chips.n])
	g_secret_chips.chips[g_secret_chips.n - 1] = {}
	g_secret_chips.n -= 1
	composer_secrets_close_popover()
}

composer_secret_chip_rename :: proc(idx: int, new_label: string) -> bool {
	if idx < 0 || idx >= g_secret_chips.n do return false
	clean := strings.trim_space(new_label)
	if len(clean) == 0 do return false
	uniq := secret_disambiguate_label(clean, idx, context.temp_allocator)
	secret_chip_set_label(&g_secret_chips.chips[idx], uniq)
	return true
}

composer_secrets_close_popover :: proc() {
	g_secret_chips.open1 = 0
	g_secret_chips.revealed = false
	g_secret_chips.renaming = false
	field_clear(&g_secret_chips.rename_field)
	g_secret_chips.open_sp.target = 0
	g_secret_chips.popover_r = {}
}

composer_secrets_popover_open :: proc() -> bool {
	return g_secret_chips.open1 > 0 && g_secret_chips.open1 <= g_secret_chips.n
}

composer_secrets_clear :: proc() {
	if g_secret_chips.n > 0 {
		for i in 0 ..< g_secret_chips.n do secret_chip_free(&g_secret_chips.chips[i])
	}
	g_secret_chips.n = 0
	g_secret_chips.pill_r = {}
	g_secret_chips.x_r = {}
	g_secret_chips.secure_all_r = {}
	composer_secrets_close_popover()
}

composer_secrets_unsecured_count :: proc() -> int {
	n := 0
	for i in 0 ..< g_secret_chips.n {
		if !g_secret_chips.chips[i].secured do n += 1
	}
	return n
}

// ── Paste interception ───────────────────────────────────────────────────────

// Checks `text` for secrets. When any are found (and `force_inline` is false):
//   - creates an individual secret chip per detected secret;
//   - if the paste was only secrets / .env secret lines, leaves composer_field untouched;
//   - if prose surrounded the secret(s), inserts the non-secret prose with `[LABEL]`
//     in place of each secret so zero raw key bytes enter the editor.
composer_secrets_intercept_paste :: proc(app: ^App_State, text: string, force_inline := false) -> bool {
	if app == nil || force_inline || len(text) == 0 || len(text) > SECRET_SCAN_MAX do return false
	matches := secret_detect_spans(text, context.temp_allocator)
	if len(matches) == 0 || g_secret_chips.n + len(matches) > SECRET_CHIP_CAP do return false // too many to hold: none is taken out of the text

	// Add chips and record final labels per match.
	labels := make([]string, len(matches), context.temp_allocator)
	for m, i in matches {
		val := text[m.val_start:m.val_end]
		idx, ok := composer_secret_chip_add(m.label, val, m.prefix)
		if ok && idx >= 0 && idx < g_secret_chips.n {
			labels[i] = secret_chip_label(&g_secret_chips.chips[idx])
		} else {
			labels[i] = m.label
		}
	}

	// Determine whether the paste has meaningful non-secret text outside matched lines.
	has_other_prose := false
	line_pos := 0
	for line_pos < len(text) {
		ls := line_pos
		nl := strings.index_byte(text[line_pos:], '\n')
		le := nl < 0 ? len(text) : line_pos + nl
		line_pos = nl < 0 ? len(text) : le + 1

		line := strings.trim_space(text[ls:le])
		if len(line) == 0 || strings.has_prefix(line, "#") do continue

		// Check if this line consists solely of a matched secret (or KEY=secret / Bearer secret).
		line_is_secret := false
		for m in matches {
			if m.line_start == ls && m.line_end == le {
				// Pure token, Bearer token, or .env KEY=val line.
				before := strings.trim_space(text[ls:m.span_start])
				after := strings.trim_space(text[m.span_end:le])
				if len(after) == 0 && (len(before) == 0 || strings.has_suffix(before, "=") || strings.equal_fold(before, "Bearer") || strings.equal_fold(before, "Authorization: Bearer")) {
					line_is_secret = true
					break
				}
			}
		}
		if !line_is_secret {
			has_other_prose = true
			break
		}
	}

	if has_other_prose {
		sb := strings.builder_make(0, len(text), context.temp_allocator)
		cursor := 0
		for m, i in matches {
			if m.span_start > cursor do strings.write_string(&sb, text[cursor:m.span_start])
			fmt.sbprintf(&sb, "[%s]", labels[i])
			cursor = m.span_end
		}
		if cursor < len(text) do strings.write_string(&sb, text[cursor:])
		sanitized := strings.to_string(sb)
		room := FIELD_CAP - app.composer_field.len + len(field_selected_text(&app.composer_field))
		if len(sanitized) > room {
			_ = composer_paste_chip_add(sanitized)
		} else if len(sanitized) > 0 {
			_ = field_append_text(&app.composer_field, sanitized, true)
		}
	}

	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

// ── Secure file storage (0700 dir, 0600 file, never overwrites) ──────────────

secret_dir_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/secrets", diri_data_dir(context.temp_allocator), allocator = allocator)
}

@(private = "file")
secret_slug :: proc(label: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 48, allocator)
	prev_us := true
	for i in 0 ..< min(len(label), 48) {
		b := label[i]
		switch {
		case b >= 'A' && b <= 'Z':
			strings.write_byte(&sb, b + 32)
			prev_us = false
		case (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9'):
			strings.write_byte(&sb, b)
			prev_us = false
		case b == '_' || b == '-':
			if !prev_us {
				strings.write_byte(&sb, b)
				prev_us = true
			}
		case:
			if !prev_us {
				strings.write_byte(&sb, '_')
				prev_us = true
			}
		}
	}
	s := strings.trim_right(strings.to_string(sb), "_-")
	if len(s) == 0 do return strings.clone("secret", allocator)
	return s
}

@(private = "file")
secret_display_path_for :: proc(full_path: string, allocator := context.temp_allocator) -> string {
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	if len(home) > 0 && strings.has_prefix(full_path, home) {
		rest := full_path[len(home):]
		if len(rest) > 0 && rest[0] == '/' do return strings.concatenate({"~", rest}, allocator)
	}
	return strings.clone(full_path, allocator)
}

// Writes `value` into ~/.diri-odin/secrets/<slug>.secret with 0700 dir and 0600 file permissions.
// Never overwrites an existing file: disambiguates duplicates cleanly as <slug>-2.secret, etc.
secret_write_file :: proc(label, value: string, allocator := context.temp_allocator) -> (full_path, disp_path: string, ok: bool) {
	if len(value) == 0 do return "", "", false
	base_dir := diri_data_dir(context.temp_allocator)
	if !os.exists(base_dir) && diri_posix_mkdir_0700(strings.clone_to_cstring(base_dir, context.temp_allocator)) != 0 {
		return "", "", false
	}
	sec_dir := secret_dir_path(context.temp_allocator)
	if !os.exists(sec_dir) && diri_posix_mkdir_0700(strings.clone_to_cstring(sec_dir, context.temp_allocator)) != 0 {
		return "", "", false
	}
	slug := secret_slug(label, context.temp_allocator)
	chosen := ""
	for attempt in 1 ..= 999 {
		cand := attempt == 1 ? fmt.tprintf("%s/%s.secret", sec_dir, slug) : fmt.tprintf("%s/%s-%d.secret", sec_dir, slug, attempt)
		if !os.exists(cand) {
			chosen = cand
			break
		}
	}
	if len(chosen) == 0 do return "", "", false

	// Atomic 0600 write + fsync + rename (daemon_posix.c / daemon_win32.c).
	cpath := strings.clone_to_cstring(chosen, context.temp_allocator)
	if diri_atomic_write_file(cpath, raw_data(value), i32(len(value))) != 0 {
		return "", "", false
	}
	return strings.clone(chosen, allocator), secret_display_path_for(chosen, allocator), true
}

// Secures chip `idx` to disk and zeroes its raw in-memory secret bytes.
composer_secrets_secure_one :: proc(idx: int) -> bool {
	if idx < 0 || idx >= g_secret_chips.n do return false
	c := &g_secret_chips.chips[idx]
	if c.secured do return true
	full, disp, ok := secret_write_file(secret_chip_label(c), c.value, context.allocator)
	if !ok do return false
	secret_zero_string(c.value)
	delete(c.value)
	c.value = ""
	c.file_path = full
	c.display_path = disp
	c.secured = true
	if g_secret_chips.open1 == idx + 1 do g_secret_chips.revealed = false
	return true
}

// Secures every attached chip to ~/.diri-odin/secrets/<name>.secret.
composer_secrets_secure_all :: proc() -> int {
	saved := 0
	for i in 0 ..< g_secret_chips.n {
		if composer_secrets_secure_one(i) do saved += 1
	}
	return saved
}

// Explicitly inserts chip `idx`'s raw value into the composer text field and removes the chip.
composer_secrets_paste_as_text :: proc(app: ^App_State, idx: int) -> bool {
	if app == nil || idx < 0 || idx >= g_secret_chips.n do return false
	c := &g_secret_chips.chips[idx]
	if c.secured || len(c.value) == 0 do return false
	ok := field_append_text(&app.composer_field, c.value, true)
	if ok {
		composer_secret_chip_remove(idx)
		app.beh.focused_id = ID_COMPOSER_INPUT
	}
	return ok
}

// ── Send-time reference expansion & bubble splitting ─────────────────────────

// Auto-secures any remaining chips and appends clean path references (never raw secret bytes).
composer_secrets_compose :: proc(prompt: string, allocator := context.temp_allocator) -> string {
	if g_secret_chips.n == 0 do return prompt
	_ = composer_secrets_secure_all()
	sb := strings.builder_make(allocator)
	written := 0
	for i in 0 ..< g_secret_chips.n {
		c := &g_secret_chips.chips[i]
		if !c.secured || len(c.display_path) == 0 do continue
		if written == 0 {
			if len(prompt) > 0 {
				strings.write_string(&sb, prompt)
				strings.write_string(&sb, "\n\n")
			}
			strings.write_string(&sb, SECRET_TAG_OPEN)
			strings.write_byte(&sb, '\n')
		}
		fmt.sbprintf(&sb, "- %s: %s\n", secret_chip_label(c), c.display_path)
		written += 1
	}
	if written == 0 do return prompt
	strings.write_string(&sb, SECRET_TAG_CLOSE)
	return strings.to_string(sb)
}

@(private = "file")
prompt_secrets_block :: proc(text: string) -> (body, inner: string, ok: bool) {
	trimmed := strings.trim_right(text, " \t\r\n")
	if !strings.has_suffix(trimmed, SECRET_TAG_CLOSE) do return text, "", false
	open := strings.last_index(trimmed, SECRET_TAG_OPEN)
	if open < 0 || (open > 0 && trimmed[open - 1] != '\n') do return text, "", false
	inner = strings.trim_space(trimmed[open + len(SECRET_TAG_OPEN):len(trimmed) - len(SECRET_TAG_CLOSE)])
	return strings.trim_right(trimmed[:open], " \t\r\n"), inner, true
}

// Splits a trailing `<diri-secrets>...</diri-secrets>` block off a sent prompt.
prompt_split_secrets :: proc(text: string, allocator := context.temp_allocator) -> (body: string, captions: []string) {
	head, inner, ok := prompt_secrets_block(text)
	if !ok do return text, nil
	out := make([dynamic]string, 0, 4, allocator)
	rest := inner
	for line in strings.split_lines_iterator(&rest) {
		l := strings.trim_space(line)
		if strings.has_prefix(l, "- ") do l = strings.trim_space(l[2:])
		if len(l) == 0 do continue
		if privacy_mode_active() {
			if col := strings.index_byte(l, ':'); col > 0 {
				append(&out, fmt.aprintf("Secret · %s", strings.trim_space(l[:col]), allocator = allocator))
				continue
			}
		}
		append(&out, fmt.aprintf("Secret · %s", l, allocator = allocator))
	}
	return head, out[:]
}

prompt_strip_secrets :: proc(text: string) -> string {
	body, _ := prompt_split_secrets(text, context.temp_allocator)
	return body
}

// ── Composer strip layout, drawing & interaction ─────────────────────────────

composer_secrets_backspace :: proc(app: ^App_State) -> bool {
	if g_secret_chips.n == 0 || app.composer_field.len > 0 || app.composer_field.marked_len > 0 do return false
	composer_secret_chip_remove(g_secret_chips.n - 1)
	return true
}

@(private = "file")
secret_chip_text :: proc(c: ^Composer_Secret_Chip, allocator := context.temp_allocator) -> string {
	lbl := secret_chip_label(c)
	if c.secured do return fmt.aprintf("%s · %s", lbl, privacy_tr(.Chip_Saved), allocator = allocator)
	return fmt.aprintf("%s · %s", lbl, secret_chip_preview(c), allocator = allocator)
}

@(private = "file")
secret_chip_width :: proc(c: ^Composer_Secret_Chip, max_w: f32) -> f32 {
	lbl := secret_chip_label(c)
	sub := c.secured ? privacy_tr(.Chip_Saved) : secret_chip_preview(c)
	sep := fmt.tprintf(" · %s", sub)
	tw := measure_text(lbl, 12.0, .Medium) + measure_text(sep, 11.5, c.secured ? .Regular : .Mono)
	return clamp(tw + 56.0, 124.0, max(124.0, max_w))
}

@(private = "file")
secret_secure_all_width :: proc() -> f32 {
	if composer_secrets_unsecured_count() == 0 do return 0
	return measure_text(privacy_tr(.Secure_All), 12.0, .Medium) + 32.0
}

composer_secrets_area_h :: proc(comp_w: f32) -> f32 {
	if g_secret_chips.n == 0 do return 0
	max_w := max(120.0, comp_w - 28.0)
	x: f32 = 0
	rows := 1
	for i in 0 ..< g_secret_chips.n {
		pw := secret_chip_width(&g_secret_chips.chips[i], max_w)
		if x > 0 && x + pw > max_w {
			rows += 1
			x = 0
		}
		x += pw + SECRET_CHIP_GAP
	}
	if sw := secret_secure_all_width(); sw > 0 {
		if x > 0 && x + sw > max_w do rows += 1
	}
	return f32(10.0) + f32(rows) * SECRET_CHIP_H + f32(max(0, rows - 1)) * SECRET_CHIP_GAP
}

composer_secrets_draw :: proc(dl: ^Draw_List, box: Rect, y_off: f32, th: ^Theme, mx, my: f32, blocked: bool) -> f32 {
	g_secret_chips.pill_r = {}
	g_secret_chips.x_r = {}
	g_secret_chips.secure_all_r = {}
	if g_secret_chips.n == 0 do return 0

	x0 := box.x + 14.0
	max_x := box.x + box.w - 14.0
	max_w := max(120.0, max_x - x0)
	ax := x0
	ay := box.y + 10.0 + y_off

	for i in 0 ..< g_secret_chips.n {
		c := &g_secret_chips.chips[i]
		pw := secret_chip_width(c, max_w)
		if ax > x0 && ax + pw > max_x {
			ax = x0
			ay += SECRET_CHIP_H + SECRET_CHIP_GAP
		}
		pr := Rect{ax, ay, pw, SECRET_CHIP_H}
		g_secret_chips.pill_r[i] = pr
		open_here := g_secret_chips.open1 == i + 1
		btn_d := SECRET_CHIP_H - 4.0
		xr := Rect{pr.x + 2.0, pr.y + 2.0, btn_d, btn_d}
		g_secret_chips.x_r[i] = xr
		p_hov := !blocked && rect_contains(pr, mx, my)
		x_hov := !blocked && rect_contains(xr, mx, my)

		base_fill := th.dark ? Color{1, 1, 1, 0.085} : Color{0, 0, 0, 0.058}
		hov_fill := th.dark ? Color{1, 1, 1, 0.125} : Color{0, 0, 0, 0.088}
		fill := open_here ? th.active_fill : (p_hov ? hov_fill : base_fill)
		if !skin_draw_token(dl, pr, false) do draw_rect(dl, pr, fill, SECRET_CHIP_H * 0.5)
		mid_y := pr.y + pr.h * 0.5
		if p_hov {
			if x_hov do draw_rect(dl, xr, th.active_fill, btn_d * 0.5)
			draw_ui_icon(dl, .X_Close, xr.x + btn_d * 0.5, mid_y, 9.5, x_hov ? th.text : th.text_secondary)
		} else {
			icon := c.secured ? UI_Icon.Check : UI_Icon.Key
			icol := c.secured ? th.status_active : th.text_muted
			draw_ui_icon(dl, icon, xr.x + btn_d * 0.5, mid_y, 11.5, icol)
		}

		lbl := secret_chip_label(c)
		sub := c.secured ? privacy_tr(.Chip_Saved) : secret_chip_preview(c)
		avail := max(20.0, pr.w - 48.0)
		lw := measure_text(lbl, 12.0, .Medium)
		if lw + 20.0 < avail {
			draw_text_ellipsized(dl, lbl, pr.x + 25.0, pr, lw + 2.0, 12.0, th.text, .Medium)
			sep := fmt.tprintf(" · %s", sub)
			draw_text_ellipsized(dl, sep, pr.x + 25.0 + lw, pr, max(8.0, avail - lw), 11.5, th.text_muted, c.secured ? .Regular : .Mono)
		} else {
			draw_text_ellipsized(dl, secret_chip_text(c, context.temp_allocator), pr.x + 25.0, pr, avail, 12.0, th.text, .Regular)
		}
		draw_chevron_down(dl, pr.x + pr.w - 13.0, mid_y, (p_hov && !x_hov) || open_here ? th.text : th.text_muted, open_here)
		ax += pw + SECRET_CHIP_GAP
	}

	// Quiet "Secure all" action pill while any secret chip is still unsecured.
	if sw := secret_secure_all_width(); sw > 0 {
		if ax > x0 && ax + sw > max_x {
			ax = x0
			ay += SECRET_CHIP_H + SECRET_CHIP_GAP
		}
		sr := Rect{ax, ay, min(sw, max_w), SECRET_CHIP_H}
		g_secret_chips.secure_all_r = sr
		shov := !blocked && rect_contains(sr, mx, my)
		bg := th.primary_bg
		if shov do bg[3] *= 0.88
		draw_rect(dl, sr, bg, SECRET_CHIP_H * 0.5)
		mid_y := sr.y + sr.h * 0.5
		draw_ui_icon(dl, .Lock, sr.x + 13.0, mid_y, 11.0, th.primary_fg)
		draw_text_ellipsized(dl, privacy_tr(.Secure_All), sr.x + 23.0, sr, max(16.0, sr.w - 31.0), 12.0, th.primary_fg, .Medium)
		tip_hov(shov, sr, privacy_tr(.Tip_Secure_All), "", 9400)
	}

	end_y := ay + SECRET_CHIP_H
	return end_y - (box.y + y_off)
}

composer_secrets_click :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_secret_chips.secure_all_r.w > 0 && rect_contains(g_secret_chips.secure_all_r, x, y) {
		_ = composer_secrets_secure_all()
		composer_secrets_close_popover()
		app.beh.focused_id = ID_COMPOSER_INPUT
		return true
	}
	for i in 0 ..< g_secret_chips.n {
		if rect_contains(g_secret_chips.x_r[i], x, y) {
			composer_secret_chip_remove(i)
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
		if rect_contains(g_secret_chips.pill_r[i], x, y) {
			if g_secret_chips.open1 == i + 1 {
				composer_secrets_close_popover()
			} else {
				g_secret_chips.open1 = i + 1
				g_secret_chips.revealed = false
				g_secret_chips.renaming = false
				field_clear(&g_secret_chips.rename_field)
				g_secret_chips.open_sp.target = 1.0
			}
			app.beh.focused_id = ID_COMPOSER_INPUT
			return true
		}
	}
	return false
}

composer_secrets_hover_pointer :: proc(mx, my: f32) -> bool {
	if g_secret_chips.n == 0 do return false
	if g_secret_chips.secure_all_r.w > 0 && rect_contains(g_secret_chips.secure_all_r, mx, my) do return true
	for i in 0 ..< g_secret_chips.n {
		if rect_contains(g_secret_chips.pill_r[i], mx, my) do return true
	}
	return false
}

// ── Inline chip review popover (Layer.Secret_Popover) ────────────────────────

composer_secrets_draw_popover :: proc(dl: ^Draw_List, app: ^App_State, comp_r: Rect, th: ^Theme, mx, my, dt: f32, out_ime_rect: ^[4]f32 = nil) -> (anim: bool) {
	open := composer_secrets_popover_open()
	g_secret_chips.open_sp.target = open ? 1.0 : 0.0
	anim = spring_step(&g_secret_chips.open_sp, dt, 0.14)
	alpha := clamp(g_secret_chips.open_sp.value, 0.0, 1.0)
	g_secret_chips.rename_btn_r = {}
	g_secret_chips.rename_in_r = {}
	g_secret_chips.reveal_btn_r = {}
	g_secret_chips.secure_one_r = {}
	g_secret_chips.paste_raw_r = {}
	g_secret_chips.remove_btn_r = {}
	if alpha < 0.02 || !open {
		g_secret_chips.popover_r = {}
		return anim
	}

	idx := g_secret_chips.open1 - 1
	c := &g_secret_chips.chips[idx]
	priv := privacy_mode_active()
	can_reveal := !c.secured && !priv && len(c.value) > 0
	show_raw := can_reveal && g_secret_chips.revealed

	pad: f32 = 6.0
	row_h: f32 = 30.0
	header_h: f32 = 62.0
	act_rows := c.secured ? 1 : 3 // Secure to file + Paste as text + Remove (or Remove when already secured)
	pop_w := clamp(comp_r.w * 0.56, 286.0, 344.0)
	pop_h := header_h + 9.0 + f32(act_rows) * row_h + pad

	chip_r := g_secret_chips.pill_r[idx]
	anchor_x := chip_r.w > 0 ? chip_r.x : (comp_r.x + 14.0)
	anchor_x = clamp(anchor_x, comp_r.x, comp_r.x + max(0, comp_r.w - pop_w))
	anchor_y := (chip_r.h > 0 ? chip_r.y : comp_r.y) - pop_h - 8.0
	sr := rect_scale_center(Rect{anchor_x, anchor_y, pop_w, pop_h}, 0.96 + 0.04 * alpha)
	g_secret_chips.popover_r = sr

	sc_glass := glass_enabled() && !glass_workspace_covered()
	sc_tok: Glass_Token
	if sc_glass {
		sc_tok = glass_surface_begin(dl, GLASS_ID_SECRET_POPOVER, sr, 12.0, alpha = alpha)
	} else if !skin_draw_popover_box(dl, sr, th, 4, 12.0, alpha, 2) {
		sh_a := (th.dark ? f32(0.46) : f32(0.12)) * alpha
		draw_shadow(dl, sr, 12.0, 22.0, 8.0, Color{0, 0, 0, sh_a})
		bg := surface_color(th, 4); bg[3] *= alpha
		bdr := th.border_strong; bdr[3] *= alpha
		draw_rect(dl, sr, bg, 12.0, bdr, 1.0)
	}
	defer if sc_glass do glass_surface_end(dl, sc_tok)
	old := clip_push(dl, sr)
	defer dl.clip = old

	tcol := th.text; tcol[3] *= alpha
	scol := th.text_muted; scol[3] *= alpha
	icol := th.text_secondary; icol[3] *= alpha

	// 1. Header: key label (or inline rename input) + Rename / Save button
	hx := sr.x + 12.0
	hw := sr.w - 24.0
	hy := sr.y + 10.0

	rbtn_lbl := g_secret_chips.renaming ? privacy_tr(.Save_Label) : privacy_tr(.Rename)
	rbtn_w := measure_text(rbtn_lbl, 11.5, .Regular) + 18.0
	rbtn_r := Rect{sr.x + sr.w - 10.0 - rbtn_w, hy, rbtn_w, 22.0}
	g_secret_chips.rename_btn_r = rbtn_r
	rhov := rect_contains(rbtn_r, mx, my)
	if rhov do draw_rect(dl, rbtn_r, th.hover_fill, 6.0)
	draw_text_center(dl, rbtn_lbl, rbtn_r, 11.5, rhov ? tcol : scol, .Regular)

	if g_secret_chips.renaming {
		in_r := Rect{hx, hy - 2.0, max(60.0, rbtn_r.x - hx - 8.0), 26.0}
		g_secret_chips.rename_in_r = in_r
		if !skin_draw_input_well(dl, in_r, 6.0, th, true) {
			draw_rect(dl, in_r, th.surfaces[1], 6.0, th.border_strong, 1.0)
		}
		draw_ff_text_input(dl, Rect{in_r.x + 6.0, in_r.y, in_r.w - 12.0, in_r.h}, &g_secret_chips.rename_field, "KEY_NAME", true, th, out_ime_rect, 0, true)
	} else {
		lbl_r := Rect{hx, hy, max(60.0, rbtn_r.x - hx - 8.0), 22.0}
		g_secret_chips.rename_in_r = lbl_r
		draw_text_ellipsized(dl, secret_chip_label(c), hx, lbl_r, lbl_r.w, 13.0, tcol, .Medium)
	}

	// 2. Value preview row + Reveal / Hide button
	vy := hy + 28.0
	val_txt := ""
	if c.secured {
		val_txt = priv ? privacy_tr(.Hidden_In_Privacy) : c.display_path
	} else if show_raw {
		val_txt = c.value
	} else {
		val_txt = secret_chip_preview(c)
	}
	v_right := sr.x + sr.w - 10.0
	if !c.secured {
		vbtn_lbl := show_raw ? privacy_tr(.Hide) : privacy_tr(.Reveal)
		vbtn_w := measure_text(vbtn_lbl, 11.5, .Regular) + 28.0
		vbtn_r := Rect{sr.x + sr.w - 10.0 - vbtn_w, vy, vbtn_w, 22.0}
		if can_reveal {
			g_secret_chips.reveal_btn_r = vbtn_r
			vhov := rect_contains(vbtn_r, mx, my)
			if vhov do draw_rect(dl, vbtn_r, th.hover_fill, 6.0)
			draw_ui_icon(dl, show_raw ? .Eye_Off : .Eye, vbtn_r.x + 11.0, vbtn_r.y + 11.0, 11.5, vhov ? tcol : scol)
			draw_text_centered_y(dl, vbtn_lbl, vbtn_r.x + 21.0, vbtn_r, 11.5, vhov ? tcol : scol, .Regular)
		} else if priv {
			// Privacy mode forces values masked.
			h_lbl := privacy_tr(.Hidden_Short)
			hw_lbl := measure_text(h_lbl, 11.0, .Regular) + 8.0
			draw_text_centered_y(dl, h_lbl, sr.x + sr.w - 12.0 - hw_lbl, Rect{sr.x, vy, sr.w, 22.0}, 11.0, scol, .Regular)
			vbtn_w = hw_lbl + 6.0
		}
		v_right = sr.x + sr.w - 10.0 - vbtn_w - 6.0
	}
	draw_text_ellipsized(dl, val_txt, hx, Rect{hx, vy, max(40.0, v_right - hx), 22.0}, max(40.0, v_right - hx), 11.5, show_raw ? tcol : scol, .Mono)

	// 3. Hairline divider
	div_y := sr.y + header_h + 2.0
	div := th.border; div[3] *= alpha
	draw_rect(dl, Rect{sr.x + 10.0, div_y, sr.w - 20.0, 1.0}, div)

	// 4. Action rows
	ay := div_y + 5.0
	hov_r: Rect
	has_hov := false
	if !c.secured {
		r1 := Rect{sr.x + pad, ay, sr.w - pad * 2.0, row_h}
		r2 := Rect{sr.x + pad, ay + row_h, sr.w - pad * 2.0, row_h}
		r3 := Rect{sr.x + pad, ay + row_h * 2.0, sr.w - pad * 2.0, row_h}
		g_secret_chips.secure_one_r = r1
		g_secret_chips.paste_raw_r = r2
		g_secret_chips.remove_btn_r = r3
		for cand in ([3]Rect{r1, r2, r3}) {
			if rect_contains(cand, mx, my) {
				hov_r = cand
				has_hov = true
				break
			}
		}
	} else {
		r3 := Rect{sr.x + pad, ay, sr.w - pad * 2.0, row_h}
		g_secret_chips.remove_btn_r = r3
		if rect_contains(r3, mx, my) {
			hov_r = r3
			has_hov = true
		}
	}
	fluid_hover_target(&g_secret_chips.hover, hov_r, has_hov)
	anim |= fluid_hover_step(&g_secret_chips.hover, dt)
	hc := th.active_fill; hc[3] *= alpha
	draw_fluid_hover(dl, &g_secret_chips.hover, hc, 8.0)

	draw_action_row :: proc(dl: ^Draw_List, r: Rect, icon: UI_Icon, label: string, tcol, icol: Color) {
		mid := r.y + r.h * 0.5
		draw_ui_icon(dl, icon, r.x + 15.0, mid, 12.5, icol)
		draw_text_ellipsized(dl, label, r.x + 30.0, r, max(40.0, r.w - 40.0), 12.5, tcol, .Regular)
	}

	if !c.secured {
		draw_action_row(dl, g_secret_chips.secure_one_r, .Lock, privacy_tr(.Secure_To_File), tcol, icol)
		draw_action_row(dl, g_secret_chips.paste_raw_r, .Copy_01, privacy_tr(.Paste_As_Text), tcol, icol)
	}
	draw_action_row(dl, g_secret_chips.remove_btn_r, .X_Close, privacy_tr(.Remove_Chip), tcol, icol)
	_ = app
	return anim
}

@(private = "file")
secret_begin_rename :: proc(idx: int) {
	if idx < 0 || idx >= g_secret_chips.n do return
	g_secret_chips.renaming = true
	field_clear(&g_secret_chips.rename_field)
	_ = field_append_text(&g_secret_chips.rename_field, secret_chip_label(&g_secret_chips.chips[idx]), false)
	field_select_all(&g_secret_chips.rename_field)
}

@(private = "file")
secret_commit_rename :: proc() {
	if !g_secret_chips.renaming || !composer_secrets_popover_open() do return
	idx := g_secret_chips.open1 - 1
	_ = composer_secret_chip_rename(idx, field_str(&g_secret_chips.rename_field))
	g_secret_chips.renaming = false
	field_clear(&g_secret_chips.rename_field)
}

composer_secrets_popover_press :: proc(app: ^App_State, x, y: f32) -> bool {
	if !composer_secrets_popover_open() do return false
	if !rect_contains(g_secret_chips.popover_r, x, y) {
		same_idx := g_secret_chips.open1 - 1
		on_same_chip := same_idx >= 0 && same_idx < g_secret_chips.n && rect_contains(g_secret_chips.pill_r[same_idx], x, y) && !rect_contains(g_secret_chips.x_r[same_idx], x, y)
		if g_secret_chips.renaming do secret_commit_rename()
		composer_secrets_close_popover()
		return on_same_chip
	}
	idx := g_secret_chips.open1 - 1
	if g_secret_chips.rename_btn_r.w > 0 && rect_contains(g_secret_chips.rename_btn_r, x, y) {
		if g_secret_chips.renaming do secret_commit_rename()
		else do secret_begin_rename(idx)
		return true
	}
	if !g_secret_chips.renaming && g_secret_chips.rename_in_r.w > 0 && rect_contains(g_secret_chips.rename_in_r, x, y) {
		secret_begin_rename(idx)
		return true
	}
	if g_secret_chips.reveal_btn_r.w > 0 && rect_contains(g_secret_chips.reveal_btn_r, x, y) {
		if !privacy_mode_active() do g_secret_chips.revealed = !g_secret_chips.revealed
		return true
	}
	if g_secret_chips.secure_one_r.w > 0 && rect_contains(g_secret_chips.secure_one_r, x, y) {
		if g_secret_chips.renaming do secret_commit_rename()
		_ = composer_secrets_secure_one(idx)
		return true
	}
	if g_secret_chips.paste_raw_r.w > 0 && rect_contains(g_secret_chips.paste_raw_r, x, y) {
		_ = composer_secrets_paste_as_text(app, idx)
		return true
	}
	if g_secret_chips.remove_btn_r.w > 0 && rect_contains(g_secret_chips.remove_btn_r, x, y) {
		composer_secret_chip_remove(idx)
		return true
	}
	return true
}

composer_secrets_popover_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !composer_secrets_popover_open() do return false
	if g_secret_chips.renaming {
		#partial switch ev.key {
		case .Escape:
			g_secret_chips.renaming = false
			field_clear(&g_secret_chips.rename_field)
			return true
		case .Enter:
			secret_commit_rename()
			return true
		}
		_ = field_handle_event(&g_secret_chips.rename_field, ev)
		return true
	}
	if ev.key == .Escape {
		composer_secrets_close_popover()
		app.beh.focused_id = ID_COMPOSER_INPUT
		return true
	}
	return false
}

composer_secrets_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !composer_secrets_popover_open() || !g_secret_chips.renaming do return false
	if ev.kind == .Text || ev.kind == .IME_Marked {
		_ = field_handle_event(&g_secret_chips.rename_field, ev)
		return true
	}
	_ = app
	return false
}
