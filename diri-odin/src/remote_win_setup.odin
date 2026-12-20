package diri

// What Diri does for a Windows host's setup page (remote_setup.odin) from here, so that little is left
// to do at the PC itself.
//
// Before there is SSH: one line for an administrator's PowerShell there, with this computer's public
// key in it. It can be run twice. Once it answers, its host key is shown and trusted on request.
//
// Connected: the four settings that decide whether it wakes and stays awake are read, and each is
// changed only when its button is pressed. Nothing restarts the network adapter, which would cut the
// connection this runs over.
//
// Names, addresses and keys are never logged.

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"

// ── The line for the PC ──────────────────────────────────────────────────────

// "ssh-ed25519 AAAA…" out of a public key's line; "" when it isn't one. What is left can't end the
// quotes it is put in.
remote_public_key_of :: proc(line: string) -> string {
	f := strings.fields(line, context.temp_allocator)
	if len(f) < 2 || len(f[1]) < 40 do return ""
	switch f[0] {
	case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa":
	case: return ""
	}
	for c in transmute([]u8)f[1] {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '+' || c == '/' || c == '=') do return ""
	}
	return strings.concatenate({f[0], " ", f[1]}, context.temp_allocator)
}

@(private = "file")
WIN_ADMIN :: `if(!([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){throw 'Open PowerShell as administrator and run this again.'}`

// The account is the one signed in at the screen, which isn't the administrator's when a password was
// asked for. Windows reads administrators' keys from a file of their own, and only if nobody else can
// write it.
remote_windows_open_line :: proc(key: string) -> string {
	k := remote_public_key_of(key)
	if len(k) == 0 do return ""
	return strings.concatenate({`& {$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';`, WIN_ADMIN, `;`,
		`if(!(Get-Service sshd -EA 0)){Write-Host 'Adding OpenSSH Server. This can take a few minutes.';Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'|Out-Null};`,
		`Set-Service sshd -StartupType Automatic;Start-Service sshd;`,
		`if(!(Get-NetFirewallRule -Name 'Diri-SSH' -EA 0)){New-NetFirewallRule -Name 'Diri-SSH' -DisplayName 'SSH from this network (Diri)' -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress LocalSubnet -Action Allow|Out-Null};`,
		`$k='`, k, `';$s=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value;$m=$s;`,
		`$e=Get-CimInstance Win32_Process -Filter "Name='explorer.exe' AND SessionId=$((Get-Process -Id $PID).SessionId)"|Select-Object -First 1;`,
		`if($e){$o=(Invoke-CimMethod $e -MethodName GetOwnerSid).Sid;if($o){$s=$o}};`,
		`$a=($s -eq $m) -or (@(Get-LocalGroupMember -SID 'S-1-5-32-544' -EA 0|ForEach-Object{$_.SID.Value}) -contains $s);`,
		`$f=if($a){"$env:ProgramData\ssh\administrators_authorized_keys"}else{(Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$s").ProfileImagePath+'\.ssh\authorized_keys'};`,
		`[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($f));`,
		`$t=if([IO.File]::Exists($f)){[IO.File]::ReadAllText($f)}else{''};`,
		`if(!$t.Contains($k)){if($t -and !$t.EndsWith([string][char]10)){$t+=[Environment]::NewLine};[IO.File]::WriteAllText($f,$t+$k+' Diri'+[Environment]::NewLine)};`,
		`$c=New-Object Security.AccessControl.FileSecurity;if($a){$c.SetSecurityDescriptorSddlForm('O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)');Set-Acl -LiteralPath $f -AclObject $c}else{$c.SetSecurityDescriptorSddlForm("D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;$s)");Set-Acl -LiteralPath $f -AclObject $c;icacls $f /setowner "*$s"|Out-Null};`,
		`$n=(New-Object Security.Principal.SecurityIdentifier $s).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1];`,
		`$i=(Get-NetIPConfiguration|Where-Object{$_.IPv4DefaultGateway}|Select-Object -First 1).IPv4Address.IPAddress;`,
		`$p="$env:ProgramData\ssh\ssh_host_ed25519_key.pub";for($w=0;$w -lt 20 -and ![IO.File]::Exists($p);$w++){Start-Sleep -Milliseconds 250};`,
		`foreach($k2 in 'ecdsa','rsa'){if(![IO.File]::Exists($p)){$q="$env:ProgramData\ssh\ssh_host_"+$k2+'_key.pub';if([IO.File]::Exists($q)){$p=$q}}};`,
		`$g='';try{if([IO.File]::Exists($p)){$g=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash([Convert]::FromBase64String(([IO.File]::ReadAllText($p) -split '\s+')[1]))).TrimEnd('=')}}catch{};`,
		`Write-Host '';Write-Host "In Diri, connect to:  $n@$($env:COMPUTERNAME.ToLower()).local";if($i){Write-Host "If it isn't found:    $n@$i"};if($g){Write-Host "Fingerprint:          SHA256:$g"}}`}, context.temp_allocator)
}

