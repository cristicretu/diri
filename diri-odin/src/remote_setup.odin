package diri

// Settings › Hosts › ⋯ › Set up…: one host's way from "can't reach" to "wakes when I press Wake".
// The first list is what Diri sees for itself, from the state of the link and ssh's own words: one
// step is open at a time, the first that isn't done. The last list is what only someone at the
// computer can check. Between them, how the host is woken (remote_wake.odin).
//
// Find looks the network address up: a connected host is asked which adapter it is on; another one
// is in this computer's neighbour table when both are on the same network. Nothing found is logged.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

Remote_Setup_Str :: enum u8 {
	Menu,
	Title,          // %s = host
	Connect,
	Again,
	Answers,
	Answers_How,
	Trusted,
	Trusted_How,
	Key,
	Key_How,
	Ready,
	Agents,
	Install,        // %s = Claude Code or Codex
	Installing,
	Install_Failed, // %s: %s = why
	Wake,
	Wake_Missed,
	Missed_Home,    // no home address is set
	Missed_Away,    // %d = port
	Mac,
	Mac_Find,
	Mac_Finding,
	Mac_None,
	Mac_Bad,
	Addr,
	Addr_Bad,
	Port,
	Save,
	By_Hand,
	Bios,
	Bios_How,
	Adapter,
	Adapter_How,
	Fast,
	Fast_How,
	Sleep,
	Sleep_How,
	Router,
	Router_How,     // %d = port
	Test,
	Test_How,
	Copy,
}

