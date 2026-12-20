package diri

// Bootstrap of a Windows host (remote_conn.odin). Its SSH server hands commands to cmd.exe, unless
// the owner chose another shell, and none of them runs the `sh` script other hosts get. So there the
// work is a few PowerShell scripts, passed encoded: the same command line means the same thing to
// cmd, PowerShell and Git's bash. The helper is then started by its full path over a connection of
// its own, because PowerShell in between reads and rewrites what goes through it.
//
// For the same reason a host whose SSH server starts PowerShell for every command can't be used: the
// person is told how to put the default back.

import "core:encoding/base64"
import "core:fmt"
import "core:strings"
import "core:unicode/utf16"
import rp "../rproto"

REMOTE_WIN_SHELL_MSG :: "This PC opens PowerShell for SSH connections, which Diri can't work through. Set its SSH default shell back to Command Prompt, then connect again."

Remote_Win_Shell :: enum u8 {
	Cmd,
	PowerShell,
	Posix, // Git's bash
}

// What the host said about itself.
Remote_Win_Probe :: struct {
	arch:  string, // "AMD64", "ARM64"
	ready: bool,   // our helper is there, whole
	shell: Remote_Win_Shell,
	exe:   string, // where the helper is, or goes: "C:\Users\me\.diri-odin-host\bin\…"
}

// Runs `script` in the PowerShell every Windows has. -InputFormat None leaves stdin alone.
remote_windows_command :: proc(script: string) -> string {
	raw := transmute([]u8)script
	ascii := true
	for c in raw {
		if c >= 0x80 {
			ascii = false
			break
		}
	}
	bytes: []u8
	if ascii {
		bytes = make([]u8, len(raw) * 2, context.temp_allocator)
		for c, i in raw {
			bytes[2 * i] = c
		}
	} else {
		wide := make([]u16, len(script) * 2 + 1, context.temp_allocator)
		n := utf16.encode_string(wide, script)
		bytes = make([]u8, n * 2, context.temp_allocator)
		for u, i in wide[:n] {
			bytes[2 * i] = u8(u)
			bytes[2 * i + 1] = u8(u >> 8)
		}
	}
	enc, _ := base64.encode(bytes, allocator = context.temp_allocator)
	return strings.concatenate({"powershell -NoProfile -NonInteractive -InputFormat None -OutputFormat Text -EncodedCommand ", enc}, context.temp_allocator)
}

// Shared first lines. No user input is interpolated in any script (build ids and shas are validated hex).
@(private = "file")
WIN_HEAD :: `$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue'
$h=$env:USERPROFILE;if(!$h){$h=[Environment]::GetFolderPath('UserProfile')}
`
@(private = "file")
WIN_FILES :: WIN_HEAD + `$d="$h\.diri-odin-host\bin"
function sum($p){$i=[IO.File]::OpenRead($p);try{[BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($i)).Replace('-','').ToLower()}finally{$i.Close()}}
function b($s){[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s))}
`

// Prints "DIRI-WIN <arch> <ready 0|1> <default shell, base64> <helper's path, base64>".
remote_windows_probe_script :: proc(build, sha: string) -> string {
	return strings.concatenate({WIN_FILES, `$f="$d\diri-odin-host-`, build, `.exe"
$a=$env:PROCESSOR_ARCHITEW6432;if(!$a){$a=$env:PROCESSOR_ARCHITECTURE}
$r=0;if([IO.File]::Exists($f) -and (sum $f) -eq '`, sha, `'){$r=1}
$s=[Microsoft.Win32.Registry]::GetValue('HKEY_LOCAL_MACHINE\SOFTWARE\OpenSSH','DefaultShell',$null);if(!$s){$s='cmd.exe'}
[Console]::Out.WriteLine("DIRI-WIN $a $r $(b $s) $(b $f)")
`}, context.temp_allocator)
}

