package diri

import "core:fmt"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// The projects' tiles on the phone: the glyph and colour picked for a project (project_style.odin)
// by name, else its own icon (project_icons.odin) as a PNG, from the same cache the sidebar fills.

phone_styles_read :: proc(dir: string, al: mem.Allocator) -> map[string]string {
	out := make(map[string]string, 16, al)
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/project-style.json", dir), context.temp_allocator)
	if err != nil do return out
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return out
	root, _ := v.(json.Object)
	projects, _ := root["projects"].(json.Object)
	for path, ev in projects {
		o := ev.(json.Object) or_continue
		icon, color := json_obj_str(o, "icon", ""), json_obj_str(o, "color", "")
		if project_style_glyph_id(icon) == 0 do icon = ""
		if project_style_color_id(color) == 0 do color = ""
		if len(icon) == 0 && len(color) == 0 do continue
		out[strings.clone(strings.trim_right(path, "/"), al)] = fmt.aprintf(`{{"icon":"%s","color":"%s"}}`, icon, color, allocator = al)
	}
	return out
}

// `,"style":{…}` when one was picked, else `,"icon":"<changes with the picture>"`; "0" when nobody
// looked for the project's icon lately (asking for it does), nothing when it had none at the last look.
// A "none" goes stale like a found icon does (PROJECT_ICON_STALE_SEC): a repo that gains an icon
// shows it on the phone without the Mac drawing the project first.
phone_project_tile :: proc(sb: ^strings.Builder, f: ^Phone_Files, root: string, cache_dir := "", now_unix: i64 = 0) {
	dir := strings.trim_right(root, "/")
	if len(dir) == 0 do return
	if f != nil do if style, ok := f.styles[dir]; ok {
		fmt.sbprintf(sb, `,"style":%s`, style)
		return
	}
	png := project_icon_png_path(len(cache_dir) > 0 ? cache_dir : project_icon_cache_dir(), dir)
	if fi, err := os.stat(png, context.temp_allocator); err == nil {
		fmt.sbprintf(sb, `,"icon":"%x"`, time.to_unix_nanoseconds(fi.modification_time))
		return
	}
	now := now_unix != 0 ? now_unix : time.to_unix_seconds(time.now())
	mi, merr := os.stat(strings.concatenate({png, ".meta"}, context.temp_allocator), context.temp_allocator)
	if merr != nil || now - time.to_unix_seconds(mi.modification_time) >= PROJECT_ICON_STALE_SEC {
		strings.write_string(sb, `,"icon":"0"`)
	}
}

@(private = "file")
Icon_Root :: struct {
	id, root: string,
}

@(private = "file")
g_icon_mu: sync.Mutex // one look through a project at a time

// GET /api/project/icon?id=<project id>: only for projects the Mac lists, never a path of the phone's choosing.
phone_project_icon :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	id, _ := phone_query(r, "id")
	q := Icon_Root{id = id}
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Icon_Root) {
		for &g in d.state.groups do if phone_group_id(&g) == q.id {
			q.root = strings.clone(strings.trim_right(g.path, "/"))
			return
		}
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	defer delete(q.root)
	if len(q.root) == 0 && strings.has_prefix(id, "/") && phone_row_root_known(id) do q.root = strings.clone(id)
	if len(q.root) == 0 {
		phone_error(res, 404, "no such project")
		return
	}
	dir := project_icon_cache_dir()
	sync.mutex_lock(&g_icon_mu)
	found := project_icon_resolve(q.root, dir, time.to_unix_seconds(time.now()))
	sync.mutex_unlock(&g_icon_mu)
	if !found.ok {
		phone_error(res, 404, "the project has no icon")
		return
	}
	phone_send_image(res, project_icon_png_path(dir, q.root))
}