@(rodata)
REMOTE_SETUP_STRINGS := [Locale][Remote_Setup_Str]string{
	.EN = {
		.Menu        = "Set up…",
		.Title       = "Set up %s",
		.Connect     = "Connect",
		.Again       = "Try again",
		.Answers     = "Answers over SSH",
		.Answers_How = "Make sure the computer is on. In Windows, add OpenSSH Server in Settings > System > Optional features, then open Services and set OpenSSH SSH Server to start automatically.",
		.Trusted     = "Trusted by this computer",
		.Trusted_How = "Run this once in a terminal and answer yes:",
		.Key         = "Accepts your SSH key",
		.Key_How     = "Add your public key on that computer, to .ssh\\authorized_keys in your user folder. If you are an administrator there, Windows reads C:\\ProgramData\\ssh\\administrators_authorized_keys instead.",
		.Ready       = "Ready for sessions",
		.Agents      = "Has agents",
		.Install     = "Install %s",
		.Installing  = "Installing %s…",
		.Install_Failed = "Couldn't install %s: %s",
		.Wake        = "Wake",
		.Wake_Missed = "No answer to Wake",
		.Missed_Home = "Check its network cable, and Wake on LAN in its BIOS. To wake it from elsewhere, choose Set up… and add your home address.",
		.Missed_Away = "At home, check its network cable, and Wake on LAN in its BIOS. Away from home, check that your router forwards UDP port %d to it.",
		.Mac         = "Network address (MAC)",
		.Mac_Find    = "Find",
		.Mac_Finding = "Looking…",
		.Mac_None    = "Not found. In Windows, run ipconfig /all and copy the Physical Address of the cable connection.",
		.Mac_Bad     = "That isn't a network address. It looks like 01-23-45-67-89-AB.",
		.Addr        = "Home address, to wake it from elsewhere (optional)",
		.Addr_Bad    = "Check the home address and the port.",
		.Port        = "Port",
		.Save        = "Save",
		.By_Hand     = "Check on the computer",
		.Bios        = "BIOS",
		.Bios_How    = "Turn on Wake on LAN.",
		.Adapter     = "Network",
		.Adapter_How = "Use a cable. In Device Manager, open the network adapter and, under Power Management, let it wake the computer.",
		.Fast        = "Fast startup",
		.Fast_How    = "Turn it off in Control Panel > Power Options > Choose what the power buttons do.",
		.Sleep       = "Sleep",
		.Sleep_How   = "Set it to Never when plugged in. Sessions pause while the computer sleeps.",
		.Router      = "Router",
		.Router_How  = "Forward UDP port %d to the computer.",
		.Test        = "Test",
		.Test_How    = "Shut the computer down, then press Wake in Hosts.",
		.Copy        = "Copy",
	},
	.ES = {
		.Menu        = "Configurar…",
		.Title       = "Configurar %s",
		.Connect     = "Conexión",
		.Again       = "Reintentar",
		.Answers     = "Responde por SSH",
		.Answers_How = "Comprueba que el equipo esté encendido. En Windows, añade Servidor de OpenSSH en Configuración > Sistema > Características opcionales; después abre Servicios y pon OpenSSH SSH Server en inicio automático.",
		.Trusted     = "Este equipo confía en él",
		.Trusted_How = "Ejecuta esto una vez en un terminal y responde yes:",
		.Key         = "Acepta tu clave SSH",
		.Key_How     = "Añade tu clave pública en ese equipo, en .ssh\\authorized_keys de tu carpeta de usuario. Si allí eres administrador, Windows lee C:\\ProgramData\\ssh\\administrators_authorized_keys.",
		.Ready       = "Listo para sesiones",
		.Agents      = "Tiene agentes",
		.Install     = "Instalar %s",
		.Installing  = "Instalando %s…",
		.Install_Failed = "No se ha podido instalar %s: %s",
		.Wake        = "Encender",
		.Wake_Missed = "No ha respondido",
		.Missed_Home = "Revisa su cable de red y Wake on LAN en su BIOS. Para encenderlo desde fuera, elige Configurar… y añade la dirección de casa.",
		.Missed_Away = "En casa, revisa su cable de red y Wake on LAN en su BIOS. Fuera de casa, comprueba que el router redirige el puerto UDP %d al equipo.",
		.Mac         = "Dirección de red (MAC)",
		.Mac_Find    = "Buscar",
		.Mac_Finding = "Buscando…",
		.Mac_None    = "No encontrada. En Windows, ejecuta ipconfig /all y copia la dirección física de la conexión por cable.",
		.Mac_Bad     = "No es una dirección de red. Tiene este aspecto: 01-23-45-67-89-AB.",
		.Addr        = "Dirección de casa, para encenderlo desde fuera (opcional)",
		.Addr_Bad    = "Revisa la dirección de casa y el puerto.",
		.Port        = "Puerto",
		.Save        = "Guardar",
		.By_Hand     = "Comprueba en el equipo",
		.Bios        = "BIOS",
		.Bios_How    = "Activa Wake on LAN.",
		.Adapter     = "Red",
		.Adapter_How = "Usa un cable. En el Administrador de dispositivos, abre el adaptador de red y, en Administración de energía, permite que reactive el equipo.",
		.Fast        = "Inicio rápido",
		.Fast_How    = "Desactívalo en Panel de control > Opciones de energía > Elegir el comportamiento de los botones de inicio/apagado.",
		.Sleep       = "Suspensión",
		.Sleep_How   = "Ponla en Nunca con el equipo enchufado. Las sesiones se pausan mientras está suspendido.",
		.Router      = "Router",
		.Router_How  = "Redirige el puerto UDP %d al equipo.",
		.Test        = "Prueba",
		.Test_How    = "Apaga el equipo y pulsa Encender en Hosts.",
		.Copy        = "Copiar",
	},
	.ZH = {
		.Menu        = "设置…",
		.Title       = "设置 %s",
		.Connect     = "连接",
		.Again       = "重试",
		.Answers     = "可通过 SSH 访问",
		.Answers_How = "请确认电脑已开机。在 Windows 中，打开“设置 > 系统 > 可选功能”添加 OpenSSH 服务器，然后在“服务”中将 OpenSSH SSH Server 设为自动启动。",
		.Trusted     = "已被这台电脑信任",
		.Trusted_How = "在终端中运行一次并回答 yes：",
		.Key         = "接受你的 SSH 密钥",
		.Key_How     = "在那台电脑上，将你的公钥添加到用户文件夹的 .ssh\\authorized_keys。如果你是管理员，Windows 会改为读取 C:\\ProgramData\\ssh\\administrators_authorized_keys。",
		.Ready       = "可以运行会话",
		.Agents      = "已有智能体",
		.Install     = "安装 %s",
		.Installing  = "正在安装 %s…",
		.Install_Failed = "无法安装 %s：%s",
		.Wake        = "唤醒",
		.Wake_Missed = "唤醒后没有响应",
		.Missed_Home = "请检查网线，以及 BIOS 中的 Wake on LAN。要从外面唤醒，请在“设置…”中添加家庭地址。",
		.Missed_Away = "在家时，请检查网线，以及 BIOS 中的 Wake on LAN。在外面时，请检查路由器是否将 UDP 端口 %d 转发到这台电脑。",
		.Mac         = "网络地址 (MAC)",
		.Mac_Find    = "查找",
		.Mac_Finding = "正在查找",
		.Mac_None    = "未找到。在 Windows 中运行 ipconfig /all，复制有线连接的物理地址。",
		.Mac_Bad     = "这不是网络地址。格式类似 01-23-45-67-89-AB。",
		.Addr        = "家庭地址，用于从外部唤醒（可选）",
		.Addr_Bad    = "请检查家庭地址和端口。",
		.Port        = "端口",
		.Save        = "保存",
		.By_Hand     = "在电脑上检查",
		.Bios        = "BIOS",
		.Bios_How    = "开启 Wake on LAN。",
		.Adapter     = "网络",
		.Adapter_How = "使用网线。在设备管理器中打开网络适配器，在“电源管理”中允许它唤醒电脑。",
		.Fast        = "快速启动",
		.Fast_How    = "在“控制面板 > 电源选项 > 选择电源按钮的功能”中关闭。",
		.Sleep       = "睡眠",
		.Sleep_How   = "接通电源时设为“从不”。电脑睡眠时会话会暂停。",
		.Router      = "路由器",
		.Router_How  = "将 UDP 端口 %d 转发到这台电脑。",
		.Test        = "测试",
		.Test_How    = "将电脑关机，然后在“主机”中点按“唤醒”。",
		.Copy        = "复制",
	},
}

