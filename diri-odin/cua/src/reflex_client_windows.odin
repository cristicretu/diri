#+build windows
package cua

@(private = "package")
reflex_sidecar_spawn_daemon :: proc(binary_path, sock_path: string) -> bool {
	return false
}

@(private = "package")
reflex_sidecar_exchange_line :: proc(
	sock_path: string,
	req: string,
	allocator := context.allocator,
) -> (string, bool) {
	return "", false
}