// ── This computer's key ──────────────────────────────────────────────────────

// A program that comes with ssh.
@(private = "file")
ssh_tool :: proc(name: string) -> string {
	return strings.concatenate({SSH_BIN, name[len("ssh"):]}, context.temp_allocator)
}

@(private = "file")
ssh_home :: proc() -> string {
	return os.get_env(ODIN_OS == .Windows ? "USERPROFILE" : "HOME", context.temp_allocator)
}

@(private = "file")
ssh_path_of :: proc(p: string) -> string { // as `ssh -G` prints it
	p := strings.trim(strings.trim_space(p), "\"")
	return strings.has_prefix(p, "~/") ? strings.concatenate({ssh_home(), p[1:]}, context.temp_allocator) : p
}

// What the user's ssh settings say about `host`.
@(private = "file")
ssh_settings :: proc(host: string) -> string {
	ssh := len(g_remote_cfg.ssh_path) > 0 ? g_remote_cfg.ssh_path : SSH_BIN
	out, code, ran := phone_run({ssh, "-G", "--", host}, "", 1 << 16, 10_000)
	return ran && code == 0 ? out : ""
}

@(private = "file")
ssh_setting :: proc(settings, name: string) -> string { // the first
	rest := settings
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, name) && len(line) > len(name) && line[len(name)] == ' ' do return strings.trim_space(line[len(name):])
	}
	return ""
}

// The public key ssh would sign in to `host` with: the first of its files that is there, or else the
// first the agent has. "" = none. Background thread.
remote_public_key :: proc(host: string) -> string {
	rest := ssh_settings(len(host) > 0 ? host : "localhost")
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "identityfile ") do continue
		data, err := os.read_entire_file_from_path(strings.concatenate({ssh_path_of(line[len("identityfile "):]), ".pub"}, context.temp_allocator), context.temp_allocator)
		if err != nil do continue
		if k := remote_public_key_of(string(data)); len(k) > 0 do return k
	}
	if len(g_remote_cfg.ssh_path) > 0 do return "" // a test's ssh: the real agent isn't asked
	out, code, ran := phone_run({ssh_tool("ssh-add"), "-L"}, "", 1 << 16, 5_000)
	if !ran || code != 0 do return ""
	for line in strings.split_lines_iterator(&out) do if k := remote_public_key_of(line); len(k) > 0 do return k
	return ""
}

// A key of its own for a computer without one, where ssh looks for it. Never replaces a file.
remote_make_key :: proc() -> string {
	dir := strings.concatenate({ssh_home(), "/.ssh"}, context.temp_allocator)
	if !os.exists(dir) {
		_ = os.make_directory_all(dir)
		when ODIN_OS != .Windows do _ = posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), posix.S_IRWXU)
	}
	file := strings.concatenate({dir, "/id_ed25519"}, context.temp_allocator)
	pub := strings.concatenate({file, ".pub"}, context.temp_allocator)
	if os.exists(file) || os.exists(pub) do return ""
	_, code, ran := phone_run({ssh_tool("ssh-keygen"), "-q", "-t", "ed25519", "-N", "", "-C", "Diri", "-f", file}, "", 1 << 16, 20_000)
	if !ran || code != 0 do return ""
	data, err := os.read_entire_file_from_path(pub, context.temp_allocator)
	return err == nil ? remote_public_key_of(string(data)) : ""
}

// ── Its host key ─────────────────────────────────────────────────────────────

// "SHA256:…" of the key in a known_hosts line, as ssh prints it.
remote_fingerprint :: proc(line: string) -> string {
	f := strings.fields(line, context.temp_allocator)
	if len(f) < 3 do return ""
	blob, err := base64.decode(f[2], allocator = context.temp_allocator)
	if err != nil || len(blob) < 16 do return ""
	sum := hash.hash_bytes(.SHA256, blob, context.temp_allocator)
	enc, _ := base64.encode(sum, allocator = context.temp_allocator)
	return strings.concatenate({"SHA256:", strings.trim_right(enc, "=")}, context.temp_allocator)
}

