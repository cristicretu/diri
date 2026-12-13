package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
pit_dir :: proc(name: string) -> string {
	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-picons-%s-%d-%d", base, name, os.get_pid(), time.tick_now()._nsec)
	_ = os.make_directory_all(dir)
	return dir
}

// A real w x h 24-bit BMP; ImageIO sniffs content, so it reads the same under a .png/.ico name.
@(private = "file")
pit_bmp :: proc(w, h: int) -> []u8 {
	row := (w * 3 + 3) &~ 3
	size := 54 + row * h
	b := make([]u8, size, context.temp_allocator)
	put32 :: proc(b: []u8, at: int, v: int) {
		b[at] = u8(v);b[at + 1] = u8(v >> 8);b[at + 2] = u8(v >> 16);b[at + 3] = u8(v >> 24)
	}
	b[0], b[1] = 'B', 'M'
	put32(b, 2, size)
	put32(b, 10, 54)
	put32(b, 14, 40)
	put32(b, 18, w)
	put32(b, 22, h)
	b[26] = 1
	b[28] = 24
	put32(b, 34, row * h)
	for i in 54 ..< size do b[i] = 0x80
	return b
}

@(private = "file")
pit_put :: proc(root, rel: string, data: []u8) {
	p := fmt.tprintf("%s/%s", root, rel)
	if i := strings.last_index_byte(p, '/'); i > 0 do _ = os.make_directory_all(p[:i])
	_ = os.write_entire_file(p, data)
}

@(private = "file")
pit_img :: proc(root, rel: string, w, h: int) {pit_put(root, rel, pit_bmp(w, h))}

@(private = "file")
pit_txt :: proc(root, rel, text: string) {pit_put(root, rel, transmute([]u8)text)}

