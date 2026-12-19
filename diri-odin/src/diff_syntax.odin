package diri

// Small native syntax tokenizer for the diff pane. One pass per line, run once on the background
// queue when a diff loads; frames only read the resulting spans. Only non-plain spans are stored.
// Multi-line state (block comments, triple-quoted / backtick strings) is carried line to line.

import "core:strings"
import "core:testing"

Syn_Class :: enum u8 {
	Plain,
	Keyword,
	Type,
	Func,
	String,
	Comment,
	Number,
	Constant,
	Attr,  // object keys, HTML attributes, CSS properties
	Tag,   // HTML tags
	Heading,
}

Syn_Lang :: enum u8 {
	None,
	C,      // C, C++, ObjC, Metal, Java, C#, Kotlin, Scala, Dart
	Odin,
	Rust,
	Go,
	JS,     // JS, TS, JSX, TSX
	Swift,
	Zig,
	Python,
	Shell,
	Ruby,
	Lua,
	SQL,
	Config, // YAML, TOML, INI, .env
	Json,
	Css,
	Html,
	Markdown,
}

// State carried between lines of one side of a file.
Syn_State :: enum u8 {
	None,
	Block_Comment,   // /* ... */ (or Lua --[[ ]], HTML <!-- -->)
	Triple_Double,   // """ ... """
	Triple_Single,   // ''' ... '''
	Backtick,        // ` ... ` (JS template, Go raw string)
}

Syn_Span :: struct {
	start: u32,
	len:   u32,
	class: Syn_Class,
}

syn_lang_for_path :: proc(path: string) -> Syn_Lang {
	base := path
	if sl := strings.last_index_byte(path, '/'); sl >= 0 do base = path[sl + 1:]
	switch base {
	case "Makefile", "makefile", "GNUmakefile", "Dockerfile", ".bashrc", ".zshrc", ".profile":
		return .Shell
	case ".gitignore", ".env", ".editorconfig", ".npmrc":
		return .Config
	}
	dot := strings.last_index_byte(base, '.')
	if dot < 0 do return .None
	return syn_lang_for_ext(base[dot + 1:])
}

