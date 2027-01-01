package diri

// Multi-forge (GitHub, GitLab, Bitbucket) & issue-tracker (Linear, Jira) remote/URL/ID
// recognition, background metadata enrichment, thread-link persistence, and quiet header chips.
//
// Everything gracefully degrades when unauthenticated or offline: clean identifier + URL stays
// usable with zero error noise. Never logs API keys, tokens, or auth headers.

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// ── Forge & Link Types ───────────────────────────────────────────────────────

Forge_Kind :: enum u8 {
	Unknown,
	GitHub,
	GitLab,
	Bitbucket,
}

@(rodata)
FORGE_KIND_WIRE := [Forge_Kind]string{
	.Unknown   = "",
	.GitHub    = "github",
	.GitLab    = "gitlab",
	.Bitbucket = "bitbucket",
}

forge_kind_wire :: proc(k: Forge_Kind) -> string { return FORGE_KIND_WIRE[k] }

forge_kind_parse :: proc(s: string) -> Forge_Kind {
	for w, k in FORGE_KIND_WIRE do if len(w) > 0 && strings.equal_fold(s, w) do return k
	return .Unknown
}

forge_kind_label :: proc(k: Forge_Kind) -> string {
	switch k {
	case .GitHub:    return "GitHub"
	case .GitLab:    return "GitLab"
	case .Bitbucket: return "Bitbucket"
	case .Unknown:   return ""
	}
	return ""
}

forge_cr_short_label :: proc(k: Forge_Kind) -> string {
	return k == .GitLab ? "MR" : "PR"
}

Forge_Remote :: struct {
	kind:      Forge_Kind,
	host:      string, // canonical lowercase host (e.g. "gitlab.com", "gitlab.corp.internal")
	repo_path: string, // "owner/repo" or nested "group/sub/repo" (no .git, no leading/trailing /)
	web_url:   string, // "https://<host>/<repo_path>"
}

Forge_Link_Kind :: enum u8 {
	Unknown,
	GitHub_PR,
	GitHub_Issue,
	GitLab_MR,
	GitLab_Issue,
	Bitbucket_PR,
	Linear_Issue,
	Jira_Issue,
}

@(rodata)
FORGE_LINK_KIND_WIRE := [Forge_Link_Kind]string{
	.Unknown      = "",
	.GitHub_PR    = "github_pr",
	.GitHub_Issue = "github_issue",
	.GitLab_MR    = "gitlab_mr",
	.GitLab_Issue = "gitlab_issue",
	.Bitbucket_PR = "bitbucket_pr",
	.Linear_Issue = "linear",
	.Jira_Issue   = "jira",
}

forge_link_kind_wire :: proc(k: Forge_Link_Kind) -> string { return FORGE_LINK_KIND_WIRE[k] }

forge_link_kind_parse :: proc(s: string) -> Forge_Link_Kind {
	for w, k in FORGE_LINK_KIND_WIRE do if len(w) > 0 && strings.equal_fold(s, w) do return k
	return .Unknown
}

forge_link_is_change_request :: proc(k: Forge_Link_Kind) -> bool {
	return k == .GitHub_PR || k == .GitLab_MR || k == .Bitbucket_PR
}

forge_link_source_label :: proc(k: Forge_Link_Kind) -> string {
	switch k {
	case .GitHub_PR:    return "GitHub PR"
	case .GitHub_Issue: return "GitHub issue"
	case .GitLab_MR:    return "GitLab MR"
	case .GitLab_Issue: return "GitLab issue"
	case .Bitbucket_PR: return "Bitbucket PR"
	case .Linear_Issue: return "Linear"
	case .Jira_Issue:   return "Jira"
	case .Unknown:      return "Link"
	}
	return "Link"
}

Forge_Link_Ref :: struct {
	kind:        Forge_Link_Kind,
	host:        string, // "github.com", "gitlab.corp.io", "bitbucket.org", "linear.app", "acme.atlassian.net"
	scope:       string, // "owner/repo", "group/sub/repo", "workspace/repo", "ENG", "PROJ"
	workspace:   string, // Linear workspace slug or Jira site hostname
	key:         string, // "123", "45", "ENG-123", "PROJ-456"
	display_key: string, // "#123", "!123", "ENG-123", "PROJ-456"
	url:         string, // canonical https URL (may be empty for bare Linear ID without workspace)
	number:      int,    // numeric PR/MR/issue id, 0 for Linear/Jira
}

// ── Host classification helpers ──────────────────────────────────────────────

@(private = "file")
forge_host_has_label :: proc(host_low, label: string) -> bool {
	rest := host_low
	for part in strings.split_iterator(&rest, ".") {
		if part == label do return true
	}
	return false
}

forge_canonical_host :: proc(host_low: string) -> string {
	switch host_low {
	case "altssh.gitlab.com":
		return "gitlab.com"
	case "ssh.bitbucket.org", "altssh.bitbucket.org":
		return "bitbucket.org"
	}
	return host_low
}

forge_classify_host :: proc(host_in: string) -> Forge_Kind {
	h := forge_canonical_host(strings.to_lower(host_in, context.temp_allocator))
	if h == "github.com" || strings.has_suffix(h, ".github.com") || strings.has_prefix(h, "github.") || forge_host_has_label(h, "github") {
		return .GitHub
	}
	if h == "gitlab.com" || strings.has_suffix(h, ".gitlab.com") || strings.has_prefix(h, "gitlab.") || forge_host_has_label(h, "gitlab") {
		return .GitLab
	}
	if h == "bitbucket.org" || strings.has_suffix(h, ".bitbucket.org") || strings.has_prefix(h, "bitbucket.") || forge_host_has_label(h, "bitbucket") {
		return .Bitbucket
	}
	return .Unknown
}

@(private = "file")
forge_is_jira_host :: proc(host_low: string) -> bool {
	return len(host_low) > len(".atlassian.net") && strings.has_suffix(host_low, ".atlassian.net")
}

@(private = "file")
forge_count_segments :: proc(path: string) -> int {
	if len(path) == 0 do return 0
	n := 0
	rest := path
	for seg in strings.split_iterator(&rest, "/") {
		if len(seg) == 0 do return -1
		n += 1
	}
	return n
}

// ── Remote URL parsing (SSH SCP, ssh://, https://, http://, git://) ──────────