// Picks one key line from ssh-keyscan's output, preferring ed25519, then ecdsa, then rsa
// (the same order remote_windows_open_line checks for the PC's host key).
remote_pick_host_key_line :: proc(out: string) -> string {
	for alg in ([3]string{" ssh-ed25519 ", " ecdsa-sha2-", " ssh-rsa "}) {
		rest := out
		for line in strings.split_lines_iterator(&rest) {
			if len(line) > 0 && line[0] != '#' && strings.contains(line, alg) && len(remote_fingerprint(line)) > 0 do return strings.trim_space(line)
		}
	}
	return ""
}

// The line for known_hosts, as the host presents itself now. "" = it can't be had this way (through
// another host, or under another name), or the host is known already: that isn't a first meeting.
remote_host_key_line :: proc(host: string) -> string {
	set := ssh_settings(host)
	name, port := ssh_setting(set, "hostname"), ssh_setting(set, "port")
	if len(name) == 0 || name[0] == '-' || len(ssh_setting(set, "hostkeyalias")) > 0 do return ""
	for way in ([]string{"proxyjump", "proxycommand"}) do if v := ssh_setting(set, way); len(v) > 0 && v != "none" do return ""
	kh := known_hosts(set)
	if os.exists(kh) {
		as := len(port) > 0 && port != "22" ? fmt.tprintf("[%s]:%s", name, port) : name
		if _, code, ran := phone_run({ssh_tool("ssh-keygen"), "-F", as, "-f", kh}, "", 1 << 16, 5_000); !ran || code == 0 do return ""
	}
	out, _, ran := phone_run({ssh_tool("ssh-keyscan"), "-T", "8", "-p", len(port) > 0 ? port : "22", "-t", "ed25519,ecdsa,rsa", "--", name}, "", 1 << 16, 20_000)
	if !ran do return ""
	return remote_pick_host_key_line(out)
}

@(private = "file")
known_hosts :: proc(settings: string) -> string {
	raw := strings.trim_space(ssh_setting(settings, "userknownhostsfile"))
	if len(raw) == 0 do return strings.concatenate({ssh_home(), "/.ssh/known_hosts"}, context.temp_allocator)
	first := raw
	if raw[0] == '"' {
		if end := strings.index_byte(raw[1:], '"'); end >= 0 do first = raw[1:1 + end]
	} else {
		// Multiple space-separated files; preserve spaces inside a single path (e.g. C:\Users\Ana Pop\.ssh\known_hosts).
		for i := 0; i + 1 < len(raw); i += 1 {
			if raw[i] != ' ' do continue
			next := raw[i + 1:]
			is_drive := len(next) >= 3 && ((next[0] >= 'A' && next[0] <= 'Z') || (next[0] >= 'a' && next[0] <= 'z')) && next[1] == ':' && (next[2] == '/' || next[2] == '\\')
			if next[0] == '"' || next[0] == '/' || strings.has_prefix(next, "~/") || is_drive {
				first = raw[:i]
				break
			}
		}
	}
	return len(first) > 0 ? ssh_path_of(first) : strings.concatenate({ssh_home(), "/.ssh/known_hosts"}, context.temp_allocator)
}

// Adds exactly the line whose fingerprint was shown.
remote_trust_line :: proc(host, line: string) -> bool {
	if len(line) == 0 || strings.index_any(line, "\r\n") >= 0 || len(remote_fingerprint(line)) == 0 do return false
	parts := strings.fields(line, context.temp_allocator)
	if len(parts) < 3 || len(parts[0]) == 0 || parts[0][0] == '@' || parts[0][0] == '#' || strings.index_any(parts[0], "*?!") >= 0 do return false
	switch parts[1] {
	case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa":
	case: return false
	}
	path := known_hosts(ssh_settings(host))
	if sep := strings.last_index_any(path, "/\\"); sep > 0 {
		dir := path[:sep]
		if !os.exists(dir) {
			_ = os.make_directory_all(dir)
			when ODIN_OS != .Windows do _ = posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), posix.S_IRWXU)
		}
	}
	f, oerr := os.open(path, os.O_RDWR | os.O_CREATE | os.O_APPEND, os.Permissions{.Read_User, .Write_User})
	if oerr != nil do return false
	defer os.close(f)
	lead := ""
	if sz, serr := os.file_size(f); serr == nil && sz > 0 {
		last: [1]u8
		if n, rerr := os.read_at(f, last[:], sz - 1); rerr == nil && n == 1 && last[0] != '\n' do lead = "\n"
	}
	_, werr := os.write_string(f, strings.concatenate({lead, line, "\n"}, context.temp_allocator))
	return werr == nil
}