rstr :: proc(loc: Locale, id: Remote_Setup_Str) -> string {
	return REMOTE_SETUP_STRINGS[loc][id]
}

// ── What Diri can check ──────────────────────────────────────────────────────

Remote_Setup_Step :: enum u8 {
	Answers,
	Trusted,
	Key,
	Ready,
	Agents,
	Done,
}

// The first step that isn't done. `stuck`: something said so; without it the link is still trying.
remote_setup_step :: proc(online: bool, stats: Remote_Stats, err: string) -> (at: Remote_Setup_Step, stuck: bool) {
	if online {
		if !stats.have || !stats.h.agents_ready do return .Agents, false
		if len(strings.trim_space(stats.h.agents)) == 0 do return .Agents, true
		return .Done, false
	}
	if len(err) == 0 do return .Answers, false
	has :: proc(s: string, any_of: ..string) -> bool {
		for a in any_of do if strings.contains(s, a) do return true
		return false
	}
	if has(err, "Host key verification failed", "host key is known for", "REMOTE HOST IDENTIFICATION", "@@@@") do return .Trusted, true
	if has(err, "Permission denied", "Too many authentication failures") do return .Key, true
	// ssh itself, about the way there. Everything else was said after it was let in.
	for p in ([]string{"ssh: ", "Connection ", "kex_exchange", "banner exchange", "Timeout", "ssh connection failed", "could not start ssh", "invalid host name"}) {
		if strings.has_prefix(err, p) do return .Answers, true
	}
	return .Ready, true
}

// ── Finding the network address ──────────────────────────────────────────────

// The adapter the host reaches the network through. No single quotes: it goes inside them.
@(private = "file")
MAC_SCRIPT :: `if [ -d /sys/class/net ]; then i=$(ip route show default 2>/dev/null | sed -n "s/.* dev \([^ ]*\).*/\1/p" | head -1); cat "/sys/class/net/$i/address"; else i=$(route -n get default 2>/dev/null | sed -n "s/.*interface: //p"); ifconfig "$i" | sed -n "s/.*ether //p"; fi`