forge_parse_remote :: proc(raw_in: string, allocator := context.temp_allocator) -> (out: Forge_Remote, ok: bool) {
	s := strings.trim_space(raw_in)
	if len(s) == 0 do return {}, false

	scheme := ""
	rest := s
	is_scp := false
	if idx := strings.index(s, "://"); idx > 0 {
		scheme = strings.to_lower(s[:idx], context.temp_allocator)
		switch scheme {
		case "https", "http", "ssh", "git":
		case:
			return {}, false
		}
		rest = s[idx + 3:]
	} else {
		// SCP-style: [user@]host:path/to/repo[.git]
		// Reject local/Windows paths ("/foo", "C:\foo", "C:/foo").
		if s[0] == '/' || (len(s) >= 2 && s[1] == ':') do return {}, false
		colon := strings.index_byte(s, ':')
		if colon <= 0 do return {}, false
		is_scp = true
	}

	host_port := ""
	path := ""
	if is_scp {
		colon := strings.index_byte(s, ':')
		hp := s[:colon]
		if at := strings.last_index_byte(hp, '@'); at >= 0 do hp = hp[at + 1:]
		host_port = hp
		path = s[colon + 1:]
	} else {
		sl := strings.index_byte(rest, '/')
		if sl <= 0 do return {}, false
		authority := rest[:sl]
		if at := strings.last_index_byte(authority, '@'); at >= 0 do authority = authority[at + 1:]
		host_port = authority
		path = rest[sl + 1:]
	}

	// Strip query/fragment if any.
	if q := strings.index_any(path, "?#"); q >= 0 do path = path[:q]
	path = strings.trim(path, "/")
	if strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".git") && len(path) > 4 {
		path = path[:len(path) - 4]
	}
	path = strings.trim(path, "/")
	if len(path) == 0 || len(host_port) == 0 do return {}, false

	// Split optional :port from host (IPv6 bracketed hosts aren't matched by known forges anyway).
	host := host_port
	port := ""
	if colon := strings.last_index_byte(host_port, ':'); colon > 0 && strings.index_byte(host_port, ']') < 0 {
		host = host_port[:colon]
		port = host_port[colon + 1:]
	}
	host_low := forge_canonical_host(strings.to_lower(host, context.temp_allocator))
	if len(host_low) == 0 || strings.contains_any(host_low, " \t/\\") do return {}, false

	kind := forge_classify_host(host_low)
	if kind == .Unknown do return {}, false

	segs := forge_count_segments(path)
	if segs < 2 do return {}, false
	switch kind {
	case .GitHub:
		if segs != 2 do return {}, false
	case .Bitbucket:
		if host_low == "bitbucket.org" && segs != 2 do return {}, false
	case .GitLab:
		// GitLab allows arbitrary nested groups (e.g. group/sub/sub2/repo).
	case .Unknown:
		return {}, false
	}

	web_scheme := scheme == "http" ? "http" : "https"
	keep_port := (scheme == "http" || scheme == "https") && len(port) > 0 && port != "80" && port != "443"
	web_host := keep_port ? fmt.tprintf("%s:%s", host_low, port) : host_low
	web_url := fmt.aprintf("%s://%s/%s", web_scheme, web_host, path, allocator = allocator)
	return Forge_Remote{
		kind      = kind,
		host      = strings.clone(host_low, allocator),
		repo_path = strings.clone(path, allocator),
		web_url   = web_url,
	}, true
}

// ── Compare & Change-Request URL Builders ────────────────────────────────────

@(private = "file")
forge_url_encode :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(s) + 8, allocator)
	mcpx_form_escape(&sb, s)
	return strings.to_string(sb)
}

// Builds a browser URL to open a new PR/MR from `head_branch` against `base_branch`.
forge_compare_url :: proc(r: Forge_Remote, base_branch, head_branch: string, allocator := context.temp_allocator) -> string {
	if r.kind == .Unknown || len(r.web_url) == 0 || len(head_branch) == 0 do return ""
	head := strings.trim_space(head_branch)
	base := strings.trim_space(base_branch)
	if sl := strings.index_byte(base, '/'); sl >= 0 && strings.has_prefix(base, "origin/") {
		base = base[len("origin/"):]
	}
	switch r.kind {
	case .GitHub:
		eh := forge_url_encode(head, context.temp_allocator)
		if len(base) > 0 {
			eb := forge_url_encode(base, context.temp_allocator)
			return fmt.aprintf("%s/compare/%s...%s?expand=1", r.web_url, eb, eh, allocator = allocator)
		}
		return fmt.aprintf("%s/compare/%s?expand=1", r.web_url, eh, allocator = allocator)
	case .GitLab:
		eh := forge_url_encode(head, context.temp_allocator)
		if len(base) > 0 {
			eb := forge_url_encode(base, context.temp_allocator)
			return fmt.aprintf("%s/-/merge_requests/new?merge_request[source_branch]=%s&merge_request[target_branch]=%s", r.web_url, eh, eb, allocator = allocator)
		}
		return fmt.aprintf("%s/-/merge_requests/new?merge_request[source_branch]=%s", r.web_url, eh, allocator = allocator)
	case .Bitbucket:
		eh := forge_url_encode(head, context.temp_allocator)
		if len(base) > 0 {
			eb := forge_url_encode(base, context.temp_allocator)
			return fmt.aprintf("%s/pull-requests/new?source=%s&dest=%s", r.web_url, eh, eb, allocator = allocator)
		}
		return fmt.aprintf("%s/pull-requests/new?source=%s", r.web_url, eh, allocator = allocator)
	case .Unknown:
	}
	return ""
}

forge_change_request_url :: proc(r: Forge_Remote, number: int, allocator := context.temp_allocator) -> string {
	if r.kind == .Unknown || len(r.web_url) == 0 || number <= 0 do return ""
	switch r.kind {
	case .GitHub:    return fmt.aprintf("%s/pull/%d", r.web_url, number, allocator = allocator)
	case .GitLab:    return fmt.aprintf("%s/-/merge_requests/%d", r.web_url, number, allocator = allocator)
	case .Bitbucket: return fmt.aprintf("%s/pull-requests/%d", r.web_url, number, allocator = allocator)
	case .Unknown:
	}
	return ""
}

// ── URL & Issue Identifier Recognition ───────────────────────────────────────

@(private = "file")
forge_parse_pos_int :: proc(s: string) -> (n: int, ok: bool) {
	if len(s) == 0 || s[0] == '0' do return 0, false
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' do return 0, false
	}
	v, pok := strconv.parse_int(s)
	if !pok || v <= 0 do return 0, false
	return v, true
}

// Strip GitLab's optional `+` / `+s` reference suffix on numeric IDs (e.g. `123+s`).
@(private = "file")
forge_strip_gitlab_ref_suffix :: proc(seg: string) -> string {
	if strings.has_suffix(seg, "+s") do return seg[:len(seg) - 2]
	if strings.has_suffix(seg, "+") do return seg[:len(seg) - 1]
	return seg
}

@(private = "file")
forge_is_non_issue_prefix :: proc(prefix: string) -> bool {
	switch prefix {
	case "UTF", "SHA", "AES", "ISO", "RFC", "HTTP", "HTTPS", "TLS", "SSL", "MD", "RSA", "ECDSA", "ASCII", "IEEE", "POSIX", "ANSI", "WIN":
		return true
	}
	return false
}

