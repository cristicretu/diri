#+build windows
package diri

@(private = "package")
reflex_spawn_daemon_detached :: proc(binary_path, socket_path: string) -> bool {
	return false
}

@(private = "package")
reflex_rpc_exchange_unix :: proc(
	path: string,
	req: string,
	allocator := context.allocator,
) -> (string, bool) {
	return "", false
}