// The line about `ip` in what `arp` prints, on macOS and on Windows, or in /proc/net/arp.
remote_neighbour_mac :: proc(table, ip: string) -> (mac: Wake_Mac, ok: bool) {
	if len(ip) == 0 do return
	rest := table
	for line in strings.split_lines_iterator(&rest) {
		here := false
		for word in strings.fields(line, context.temp_allocator) {
			if strings.trim(word, "()") == ip {
				here = true
			} else if here && strings.index_any(word, ":-") > 0 {
				if m, mok := wake_parse_mac(word); mok do return m, true
			}
		}
	}
	return
}

@(private = "file")
first_mac :: proc(out: string) -> (mac: Wake_Mac, ok: bool) {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if m, mok := wake_parse_mac(line); mok do return m, true
	}
	return
}

// The HostName line of `ssh -G`: what the user's ssh settings make of the name.
remote_ssh_hostname :: proc(out: string) -> string {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "hostname ") do return strings.trim_space(line[len("hostname "):])
	}
	return ""
}

foreign import setup_platform { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign setup_platform { // daemon_posix.c, daemon_win32.c
	// `host` looked up (may wait): its IPv4 address as text in `out`. 0 = none.
	diri_host_ip4 :: proc(host: cstring, out: [^]u8, cap: i32) -> i32 ---
}

// Background thread.
remote_find_mac :: proc(host: string, online: bool) -> (mac: Wake_Mac, ok: bool) {
	if !remote_valid_target(host) do return
	if online {
		errs: string
		out, code, ran := phone_run(remote_ssh_argv(host, fmt.tprintf(`exec /bin/sh -c '%s'`, MAC_SCRIPT)), "", 1 << 16, 20_000, nil, &errs)
		if ran && (code == 0 || remote_ssh_let_in(code, remote_ssh_words(errs))) {
			if mac, ok = first_mac(out); ok do return
			out, _, ran = phone_run(remote_ssh_argv(host, remote_windows_command(remote_windows_mac_script())), "", 1 << 16, 30_000)
			if mac, ok = first_mac(ran ? out : ""); ok do return
		}
	}
	ssh := len(g_remote_cfg.ssh_path) > 0 ? g_remote_cfg.ssh_path : SSH_BIN
	out, code, ran := phone_run({ssh, "-G", "--", host}, "", 1 << 16, 10_000)
	name := ran && code == 0 ? remote_ssh_hostname(out) : ""
	if len(name) == 0 do return
	buf: [64]u8
	n := diri_host_ip4(strings.clone_to_cstring(name, context.temp_allocator), raw_data(buf[:]), i32(len(buf)))
	if n <= 0 do return
	ip := string(buf[:n])
	when ODIN_OS == .Linux {
		table, err := os.read_entire_file_from_path("/proc/net/arp", context.temp_allocator)
		if err != nil do return
		return remote_neighbour_mac(string(table), ip)
	} else {
		arp := ODIN_OS == .Windows ? "arp.exe" : "/usr/sbin/arp"
		args := []string{arp, "-a", "-n"}
		out, _, ran = phone_run(ODIN_OS == .Windows ? args[:2] : args, "", 1 << 20, 10_000)
		return remote_neighbour_mac(ran ? out : "", ip)
	}
}

@(private = "file")
Find_Job :: struct {
	host:   string,
	online: bool,
	mac:    Wake_Mac,
	ok:     bool,
}

@(private = "file")
find_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Find_Job)(p)
	j.mac, j.ok = remote_find_mac(j.host, j.online)
	free_all(context.temp_allocator)
}

@(private = "file")
find_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Find_Job)(p)
	defer {
		delete(j.host)
		free(j)
	}
	remote_setup_found(j.host, j.mac, j.ok)
	diri_os_request_render()
}

// What was found is saved at once: there is nothing to decide about it.
remote_setup_found :: proc(host: string, mac: Wake_Mac, ok: bool) {
	u := &g_rsetup
	if !u.open || remote_setup_host() != host do return // the page is gone, or another host's
	u.finding = false
	if !ok {
		u.note = .Mac_None
		return
	}
	set_field(.Mac, wake_mac_string(mac, context.temp_allocator))
	_ = remote_setup_save()
}

// ── The page ─────────────────────────────────────────────────────────────────

Remote_Setup_Field :: enum u8 {Mac, Addr, Port}