// Parses a tracker issue identifier like `ENG-123` or `PROJ_2-45`.
forge_parse_issue_key :: proc(raw: string) -> (scope, key: string, ok: bool) {
	dash := strings.index_byte(raw, '-')
	if dash <= 0 || dash >= len(raw) - 1 do return "", "", false
	prefix := raw[:dash]
	num_s := raw[dash + 1:]
	if len(prefix) < 2 || len(prefix) > 16 || len(num_s) > 8 do return "", "", false
	if prefix[0] < 'A' || prefix[0] > 'Z' do return "", "", false
	for i in 1 ..< len(prefix) {
		c := prefix[i]
		if !((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') do return "", "", false
	}
	if _, nok := forge_parse_pos_int(num_s); !nok do return "", "", false
	return prefix, raw, true
}

// Recognizes GitHub PR/Issue, GitLab MR/Issue (including self-hosted & nested groups),
// Bitbucket PR, Linear issue, and Jira Cloud issue URLs.
forge_parse_url :: proc(raw_in: string, allocator := context.temp_allocator) -> (ref: Forge_Link_Ref, ok: bool) {
	s := strings.trim_space(raw_in)
	scheme := ""
	rest := ""
	if strings.has_prefix(s, "https://") {
		scheme = "https"
		rest = s[len("https://"):]
	} else if strings.has_prefix(s, "http://") {
		scheme = "http"
		rest = s[len("http://"):]
	} else {
		return {}, false
	}

	// Cut query and fragment.
	if q := strings.index_any(rest, "?#"); q >= 0 do rest = rest[:q]
	sl := strings.index_byte(rest, '/')
	if sl <= 0 do return {}, false
	host_port := rest[:sl]
	path := strings.trim(rest[sl + 1:], "/")
	if len(path) == 0 do return {}, false

	host := host_port
	if colon := strings.last_index_byte(host_port, ':'); colon > 0 && strings.index_byte(host_port, ']') < 0 {
		host = host_port[:colon]
	}
	host_low := forge_canonical_host(strings.to_lower(host, context.temp_allocator))
	if len(host_low) == 0 do return {}, false

	// 1. Linear: https://linear.app/<workspace>/issue/<TEAM>-<n>[/<slug>]
	if scheme == "https" && host_low == "linear.app" {
		segs := strings.split(path, "/", context.temp_allocator)
		if len(segs) >= 3 && len(segs[0]) > 0 && segs[1] == "issue" {
			if scope, key, kok := forge_parse_issue_key(segs[2]); kok {
				ws := segs[0]
				return Forge_Link_Ref{
					kind        = .Linear_Issue,
					host        = strings.clone("linear.app", allocator),
					scope       = strings.clone(scope, allocator),
					workspace   = strings.clone(ws, allocator),
					key         = strings.clone(key, allocator),
					display_key = strings.clone(key, allocator),
					url         = fmt.aprintf("https://linear.app/%s/issue/%s", ws, key, allocator = allocator),
				}, true
			}
		}
		return {}, false
	}

	// 2. Jira Cloud: https://<site>.atlassian.net/browse/<PROJ>-<n>
	if scheme == "https" && forge_is_jira_host(host_low) {
		segs := strings.split(path, "/", context.temp_allocator)
		if len(segs) >= 2 && segs[0] == "browse" {
			if scope, key, kok := forge_parse_issue_key(segs[1]); kok {
				return Forge_Link_Ref{
					kind        = .Jira_Issue,
					host        = strings.clone(host_low, allocator),
					scope       = strings.clone(scope, allocator),
					workspace   = strings.clone(host_low, allocator),
					key         = strings.clone(key, allocator),
					display_key = strings.clone(key, allocator),
					url         = fmt.aprintf("https://%s/browse/%s", host_low, key, allocator = allocator),
				}, true
			}
		}
		return {}, false
	}

	// 3. GitLab MR / Issue (any host, including self-hosted & nested groups):
	//    /<group>/<...>/<repo>/-/merge_requests/<n>
	//    /<group>/<...>/<repo>/-/issues[/incident]/<n>
	//    /<group>/<...>/<repo>/-/work_items/<n>
	if dash := strings.index(path, "/-/"); dash > 0 {
		repo := path[:dash]
		tail := path[dash + 3:]
		if !strings.has_prefix(repo, "groups/") && forge_count_segments(repo) >= 2 {
			segs := strings.split(tail, "/", context.temp_allocator)
			if len(segs) >= 2 && segs[0] == "merge_requests" {
				if num, nok := forge_parse_pos_int(forge_strip_gitlab_ref_suffix(segs[1])); nok {
					return Forge_Link_Ref{
						kind        = .GitLab_MR,
						host        = strings.clone(host_low, allocator),
						scope       = strings.clone(repo, allocator),
						key         = fmt.aprintf("%d", num, allocator = allocator),
						display_key = fmt.aprintf("!%d", num, allocator = allocator),
						url         = fmt.aprintf("%s://%s/%s/-/merge_requests/%d", scheme, host_port, repo, num, allocator = allocator),
						number      = num,
					}, true
				}
			}
			issue_num_seg := ""
			if len(segs) >= 3 && segs[0] == "issues" && segs[1] == "incident" {
				issue_num_seg = segs[2]
			} else if len(segs) >= 2 && (segs[0] == "issues" || segs[0] == "work_items") {
				issue_num_seg = segs[1]
			}
			if len(issue_num_seg) > 0 {
				if num, nok := forge_parse_pos_int(forge_strip_gitlab_ref_suffix(issue_num_seg)); nok {
					return Forge_Link_Ref{
						kind        = .GitLab_Issue,
						host        = strings.clone(host_low, allocator),
						scope       = strings.clone(repo, allocator),
						key         = fmt.aprintf("%d", num, allocator = allocator),
						display_key = fmt.aprintf("#%d", num, allocator = allocator),
						url         = fmt.aprintf("%s://%s/%s/-/issues/%d", scheme, host_port, repo, num, allocator = allocator),
						number      = num,
					}, true
				}
			}
		}
		return {}, false
	}

	fk := forge_classify_host(host_low)

	// 4. Bitbucket PR: https://<bb-host>/<workspace>/<repo>/pull-requests/<n>
	if fk == .Bitbucket {
		segs := strings.split(path, "/", context.temp_allocator)
		if len(segs) >= 4 && len(segs[0]) > 0 && len(segs[1]) > 0 && segs[2] == "pull-requests" {
			if num, nok := forge_parse_pos_int(segs[3]); nok {
				repo := fmt.tprintf("%s/%s", segs[0], segs[1])
				return Forge_Link_Ref{
					kind        = .Bitbucket_PR,
					host        = strings.clone(host_low, allocator),
					scope       = strings.clone(repo, allocator),
					key         = fmt.aprintf("%d", num, allocator = allocator),
					display_key = fmt.aprintf("#%d", num, allocator = allocator),
					url         = fmt.aprintf("%s://%s/%s/pull-requests/%d", scheme, host_port, repo, num, allocator = allocator),
					number      = num,
				}, true
			}
		}
		return {}, false
	}

	// 5. GitHub PR / Issue: https://<gh-host>/<owner>/<repo>/(pull|issues)/<n>
	if fk == .GitHub {
		segs := strings.split(path, "/", context.temp_allocator)
		if len(segs) >= 4 && len(segs[0]) > 0 && len(segs[1]) > 0 && (segs[2] == "pull" || segs[2] == "issues") {
			if num, nok := forge_parse_pos_int(segs[3]); nok {
				is_pr := segs[2] == "pull"
				repo := fmt.tprintf("%s/%s", segs[0], segs[1])
				return Forge_Link_Ref{
					kind        = is_pr ? .GitHub_PR : .GitHub_Issue,
					host        = strings.clone(host_low, allocator),
					scope       = strings.clone(repo, allocator),
					key         = fmt.aprintf("%d", num, allocator = allocator),
					display_key = fmt.aprintf("#%d", num, allocator = allocator),
					url         = fmt.aprintf("%s://%s/%s/%s/%d", scheme, host_port, repo, segs[2], num, allocator = allocator),
					number      = num,
				}, true
			}
		}
	}
	return {}, false
}

// Extracts the first change-request URL (GitHub PR, GitLab MR, Bitbucket PR) from CLI output.
forge_extract_change_request_url :: proc(out: string, allocator := context.temp_allocator) -> (url: string, number: int, kind: Forge_Link_Kind) {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		i := 0
		for i < len(line) {
			a, b, ok := web_link_in_word(line[i:])
			if !ok do break
			cand := line[i + a:i + b]
			if ref, rok := forge_parse_url(cand, context.temp_allocator); rok && forge_link_is_change_request(ref.kind) {
				return strings.clone(ref.url, allocator), ref.number, ref.kind
			}
			i += b
		}
	}
	return "", 0, .Unknown
}

// ── Credentials detection (env-based; never logged) ──────────────────────────

forge_linear_configured :: proc() -> bool {
	return len(strings.trim_space(os.get_env("LINEAR_API_KEY", context.temp_allocator))) > 0
}

forge_linear_workspace :: proc(allocator := context.temp_allocator) -> string {
	return strings.clone(strings.trim_space(os.get_env("LINEAR_WORKSPACE", context.temp_allocator)), allocator)
}

forge_jira_credentials :: proc(allocator := context.temp_allocator) -> (email, token: string, ok: bool) {
	e := strings.trim_space(os.get_env("JIRA_EMAIL", context.temp_allocator))
	t := strings.trim_space(os.get_env("JIRA_API_TOKEN", context.temp_allocator))
	if len(e) == 0 || len(t) == 0 do return "", "", false
	return strings.clone(e, allocator), strings.clone(t, allocator), true
}

// ── Text Link & Bare-ID Scanner ──────────────────────────────────────────────

@(private = "file")
forge_id_boundary :: proc(b: u8) -> bool {
	if b <= ' ' do return true
	switch b {
	case '(', ')', '[', ']', '{', '}', '"', '\'', ':', ',', ';', '!', '?', '<', '>':
		return true
	}
	return false
}

// Scans prose for forge/tracker URLs (and bare `ENG-123` Linear IDs when `linear_configured`).
// Skips fenced and inline code blocks. Deduplicates by (kind, host, scope, key).
forge_extract_links :: proc(
	text: string,
	linear_configured: bool,
	linear_workspace: string,
	out: ^[dynamic]Forge_Link_Ref,
	allocator := context.temp_allocator,
) {
	add_unique :: proc(out: ^[dynamic]Forge_Link_Ref, ref: Forge_Link_Ref) {
		for e in out^ {
			if e.kind == ref.kind && e.host == ref.host && e.scope == ref.scope && e.key == ref.key do return
		}
		append(out, ref)
	}

	n := len(text)
	in_fence := false
	in_code := false
	i := 0
	for i < n {
		if !in_code && strings.has_prefix(text[i:], "```") && (i == 0 || text[i - 1] == '\n') {
			in_fence = !in_fence
			i += 3
			continue
		}
		if in_fence { i += 1; continue }
		if text[i] == '`' { in_code = !in_code; i += 1; continue }
		if in_code { i += 1; continue }

		// Check http(s):// URL at current position.
		if text[i] == 'h' && (i == 0 || !((text[i - 1] >= 'a' && text[i - 1] <= 'z') || (text[i - 1] >= 'A' && text[i - 1] <= 'Z') || (text[i - 1] >= '0' && text[i - 1] <= '9'))) {
			if end := web_link_end(text, i); end > i {
				if ref, rok := forge_parse_url(text[i:end], allocator); rok {
					add_unique(out, ref)
				}
				i = end
				continue
			}
		}

		// Bare Linear issue identifier (e.g. ENG-123) when Linear is configured.
		if linear_configured && text[i] >= 'A' && text[i] <= 'Z' && (i == 0 || forge_id_boundary(text[i - 1])) {
			j := i
			for j < n && ((text[j] >= 'A' && text[j] <= 'Z') || (text[j] >= '0' && text[j] <= '9') || text[j] == '_' || text[j] == '-') {
				j += 1
			}
			if j > i + 3 && (j >= n || forge_id_boundary(text[j]) || text[j] == '.') {
				tok := text[i:j]
				if scope, key, kok := forge_parse_issue_key(tok); kok && !forge_is_non_issue_prefix(scope) {
					url := len(linear_workspace) > 0 ? fmt.aprintf("https://linear.app/%s/issue/%s", linear_workspace, key, allocator = allocator) : ""
					add_unique(out, Forge_Link_Ref{
						kind        = .Linear_Issue,
						host        = strings.clone("linear.app", allocator),
						scope       = strings.clone(scope, allocator),
						workspace   = strings.clone(linear_workspace, allocator),
						key         = strings.clone(key, allocator),
						display_key = strings.clone(key, allocator),
						url         = url,
					})
					i = j
					continue
				}
			}
		}

		i += 1
	}
}

// ── Metadata JSON Parsers (pure; tested) ─────────────────────────────────────

// Parses `glab mr view --output json` or `glab issue view --output json`.
forge_parse_glab_item_json :: proc(js: string, allocator := context.temp_allocator) -> (title, status, url: string, pr_state: Pr_State, ok: bool) {
	if len(js) == 0 do return
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_o := val.(json.Object)
	if !is_o do return
	t := strings.trim_space(json_obj_str(obj, "title", ""))
	if len(t) == 0 do return
	st_raw := strings.to_lower(strings.trim_space(json_obj_str(obj, "state", "")), context.temp_allocator)
	is_draft := json_obj_bool(obj, "draft", false) || json_obj_bool(obj, "work_in_progress", false)
	st := ""
	switch st_raw {
	case "opened", "open":
		pr_state = is_draft ? .Draft : .Open
		st = is_draft ? "Draft" : "Open"
	case "merged":
		pr_state = .Merged
		st = "Merged"
	case "closed":
		pr_state = .Closed
		st = "Closed"
	case:
		pr_state = .Unknown
		if len(st_raw) > 0 do st = st_raw
	}
	u := strings.trim_space(json_obj_str(obj, "web_url", ""))
	return strings.clone(t, allocator), strings.clone(st, allocator), strings.clone(u, allocator), pr_state, true
}

// Parses `gh pr view --json title,state,isDraft,url` or `gh issue view --json title,state,url`.
forge_parse_gh_item_json :: proc(js: string, allocator := context.temp_allocator) -> (title, status, url: string, pr_state: Pr_State, ok: bool) {
	if len(js) == 0 do return
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_o := val.(json.Object)
	if !is_o do return
	t := strings.trim_space(json_obj_str(obj, "title", ""))
	if len(t) == 0 do return
	ps := pr_state_parse(json_obj_str(obj, "state", ""), json_obj_bool(obj, "isDraft", false))
	st := ""
	switch ps {
	case .Open:    st = "Open"
	case .Draft:   st = "Draft"
	case .Merged:  st = "Merged"
	case .Closed:  st = "Closed"
	case .Unknown:
	}
	u := strings.trim_space(json_obj_str(obj, "url", ""))
	return strings.clone(t, allocator), strings.clone(st, allocator), strings.clone(u, allocator), ps, true
}

// Parses Linear GraphQL response: `{"data":{"issue":{"identifier":"ENG-123","title":"...","url":"...","state":{"name":"In Progress"}}}}`.
forge_parse_linear_json :: proc(js: string, allocator := context.temp_allocator) -> (title, status, url: string, ok: bool) {
	if len(js) == 0 do return
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	data, has_d := root["data"].(json.Object)
	if !has_d do return
	issue, has_i := data["issue"].(json.Object)
	if !has_i do return
	t := strings.trim_space(json_obj_str(issue, "title", ""))
	if len(t) == 0 do return
	st := ""
	if so, has_s := issue["state"].(json.Object); has_s {
		st = strings.trim_space(json_obj_str(so, "name", ""))
	}
	u := strings.trim_space(json_obj_str(issue, "url", ""))
	return strings.clone(t, allocator), strings.clone(st, allocator), strings.clone(u, allocator), true
}

// Parses Jira REST v3 response: `{"key":"PROJ-123","fields":{"summary":"...","status":{"name":"In Progress"}}}`.
forge_parse_jira_json :: proc(js: string, allocator := context.temp_allocator) -> (title, status: string, ok: bool) {
	if len(js) == 0 do return
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	fields, has_f := root["fields"].(json.Object)
	if !has_f do return
	t := strings.trim_space(json_obj_str(fields, "summary", ""))
	if len(t) == 0 do return
	st := ""
	if so, has_s := fields["status"].(json.Object); has_s {
		st = strings.trim_space(json_obj_str(so, "name", ""))
	}
	return strings.clone(t, allocator), strings.clone(st, allocator), true
}

// ── Background Metadata Fetch (off main thread, graceful fallback) ───────────

forge_fetch_metadata_bg :: proc(ref: Forge_Link_Ref, cwd: string, allocator := context.temp_allocator) -> (title, status, url: string, pr_state: Pr_State, ok: bool) {
	switch ref.kind {
	case .GitLab_MR, .GitLab_Issue:
		glab := workspace_find_bin("glab")
		if len(glab) == 0 || ref.number <= 0 do return
		sub := ref.kind == .GitLab_MR ? "mr" : "issue"
		num_s := fmt.tprintf("%d", ref.number)
		cmd: [dynamic]string
		cmd = make([dynamic]string, 0, 8, context.temp_allocator)
		append(&cmd, glab, sub, "view", num_s, "--output", "json")
		if len(ref.host) > 0 && len(ref.scope) > 0 {
			append(&cmd, "--repo", fmt.tprintf("%s/%s", ref.host, ref.scope))
		}
		st, so, _, err := proc_exec(os.Process_Desc{working_dir = len(cwd) > 0 ? cwd : "", command = cmd[:]}, context.temp_allocator)
		if err != nil || !st.exited || st.exit_code != 0 || len(so) == 0 do return
		return forge_parse_glab_item_json(string(so), allocator)

	case .GitHub_PR, .GitHub_Issue:
		gh := workspace_find_bin("gh")
		if len(gh) == 0 || len(ref.url) == 0 do return
		sub := ref.kind == .GitHub_PR ? "pr" : "issue"
		fields := ref.kind == .GitHub_PR ? "title,state,isDraft,url" : "title,state,url"
		st, so, _, err := proc_exec(os.Process_Desc{working_dir = len(cwd) > 0 ? cwd : "", command = {gh, sub, "view", ref.url, "--json", fields}}, context.temp_allocator)
		if err != nil || !st.exited || st.exit_code != 0 || len(so) == 0 do return
		return forge_parse_gh_item_json(string(so), allocator)

	case .Linear_Issue:
		api_key := strings.trim_space(os.get_env("LINEAR_API_KEY", context.temp_allocator))
		if len(api_key) == 0 || len(ref.key) == 0 do return
		// Validate key shape before putting into GraphQL query.
		if _, _, kok := forge_parse_issue_key(ref.key); !kok do return
		body := fmt.tprintf(`{"query":"query($id:String!){issue(id:$id){identifier title url state{name}}}","variables":{"id":"%s"}}`, ref.key)
		headers := []string{
			fmt.tprintf("Authorization: %s", api_key),
			"Content-Type: application/json",
		}
		resp := mcpx_http("POST", "https://api.linear.app/graphql", headers, body, 8)
		defer mcpx_http_resp_destroy(&resp)
		if resp.status < 200 || resp.status >= 300 || len(resp.body) == 0 do return
		t, st, u, lok := forge_parse_linear_json(resp.body, allocator)
		return t, st, u, .Unknown, lok

	case .Jira_Issue:
		email, token, has_cred := forge_jira_credentials(context.temp_allocator)
		if !has_cred || !forge_is_jira_host(ref.host) || len(ref.key) == 0 do return
		if _, _, kok := forge_parse_issue_key(ref.key); !kok do return
		pair := fmt.tprintf("%s:%s", email, token)
		b64, berr := base64.encode(transmute([]u8)pair, base64.ENC_TABLE, context.temp_allocator)
		if berr != nil do return
		api_url := fmt.tprintf("https://%s/rest/api/3/issue/%s?fields=summary,status", ref.host, ref.key)
		headers := []string{
			fmt.tprintf("Authorization: Basic %s", b64),
			"Accept: application/json",
		}
		resp := mcpx_http("GET", api_url, headers, "", 8)
		defer mcpx_http_resp_destroy(&resp)
		if resp.status < 200 || resp.status >= 300 || len(resp.body) == 0 do return
		t, st, jok := forge_parse_jira_json(resp.body, allocator)
		return t, st, strings.clone(ref.url, allocator), .Unknown, jok

	case .Bitbucket_PR, .Unknown:
		// Graceful degradation: Bitbucket PRs stay clean identifier + URL without auth.
		return
	}
	return
}

// ── Async Enrichment Worker (main-thread triggered, off-main-thread execution)

Forge_Enrich_Job :: struct {
	busy:      bool,
	kind:      Forge_Link_Kind,
	host:      string,
	scope:     string,
	workspace: string,
	key:       string,
	display:   string,
	url:       string,
	number:    int,
	cwd:       string,
	thread_id: string,
	token:     string,
	// Output from bg thread:
	ok:        bool,
	out_title: string,
	out_stat:  string,
	out_url:   string,
	out_state: Pr_State,
}

@(private = "file")
g_forge_enrich: Forge_Enrich_Job

forge_enrich_request :: proc(ref: Forge_Link_Ref, token, cwd, thread_id: string) {
	if g_forge_enrich.busy || ref.kind == .Unknown || ref.kind == .Bitbucket_PR do return
	// Quick pre-check on main thread so unauthenticated Linear/Jira never spawn a background job.
	switch ref.kind {
	case .Linear_Issue:
		if !forge_linear_configured() do return
	case .Jira_Issue:
		if _, _, ok := forge_jira_credentials(context.temp_allocator); !ok do return
	case .GitHub_PR, .GitHub_Issue, .GitLab_MR, .GitLab_Issue, .Bitbucket_PR, .Unknown:
	}
	h := runtime.heap_allocator()
	g_forge_enrich = Forge_Enrich_Job{
		busy      = true,
		kind      = ref.kind,
		host      = strings.clone(ref.host, h),
		scope     = strings.clone(ref.scope, h),
		workspace = strings.clone(ref.workspace, h),
		key       = strings.clone(ref.key, h),
		display   = strings.clone(ref.display_key, h),
		url       = strings.clone(ref.url, h),
		number    = ref.number,
		cwd       = strings.clone(cwd, h),
		thread_id = strings.clone(thread_id, h),
		token     = strings.clone(token, h),
	}
	diri_os_dispatch_async_bg(forge_enrich_work, forge_enrich_done, nil)
}

@(private = "file")
forge_enrich_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_forge_enrich
	ref := Forge_Link_Ref{
		kind        = j.kind,
		host        = j.host,
		scope       = j.scope,
		workspace   = j.workspace,
		key         = j.key,
		display_key = j.display,
		url         = j.url,
		number      = j.number,
	}
	h := runtime.heap_allocator()
	t, st, u, ps, ok := forge_fetch_metadata_bg(ref, j.cwd, h)
	j.ok = ok
	j.out_title = t
	j.out_stat = st
	j.out_url = u
	j.out_state = ps
}

