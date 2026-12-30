package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The list behind the phone's "@": what is in it, its order, and what never is. Agents, routes and the
// message that tags one are in scripts/phone_e2e.py (t_mentions).

@(private = "file")
pmt_get :: proc(path: string) -> (body: string, status: int) {
	r: Phone_Request
	_, _ = phone_parse_head(fmt.tprintf("GET %s HTTP/1.1\r\nHost: 127.0.0.1:7380\r\n\r\n", path), &r)
	c: Phone_Conn
	res: Phone_Response
	phone_route(&c, &r, &res)
	body = strings.clone(string(res.body[:]), context.temp_allocator)
	delete(res.body)
	return body, res.status
}

// Asks until the list is whole, as the phone does.
@(private = "file")
pmt_list :: proc(root, q: string) -> string {
	body: string
	for _ in 0 ..< 200 {
		body, _ = pmt_get(fmt.tprintf("/api/mentions?cwd=%s&q=%s", root, q))
		if strings.has_suffix(body, `"indexing":false}`) do break
		time.sleep(20 * time.Millisecond)
	}
	return body
}

@(private = "file")
pmt_write :: proc(root, rel: string, body := "x\n") {
	path := fmt.tprintf("%s/%s", root, rel)
	_ = os.make_directory_all(path[:strings.last_index_byte(path, '/')])
	_ = os.write_entire_file(path, transmute([]u8)body)
}

@(test)
test_phone_mentions_files_and_folders :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	base := fmt.tprintf("%s/diri-pm-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)
	defer phone_mentions_reset()
	root := fmt.tprintf("%s/repo", base)
	pmt_write(root, "src/client.ts")
	pmt_write(root, "src/net/retry.ts")
	pmt_write(root, "README.md")
	pmt_write(root, ".gitignore", "build/\n*.secret\n")
	pmt_write(root, "build/client.ts")
	pmt_write(root, "a.secret")
	pmt_write(base, "client-outside.ts")
	_, ok := cp_git(root, {"init", "-q"})
	testing.expect(t, ok, "git init")
	_, _ = cp_git(root, {"add", "."})
	pmt_write(root, "src/client_new.ts") // not in git yet

	testing.expect_value(t, pmt_list(root, "client"), `{"items":[{"kind":"file","path":"src/client.ts"},{"kind":"file","path":"src/client_new.ts"}],"indexing":false}`)
	testing.expect_value(t, pmt_list(root, "src/n"), `{"items":[{"kind":"folder","path":"src/net/"},{"kind":"file","path":"src/net/retry.ts"},{"kind":"file","path":"src/client.ts"},{"kind":"file","path":"src/client_new.ts"}],"indexing":false}`)
	testing.expect_value(t, pmt_list(root, "net/"), `{"items":[{"kind":"file","path":"src/net/retry.ts"}],"indexing":false}`)
	testing.expect_value(t, pmt_list(root, ""), `{"items":[{"kind":"folder","path":"src/"},{"kind":"file","path":".gitignore"},{"kind":"file","path":"README.md"}],"indexing":false}`)
	testing.expect_value(t, pmt_list(root, "secret"), `{"items":[],"indexing":false}`)
	testing.expect_value(t, pmt_list(root, "outside"), `{"items":[],"indexing":false}`)
	testing.expect_value(t, pmt_list(root, "../client"), `{"items":[],"indexing":false}`)

	// A folder of the project is a project of its own: nothing above it.
	testing.expect_value(t, pmt_list(fmt.tprintf("%s/src", root), "md"), `{"items":[],"indexing":false}`)
	testing.expect_value(t, pmt_list(fmt.tprintf("%s/src", root), "retry"), `{"items":[{"kind":"file","path":"net/retry.ts"}],"indexing":false}`)

	// No folder, the whole disk, a path that climbs, a question with a space or without end.
	testing.expect_value(t, pmt_list("", "a"), `{"items":[],"indexing":false}`)
	testing.expect_value(t, pmt_list("/", "etc"), `{"items":[],"indexing":false}`)
	for bad in ([?]string{
		fmt.tprintf("/api/mentions?cwd=%s/..&q=a", root),
		fmt.tprintf("/api/mentions?cwd=%s&q=a%%20b", root),
		fmt.tprintf("/api/mentions?cwd=%s&q=%s", root, strings.repeat("a", 128, context.temp_allocator)),
	}) {
		_, st := pmt_get(bad)
		testing.expect_value(t, st, 400)
	}
}

@(test)
test_phone_mention_targets :: proc(t: ^testing.T) {
	ids :: proc(s: string) -> int { return len(phone_mention_targets(s)) }
	testing.expect_value(t, ids("look at @claude's plan"), 1)
	testing.expect_value(t, ids("@claude and @codex, and @claude again"), 2)
	testing.expect_value(t, ids("@codex/readme.md"), 0)
	testing.expect_value(t, ids("@src/client.ts mail me@claude.ai `@codex`"), 0)
	testing.expect_value(t, ids("nothing"), 0)
}
