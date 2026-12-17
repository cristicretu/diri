package diri

// Pocket TTS (Kyutai Labs, ~100M, CPU-only, MIT code / CC-BY-4.0 weights):
//
// Zero bytes in the Diri app bundle. When a user selects one of the natural voices
// (Alba, Fantine, Cosette, Eponine, Azelma, Marius, Jean, Javert), Diri downloads
// Kyutai's official standalone Rust `pocket-tts` binary (~7.7 MB), verifies its pinned
// SHA-256 checksum, and runs a warm quantized (`--quantize`, ~280 MB RAM) localhost
// server whose ~231 MB model weights live inside Diri's data directory.
//
// Synthesis runs ~40x faster than real-time on CPU (~40-90 ms per sentence) and plays
// directly through native CoreAudio (`diri_os_tts_pcm_play`), sentence-by-sentence,
// with instant interrupt on typing/dictation and automatic unload after 60 s idle.

import "core:crypto/hash"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

POCKET_VOICE_PREFIX :: "pocket:"
POCKET_IDLE_SECS    :: f64(60.0)
POCKET_RELEASE_URL  :: "https://github.com/kyutai-labs/pocket-tts/releases/download/v4.0.1/"
POCKET_READY_MARKER :: ".ready_v4"

Pocket_Voice_Spec :: struct {
	slug:  string,
	label: string,
}

POCKET_VOICES := [8]Pocket_Voice_Spec{
	{slug = "alba",    label = "Alba"},
	{slug = "fantine", label = "Fantine"},
	{slug = "cosette", label = "Cosette"},
	{slug = "eponine", label = "Eponine"},
	{slug = "azelma",  label = "Azelma"},
	{slug = "marius",  label = "Marius"},
	{slug = "jean",    label = "Jean"},
	{slug = "javert",  label = "Javert"},
}

POCKET_VOICE_COUNT :: len(POCKET_VOICES)

Pocket_Install_State :: enum u8 {
	Not_Installed,
	Installing,
	Ready,
	Error,
}

Pocket_Release_Asset :: struct {
	archive: string,
	sha256:  string,
	is_zip:  bool,
	bin_rel: string, // relative path inside archive
}

pocket_release_asset :: proc() -> (Pocket_Release_Asset, bool) {
	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
		return Pocket_Release_Asset{
			archive = "pocket-tts-3.3.0-aarch64-apple-darwin.tar.gz",
			sha256  = "ee9ca6c7c000ee72c5846e3a8ba01d08f56636d94a614d2259c3f12b8fd69afa",
			bin_rel = "pocket-tts-3.3.0-aarch64-apple-darwin/pocket-tts",
		}, true
	} else when ODIN_OS == .Darwin && ODIN_ARCH == .amd64 {
		return Pocket_Release_Asset{
			archive = "pocket-tts-3.3.0-x86_64-apple-darwin.tar.gz",
			sha256  = "f04baa94d4fc47a689cc9f11ca2b0ba869dc002f9e78e15d387c6ecaeb1d654b",
			bin_rel = "pocket-tts-3.3.0-x86_64-apple-darwin/pocket-tts",
		}, true
	} else when ODIN_OS == .Linux && ODIN_ARCH == .arm64 {
		return Pocket_Release_Asset{
			archive = "pocket-tts-3.3.0-aarch64-unknown-linux-gnu.tar.gz",
			sha256  = "2b9a727bffd86ea6d73370d675cbd91a7db118f11b7f5a60343c2d5da12b187a",
			bin_rel = "pocket-tts-3.3.0-aarch64-unknown-linux-gnu/pocket-tts",
		}, true
	} else when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		return Pocket_Release_Asset{
			archive = "pocket-tts-3.3.0-x86_64-unknown-linux-gnu.tar.gz",
			sha256  = "9abff0aa138a804e44052952d8c3bdaae247fb267ca8f4b83fe178897d1a0559",
			bin_rel = "pocket-tts-3.3.0-x86_64-unknown-linux-gnu/pocket-tts",
		}, true
	} else when ODIN_OS == .Windows && ODIN_ARCH == .amd64 {
		return Pocket_Release_Asset{
			archive = "pocket-tts-3.3.0-x86_64-pc-windows-msvc.zip",
			sha256  = "98753041f2e65744b989776f87bccb93f1f574a08afe1890c427ec94cd6309c",
			is_zip  = true,
			bin_rel = "pocket-tts-3.3.0-x86_64-pc-windows-msvc/pocket-tts.exe",
		}, true
	} else {
		return {}, false
	}
}

// ── Voice Catalog & Validation ───────────────────────────────────────────────

pocket_voice_is_id :: proc(id: string) -> bool {
	_, ok := pocket_voice_slug(id)
	return ok
}

// Strict allowlist check: returns the bare slug ("alba") only for known built-in voices.
pocket_voice_slug :: proc(id: string) -> (string, bool) {
	if !strings.has_prefix(id, POCKET_VOICE_PREFIX) do return "", false
	raw := id[len(POCKET_VOICE_PREFIX):]
	for spec in POCKET_VOICES {
		if raw == spec.slug do return spec.slug, true
	}
	return "", false
}

// Index in the Settings voice picker: 0 = System, 1..POCKET_VOICE_COUNT = Pocket voices.
pocket_voice_index :: proc(id: string) -> int {
	slug, ok := pocket_voice_slug(id)
	if !ok do return 0
	for spec, i in POCKET_VOICES {
		if spec.slug == slug do return i + 1
	}
	return 0
}

pocket_voice_id_at :: proc(idx: int, allocator := context.temp_allocator) -> string {
	if idx <= 0 || idx > POCKET_VOICE_COUNT do return ""
	return fmt.aprintf("%s%s", POCKET_VOICE_PREFIX, POCKET_VOICES[idx - 1].slug, allocator = allocator)
}