@(private = "file")
syn_lang_for_ext :: proc(ext: string) -> Syn_Lang {
	ext_buf: [16]u8
	if len(ext) > len(ext_buf) do return .None
	for i in 0 ..< len(ext) {
		c := ext[i]
		ext_buf[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
	}
	switch string(ext_buf[:len(ext)]) {
	case "c", "h", "m", "mm", "cc", "cpp", "cxx", "hpp", "hh", "metal", "java", "cs", "kt", "kts", "scala", "dart", "glsl", "hlsl", "proto":
		return .C
	case "odin":
		return .Odin
	case "rs":
		return .Rust
	case "go":
		return .Go
	case "js", "jsx", "ts", "tsx", "mjs", "cjs", "mts", "cts":
		return .JS
	case "swift":
		return .Swift
	case "zig":
		return .Zig
	case "py", "pyi":
		return .Python
	case "sh", "bash", "zsh", "fish", "mk":
		return .Shell
	case "rb", "rake", "gemspec":
		return .Ruby
	case "lua":
		return .Lua
	case "sql":
		return .SQL
	case "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "properties", "plist_txt":
		return .Config
	case "json", "jsonc", "json5", "lock":
		return .Json
	case "css", "scss", "less":
		return .Css
	case "html", "htm", "xml", "svg", "vue", "svelte", "plist", "xib", "storyboard":
		return .Html
	case "md", "markdown", "mdx":
		return .Markdown
	}
	return .None
}

// The language a code fence names: "ts", "TypeScript", "rust,ignore", "{.python}", a file path.
syn_lang_from_fence :: proc(fence: string) -> Syn_Lang {
	f := strings.trim(fence, "{}. \t")
	if strings.index_byte(f, '.') > 0 || strings.index_byte(f, '/') >= 0 {
		rest := f // "ts:src/a.ts", "12:40:src/a.ts", "src/a.ts:12"
		for part in strings.split_iterator(&rest, ":") {
			if l := syn_lang_for_path(part); l != .None do return l
		}
	}
	if cut := strings.index_any(f, ",:;{=[("); cut >= 0 do f = f[:cut]
	buf: [16]u8
	if len(f) == 0 || len(f) > len(buf) do return .None
	for i in 0 ..< len(f) {
		c := f[i]
		buf[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
	}
	name := string(buf[:len(f)])
	switch name {
	case "c++", "objc", "objective-c", "objectivec", "objcpp", "csharp", "c#", "kotlin", "solidity", "wgsl", "protobuf", "php", "groovy":
		return .C
	case "rust":
		return .Rust
	case "golang":
		return .Go
	case "javascript", "typescript", "javascriptreact", "typescriptreact", "node":
		return .JS
	case "python", "python3", "ipython", "r", "julia", "starlark":
		return .Python
	case "shell", "console", "terminal", "shell-session", "shellsession", "sh-session", "dockerfile", "docker", "makefile", "make", "cmake", "powershell", "ps1", "perl":
		return .Shell
	case "ruby", "elixir":
		return .Ruby
	case "postgres", "postgresql", "mysql", "sqlite", "plsql":
		return .SQL
	case "dotenv", "hcl", "terraform", "tf", "nix", "properties":
		return .Config
	case "ndjson", "jsonl":
		return .Json
	case "sass":
		return .Css
	case "xhtml":
		return .Html
	}
	return syn_lang_for_ext(name)
}

@(private = "file")
syn_is_ident_start :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c >= 0x80
}

@(private = "file")
syn_is_ident :: proc(c: u8) -> bool {
	return syn_is_ident_start(c) || (c >= '0' && c <= '9')
}

@(private = "file")
syn_is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "file")
syn_keyword :: proc(lang: Syn_Lang, w: string) -> Syn_Class {
	// Constants shared by most languages.
	switch w {
	case "true", "false", "null", "nil", "None", "True", "False", "undefined", "NULL", "nullptr", "self", "this", "Self", "super":
		if lang != .Markdown && lang != .Config do return .Constant
	}
	#partial switch lang {
	case .C:
		switch w {
		case "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return", "goto",
		     "struct", "union", "enum", "typedef", "static", "const", "extern", "inline", "volatile", "register",
		     "sizeof", "void", "int", "char", "float", "double", "long", "short", "unsigned", "signed", "bool",
		     "class", "public", "private", "protected", "virtual", "override", "template", "typename", "namespace",
		     "using", "new", "delete", "try", "catch", "throw", "final", "abstract", "interface", "extends",
		     "implements", "import", "package", "auto", "constexpr", "fun", "val", "var", "object", "when",
		     "kernel", "vertex", "fragment", "device", "constant", "thread", "@interface", "@implementation", "@end",
		     "@property", "id", "instancetype", "async", "await":
			return .Keyword
		}
	case .Odin:
		switch w {
		case "package", "import", "proc", "struct", "enum", "union", "bit_set", "bit_field", "map", "matrix",
		     "if", "else", "for", "in", "not_in", "switch", "case", "fallthrough", "break", "continue", "return",
		     "defer", "when", "where", "do", "using", "distinct", "dynamic", "context", "cast", "transmute",
		     "auto_cast", "or_else", "or_return", "or_break", "or_continue", "foreign", "typeid", "size_of",
		     "align_of", "offset_of", "type_of", "len", "cap", "make", "new", "free", "delete", "append":
			return .Keyword
		case "int", "uint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f16", "f32", "f64",
		     "bool", "b8", "b32", "string", "cstring", "rawptr", "rune", "byte", "uintptr", "any":
			return .Type
		}
	case .Rust:
		switch w {
		case "fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl", "type", "pub", "crate",
		     "mod", "use", "as", "where", "if", "else", "match", "for", "while", "loop", "in", "break", "continue",
		     "return", "async", "await", "move", "ref", "dyn", "unsafe", "extern", "macro_rules":
			return .Keyword
		case "i8", "i16", "i32", "i64", "i128", "isize", "u8", "u16", "u32", "u64", "u128", "usize", "f32",
		     "f64", "bool", "char", "str":
			return .Type
		}
	case .Go:
		switch w {
		case "package", "import", "func", "var", "const", "type", "struct", "interface", "map", "chan", "if",
		     "else", "for", "range", "switch", "case", "default", "select", "go", "defer", "return", "break",
		     "continue", "fallthrough", "goto":
			return .Keyword
		case "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32", "uint64", "float32",
		     "float64", "string", "bool", "byte", "rune", "error", "any":
			return .Type
		}
	case .JS:
		switch w {
		case "const", "let", "var", "function", "return", "if", "else", "for", "while", "do", "switch", "case",
		     "default", "break", "continue", "new", "delete", "typeof", "instanceof", "in", "of", "class",
		     "extends", "import", "export", "from", "as", "async", "await", "yield", "try", "catch", "finally",
		     "throw", "interface", "type", "enum", "implements", "public", "private", "protected", "readonly",
		     "static", "declare", "namespace", "satisfies", "keyof", "void":
			return .Keyword
		case "string", "number", "boolean", "unknown", "never", "any", "object", "bigint", "symbol":
			return .Type
		}
	case .Swift:
		switch w {
		case "func", "let", "var", "class", "struct", "enum", "protocol", "extension", "import", "return", "if",
		     "else", "guard", "for", "in", "while", "repeat", "switch", "case", "default", "break", "continue",
		     "init", "deinit", "public", "private", "fileprivate", "internal", "open", "static", "final",
		     "override", "mutating", "throws", "throw", "try", "catch", "do", "async", "await", "some", "any",
		     "where", "typealias", "inout", "weak", "unowned", "lazy", "defer", "actor":
			return .Keyword
		}
	case .Zig:
		switch w {
		case "const", "var", "fn", "pub", "struct", "enum", "union", "error", "if", "else", "while", "for",
		     "switch", "return", "break", "continue", "defer", "errdefer", "try", "catch", "orelse", "comptime",
		     "inline", "export", "extern", "test", "and", "or", "unreachable", "usingnamespace", "anytype":
			return .Keyword
		}
	case .Python:
		switch w {
		case "def", "class", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or", "is",
		     "import", "from", "as", "with", "try", "except", "finally", "raise", "pass", "break", "continue",
		     "lambda", "yield", "global", "nonlocal", "assert", "async", "await", "del", "match", "case":
			return .Keyword
		}
	case .Shell:
		switch w {
		case "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac",
		     "function", "return", "local", "export", "set", "unset", "end", "begin", "switch", "and", "or",
		     "not", "echo", "cd", "exit", "source", "readonly", "shift":
			return .Keyword
		}
	case .Ruby:
		switch w {
		case "def", "end", "class", "module", "if", "elsif", "else", "unless", "while", "until", "for", "in",
		     "do", "return", "yield", "begin", "rescue", "ensure", "raise", "require", "require_relative",
		     "include", "extend", "attr_accessor", "attr_reader", "then", "case", "when", "and", "or", "not":
			return .Keyword
		}
	case .Lua:
		switch w {
		case "local", "function", "end", "if", "then", "else", "elseif", "for", "in", "do", "while", "repeat",
		     "until", "return", "break", "and", "or", "not", "goto":
			return .Keyword
		}
	case .SQL:
		up_buf: [24]u8
		if len(w) <= len(up_buf) {
			for i in 0 ..< len(w) {
				c := w[i]
				up_buf[i] = (c >= 'a' && c <= 'z') ? c - 32 : c
			}
			switch string(up_buf[:len(w)]) {
			case "SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE",
			     "TABLE", "INDEX", "DROP", "ALTER", "ADD", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "ON", "AND",
			     "OR", "NOT", "NULL", "AS", "ORDER", "BY", "GROUP", "HAVING", "LIMIT", "OFFSET", "PRIMARY", "KEY",
			     "FOREIGN", "REFERENCES", "UNIQUE", "DEFAULT", "IF", "EXISTS", "BEGIN", "COMMIT", "INTEGER", "TEXT",
			     "REAL", "BLOB", "WITH", "UNION", "ALL", "DISTINCT", "CASE", "WHEN", "THEN", "ELSE", "END", "IN", "IS":
				return .Keyword
			}
		}
	case .Css:
		switch w {
		case "important", "media", "import", "keyframes", "supports", "root":
			return .Keyword
		}
	}
	return .Plain
}

