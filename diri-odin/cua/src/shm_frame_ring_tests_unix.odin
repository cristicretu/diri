#+build !windows
package cua

import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_shm_ctrl_scm_rights_handoff_and_live_stream_fallback :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	defer cua_live_shm_shutdown()

	// 1. Producer listener + SCM_RIGHTS fd handoff + 64-byte control-lane descriptors.
	sock_path := fmt.tprintf("%s/dcua-shm-test-%d.sock", cua_tmp_dir(), os.get_pid())
	defer cua_unlink_file(sock_path)

	prod_ring, pok := shm_ring_create(32 * 1024)
	testing.expect(t, pok, "producer shm ring must initialize")
	defer shm_ring_destroy(&prod_ring)

	lfd, lok := shm_ctrl_listen(sock_path)
	testing.expect(t, lok, "unix control socket listen must succeed")
	defer shm_ctrl_close_fd(lfd)

	Peer_State :: struct {
		sock_path:   string,
		connected:   bool,
		frames_read: int,
		bytes_match: bool,
	}
	pstate := Peer_State{sock_path = sock_path, bytes_match = true}

	consumer := thread.create_and_start_with_poly_data(&pstate, proc(ps: ^Peer_State) {
		cfd, cr, cok := shm_ctrl_connect_peer(ps.sock_path, 2000)
		if !cok do return
		defer shm_ctrl_close_fd(cfd)
		defer shm_ring_destroy(&cr)
		sync.atomic_store(&ps.connected, true)

		buf := make([]u8, 32 * 1024)
		defer delete(buf)

		// Read all 8 in-flight frames (within ring capacity) bit-for-bit.
		for expected := u64(1); expected <= SHM_RING_SLOTS; expected += 1 {
			desc, dok := shm_ctrl_recv_desc(cfd, 2000)
			if !dok {
				ps.bytes_match = false
				return
			}
			meta, st := shm_ring_read_desc(&cr, &desc, buf, verify_checksum = true)
			if st != .Ok || meta.frame_seq != expected || meta.payload_len != 4096 {
				ps.bytes_match = false
				return
			}
			want := u8((expected * 13) & 0xFF)
			if buf[0] != want || buf[4095] != (want ~ 0x3C) {
				ps.bytes_match = false
				return
			}
			ps.frames_read += 1
		}
	})

	peer_fd: i32 = -1
	for _ in 0 ..< 200 {
		fd, aok := shm_ctrl_accept_peer(lfd, &prod_ring)
		if aok {
			peer_fd = fd
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, peer_fd >= 0, "server must accept shm peer and transfer unlinked fd via SCM_RIGHTS")
	defer shm_ctrl_close_fd(peer_fd)

	frame := make([]u8, 4096)
	defer delete(frame)
	for i := 1; i <= SHM_RING_SLOTS; i += 1 {
		tag := u8((i * 13) & 0xFF)
		frame[0] = tag
		frame[4095] = tag ~ 0x3C
		desc, pub_ok := shm_ring_publish(&prod_ring, frame, .Jpeg, 960, 600, 0, u32(i))
		testing.expect(t, pub_ok)
		sent, broken := shm_ctrl_try_send_desc(peer_fd, &desc)
		testing.expect(t, sent && !broken, "64-byte descriptor send must succeed non-blockingly")
	}

	thread.join(consumer)
	thread.destroy(consumer)
	testing.expect(t, sync.atomic_load(&pstate.connected), "consumer must connect and map shm ring")
	testing.expect_value(t, pstate.frames_read, SHM_RING_SLOTS)
	testing.expect(t, pstate.bytes_match, "all 8 ring frames must transfer bit-for-bit over unlinked shm")

	// 2. Test live_stream shm negotiation + clean fallback when peer disconnects.
	live_sock := fmt.tprintf("%s/dcua-live-shm-test-%d.sock", cua_tmp_dir(), os.get_pid())
	defer cua_unlink_file(live_sock)

	// Unnegotiated live_stream publish must return ok=false so caller uses legacy wire fallback.
	_, unneg_ok := cua_live_shm_publish(frame, .Jpeg, 960, 600, 1)
	testing.expect(t, !unneg_ok, "unnegotiated live_stream must cleanly signal fallback")

	// Spin up a peer listener that receives the SCM_RIGHTS fd from cua_live_shm_negotiate + 1 descriptor.
	llfd, llok := shm_ctrl_listen(live_sock)
	testing.expect(t, llok)
	defer shm_ctrl_close_fd(llfd)

	Live_Peer :: struct {
		listen_fd: i32,
		got_frame: bool,
		got_len:   u32,
	}
	lp := Live_Peer{listen_fd = llfd}
	live_srv := thread.create_and_start_with_poly_data(&lp, proc(s: ^Live_Peer) {
		for _ in 0 ..< 200 {
			pfd, aok := ext_accept_fd_nonblock(s.listen_fd)
			if !aok {
				time.sleep(2 * time.Millisecond)
				continue
			}
			defer shm_ctrl_close_fd(pfd)
			rfd, rok := shm_ctrl_recv_fd(pfd, 2000)
			if !rok do return
			ring, mok := shm_ring_attach_fd(rfd, take_ownership = true)
			if !mok do return
			defer shm_ring_destroy(&ring)
			desc, dok := shm_ctrl_recv_desc(pfd, 2000)
			if !dok do return
			rb := make([]u8, 16 * 1024)
			defer delete(rb)
			meta, st := shm_ring_read_desc(&ring, &desc, rb)
			if st == .Ok {
				s.got_len = meta.payload_len
				s.got_frame = true
			}
			return
		}
	})

	neg_ok := cua_live_shm_negotiate(live_sock, 16 * 1024)
	testing.expect(t, neg_ok, "cua_live_shm_negotiate must succeed against shm peer")
	d_live, pub_live := cua_live_shm_publish(frame, .Jpeg, 960, 600, 7)
	testing.expect(t, pub_live && d_live.step == 7, "cua_live_shm_publish must publish frame")

	thread.join(live_srv)
	thread.destroy(live_srv)
	testing.expect(t, lp.got_frame, "live_stream shm peer must receive zero-copy frame")
	testing.expect_value(t, lp.got_len, u32(len(frame)))
}

@(private = "file")
ext_accept_fd_nonblock :: proc(listen_fd: i32) -> (peer_fd: i32, ok: bool) {
	cfd := posix.accept(posix.FD(listen_fd), nil, nil)
	if cfd < 0 do return -1, false
	return i32(cfd), true
}