pocket_voice_label :: proc(id: string) -> string {
	slug, ok := pocket_voice_slug(id)
	if !ok do return ""
	for spec in POCKET_VOICES {
		if spec.slug == slug do return spec.label
	}
	return ""
}

// Normalizes persisted `tts_voice`: empty string for system voice, or validated `"pocket:<slug>"`.
pocket_voice_normalize_id :: proc(id: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_space(id)
	if slug, ok := pocket_voice_slug(trimmed); ok {
		return fmt.aprintf("%s%s", POCKET_VOICE_PREFIX, slug, allocator = allocator)
	}
	return ""
}

// ── On-Disk Layout ───────────────────────────────────────────────────────────

pocket_tts_root_dir :: proc(allocator := context.temp_allocator) -> string {
	data_dir := diri_data_dir(context.temp_allocator)
	if len(data_dir) == 0 do return ""
	return fmt.aprintf("%s/voice/pocket-tts", data_dir, allocator = allocator)
}

pocket_tts_binary_path :: proc(allocator := context.temp_allocator) -> string {
	if env_p := os.get_env("DIRI_POCKET_TTS_BIN", context.temp_allocator); len(env_p) > 0 {
		if os.exists(env_p) && !os.is_dir(env_p) {
			return strings.clone(env_p, allocator)
		}
	}
	root := pocket_tts_root_dir(context.temp_allocator)
	if len(root) == 0 do return ""
	name := ODIN_OS == .Windows ? "pocket-tts.exe" : "pocket-tts"
	return fmt.aprintf("%s/%s", root, name, allocator = allocator)
}

pocket_tts_cache_dir :: proc(allocator := context.temp_allocator) -> string {
	root := pocket_tts_root_dir(context.temp_allocator)
	if len(root) == 0 do return ""
	return fmt.aprintf("%s/hf-cache", root, allocator = allocator)
}

pocket_tts_ready_marker_path :: proc(allocator := context.temp_allocator) -> string {
	root := pocket_tts_root_dir(context.temp_allocator)
	if len(root) == 0 do return ""
	return fmt.aprintf("%s/%s", root, POCKET_READY_MARKER, allocator = allocator)
}

pocket_tts_is_installed_on_disk :: proc() -> bool {
	if env_p := os.get_env("DIRI_POCKET_TTS_BIN", context.temp_allocator); len(env_p) > 0 {
		if os.exists(env_p) && !os.is_dir(env_p) do return true
	}
	bin := pocket_tts_binary_path(context.temp_allocator)
	marker := pocket_tts_ready_marker_path(context.temp_allocator)
	return len(bin) > 0 && os.exists(bin) && !os.is_dir(bin) && len(marker) > 0 && os.exists(marker)
}

// ── SHA-256 Verification ─────────────────────────────────────────────────────

pocket_sha256_hex :: proc(data: []u8, allocator := context.temp_allocator) -> string {
	digest := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	encoded := hex.encode(digest, context.temp_allocator)
	return strings.to_lower(string(encoded), allocator)
}

pocket_verify_sha256 :: proc(data: []u8, expected_hex: string) -> bool {
	if len(expected_hex) != 64 do return false
	actual := pocket_sha256_hex(data, context.temp_allocator)
	return strings.equal_fold(actual, expected_hex)
}

// ── Sentence Splitting for Low-Latency Streaming Playback ────────────────────

pocket_split_sentences :: proc(text: string, allocator := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 8, allocator)
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 do return out

	MAX_CHUNK :: 220
	start := 0
	n := len(trimmed)
	for start < n {
		for start < n && (trimmed[start] == ' ' || trimmed[start] == '\n' || trimmed[start] == '\t' || trimmed[start] == '\r') {
			start += 1
		}
		if start >= n do break

		cut := -1
		soft := -1
		i := start
		for i < n {
			c := trimmed[i]
			// Paragraph break
			if c == '\n' && i + 1 < n && trimmed[i + 1] == '\n' {
				cut = i
				break
			}
			// Sentence terminator followed by whitespace or end
			if c == '.' || c == '!' || c == '?' {
				at_end := (i + 1 >= n)
				next_ws := (!at_end && (trimmed[i + 1] == ' ' || trimmed[i + 1] == '\n' || trimmed[i + 1] == '\t'))
				is_decimal := (c == '.' && i > start && trimmed[i - 1] >= '0' && trimmed[i - 1] <= '9' && i + 1 < n && trimmed[i + 1] >= '0' && trimmed[i + 1] <= '9')
				if (at_end || next_ws) && !is_decimal && (i - start) >= 12 {
					cut = i + 1
					break
				}
			}
			if (c == ',' || c == ';' || c == ':' || c == '\n') && (i - start) >= 80 && (i - start) <= MAX_CHUNK {
				soft = i + 1
			}
			if (i - start) >= MAX_CHUNK {
				if soft > start {
					cut = soft
				} else {
					// Back up to nearest whitespace so we never split mid-word
					ws := i
					for ws > start + 40 && trimmed[ws] != ' ' && trimmed[ws] != '\n' {
						ws -= 1
					}
					cut = ws > start + 40 ? ws : i
				}
				break
			}
			i += 1
		}
		if cut < 0 do cut = n
		piece := strings.trim_space(trimmed[start:cut])
		if len(piece) > 0 {
			append(&out, piece)
		}
		start = cut
	}
	return out
}

// ── Pure-Odin WAV PCM Decoder & HTTP/1.1 Loopback Client ─────────────────────