@(private = "file")
pit_svg :: proc(root, rel: string, w: int) {
	pit_txt(root, rel, fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 32 32"><path d="M0 0h32v32H0z" fill="#f60"/></svg>`, w, w))
}

@(private = "file")
pit_best :: proc(root: string) -> string {
	c := project_icon_candidates(root)
	return len(c) > 0 ? (c[0].data != nil ? "data:" : c[0].rel) : ""
}

@(test)
test_project_icon_nextjs :: proc(t: ^testing.T) {
	r := pit_dir("next")
	defer os.remove_all(r)
	pit_img(r, "app/icon.png", 512, 512)
	pit_img(r, "public/favicon.ico", 32, 32)
	pit_img(r, "public/hero-banner-logo.png", 1200, 300)
	pit_txt(r, "package.json", `{"name":"web","dependencies":{"next":"15"}}`)
	testing.expect_value(t, pit_best(r), "app/icon.png")
}

@(test)
test_project_icon_vite_link :: proc(t: ^testing.T) {
	r := pit_dir("vite")
	defer os.remove_all(r)
	pit_txt(r, "index.html", `<!doctype html><html><head><link rel="icon" type="image/svg+xml" href="/brand.svg" /></head></html>`)
	pit_svg(r, "public/brand.svg", 64)
	pit_svg(r, "src/assets/react.svg", 64)
	pit_img(r, "src/assets/logo-wide.png", 800, 200)
	testing.expect_value(t, pit_best(r), "public/brand.svg")
}

@(test)
test_project_icon_plain_favicon :: proc(t: ^testing.T) {
	r := pit_dir("plain")
	defer os.remove_all(r)
	pit_img(r, "public/favicon.ico", 48, 48)
	pit_txt(r, "README.md", "hi")
	testing.expect_value(t, pit_best(r), "public/favicon.ico")
}

@(test)
test_project_icon_xcode_appiconset :: proc(t: ^testing.T) {
	r := pit_dir("xcode")
	defer os.remove_all(r)
	pit_img(r, "App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png", 1024, 1024)
	pit_img(r, "App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024-dark.png", 1024, 1024)
	pit_txt(r, "App/Assets.xcassets/AppIcon.appiconset/Contents.json", `{"images":[]}`)
	pit_img(r, "App/Assets.xcassets/LaunchLogo.imageset/launch-logo.png", 300, 120)
	testing.expect_value(t, pit_best(r), "App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png")
}

@(test)
test_project_icon_tauri :: proc(t: ^testing.T) {
	r := pit_dir("tauri")
	defer os.remove_all(r)
	for n in ([]string{"32x32.png", "128x128.png", "128x128@2x.png", "Square30x30Logo.png", "StoreLogo.png"}) {
		pit_img(r, fmt.tprintf("src-tauri/icons/%s", n), 128, 128)
	}
	pit_img(r, "src-tauri/icons/icon.png", 512, 512)
	pit_txt(r, "src-tauri/tauri.conf.json", `{"bundle":{"icon":["icons/32x32.png","icons/icon.png"]}}`)
	pit_svg(r, "src/assets/tauri.svg", 64)
	testing.expect_value(t, pit_best(r), "src-tauri/icons/icon.png")
}

@(test)
test_project_icon_icon_set_decoy :: proc(t: ^testing.T) {
	r := pit_dir("decoy")
	defer os.remove_all(r)
	pit_svg(r, "public/favicon.svg", 32)
	for i in 0 ..< 30 do pit_svg(r, fmt.tprintf("public/icons/brand-%d-icon.svg", i), 24)
	pit_svg(r, "public/icons/github-logo.svg", 24)
	pit_svg(r, "public/icons/logo.svg", 64)
	pit_img(r, "tests/fixtures/favicon.png", 256, 256)
	pit_img(r, "node_modules/pkg/favicon.png", 256, 256)
	testing.expect_value(t, pit_best(r), "public/favicon.svg")
}

@(test)
test_project_icon_monorepo :: proc(t: ^testing.T) {
	r := pit_dir("mono")
	defer os.remove_all(r)
	pit_svg(r, "apps/docs/public/favicon.svg", 64)
	pit_svg(r, "apps/admin/public/favicon.svg", 64)
	pit_svg(r, "apps/web/public/favicon.svg", 64)
	pit_svg(r, "apps/web/public/images/favicon.svg", 64)
	pit_svg(r, "packages/ui/src/icon.svg", 64)
	for n in ([]string{"amazon", "meta", "intel"}) do pit_svg(r, fmt.tprintf("apps/web/public/images/landing/logos/%s-logo.svg", n), 64)
	testing.expect_value(t, pit_best(r), "apps/web/public/favicon.svg")
}

@(test)
test_project_icon_none_found_and_cached :: proc(t: ^testing.T) {
	r := pit_dir("none")
	cache := pit_dir("none-cache")
	defer os.remove_all(r)
	defer os.remove_all(cache)
	pit_txt(r, "README.md", "hi")
	pit_txt(r, "src/main.ts", "export {}")
	pit_img(r, "docs/screenshot.png", 1600, 900)
	testing.expect_value(t, len(project_icon_candidates(r)), 0)
	now := diri_now_unix()
	a := project_icon_resolve(r, cache, now)
	testing.expect(t, !a.ok && !a.from_cache, "first resolve walks")
	b := project_icon_resolve(r, cache, now + 60)
	testing.expect(t, !b.ok && b.from_cache, "negative result cached")
	c := project_icon_resolve(r, cache, now + PROJECT_ICON_STALE_SEC + 1)
	testing.expect(t, !c.from_cache, "stale negative re-resolves")
}

@(test)
test_project_icon_resolve_writes_png_and_reuses :: proc(t: ^testing.T) {
	r := pit_dir("resolve")
	cache := pit_dir("resolve-cache")
	defer os.remove_all(r)
	defer os.remove_all(cache)
	pit_img(r, "public/favicon.png", 128, 128)
	now := diri_now_unix()
	a := project_icon_resolve(r, cache, now)
	testing.expect(t, a.ok && !a.from_cache, "decoded")
	testing.expect_value(t, a.src, "public/favicon.png")
	png := project_icon_png_path(cache, r)
	w, h: i32
	testing.expect_value(t, diri_os_image_file_size(strings.clone_to_cstring(png, context.temp_allocator), &w, &h), 1)
	testing.expect_value(t, w, 64)
	testing.expect_value(t, h, 64)
	b := project_icon_resolve(r, cache, now + 10)
	testing.expect(t, b.ok && b.from_cache, "reused")
	// Source changed: re-decoded.
	time.sleep(1100 * time.Millisecond)
	pit_img(r, "public/favicon.png", 256, 256)
	c := project_icon_resolve(r, cache, now + 20)
	testing.expect(t, c.ok && !c.from_cache, "mtime change re-resolves")
}

@(test)
test_project_icon_data_uri_link :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return // .svg isn't drawn there yet
	r := pit_dir("datauri")
	cache := pit_dir("datauri-cache")
	defer os.remove_all(r)
	defer os.remove_all(cache)
	pit_txt(r, "index.html", `<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 16 16%22%3E%3Crect width=%2216%22 height=%2216%22 rx=%223%22 fill=%22%23f60%22/%3E%3C/svg%3E">`)
	testing.expect_value(t, pit_best(r), "data:")
	a := project_icon_resolve(r, cache, diri_now_unix())
	testing.expect(t, a.ok, "inline svg decoded")
	testing.expect_value(t, a.src, "index.html")
}

