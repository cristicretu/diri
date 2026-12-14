#+build darwin, linux
package diri

import "core:c"
import "core:os"
import "core:strings"
import "../sysport/posix"

@(private = "package")
reflex_spawn_daemon_detached :: proc(binary_path, socket_path: string) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if len(binary_path) == 0 || len(socket_path) == 0 do return false
		_, err := os.process_start(os.Process_Desc{
			command = {
				binary_path,
				"daemon",
				"--socket",
				socket_path,
				"--idle-unload-sec",
				REFLEX_IDLE_UNLOAD_S,
			},
		})
		return err == nil
	}
}

@(private = "package")
reflex_rpc_exchange_unix :: proc(
	path: string,
	req: string,
	allocator := context.allocator,
) -> (string, bool) {
	addr: posix.sockaddr_un
	if len(path) == 0 || len(path) >= len(addr.sun_path) do return "", false

	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return "", false
	defer posix.close(fd)

	addr.sun_family = .UNIX
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	when ODIN_OS == .Darwin {
		posix.sockaddr_un_set_len(&addr)
	}

	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {
		return "", false
	}

	req_bytes := transmute([]u8)req
	sent := 0
	for sent < len(req_bytes) {
		rem := len(req_bytes) - sent
		n := posix.write(fd, raw_data(req_bytes[sent:]), uint(rem))
		if n <= 0 do return "", false
		sent += int(n)
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	tmp: [4096]u8
	for {
		n := posix.read(fd, raw_data(tmp[:]), uint(len(tmp)))
		if n <= 0 do break
		chunk := string(tmp[:n])
		if nl := strings.index_byte(chunk, '\n'); nl >= 0 {
			strings.write_string(&sb, chunk[:nl])
			break
		}
		strings.write_string(&sb, chunk)
		if strings.builder_len(sb) > 4 * 1024 * 1024 do break
	}
	if strings.builder_len(sb) == 0 {
		strings.builder_destroy(&sb)
		return "", false
	}
	return strings.to_string(sb), true
}