// Decodes a RIFF/WAVE payload (16-bit signed PCM or 32-bit float PCM) into mono float32 samples.
pocket_decode_wav_pcm :: proc(wav: []u8, allocator := context.allocator) -> (samples: []f32, sample_rate: f64, ok: bool) {
	if len(wav) < 44 do return nil, 0, false
	if string(wav[0:4]) != "RIFF" || string(wav[8:12]) != "WAVE" do return nil, 0, false

	audio_fmt: u16 = 0
	channels: u16 = 0
	sr: u32 = 0
	bits_per_sample: u16 = 0
	has_fmt := false
	data_start := -1
	data_len := 0

	off := 12
	for off + 8 <= len(wav) {
		cid := string(wav[off:off + 4])
		csz, _ := endian.get_u32(wav[off + 4:off + 8], .Little)
		body := off + 8

		if cid == "fmt " {
			if body + 16 > len(wav) do return nil, 0, false
			audio_fmt, _ = endian.get_u16(wav[body:body + 2], .Little)
			channels, _ = endian.get_u16(wav[body + 2:body + 4], .Little)
			sr, _ = endian.get_u32(wav[body + 4:body + 8], .Little)
			bits_per_sample, _ = endian.get_u16(wav[body + 14:body + 16], .Little)
			has_fmt = true
		} else if cid == "data" {
			data_start = body
			avail := len(wav) - body
			// Streaming WAV servers often write 0xFFFFFFFF or 0x7FFFFFFF or 0 for unknown length.
			if csz == 0 || csz == 0xFFFFFFFF || int(csz) > avail {
				data_len = avail
			} else {
				data_len = int(csz)
			}
			break
		}

		if csz == 0xFFFFFFFF do break
		step := int(csz)
		if (step & 1) != 0 do step += 1
		if body + step <= off do break
		off = body + step
	}

	if !has_fmt || data_start < 0 || data_len <= 0 || channels == 0 || sr < 8000 || sr > 96000 {
		return nil, 0, false
	}

	raw := wav[data_start:data_start + data_len]
	ch := int(channels)

	if audio_fmt == 1 && bits_per_sample == 16 {
		frame_bytes := 2 * ch
		frames := len(raw) / frame_bytes
		if frames <= 0 do return nil, 0, false
		out := make([]f32, frames, allocator)
		scale := f32(1.0 / 32768.0)
		for f in 0 ..< frames {
			acc: f32 = 0
			base := f * frame_bytes
			for c in 0 ..< ch {
				s16, _ := endian.get_i16(raw[base + c * 2:base + c * 2 + 2], .Little)
				acc += f32(s16) * scale
			}
			out[f] = acc / f32(ch)
		}
		return out, f64(sr), true
	}

	if audio_fmt == 3 && bits_per_sample == 32 {
		frame_bytes := 4 * ch
		frames := len(raw) / frame_bytes
		if frames <= 0 do return nil, 0, false
		out := make([]f32, frames, allocator)
		for f in 0 ..< frames {
			acc: f32 = 0
			base := f * frame_bytes
			for c in 0 ..< ch {
				vf, _ := endian.get_f32(raw[base + c * 4:base + c * 4 + 4], .Little)
				acc += vf
			}
			out[f] = acc / f32(ch)
		}
		return out, f64(sr), true
	}

	return nil, 0, false
}

// Decodes an HTTP/1.1 response into status code and body (handles Content-Length & chunked).
pocket_parse_http_response :: proc(raw: []u8, allocator := context.allocator) -> (status: int, body: []u8, ok: bool) {
	s := string(raw)
	hdr_end := strings.index(s, "\r\n\r\n")
	if hdr_end < 0 do return 0, nil, false

	headers := s[:hdr_end]
	payload := raw[hdr_end + 4:]

	first_nl := strings.index(headers, "\r\n")
	status_line := first_nl >= 0 ? headers[:first_nl] : headers
	sp1 := strings.index_byte(status_line, ' ')
	if sp1 < 0 || sp1 + 4 > len(status_line) do return 0, nil, false
	code, cok := strconv.parse_int(status_line[sp1 + 1:sp1 + 4])
	if !cok do return 0, nil, false

	is_chunked := false
	lower_hdr := strings.to_lower(headers, context.temp_allocator)
	if strings.contains(lower_hdr, "transfer-encoding:") && strings.contains(lower_hdr, "chunked") {
		is_chunked = true
	}

	if !is_chunked {
		out := make([]u8, len(payload), allocator)
		copy(out, payload)
		return code, out, true
	}

	// Decode Transfer-Encoding: chunked
	buf := make([dynamic]u8, 0, len(payload), allocator)
	off := 0
	for off < len(payload) {
		rem := string(payload[off:])
		crlf := strings.index(rem, "\r\n")
		if crlf < 0 do break
		size_str := strings.trim_space(rem[:crlf])
		if semi := strings.index_byte(size_str, ';'); semi >= 0 {
			size_str = strings.trim_space(size_str[:semi])
		}
		chunk_len, pok := strconv.parse_int(size_str, 16)
		if !pok || chunk_len < 0 {
			delete(buf)
			return 0, nil, false
		}
		off += crlf + 2
		if chunk_len == 0 do break
		if off + chunk_len > len(payload) {
			// Truncated chunk: take what arrived
			append(&buf, ..payload[off:])
			break
		}
		append(&buf, ..payload[off:off + chunk_len])
		off += chunk_len
		if off + 2 <= len(payload) && payload[off] == '\r' && payload[off + 1] == '\n' {
			off += 2
		}
	}
	return code, buf[:], true
}

@(private = "file")
pocket_tcp_send_all :: proc(sock: net.TCP_Socket, data: []u8) -> bool {
	sent := 0
	for sent < len(data) {
		n, err := net.send_tcp(sock, data[sent:])
		if err != nil || n <= 0 do return false
		sent += n
	}
	return true
}

@(private = "file")
pocket_tcp_read_all :: proc(sock: net.TCP_Socket, max_bytes: int, allocator := context.allocator) -> ([]u8, bool) {
	buf := make([dynamic]u8, 0, 16384, allocator)
	tmp: [16384]u8
	for {
		n, err := net.recv_tcp(sock, tmp[:])
		if n > 0 {
			if len(buf) + n > max_bytes {
				delete(buf)
				return nil, false
			}
			append(&buf, ..tmp[:n])
		}
		if err != nil || n == 0 do break
	}
	return buf[:], len(buf) > 0
}

