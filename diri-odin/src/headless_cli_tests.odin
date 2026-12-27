package diri

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_headless_never_triggers_desktop_idle_rest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d: Daemon
	d.headless = true
	d.sock_path = "/tmp/diri-headless-never-rests/daemon.sock"
	t0 := time.tick_now()

	// Never rests before any client connects, even hours past the scratch idle timeout.
	testing.expect(t, !daemon_rest_tick(&d, t0))
	testing.expect(t, !daemon_rest_tick(&d, time.tick_add(t0, DAEMON_REST_SCRATCH_NO_CLIENT)))
	testing.expect(t, !daemon_rest_tick(&d, time.tick_add(t0, 4 * time.Hour)))

	// Never rests after a client connects and disconnects either.
	append(&d.clients, Daemon_Client_Conn{fd = -1})
	defer delete(d.clients)
	testing.expect(t, !daemon_rest_tick(&d, t0))
	clear(&d.clients)
	testing.expect(t, !daemon_rest_tick(&d, t0))
	testing.expect(t, !daemon_rest_tick(&d, time.tick_add(t0, DAEMON_REST_AFTER)))
	testing.expect(t, !daemon_rest_tick(&d, time.tick_add(t0, 24 * time.Hour)))

	// Contrast: non-headless daemon still rests normally after client disconnect.
	d.headless = false
	d.rest.seen_client = true
	testing.expect(t, !daemon_rest_tick(&d, t0))
	testing.expect(t, daemon_rest_tick(&d, time.tick_add(t0, DAEMON_REST_AFTER)))
}

@(test)
test_headless_cli_option_parsing_and_bind_validation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Valid options (both separated and = forms).
	opts, err := headless_parse_opts({"--bind", "127.0.0.1", "--port=7380", "--sock", "/tmp/a.sock", "--state=/tmp/s.json", "--json", "--force", "--dry-run"})
	testing.expect_value(t, err, "")
	testing.expect(t, opts.has_bind && opts.bind_ip == 0x7F000001)
	testing.expect(t, opts.has_port && opts.port == 7380)
	testing.expect_value(t, opts.sock, "/tmp/a.sock")
	testing.expect_value(t, opts.state, "/tmp/s.json")
	testing.expect(t, opts.as_json && opts.force && opts.dry_run)

	// localhost and Tailscale 100.64.0.0/10 are accepted.
	ip, ok := headless_parse_bind_ip("localhost")
	testing.expect(t, ok && ip == 0x7F000001)
	ip, ok = headless_parse_bind_ip("100.64.0.42")
	testing.expect(t, ok && phone_ip_tailnet(ip))
	ip, ok = headless_parse_bind_ip("100.127.255.254")
	testing.expect(t, ok && phone_ip_tailnet(ip))

	// LAN / wildcard / public IPs are refused.
	for bad in ([?]string{"0.0.0.0", "192.168.1.10", "10.0.0.5", "8.8.8.8", "100.128.0.1", "not-an-ip", ""}) {
		_, bok := headless_parse_bind_ip(bad)
		testing.expectf(t, !bok, "bind %q should be rejected", bad)
	}

	// Invalid CLI flags return descriptive errors.
	_, err2 := headless_parse_opts({"--bind", "0.0.0.0"})
	testing.expect(t, len(err2) > 0)
	_, err3 := headless_parse_opts({"--port", "99999"})
	testing.expect(t, len(err3) > 0)
	_, err4 := headless_parse_opts({"--unknown-flag"})
	testing.expect(t, len(err4) > 0)
}

