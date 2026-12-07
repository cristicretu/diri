package diri

import "base:runtime"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// WORDS_MATH — Native 2D TeX / LaTeX Box Layout & Metal Renderer
// (Inspired by @pierre/words math.wat — zero WebView, zero JS, arena-allocated)
// Supports:
//   - Inline `$E = mc^2$` and display `$$ \int_0^1 x^2 \, dx = \frac{1}{3} $$`
//   - Fenced ```latex / ```math blocks
//   - True 2D stacked \frac{num}{den}, \sqrt{expr}, base^sup_sub scripts,
//     big operators (\int, \sum, \prod), Greek & math symbols, \text{...}
// ═════════════════════════════════════════════════════════════════════════════

Math_Node_Kind :: enum u8 {
	Row,
	Atom,
	Frac,
	Sqrt,
	Script,
	Space,
}

Math_Node :: struct {
	kind:     Math_Node_Kind,
	text:     string,
	style:    Font_Style,
	big_op:   bool,
	space_em: f32,
	children: [dynamic]^Math_Node, // Row
	a:        ^Math_Node,          // Frac num / Sqrt inner / Script base
	b:        ^Math_Node,          // Frac den / Script sup
	c:        ^Math_Node,          // Script sub
	// Computed box metrics relative to math axis (baseline)
	w, asc, desc: f32,
}

Math_Parser :: struct {
	src:   string,
	pos:   int,
	alloc: runtime.Allocator,
}

math_lookup_cmd :: proc(cmd: string) -> (sym: string, big_op: bool, space_em: f32, ok: bool) {
	switch cmd {
	// Spacing commands
	case ",":       return "", false, 0.22, true
	case ";":       return "", false, 0.32, true
	case ":":       return "", false, 0.28, true
	case " ":       return "", false, 0.35, true
	case "quad":    return "", false, 0.90, true
	case "qquad":   return "", false, 1.60, true
	case "!":       return "", false, 0.0, true
	// Big operators
	case "int":     return "∫", true, 0, true
	case "iint":    return "∬", true, 0, true
	case "iiint":   return "∭", true, 0, true
	case "oint":    return "∮", true, 0, true
	case "sum":     return "∑", true, 0, true
	case "prod":    return "∏", true, 0, true
	case "coprod":  return "∐", true, 0, true
	case "bigcup":  return "⋃", true, 0, true
	case "bigcap":  return "⋂", true, 0, true
	// Greek lowercase
	case "alpha":   return "α", false, 0, true
	case "beta":    return "β", false, 0, true
	case "gamma":   return "γ", false, 0, true
	case "delta":   return "δ", false, 0, true
	case "epsilon", "varepsilon": return "ε", false, 0, true
	case "zeta":    return "ζ", false, 0, true
	case "eta":     return "η", false, 0, true
	case "theta", "vartheta": return "θ", false, 0, true
	case "iota":    return "ι", false, 0, true
	case "kappa":   return "κ", false, 0, true
	case "lambda":  return "λ", false, 0, true
	case "mu":      return "μ", false, 0, true
	case "nu":      return "ν", false, 0, true
	case "xi":      return "ξ", false, 0, true
	case "pi":      return "π", false, 0, true
	case "rho":     return "ρ", false, 0, true
	case "sigma":   return "σ", false, 0, true
	case "tau":     return "τ", false, 0, true
	case "upsilon": return "υ", false, 0, true
	case "phi", "varphi": return "φ", false, 0, true
	case "chi":     return "χ", false, 0, true
	case "psi":     return "ψ", false, 0, true
	case "omega":   return "ω", false, 0, true
	// Greek uppercase
	case "Gamma":   return "Γ", false, 0, true
	case "Delta":   return "Δ", false, 0, true
	case "Theta":   return "Θ", false, 0, true
	case "Lambda":  return "Λ", false, 0, true
	case "Xi":      return "Ξ", false, 0, true
	case "Pi":      return "Π", false, 0, true
	case "Sigma":   return "Σ", false, 0, true
	case "Phi":     return "Φ", false, 0, true
	case "Psi":     return "Ψ", false, 0, true
	case "Omega":   return "Ω", false, 0, true
	// Operators, relations, arrows & symbols
	case "infty":   return "∞", false, 0, true
	case "partial": return "∂", false, 0, true
	case "nabla":   return "∇", false, 0, true
	case "pm":      return "±", false, 0, true
	case "mp":      return "∓", false, 0, true
	case "times":   return "×", false, 0, true
	case "div":     return "÷", false, 0, true
	case "cdot":    return "·", false, 0, true
	case "circ":    return "∘", false, 0, true
	case "bullet":  return "•", false, 0, true
	case "le", "leq": return "≤", false, 0, true
	case "ge", "geq": return "≥", false, 0, true
	case "ne", "neq": return "≠", false, 0, true
	case "approx":  return "≈", false, 0, true
	case "equiv":   return "≡", false, 0, true
	case "sim":     return "∼", false, 0, true
	case "propto":  return "∝", false, 0, true
	case "to", "rightarrow": return "→", false, 0, true
	case "leftarrow":        return "←", false, 0, true
	case "Rightarrow":       return "⇒", false, 0, true
	case "Leftarrow":        return "⇐", false, 0, true
	case "iff", "Leftrightarrow": return "⇔", false, 0, true
	case "mapsto":  return "↦", false, 0, true
	case "forall":  return "∀", false, 0, true
	case "exists":  return "∃", false, 0, true
	case "in":      return "∈", false, 0, true
	case "notin":   return "∉", false, 0, true
	case "subset":  return "⊂", false, 0, true
	case "subseteq": return "⊆", false, 0, true
	case "supset":  return "⊃", false, 0, true
	case "cup":     return "∪", false, 0, true
	case "cap":     return "∩", false, 0, true
	case "emptyset", "varnothing": return "∅", false, 0, true
	case "ldots", "dots": return "…", false, 0, true
	case "cdots":   return "⋯", false, 0, true
	case "neg", "lnot": return "¬", false, 0, true
	case "land":    return "∧", false, 0, true
	case "lor":     return "∨", false, 0, true
	case "langle":  return "⟨", false, 0, true
	case "rangle":  return "⟩", false, 0, true
	case "lfloor":  return "⌊", false, 0, true
	case "rfloor":  return "⌋", false, 0, true
	case "lceil":   return "⌈", false, 0, true
	case "rceil":   return "⌉", false, 0, true
	case "{":       return "{", false, 0, true
	case "}":       return "}", false, 0, true
	case "%":       return "%", false, 0, true
	case "sin", "cos", "tan", "log", "ln", "exp", "lim", "min", "max", "sup", "inf", "det", "arg", "deg":
		return cmd, false, 0, true
	}
	return "", false, 0, false
}