Remote_Setup_Page :: struct {
	open:     bool,
	host_buf: [128]u8,
	host_len: int,
	focus:    Maybe(Remote_Setup_Field),
	finding:  bool,
	note:     Maybe(Remote_Setup_Str), // under the fields, until the next change
	copied_t: f32,
	// what was drawn
	field_r:  [Remote_Setup_Field]Rect,
	find_r:   Rect,
	save_r:   Rect,
	copy_r:   Rect,
	again_r:  Rect,
	agent_r:  [Remote_Agent]Rect, // Install …
}

g_rsetup: Remote_Setup_Page
g_rsetup_fields: [Remote_Setup_Field]Text_Field // apart: too big to be copied with the page

remote_setup_host :: proc() -> string {
	return string(g_rsetup.host_buf[:g_rsetup.host_len])
}

remote_setup_title :: proc(loc: Locale) -> string {
	if !g_rsetup.open do return ""
	name := remote_setup_host()
	if privacy_mode_active() do name = fmt.tprintf("Host %d", remote_host_index(name) + 1)
	return fmt.tprintf(rstr(loc, .Title), name)
}

@(private = "file")
set_field :: proc(f: Remote_Setup_Field, s: string) {
	field_clear(&g_rsetup_fields[f])
	if len(s) > 0 do _ = field_append_text(&g_rsetup_fields[f], s)
}

@(private = "file")
typed :: proc(f: Remote_Setup_Field) -> string {
	return strings.trim_space(field_str(&g_rsetup_fields[f]))
}

@(private = "file")
port_text :: proc(port: int) -> string {
	return port > 0 ? fmt.tprintf("%d", port) : ""
}

remote_setup_open :: proc(app: ^App_State, hi: int) {
	if hi < 0 || hi >= len(g_remote.hosts) do return
	u := &g_rsetup
	u^ = {open = true}
	h := &g_remote.hosts[hi]
	u.host_len = copy(u.host_buf[:], h.name)
	set_field(.Mac, h.mac)
	set_field(.Addr, h.wake_addr)
	set_field(.Port, port_text(h.wake_port))
	app.settings_scroll.offset = 0
}

remote_setup_close :: proc(app: ^App_State) {
	g_rsetup.open = false
	app.settings_scroll.offset = 0
}

remote_setup_changed :: proc() -> bool {
	hi := remote_host_index(remote_setup_host())
	if hi < 0 do return false
	h := &g_remote.hosts[hi]
	return typed(.Mac) != h.mac || typed(.Addr) != h.wake_addr || typed(.Port) != port_text(h.wake_port)
}

remote_setup_save :: proc() -> bool {
	u := &g_rsetup
	hi := remote_host_index(remote_setup_host())
	if hi < 0 do return false
	u.note = nil
	if _, ok := wake_parse_mac(typed(.Mac)); !ok && (len(typed(.Mac)) > 0 || len(typed(.Addr)) > 0) {
		u.note = .Mac_Bad
		u.focus = .Mac
		return false
	}
	port, pok := 0, true
	if len(typed(.Port)) > 0 {
		port, pok = strconv.parse_int(typed(.Port), 10)
		pok &&= port > 0
	}
	if !pok || !remote_host_set_wake(hi, typed(.Mac), typed(.Addr), port) {
		u.note = .Addr_Bad
		u.focus = .Addr
		return false
	}
	set_field(.Mac, g_remote.hosts[hi].mac) // as it is kept
	return true
}