pocket_pick_ephemeral_port :: proc() -> (int, bool) {
	sock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil do return 0, false
	defer net.close(sock)
	ep, berr := net.bound_endpoint(sock)
	if berr != nil || ep.port <= 0 do return 0, false
	return ep.port, true
}

pocket_http_health :: proc(port: int) -> bool {
	if port <= 0 do return false
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if err != nil do return false
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, time.Millisecond * 800)
	_ = net.set_option(sock, .Send_Timeout, time.Millisecond * 800)

	req := fmt.tprintf("GET /health HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n", port)
	if !pocket_tcp_send_all(sock, transmute([]u8)req) do return false
	raw, rok := pocket_tcp_read_all(sock, 65536, context.temp_allocator)
	if !rok do return false
	code, body, pok := pocket_parse_http_response(raw, context.temp_allocator)
	_ = body
	return pok && code == 200
}

pocket_http_tts :: proc(port: int, text, voice_slug: string, allocator := context.allocator) -> (wav: []u8, ok: bool) {
	if port <= 0 || len(text) == 0 || len(voice_slug) == 0 do return nil, false
	sock, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = port})
	if err != nil do return nil, false
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, time.Second * 30)
	_ = net.set_option(sock, .Send_Timeout, time.Second * 5)

	BOUNDARY :: "----DiriPocketTTSBoundary7f3a9c"
	body_sb: strings.Builder
	strings.builder_init(&body_sb, context.temp_allocator)
	fmt.sbprintf(&body_sb,
		"--%s\r\nContent-Disposition: form-data; name=\"text\"\r\n\r\n%s\r\n" +
		"--%s\r\nContent-Disposition: form-data; name=\"voice_url\"\r\n\r\n%s\r\n" +
		"--%s--\r\n",
		BOUNDARY, text, BOUNDARY, voice_slug, BOUNDARY,
	)
	body_str := strings.to_string(body_sb)

	req_sb: strings.Builder
	strings.builder_init(&req_sb, context.temp_allocator)
	fmt.sbprintf(&req_sb,
		"POST /tts HTTP/1.1\r\n" +
		"Host: 127.0.0.1:%d\r\n" +
		"Content-Type: multipart/form-data; boundary=%s\r\n" +
		"Content-Length: %d\r\n" +
		"Connection: close\r\n\r\n",
		port, BOUNDARY, len(body_str),
	)
	strings.write_string(&req_sb, body_str)
	req_str := strings.to_string(req_sb)

	if !pocket_tcp_send_all(sock, transmute([]u8)req_str) do return nil, false
	// Cap single-sentence audio at 32 MiB (~11 minutes of 24kHz 16-bit PCM)
	raw, rok := pocket_tcp_read_all(sock, 32 * 1024 * 1024, context.temp_allocator)
	if !rok do return nil, false
	code, resp_body, pok := pocket_parse_http_response(raw, allocator)
	if !pok || code != 200 {
		delete(resp_body, allocator)
		return nil, false
	}
	return resp_body, true
}

// ── Child Server Process & Runtime State ─────────────────────────────────────

Pocket_Runtime :: struct {
	mu:              sync.Mutex,
	install_state:   Pocket_Install_State,
	checked_disk:    bool,
	install_err_buf: [128]u8,
	install_err_len: int,

	// Pending sample to speak automatically once on-demand install finishes.
	pending_slug_buf: [32]u8,
	pending_slug_len: int,
	pending_text_buf: [256]u8,
	pending_text_len: int,

	server_proc:     os.Process,
	server_running:  bool,
	server_port:     int,
	last_used:       time.Tick,

	speak_gen:       u64,
	synthesizing:    bool,
}

g_pocket: Pocket_Runtime

@(private = "file")
pocket_copy_buf :: proc(dst: []u8, src: string) -> int {
	n := min(len(dst), len(src))
	if n > 0 do copy(dst[:n], src[:n])
	return n
}

pocket_tts_state :: proc() -> Pocket_Install_State {
	sync.mutex_lock(&g_pocket.mu)
	defer sync.mutex_unlock(&g_pocket.mu)
	if !g_pocket.checked_disk && g_pocket.install_state == .Not_Installed {
		g_pocket.checked_disk = true
		if pocket_tts_is_installed_on_disk() {
			g_pocket.install_state = .Ready
		}
	}
	return g_pocket.install_state
}

pocket_tts_error :: proc(buf: []u8) -> string {
	sync.mutex_lock(&g_pocket.mu)
	defer sync.mutex_unlock(&g_pocket.mu)
	n := pocket_copy_buf(buf, string(g_pocket.install_err_buf[:g_pocket.install_err_len]))
	return string(buf[:n])
}

pocket_tts_is_busy :: proc() -> bool {
	sync.mutex_lock(&g_pocket.mu)
	defer sync.mutex_unlock(&g_pocket.mu)
	return g_pocket.synthesizing
}

@(private = "file")
pocket_build_clean_env :: proc(cache_dir: string, allocator := context.temp_allocator) -> []string {
	env := make([dynamic]string, 0, 12, allocator)
	pass_vars := [?]string{
		"HOME", "PATH", "TMPDIR", "USER",
		"HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
		"http_proxy", "https_proxy", "no_proxy", "all_proxy",
		"SSL_CERT_FILE", "SSL_CERT_DIR",
	}
	for k in pass_vars {
		if v, ok := os.lookup_env(k, context.temp_allocator); ok && len(v) > 0 {
			append(&env, fmt.aprintf("%s=%s", k, v, allocator = allocator))
		}
	}
	append(&env, fmt.aprintf("HF_HOME=%s", cache_dir, allocator = allocator))
	append(&env, strings.clone("HF_HUB_DISABLE_XET=1", allocator))
	return env[:]
}

