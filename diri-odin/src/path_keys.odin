package diri

// Which folders, files and gaps are open or folded, across every repository the app has shown. The
// same path exists in many of them (README.md), so a key always says which repository it is in.
// Hashes only: a lookup per row must not build or keep strings.

Path_Key :: struct {
	root: u64, // path_root(repository folder)
	path: u64,
	k:    i32, // which gap of the file (diff_view.odin); 0 otherwise
}

PATH_KEYS_MAX :: 1024

path_root :: proc(dir: string) -> u64 {return text_hash(dir)}

path_key :: proc(root: u64, path: string, k: i32 = 0) -> Path_Key {
	return {root, text_hash(path), k}
}

// Sets a value, making room first: other repositories' entries go, then any one.
path_keys_set :: proc(m: ^map[Path_Key]$V, key: Path_Key, v: V) {
	if key not_in m && len(m) >= PATH_KEYS_MAX {
		old := make([dynamic]Path_Key, 0, len(m), context.temp_allocator)
		for k in m do if k.root != key.root do append(&old, k)
		if len(old) == 0 do for k in m {
			append(&old, k)
			break
		}
		for k in old do delete_key(m, k)
	}
	m[key] = v
}

// In the set or not: what is off takes no room.
path_keys_toggle :: proc(m: ^map[Path_Key]bool, key: Path_Key) {
	if m[key] do delete_key(m, key)
	else do path_keys_set(m, key, true)
}