@(private = "file")
forge_enrich_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_forge_enrich
	h := runtime.heap_allocator()

	if j.ok {
		// Update matching composer chip if still present.
		if len(j.token) > 0 {
			if chip := composer_context_find_token(j.token); chip != nil {
				if len(j.out_title) > 0 {
					delete(chip.pr_title)
					chip.pr_title = strings.clone(j.out_title)
				}
				if len(j.out_stat) > 0 {
					delete(chip.ref_status)
					chip.ref_status = strings.clone(j.out_stat)
				}
				if len(j.out_url) > 0 && len(chip.pr_url) == 0 {
					delete(chip.pr_url)
					chip.pr_url = strings.clone(j.out_url)
				}
				if j.out_state != .Unknown {
					chip.pr_state = j.out_state
				}
				g_ctx_chips.gen += 1
			}
		}
		// Update linked thread entry if thread_id was provided.
		if len(j.thread_id) > 0 && daemon_client_connected(&g_app.client) {
			link := Thread_Link{
				kind        = j.kind,
				host        = j.host,
				scope       = j.scope,
				key         = j.key,
				display_key = j.display,
				title       = j.out_title,
				status      = j.out_stat,
				url         = len(j.out_url) > 0 ? j.out_url : j.url,
			}
			_ = daemon_client_thread_link_add(&g_app.client, j.thread_id, link)
		}
	}

	delete(j.host, h)
	delete(j.scope, h)
	delete(j.workspace, h)
	delete(j.key, h)
	delete(j.display, h)
	delete(j.url, h)
	delete(j.cwd, h)
	delete(j.thread_id, h)
	delete(j.token, h)
	delete(j.out_title, h)
	delete(j.out_stat, h)
	delete(j.out_url, h)
	j^ = {}
	diri_os_request_render()
}