@(private = "file")
syn_push :: proc(out: ^[dynamic]Syn_Span, start, end: int, class: Syn_Class) {
	if end <= start || class == .Plain do return
	n := len(out)
	if n > 0 {
		last := &out[n - 1]
		if last.class == class && int(last.start + last.len) == start {
			last.len += u32(end - start)
			return
		}
	}
	append(out, Syn_Span{start = u32(start), len = u32(end - start), class = class})
}

// Index just past the closing quote of a string opened at `i`, or len(line) when it runs on.
@(private = "file")
syn_scan_string :: proc(line: string, i: int, q: u8) -> (end: int, closed: bool) {
	j := i + 1
	for j < len(line) {
		if line[j] == '\\' && j + 1 < len(line) {
			j += 2
			continue
		}
		if line[j] == q do return j + 1, true
		j += 1
	}
	return len(line), false
}

@(private = "file")
syn_line_comment :: proc(lang: Syn_Lang, line: string, i: int) -> bool {
	c := line[i]
	nx := i + 1 < len(line) ? line[i + 1] : 0
	#partial switch lang {
	case .C, .Odin, .Rust, .Go, .JS, .Swift, .Zig, .Json:
		return c == '/' && nx == '/'
	case .Python, .Shell, .Ruby, .Config:
		if lang == .Config && c == ';' && i == 0 do return true
		return c == '#' && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t' || lang != .Shell)
	case .Lua, .SQL:
		return c == '-' && nx == '-'
	}
	return false
}