// Reads exactly `size` bytes from stdin, checks them and puts them in place. Stdin is opened as a file:
// [Console]::OpenStandardInput() stops for good after some 64 KB from Windows' SSH server. Falls back
// to OpenStandardInput() if Win32Native isn't present (e.g. PowerShell 7 / .NET Core).
remote_windows_install_script :: proc(a: Remote_Artifact, size: int, nonce: string) -> string {
	return strings.concatenate({WIN_FILES, fmt.tprintf(`$t="$d\.tmp-%s";$f="$d\diri-odin-host-%s.exe";$n=%d
[void][IO.Directory]::CreateDirectory($d)
$i=$null;try{{$p=[Console].Assembly.GetType('Microsoft.Win32.Win32Native').GetMethod('GetStdHandle',[Reflection.BindingFlags]'NonPublic,Static').Invoke($null,@(-10));if($p){{$i=New-Object IO.FileStream((New-Object Microsoft.Win32.SafeHandles.SafeFileHandle($p,$false)),'Read',1,$false)}}}}catch{{}};if(!$i){{$i=[Console]::OpenStandardInput()}}
$o=[IO.File]::Create($t);$b=New-Object byte[] 65536
try{{while($n -gt 0){{$k=$i.Read($b,0,[Math]::Min($n,$b.Length));if($k -le 0){{break}};$o.Write($b,0,$k);$n-=$k}}}}finally{{$o.Close()}}
if((sum $t) -eq '%s'){{if([IO.File]::Exists($f)){{[IO.File]::Delete($f)}};[IO.File]::Move($t,$f);$m='DIRI-INSTALLED'}}else{{[IO.File]::Delete($t);$m='DIRI-BADSUM'}}
[Console]::Out.WriteLine($m)
`, nonce, a.build, size, a.sha)}, context.temp_allocator)
}

remote_windows_parse_probe :: proc(line: string) -> (p: Remote_Win_Probe, ok: bool) {
	f := strings.fields(line, context.temp_allocator)
	if len(f) != 5 || f[0] != "DIRI-WIN" do return
	text :: proc(b64: string) -> string {
		data, err := base64.decode(b64, allocator = context.temp_allocator)
		return err == nil ? string(data) : ""
	}
	p.arch = f[1]
	p.ready = f[2] == "1"
	p.exe = text(f[4])
	shell := strings.to_lower(text(f[3]), context.temp_allocator)
	if i := strings.last_index_any(shell, "\\/"); i >= 0 do shell = shell[i + 1:]
	switch strings.trim_suffix(shell, ".exe") {
	case "powershell", "pwsh": p.shell = .PowerShell
	case "bash", "sh", "zsh": p.shell = .Posix
	}
	// The path goes on a command line: a quote can't be in a Windows file name, a line break can't either.
	drive := len(p.exe) >= 4 && ((p.exe[0] >= 'A' && p.exe[0] <= 'Z') || (p.exe[0] >= 'a' && p.exe[0] <= 'z')) && p.exe[1] == ':' && (p.exe[2] == '\\' || p.exe[2] == '/')
	if !drive || strings.index_any(p.exe, "\"'%") >= 0 do return p, false
	for ch in transmute([]u8)p.exe do if ch < 0x20 || ch == 0x7f do return p, false
	return p, true
}

// The command that starts the helper, in the words of the shell that gets it. "" = it can't be done.
remote_windows_serve_command :: proc(p: Remote_Win_Probe, allocator := context.temp_allocator) -> string {
	switch p.shell {
	case .Cmd: return fmt.aprintf(`"%s" serve ready`, p.exe, allocator = allocator)
	case .Posix:
		fwd, _ := strings.replace_all(p.exe, "\\", "/", context.temp_allocator)
		return fmt.aprintf(`'%s' serve ready`, fwd, allocator = allocator)
	case .PowerShell:
	}
	return ""
}

// The helper that runs there: 64-bit ARM Windows runs x64 programs.
remote_windows_artifact :: proc(arts: []Remote_Artifact) -> ^Remote_Artifact {
	for &a in arts do if a.platform == "windows-amd64" do return &a
	return nil
}

// ── Questions the phone asks (phone_spawn.odin), and the setup page ──────────────────────────────

// Lines out as UTF-8, whatever the console's own encoding is.
@(private = "file")
WIN_SAY :: `$w=[Console]::OpenStandardOutput();function say($s){$x=[Text.Encoding]::UTF8.GetBytes([string]$s+[char]10);$w.Write($x,0,$x.Length)}
`