// ── Thread Links (additive Store_Thread metadata, mirrors ThreadIssueService) ─

THREAD_LINKS_CAP :: 12

Thread_Link :: struct {
	kind:        Forge_Link_Kind,
	host:        string,
	scope:       string,
	key:         string,
	display_key: string,
	title:       string,
	status:      string,
	url:         string,
}

thread_link_destroy :: proc(l: ^Thread_Link) {
	delete(l.host)
	delete(l.scope)
	delete(l.key)
	delete(l.display_key)
	delete(l.title)
	delete(l.status)
	delete(l.url)
	l^ = {}
}

thread_link_clone :: proc(l: Thread_Link, allocator := context.allocator) -> Thread_Link {
	return Thread_Link{
		kind        = l.kind,
		host        = strings.clone(l.host, allocator),
		scope       = strings.clone(l.scope, allocator),
		key         = strings.clone(l.key, allocator),
		display_key = strings.clone(l.display_key, allocator),
		title       = strings.clone(l.title, allocator),
		status      = strings.clone(l.status, allocator),
		url         = strings.clone(l.url, allocator),
	}
}

thread_links_destroy :: proc(t: ^Store_Thread) {
	for &l in t.links do thread_link_destroy(&l)
	delete(t.links)
	t.links = nil
}

thread_links_equal :: proc(a, b: Thread_Link) -> bool {
	return a.kind == b.kind && strings.equal_fold(a.host, b.host) && a.scope == b.scope && a.key == b.key
}