remote_setup_draw :: proc(dl: ^Draw_List, app: ^App_State, pane: Rect, th: ^Theme, mx, my: f32, is_top: bool, dt: f32) -> (anim: bool) {
	u := &g_rsetup
	loc := app.locale
	hi := remote_host_index(remote_setup_host())
	if hi < 0 {
		remote_setup_close(app)
		return
	}
	u.field_r, u.find_r, u.save_r, u.copy_r, u.again_r, u.agent_r = {}, {}, {}, {}, {}, {}
	if u.copied_t > 0 {
		u.copied_t = max(0, u.copied_t - dt)
		anim = true
	}
	cn := g_remote.conns[hi]
	online := remote_host_state(remote_setup_host()) == .Online
	stats := remote_conn_stats(cn)
	err, host_os := "", ""
	if cn != nil {
		err = remote_conn_err(cn)
		sync.mutex_lock(&cn.mu)
		host_os = strings.clone(cn.host_os, context.temp_allocator)
		sync.mutex_unlock(&cn.mu)
	}
	windows := len(host_os) == 0 || host_os == "windows" // until it says otherwise
	at, stuck := remote_setup_step(online, stats, err)

	sa := &app.settings_scroll
	vp := settings_general_vp(pane)
	px := pane.x + 28
	pw := max(260.0, pane.w - 56)
	live := is_top && rect_contains(vp, mx, my)
	old_clip := dl.clip
	_ = clip_push(dl, vp)
	old_fade := scroll_fade_push(dl, vp, sa.offset, sa.content_h)
	y := pane.y + 66 - scroll_shown(sa)

	heading :: proc(dl: ^Draw_List, s: string, px, y, pw: f32, th: ^Theme) -> f32 {
		draw_text_ellipsized(dl, s, px, Rect{px, y, pw, 20}, pw, 12.0, th.text_muted, .Medium)
		return y + 26
	}

	// What Diri sees
	if stuck && !online && remote_host_state(remote_setup_host()) == .Offline && !remote_conn_waking(cn) {
		al := rstr(loc, .Again)
		u.again_r = Rect{px + pw - measure_text(al, 12.0, .Regular) - 20, y - 2, measure_text(al, 12.0, .Regular) + 20, 24}
		draw_ff_button(dl, u.again_r, al, .Ghost, th, .Compact, live && rect_contains(u.again_r, mx, my), false, false)
	}
	y = heading(dl, rstr(loc, .Connect), px, y, pw, th)
	TX :: f32(24)
	for step in Remote_Setup_Step.Answers ..= Remote_Setup_Step.Agents {
		title, how: Remote_Setup_Str
		switch step {
		case .Answers: title, how = .Answers, .Answers_How
		case .Trusted: title, how = .Trusted, .Trusted_How
		case .Key:     title, how = .Key, .Key_How
		case .Ready:   title, how = .Ready, .Ready
		case .Agents:  title, how = .Agents, .Agents
		case .Done:    continue
		}
		done := step < at
		if done {
			draw_check_icon(dl, px + 7, y + 11, th.text_secondary)
		} else {
			draw_rect(dl, Rect{px + 2, y + 6, 10, 10}, Color{0, 0, 0, 0}, 5.0, step == at ? th.text_secondary : th.border_strong, 1.0)
		}
		draw_text_ellipsized(dl, rstr(loc, title), px + TX, Rect{px + TX, y, pw - TX, 22}, pw - TX, 13.0, done || step == at ? th.text : th.text_muted, .Regular)
		y += 24
		if step == .Agents && online { // each one that is missing, also when the host has another
			bx := px + TX
			for it, a in REMOTE_INSTALLERS {
				j := remote_install_find(remote_setup_host(), a)
				running := j != nil && !j.failed
				if !running && !remote_agent_missing(stats, a) do continue
				if j != nil && j.failed {
					y += draw_text_wrapped(dl, remote_install_failure(loc, j), px + TX, y, pw - TX, 12.5, 18, sbg_failed_color(th)) + 4
				}
				bl := fmt.tprintf(rstr(loc, running ? .Installing : .Install), it.name)
				bw := measure_text(bl, 12.5, .Regular) + 28
				if bx > px + TX && bx + bw > px + pw {
					bx = px + TX
					y += 36
				}
				br := Rect{bx, y + 2, bw, 30}
				if running { // not a button: there is nothing to press until it ends
					draw_text_ellipsized(dl, bl, bx, br, bw, 12.5, th.text_secondary, .Regular)
				} else {
					draw_ff_button(dl, br, bl, .Outline, th, .Compact, live && rect_contains(br, mx, my), false, false)
					u.agent_r[a] = br
				}
				bx += bw + 8
			}
			if bx > px + TX do y += 40
			continue
		}
		if step != at || !stuck do continue
		text := step == .Ready ? remote_first_line(err) : rstr(loc, how) // it says what is wrong itself
		y += draw_text_wrapped(dl, text, px + TX, y, pw - TX, 12.5, 18, th.text_secondary)
		if step == .Trusted {
			cmd := fmt.tprintf("ssh %s", privacy_mode_active() ? "…" : remote_setup_host())
			y += 6
			u.copy_r = Rect{px + TX, y, min(pw - TX, measure_text(cmd, 12.0, .Regular) + 40), 28}
			hov := live && rect_contains(u.copy_r, mx, my)
			draw_rect(dl, u.copy_r, hov ? th.hover_fill : Color{0, 0, 0, 0}, 7.0, hov ? th.border_strong : th.border, 1.0)
			draw_text_ellipsized(dl, cmd, u.copy_r.x + 10, u.copy_r, u.copy_r.w - 36, 12.0, th.text, .Regular)
			draw_ui_icon(dl, u.copied_t > 0 ? .Check : .Copy_01, u.copy_r.x + u.copy_r.w - 15, u.copy_r.y + 14, 12.0, hov ? th.text : th.text_muted)
			tip_hov(hov, u.copy_r, rstr(loc, .Copy), "", 9640)
			y += 28
		}
		y += 8
	}

	// How it is woken
	y = heading(dl, rstr(loc, .Wake), px, y + 16, pw, th)
	ime: [4]f32
	label :: proc(dl: ^Draw_List, s: string, x, y, w: f32, th: ^Theme) {
		draw_text_ellipsized(dl, s, x, Rect{x, y, w, 18}, w, 12.0, th.text_secondary, .Regular)
	}
	find := rstr(loc, u.finding ? .Mac_Finding : .Mac_Find)
	fw := measure_text(find, 12.5, .Regular) + 28
	label(dl, rstr(loc, .Mac), px, y, pw, th)
	y += 21
	u.field_r[.Mac] = Rect{px, y, min(220.0, pw - fw - 8), 32}
	draw_ff_text_input(dl, u.field_r[.Mac], &g_rsetup_fields[.Mac], "01-23-45-67-89-AB", u.focus == .Mac, th, &ime, 8.0)
	fr := Rect{u.field_r[.Mac].x + u.field_r[.Mac].w + 8, y + 1, fw, 30}
	if u.finding {
		draw_text_ellipsized(dl, find, fr.x + 4, fr, fr.w, 12.5, th.text_secondary, .Regular)
	} else {
		draw_ff_button(dl, fr, find, .Outline, th, .Compact, live && rect_contains(fr, mx, my), false, false)
		u.find_r = fr
	}
	y += 42
	PORT_W :: f32(84)
	aw := min(320.0, pw - PORT_W - 12)
	label(dl, rstr(loc, .Addr), px, y, aw, th)
	label(dl, rstr(loc, .Port), px + aw + 12, y, PORT_W, th)
	y += 21
	u.field_r[.Addr] = Rect{px, y, aw, 32}
	u.field_r[.Port] = Rect{px + aw + 12, y, PORT_W, 32}
	draw_ff_text_input(dl, u.field_r[.Addr], &g_rsetup_fields[.Addr], "home.example.com", u.focus == .Addr, th, &ime, 8.0)
	draw_ff_text_input(dl, u.field_r[.Port], &g_rsetup_fields[.Port], fmt.tprintf("%d", WAKE_PORT), u.focus == .Port, th, &ime, 8.0)
	y += 40
	if note, has := u.note.?; has {
		y += draw_text_wrapped(dl, rstr(loc, note), px, y, pw, 12.5, 18, note == .Mac_None ? th.text_secondary : sbg_failed_color(th)) + 8
	}
	if remote_setup_changed() {
		sl := rstr(loc, .Save)
		u.save_r = Rect{px, y, measure_text(sl, 13.0, .Regular) + 32, 30}
		draw_ff_button(dl, u.save_r, sl, .Primary, th, .Compact, live && rect_contains(u.save_r, mx, my), false, false)
		y += 38
	}

	// What only someone there can check
	y = heading(dl, rstr(loc, .By_Hand), px, y + 12, pw, th)
	Item :: struct {
		name, how: Remote_Setup_Str,
		show:      bool,
	}
	items := [?]Item{
		{.Bios, .Bios_How, true},
		{.Adapter, .Adapter_How, windows},
		{.Fast, .Fast_How, windows},
		{.Sleep, .Sleep_How, true},
		{.Router, .Router_How, len(typed(.Addr)) > 0},
		{.Test, .Test_How, true},
	}
	lw: f32 = 0
	for it in items do if it.show do lw = max(lw, measure_text(rstr(loc, it.name), 12.5, .Regular))
	for it in items {
		if !it.show do continue
		how := rstr(loc, it.how)
		if it.name == .Router {
			port, pok := strconv.parse_int(typed(.Port), 10)
			how = fmt.tprintf(how, pok && port > 0 ? port : WAKE_PORT)
		}
		draw_text_ellipsized(dl, rstr(loc, it.name), px, Rect{px, y, lw + 4, 18}, lw + 4, 12.5, th.text_muted, .Regular)
		vx := px + lw + 18
		y += draw_text_wrapped(dl, how, vx, y, px + pw - vx, 12.5, 18, th.text_secondary) + 7
	}

	dl.fade = old_fade
	dl.clip = old_clip
	sa.content_h = y + 16 - vp.y + scroll_shown(sa)
	if over := max(0, sa.content_h - vp.h); sa.offset > over {
		sa.offset = over
		anim = true
	}
	anim |= draw_overlay_scrollbar(dl, vp, sa, mx, my, th, dt)
	return
}