// The command an agent's maker gives for Windows, in a PowerShell of its own: some of them end the
// shell they run in. "DIRI-DONE" once `cli` can be found, else "DIRI-ERR <why>": what stopped it, or
// what it said last. `command` and `cli` come from the table (remote_install.odin).
remote_windows_agent_install_script :: proc(command, cli: string) -> string {
	// Quote package names and URLs in single quotes so PowerShell never parses `@scope/pkg` as
	// splatting syntax or `&` in URLs as the call operator (outer single quotes double them to `''`).
	cmd := command
	route, arg := host_route(command)
	#partial switch route {
	case .Script: cmd = fmt.tprintf("irm '%s' | iex", arg)
	case .Npm:    cmd = fmt.tprintf("npm.cmd install -g '%s'", arg)
	case .Uv:     cmd = fmt.tprintf("uv tool install '%s'", arg)
	case:
		if strings.has_prefix(command, "npm ") do cmd = strings.concatenate({"npm.cmd", command[len("npm"):]}, context.temp_allocator)
	}
	// No double quotes: PowerShell 5 doesn't pass them on.
	inner := strings.concatenate({`$ProgressPreference='SilentlyContinue';[Net.ServicePointManager]::SecurityProtocol=[Net.ServicePointManager]::SecurityProtocol -bor 3072;$env:CODEX_NON_INTERACTIVE='1';$env:CONFIGURE='false';try{`, cmd, `}catch{'DIRI-WHY '+$_.Exception.Message;exit 1}`}, context.temp_allocator)
	quoted, _ := strings.replace_all(inner, "'", "''", context.temp_allocator)
	return strings.concatenate({WIN_HEAD, WIN_SAY, win_agent_path(), "Set-Location $env:TEMP\n$ErrorActionPreference='Continue'\n$q=@(powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -InputFormat None -OutputFormat Text -Command '", quoted, `' 2>&1|ForEach-Object{([string]$_ -replace '\x1b\[[0-9;?]*[A-Za-z]','').Trim()}|Where-Object{$_})
if(Get-Command '`, cli, `' -CommandType Application -ErrorAction SilentlyContinue){say 'DIRI-DONE';exit 0}
$l=@($q|Where-Object{$_ -like 'DIRI-WHY *'}|ForEach-Object{$_.Substring(9)})+@($q|Where-Object{$_ -match '^(npm )?err(or|!)|failed|denied|cannot|not supported'})+@($q|Select-Object -Last 1)+'The installer finished without installing it.'
say ('DIRI-ERR '+($l[0] -replace '\s+',' '));exit 1
`}, context.temp_allocator)
}

// Puts the folders agents install themselves into on $env:PATH.
@(private = "file")
win_agent_path :: proc() -> string {
	dirs := rp.WIN_AGENT_DIRS
	list := strings.join(dirs[:], "','", context.temp_allocator)
	return strings.concatenate({"foreach($x in '", list, "'){$env:PATH+=\";$h\\$($x.Replace('/','\\'))\"}\n"}, context.temp_allocator)
}

// Where each of `names` is, one path per line without its ".exe", then "ok".
remote_windows_agents_script :: proc(names: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, WIN_HEAD)
	strings.write_string(&sb, WIN_SAY)
	strings.write_string(&sb, win_agent_path())
	if len(names) > 0 {
		strings.write_string(&sb, "foreach($c in (Get-Command ")
		for n, i in names {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_byte(&sb, '\'')
			strings.write_string(&sb, n)
			strings.write_byte(&sb, '\'')
		}
		strings.write_string(&sb, " -CommandType Application -EA 0)){say (($c.Source -replace '\\.[A-Za-z0-9]+$','').Replace('\\','/'))}\n")
	}
	strings.write_string(&sb, "say 'ok'\n")
	return strings.to_string(sb)
}

// The full path of `path` ("~", "~/x" or "C:/x"), then the folders in it, one per line.
remote_windows_folders_script :: proc(path: string) -> string {
	b64, _ := base64.encode(transmute([]u8)path, allocator = context.temp_allocator)
	return strings.concatenate({WIN_HEAD, WIN_SAY, "$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('", b64, `'))
if($p -eq '~'){$p=$h}elseif($p.StartsWith('~/')){$p=$h+'\'+$p.Substring(2)}elseif($p -notmatch '^[A-Za-z]:[\\/]'){exit 3}
$i=[IO.DirectoryInfo]$p;if(!$i.Exists){exit 3}
say $i.FullName.Replace('\','/')
foreach($s in $i.GetDirectories()){if(!$s.Name.StartsWith('.') -and !($s.Attributes -band [IO.FileAttributes]::Hidden)){say $s.Name}}
`}, context.temp_allocator)
}

// The network address of the adapter the PC reaches the network through (remote_setup.odin).
remote_windows_mac_script :: proc() -> string {
	return strings.concatenate({WIN_HEAD, WIN_SAY, `foreach($r in (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue|Sort-Object {$_.RouteMetric+$_.InterfaceMetric})){
$a=Get-NetAdapter -InterfaceIndex $r.ifIndex -ErrorAction SilentlyContinue
if($a -and $a.HardwareInterface){say $a.MacAddress;break}}
say 'ok'
`}, context.temp_allocator)
}