thread_link_from_ref :: proc(ref: Forge_Link_Ref, title := "", status := "", allocator := context.temp_allocator) -> Thread_Link {
	return Thread_Link{
		kind        = ref.kind,
		host        = strings.clone(ref.host, allocator),
		scope       = strings.clone(ref.scope, allocator),
		key         = strings.clone(ref.key, allocator),
		display_key = strings.clone(ref.display_key, allocator),
		title       = strings.clone(title, allocator),
		status      = strings.clone(status, allocator),
		url         = strings.clone(ref.url, allocator),
	}
}

// Idempotent upsert (mirrors ThreadIssueService.link): links the item if absent, or enriches
// title/status/url if already linked. Returns true when the list changed.
thread_links_upsert :: proc(links: ^[dynamic]Thread_Link, link: Thread_Link) -> bool {
	if link.kind == .Unknown || len(link.key) == 0 do return false
	for &cur in links^ {
		if !thread_links_equal(cur, link) do continue
		changed := false
		if len(link.title) > 0 && link.title != cur.title {
			delete(cur.title)
			cur.title = strings.clone(link.title)
			changed = true
		}
		if len(link.status) > 0 && link.status != cur.status {
			delete(cur.status)
			cur.status = strings.clone(link.status)
			changed = true
		}
		if len(link.url) > 0 && len(cur.url) == 0 {
			delete(cur.url)
			cur.url = strings.clone(link.url)
			changed = true
		}
		return changed
	}
	if len(links^) >= THREAD_LINKS_CAP {
		thread_link_destroy(&links^[0])
		ordered_remove(links, 0)
	}
	c := thread_link_clone(link)
	if len(c.display_key) == 0 {
		delete(c.display_key)
		c.display_key = strings.clone(c.key)
	}
	append(links, c)
	return true
}

thread_links_remove :: proc(links: ^[dynamic]Thread_Link, kind: Forge_Link_Kind, host, scope, key: string) -> bool {
	probe := Thread_Link{kind = kind, host = host, scope = scope, key = key}
	for &cur, i in links^ {
		if thread_links_equal(cur, probe) {
			thread_link_destroy(&cur)
			ordered_remove(links, i)
			return true
		}
	}
	return false
}

// ── Store_Thread JSON Serialization (additive "links" array) ─────────────────