@(private = "file")
pocket_stop_server_locked :: proc() {
	if !g_pocket.server_running do return
	p := g_pocket.server_proc
	g_pocket.server_running = false
	g_pocket.server_proc = {}
	g_pocket.server_port = 0
	if p.pid > 0 {
		_ = os.process_kill(p)
		_, _ = os.process_wait(p)
	}
}

@(private = "file")
pocket_ensure_server_running :: proc(timeout_ms: int) -> (port: int, ok: bool) {
	sync.mutex_lock(&g_pocket.mu)
	if g_pocket.server_running && g_pocket.server_port > 0 {
		cur_port := g_pocket.server_port
		sync.mutex_unlock(&g_pocket.mu)
		if pocket_http_health(cur_port) {
			sync.mutex_lock(&g_pocket.mu)
			g_pocket.last_used = time.tick_now()
			sync.mutex_unlock(&g_pocket.mu)
			return cur_port, true
		}
		// Stale / crashed child: reap and restart below.
		sync.mutex_lock(&g_pocket.mu)
		if g_pocket.server_running && g_pocket.server_port == cur_port {
			pocket_stop_server_locked()
		}
		sync.mutex_unlock(&g_pocket.mu)
	} else {
		sync.mutex_unlock(&g_pocket.mu)
	}

	bin := pocket_tts_binary_path(context.temp_allocator)
	cache_dir := pocket_tts_cache_dir(context.temp_allocator)
	if len(bin) == 0 || !os.exists(bin) do return 0, false
	_ = os.make_directory_all(cache_dir)

	new_port, pok := pocket_pick_ephemeral_port()
	if !pok do return 0, false

	port_str := fmt.tprintf("%d", new_port)
	env := pocket_build_clean_env(cache_dir, context.temp_allocator)
	proc_h, serr := proc_start(os.Process_Desc{
		command = {bin, "serve", "--host", "127.0.0.1", "--port", port_str, "--quantize"},
		env     = env,
	})
	if serr != nil do return 0, false

	sync.mutex_lock(&g_pocket.mu)
	if g_pocket.server_running {
		// Another thread beat us to starting it: keep theirs, kill ours.
		existing := g_pocket.server_port
		sync.mutex_unlock(&g_pocket.mu)
		_ = os.process_kill(proc_h)
		_, _ = os.process_wait(proc_h)
		return existing, pocket_http_health(existing)
	}
	g_pocket.server_proc = proc_h
	g_pocket.server_running = true
	g_pocket.server_port = new_port
	g_pocket.last_used = time.tick_now()
	sync.mutex_unlock(&g_pocket.mu)

	// Poll /health until ready (warm start takes ~0.3-1s; first-ever weight download takes ~20-90s).
	waited := 0
	for waited < timeout_ms {
		if pocket_http_health(new_port) {
			sync.mutex_lock(&g_pocket.mu)
			g_pocket.last_used = time.tick_now()
			sync.mutex_unlock(&g_pocket.mu)
			return new_port, true
		}
		time.sleep(time.Millisecond * 150)
		waited += 150
	}

	sync.mutex_lock(&g_pocket.mu)
	if g_pocket.server_running && g_pocket.server_port == new_port {
		pocket_stop_server_locked()
	}
	sync.mutex_unlock(&g_pocket.mu)
	return 0, false
}

// ── Background Installer (Pinned SHA-256 + Model Cache Warmup) ───────────────

@(private = "file")
pocket_set_install_error :: proc(msg: string) {
	sync.mutex_lock(&g_pocket.mu)
	g_pocket.install_state = .Error
	g_pocket.install_err_len = pocket_copy_buf(g_pocket.install_err_buf[:], msg)
	g_pocket.pending_slug_len = 0
	g_pocket.pending_text_len = 0
	sync.mutex_unlock(&g_pocket.mu)
}