// The back arrow is the title's (settings_simple.odin). The page takes every click.
remote_setup_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_rsetup
	if g_set_gen.back_r.w > 0 && rect_contains(g_set_gen.back_r, x, y) {
		remote_setup_close(app)
		return true
	}
	u.focus = nil
	for r, f in u.field_r do if rect_contains(r, x, y) {
		u.focus = f
		return true
	}
	for r, a in u.agent_r do if r.w > 0 && rect_contains(r, x, y) {
		remote_install_start(remote_setup_host(), a)
		return true
	}
	switch {
	case rect_contains(u.find_r, x, y):
		u.finding = true
		u.note = nil
		j := new(Find_Job, runtime.heap_allocator())
		j.host = strings.clone(remote_setup_host(), runtime.heap_allocator())
		j.online = remote_host_state(j.host) == .Online
		diri_os_dispatch_async_bg(find_work, find_done, j)
	case rect_contains(u.save_r, x, y):
		_ = remote_setup_save()
	case rect_contains(u.again_r, x, y):
		if cn := remote_host_conn(remote_setup_host()); cn != nil do remote_conn_kick(cn)
	case rect_contains(u.copy_r, x, y):
		cmd := fmt.tprintf("ssh %s", remote_setup_host())
		diri_os_clipboard_set(raw_data(cmd), i32(len(cmd)))
		u.copied_t = 1.5
	case:
		return false
	}
	return true
}