thread_link_write_obj :: proc(sb: ^strings.Builder, l: ^Thread_Link) {
	strings.write_string(sb, `{"kind":`)
	json_write_str(sb, forge_link_kind_wire(l.kind))
	if len(l.host) > 0 {
		strings.write_string(sb, `,"host":`)
		json_write_str(sb, l.host)
	}
	if len(l.scope) > 0 {
		strings.write_string(sb, `,"scope":`)
		json_write_str(sb, l.scope)
	}
	strings.write_string(sb, `,"key":`)
	json_write_str(sb, l.key)
	if len(l.display_key) > 0 && l.display_key != l.key {
		strings.write_string(sb, `,"display_key":`)
		json_write_str(sb, l.display_key)
	}
	if len(l.title) > 0 {
		strings.write_string(sb, `,"title":`)
		json_write_str(sb, l.title)
	}
	if len(l.status) > 0 {
		strings.write_string(sb, `,"status":`)
		json_write_str(sb, l.status)
	}
	if len(l.url) > 0 {
		strings.write_string(sb, `,"url":`)
		json_write_str(sb, l.url)
	}
	strings.write_byte(sb, '}')
}

thread_links_write_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	if len(t.links) == 0 do return
	strings.write_string(sb, `,"links":[`)
	for &l, i in t.links {
		if i > 0 do strings.write_byte(sb, ',')
		thread_link_write_obj(sb, &l)
	}
	strings.write_byte(sb, ']')
}

thread_link_from_json_obj :: proc(o: json.Object) -> (l: Thread_Link, ok: bool) {
	kind := forge_link_kind_parse(json_obj_str(o, "kind", ""))
	key := strings.trim_space(json_obj_str(o, "key", ""))
	if kind == .Unknown || len(key) == 0 do return {}, false
	disp := strings.trim_space(json_obj_str(o, "display_key", ""))
	if len(disp) == 0 do disp = key
	return Thread_Link{
		kind        = kind,
		host        = strings.clone(json_obj_str(o, "host", "")),
		scope       = strings.clone(json_obj_str(o, "scope", "")),
		key         = strings.clone(key),
		display_key = strings.clone(disp),
		title       = strings.clone(json_obj_str(o, "title", "")),
		status      = strings.clone(json_obj_str(o, "status", "")),
		url         = strings.clone(json_obj_str(o, "url", "")),
	}, true
}

thread_links_parse_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	lv, ok := tobj["links"]
	if !ok do return
	arr, is_a := lv.(json.Array)
	if !is_a do return
	for item in arr {
		o, is_o := item.(json.Object)
		if !is_o do continue
		if l, lok := thread_link_from_json_obj(o); lok {
			append(&th.links, l)
		}
	}
}

// ── Thread Header Linked Chips (anti-slop: hidden when empty, monochrome) ────

THREAD_HDR_LINKS_MAX_VIS :: 3

Thread_Header_Link_Hit :: struct {
	link_idx: int,
	pill_r:   Rect,
	x_r:      Rect,
}

Thread_Header_Links_State :: struct {
	hits:  [THREAD_HDR_LINKS_MAX_VIS]Thread_Header_Link_Hit,
	count: int,
}

g_thread_hdr_links: Thread_Header_Links_State

thread_links_header_reset :: proc() {
	g_thread_hdr_links.count = 0
}

thread_link_tooltip :: proc(l: ^Thread_Link, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 96, allocator)
	fmt.sbprintf(&sb, "%s %s", forge_link_source_label(l.kind), len(l.display_key) > 0 ? l.display_key : l.key)
	if len(l.title) > 0 do fmt.sbprintf(&sb, " — %s", l.title)
	if len(l.status) > 0 do fmt.sbprintf(&sb, " (%s)", l.status)
	return strings.to_string(sb)
}

// Draws compact monochrome linked MR/PR/issue pills anchored left of `right_x` in the thread header.
// Draws nothing when `len(links) == 0` or `max_w < 68`. Returns horizontal width consumed.
thread_links_header_draw :: proc(
	dl: ^Draw_List,
	links: []Thread_Link,
	right_x, hdr_y, hdr_h, max_w: f32,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
) -> f32 {
	g_thread_hdr_links.count = 0
	if len(links) == 0 || max_w < 68.0 do return 0

	pill_h: f32 = 24.0
	pill_y := hdr_y + (hdr_h - pill_h) * 0.5
	gap: f32 = 6.0
	chip_pt: f32 = 11.5
	rad := pill_h * 0.5

	// Determine how many pills fit within `max_w`, showing up to THREAD_HDR_LINKS_MAX_VIS.
	show_title := len(links) == 1 && max_w >= 210.0
	widths: [THREAD_HDR_LINKS_MAX_VIS]f32
	n_show := min(len(links), THREAD_HDR_LINKS_MAX_VIS)
	total_w: f32 = 0

	pill_width :: proc(l: ^Thread_Link, chip_pt: f32, with_title: bool, max_pw: f32) -> f32 {
		key_s := len(l.display_key) > 0 ? l.display_key : l.key
		kw := measure_text(key_s, chip_pt, .Medium)
		// Concentric leading icon slot (24pt pill -> 20pt hover circle + 4pt gap) + right pad 9pt.
		w := f32(26.0) + kw + 9.0
		if with_title && len(l.title) > 0 {
			tw := measure_text(l.title, chip_pt, .Regular)
			w += 10.0 + min(tw, 132.0)
		}
		return min(w, max_pw)
	}

	overflow := 0
	for n_show > 0 {
		overflow = len(links) - n_show
		ov_w: f32 = 0
		if overflow > 0 {
			ov_s := fmt.tprintf("+%d", overflow)
			ov_w = measure_text(ov_s, 11.0, .Tabular) + 16.0 + gap
		}
		sum: f32 = ov_w
		for i in 0 ..< n_show {
			pw := pill_width(&links[i], chip_pt, show_title, max_w - ov_w)
			widths[i] = pw
			sum += pw + (i > 0 ? gap : 0)
		}
		if sum <= max_w {
			total_w = sum
			break
		}
		if show_title {
			show_title = false
			continue
		}
		n_show -= 1
	}
	if n_show <= 0 do return 0

	rx := right_x
	// Draw overflow badge rightmost when present.
	if overflow > 0 {
		ov_s := fmt.tprintf("+%d", overflow)
		ov_w := measure_text(ov_s, 11.0, .Tabular) + 16.0
		ov_r := Rect{rx - ov_w, pill_y, ov_w, pill_h}
		bg := th.dark ? Color{1, 1, 1, 0.06} : Color{0, 0, 0, 0.045}
		draw_rect(dl, ov_r, bg, rad)
		draw_text_center(dl, ov_s, ov_r, 11.0, th.text_muted, .Tabular)
		rx = ov_r.x - gap
	}

	// Draw linked chips right-to-left so index 0 sits leftmost.
	for i := n_show - 1; i >= 0; i -= 1 {
		l := &links[i]
		pw := widths[i]
		pr := Rect{rx - pw, pill_y, pw, pill_h}
		btn_d := pill_h - 4.0
		xr := Rect{pr.x + 2.0, pr.y + 2.0, btn_d, btn_d}

		p_hov := !blocked && rect_contains(pr, mx, my)
		x_hov := !blocked && rect_contains(xr, mx, my)

		if !skin_draw_button(dl, pr, rad, th, .Secondary, p_hov, false, -1.0) {
			base_bg := th.dark ? Color{1, 1, 1, 0.075} : Color{0, 0, 0, 0.052}
			hov_bg := th.dark ? Color{1, 1, 1, 0.115} : Color{0, 0, 0, 0.082}
			draw_rect(dl, pr, p_hov ? hov_bg : base_bg, rad)
		}

		icx := pr.x + pill_h * 0.5
		icy := pr.y + pill_h * 0.5
		if p_hov {
			if x_hov do draw_rect(dl, xr, th.active_fill, btn_d * 0.5)
			draw_ui_icon(dl, .X_Close, icx, icy, 9.5, x_hov ? th.text : th.text_secondary)
		} else {
			icon := forge_link_is_change_request(l.kind) ? UI_Icon.Git_Branch_02 : UI_Icon.Info_Circle
			draw_ui_icon(dl, icon, icx, icy, 11.5, th.text_muted)
		}

		key_s := len(l.display_key) > 0 ? l.display_key : l.key
		tx := pr.x + 25.0
		kw := draw_text_centered_y(dl, key_s, tx, pr, chip_pt, th.text, .Medium)
		if show_title && len(l.title) > 0 {
			sep_x := tx + kw + 4.0
			rem := (pr.x + pr.w - 9.0) - sep_x
			if rem > 24.0 {
				sw := draw_text_centered_y(dl, "·", sep_x, pr, chip_pt, th.text_muted, .Regular)
				draw_text_ellipsized(dl, l.title, sep_x + sw + 4.0, pr, max(0, rem - sw - 4.0), chip_pt, th.text_secondary, .Regular)
			}
		}

		if g_thread_hdr_links.count < THREAD_HDR_LINKS_MAX_VIS {
			g_thread_hdr_links.hits[g_thread_hdr_links.count] = Thread_Header_Link_Hit{
				link_idx = i,
				pill_r   = pr,
				x_r      = xr,
			}
			g_thread_hdr_links.count += 1
		}

		tip_hov(p_hov && !x_hov, pr, thread_link_tooltip(l, context.temp_allocator))
		tip_hov(x_hov, xr, "Unlink")
		rx = pr.x - gap
	}
	return total_w + 8.0
}