math_new_node :: proc(p: ^Math_Parser, kind: Math_Node_Kind) -> ^Math_Node {
	n := new(Math_Node, p.alloc)
	n.kind = kind
	return n
}

math_skip_ws :: proc(p: ^Math_Parser) {
	for p.pos < len(p.src) && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\n' || p.src[p.pos] == '\r') {
		p.pos += 1
	}
}

math_parse_atom :: proc(p: ^Math_Parser, depth: int) -> ^Math_Node {
	math_skip_ws(p)
	if p.pos >= len(p.src) || depth > 24 do return nil

	b := p.src[p.pos]
	if b == '}' do return nil

	// Grouped sub-expression `{ ... }`
	if b == '{' {
		p.pos += 1
		row := math_parse_row(p, '}', depth + 1)
		if p.pos < len(p.src) && p.src[p.pos] == '}' do p.pos += 1
		return row
	}

	// TeX command `\cmd`
	if b == '\\' {
		p.pos += 1
		if p.pos >= len(p.src) do return nil
		c0 := p.src[p.pos]
		cmd: string
		if (c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') {
			st := p.pos
			for p.pos < len(p.src) && ((p.src[p.pos] >= 'a' && p.src[p.pos] <= 'z') || (p.src[p.pos] >= 'A' && p.src[p.pos] <= 'Z')) {
				p.pos += 1
			}
			cmd = p.src[st:p.pos]
		} else {
			cmd = p.src[p.pos:p.pos + 1]
			p.pos += 1
		}

		// Skip sizing modifiers (`\left`, `\right`, `\big`, `\Big`, `\displaystyle`)
		if cmd == "left" || cmd == "right" || cmd == "big" || cmd == "Big" || cmd == "bigg" || cmd == "displaystyle" || cmd == "textstyle" {
			return math_parse_atom(p, depth + 1)
		}
		if cmd == "frac" || cmd == "dfrac" || cmd == "tfrac" {
			fn := math_new_node(p, .Frac)
			fn.a = math_parse_atom(p, depth + 1)
			fn.b = math_parse_atom(p, depth + 1)
			return fn
		}
		if cmd == "sqrt" {
			// Skip optional `[n]` root index cleanly
			math_skip_ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == '[' {
				for p.pos < len(p.src) && p.src[p.pos] != ']' do p.pos += 1
				if p.pos < len(p.src) do p.pos += 1
			}
			sn := math_new_node(p, .Sqrt)
			sn.a = math_parse_atom(p, depth + 1)
			return sn
		}
		if cmd == "text" || cmd == "mathrm" || cmd == "operatorname" || cmd == "mathbf" || cmd == "mathbb" {
			math_skip_ws(p)
			if p.pos < len(p.src) && p.src[p.pos] == '{' {
				p.pos += 1
				st := p.pos
				d := 1
				for p.pos < len(p.src) && d > 0 {
					if p.src[p.pos] == '{' do d += 1
					else if p.src[p.pos] == '}' do d -= 1
					if d > 0 do p.pos += 1
				}
				inner := p.src[st:p.pos]
				if p.pos < len(p.src) && p.src[p.pos] == '}' do p.pos += 1
				an := math_new_node(p, .Atom)
				an.text = inner
				an.style = (cmd == "mathbf") ? .Semibold : .Math_Roman
				return an
			}
		}

		if sym, big_op, sp_em, ok := math_lookup_cmd(cmd); ok {
			if sp_em > 0 || len(sym) == 0 {
				sn := math_new_node(p, .Space)
				sn.space_em = sp_em
				return sn
			}
			an := math_new_node(p, .Atom)
			an.text = sym
			an.style = .Math_Roman
			an.big_op = big_op
			return an
		}

		// Unknown command: render cleanly as upright STIX roman
		an := math_new_node(p, .Atom)
		an.text = cmd
		an.style = .Math_Roman
		return an
	}

	// Numeric run (`123.45`)
	if b >= '0' && b <= '9' {
		st := p.pos
		for p.pos < len(p.src) && ((p.src[p.pos] >= '0' && p.src[p.pos] <= '9') || p.src[p.pos] == '.') {
			p.pos += 1
		}
		an := math_new_node(p, .Atom)
		an.text = p.src[st:p.pos]
		an.style = .Math_Roman
		return an
	}

	// Single Latin variable letter (real STIX Two Text Italic per TeX convention!)
	if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') {
		an := math_new_node(p, .Atom)
		an.text = p.src[p.pos:p.pos + 1]
		an.style = .Math_Italic
		p.pos += 1
		return an
	}

	// Binary operators get balanced TeX math spacing
	if b == '=' || b == '+' || b == '-' || b == '<' || b == '>' {
		op_str := (b == '-') ? "−" : p.src[p.pos:p.pos + 1]
		p.pos += 1
		an := math_new_node(p, .Atom)
		an.text = op_str
		an.style = .Math_Roman
		an.space_em = 0.28 // TeX thickmuskip around relation/binary ops
		return an
	}

	// Single punctuation / delimiter
	an := math_new_node(p, .Atom)
	an.text = p.src[p.pos:p.pos + 1]
	an.style = .Math_Roman
	p.pos += 1
	return an
}