remote_setup_key :: proc(app: ^App_State, e: Event) -> bool {
	u := &g_rsetup
	if !u.open do return false
	if e.key == .Escape {
		if u.focus != nil do u.focus = nil
		else do remote_setup_close(app)
		return true
	}
	f, typing := u.focus.?
	if !typing do return false
	fld := &g_rsetup_fields[f]
	has_cmd := (e.mods & MOD_CMD) != 0
	#partial switch e.key {
	case .Enter:
		_ = remote_setup_save()
		return true
	case .Tab:
		n := len(Remote_Setup_Field)
		u.focus = Remote_Setup_Field((int(f) + ((e.mods & MOD_SHIFT) != 0 ? n - 1 : 1)) % n)
		return true
	case .V:
		if has_cmd {
			buf: [512]u8
			if n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf))); n > 0 do field_append_text(fld, strings.trim_space(string(buf[:n])))
			u.note = nil
			return true
		}
	case .C, .X:
		if has_cmd {
			if sel := field_selected_text(fld); len(sel) > 0 {
				diri_os_clipboard_set(raw_data(sel), i32(len(sel)))
				if e.key == .X do field_delete_selection(fld)
			}
			return true
		}
	}
	field_handle_event(fld, e)
	u.note = nil
	return true
}

remote_setup_text :: proc(app: ^App_State, e: Event) -> bool {
	f, typing := g_rsetup.focus.?
	if !g_rsetup.open || !typing do return false
	field_handle_event(&g_rsetup_fields[f], e)
	g_rsetup.note = nil
	return true
}