thread_links_header_hover_pointer :: proc(mx, my: f32) -> bool {
	for i in 0 ..< g_thread_hdr_links.count {
		if rect_contains(g_thread_hdr_links.hits[i].pill_r, mx, my) do return true
	}
	return false
}

// Handles clicks on linked thread chips: × unlinks, chip body opens URL.
thread_links_header_click :: proc(app: ^App_State, live: ^Store_Thread, x, y: f32) -> bool {
	if app == nil || live == nil do return false
	for i in 0 ..< g_thread_hdr_links.count {
		h := g_thread_hdr_links.hits[i]
		if !rect_contains(h.pill_r, x, y) do continue
		if h.link_idx < 0 || h.link_idx >= len(live.links) do return true
		l := &live.links[h.link_idx]
		if rect_contains(h.x_r, x, y) {
			if daemon_client_connected(&app.client) {
				_ = daemon_client_thread_link_remove(&app.client, live.id, l.kind, l.host, l.scope, l.key)
			}
			_ = thread_links_remove(&live.links, l.kind, l.host, l.scope, l.key)
			return true
		}
		if len(l.url) > 0 {
			diri_os_open_url(strings.clone_to_cstring(l.url, context.temp_allocator))
		}
		return true
	}
	return false
}

// The pills in a chat's top row: its links, and "Reset trust" on an untrusted chat.
thread_header_pills_click :: proc(app: ^App_State, live: ^Store_Thread, x, y: f32) -> bool {
	if app == nil || live == nil do return false
	if thread_links_header_click(app, live, x, y) do return true
	reset_r := app.events_view.taint_hit.reset_r
	if reset_r.w <= 0 || !rect_contains(reset_r, x, y) do return false
	if daemon_client_connected(&app.client) do _ = daemon_client_events_reset_taint(&app.client, live.id)
	return true
}

thread_header_pills_reset :: proc(app: ^App_State) {
	thread_links_header_reset()
	app.events_view.taint_hit = {}
}

Forge_Pending_Link :: struct {
	link:       Thread_Link,
	ref:        Forge_Link_Ref,
	needs_meta: bool,
}

// Collects forge/tracker links from active composer chips and raw prompt text before `composer_context_clear`.
forge_collect_send_links :: proc(prompt: string, allocator := context.temp_allocator) -> []Forge_Pending_Link {
	out := make([dynamic]Forge_Pending_Link, 0, 4, allocator)
	add_unique :: proc(out: ^[dynamic]Forge_Pending_Link, item: Forge_Pending_Link) {
		for e in out^ {
			if thread_links_equal(e.link, item.link) do return
		}
		append(out, item)
	}

	for i in 0 ..< g_ctx_chips.n {
		c := &g_ctx_chips.chips[i]
		if c.kind != .PR && c.kind != .Issue do continue
		if !strings.contains(prompt, c.token) do continue
		fk := c.forge_kind
		if fk == .Unknown && c.kind == .PR do fk = .GitHub_PR
		if fk == .Unknown do continue
		key := len(c.ref_key) > 0 ? c.ref_key : (c.pr_number > 0 ? fmt.tprintf("%d", c.pr_number) : "")
		if len(key) == 0 do continue
		link := Thread_Link{
			kind        = fk,
			host        = strings.clone(c.ref_host, allocator),
			scope       = strings.clone(c.ref_scope, allocator),
			key         = strings.clone(key, allocator),
			display_key = strings.clone(c.token, allocator),
			title       = strings.clone(c.pr_title, allocator),
			status      = strings.clone(c.ref_status, allocator),
			url         = strings.clone(c.pr_url, allocator),
		}
		ref := Forge_Link_Ref{
			kind        = fk,
			host        = link.host,
			scope       = link.scope,
			key         = link.key,
			display_key = link.display_key,
			url         = link.url,
			number      = c.pr_number,
		}
		add_unique(&out, Forge_Pending_Link{link = link, ref = ref, needs_meta = len(c.pr_title) == 0})
	}

	refs := make([dynamic]Forge_Link_Ref, 0, 4, allocator)
	forge_extract_links(prompt, forge_linear_configured(), forge_linear_workspace(allocator), &refs, allocator)
	for ref in refs {
		link := thread_link_from_ref(ref, "", "", allocator)
		add_unique(&out, Forge_Pending_Link{link = link, ref = ref, needs_meta = true})
	}
	return out[:]
}

forge_apply_send_links :: proc(app: ^App_State, thread_id, cwd: string, items: []Forge_Pending_Link) {
	if app == nil || len(thread_id) == 0 || len(items) == 0 do return
	live: ^Store_Thread
	if app.client.has_state {
		if idx := store_find_thread(&app.client.state, thread_id); idx >= 0 {
			live = &app.client.state.threads[idx]
		}
	}
	for item in items {
		if live != nil do _ = thread_links_upsert(&live.links, item.link)
		if daemon_client_connected(&app.client) {
			_ = daemon_client_thread_link_add(&app.client, thread_id, item.link)
		}
		if item.needs_meta do forge_enrich_request(item.ref, "", cwd, thread_id)
	}
}
