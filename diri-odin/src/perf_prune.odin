package diri

import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:time/datetime"

// ── What the performance logs may keep ───────────────────────────────────────
// A week, and never more than 128 MB: 64 MB of logs from earlier days and today's own limit of 32,
// and 32 MB of snapshots, oldest out first. Runs on the recorder's writer thread, at start and when
// the day changes. Only files with a name the recorder writes go, only from its own folders, and
// neither a folder nor a file that is a link is touched.

PERF_KEEP_DAYS :: 7
PERF_MAX_LOG_BYTES :: 64 * 1024 * 1024
PERF_MAX_SNAP_BYTES :: 32 * 1024 * 1024

Perf_File_Kind :: enum u8 {
	Other,       // not the recorder's: never touched
	Log,         // frames-2026-12-22.jsonl
	Snapshot,    // v2-<16 hex>.json, stand-in text
	Snapshot_V1, // <16 hex>.json, from earlier versions, with the chat's own text in it
	Unfinished,  // a snapshot whose write was cut short: <snapshot>.tmp.<pid>.<n>
}

@(private = "file")
perf_all_of :: proc(s, set: string) -> bool {
	for i in 0 ..< len(s) do if strings.index_byte(set, s[i]) < 0 do return false
	return len(s) > 0
}

perf_file_kind :: proc(name: string) -> (kind: Perf_File_Kind, day: i64) {
	if len(name) == len("frames-2026-12-22.jsonl") && strings.has_prefix(name, "frames-") && strings.has_suffix(name, ".jsonl") {
		d := name[len("frames-"):][:10]
		if d[4] != '-' || d[7] != '-' || !perf_all_of(d[:4], "0123456789") || !perf_all_of(d[5:7], "0123456789") || !perf_all_of(d[8:], "0123456789") do return
		ord, err := datetime.components_to_ordinal(parse_int_or(d[:4], 0), parse_int_or(d[5:7], 0), parse_int_or(d[8:], 0))
		if err != .None do return
		return .Log, i64(ord)
	}
	base := name
	v2 := strings.has_prefix(base, "v2-")
	if v2 do base = base[3:]
	if len(base) < 21 || base[16:21] != ".json" || !perf_all_of(base[:16], "0123456789abcdef") do return
	rest := base[21:]
	if len(rest) == 0 do return v2 ? .Snapshot : .Snapshot_V1, 0
	if strings.has_prefix(rest, ".tmp.") && perf_all_of(rest[5:], "0123456789.") do return v2 ? .Unfinished : .Snapshot_V1, 0
	return
}

@(private = "file")
Perf_File :: struct {
	path: string,
	at:   i64, // the older, the smaller
	size: i64,
}

// Oldest first, until the rest fits. Returns what is left.
@(private = "file")
perf_trim :: proc(files: []Perf_File, limit: i64) -> (left: i64) {
	slice.sort_by(files, proc(a, b: Perf_File) -> bool {return a.at < b.at})
	for f in files do left += f.size
	for f in files {
		if left <= limit do return
		if os.remove(f.path) == nil do left -= f.size
	}
	return
}

// A folder or file the recorder may write: not there yet, or its own and no link. A link leads where
// nothing is ever removed, so what is written there would grow without end.
perf_may_write :: proc(path: string, type: os.File_Type) -> bool {
	fi, err := os.lstat(path, context.temp_allocator)
	return err != nil || fi.type == type
}

@(private = "file")
perf_real_dir :: proc(path: string) -> bool {
	fi, err := os.lstat(path, context.temp_allocator)
	return err == nil && fi.type == .Directory
}

// Returns the bytes of the snapshots that stay.
perf_prune :: proc(dir: string, day: i32, snap_limit: i64 = PERF_MAX_SNAP_BYTES) -> (snap_bytes: i64) {
	today, derr := datetime.components_to_ordinal(day / 10000, (day / 100) % 100, day % 100)
	if derr != .None || !perf_real_dir(dir) do return
	oldest := i64(today) - PERF_KEEP_DAYS + 1

	logs := make([dynamic]Perf_File, context.temp_allocator)
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	for e in entries {
		kind, d := perf_file_kind(e.name)
		if kind != .Log || d == i64(today) do continue // today's is being written, and has its own limit
		path := strings.concatenate({dir, "/", e.name}, context.temp_allocator)
		fi, err := os.lstat(path, context.temp_allocator)
		if err != nil || fi.type != .Regular do continue
		if d < oldest {
			_ = os.remove(path)
			continue
		}
		// A day still to come means the clock was wrong once: first out when room is short.
		append(&logs, Perf_File{path, d > i64(today) ? 0 : d, fi.size})
	}
	_ = perf_trim(logs[:], PERF_MAX_LOG_BYTES)

	snap_dir := strings.concatenate({dir, "/snap"}, context.temp_allocator)
	if !perf_real_dir(snap_dir) do return
	snaps := make([dynamic]Perf_File, context.temp_allocator)
	entries, _ = os.read_all_directory_by_path(snap_dir, context.temp_allocator)
	now := time.now()
	for e in entries {
		kind, _ := perf_file_kind(e.name)
		if kind == .Other || kind == .Log do continue
		path := strings.concatenate({snap_dir, "/", e.name}, context.temp_allocator)
		fi, err := os.lstat(path, context.temp_allocator)
		if err != nil || fi.type != .Regular do continue
		age := time.diff(fi.modification_time, now)
		if kind == .Snapshot_V1 || age > PERF_KEEP_DAYS * 24 * time.Hour || (kind == .Unfinished && age > time.Hour) {
			_ = os.remove(path)
			continue
		}
		append(&snaps, Perf_File{path, age < 0 ? 0 : fi.modification_time._nsec, fi.size})
	}
	return perf_trim(snaps[:], snap_limit)
}
