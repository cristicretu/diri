package diri

// diri-odin --remote-soak <seconds> [--ssh <path>] [--hold]
//
// Runs the app's remote layer exactly as the GUI boots it (hosts.json under $HOME/.diri-odin, one
// link per host, de-duplication, the per-frame remote_tick), without a window, for <seconds>, then
// prints the hosts and their link states. --ssh swaps in another ssh binary (a fake host);
// --hold keeps every host wanted, as if Settings › Hosts stayed open. Used to count ssh spawns.

import "core:fmt"
import "core:strconv"
import "core:time"

remote_soak_main :: proc(args: []string) -> int {
	secs := 120
	hold := false
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--ssh":
			if i + 1 < len(args) { i += 1; g_remote_cfg.ssh_path = args[i] }
		case "--hold":
			hold = true
		case:
			if n, ok := strconv.parse_int(args[i]); ok && n > 0 do secs = n
		}
	}
	g_remote_headless = true
	g_remote_ctx = context
	app := new(App_State)
	remote_boot(app)
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < f64(secs) {
		diri_os_headless_run_loop(0.1) // main-queue work: host de-duplication results
		remote_tick(app)
		if hold do for cn in g_remote.conns do remote_conn_hold(cn, 5000)
		free_all(context.temp_allocator)
	}
	for h, i in g_remote.hosts {
		cn := g_remote.conns[i]
		fmt.printfln("host %s dest=%q aliases=%v state=%v connects=%d", h.name, h.dest, h.aliases[:], remote_conn_state(cn), cn.stat_connects)
	}
	return 0
}