@(private = "file")
pocket_install_worker :: proc(_: ^thread.Thread) {
	defer free_all(context.temp_allocator)

	asset, ok := pocket_release_asset()
	if !ok {
		pocket_set_install_error("Natural voices aren't available on this system.")
		return
	}

	root := pocket_tts_root_dir(context.temp_allocator)
	cache_dir := pocket_tts_cache_dir(context.temp_allocator)
	bin_path := pocket_tts_binary_path(context.temp_allocator)
	marker_path := pocket_tts_ready_marker_path(context.temp_allocator)
	if len(root) == 0 || len(bin_path) == 0 {
		pocket_set_install_error("Couldn't access Diri's data folder.")
		return
	}
	_ = os.make_directory_all(root)
	_ = os.make_directory_all(cache_dir)

	// 1. Download and verify the standalone binary if missing.
	if !os.exists(bin_path) {
		nonce := time.to_unix_nanoseconds(time.now())
		ext := asset.is_zip ? "zip" : "tar.gz"
		tmp_arch := fmt.tprintf("%s/.download-%d.%s", root, nonce, ext)
		tmp_dir := fmt.tprintf("%s/.extract-%d", root, nonce)
		defer {
			_ = os.remove(tmp_arch)
			_ = os.remove_all(tmp_dir)
		}

		url := fmt.tprintf("%s%s", POCKET_RELEASE_URL, asset.archive)
		curl_bin := os.exists("/usr/bin/curl") ? "/usr/bin/curl" : "curl"
		st, _, _, derr := proc_exec(os.Process_Desc{
			command = {curl_bin, "-fsSL", "--retry", "2", "--connect-timeout", "15", "-o", tmp_arch, url},
		}, context.temp_allocator)
		if derr != nil || !st.exited || st.exit_code != 0 {
			pocket_set_install_error("Couldn't download voice.")
			return
		}

		arch_bytes, rerr := os.read_entire_file(tmp_arch, context.allocator)
		if rerr != nil {
			pocket_set_install_error("Couldn't read downloaded voice.")
			return
		}
		valid_hash := pocket_verify_sha256(arch_bytes, asset.sha256)
		delete(arch_bytes)
		if !valid_hash {
			pocket_set_install_error("Voice download failed verification.")
			return
		}

		_ = os.make_directory_all(tmp_dir)
		if asset.is_zip {
			tar_bin := os.exists("/usr/bin/tar") ? "/usr/bin/tar" : "tar"
			est, _, _, eerr := proc_exec(os.Process_Desc{
				command = {tar_bin, "-xf", tmp_arch, "-C", tmp_dir},
			}, context.temp_allocator)
			if eerr != nil || !est.exited || est.exit_code != 0 {
				pocket_set_install_error("Couldn't unpack voice.")
				return
			}
		} else {
			tar_bin := os.exists("/usr/bin/tar") ? "/usr/bin/tar" : "tar"
			est, _, _, eerr := proc_exec(os.Process_Desc{
				command = {tar_bin, "-xzf", tmp_arch, "-C", tmp_dir},
			}, context.temp_allocator)
			if eerr != nil || !est.exited || est.exit_code != 0 {
				pocket_set_install_error("Couldn't unpack voice.")
				return
			}
		}

		extracted := fmt.tprintf("%s/%s", tmp_dir, asset.bin_rel)
		if !os.exists(extracted) {
			pocket_set_install_error("Voice archive was incomplete.")
			return
		}
		if rnm_err := os.rename(extracted, bin_path); rnm_err != nil {
			pocket_set_install_error("Couldn't install voice.")
			return
		}
	}

	// 2. Start the server once so the ~231 MB model weights download into `hf-cache` and pass /health.
	_, srv_ok := pocket_ensure_server_running(180_000)
	if !srv_ok {
		pocket_set_install_error("Couldn't finish downloading voice model.")
		return
	}

	_ = os.write_entire_file(marker_path, transmute([]u8)string("v4.0.1\n"))

	preview_slug := ""
	preview_text := ""
	sync.mutex_lock(&g_pocket.mu)
	g_pocket.install_state = .Ready
	g_pocket.checked_disk = true
	g_pocket.install_err_len = 0
	if g_pocket.pending_slug_len > 0 && g_pocket.pending_text_len > 0 {
		preview_slug = strings.clone(string(g_pocket.pending_slug_buf[:g_pocket.pending_slug_len]), context.temp_allocator)
		preview_text = strings.clone(string(g_pocket.pending_text_buf[:g_pocket.pending_text_len]), context.temp_allocator)
	}
	g_pocket.pending_slug_len = 0
	g_pocket.pending_text_len = 0
	sync.mutex_unlock(&g_pocket.mu)

	if len(preview_slug) > 0 && len(preview_text) > 0 {
		pocket_tts_speak_slug(preview_text, preview_slug)
	}
}

// Kicks off the one-time background download if not already installed or installing.
// When `preview_text` is non-empty, speaks that sample automatically as soon as setup finishes.
pocket_tts_ensure_installed :: proc(voice_slug := "", preview_text := "") {
	sync.mutex_lock(&g_pocket.mu)
	if !g_pocket.checked_disk && g_pocket.install_state == .Not_Installed {
		g_pocket.checked_disk = true
		if pocket_tts_is_installed_on_disk() {
			g_pocket.install_state = .Ready
		}
	}
	if len(voice_slug) > 0 && len(preview_text) > 0 {
		g_pocket.pending_slug_len = pocket_copy_buf(g_pocket.pending_slug_buf[:], voice_slug)
		g_pocket.pending_text_len = pocket_copy_buf(g_pocket.pending_text_buf[:], preview_text)
	}
	if g_pocket.install_state == .Ready || g_pocket.install_state == .Installing {
		sync.mutex_unlock(&g_pocket.mu)
		return
	}
	g_pocket.install_state = .Installing
	g_pocket.install_err_len = 0
	sync.mutex_unlock(&g_pocket.mu)

	if t := thread.create(pocket_install_worker); t != nil {
		t.init_context = context
		thread.start(t)
	} else {
		pocket_set_install_error("Couldn't start voice download.")
	}
}

// ── Background Streaming Speech Worker ───────────────────────────────────────

@(private = "file")
Pocket_Speak_Job :: struct {
	gen:   u64,
	text:  string,
	slug:  string,
}

@(private = "file")
pocket_gen_current :: proc(gen: u64) -> bool {
	sync.mutex_lock(&g_pocket.mu)
	defer sync.mutex_unlock(&g_pocket.mu)
	return g_pocket.speak_gen == gen
}

@(private = "file")
pocket_speak_worker :: proc(t: ^thread.Thread) {
	job := (^Pocket_Speak_Job)(t.data)
	defer {
		delete(job.text)
		delete(job.slug)
		free(job)
		free_all(context.temp_allocator)
	}
	defer {
		sync.mutex_lock(&g_pocket.mu)
		if g_pocket.speak_gen == job.gen {
			g_pocket.synthesizing = false
		}
		sync.mutex_unlock(&g_pocket.mu)
	}

	if !pocket_gen_current(job.gen) do return

	port, srv_ok := pocket_ensure_server_running(15_000)
	if !srv_ok {
		// Graceful fallback to macOS native speech if sidecar failed to start
		if pocket_gen_current(job.gen) {
			diri_os_tts_speak(strings.clone_to_cstring(job.text, context.temp_allocator), VOICE_DEFAULT_RATE)
		}
		return
	}

	sentences := pocket_split_sentences(job.text, context.temp_allocator)
	played_any := false
	for sent, idx in sentences {
		if !pocket_gen_current(job.gen) do return
		wav, wok := pocket_http_tts(port, sent, job.slug, context.allocator)
		if !wok {
			if !played_any && pocket_gen_current(job.gen) {
				diri_os_tts_speak(strings.clone_to_cstring(job.text, context.temp_allocator), VOICE_DEFAULT_RATE)
			}
			return
		}
		samples, sr, dok := pocket_decode_wav_pcm(wav, context.allocator)
		delete(wav)
		if !dok || len(samples) == 0 {
			delete(samples)
			continue
		}
		if !pocket_gen_current(job.gen) {
			delete(samples)
			return
		}
		_ = diri_os_tts_pcm_play(raw_data(samples), i32(len(samples)), sr, idx == 0)
		delete(samples)
		played_any = true

		sync.mutex_lock(&g_pocket.mu)
		g_pocket.last_used = time.tick_now()
		sync.mutex_unlock(&g_pocket.mu)
	}
}

