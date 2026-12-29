package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Paths and programs, where Windows spells them another way. The app keeps forward slashes
// everywhere; Windows takes both.

PATH_SEP :: ";" when ODIN_OS == .Windows else ":" // between the folders of PATH

SSH_BIN :: "ssh" when ODIN_OS == .Windows else "/usr/bin/ssh"

// "/x", and on Windows "C:/x", `C:\x` and `\\server\share`.
path_abs :: proc(p: string) -> bool {
	when ODIN_OS == .Windows {
		if path_drive_len(p) == 2 && len(p) > 2 && (p[2] == '/' || p[2] == '\\') do return true
		if len(p) > 1 && p[0] == '\\' && p[1] == '\\' do return true
	}
	return len(p) > 0 && p[0] == '/'
}

// 2 when `p` starts with a drive ("C:"), else 0. Any OS: links and JSON from Windows reach a Mac too.
path_drive_len :: proc(p: string) -> int {
	if len(p) < 2 || p[1] != ':' do return 0
	c := p[0] | 0x20
	return c >= 'a' && c <= 'z' ? 2 : 0
}

// `p` spelled the app's way with doubled separators collapsed ("C://Users//x" -> "C:/Users/x"); a
// leading "//" (a network share) stays. Windows only, like path_own.
path_clean :: proc(p: string) -> string {
	when ODIN_OS == .Windows {
		q := path_own(p)
		if !strings.contains(q[min(1, len(q)):], "//") do return q
		sb := strings.builder_make(context.temp_allocator)
		lead := strings.has_prefix(q, "//") ? 2 : 0
		strings.write_string(&sb, q[:lead])
		for i in lead ..< len(q) {
			if q[i] == '/' && i > lead && q[i - 1] == '/' do continue
			strings.write_byte(&sb, q[i])
		}
		return strings.to_string(sb)
	} else {
		return p
	}
}

// Whether two cleaned paths name the same place: Windows ignores case.
path_same :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return strings.equal_fold(a, b)
	} else {
		return a == b
	}
}

// Whether `p` (cleaned, absolute) is in a scratch folder that never becomes a project.
path_is_scratch :: proc(p: string) -> bool {
	under :: proc(p, dir: string) -> bool {
		d := strings.trim_right(dir, "/")
		if len(d) == 0 do return false
		return path_same(p, d) || (len(p) > len(d) && p[len(d)] == '/' && path_same(p[:len(d)], d))
	}
	for d in ([]string{"/tmp", "/private/tmp", "/var/folders", "/private/var/folders"}) do if under(p, d) do return true
	when ODIN_OS == .Windows {
		for k in ([]string{"TEMP", "TMP"}) {
			if v := os.get_env(k, context.temp_allocator); path_abs(v) && under(p, path_clean(v)) do return true
		}
		// Another user's or a short (8.3) spelling of the temp folder.
		lp := strings.to_lower(p, context.temp_allocator)
		if strings.contains(lp, "/appdata/local/temp/") || strings.has_suffix(lp, "/appdata/local/temp") do return true
		if under(p, "C:/Windows/Temp") do return true
	}
	return false
}

// A path from another program, spelled the app's way.
path_own :: proc(p: string) -> string {
	when ODIN_OS == .Windows {
		if strings.index_byte(p, '\\') < 0 do return p
		out, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
		return out
	} else {
		return p
	}
}

// Antigravity's editor puts a launcher called `agy` on PATH too (~/.antigravity/antigravity/bin), and
// that one opens a window for whatever it is given. Like every VS Code editor's it is a short script
// that starts Electron as node; the real agy is a program.
bin_is_agy_editor :: proc(name, path: string) -> bool {
	if name != "agy" do return false
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	buf: [16 << 10]u8
	n, _ := os.read_at_least(f, buf[:], len(buf)) // a script is shorter: what there is of it
	return strings.contains(string(buf[:max(n, 0)]), "ELECTRON_RUN_AS_NODE")
}

// The program `name` in `dir`, or "". On Windows the file carries an extension: npm's are .cmd.
bin_in_dir :: proc(dir, name: string) -> string {
	if len(dir) == 0 do return ""
	when ODIN_OS == .Windows {
		d := strings.trim_right(path_own(strings.trim(strings.trim_space(dir), `"`)), "/")
		if len(d) == 0 || !win_dir_has_named(d, name) do return "" // paths_windows.odin
		for ext in ([3]string{".exe", ".cmd", ".bat"}) {
			p := fmt.tprintf("%s/%s%s", d, name, ext)
			if os.is_file(p) && !bin_is_agy_editor(name, p) do return p
		}
		return ""
	} else {
		p := fmt.tprintf("%s/%s", dir, name)
		return os.exists(p) && !os.is_dir(p) && !bin_is_agy_editor(name, p) ? p : ""
	}
}

