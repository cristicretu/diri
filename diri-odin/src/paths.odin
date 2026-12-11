package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Paths and programs, where Windows spells them another way. The app keeps forward slashes
// everywhere; Windows takes both.

PATH_SEP :: ";" when ODIN_OS == .Windows else ":" // between the folders of PATH

SSH_BIN :: "ssh" when ODIN_OS == .Windows else "/usr/bin/ssh"

// "/x", and "C:/x" on Windows.
path_abs :: proc(p: string) -> bool {
	when ODIN_OS == .Windows {
		if len(p) > 2 && p[1] == ':' && (p[2] == '/' || p[2] == '\\') do return true
	}
	return len(p) > 0 && p[0] == '/'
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

// The program `name` in `dir`, or "". On Windows the file carries an extension: npm's are .cmd.
bin_in_dir :: proc(dir, name: string) -> string {
	if len(dir) == 0 do return ""
	when ODIN_OS == .Windows {
		for ext in ([3]string{".exe", ".cmd", ".bat"}) {
			p := fmt.tprintf("%s/%s%s", strings.trim_right(path_own(dir), "/"), name, ext)
			if os.is_file(p) do return p
		}
		return ""
	} else {
		p := fmt.tprintf("%s/%s", dir, name)
		return os.exists(p) && !os.is_dir(p) ? p : ""
	}
}

// PATH for a program in `bin_dir`: its own folder first (a script finds the node it was installed with),
// then the places programs go that an app started from the desktop doesn't have on its PATH.
path_env_for :: proc(bin_dir: string, allocator := context.temp_allocator) -> string {
	path := os.get_env("PATH", context.temp_allocator)
	when ODIN_OS == .Windows {
		return fmt.aprintf("PATH=%s;%s", bin_dir, path, allocator = allocator)
	} else {
		return fmt.aprintf("PATH=%s:%s/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:%s", bin_dir, os.get_env("HOME", context.temp_allocator), path, allocator = allocator)
	}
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
		testing.expect(t, path_abs("C:/Users/x") && path_abs(`C:\Users\x`) && !path_abs("C:x"))
		testing.expect_value(t, path_own(`C:\Users\x`), "C:/Users/x")
		testing.expect(t, strings.has_suffix(bin_in_dir("C:/Windows/System32", "cmd"), "cmd.exe"))
	} else {
		testing.expect(t, !path_abs("C:/Users/x"))
		testing.expect_value(t, path_own(`a\b`), `a\b`)
		testing.expect_value(t, bin_in_dir("/bin", "sh"), "/bin/sh")
	}
	testing.expect(t, strings.has_prefix(path_env_for("/opt/x"), "PATH=/opt/x" + PATH_SEP))
	argv := make([dynamic]cstring, context.temp_allocator)
	shell_argv(&argv)
	testing.expect_value(t, len(argv), 2)
}