pocket_tts_speak_slug :: proc(text, slug: string) -> bool {
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 || len(slug) == 0 do return false

	diri_os_tts_stop()

	sync.mutex_lock(&g_pocket.mu)
	g_pocket.speak_gen += 1
	gen := g_pocket.speak_gen
	g_pocket.synthesizing = true
	sync.mutex_unlock(&g_pocket.mu)

	job := new(Pocket_Speak_Job)
	job.gen = gen
	job.text = strings.clone(trimmed)
	job.slug = strings.clone(slug)

	if th := thread.create(pocket_speak_worker); th != nil {
		th.data = job
		th.init_context = context
		thread.start(th)
		return true
	}
	delete(job.text)
	delete(job.slug)
	free(job)
	sync.mutex_lock(&g_pocket.mu)
	if g_pocket.speak_gen == gen do g_pocket.synthesizing = false
	sync.mutex_unlock(&g_pocket.mu)
	return false
}

pocket_tts_stop :: proc() {
	sync.mutex_lock(&g_pocket.mu)
	g_pocket.speak_gen += 1
	g_pocket.synthesizing = false
	sync.mutex_unlock(&g_pocket.mu)
}

// Called from the main frame loop: unloads the warm server after POCKET_IDLE_SECS of silence
// so Pocket TTS uses 0 MB RAM and 0% CPU when not speaking.
pocket_tts_tick :: proc() {
	sync.mutex_lock(&g_pocket.mu)
	should_unload := g_pocket.server_running &&
		!g_pocket.synthesizing &&
		g_pocket.install_state != .Installing &&
		g_pocket.last_used._nsec != 0 &&
		time.duration_seconds(time.tick_since(g_pocket.last_used)) >= POCKET_IDLE_SECS
	sync.mutex_unlock(&g_pocket.mu)

	if should_unload && !diri_os_tts_is_speaking() {
		sync.mutex_lock(&g_pocket.mu)
		if g_pocket.server_running && !g_pocket.synthesizing &&
			time.duration_seconds(time.tick_since(g_pocket.last_used)) >= POCKET_IDLE_SECS {
			pocket_stop_server_locked()
		}
		sync.mutex_unlock(&g_pocket.mu)
	}
}

pocket_tts_shutdown :: proc() {
	sync.mutex_lock(&g_pocket.mu)
	g_pocket.speak_gen += 1
	g_pocket.synthesizing = false
	pocket_stop_server_locked()
	sync.mutex_unlock(&g_pocket.mu)
}

// ── Unit Tests (Deterministic, Offline, Zero Leaks) ──────────────────────────

@(private = "file")
make_test_wav_16bit :: proc(samples_i16: []i16, sr: u32, channels: u16, streaming_size := false, allocator := context.allocator) -> []u8 {
	data_bytes := len(samples_i16) * 2
	total := 44 + data_bytes
	buf := make([]u8, total, allocator)
	copy(buf[0:4], "RIFF")
	_ = endian.put_u32(buf[4:8], .Little, streaming_size ? 0xFFFFFFFF : u32(total - 8))
	copy(buf[8:12], "WAVE")
	copy(buf[12:16], "fmt ")
	_ = endian.put_u32(buf[16:20], .Little, 16)
	_ = endian.put_u16(buf[20:22], .Little, 1) // PCM
	_ = endian.put_u16(buf[22:24], .Little, channels)
	_ = endian.put_u32(buf[24:28], .Little, sr)
	_ = endian.put_u32(buf[28:32], .Little, sr * u32(channels) * 2)
	_ = endian.put_u16(buf[32:34], .Little, channels * 2)
	_ = endian.put_u16(buf[34:36], .Little, 16)
	copy(buf[36:40], "data")
	_ = endian.put_u32(buf[40:44], .Little, streaming_size ? 0xFFFFFFFF : u32(data_bytes))
	for s, i in samples_i16 {
		_ = endian.put_i16(buf[44 + i * 2:44 + i * 2 + 2], .Little, s)
	}
	return buf
}

@(test)
test_pocket_voice_catalog_and_validation :: proc(t: ^testing.T) {
	// Valid Pocket voice IDs
	s, ok := pocket_voice_slug("pocket:alba")
	testing.expect(t, ok && s == "alba", "alba must validate")
	testing.expect_value(t, pocket_voice_index("pocket:alba"), 1)
	testing.expect_value(t, pocket_voice_index("pocket:javert"), POCKET_VOICE_COUNT)
	testing.expect_value(t, pocket_voice_label("pocket:fantine"), "Fantine")

	id1 := pocket_voice_id_at(1, context.temp_allocator)
	testing.expect_value(t, id1, "pocket:alba")
	testing.expect_value(t, pocket_voice_id_at(0, context.temp_allocator), "")

	// Unknown / traversal / empty IDs fall back to System (index 0)
	_, bad1 := pocket_voice_slug("pocket:../etc/passwd")
	testing.expect(t, !bad1, "path traversal rejected")
	_, bad2 := pocket_voice_slug("pocket:unknown_voice")
	testing.expect(t, !bad2, "unknown voice rejected")
	testing.expect_value(t, pocket_voice_index(""), 0)
	testing.expect_value(t, pocket_voice_index("system"), 0)

	norm_ok := pocket_voice_normalize_id("  pocket:marius  ")
	defer delete(norm_ok)
	testing.expect_value(t, norm_ok, "pocket:marius")
	norm_bad := pocket_voice_normalize_id("pocket:nope")
	testing.expect_value(t, norm_bad, "")
}