// PATH for a program in `bin_dir`: its own folder first (a script finds the node it was installed with),
// then the user's login-shell PATH and fallback install locations. Waits for the login-shell PATH
// capture if it is still running (#1604); agent launches use cli_login_path_env, which doesn't.
path_env_for :: proc(bin_dir: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("PATH=%s", cli_composed_path(bin_dir, true, context.temp_allocator), allocator = allocator)
}

// The person's shell, as a terminal starts it.
shell_argv :: proc(argv: ^[dynamic]cstring) {
	when ODIN_OS == .Windows {
		// PowerShell 7 if it's there, the one every Windows has otherwise. SHELL is not asked: Git for
		// Windows sets it to a path only its own programs understand.
		path := os.get_env("PATH", context.temp_allocator)
		for dir in strings.split_iterator(&path, PATH_SEP) {
			if p := bin_in_dir(dir, "pwsh"); len(p) > 0 {
				append(argv, strings.clone_to_cstring(p, context.temp_allocator), cstring("-NoLogo"))
				return
			}
		}
		append(argv, cstring("powershell.exe"), cstring("-NoLogo"))
	} else {
		sh, ok := os.lookup_env("SHELL", context.temp_allocator)
		if !ok || len(sh) == 0 do sh = "/bin/zsh" when ODIN_OS == .Darwin else "/bin/sh"
		append(argv, strings.clone_to_cstring(sh, context.temp_allocator), cstring("-l"))
	}
}

@(test)
test_paths :: proc(t: ^testing.T) {
	testing.expect(t, path_abs("/tmp/x") && !path_abs("x/y") && !path_abs(""))
	when ODIN_OS == .Windows {
		testing.expect(t, path_abs("C:/Users/x") && path_abs(`C:\Users\x`) && path_abs("d:/x") && !path_abs("C:x") && !path_abs("C:"))
		testing.expect(t, path_abs(`\\server\share\x`) && path_abs("//server/share") && !path_abs("1:/x"))
		testing.expect_value(t, path_own(`C:\Users\x`), "C:/Users/x")
		testing.expect_value(t, path_clean("C://Users//apava//github//diri"), "C:/Users/apava/github/diri")
		testing.expect_value(t, path_clean(`C:\\Users\\x`), "C:/Users/x")
		testing.expect_value(t, path_clean(`\\server\share\x`), "//server/share/x")
		testing.expect_value(t, path_clean("C:/Users/x"), "C:/Users/x")
		testing.expect(t, strings.has_suffix(bin_in_dir("C:/Windows/System32", "cmd"), "cmd.exe"))
		testing.expect(t, strings.has_suffix(bin_in_dir(`"C:\Windows\System32"`, "cmd"), "cmd.exe"))
	} else {
		testing.expect(t, !path_abs("C:/Users/x") && !path_abs(`\\server\share`))
		testing.expect_value(t, path_clean("/a//b"), "/a//b")
		testing.expect_value(t, path_own(`a\b`), `a\b`)
		testing.expect_value(t, bin_in_dir("/bin", "sh"), "/bin/sh")
	}
	testing.expect(t, path_is_scratch("/tmp/x") && path_is_scratch("/private/var/folders/ab/T/x") && !path_is_scratch("/tmpfoo/x") && !path_is_scratch("/Users/x/tmp"))
	when ODIN_OS == .Windows {
		testing.expect(t, path_is_scratch("C:/Users/x/AppData/Local/Temp/abc") && path_is_scratch("c:/users/x/appdata/local/temp"))
		testing.expect(t, !path_is_scratch("C:/Users/x/github/temperature"))
		if tmp := os.get_env("TEMP", context.temp_allocator); path_abs(tmp) {
			testing.expect(t, path_is_scratch(fmt.tprintf("%s/proj", path_clean(tmp))), "under %TEMP%")
		}
		testing.expect(t, path_same("C:/Users/X", "c:/users/x"))
	}
	testing.expect(t, path_drive_len("C:/x") == 2 && path_drive_len("z:") == 2 && path_drive_len("1:") == 0 && path_drive_len("/x") == 0)
	testing.expect(t, strings.has_prefix(path_env_for("/opt/x"), "PATH=/opt/x" + PATH_SEP))
	argv := make([dynamic]cstring, context.temp_allocator)
	shell_argv(&argv)
	testing.expect_value(t, len(argv), 2)
}