@(test)
test_headless_systemd_and_launchd_unit_generation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// User-only service paths.
	testing.expect_value(t,
		headless_systemd_unit_path("/home/alice", "", context.temp_allocator),
		"/home/alice/.config/systemd/user/diri-odin.service",
	)
	testing.expect_value(t,
		headless_systemd_unit_path("/home/alice", "/home/alice/.xdg", context.temp_allocator),
		"/home/alice/.xdg/systemd/user/diri-odin.service",
	)
	testing.expect_value(t,
		headless_launchd_plist_path("/Users/alice", context.temp_allocator),
		"/Users/alice/Library/LaunchAgents/dev.diri-odin.headless.plist",
	)

	env := [?]Headless_Env_Pair{
		{key = "PATH", value = "/usr/local/bin:/usr/bin:/bin"},
		{key = "DIRI_HOME", value = `/home/alice/.diri "custom"`},
	}
	svc := Headless_Service_Opts{
		exe_path   = "/home/alice/.local/bin/diri-odin",
		bind       = "127.0.0.1",
		port       = 7380,
		has_port   = true,
		sock_path  = "/home/alice/.diri-odin/daemon.sock",
		state_path = "/home/alice/.diri-odin/state.json",
		log_path   = "/home/alice/.diri-odin/daemon.log",
		env        = env[:],
	}

	unit := headless_render_systemd_unit(svc, context.temp_allocator)
	testing.expect(t, strings.contains(unit, "Description=Diri headless daemon\n"))
	testing.expect(t, strings.contains(unit, "StartLimitIntervalSec=60\n"))
	testing.expect(t, strings.contains(unit, "StartLimitBurst=5\n"))
	testing.expect(t, strings.contains(unit, `Environment="PATH=/usr/local/bin:/usr/bin:/bin"`))
	testing.expect(t, strings.contains(unit, `Environment="DIRI_HOME=/home/alice/.diri \"custom\""`))
	testing.expect(t, strings.contains(unit, "EnvironmentFile=-%h/.diri-odin/env\n"))
	testing.expect(t, strings.contains(unit, "ExecStart=/home/alice/.local/bin/diri-odin headless --bind 127.0.0.1 --port 7380 --sock /home/alice/.diri-odin/daemon.sock --state /home/alice/.diri-odin/state.json\n"))
	testing.expect(t, strings.contains(unit, "Restart=on-failure\n"))
	testing.expect(t, strings.contains(unit, "UMask=0077\n"))
	testing.expect(t, strings.contains(unit, "WantedBy=default.target\n"))
	testing.expect(t, !strings.contains(unit, "sudo"))

	// Launchd plist with XML escaping.
	mac_env := [?]Headless_Env_Pair{{key = "PATH", value = "/opt/a&b:/usr/bin"}}
	mac_svc := Headless_Service_Opts{
		exe_path = "/Users/alice/Diri & Co/diri-odin",
		bind     = "127.0.0.1",
		port     = 7380,
		has_port = true,
		log_path = "/Users/alice/.diri-odin/daemon.log",
		env      = mac_env[:],
	}
	plist := headless_render_launchd_plist(mac_svc, context.temp_allocator)
	testing.expect(t, strings.contains(plist, "<key>Label</key><string>dev.diri-odin.headless</string>"))
	testing.expect(t, strings.contains(plist, "<string>/Users/alice/Diri &amp; Co/diri-odin</string>"))
	testing.expect(t, strings.contains(plist, "<string>headless</string>"))
	testing.expect(t, strings.contains(plist, "<string>--bind</string>"))
	testing.expect(t, strings.contains(plist, "<string>127.0.0.1</string>"))
	testing.expect(t, strings.contains(plist, "<string>--port</string>"))
	testing.expect(t, strings.contains(plist, "<string>7380</string>"))
	testing.expect(t, strings.contains(plist, "<key>PATH</key><string>/opt/a&amp;b:/usr/bin</string>"))
	testing.expect(t, strings.contains(plist, "<key>SuccessfulExit</key><false/>"))
	testing.expect(t, strings.contains(plist, "<key>StandardOutPath</key><string>/Users/alice/.diri-odin/daemon.log</string>"))
	testing.expect(t, strings.contains(plist, "<key>Umask</key><integer>63</integer>"))
}

@(test)
test_headless_status_json_and_text_formatting_zero_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	{
		context.allocator = mem.tracking_allocator(&track)
		info := Daemon_Status_Info{
			running             = true,
			pid                 = 4242,
			started_at          = 1798377000,
			uptime_secs         = 125,
			build               = "g1234abcd",
			exe                 = "/usr/local/bin/diri-odin",
			sock                = "/tmp/test/daemon.sock",
			state               = "/tmp/test/state.json",
			bind                = "127.0.0.1:7380",
			headless            = true,
			sessions            = 3,
			running_agents      = 1,
			terminals           = 2,
			cmd_queue_pending   = 1,
			cmd_queue_processed = 7,
			service_installed   = true,
			service_path        = "/home/u/.config/systemd/user/diri-odin.service",
		}
		defer delete(info.agents)
		append(&info.agents, Cli_Agent{title = "Fix build", provider = "claude", pid = 9001, started_at = 1798377050})

		js := daemon_status_format_json(&info, context.allocator)
		defer delete(js)
		val, perr := json.parse(transmute([]u8)js)
		testing.expect_value(t, perr, json.Error.None)
		defer json.destroy_value(val)
		obj, is_obj := val.(json.Object)
		testing.expect(t, is_obj)
		testing.expect(t, json_obj_bool(obj, "running", false))
		testing.expect(t, json_obj_bool(obj, "headless", false))
		testing.expect_value(t, json_obj_int(obj, "pid", 0), 4242)
		testing.expect_value(t, json_obj_int(obj, "uptime_secs", 0), 125)
		testing.expect_value(t, json_obj_str(obj, "bind", ""), "127.0.0.1:7380")
		testing.expect_value(t, json_obj_int(obj, "sessions", 0), 3)
		testing.expect_value(t, json_obj_int(obj, "terminals", 0), 2)
		testing.expect_value(t, json_obj_int(obj, "cmd_queue_pending", 0), 1)
		testing.expect_value(t, json_obj_int(obj, "cmd_queue_processed", 0), 7)

		txt := daemon_status_format_text(&info, context.allocator)
		defer delete(txt)
		testing.expect(t, strings.contains(txt, "Status: running (headless)\n"))
		testing.expect(t, strings.contains(txt, "PID: 4242\n"))
		testing.expect(t, strings.contains(txt, "Uptime: 2m05s\n"))
		testing.expect(t, strings.contains(txt, "Bind: 127.0.0.1:7380\n"))
		testing.expect(t, strings.contains(txt, "Sessions: 3 (1 running agent, 2 terminals)\n"))
		testing.expect(t, strings.contains(txt, "Command queue: 1 pending, 7 processed\n"))

		stopped := Daemon_Status_Info{running = false, sock = "/tmp/test/daemon.sock"}
		stxt := daemon_status_format_text(&stopped, context.allocator)
		defer delete(stxt)
		testing.expect(t, strings.contains(stxt, "Status: stopped\n"))
	}
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}