math_parse_row :: proc(p: ^Math_Parser, stop_ch: u8, depth: int) -> ^Math_Node {
	row := math_new_node(p, .Row)
	row.children = make([dynamic]^Math_Node, 0, 8, p.alloc)

	for p.pos < len(p.src) && depth <= 24 {
		math_skip_ws(p)
		if p.pos >= len(p.src) do break
		if stop_ch != 0 && p.src[p.pos] == stop_ch do break
		if p.src[p.pos] == '}' && stop_ch == 0 {
			p.pos += 1
			continue
		}

		base := math_parse_atom(p, depth + 1)
		if base == nil do break

		// Attach optional `^sup` and `_sub` in either order!
		sup: ^Math_Node = nil
		sub: ^Math_Node = nil
		for _ in 0 ..< 2 {
			math_skip_ws(p)
			if p.pos >= len(p.src) do break
			if p.src[p.pos] == '^' && sup == nil {
				p.pos += 1
				sup = math_parse_atom(p, depth + 1)
			} else if p.src[p.pos] == '_' && sub == nil {
				p.pos += 1
				sub = math_parse_atom(p, depth + 1)
			} else {
				break
			}
		}

		if sup != nil || sub != nil {
			sc := math_new_node(p, .Script)
			sc.a = base
			sc.b = sup
			sc.c = sub
			append(&row.children, sc)
		} else {
			append(&row.children, base)
		}
	}
	return row
}

