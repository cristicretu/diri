package diri

// ═════════════════════════════════════════════════════════════════════════════
// BUILT-IN FIRST-PARTY PLUGINS (Materialized through the exact same SHA-256
// lockfile + permission sandbox as third-party plugins — zero special backdoors!)
// ═════════════════════════════════════════════════════════════════════════════

import "core:os"
import "core:path/filepath"

@(private = "file")
BUILTIN_AGENDA_MANIFEST :: #load("../plugins/agenda/manifest.json", string)
@(private = "file")
BUILTIN_AGENDA_JS :: #load("../plugins/agenda/plugin.js", string)

@(private = "file")
BUILTIN_GITGRAPH_MANIFEST :: #load("../plugins/git-graph/manifest.json", string)
@(private = "file")
BUILTIN_GITGRAPH_JS :: #load("../plugins/git-graph/plugin.js", string)

@(private = "file")
materialize_builtin_plugin :: proc(id, manifest_src, js_src: string, lf: ^Plugin_Lockfile) {
	want_enabled := true
	if idx := plugin_lock_find(lf, id); idx >= 0 {
		e := &lf.entries[idx]
		if e.source != "builtin" do return
		// If bundled first-party plugin bytes haven't changed, keep as-is.
		cur_js, jerr := os.read_entire_file_from_path(pjoin(e.install_dir, "plugin.js"), context.temp_allocator)
		cur_mf, merr := os.read_entire_file_from_path(pjoin(e.install_dir, "manifest.json"), context.temp_allocator)
		if jerr == nil && merr == nil && string(cur_js) == js_src && string(cur_mf) == manifest_src do return
		want_enabled = e.enabled
	}
	dir := pjoin(plugins_root_dir(context.temp_allocator), id)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file_from_bytes(pjoin(dir, "manifest.json"), transmute([]u8)manifest_src)
	_ = os.write_entire_file_from_bytes(pjoin(dir, "plugin.js"), transmute([]u8)js_src)
	res := plugin_install_from_dir(dir, "builtin", "", "", true)
	plugin_install_result_destroy(&res)
	if !want_enabled do _, _ = plugin_set_enabled_in_lock(id, false)
}

// Ensures Diri's two first-party reference plugins (Today's Agenda & Git Graph)
// are installed in ~/.diri-odin/plugins/ and tracked in lock.json on first run.
plugins_ensure_builtins :: proc() {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	materialize_builtin_plugin("agenda", BUILTIN_AGENDA_MANIFEST, BUILTIN_AGENDA_JS, &lf)
	materialize_builtin_plugin("git-graph", BUILTIN_GITGRAPH_MANIFEST, BUILTIN_GITGRAPH_JS, &lf)
}