// ── Wake settings ────────────────────────────────────────────────────────────

Remote_Wake_Setting :: enum u8 {
	Magic,  // the adapter listens for the packet when the PC is off
	Device, // and may wake the PC
	Fast,   // fast startup: off, or the PC isn't really shut down and many don't wake from it
	Sleep,  // never, when plugged in
}

Remote_Wake_Fact :: enum u8 {Unknown, Wrong, Right} // Unknown: the PC doesn't say, or has no such setting

Remote_Wake_Facts :: struct {
	have:     bool,
	mac:      Wake_Mac, // zero = no adapter of its own
	cable:    bool,
	admin:    bool, // what connects there may change them
	settings: [Remote_Wake_Setting]Remote_Wake_Fact,
	raw:      [Remote_Wake_Setting]int, // as Windows has them, -1 = unknown
}

// $a: the adapter the PC reaches the network through. $w: what its driver calls the first setting;
// Realtek's has a second one, for when the PC is shut down.
@(private = "file")
WIN_ADAPTER :: `$a=$null;foreach($r in (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -EA 0|Sort-Object {$_.RouteMetric+$_.InterfaceMetric})){$x=Get-NetAdapter -InterfaceIndex $r.ifIndex -EA 0;if($x -and $x.HardwareInterface){$a=$x;break}};` +
	`function wk{if($a){Get-NetAdapterAdvancedProperty -Name $a.Name -EA 0|Where-Object{'*WakeOnMagicPacket','S5WakeOnLan' -contains $_.RegistryKeyword}}};`

@(private = "file", rodata)
WIN_WAKE_SET := [Remote_Wake_Setting]string{
	.Magic  = `wk|Where-Object{$_.RegistryValue -notcontains '1'}|ForEach-Object{$_|Set-NetAdapterAdvancedProperty -RegistryValue 1 -NoRestart};`,
	.Device = `powercfg /deviceenablewake $a.InterfaceDescription;`,
	.Fast   = `Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' HiberbootEnabled 0;`,
	.Sleep  = `powercfg /change standby-timeout-ac 0;`,
}

// Changes `set` if there is one, then prints "DIRI-WAKE <mac|-> <cable> <admin> <magic> <device>
// <fast startup> <sleep, seconds>", after "DIRI-ERR <why>" when the change didn't work.
remote_windows_wake_script :: proc(set: Maybe(Remote_Wake_Setting)) -> string {
	change := ""
	if s, has := set.?; has do change = strings.concatenate({`try{$z=(& {$ErrorActionPreference='Stop';`, WIN_WAKE_SET[s], `} 2>&1|Out-String).Trim();if($z){say ('DIRI-ERR '+($z -replace '\s+',' '))}}catch{say ('DIRI-ERR '+($_.Exception.Message -replace '\s+',' '))}
`}, context.temp_allocator)
	return strings.concatenate({`$ProgressPreference='SilentlyContinue'
$o=[Console]::OpenStandardOutput();function say($s){$x=[Text.Encoding]::UTF8.GetBytes([string]$s+[char]10);$o.Write($x,0,$x.Length)}
`, WIN_ADAPTER, "\n", change, `$m=-1;$v=-1;$mac='-';$c=0
if($a){$mac=$a.MacAddress;$c=[int]($a.NdisPhysicalMedium -ne 9);$p=@(wk);if($p){$m=[int](@($p|Where-Object{$_.RegistryValue -notcontains '1'}).Count -eq 0)}
if(@(powercfg /devicequery wake_armed) -contains $a.InterfaceDescription){$v=1}elseif(@(powercfg /devicequery wake_programmable) -contains $a.InterfaceDescription){$v=0}}
$k='HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control';$f=[int](([Microsoft.Win32.Registry]::GetValue("$k\Session Manager\Power",'HiberbootEnabled',$null) -eq 1) -and ([Microsoft.Win32.Registry]::GetValue("$k\Power",'HibernateEnabled',$null) -ne 0))
$s=-1;$q=[regex]::Matches([string](powercfg /q SCHEME_CURRENT SUB_SLEEP STANDBYIDLE),'0x([0-9a-fA-F]{8})');if($q.Count -ge 2){$s=[Convert]::ToInt64($q[$q.Count-2].Groups[1].Value,16)}
$u=[int]([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
say "DIRI-WAKE $mac $c $u $m $v $f $s"
`}, context.temp_allocator)
}