math_parse :: proc(tex: string, allocator := context.temp_allocator) -> ^Math_Node {
	p := Math_Parser{src = strings.trim_space(tex), pos = 0, alloc = allocator}
	return math_parse_row(&p, 0, 0)
}

// ── 2D Box Measurement & Direct Metal Drawing ────────────────────────────────

math_measure_node :: proc(n: ^Math_Node, pt: f32) {
	if n == nil do return
	switch n.kind {
	case .Space:
		n.w = n.space_em * pt
		n.asc = pt * 0.5
		n.desc = pt * 0.2
	case .Atom:
		fpt := n.big_op ? (pt * 1.48) : pt
		tw := measure_text(n.text, fpt, n.style)
		pad := n.space_em * pt
		n.w = tw + pad * 2.0
		n.asc = fpt * 0.78
		n.desc = fpt * 0.28
	case .Row:
		w: f32 = 0
		asc: f32 = pt * 0.75
		desc: f32 = pt * 0.25
		for ch in n.children {
			math_measure_node(ch, pt)
			w += ch.w
			asc = max(asc, ch.asc)
			desc = max(desc, ch.desc)
		}
		n.w = w
		n.asc = asc
		n.desc = desc
	case .Frac:
		sub_pt := max(10.0, pt * 0.84)
		math_measure_node(n.a, sub_pt)
		math_measure_node(n.b, sub_pt)
		aw := n.a != nil ? n.a.w : 6.0
		bw := n.b != nil ? n.b.w : 6.0
		ah := n.a != nil ? (n.a.asc + n.a.desc) : sub_pt
		bh := n.b != nil ? (n.b.asc + n.b.desc) : sub_pt
		n.w = max(aw, bw) + 8.0
		axis := pt * 0.30
		n.asc = axis + 3.0 + ah
		n.desc = max(pt * 0.25, (3.0 + bh) - axis)
	case .Sqrt:
		math_measure_node(n.a, pt)
		aw := n.a != nil ? n.a.w : 8.0
		aa := n.a != nil ? n.a.asc : pt * 0.75
		ad := n.a != nil ? n.a.desc : pt * 0.25
		rw := measure_text("√", pt * 1.15, .Math_Roman)
		n.w = rw + aw + 4.0
		n.asc = aa + 4.0
		n.desc = ad
	case .Script:
		math_measure_node(n.a, pt)
		sub_pt := max(9.5, pt * 0.70)
		math_measure_node(n.b, sub_pt)
		math_measure_node(n.c, sub_pt)
		bw := n.a != nil ? n.a.w : 0
		ba := n.a != nil ? n.a.asc : pt * 0.75
		bd := n.a != nil ? n.a.desc : pt * 0.25
		sup_w := n.b != nil ? n.b.w : 0
		sub_w := n.c != nil ? n.c.w : 0
		n.w = bw + max(sup_w, sub_w) + 1.5
		sup_lift := (n.a != nil && n.a.big_op) ? (pt * 0.56) : (pt * 0.42)
		sub_drop := (n.a != nil && n.a.big_op) ? (pt * 0.40) : (pt * 0.26)
		n.asc = max(ba, sup_lift + (n.b != nil ? n.b.asc : 0))
		n.desc = max(bd, sub_drop + (n.c != nil ? n.c.desc : 0))
	}
}