@(private = "file")
syn_has_block_comments :: proc(lang: Syn_Lang) -> bool {
	#partial switch lang {
	case .C, .Odin, .Rust, .Go, .JS, .Swift, .Css, .Json, .SQL:
		return true
	}
	return false
}

// Tokenizes one line, appending non-plain spans (offsets are byte offsets into `line`).
syn_tokenize_line :: proc(lang: Syn_Lang, line: string, state_in: Syn_State, out: ^[dynamic]Syn_Span) -> Syn_State {
	if lang == .None || len(line) == 0 do return state_in
	state := state_in
	i := 0
	n := len(line)

	// Continue a construct from the previous line.
	switch state {
	case .None:
	case .Block_Comment:
		close := lang == .Html ? "-->" : (lang == .Lua ? "]]" : "*/")
		if k := strings.index(line, close); k >= 0 {
			syn_push(out, 0, k + len(close), .Comment)
			i = k + len(close)
			state = .None
		} else {
			syn_push(out, 0, n, .Comment)
			return state
		}
	case .Triple_Double, .Triple_Single:
		close := state == .Triple_Double ? `"""` : "'''"
		if k := strings.index(line, close); k >= 0 {
			syn_push(out, 0, k + 3, .String)
			i = k + 3
			state = .None
		} else {
			syn_push(out, 0, n, .String)
			return state
		}
	case .Backtick:
		k := i
		for k < n && line[k] != '`' {
			if line[k] == '\\' && lang == .JS do k += 1
			k += 1
		}
		if k < n {
			syn_push(out, 0, k + 1, .String)
			i = k + 1
			state = .None
		} else {
			syn_push(out, 0, n, .String)
			return state
		}
	}

	if lang == .Markdown {
		if i == 0 && n > 0 && line[0] == '#' {
			syn_push(out, 0, n, .Heading)
			return .None
		}
		for i < n {
			if line[i] == '`' {
				end, _ := syn_scan_string(line, i, '`')
				syn_push(out, i, end, .String)
				i = end
				continue
			}
			i += 1
		}
		return .None
	}

	if lang == .Html {
		for i < n {
			c := line[i]
			if strings.has_prefix(line[i:], "<!--") {
				if k := strings.index(line[i + 4:], "-->"); k >= 0 {
					syn_push(out, i, i + 4 + k + 3, .Comment)
					i += 4 + k + 3
					continue
				}
				syn_push(out, i, n, .Comment)
				return .Block_Comment
			}
			if c == '<' {
				j := i + 1
				if j < n && (line[j] == '/' || line[j] == '!' || line[j] == '?') do j += 1
				for j < n && (syn_is_ident(line[j]) || line[j] == '-' || line[j] == ':' || line[j] == '.') do j += 1
				syn_push(out, i, j, .Tag)
				i = j
				// Attributes until '>'
				for i < n && line[i] != '>' && line[i] != '<' {
					if line[i] == '"' || line[i] == '\'' {
						end, _ := syn_scan_string(line, i, line[i])
						syn_push(out, i, end, .String)
						i = end
						continue
					}
					if syn_is_ident_start(line[i]) {
						j2 := i
						for j2 < n && (syn_is_ident(line[j2]) || line[j2] == '-' || line[j2] == ':') do j2 += 1
						syn_push(out, i, j2, .Attr)
						i = j2
						continue
					}
					i += 1
				}
				if i < n && line[i] == '>' {
					syn_push(out, i, i + 1, .Tag)
					i += 1
				}
				continue
			}
			i += 1
		}
		return .None
	}

	seen_non_prefix := i > 0
	for i < n {
		c := line[i]
		nx := i + 1 < n ? line[i + 1] : 0

		if syn_line_comment(lang, line, i) {
			syn_push(out, i, n, .Comment)
			return state
		}
		if syn_has_block_comments(lang) && c == '/' && nx == '*' {
			seen_non_prefix = true
			if k := strings.index(line[i + 2:], "*/"); k >= 0 {
				syn_push(out, i, i + 2 + k + 2, .Comment)
				i += 2 + k + 2
				continue
			}
			syn_push(out, i, n, .Comment)
			return .Block_Comment
		}
		if lang == .Lua && c == '-' && strings.has_prefix(line[i:], "--[[") {
			seen_non_prefix = true
			if k := strings.index(line[i + 4:], "]]"); k >= 0 {
				syn_push(out, i, i + 4 + k + 2, .Comment)
				i += 4 + k + 2
				continue
			}
			syn_push(out, i, n, .Comment)
			return .Block_Comment
		}
		// Strings
		if c == '"' || c == '\'' || c == '`' {
			seen_non_prefix = true
			if (lang == .Python || lang == .Swift) && i + 2 < n && line[i + 1] == c && line[i + 2] == c && c != '`' {
				if k := strings.index(line[i + 3:], line[i:i + 3]); k >= 0 {
					syn_push(out, i, i + 3 + k + 3, .String)
					i += 3 + k + 3
					continue
				}
				syn_push(out, i, n, .String)
				return c == '"' ? .Triple_Double : .Triple_Single
			}
			if c == '`' && (lang == .JS || lang == .Go || lang == .Odin) {
				k := i + 1
				for k < n && line[k] != '`' {
					if line[k] == '\\' && lang == .JS do k += 1
					k += 1
				}
				if k < n {
					syn_push(out, i, k + 1, .String)
					i = k + 1
					continue
				}
				syn_push(out, i, n, .String)
				return .Backtick
			}
			// Rust lifetimes ('a) are not strings.
			if c == '\'' && lang == .Rust && i + 2 < n && syn_is_ident_start(line[i + 1]) && line[i + 2] != '\'' {
				j := i + 1
				for j < n && syn_is_ident(line[j]) do j += 1
				i = j
				continue
			}
			end, _ := syn_scan_string(line, i, c)
			class := Syn_Class.String
			if lang == .Json || lang == .Config {
				// "key": ... -> Attr
				k := end
				for k < n && (line[k] == ' ' || line[k] == '\t') do k += 1
				if k < n && line[k] == ':' do class = .Attr
			}
			syn_push(out, i, end, class)
			i = end
			continue
		}
		// Numbers
		if syn_is_digit(c) || (c == '.' && syn_is_digit(nx)) {
			if i == 0 || !syn_is_ident(line[i - 1]) {
				seen_non_prefix = true
				j := i + 1
				for j < n && (syn_is_ident(line[j]) || (line[j] == '.' && j + 1 < n && syn_is_digit(line[j + 1]))) do j += 1 // not 2.pow() or 0..n
				syn_push(out, i, j, .Number)
				i = j
				continue
			}
		}
		// Identifiers
		if syn_is_ident_start(c) || (c == '@' && (lang == .C || lang == .Swift) && syn_is_ident_start(nx)) || (c == '$' && lang == .Shell) {
			j := i + 1
			for j < n && (syn_is_ident(line[j]) || (lang == .Css && line[j] == '-')) do j += 1
			w := line[i:j]
			class := syn_keyword(lang, w)
			if class == .Plain {
				k := j
				if lang == .Config || lang == .Css {
					if !seen_non_prefix {
						for k < n && (line[k] == ' ' || line[k] == '\t') do k += 1
						if k < n && (line[k] == ':' || line[k] == '=') do class = .Attr
					}
				} else if c == '$' {
					class = .Attr
				} else {
					if k < n && line[k] == '(' {
						class = .Func
					} else if k < n && line[k] == '!' && lang == .Rust {
						class = .Func
					} else if w[0] >= 'A' && w[0] <= 'Z' && len(w) > 1 && lang != .SQL {
						class = .Type
					}
				}
			}
			seen_non_prefix = true
			syn_push(out, i, j, class)
			i = j
			continue
		}
		// Odin/Swift/C directives and attributes: #partial, @(test), #include
		if (c == '#' && (lang == .Odin || lang == .C || lang == .Swift)) || (c == '@' && lang == .Odin) {
			seen_non_prefix = true
			j := i + 1
			for j < n && syn_is_ident(line[j]) do j += 1
			syn_push(out, i, j, .Keyword)
			i = j
			continue
		}
		if c != ' ' && c != '\t' && c != '-' do seen_non_prefix = true
		i += 1
	}
	return state
}