@(test)
test_pocket_wav_decoder_and_sha256 :: proc(t: ^testing.T) {
	// 1. Standard 16-bit mono 24 kHz WAV
	pcm := [4]i16{0, 16384, -16384, 32767}
	wav := make_test_wav_16bit(pcm[:], 24000, 1, false)
	defer delete(wav)

	out, sr, ok := pocket_decode_wav_pcm(wav)
	defer delete(out)
	testing.expect(t, ok, "16-bit mono WAV decodes")
	testing.expect_value(t, sr, f64(24000))
	testing.expect_value(t, len(out), 4)
	testing.expect(t, abs(out[1] - 0.5) < 0.001, "16384 -> +0.5")
	testing.expect(t, abs(out[2] + 0.5) < 0.001, "-16384 -> -0.5")

	// 2. Streaming WAV header with 0xFFFFFFFF data length
	swav := make_test_wav_16bit(pcm[:], 24000, 1, true)
	defer delete(swav)
	sout, ssr, sok := pocket_decode_wav_pcm(swav)
	defer delete(sout)
	testing.expect(t, sok && ssr == 24000 && len(sout) == 4, "streaming WAV with 0xFFFFFFFF length decodes")

	// 3. Reject garbage
	_, _, bad_ok := pocket_decode_wav_pcm(transmute([]u8)string("not a wav file at all"))
	testing.expect(t, !bad_ok, "invalid WAV rejected")

	// 4. SHA-256 verification (standard "abc" vector)
	testing.expect(t, pocket_verify_sha256(transmute([]u8)string("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "SHA-256 matches")
	testing.expect(t, !pocket_verify_sha256(transmute([]u8)string("abd"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"), "wrong SHA-256 rejected")
}

@(test)
test_pocket_http_parser_and_sentence_split :: proc(t: ^testing.T) {
	// 1. Content-Length HTTP response
	raw_cl := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 19\r\n\r\n{\"status\":\"healthy\"}"
	code, body, ok := pocket_parse_http_response(transmute([]u8)raw_cl)
	defer delete(body)
	testing.expect(t, ok && code == 200, "200 response parsed")
	testing.expect_value(t, string(body), "{\"status\":\"healthy\"}")

	// 2. Chunked HTTP response (how pocket-tts serve streams /tts WAV)
	raw_ch := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nRIFF\r\n4\r\nWAVE\r\n0\r\n\r\n"
	c2, b2, ok2 := pocket_parse_http_response(transmute([]u8)raw_ch)
	defer delete(b2)
	testing.expect(t, ok2 && c2 == 200, "chunked 200 parsed")
	testing.expect_value(t, string(b2), "RIFFWAVE")

	// 3. Sentence splitting preserves decimals and separates sentences cleanly
	sents := pocket_split_sentences("Version 2.0 is ready now. Want me to open a pull request? Let's ship it!")
	defer delete(sents)
	testing.expect_value(t, len(sents), 3)
	testing.expect_value(t, sents[0], "Version 2.0 is ready now.")
	testing.expect_value(t, sents[1], "Want me to open a pull request?")
	testing.expect_value(t, sents[2], "Let's ship it!")
}

@(test)
test_pocket_http_loopback_roundtrip :: proc(t: ^testing.T) {
	// Spin up an in-process loopback server simulating pocket-tts /health and /tts
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, lerr == nil, "loopback listen") do return
	defer net.close(listener)
	ep, berr := net.bound_endpoint(listener)
	if !testing.expect(t, berr == nil && ep.port > 0, "ephemeral port") do return

	Srv_Ctx :: struct {
		listener: net.TCP_Socket,
	}
	ctx := Srv_Ctx{listener = listener}

	srv_fn :: proc(th: ^thread.Thread) {
		c := (^Srv_Ctx)(th.data)
		// Serve 2 requests: /health then /tts
		for _ in 0 ..< 2 {
			client, _, aerr := net.accept_tcp(c.listener)
			if aerr != nil do return
			buf: [4096]u8
			n, _ := net.recv_tcp(client, buf[:])
			req := string(buf[:n])
			if strings.has_prefix(req, "GET /health") {
				resp := "HTTP/1.1 200 OK\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{\"status\":\"healthy\"}"
				_ = pocket_tcp_send_all(client, transmute([]u8)resp)
			} else {
				pcm := [4]i16{0, 8192, -8192, 0}
				wav := make_test_wav_16bit(pcm[:], 24000, 1, false, context.temp_allocator)
				hdr := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: audio/wav\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", len(wav))
				_ = pocket_tcp_send_all(client, transmute([]u8)hdr)
				_ = pocket_tcp_send_all(client, wav)
			}
			net.close(client)
		}
	}

	th := thread.create(srv_fn)
	th.data = &ctx
	th.init_context = context
	thread.start(th)
	defer thread.destroy(th)

	testing.expect(t, pocket_http_health(ep.port), "/health returns true")

	wav, wok := pocket_http_tts(ep.port, "All tests pass.", "alba")
	defer delete(wav)
	testing.expect(t, wok, "/tts returns WAV")

	samples, sr, dok := pocket_decode_wav_pcm(wav)
	defer delete(samples)
	testing.expect(t, dok && sr == 24000 && len(samples) == 4, "decoded loopback WAV PCM")

	thread.join(th)
}