// The same changes as one line for an administrator's PowerShell at the PC.
remote_windows_wake_line :: proc(f: Remote_Wake_Facts) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "& {$ErrorActionPreference='Stop';")
	strings.write_string(&sb, WIN_ADMIN)
	strings.write_string(&sb, ";")
	strings.write_string(&sb, WIN_ADAPTER)
	for s in Remote_Wake_Setting do if f.settings[s] == .Wrong do strings.write_string(&sb, WIN_WAKE_SET[s])
	strings.write_string(&sb, "'Done.'}")
	return strings.to_string(sb)
}

remote_windows_parse_wake :: proc(out: string) -> (f: Remote_Wake_Facts, err: string) {
	rest := out
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, "DIRI-ERR ") do err = line[len("DIRI-ERR "):]
		w := strings.fields(line, context.temp_allocator)
		if len(w) != 8 || w[0] != "DIRI-WAKE" do continue
		f.mac, _ = wake_parse_mac(w[1])
		f.cable, f.admin = w[2] == "1", w[3] == "1"
		ok := true
		for s, i in Remote_Wake_Setting {
			n, nok := strconv.parse_int(w[4 + i], 10)
			ok &&= nok
			f.raw[s] = n
			right := s == .Magic || s == .Device ? 1 : 0
			f.settings[s] = n < 0 ? .Unknown : n == right ? .Right : .Wrong
		}
		f.have = ok
	}
	return
}

// Reads them, after changing one. `err`: what Windows said when it is still wrong. Background thread.
remote_wake_settings :: proc(host: string, set: Maybe(Remote_Wake_Setting)) -> (f: Remote_Wake_Facts, err: string) {
	if !remote_valid_target(host) do return {}, "invalid host name"
	errs: string
	out, _, ran := phone_run(remote_ssh_argv(host, remote_windows_command(remote_windows_wake_script(set))), "", 1 << 16, 60_000, nil, &errs)
	said: string
	f, said = remote_windows_parse_wake(out)
	if !f.have {
		err = ran ? remote_first_line(remote_ssh_words(errs)) : "it took too long"
		if len(err) == 0 do err = "the connection closed"
	} else if s, has := set.?; has && f.settings[s] != .Right {
		err = len(said) > 0 ? said : "Windows didn't keep the change"
	}
	return
}

// ── Asked by the page ────────────────────────────────────────────────────────

Remote_Setup_Ask :: enum u8 {
	Key,      // this computer's
	Make_Key,
	Host_Key, // the host's
	Trust,
	Settings,
	Agents,   // what is on the host (remote_install.odin)
}

Remote_Setup_Answer :: struct {
	host:  string,
	what:  Remote_Setup_Ask,
	set:   Maybe(Remote_Wake_Setting),
	text:  string, // a key, a known_hosts line, or why not
	ok:    bool,
	facts: Remote_Wake_Facts,
	windows: bool,
	seen:  Host_Agents_Seen,
}

// The answer goes to remote_setup_answered. All strings are the heap's.
remote_setup_ask :: proc(what: Remote_Setup_Ask, host: string, text := "", set: Maybe(Remote_Wake_Setting) = nil) {
	j := new(Remote_Setup_Answer, runtime.heap_allocator())
	j^ = {host = strings.clone(host, runtime.heap_allocator()), what = what, set = set, text = strings.clone(text, runtime.heap_allocator())}
	if cn := remote_host_conn(host); cn != nil do j.windows = remote_conn_is_windows(cn)
	diri_os_dispatch_async_bg(ask_work, ask_done, j)
}

@(private = "file")
ask_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Remote_Setup_Answer)(p)
	said := ""
	switch j.what {
	case .Key:      said = remote_public_key(j.host)
	case .Make_Key: said = remote_make_key()
	case .Host_Key: said = remote_host_key_line(j.host)
	case .Trust:    j.ok = remote_trust_line(j.host, j.text)
	case .Settings: j.facts, said = remote_wake_settings(j.host, j.set)
	case .Agents:   j.seen, said = remote_host_agents(j.host, j.windows)
	}
	delete(j.text)
	j.text = strings.clone(said)
	switch j.what {
	case .Trust:
	case .Settings: j.ok = j.facts.have
	case .Agents:   j.ok = len(said) == 0
	case .Key, .Make_Key, .Host_Key: j.ok = len(said) > 0
	}
	free_all(context.temp_allocator)
}

@(private = "file")
ask_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Remote_Setup_Answer)(p)
	defer {
		delete(j.host)
		delete(j.text)
		free(j)
	}
	remote_setup_answered(j)
	diri_os_request_render()
}