@(test)
test_syn_tokenize :: proc(t: ^testing.T) {
	spans := make([dynamic]Syn_Span, context.temp_allocator)
	line := `foo :: proc(x: int) -> string { return "hi" } // done`
	st := syn_tokenize_line(.Odin, line, .None, &spans)
	testing.expect_value(t, st, Syn_State.None)
	find :: proc(spans: []Syn_Span, line, word: string) -> Syn_Class {
		for s in spans {
			if line[s.start:s.start + s.len] == word do return s.class
		}
		return .Plain
	}
	testing.expect_value(t, find(spans[:], line, "proc"), Syn_Class.Keyword)
	testing.expect_value(t, find(spans[:], line, "int"), Syn_Class.Type)
	testing.expect_value(t, find(spans[:], line, `"hi"`), Syn_Class.String)
	testing.expect_value(t, find(spans[:], line, "// done"), Syn_Class.Comment)

	clear(&spans)
	st = syn_tokenize_line(.C, "int a; /* open", .None, &spans)
	testing.expect_value(t, st, Syn_State.Block_Comment)
	clear(&spans)
	st = syn_tokenize_line(.C, "still */ return 1;", st, &spans)
	testing.expect_value(t, st, Syn_State.None)
	testing.expect_value(t, spans[0].class, Syn_Class.Comment)
	testing.expect_value(t, spans[0].len, u32(len("still */")))

	clear(&spans)
	st = syn_tokenize_line(.Python, `x = """doc`, .None, &spans)
	testing.expect_value(t, st, Syn_State.Triple_Double)

	testing.expect_value(t, syn_lang_for_path("src/diff_pane.odin"), Syn_Lang.Odin)
	testing.expect_value(t, syn_lang_for_path("a/B.TSX"), Syn_Lang.JS)
	testing.expect_value(t, syn_lang_for_path("Makefile"), Syn_Lang.Shell)
	testing.expect_value(t, syn_lang_for_path("README"), Syn_Lang.None)

	// Config & CSS first-word Attr detection (O(1) tracking parity).
	clear(&spans)
	cfg1 := "  - host_name: foo: bar=baz"
	_ = syn_tokenize_line(.Config, cfg1, .None, &spans)
	testing.expect_value(t, find(spans[:], cfg1, "host_name"), Syn_Class.Attr)
	testing.expect_value(t, find(spans[:], cfg1, "foo"), Syn_Class.Plain)
	testing.expect_value(t, find(spans[:], cfg1, "bar"), Syn_Class.Plain)

	clear(&spans)
	css1 := "  background-color: var(--bg);"
	_ = syn_tokenize_line(.Css, css1, .None, &spans)
	testing.expect_value(t, find(spans[:], css1, "background-color"), Syn_Class.Attr)
	testing.expect_value(t, find(spans[:], css1, "var"), Syn_Class.Plain)

	clear(&spans)
	css2 := "/* comment */ width: 10px;"
	_ = syn_tokenize_line(.Css, css2, .None, &spans)
	testing.expect_value(t, find(spans[:], css2, "width"), Syn_Class.Plain)
}