math_draw_node :: proc(dl: ^Draw_List, n: ^Math_Node, x, baseline_y, pt: f32, col: Color) {
	if n == nil || dl == nil do return
	switch n.kind {
	case .Space:
		return
	case .Atom:
		fpt := n.big_op ? (pt * 1.48) : pt
		pad := n.space_em * pt
		y_adj := n.big_op ? (pt * 0.14) : 0.0
		draw_text(dl, n.text, x + pad, baseline_y + y_adj, fpt, col, n.style)
	case .Row:
		cx := x
		for ch in n.children {
			math_draw_node(dl, ch, cx, baseline_y, pt, col)
			cx += ch.w
		}
	case .Frac:
		sub_pt := max(10.0, pt * 0.84)
		axis_y := baseline_y - pt * 0.30
		if n.a != nil {
			nx := x + (n.w - n.a.w) * 0.5
			nb := axis_y - 3.0 - n.a.desc
			math_draw_node(dl, n.a, nx, nb, sub_pt, col)
		}
		// Crisp horizontal fraction rule
		draw_rect(dl, Rect{x + 2.0, axis_y, max(4.0, n.w - 4.0), 1.0}, Color{col.r, col.g, col.b, col.a * 0.82})
		if n.b != nil {
			dx := x + (n.w - n.b.w) * 0.5
			db := axis_y + 3.0 + n.b.asc
			math_draw_node(dl, n.b, dx, db, sub_pt, col)
		}
	case .Sqrt:
		rw := measure_text("√", pt * 1.15, .Math_Roman)
		draw_text(dl, "√", x, baseline_y + 1.0, pt * 1.15, col, .Math_Roman)
		bar_y := baseline_y - n.asc + 1.5
		draw_rect(dl, Rect{x + rw - 1.0, bar_y, max(4.0, n.w - rw), 1.0}, Color{col.r, col.g, col.b, col.a * 0.85})
		if n.a != nil {
			math_draw_node(dl, n.a, x + rw + 1.0, baseline_y, pt, col)
		}
	case .Script:
		math_draw_node(dl, n.a, x, baseline_y, pt, col)
		bw := n.a != nil ? n.a.w : 0
		sub_pt := max(9.5, pt * 0.70)
		is_big := n.a != nil && n.a.big_op
		if n.b != nil {
			sup_lift := is_big ? (pt * 0.56) : (pt * 0.42)
			math_draw_node(dl, n.b, x + bw + 0.5, baseline_y - sup_lift, sub_pt, col)
		}
		if n.c != nil {
			sub_drop := is_big ? (pt * 0.40) : (pt * 0.26)
			math_draw_node(dl, n.c, x + bw + 0.5, baseline_y + sub_drop, sub_pt, col)
		}
	}
}

// Measure & optionally render inline math at `(x, baseline_y)`
words_math_measure :: proc(tex: string, pt: f32) -> (w, asc, desc: f32, root: ^Math_Node) {
	root = math_parse(tex, context.temp_allocator)
	math_measure_node(root, pt)
	return root.w, root.asc, root.desc, root
}

// Plain Unicode string for TUI ANSI rendering (`\int_0^1 x^2 dx = \frac{1}{3}` -> `∫_0^1 x^2 dx = 1/3`)
math_to_plain :: proc(n: ^Math_Node, sb: ^strings.Builder) {
	if n == nil do return
	switch n.kind {
	case .Space:
		if n.space_em > 0.1 do strings.write_byte(sb, ' ')
	case .Atom:
		if n.space_em > 0.1 do strings.write_byte(sb, ' ')
		strings.write_string(sb, n.text)
		if n.space_em > 0.1 do strings.write_byte(sb, ' ')
	case .Row:
		for ch in n.children do math_to_plain(ch, sb)
	case .Frac:
		strings.write_byte(sb, '(')
		math_to_plain(n.a, sb)
		strings.write_byte(sb, '/')
		math_to_plain(n.b, sb)
		strings.write_byte(sb, ')')
	case .Sqrt:
		strings.write_string(sb, "√(")
		math_to_plain(n.a, sb)
		strings.write_byte(sb, ')')
	case .Script:
		math_to_plain(n.a, sb)
		if n.c != nil {
			strings.write_byte(sb, '_')
			math_to_plain(n.c, sb)
		}
		if n.b != nil {
			strings.write_byte(sb, '^')
			math_to_plain(n.b, sb)
		}
	}
}

@(test)
test_words_math_parser_and_2d_boxes :: proc(t: ^testing.T) {
	// Parse exact LaTeX from user's screenshot!
	root := math_parse(`\int_0^1 x^2 \, dx = \frac{1}{3}`, context.temp_allocator)
	testing.expect(t, root != nil && len(root.children) >= 5, "parsed full integral equation")
	// First child is \int_0^1 (Script with big_op ∫, sub 0, sup 1)
	testing.expect_value(t, root.children[0].kind, Math_Node_Kind.Script)
	testing.expect_value(t, root.children[0].a.text, "∫")
	testing.expect(t, root.children[0].a.big_op, "integral must be big_op")
	// Last child is \frac{1}{3}
	last := root.children[len(root.children) - 1]
	testing.expect_value(t, last.kind, Math_Node_Kind.Frac)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	math_to_plain(root, &sb)
	plain := strings.to_string(sb)
	testing.expect(t, strings.contains(plain, "∫_0^1"), "plain math contains integral limits")
	testing.expect(t, strings.contains(plain, "(1/3)"), "plain math contains fraction")
}
