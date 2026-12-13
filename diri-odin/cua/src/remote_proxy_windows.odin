#+build windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Pure surface parsing & rewriting stays identical across macOS, Linux, and Windows.
remote_cua_valid_host :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > 128 do return false
	if host[0] == '-' do return false
	for i := 0; i < len(host); i += 1 {
		c := host[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		      c == '.' || c == '-' || c == '_' || c == '@' || c == ':'
		if !ok do return false
	}
	return true
}

remote_cua_parse_surface :: proc(surface: string) -> (host, inner: string, is_remote: bool) {
	if !strings.has_prefix(surface, "r:") do return "", surface, false
	rest := surface[2:]
	colon := strings.index_byte(rest, ':')
	if colon <= 0 || colon + 1 >= len(rest) do return "", surface, false
	h := rest[:colon]
	if !remote_cua_valid_host(h) do return "", surface, false
	return h, rest[colon + 1:], true
}

remote_cua_wrap_surface :: proc(host, inner: string, allocator := context.temp_allocator) -> string {
	if strings.has_prefix(inner, "r:") do return strings.clone(inner, allocator)
	return fmt.aprintf("r:%s:%s", host, inner, allocator = allocator)
}

remote_cua_rewrite_surfaces :: proc(host, text: string, allocator := context.allocator) -> (rewritten: string, first_wrapped: string) {
	if len(text) == 0 do return strings.clone("", allocator), ""
	sb := strings.builder_make(allocator)
	first := ""
	i := 0
	n := len(text)
	for i < n {
		matched_prefix := ""
		if strings.has_prefix(text[i:], "tab:") do matched_prefix = "tab:"
		else if strings.has_prefix(text[i:], "win:") do matched_prefix = "win:"
		if len(matched_prefix) > 0 {
			boundary := i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '\t' ||
			            text[i - 1] == '[' || text[i - 1] == '"' || text[i - 1] == '\'' ||
			            text[i - 1] == '(' || text[i - 1] == '='
			if boundary {
				j := i + len(matched_prefix)
				for j < n {
					c := text[j]
					if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
					   c == ':' || c == '_' || c == '-' {
						j += 1
					} else {
						break
					}
				}
				if j > i + len(matched_prefix) {
					raw_sid := text[i:j]
					wrapped := remote_cua_wrap_surface(host, raw_sid, context.temp_allocator)
					if len(first) == 0 do first = strings.clone(wrapped, allocator)
					strings.write_string(&sb, wrapped)
					i = j
					continue
				}
			}
		}
		strings.write_byte(&sb, text[i])
		i += 1
	}
	return strings.to_string(sb), first
}

remote_cua_parse_platform :: proc(uname_sm: string) -> (platform: string, ok: bool) {
	s := strings.to_lower(strings.trim_space(uname_sm), context.temp_allocator)
	if strings.contains(s, "linux") {
		if strings.contains(s, "x86_64") || strings.contains(s, "amd64") do return "linux-amd64", true
		if strings.contains(s, "aarch64") || strings.contains(s, "arm64") do return "linux-arm64", true
		return "", false
	}
	if strings.contains(s, "darwin") {
		if strings.contains(s, "arm64") do return "darwin-arm64", true
		return "", false
	}
	return "", false
}

remote_cua_ensure_bootstrapped :: proc(host: string, allocator := context.temp_allocator) -> (remote_bin: string, err: string) {
	return "", fmt.aprintf("remote_cua_unavailable: SSH remote proxy from Windows host %q is not yet supported", host, allocator = allocator)
}

remote_cua_call :: proc(
	host: string,
	tool_name: string,
	args: json.Object,
	allocator := context.allocator,
	out_image_b64: ^string = nil,
	out_first_surface: ^string = nil,
) -> (payload: string, is_err: bool) {
	return fmt.aprintf("remote_cua_unavailable: SSH remote proxy to %q is not yet supported on Windows", host, allocator = allocator), true
}

remote_cua_capture_screenshot_b64 :: proc(surface: string, allocator := context.temp_allocator) -> (b64: string, ok: bool) {
	return "", false
}

remote_cua_shutdown_all :: proc() {}
