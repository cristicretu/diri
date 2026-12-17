#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(private = "file")
Fake_Critic_Reflex_Server :: struct {
	listen_fd:          posix.FD,
	stop:               bool,
	saw_ocr_span:       bool,
	saw_ocr_delta:      bool,
	saw_canvas_inspect: bool,
	mu:                 sync.Mutex,
}

@(private = "file")
fake_critic_reflex_serve :: proc(srv: ^Fake_Critic_Reflex_Server) {
	tmp: [4096]u8
	for !sync.atomic_load(&srv.stop) {
		pfd := posix.pollfd{fd = srv.listen_fd, events = {.IN}}
		if posix.poll(&pfd, 1, 20) <= 0 do continue
		cfd := posix.accept(srv.listen_fd, nil, nil)
		if cfd < 0 do continue
		n := posix.read(cfd, &tmp[0], len(tmp))
		if n > 0 {
			line := strings.trim_space(string(tmp[:n]))
			resp := `{"jsonrpc":"2.0","id":1,"result":{"ok":true}}` + "\n"
			if val, perr := json.parse(transmute([]u8)line, allocator = context.temp_allocator); perr == .None {
				if root, is_obj := val.(json.Object); is_obj {
					method := jstr(root, "method")
					sync.mutex_lock(&srv.mu)
					switch method {
					case "reflex.ping", "reflex.session_open", "reflex.session_close":
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true}}` + "\n"
					case "reflex.ocr_span":
						srv.saw_ocr_span = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"start_x":0.22,"start_y":0.41,"end_x":0.39,"end_y":0.41,"x":0.22,"y":0.40,"w":0.17,"h":0.025}}` + "\n"
					case "reflex.ocr_delta":
						srv.saw_ocr_delta = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"nodes":[{"label":"Q4 target: $1.8M","x":0.22,"y":0.40,"w":0.18,"h":0.025}]}}` + "\n"
					case "reflex.canvas_inspect":
						srv.saw_canvas_inspect = true
						resp = `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"zoom_pct":5.0,"is_zoom_normal":false,"free_rect":[0.1,0.1,0.8,0.8],"occupied_ratio":0.03,"elapsed_ms":0.36}}` + "\n"
					}
					sync.mutex_unlock(&srv.mu)
				}
			}
			_ = ext_write_all(cfd, transmute([]u8)resp)
		}
		posix.close(cfd)
		free_all(context.temp_allocator)
	}
}

@(test)
test_reflex_ocr_span_delta_and_canvas_inspect_roundtrip :: proc(t: ^testing.T) {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return
	} else {
		sock_path := fmt.tprintf("/tmp/diri_cua_critic_reflex_%d.sock", posix.getpid())
		_ = os.remove(sock_path)
		defer _ = os.remove(sock_path)

		addr, aok := ext_sockaddr(sock_path)
		testing.expect(t, aok, "valid unix socket path")
		fd := posix.socket(.UNIX, .STREAM)
		testing.expect(t, fd >= 0, "socket create must succeed")
		if fd < 0 do return
		defer posix.close(fd)

		if posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
			testing.fail_now(t, "failed to bind mock reflex socket")
		}
		if posix.listen(fd, 8) != .OK {
			testing.fail_now(t, "failed to listen on mock reflex socket")
		}

		srv := new(Fake_Critic_Reflex_Server)
		defer free(srv)
		srv.listen_fd = fd
		th := thread.create_and_start_with_poly_data(srv, fake_critic_reflex_serve, context)
		defer {
			sync.atomic_store(&srv.stop, true)
			thread.join(th)
			thread.destroy(th)
		}

		old_env := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
		_ = os.set_env("DIRI_REFLEX_SOCKET", sock_path)
		defer {
			reflex_sidecar_session_close()
			if len(old_env) > 0 {
				_ = os.set_env("DIRI_REFLEX_SOCKET", old_env)
			} else {
				_ = os.unset_env("DIRI_REFLEX_SOCKET")
			}
		}

		// 1. Reflex `ocr_span` sub-word drag coordinates
		sx, sy, ex, ey, box, sok := reflex_sidecar_ocr_span(8801, 4242, "Q4 target: $1.2M")
		testing.expect(t, sok, "ocr_span roundtrip should succeed")
		testing.expect(t, sx > 0.2 && ex > sx && sy > 0.3 && ey > 0.3 && box.w > 0.1)

		// 2. Reflex `ocr_delta` post-patch verification
		dnodes, dok := reflex_sidecar_ocr_delta(8801, 4242)
		testing.expect(t, dok && len(dnodes) == 1)
		testing.expect_value(t, dnodes[0].label, "Q4 target: $1.8M")

		// 3. Reflex `canvas_inspect` 0.36ms low-zoom detection
		ci := reflex_sidecar_canvas_inspect(8801, 4242)
		testing.expect(t, ci.ok, "canvas_inspect roundtrip should succeed")
		testing.expect_value(t, ci.zoom_pct, f32(5.0))
		testing.expect(t, !ci.is_zoom_normal)
		testing.expect(t, ci.elapsed_ms > 0 && ci.elapsed_ms < 1.0)

		sync.mutex_lock(&srv.mu)
		testing.expect(t, srv.saw_ocr_span)
		testing.expect(t, srv.saw_ocr_delta)
		testing.expect(t, srv.saw_canvas_inspect)
		sync.mutex_unlock(&srv.mu)
	}
}