@(test)
test_project_icon_git_respects_gitignore :: proc(t: ^testing.T) {
	git := workspace_find_bin("git")
	if len(git) == 0 do return
	r := pit_dir("git")
	defer os.remove_all(r)
	pit_svg(r, "public/favicon.svg", 64)
	pit_img(r, "generated/favicon.png", 512, 512)
	pit_txt(r, ".gitignore", "generated/\n")
	_, _, _, _ = proc_exec(os.Process_Desc{working_dir = r, command = {git, "init", "-q"}}, context.temp_allocator)
	_, _, _, _ = proc_exec(os.Process_Desc{working_dir = r, command = {git, "add", "-A"}}, context.temp_allocator)
	files := project_icon_list_files(r)
	has_gen := false
	for f in files do if strings.has_prefix(f, "generated/") do has_gen = true
	testing.expect(t, !has_gen, "ignored files skipped")
	testing.expect(t, len(files) > 0, "tracked files listed")
	testing.expect_value(t, pit_best(r), "public/favicon.svg")
}

@(test)
test_project_icon_extract_refs :: proc(t: ^testing.T) {
	refs := make([dynamic]string, 0, 4, context.temp_allocator)
	project_icon_extract_refs(`<link href="/x.png?v=2" rel="icon">`, &refs)
	project_icon_extract_refs(`<img src="/hero.png" alt='it''s'>`, &refs)
	project_icon_extract_refs(`{"name":"app","build":{"mac":{"icon":"build/icon.icns"}}}`, &refs)
	project_icon_extract_refs(`export const metadata = { icons: { icon: '/brand/mark.svg' } }`, &refs)
	testing.expect_value(t, len(refs), 3)
	if len(refs) == 3 {
		testing.expect_value(t, refs[0], "/x.png?v=2")
		testing.expect_value(t, refs[1], "build/icon.icns")
		testing.expect_value(t, refs[2], "/brand/mark.svg")
	}
}

// An .ico whose picture is a 32-bit bitmap over a mask, as favicons are.
@(test)
test_project_icon_ico :: proc(t: ^testing.T) {
	r := pit_dir("ico")
	cache := pit_dir("ico-cache")
	defer os.remove_all(r)
	defer os.remove_all(cache)
	W :: 16
	SIZE :: 40 + W * W * 4 + W * 4
	b: [22 + SIZE]u8
	b[2], b[4] = 1, 1
	b[6], b[7], b[10], b[12] = W, W, 1, 32
	b[14], b[15] = u8(SIZE & 0xff), u8(SIZE >> 8)
	b[18] = 22
	d := b[22:]
	d[0], d[4], d[8], d[12], d[14] = 40, W, W * 2, 1, 32
	for i in 0 ..< W * W {
		p := d[40 + i * 4:]
		p[0], p[1], p[2], p[3] = 0x10, 0x20, 0xf0, 0xff // a solid red
	}
	pit_put(r, "favicon.ico", b[:])
	a := project_icon_resolve(r, cache, diri_now_unix())
	testing.expect(t, a.ok, "decoded")
	w, h: i32
	testing.expect_value(t, diri_os_image_file_size(strings.clone_to_cstring(project_icon_png_path(cache, r), context.temp_allocator), &w, &h), 1)
	testing.expect_value(t, w, 64)
}

@(test)
test_project_icon_svg_stays_headless :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	pid_arg := fmt.tprintf("pid=%d", diri_getpid())
	_, before_out, _, before_err := proc_exec(os.Process_Desc{command = {"/usr/bin/lsappinfo", "find", pid_arg}}, context.temp_allocator)
	if before_err != nil || len(strings.trim_space(string(before_out))) > 0 do return // already registered before this test

	r := pit_dir("svg-headless")
	cache := pit_dir("svg-headless-cache")
	defer os.remove_all(r)
	defer os.remove_all(cache)
	pit_txt(r, "index.html", `<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 width=%2232%22 height=%2232%22%3E%3Crect width=%2232%22 height=%2232%22 fill=%22%23f60%22/%3E%3C/svg%3E">`)
	res := project_icon_resolve(r, cache, diri_now_unix())
	testing.expect(t, res.ok, "svg data uri decoded")

	svg_path := fmt.tprintf("%s/mark.svg", r)
	pit_txt(r, "mark.svg", `<svg xmlns="http://www.w3.org/2000/svg" width="48" height="24"><rect width="48" height="24" fill="#09f"/></svg>`)
	sw, sh: i32
	testing.expect_value(t, diri_os_image_file_size(strings.clone_to_cstring(svg_path, context.temp_allocator), &sw, &sh), 1)
	testing.expect_value(t, sw, 48)
	testing.expect_value(t, sh, 24)

	_, after_out, _, after_err := proc_exec(os.Process_Desc{command = {"/usr/bin/lsappinfo", "find", pid_arg}}, context.temp_allocator)
	testing.expect(t, after_err == nil, "lsappinfo ran")
	testing.expect_value(t, strings.trim_space(string(after_out)), "")
}
