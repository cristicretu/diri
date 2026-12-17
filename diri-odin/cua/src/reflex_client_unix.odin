#+build !windows
package cua

import "core:os"
import "core:strings"
import "core:sys/posix"

@(private = "package")
reflex_sidecar_spawn_daemon :: proc(binary_path, sock_path: string) -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		if len(binary_path) == 0 || len(sock_path) == 0 do return false
		_, err := os.process_start(os.Process_Desc{
			command = {
				binary_path,
				"daemon",
				"--socket",
				sock_path,
				"--idle-unload-sec",
				REFLEX_IDLE_UNLOAD_S,
			},
		})
		return err == nil
	}
}

@(private = "package")
reflex_sidecar_exchange_line :: proc(
	sock_path: string,
	req: string,
	allocator := context.allocator,
) -> (string, bool) {
	fd, _ := ext_dial(sock_path)
	if !ext_fd_valid(fd) do return "", false
	defer ext_fd_close(fd)

	if !ext_write_all(fd, transmute([]u8)req) do return "", false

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
