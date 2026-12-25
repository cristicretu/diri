#+build !windows
package cua

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Refusing_Sidecar :: struct {
	fd:     posix.FD,
	stop:   bool,
	accept: bool, // session_open succeeds
	opens:  int,
}

@(private = "file")
refusing_sidecar_serve :: proc(s: ^Refusing_Sidecar) {
	buf: [4096]u8
	for !sync.atomic_load(&s.stop) {
		pfd := posix.pollfd{fd = s.fd, events = {.IN}}
		if posix.poll(&pfd, 1, 20) <= 0 do continue
		c := posix.accept(s.fd, nil, nil)
		if c < 0 do continue
		if n := posix.read(c, &buf[0], len(buf)); n > 0 {
			ok := true
			if strings.contains(string(buf[:n]), "reflex.session_open") {
				sync.atomic_add(&s.opens, 1)
				ok = sync.atomic_load(&s.accept)
			}
			resp := ok ? `{"jsonrpc":"2.0","id":1,"result":{"ok":true,"settled":true,"wait_ms":1}}` : `{"jsonrpc":"2.0","id":1,"result":{"ok":false}}`
			_ = ext_write_all(c, transmute([]u8)resp)
			_ = ext_write_all(c, transmute([]u8)string("\n"))
		}
		posix.close(c)
	}
}

// Waits ask a window the sidecar refused only once in a while; asking for a control still tries,
// other windows are not held back, and a window it takes again is used at once.
@(test)
test_reflex_refused_window_is_not_reopened_by_every_wait :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
		path := fmt.tprintf("/tmp/diri-rf-refuse-%d.sock", posix.getpid())
		_ = os.remove(path)
		defer _ = os.remove(path)
		addr, _ := ext_sockaddr(path)
		s := new(Refusing_Sidecar)
		defer free(s)
		s.fd = posix.socket(.UNIX, .STREAM)
		defer posix.close(s.fd)
		testing.expect(t, posix.bind(s.fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK)
		testing.expect(t, posix.listen(s.fd, 8) == .OK)
		th := thread.create_and_start_with_poly_data(s, refusing_sidecar_serve, context)
		defer {
			sync.atomic_store(&s.stop, true)
			thread.join(th)
			thread.destroy(th)
		}
		old := os.get_env("DIRI_REFLEX_SOCKET", context.temp_allocator)
		os.set_env("DIRI_REFLEX_SOCKET", path)
		defer {
			reflex_sidecar_session_close()
			if len(old) > 0 { os.set_env("DIRI_REFLEX_SOCKET", old) } else { os.unset_env("DIRI_REFLEX_SOCKET") }
		}
		opens :: proc(s: ^Refusing_Sidecar) -> int { return sync.atomic_load(&s.opens) }
		WID :: u32(990_001)

		for _ in 0 ..< 3 {
			_, _, supported := reflex_sidecar_wait_stable(WID, 1)
			testing.expect(t, !supported, "a refused window falls back")
		}
		testing.expect_value(t, opens(s), 1)

		_, _, _ = reflex_sidecar_wait_stable(WID + 1, 1)
		testing.expect_value(t, opens(s), 2)

		sync.atomic_store(&s.accept, true)
		testing.expect(t, reflex_sidecar_session_open(WID, 1), "asking for a picture or control tries again")
		testing.expect_value(t, opens(s), 3)
		_, _, now := reflex_sidecar_wait_stable(WID, 1)
		testing.expect(t, now, "and waits use it from then on")

		// After the pause a wait asks again.
		_, _, early := reflex_sidecar_wait_stable(WID + 1, 1)
		testing.expect(t, !early)
		keep := g_reflex_open_retry_after
		g_reflex_open_retry_after = time.Millisecond
		defer g_reflex_open_retry_after = keep
		time.sleep(5 * time.Millisecond)
		_, _, later := reflex_sidecar_wait_stable(WID + 1, 1)
		testing.expect(t, later)
	}
}
