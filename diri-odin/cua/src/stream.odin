package cua

import "core:crypto"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED LIVE WINDOW & HEADLESS TAB STREAMER (`cua_stream`)
//
// Two-tier live streaming architecture across macOS, Linux, and Windows:
//   - Tier 1 (`reflex_h264`): On Apple Silicon macOS when `diri-reflex` is live,
//     desktop windows (`win:`), mirrored iPhones (`mirror:`), and extension
//     browser windows delegate to `diri-reflex`'s hardware VideoToolbox H.264
//     WebSocket streamer (<1 ms/frame, 0 KB/s idle) over `~/.diri-odin/reflex.sock`.
//   - Tier 2 (`cdp_mjpeg`): Isolated headless CDP browser tabs (`tab:`) run an
//     in-process, zero-dependency HTTP + RFC 6455 WebSocket server with
//     diff-skipped CDP JPEG frames (0 KB/s when static) and interactive
//     touch/click/scroll/type forwarding — works on macOS (even locked), Linux,
//     and Windows.
//
// ── Compact WebSocket Wire Protocol (for Web Viewer & Diri iOS Swift App) ───
//
// Authentication:
//   Every HTTP and WebSocket request MUST carry the per-stream 32-hex-char
//   cryptographic bearer token as `?token=<hex>` or `Authorization: Bearer <hex>`.
//   Missing or invalid tokens receive HTTP 401 Unauthorized.
//
// Binary frames (server -> client, unmasked):
//   Byte 0 = frame kind tag:
//     0x01  H.264 AVCC access unit (`reflex_h264`, direct AVSampleBufferDisplayLayer):
//           [0x01] [u64be pts_us] [u8 flags: bit0=keyframe] [AVCC 4-byte-len NALUs...]
//     0x02  H.264 codec configuration record (`avcC` SPS/PPS extradata):
//           [0x02] [avcC bytes...]
//     0x04  JPEG frame (`cdp_mjpeg`, diff-skipped when unchanged => 0 KB/s idle):
//           [0x04] [raw JPEG bytes...]
//
// Text frames (JSON):
//   Server -> client stats:
//     {"type":"stats","backend":"reflex_h264"|"cdp_mjpeg","codec":"h264"|"jpeg",
//      "width":1280,"height":900,"fps":15.0,"frames_sent":42,"idle":false,"interactive":true}
//   Client -> server input events (ignored unless stream `interactive == true`):
//     {"type":"click","x":0.5,"y":0.5,"button":"left"|"right","double":false}
//     {"type":"mousedown"|"mouseup"|"mousemove","x":0.5,"y":0.5,"button":"left"}
//     {"type":"scroll","x":0.5,"y":0.5,"dx":0,"dy":120}
//     {"type":"type","text":"hello"}
//     {"type":"key","key":"Enter","mods":0}
//     {"type":"ping"}  ->  server replies {"type":"pong"}
// ═════════════════════════════════════════════════════════════════════════════

STREAM_WS_RFC6455_GUID :: "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
STREAM_MAX_ACTIVE      :: 16
STREAM_MAX_CLIENTS     :: 8
STREAM_DEFAULT_FPS     :: 15
STREAM_DEFAULT_WIDTH   :: 1280
STREAM_DEFAULT_BITRATE :: 2500

Stream_Backend :: enum u8 {
	Cdp_Mjpeg   = 0,
	Reflex_H264 = 1,
}

stream_backend_str :: proc(b: Stream_Backend) -> string {
	switch b {
	case .Cdp_Mjpeg:   return "cdp_mjpeg"
	case .Reflex_H264: return "reflex_h264"
	}
	return "cdp_mjpeg"
}

Stream_Ip_Class :: enum u8 {
	Unknown   = 0,
	Loopback  = 1,
	Lan       = 2,
	Tailscale = 3,
	Public    = 4,
}

Stream_Discovered_Urls :: struct {
	loopback_ip:   string,
	lan_ip:        string,
	tailscale_ip:  string,
	url:           string,
	lan_url:       string,
	tailscale_url: string,
	ws_url:        string,
}

Stream_Ws_Client :: struct {
	sock:           net.TCP_Socket,
	rx_buf:         [dynamic]u8,
	needs_keyframe: bool,
	alive:          bool,
}

Stream_Shm_Client :: struct {
	fd:             i32,
	needs_keyframe: bool,
	alive:          bool,
}

Live_Stream :: struct {
	id:              string,
	surface:         string,
	backend:         Stream_Backend,
	codec:           string,
	bind:            string,
	port:            int,
	token:           string,
	url:             string,
	lan_url:         string,
	tailscale_url:   string,
	ws_url:          string,
	width:           int,
	height:          int,
	max_fps:         int,
	max_width:       int,
	bitrate_kbps:    int,
	interactive:     bool,

	// Tier 1 (Reflex) metadata
	reflex_stream_id: string,
	window_id:        u32,
	encode_ms:        f32,
	first_idr_ms:     f32,

	// Tier 2 (CDP) runtime state
	tab_ws_url:      string,
	listener:        net.TCP_Socket,
	listener_open:   bool,
	worker:          ^thread.Thread,
	stop_flag:       bool, // accessed atomically

	// Lock-free 8-slot seqlock shared-memory frame ring + local Unix control lane
	shm_ring:        Shm_Frame_Ring,
	shm_listen_fd:   i32,
	shm_sock_path:   string,

	// Runtime stats (guarded by stat_mu or atomics)
	stat_mu:         sync.Mutex,
	ready:           bool,
	active:          bool,
	clients_count:   int,
	frames_sent:     u64,
	bytes_sent:      u64,
	current_fps:     f32,
	idle:            bool,
}

@(private = "file")
g_stream_mu: sync.Mutex

@(private = "file")
g_streams: [dynamic]^Live_Stream

@(private = "file")
g_stream_seq: u64

// ── Cryptographic Token & HTTP Auth ──────────────────────────────────────────

// Generates a cryptographic random 32-hex-char (128-bit) per-stream bearer token.
stream_generate_token :: proc(allocator := context.allocator) -> string {
	hex := "0123456789abcdef"
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	out := make([]u8, 32, allocator)
	for b, i in raw {
		out[i * 2 + 0] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 0x0F]
	}
	return string(out)
}

stream_tokens_match :: proc(expected, got: string) -> bool {
	if len(expected) == 0 || len(got) == 0 do return false
	return crypto.compare_constant_time(transmute([]u8)expected, transmute([]u8)got) == 1
}

// Extracts bearer token from query string (`?token=...`) or `Authorization: Bearer ...` header.
stream_extract_token_from_http :: proc(req: string, allocator := context.temp_allocator) -> string {
	if len(req) == 0 do return ""

	// 1. Request line query parameter: `GET /ws?token=<hex> HTTP/1.1`
	line_end := strings.index(req, "\r\n")
	if line_end < 0 do line_end = strings.index_byte(req, '\n')
	req_line := line_end >= 0 ? req[:line_end] : req
	if sp1 := strings.index_byte(req_line, ' '); sp1 >= 0 {
		rest := req_line[sp1 + 1:]
		if sp2 := strings.index_byte(rest, ' '); sp2 >= 0 do rest = rest[:sp2]
		if q := strings.index_byte(rest, '?'); q >= 0 {
			query := rest[q + 1:]
			if hash_i := strings.index_byte(query, '#'); hash_i >= 0 do query = query[:hash_i]
			for pair in strings.split(query, "&", context.temp_allocator) {
				if eq := strings.index_byte(pair, '='); eq > 0 {
					k := pair[:eq]
					v := strings.trim_space(pair[eq + 1:])
					if k == "token" && len(v) > 0 {
						return strings.clone(v, allocator)
					}
				}
			}
		}
	}

	// 2. Authorization: Bearer <token>
	hdr_part := req
	if sep := strings.index(req, "\r\n\r\n"); sep >= 0 do hdr_part = req[:sep]
	it := hdr_part
	for line in strings.split_lines_iterator(&it) {
		colon := strings.index_byte(line, ':')
		if colon <= 0 do continue
		name := strings.trim_space(line[:colon])
		if !strings.equal_fold(name, "authorization") do continue
		val := strings.trim_space(line[colon + 1:])
		if len(val) > 7 && strings.equal_fold(val[:7], "bearer ") {
			tok := strings.trim_space(val[7:])
			if len(tok) > 0 do return strings.clone(tok, allocator)
		}
	}
	return ""
}

stream_check_http_auth :: proc(req: string, expected_token: string) -> bool {
	if len(expected_token) == 0 do return false
	got := stream_extract_token_from_http(req, context.temp_allocator)
	return stream_tokens_match(expected_token, got)
}

// ── RFC 6455 WebSocket Accept Key ────────────────────────────────────────────

// Computes RFC 6455 §4.2.2 `Sec-WebSocket-Accept = Base64(SHA1(key + GUID))`.
stream_ws_accept_key :: proc(sec_websocket_key: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(sec_websocket_key)
	combined := strings.concatenate({trimmed, STREAM_WS_RFC6455_GUID}, context.temp_allocator)

	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]u8)combined)
	digest: [sha1.DIGEST_SIZE]u8
	sha1.final(&ctx, digest[:])
	return base64.encode(digest[:], allocator = allocator)
}

@(private = "file")
stream_http_header :: proc(req: string, header_name: string, allocator := context.temp_allocator) -> string {
	hdr_part := req
	if sep := strings.index(req, "\r\n\r\n"); sep >= 0 do hdr_part = req[:sep]
	it := hdr_part
	for line in strings.split_lines_iterator(&it) {
		colon := strings.index_byte(line, ':')
		if colon <= 0 do continue
		if strings.equal_fold(strings.trim_space(line[:colon]), header_name) {
			return strings.clone(strings.trim_space(line[colon + 1:]), allocator)
		}
	}
	return ""
}

@(private = "file")
stream_http_path :: proc(req: string, allocator := context.temp_allocator) -> string {
	line_end := strings.index(req, "\r\n")
	if line_end < 0 do line_end = strings.index_byte(req, '\n')
	req_line := line_end >= 0 ? req[:line_end] : req
	sp1 := strings.index_byte(req_line, ' ')
	if sp1 < 0 do return ""
	rest := req_line[sp1 + 1:]
	if sp2 := strings.index_byte(rest, ' '); sp2 >= 0 do rest = rest[:sp2]
	if q := strings.index_byte(rest, '?'); q >= 0 do rest = rest[:q]
	return strings.clone(rest, allocator)
}

// ── IP Classification & Auto-Discovery (Loopback / LAN / Tailscale) ──────────

stream_classify_ipv4 :: proc(a, b, c, d: u8) -> Stream_Ip_Class {
	_ = c
	_ = d
	if a == 127 do return .Loopback
	// Tailscale / CGNAT range: 100.64.0.0/10 (100.64.0.0 .. 100.127.255.255)
	if a == 100 && (b & 0xC0) == 64 do return .Tailscale
	// RFC 1918 private LAN ranges
	if a == 192 && b == 168 do return .Lan
	if a == 10 do return .Lan
	if a == 172 && b >= 16 && b <= 31 do return .Lan
	// Unspecified / link-local APIPA
	if a == 0 || (a == 169 && b == 254) do return .Unknown
	return .Public
}

stream_classify_ip_string :: proc(ip: string) -> Stream_Ip_Class {
	s := strings.trim_space(ip)
	if len(s) == 0 do return .Unknown
	if s == "::1" || s == "localhost" do return .Loopback

	parts := strings.split(s, ".", context.temp_allocator)
	if len(parts) != 4 do return .Unknown
	octs: [4]u8
	for i in 0 ..< 4 {
		v, ok := strconv.parse_int(parts[i])
		if !ok || v < 0 || v > 255 do return .Unknown
		octs[i] = u8(v)
	}
	return stream_classify_ipv4(octs[0], octs[1], octs[2], octs[3])
}

// Enumerates active host IPv4 interfaces via `core:net` (POSIX getifaddrs on
// macOS/Linux, GetAdaptersAddresses on Windows) and picks the best LAN and
// Tailscale (`100.64.0.0/10`) addresses.
stream_discover_local_ips :: proc(allocator := context.temp_allocator) -> (lan_ip: string, tailscale_ip: string) {
	ifaces, err := net.enumerate_interfaces(context.temp_allocator)
	if err != nil do return "", ""
	defer net.destroy_interfaces(ifaces, context.temp_allocator)

	best_lan := ""
	best_lan_score := -1
	best_ts := ""
	best_ts_score := -1

	for iface in ifaces {
		if iface.link.state != {} && !(.Up in iface.link.state) do continue
		name_l := strings.to_lower(iface.adapter_name, context.temp_allocator)
		friendly_l := strings.to_lower(iface.friendly_name, context.temp_allocator)
		if strings.has_prefix(name_l, "lo") || strings.has_prefix(name_l, "bridge") || strings.has_prefix(name_l, "docker") || strings.has_prefix(name_l, "veth") {
			continue
		}
		for lease in iface.unicast {
			addr, is_v4 := lease.address.(net.IP4_Address)
			if !is_v4 do continue
			a, b, c, d := addr[0], addr[1], addr[2], addr[3]
			cls := stream_classify_ipv4(a, b, c, d)
			if cls == .Lan {
				score := 10
				if a == 192 && b == 168 do score += 30
				else if a == 10 do score += 20
				else do score += 10
				if name_l == "en0" || name_l == "wlan0" || name_l == "eth0" || strings.contains(friendly_l, "wi-fi") {
					score += 40
				} else if strings.has_prefix(name_l, "en") || strings.has_prefix(name_l, "wl") {
					score += 20
				}
				if score > best_lan_score {
					best_lan_score = score
					best_lan = fmt.tprintf("%d.%d.%d.%d", a, b, c, d)
				}
			} else if cls == .Tailscale {
				score := 10
				if strings.has_prefix(name_l, "utun") || strings.contains(name_l, "tailscale") || strings.contains(friendly_l, "tailscale") {
					score += 40
				}
				if score > best_ts_score {
					best_ts_score = score
					best_ts = fmt.tprintf("%d.%d.%d.%d", a, b, c, d)
				}
			}
		}
	}

	if len(best_lan) > 0 do lan_ip = strings.clone(best_lan, allocator)
	if len(best_ts) > 0 do tailscale_ip = strings.clone(best_ts, allocator)
	return
}

// Pure URL builder from discovered IPs so URL composition is unit-testable without OS state.
stream_build_discovered_urls :: proc(
	port: int,
	token: string,
	bind: string,
	lan_ip: string,
	tailscale_ip: string,
	allocator := context.temp_allocator,
) -> Stream_Discovered_Urls {
	out: Stream_Discovered_Urls
	out.loopback_ip = strings.clone("127.0.0.1", allocator)
	out.lan_ip = strings.clone(lan_ip, allocator)
	out.tailscale_ip = strings.clone(tailscale_ip, allocator)

	is_lan_bind := strings.equal_fold(strings.trim_space(bind), "lan") || strings.trim_space(bind) == "0.0.0.0"
	q := len(token) > 0 ? fmt.tprintf("?token=%s", token) : ""

	if is_lan_bind {
		if len(lan_ip) > 0 {
			out.lan_url = fmt.aprintf("http://%s:%d/%s", lan_ip, port, q, allocator = allocator)
		} else {
			out.lan_url = strings.clone("", allocator)
		}
		if len(tailscale_ip) > 0 {
			out.tailscale_url = fmt.aprintf("http://%s:%d/%s", tailscale_ip, port, q, allocator = allocator)
		} else {
			out.tailscale_url = strings.clone("", allocator)
		}
		primary := len(lan_ip) > 0 ? lan_ip : (len(tailscale_ip) > 0 ? tailscale_ip : "127.0.0.1")
		out.url = fmt.aprintf("http://%s:%d/%s", primary, port, q, allocator = allocator)
		out.ws_url = fmt.aprintf("ws://%s:%d/ws%s", primary, port, q, allocator = allocator)
	} else {
		out.lan_url = strings.clone("", allocator)
		out.tailscale_url = strings.clone("", allocator)
		out.url = fmt.aprintf("http://127.0.0.1:%d/%s", port, q, allocator = allocator)
		out.ws_url = fmt.aprintf("ws://127.0.0.1:%d/ws%s", port, q, allocator = allocator)
	}
	return out
}

stream_discover_urls :: proc(
	port: int,
	token: string,
	bind: string,
	allocator := context.temp_allocator,
) -> Stream_Discovered_Urls {
	lan_ip, ts_ip := stream_discover_local_ips(context.temp_allocator)
	return stream_build_discovered_urls(port, token, bind, lan_ip, ts_ip, allocator)
}

// ── Mobile-First Dark Viewer HTML (Anti-Slop Compliant) ──────────────────────

stream_viewer_html :: proc(
	surface: string,
	token: string,
	interactive: bool,
	allocator := context.temp_allocator,
) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="theme-color" content="#0a0b0d">
<title>`)
	stream_write_html_escaped(&sb, surface)
	strings.write_string(&sb, `</title>
<style>
*{box-sizing:border-box;margin:0;padding:0}
html,body{height:100%;width:100%;background:#0a0b0d;color:#eceef2;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",sans-serif;overflow:hidden;-webkit-user-select:none;user-select:none}
.wrap{display:flex;flex-direction:column;height:100dvh;padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left)}
.bar{display:flex;align-items:center;justify-content:space-between;gap:12px;height:40px;padding:0 12px;background:#121418;border-bottom:1px solid #22252c;font-size:13px;flex-shrink:0}
.lhs{display:flex;align-items:center;gap:8px;min-width:0}
.dot{width:7px;height:7px;border-radius:50%;background:#6b7280;flex-shrink:0}
.dot.ok{background:#22c55e}
.dot.err{background:#ef4444}
.title{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:500;color:#eceef2}
.rhs{display:flex;align-items:center;gap:10px;color:#8a909e;font-size:12px;font-variant-numeric:tabular-nums;flex-shrink:0}
.btn{background:#1b1e25;color:#eceef2;border:1px solid #2b303a;border-radius:6px;padding:4px 9px;font-size:12px;cursor:pointer}
.btn:active{background:#252a33}
.stage{position:relative;flex:1;display:flex;align-items:center;justify-content:center;overflow:hidden;background:#0a0b0d}
canvas{display:block;max-width:100%;max-height:100%;touch-action:none;outline:none}
.kbd{display:none;gap:8px;padding:8px 12px;background:#121418;border-top:1px solid #22252c;flex-shrink:0}
.kbd.open{display:flex}
.kbd input{flex:1;background:#0a0b0d;color:#eceef2;border:1px solid #2b303a;border-radius:6px;padding:7px 10px;font-size:16px;outline:none}
.kbd input:focus{border-color:#4b5563}
</style>
</head>
<body>
<div class="wrap">
  <div class="bar">
    <div class="lhs">
      <span id="dot" class="dot"></span>
      <span class="title">`)
	stream_write_html_escaped(&sb, surface)
	strings.write_string(&sb, `</span>
    </div>
    <div class="rhs">
      <span id="meta">Connecting</span>`)
	if interactive {
		strings.write_string(&sb, `<button id="kbdBtn" class="btn" type="button">Keyboard</button>`)
	}
	strings.write_string(&sb, `
    </div>
  </div>
  <div class="stage">
    <canvas id="cv" tabindex="0"></canvas>
  </div>`)
	if interactive {
		strings.write_string(&sb, `
  <div id="kbd" class="kbd">
    <input id="txt" type="text" placeholder="Type text..." autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false">
    <button id="sendBtn" class="btn" type="button">Send</button>
    <button id="enterBtn" class="btn" type="button">Enter</button>
    <button id="bsBtn" class="btn" type="button">Del</button>
  </div>`)
	}
	strings.write_string(&sb, `
</div>
<script>
(()=>{
const TOKEN=`)
	write_json_string(&sb, token)
	fmt.sbprintf(&sb, `;const INTERACTIVE=%s;`, interactive ? "true" : "false")
	strings.write_string(&sb, `
const cv=document.getElementById('cv'),ctx=cv.getContext('2d'),dot=document.getElementById('dot'),meta=document.getElementById('meta');
let ws=null,fw=0,fh=0,vdec=null,frames=0,lastTick=performance.now(),fps=0,touchY=null,moved=false;
const proto=location.protocol==='https:'?'wss:':'ws:';
function setState(st,cls){meta.textContent=st;dot.className='dot'+(cls?' '+cls:'');}
function drawBmp(bmp){
  if(cv.width!==bmp.width||cv.height!==bmp.height){cv.width=bmp.width;cv.height=bmp.height;fw=bmp.width;fh=bmp.height;}
  ctx.drawImage(bmp,0,0);
  if(bmp.close)bmp.close();
  frames++;
  const now=performance.now();
  if(now-lastTick>=1000){fps=Math.round(frames*1000/(now-lastTick));frames=0;lastTick=now;}
  setState((fw||0)+'x'+(fh||0)+(fps?' · '+fps+' fps':''),'ok');
}
async function handleJpeg(buf){
  const blob=new Blob([buf],{type:'image/jpeg'});
  if(window.createImageBitmap){try{drawBmp(await createImageBitmap(blob));return;}catch(_){}}
  const u=URL.createObjectURL(blob),im=new Image();
  im.onload=()=>{drawBmp(im);URL.revokeObjectURL(u);};
  im.onerror=()=>URL.revokeObjectURL(u);
  im.src=u;
}
function handleAvcc(desc){
  if(!('VideoDecoder' in window))return;
  try{
    if(vdec)vdec.close();
    vdec=new VideoDecoder({output:f=>{drawBmp(f);},error:()=>{}});
    vdec.configure({codec:'avc1.42E01F',description:desc,optimizeForLatency:true});
  }catch(_){}
}
function handleH264(bytes){
  if(!vdec||vdec.state!=='configured'||bytes.length<10)return;
  const dv=new DataView(bytes.buffer,bytes.byteOffset,bytes.byteLength);
  const pts=Number(dv.getBigUint64(1,false));
  const key=(bytes[9]&1)!==0;
  try{vdec.decode(new EncodedVideoChunk({type:key?'key':'delta',timestamp:pts,data:bytes.subarray(10)}));}catch(_){}
}
function connect(){
  setState('Connecting','');
  ws=new WebSocket(proto+'//'+location.host+'/ws?token='+encodeURIComponent(TOKEN));
  ws.binaryType='arraybuffer';
  ws.onopen=()=>setState('Connected','ok');
  ws.onclose=()=>{setState('Disconnected','err');setTimeout(connect,1500);};
  ws.onerror=()=>setState('Error','err');
  ws.onmessage=ev=>{
    if(typeof ev.data==='string'){
      try{const m=JSON.parse(ev.data);if(m.type==='stats'&&m.width&&m.height){fw=m.width;fh=m.height;setState(fw+'x'+fh,'ok');}}catch(_){}
      return;
    }
    const u8=new Uint8Array(ev.data);
    if(!u8.length)return;
    if(u8[0]===4)handleJpeg(u8.subarray(1));
    else if(u8[0]===2)handleAvcc(u8.subarray(1));
    else if(u8[0]===1)handleH264(u8);
  };
}
function sendEv(o){if(INTERACTIVE&&ws&&ws.readyState===1)ws.send(JSON.stringify(o));}
function normPos(clientX,clientY){
  const r=cv.getBoundingClientRect();
  if(!r.width||!r.height)return null;
  const x=(clientX-r.left)/r.width,y=(clientY-r.top)/r.height;
  if(x<0||x>1||y<0||y>1)return null;
  return {x:+x.toFixed(4),y:+y.toFixed(4)};
}
if(INTERACTIVE){
  cv.addEventListener('click',e=>{
    const p=normPos(e.clientX,e.clientY);
    if(p){cv.focus();sendEv({type:'click',x:p.x,y:p.y,button:e.button===2?'right':'left',double:e.detail===2});}
  });
  cv.addEventListener('contextmenu',e=>{
    e.preventDefault();
    const p=normPos(e.clientX,e.clientY);
    if(p)sendEv({type:'click',x:p.x,y:p.y,button:'right'});
  });
  cv.addEventListener('wheel',e=>{
    e.preventDefault();
    const p=normPos(e.clientX,e.clientY)||{x:0.5,y:0.5};
    sendEv({type:'scroll',x:p.x,y:p.y,dx:Math.round(e.deltaX),dy:Math.round(e.deltaY)});
  },{passive:false});
  cv.addEventListener('touchstart',e=>{
    if(e.touches.length===1){touchY=e.touches[0].clientY;moved=false;}
  },{passive:true});
  cv.addEventListener('touchmove',e=>{
    if(e.touches.length===1&&touchY!==null){
      const dy=touchY-e.touches[0].clientY;
      if(Math.abs(dy)>6){
        moved=true;touchY=e.touches[0].clientY;
        const p=normPos(e.touches[0].clientX,e.touches[0].clientY)||{x:0.5,y:0.5};
        sendEv({type:'scroll',x:p.x,y:p.y,dx:0,dy:Math.round(dy*2)});
      }
    }
  },{passive:true});
  cv.addEventListener('touchend',e=>{
    if(!moved&&e.changedTouches.length===1){
      const t=e.changedTouches[0],p=normPos(t.clientX,t.clientY);
      if(p){e.preventDefault();sendEv({type:'click',x:p.x,y:p.y,button:'left'});}
    }
    touchY=null;
  },{passive:false});
  cv.addEventListener('keydown',e=>{
    if(e.key.length===1&&!e.metaKey&&!e.ctrlKey){sendEv({type:'type',text:e.key});e.preventDefault();}
    else{sendEv({type:'key',key:e.key,mods:(e.shiftKey?1:0)|(e.ctrlKey?2:0)|(e.altKey?4:0)|(e.metaKey?8:0)});e.preventDefault();}
  });
  const kbd=document.getElementById('kbd'),txt=document.getElementById('txt');
  document.getElementById('kbdBtn').onclick=()=>{kbd.classList.toggle('open');if(kbd.classList.contains('open'))txt.focus();};
  const flush=()=>{if(txt.value){sendEv({type:'type',text:txt.value});txt.value='';}};
  document.getElementById('sendBtn').onclick=flush;
  document.getElementById('enterBtn').onclick=()=>{flush();sendEv({type:'key',key:'Enter'});};
  document.getElementById('bsBtn').onclick=()=>sendEv({type:'key',key:'Backspace'});
  txt.addEventListener('keydown',e=>{if(e.key==='Enter'){e.preventDefault();flush();sendEv({type:'key',key:'Enter'});}});
}
connect();
})();
</script>
</body>
</html>`)
	return strings.to_string(sb)
}

@(private = "file")
stream_write_html_escaped :: proc(sb: ^strings.Builder, s: string) {
	for i := 0; i < len(s); i += 1 {
		switch s[i] {
		case '&': strings.write_string(sb, "&amp;")
		case '<': strings.write_string(sb, "&lt;")
		case '>': strings.write_string(sb, "&gt;")
		case '"': strings.write_string(sb, "&quot;")
		case:     strings.write_byte(sb, s[i])
		}
	}
}

// ── Socket Send / Frame Helpers ──────────────────────────────────────────────

@(private = "file")
stream_send_all :: proc(sock: net.TCP_Socket, data: []u8, max_wait_ms := 400) -> bool {
	if len(data) == 0 do return true
	sent := 0
	t0 := time.tick_now()
	for sent < len(data) {
		n, err := net.send_tcp(sock, data[sent:])
		if n > 0 {
			sent += n
			continue
		}
		if err == .Would_Block || err == .Interrupted {
			if int(time.duration_milliseconds(time.tick_since(t0))) >= max_wait_ms do return false
			time.sleep(2 * time.Millisecond)
			continue
		}
		return false
	}
	return true
}

@(private = "file")
stream_fnv1a64 :: proc(data: []u8) -> u64 {
	h: u64 = 14695981039346656037
	for b in data {
		h ~= u64(b)
		h *= 1099511628211
	}
	return h
}

// ── CDP Capture & Interactive Input Dispatch (Dedicated Connection) ──────────

@(private = "file")
stream_cdp_query_viewport :: proc(conn: ^Cdp_Conn) -> (w, h: int) {
	w, h = 1280, 900
	raw, ok := cdp_call(conn, "Runtime.evaluate", `{"expression":"JSON.stringify({w:window.innerWidth||1280,h:window.innerHeight||900})","returnByValue":true}`, context.temp_allocator)
	if !ok || len(raw) == 0 do return
	v, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if perr != .None do return
	root, is_o := v.(json.Object)
	if !is_o do return
	res, is_r := root["result"].(json.Object)
	if !is_r do return
	inner, is_in := res["result"].(json.Object)
	if !is_in do return
	val_s := jstr(inner, "value")
	if len(val_s) == 0 do return
	pv, perr2 := json.parse(transmute([]u8)val_s, allocator = context.temp_allocator)
	if perr2 != .None do return
	po, is_po := pv.(json.Object)
	if !is_po do return
	pw := jint(po, "w", 1280)
	ph := jint(po, "h", 900)
	if pw >= 100 && pw <= 7680 do w = pw
	if ph >= 100 && ph <= 4320 do h = ph
	return
}

@(private = "file")
stream_cdp_capture_jpeg :: proc(conn: ^Cdp_Conn, quality := 72, allocator := context.temp_allocator) -> (jpeg: []u8, ok: bool) {
	params := fmt.tprintf(`{{"format":"jpeg","quality":%d}}`, clamp(quality, 20, 95))
	raw, cok := cdp_call(conn, "Page.captureScreenshot", params, context.temp_allocator)
	if !cok || len(raw) == 0 do return nil, false

	// Fast-path extract base64 `data` string without building a giant JSON AST if possible,
	// falling back to json.parse for full safety.
	if val, perr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator); perr == .None {
		if root, is_o := val.(json.Object); is_o {
			if res, is_r := root["result"].(json.Object); is_r {
				b64 := jstr(res, "data")
				if len(b64) > 0 {
					decoded, derr := base64.decode(b64, allocator = allocator)
					if derr == nil && len(decoded) > 0 {
						return decoded, true
					}
				}
			}
		}
	}
	return nil, false
}

@(private = "file")
stream_cdp_coords :: proc(obj: json.Object, vw, vh: int) -> (px, py: f64) {
	w := f64(vw > 0 ? vw : 1280)
	h := f64(vh > 0 ? vh : 900)
	_, has_px := obj["px"]
	_, has_py := obj["py"]
	if has_px || has_py {
		px = clamp(f64(jf32(obj, "px", 0)), 0, w)
		py = clamp(f64(jf32(obj, "py", 0)), 0, h)
		return
	}
	x := f64(jf32(obj, "x", 0.5))
	y := f64(jf32(obj, "y", 0.5))
	if x <= 1.0 && y <= 1.0 && x >= 0.0 && y >= 0.0 {
		px = x * w
		py = y * h
	} else {
		px = clamp(x, 0, w)
		py = clamp(y, 0, h)
	}
	return
}

@(private = "file")
stream_cdp_key_vk :: proc(key: string) -> (code: string, vk: int, text: string) {
	switch key {
	case "Enter", "Return":   return "Enter", 13, "\r"
	case "Tab":               return "Tab", 9, ""
	case "Backspace":         return "Backspace", 8, ""
	case "Escape", "Esc":     return "Escape", 27, ""
	case "Delete":            return "Delete", 46, ""
	case "ArrowUp":           return "ArrowUp", 38, ""
	case "ArrowDown":         return "ArrowDown", 40, ""
	case "ArrowLeft":         return "ArrowLeft", 37, ""
	case "ArrowRight":        return "ArrowRight", 39, ""
	case "Home":              return "Home", 36, ""
	case "End":               return "End", 35, ""
	case "PageUp":            return "PageUp", 33, ""
	case "PageDown":          return "PageDown", 34, ""
	case " ", "Space":        return "Space", 32, " "
	}
	if len(key) == 1 {
		c := key[0]
		if c >= 'a' && c <= 'z' do return fmt.tprintf("Key%c", c - 32), int(c - 32), key
		if c >= 'A' && c <= 'Z' do return fmt.tprintf("Key%c", c), int(c), key
		if c >= '0' && c <= '9' do return fmt.tprintf("Digit%c", c), int(c), key
		return "", int(c), key
	}
	return key, 0, ""
}

@(private = "file")
stream_cdp_handle_input_json :: proc(conn: ^Cdp_Conn, st: ^Live_Stream, payload: []u8) -> (did_input: bool) {
	if conn == nil || !conn.open || st == nil || len(payload) == 0 do return false
	val, perr := json.parse(payload, allocator = context.temp_allocator)
	if perr != .None do return false
	obj, is_o := val.(json.Object)
	if !is_o do return false

	ev_type := strings.to_lower(strings.trim_space(jstr(obj, "type")), context.temp_allocator)
	if !st.interactive do return false

	vw := st.width > 0 ? st.width : 1280
	vh := st.height > 0 ? st.height : 900

	switch ev_type {
	case "click":
		x, y := stream_cdp_coords(obj, vw, vh)
		btn := strings.to_lower(jstr(obj, "button", "left"), context.temp_allocator)
		if btn != "right" && btn != "middle" do btn = "left"
		clicks := jbool(obj, "double", false) ? 2 : 1
		_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f}}`, x, y), context.temp_allocator)
		for c := 1; c <= clicks; c += 1 {
			_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mousePressed","x":%.1f,"y":%.1f,"button":"%s","buttons":1,"clickCount":%d}}`, x, y, btn, c), context.temp_allocator)
			_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseReleased","x":%.1f,"y":%.1f,"button":"%s","clickCount":%d}}`, x, y, btn, c), context.temp_allocator)
		}
		return true

	case "mousedown":
		x, y := stream_cdp_coords(obj, vw, vh)
		btn := strings.to_lower(jstr(obj, "button", "left"), context.temp_allocator)
		if btn != "right" && btn != "middle" do btn = "left"
		_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mousePressed","x":%.1f,"y":%.1f,"button":"%s","buttons":1,"clickCount":1}}`, x, y, btn), context.temp_allocator)
		return true

	case "mouseup":
		x, y := stream_cdp_coords(obj, vw, vh)
		btn := strings.to_lower(jstr(obj, "button", "left"), context.temp_allocator)
		if btn != "right" && btn != "middle" do btn = "left"
		_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseReleased","x":%.1f,"y":%.1f,"button":"%s","clickCount":1}}`, x, y, btn), context.temp_allocator)
		return true

	case "mousemove":
		x, y := stream_cdp_coords(obj, vw, vh)
		_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseMoved","x":%.1f,"y":%.1f}}`, x, y), context.temp_allocator)
		return true

	case "scroll":
		x, y := stream_cdp_coords(obj, vw, vh)
		dx := jf32(obj, "dx", 0)
		dy := jf32(obj, "dy", 120)
		_, _ = cdp_call(conn, "Input.dispatchMouseEvent", fmt.tprintf(`{{"type":"mouseWheel","x":%.1f,"y":%.1f,"deltaX":%.1f,"deltaY":%.1f}}`, x, y, dx, dy), context.temp_allocator)
		return true

	case "type":
		txt := jstr(obj, "text")
		if len(txt) > 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"text":`)
			write_json_string(&sb, txt)
			strings.write_byte(&sb, '}')
			_, _ = cdp_call(conn, "Input.insertText", strings.to_string(sb), context.temp_allocator)
			return true
		}

	case "key":
		key := jstr(obj, "key")
		if len(key) > 0 {
			code, vk, ktext := stream_cdp_key_vk(key)
			mods := jint(obj, "mods", 0)
			// Map our mods (1 shift, 2 ctrl, 4 alt, 8 cmd) to CDP modifiers (1 alt, 2 ctrl, 4 meta, 8 shift)
			cdp_mods := 0
			if (mods & 1) != 0 do cdp_mods |= 8
			if (mods & 2) != 0 do cdp_mods |= 2
			if (mods & 4) != 0 do cdp_mods |= 1
			if (mods & 8) != 0 do cdp_mods |= 4

			down_sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&down_sb, `{"type":"`)
			strings.write_string(&down_sb, len(ktext) > 0 ? "keyDown" : "rawKeyDown")
			strings.write_string(&down_sb, `","key":`)
			write_json_string(&down_sb, key)
			if len(code) > 0 {
				strings.write_string(&down_sb, `,"code":`)
				write_json_string(&down_sb, code)
			}
			if vk > 0 do fmt.sbprintf(&down_sb, `,"windowsVirtualKeyCode":%d,"nativeVirtualKeyCode":%d`, vk, vk)
			if len(ktext) > 0 {
				strings.write_string(&down_sb, `,"text":`)
				write_json_string(&down_sb, ktext)
			}
			if cdp_mods > 0 do fmt.sbprintf(&down_sb, `,"modifiers":%d`, cdp_mods)
			strings.write_byte(&down_sb, '}')
			_, _ = cdp_call(conn, "Input.dispatchKeyEvent", strings.to_string(down_sb), context.temp_allocator)

			up_sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&up_sb, `{"type":"keyUp","key":`)
			write_json_string(&up_sb, key)
			if len(code) > 0 {
				strings.write_string(&up_sb, `,"code":`)
				write_json_string(&up_sb, code)
			}
			if vk > 0 do fmt.sbprintf(&up_sb, `,"windowsVirtualKeyCode":%d,"nativeVirtualKeyCode":%d`, vk, vk)
			if cdp_mods > 0 do fmt.sbprintf(&up_sb, `,"modifiers":%d`, cdp_mods)
			strings.write_byte(&up_sb, '}')
			_, _ = cdp_call(conn, "Input.dispatchKeyEvent", strings.to_string(up_sb), context.temp_allocator)
			return true
		}
	}
	return false
}

// ── Tier 2: Headless CDP HTTP + RFC 6455 WebSocket Server Loop ───────────────

@(private = "file")
stream_stats_json_frame :: proc(st: ^Live_Stream, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&st.stat_mu)
	w := st.width
	h := st.height
	fps := st.current_fps
	frames := st.frames_sent
	idle := st.idle
	sync.mutex_unlock(&st.stat_mu)

	return fmt.aprintf(
		`{{"type":"stats","backend":"%s","codec":"%s","width":%d,"height":%d,"fps":%.1f,"frames_sent":%d,"idle":%s,"interactive":%s}}`,
		stream_backend_str(st.backend),
		st.codec,
		w, h, fps, frames,
		idle ? "true" : "false",
		st.interactive ? "true" : "false",
		allocator = allocator,
	)
}

@(private = "file")
stream_send_http_simple :: proc(sock: net.TCP_Socket, status_line, content_type, body: string) {
	hdr := fmt.tprintf(
		"HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
		status_line, content_type, len(body),
	)
	_ = stream_send_all(sock, transmute([]u8)hdr, 400)
	if len(body) > 0 {
		_ = stream_send_all(sock, transmute([]u8)body, 800)
	}
}

@(private = "file")
stream_cdp_thread_proc :: proc(st: ^Live_Stream) {
	defer {
		sync.mutex_lock(&st.stat_mu)
		st.active = false
		st.clients_count = 0
		sync.mutex_unlock(&st.stat_mu)
		free_all(context.temp_allocator)
	}

	cdp_conn, cdp_ok := cdp_connect(st.tab_ws_url, 3000)
	if !cdp_ok {
		return
	}
	defer cdp_close(&cdp_conn)

	vw, vh := stream_cdp_query_viewport(&cdp_conn)
	sync.mutex_lock(&st.stat_mu)
	st.width = vw
	st.height = vh
	st.ready = true
	st.active = true
	sync.mutex_unlock(&st.stat_mu)

	clients := make([dynamic]Stream_Ws_Client, 0, STREAM_MAX_CLIENTS)
	shm_clients := make([dynamic]Stream_Shm_Client, 0, STREAM_MAX_CLIENTS)
	defer {
		close_frame := ws_encode_frame(.Close, nil, mask = false, allocator = context.temp_allocator)
		for &cl in clients {
			if cl.alive {
				_ = stream_send_all(cl.sock, close_frame, 100)
				net.close(cl.sock)
			}
			delete(cl.rx_buf)
		}
		delete(clients)
		for &sc in shm_clients {
			if sc.fd >= 0 do shm_ctrl_close_fd(sc.fd)
		}
		delete(shm_clients)
	}

	last_jpeg := make([dynamic]u8, 0, 65536)
	defer delete(last_jpeg)
	last_hash: u64 = 0
	has_last_frame := false
	last_shm_desc: Shm_Frame_Desc
	has_last_shm_desc := false

	eff_fps := clamp(st.max_fps > 0 ? st.max_fps : STREAM_DEFAULT_FPS, 1, 30)
	frame_interval_ms := max(33, 1000 / eff_fps)
	last_capture := time.tick_now()
	force_capture := true

	fps_window_start := time.tick_now()
	fps_window_frames: u64 = 0

	for !sync.atomic_load(&st.stop_flag) {
		free_all(context.temp_allocator)

		// 1. Accept incoming HTTP / WebSocket connections (non-blocking).
		for {
			csock, _, aerr := net.accept_tcp(st.listener)
			if aerr != nil do break

			// Read HTTP request headers with short blocking timeout.
			_ = net.set_blocking(csock, true)
			_ = net.set_option(csock, .Receive_Timeout, 300 * time.Millisecond)
			_ = net.set_option(csock, .Send_Timeout, 500 * time.Millisecond)
			_ = net.set_option(csock, .TCP_Nodelay, true)

			req_buf := make([dynamic]u8, 0, 2048, context.temp_allocator)
			tmp: [2048]u8
			for len(req_buf) < 16384 {
				n, rerr := net.recv_tcp(csock, tmp[:])
				if n > 0 {
					append(&req_buf, ..tmp[:n])
					if strings.contains(string(req_buf[:]), "\r\n\r\n") do break
				}
				if rerr != nil || n <= 0 do break
			}

			req_str := string(req_buf[:])
			if len(req_str) == 0 {
				net.close(csock)
				continue
			}

			// Enforce cryptographic bearer token on every request.
			if !stream_check_http_auth(req_str, st.token) {
				stream_send_http_simple(csock, "401 Unauthorized", "text/plain; charset=utf-8", "Unauthorized")
				net.close(csock)
				continue
			}

			upgrade := stream_http_header(req_str, "Upgrade", context.temp_allocator)
			ws_key := stream_http_header(req_str, "Sec-WebSocket-Key", context.temp_allocator)
			if strings.equal_fold(upgrade, "websocket") && len(ws_key) > 0 {
				if len(clients) >= STREAM_MAX_CLIENTS {
					stream_send_http_simple(csock, "503 Service Unavailable", "text/plain; charset=utf-8", "Too many viewers")
					net.close(csock)
					continue
				}
				accept := stream_ws_accept_key(ws_key, context.temp_allocator)
				hs := fmt.tprintf(
					"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
					accept,
				)
				if !stream_send_all(csock, transmute([]u8)hs, 400) {
					net.close(csock)
					continue
				}
				_ = net.set_blocking(csock, false)

				// Send initial stats JSON frame immediately.
				stats_txt := stream_stats_json_frame(st, context.temp_allocator)
				stats_frame := ws_encode_frame(.Text, transmute([]u8)stats_txt, mask = false, allocator = context.temp_allocator)
				_ = stream_send_all(csock, stats_frame, 200)

				need_kf := true
				if has_last_frame && len(last_jpeg) > 0 {
					pkt := make([]u8, 1 + len(last_jpeg), context.temp_allocator)
					pkt[0] = 0x04
					copy(pkt[1:], last_jpeg[:])
					bframe := ws_encode_frame(.Binary, pkt, mask = false, allocator = context.temp_allocator)
					if stream_send_all(csock, bframe, 400) {
						need_kf = false
						sync.mutex_lock(&st.stat_mu)
						st.frames_sent += 1
						st.bytes_sent += u64(len(bframe))
						sync.mutex_unlock(&st.stat_mu)
					}
				} else {
					force_capture = true
				}

				append(&clients, Stream_Ws_Client{
					sock           = csock,
					rx_buf         = make([dynamic]u8, 0, 1024),
					needs_keyframe = need_kf,
					alive          = true,
				})
				sync.mutex_lock(&st.stat_mu)
				st.clients_count = len(clients) + len(shm_clients)
				sync.mutex_unlock(&st.stat_mu)
				continue
			}

			path := stream_http_path(req_str, context.temp_allocator)
			if path == "/" || path == "/index.html" || path == "/view" {
				html := stream_viewer_html(st.surface, st.token, st.interactive, context.temp_allocator)
				stream_send_http_simple(csock, "200 OK", "text/html; charset=utf-8", html)
			} else if path == "/status" {
				body := stream_stats_json_frame(st, context.temp_allocator)
				stream_send_http_simple(csock, "200 OK", "application/json", body)
			} else {
				stream_send_http_simple(csock, "404 Not Found", "text/plain; charset=utf-8", "Not Found")
			}
			net.close(csock)
		}

		// 2. Drain incoming WebSocket messages from connected viewers.
		any_dead := false
		for &cl in clients {
			if !cl.alive { any_dead = true; continue }
			tmp: [4096]u8
			for {
				n, rerr := net.recv_tcp(cl.sock, tmp[:])
				if n > 0 {
					append(&cl.rx_buf, ..tmp[:n])
					if len(cl.rx_buf) > 1024 * 1024 {
						cl.alive = false
						any_dead = true
						break
					}
					continue
				}
				if rerr == .Would_Block || rerr == .Timeout || rerr == .Interrupted {
					break
				}
				// Graceful EOF (n == 0, rerr == nil) or socket error
				cl.alive = false
				any_dead = true
				break
			}
			if !cl.alive do continue

			for {
				f, consumed, decoded := ws_decode_frame(cl.rx_buf[:], context.temp_allocator)
				if !decoded do break
				rem := len(cl.rx_buf) - consumed
				if rem > 0 do copy(cl.rx_buf[:rem], cl.rx_buf[consumed:])
				resize(&cl.rx_buf, rem)

				#partial switch f.opcode {
				case .Close:
					cf := ws_encode_frame(.Close, nil, mask = false, allocator = context.temp_allocator)
					_ = stream_send_all(cl.sock, cf, 100)
					cl.alive = false
					any_dead = true
				case .Ping:
					pf := ws_encode_frame(.Pong, f.payload, mask = false, allocator = context.temp_allocator)
					if !stream_send_all(cl.sock, pf, 200) {
						cl.alive = false
						any_dead = true
					}
				case .Text:
					if strings.contains(string(f.payload), `"ping"`) {
						pong := ws_encode_frame(.Text, transmute([]u8)string(`{"type":"pong"}`), mask = false, allocator = context.temp_allocator)
						_ = stream_send_all(cl.sock, pong, 200)
					} else if stream_cdp_handle_input_json(&cdp_conn, st, f.payload) {
						force_capture = true
					}
				}
				if !cl.alive do break
			}
		}

		if any_dead {
			w_idx := 0
			for i := 0; i < len(clients); i += 1 {
				if clients[i].alive {
					if w_idx != i do clients[w_idx] = clients[i]
					w_idx += 1
				} else {
					net.close(clients[i].sock)
					delete(clients[i].rx_buf)
				}
			}
			resize(&clients, w_idx)
			sync.mutex_lock(&st.stat_mu)
			st.clients_count = len(clients) + len(shm_clients)
			sync.mutex_unlock(&st.stat_mu)
		}

		// 2b. Accept local shared-memory control-lane consumers (non-blocking SCM_RIGHTS handoff).
		if st.shm_listen_fd >= 0 && st.shm_ring.valid {
			for len(shm_clients) < STREAM_MAX_CLIENTS {
				pfd, pok := shm_ctrl_accept_peer(st.shm_listen_fd, &st.shm_ring)
				if !pok do break
				need_kf := true
				if has_last_shm_desc {
					sent_ok, broken := shm_ctrl_try_send_desc(pfd, &last_shm_desc)
					if broken {
						shm_ctrl_close_fd(pfd)
						continue
					}
					if sent_ok do need_kf = false
				} else {
					force_capture = true
				}
				append(&shm_clients, Stream_Shm_Client{fd = pfd, needs_keyframe = need_kf, alive = true})
				sync.mutex_lock(&st.stat_mu)
				st.clients_count = len(clients) + len(shm_clients)
				sync.mutex_unlock(&st.stat_mu)
			}
		}

		// 3. When no viewers are attached: 0 captures, 0 KB/s, minimal idle sleep.
		if len(clients) == 0 && len(shm_clients) == 0 {
			sync.mutex_lock(&st.stat_mu)
			st.idle = true
			st.current_fps = 0
			sync.mutex_unlock(&st.stat_mu)
			time.sleep(15 * time.Millisecond)
			continue
		}

		// 4. Capture & diff-skip frames at target FPS.
		since_cap_ms := int(time.duration_milliseconds(time.tick_since(last_capture)))
		if !force_capture && since_cap_ms < frame_interval_ms {
			time.sleep(8 * time.Millisecond)
			continue
		}
		force_capture = false
		last_capture = time.tick_now()

		jpeg, jok := stream_cdp_capture_jpeg(&cdp_conn, 72, context.temp_allocator)
		if !jok || len(jpeg) == 0 {
			// Attempt one clean reconnect in case CDP hiccupped; exit if tab closed.
			cdp_close(&cdp_conn)
			if rconn, rok := cdp_connect(st.tab_ws_url, 2000); rok {
				cdp_conn = rconn
			} else {
				break
			}
			continue
		}

		h := stream_fnv1a64(jpeg)
		changed := !has_last_frame || len(jpeg) != len(last_jpeg) || h != last_hash

		if changed {
			clear(&last_jpeg)
			append(&last_jpeg, ..jpeg)
			last_hash = h
			has_last_frame = true
			if st.shm_ring.valid {
				if desc, dok := shm_ring_publish(
					&st.shm_ring,
					last_jpeg[:],
					.Jpeg,
					u16(clamp(st.width, 0, 65535)),
					u16(clamp(st.height, 0, 65535)),
					0,
					u32(st.frames_sent + 1),
				); dok {
					last_shm_desc = desc
					has_last_shm_desc = true
				}
			}
		}

		// Check if any newly connected client still needs its initial frame.
		any_needs_kf := false
		for &cl in clients {
			if cl.alive && cl.needs_keyframe { any_needs_kf = true; break }
		}
		for &sc in shm_clients {
			if sc.alive && sc.needs_keyframe { any_needs_kf = true; break }
		}

		if !changed && !any_needs_kf {
			// Strictly 0 KB/s idle when page pixels are unchanged!
			sync.mutex_lock(&st.stat_mu)
			st.idle = true
			if time.duration_milliseconds(time.tick_since(fps_window_start)) >= 1000 {
				st.current_fps = 0
				fps_window_frames = 0
				fps_window_start = time.tick_now()
			}
			sync.mutex_unlock(&st.stat_mu)
			continue
		}

		sent_any := false
		sent_bytes: u64 = 0

		// 4a. Zero-copy local shm control-lane broadcast (64-byte descriptors, non-blocking).
		if has_last_shm_desc && len(shm_clients) > 0 {
			any_shm_dead := false
			for &sc in shm_clients {
				if !sc.alive { any_shm_dead = true; continue }
				if !changed && !sc.needs_keyframe do continue
				sent_ok, broken := shm_ctrl_try_send_desc(sc.fd, &last_shm_desc)
				if broken {
					sc.alive = false
					any_shm_dead = true
				} else if sent_ok {
					sc.needs_keyframe = false
					sent_any = true
					sent_bytes += SHM_DESC_BYTES
				}
			}
			if any_shm_dead {
				w_idx := 0
				for i := 0; i < len(shm_clients); i += 1 {
					if shm_clients[i].alive {
						if w_idx != i do shm_clients[w_idx] = shm_clients[i]
						w_idx += 1
					} else if shm_clients[i].fd >= 0 {
						shm_ctrl_close_fd(shm_clients[i].fd)
					}
				}
				resize(&shm_clients, w_idx)
				sync.mutex_lock(&st.stat_mu)
				st.clients_count = len(clients) + len(shm_clients)
				sync.mutex_unlock(&st.stat_mu)
			}
		}

		// 4b. Backwards-compatible WebSocket binary 0x04 JPEG broadcast for HTTP/WS viewers.
		if len(clients) > 0 {
			pkt := make([]u8, 1 + len(last_jpeg), context.temp_allocator)
			pkt[0] = 0x04
			copy(pkt[1:], last_jpeg[:])
			bframe := ws_encode_frame(.Binary, pkt, mask = false, allocator = context.temp_allocator)

			for &cl in clients {
				if !cl.alive do continue
				if !changed && !cl.needs_keyframe do continue
				if stream_send_all(cl.sock, bframe, 500) {
					cl.needs_keyframe = false
					sent_any = true
					sent_bytes += u64(len(bframe))
				} else {
					cl.alive = false
				}
			}
		}

		if sent_any {
			fps_window_frames += 1
			win_ms := time.duration_milliseconds(time.tick_since(fps_window_start))
			sync.mutex_lock(&st.stat_mu)
			st.frames_sent += 1
			st.bytes_sent += sent_bytes
			st.idle = false
			if win_ms >= 500 {
				st.current_fps = f32(f64(fps_window_frames) * 1000.0 / win_ms)
				fps_window_frames = 0
				fps_window_start = time.tick_now()
			}
			sync.mutex_unlock(&st.stat_mu)
		}
	}
}

// ── Stream Registry, Resolution & Lifecycle ──────────────────────────────────

@(private = "file")
stream_destroy_entry :: proc(st: ^Live_Stream) {
	if st == nil do return
	sync.atomic_store(&st.stop_flag, true)
	if st.worker != nil {
		thread.join(st.worker)
		thread.destroy(st.worker)
		st.worker = nil
	}
	if st.listener_open {
		net.close(st.listener)
		st.listener_open = false
	}
	if st.shm_listen_fd >= 0 {
		shm_ctrl_close_fd(st.shm_listen_fd)
		st.shm_listen_fd = -1
	}
	if len(st.shm_sock_path) > 0 {
		cua_unlink_file(st.shm_sock_path)
		delete(st.shm_sock_path)
	}
	if st.shm_ring.valid {
		shm_ring_destroy(&st.shm_ring)
	}
	if st.backend == .Reflex_H264 && (len(st.reflex_stream_id) > 0 || st.window_id != 0) {
		_, _ = reflex_sidecar_stream_stop(st.reflex_stream_id, st.window_id)
	}
	delete(st.id)
	delete(st.surface)
	delete(st.codec)
	delete(st.bind)
	delete(st.token)
	delete(st.url)
	delete(st.lan_url)
	delete(st.tailscale_url)
	delete(st.ws_url)
	delete(st.reflex_stream_id)
	delete(st.tab_ws_url)
	free(st)
}

// Stops all active CDP and Reflex streams cleanly on `diri-cua` exit.
stream_shutdown_all :: proc() {
	sync.mutex_lock(&g_stream_mu)
	to_stop := make([dynamic]^Live_Stream, 0, len(g_streams), context.temp_allocator)
	for st in g_streams do append(&to_stop, st)
	clear(&g_streams)
	delete(g_streams)
	g_streams = nil
	sync.mutex_unlock(&g_stream_mu)

	for st in to_stop {
		stream_destroy_entry(st)
	}
}

@(private = "file")
stream_next_id :: proc(allocator := context.allocator) -> string {
	g_stream_seq += 1
	return fmt.aprintf("str-%d", g_stream_seq, allocator = allocator)
}

@(private = "file")
stream_resolve_window_id :: proc(ctx: ^Mcp_Context, surface: string) -> (wid: u32, ok: bool) {
	pref := surface_id_prefix(surface)
	if pref == "win" || pref == "mirror" {
		if colon := strings.index_byte(surface, ':'); colon > 0 {
			if v, pok := strconv.parse_int(surface[colon + 1:]); pok && v > 0 {
				return u32(v), true
			}
		}
		if ctx != nil && ctx.reg != nil {
			if info, found := registry_resolve_surface(ctx.reg, ctx.sm, surface, context.temp_allocator); found && info.window_id != 0 {
				return info.window_id, true
			}
		}
		return 0, false
	}

	// Extension browser tab: find the browser app's desktop window for Tier 1 Reflex streaming.
	if ext_is_surface(surface) && ctx != nil && ctx.reg != nil && !ctx.reg.mock_only {
		browser_hint := ""
		if t := ab_tab_find(surface); t != nil && len(t.profile_info) > 0 {
			browser_hint = strings.to_lower(t.profile_info, context.temp_allocator)
		}
		wins := registry_list_surfaces(ctx.reg, ctx.sm, "", context.temp_allocator, only_prefix = "win")
		best_wid: u32 = 0
		best_score := -1
		for w in wins {
			if w.window_id == 0 do continue
			app_l := strings.to_lower(w.app_or_url, context.temp_allocator)
			score := -1
			if len(browser_hint) > 0 && len(app_l) > 0 && strings.contains(browser_hint, app_l) {
				score = 200
			} else if w.is_chromium {
				score = 100
			}
			if score >= 0 && !w.is_off_space do score += 10
			if score > best_score {
				best_score = score
				best_wid = w.window_id
			}
		}
		if best_wid != 0 do return best_wid, true
	}
	return 0, false
}

@(private = "file")
stream_write_entry_json :: proc(sb: ^strings.Builder, st: ^Live_Stream, include_ok := true) {
	sync.mutex_lock(&st.stat_mu)
	w := st.width
	h := st.height
	active := st.active
	clients := st.clients_count
	frames := st.frames_sent
	bytes := st.bytes_sent
	fps := st.current_fps
	idle := st.idle
	sync.mutex_unlock(&st.stat_mu)

	strings.write_byte(sb, '{')
	if include_ok do strings.write_string(sb, `"ok":true,`)
	strings.write_string(sb, `"stream_id":`)
	write_json_string(sb, st.id)
	strings.write_string(sb, `,"surface":`)
	write_json_string(sb, st.surface)
	strings.write_string(sb, `,"backend":`)
	write_json_string(sb, stream_backend_str(st.backend))
	strings.write_string(sb, `,"codec":`)
	write_json_string(sb, st.codec)
	strings.write_string(sb, `,"url":`)
	write_json_string(sb, st.url)
	strings.write_string(sb, `,"lan_url":`)
	write_json_string(sb, st.lan_url)
	strings.write_string(sb, `,"tailscale_url":`)
	write_json_string(sb, st.tailscale_url)
	strings.write_string(sb, `,"ws_url":`)
	write_json_string(sb, st.ws_url)
	strings.write_string(sb, `,"token":`)
	write_json_string(sb, st.token)
	fmt.sbprintf(
		sb,
		`,"port":%d,"width":%d,"height":%d,"interactive":%s,"active":%s,"clients":%d,"frames_sent":%d,"bytes_sent":%d,"fps":%.1f,"idle":%s`,
		st.port, w, h,
		st.interactive ? "true" : "false",
		active ? "true" : "false",
		clients, frames, bytes, fps,
		idle ? "true" : "false",
	)
	if st.backend == .Reflex_H264 {
		if st.encode_ms > 0 do fmt.sbprintf(sb, `,"encode_ms":%.2f`, st.encode_ms)
		if st.first_idr_ms > 0 do fmt.sbprintf(sb, `,"first_idr_ms":%.2f`, st.first_idr_ms)
	}
	if st.shm_ring.valid && len(st.shm_sock_path) > 0 {
		strings.write_string(sb, `,"shm_socket":`)
		write_json_string(sb, st.shm_sock_path)
		fmt.sbprintf(sb, `,"shm_ring_id":%d`, st.shm_ring.ring_id)
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
stream_start_reflex :: proc(
	surface: string,
	wid: u32,
	bind: string,
	max_fps, max_width, bitrate_kbps, port: int,
	interactive: bool,
	allocator := context.allocator,
) -> (payload: string, is_err: bool) {
	rres, rok := reflex_sidecar_stream_start(
		wid, max_fps, max_width, bitrate_kbps, bind, port, interactive, context.temp_allocator,
	)
	if !rok {
		msg := len(rres.error_msg) > 0 ? rres.error_msg : "diri-reflex hardware H.264 stream_start unavailable (ensure diri-reflex daemon with streaming support is running)"
		return fmt.aprintf(`{{"ok":false,"error":%q}}`, msg, allocator = allocator), true
	}

	disc := stream_discover_urls(rres.port, rres.token, bind, context.temp_allocator)
	url := len(rres.url) > 0 ? rres.url : disc.url
	ws_url := len(rres.ws_url) > 0 ? rres.ws_url : disc.ws_url

	st := new(Live_Stream)
	sync.mutex_lock(&g_stream_mu)
	st.id = len(rres.stream_id) > 0 ? strings.clone(rres.stream_id) : stream_next_id()
	st.surface = strings.clone(surface)
	st.backend = .Reflex_H264
	st.codec = strings.clone(len(rres.codec) > 0 ? rres.codec : "h264")
	st.bind = strings.clone(bind)
	st.port = rres.port
	st.token = strings.clone(rres.token)
	st.url = strings.clone(url)
	st.lan_url = strings.clone(disc.lan_url)
	st.tailscale_url = strings.clone(disc.tailscale_url)
	st.ws_url = strings.clone(ws_url)
	st.width = rres.width
	st.height = rres.height
	st.max_fps = max_fps
	st.max_width = max_width
	st.bitrate_kbps = bitrate_kbps
	st.interactive = rres.interactive
	st.reflex_stream_id = strings.clone(rres.stream_id)
	st.window_id = wid
	st.encode_ms = rres.encode_ms
	st.first_idr_ms = rres.first_idr_ms
	st.shm_listen_fd = -1
	st.active = true
	append(&g_streams, st)
	sync.mutex_unlock(&g_stream_mu)

	sb := strings.builder_make(allocator)
	stream_write_entry_json(&sb, st, include_ok = true)
	return strings.to_string(sb), false
}

@(private = "file")
stream_start_cdp :: proc(
	surface: string,
	bind: string,
	max_fps, max_width, bitrate_kbps, req_port: int,
	interactive: bool,
	allocator := context.allocator,
) -> (payload: string, is_err: bool) {
	tab := ab_tab_for_surface(surface)
	if tab == nil || len(tab.ws_url) == 0 {
		return fmt.aprintf(`{{"ok":false,"error":"headless browser tab not found: %s"}}`, surface, allocator = allocator), true
	}

	is_lan := strings.equal_fold(bind, "lan") || bind == "0.0.0.0"
	bind_ep := net.Endpoint{
		address = is_lan ? net.IP4_Any : net.IP4_Loopback,
		port    = clamp(req_port, 0, 65535),
	}
	listener, lerr := net.listen_tcp(bind_ep, 32)
	if lerr != nil {
		return fmt.aprintf(`{{"ok":false,"error":"failed to bind stream listener on port %d"}}`, req_port, allocator = allocator), true
	}
	_ = net.set_option(listener, .Reuse_Address, true)
	_ = net.set_blocking(listener, false)

	bound_ep, berr := net.bound_endpoint(listener)
	if berr != nil || bound_ep.port <= 0 {
		net.close(listener)
		return strings.clone(`{"ok":false,"error":"failed to determine bound stream port"}`, allocator), true
	}

	token := stream_generate_token(context.allocator)
	disc := stream_discover_urls(bound_ep.port, token, is_lan ? "lan" : "local", context.temp_allocator)

	st := new(Live_Stream)
	sync.mutex_lock(&g_stream_mu)
	st.id = stream_next_id()
	st.surface = strings.clone(surface)
	st.backend = .Cdp_Mjpeg
	st.codec = strings.clone("jpeg")
	st.bind = strings.clone(is_lan ? "lan" : "local")
	st.port = bound_ep.port
	st.token = token
	st.url = strings.clone(disc.url)
	st.lan_url = strings.clone(disc.lan_url)
	st.tailscale_url = strings.clone(disc.tailscale_url)
	st.ws_url = strings.clone(disc.ws_url)
	st.width = 1280
	st.height = 900
	st.max_fps = clamp(max_fps > 0 ? max_fps : STREAM_DEFAULT_FPS, 1, 30)
	st.max_width = clamp(max_width > 0 ? max_width : STREAM_DEFAULT_WIDTH, 320, 3840)
	st.bitrate_kbps = bitrate_kbps
	st.interactive = interactive
	st.tab_ws_url = strings.clone(tab.ws_url)
	st.listener = listener
	st.listener_open = true
	st.shm_listen_fd = -1
	if ring, rok := shm_ring_create(SHM_RING_DEFAULT_SLOT_BYTES); rok {
		spath := fmt.aprintf("%s/dcua-str-%d-%s.sock", cua_tmp_dir(), os.get_pid(), st.id)
		if lfd, lok := shm_ctrl_listen(spath); lok {
			st.shm_ring = ring
			st.shm_listen_fd = lfd
			st.shm_sock_path = spath
		} else {
			delete(spath)
			shm_ring_destroy(&ring)
		}
	}
	st.active = true
	st.worker = thread.create_and_start_with_poly_data(st, stream_cdp_thread_proc)
	append(&g_streams, st)
	sync.mutex_unlock(&g_stream_mu)

	// Wait briefly (~150 ms max) for the worker to connect CDP & query viewport dims.
	for _ in 0 ..< 30 {
		sync.mutex_lock(&st.stat_mu)
		is_ready := st.ready
		is_act := st.active
		sync.mutex_unlock(&st.stat_mu)
		if is_ready || !is_act do break
		time.sleep(5 * time.Millisecond)
	}

	sb := strings.builder_make(allocator)
	stream_write_entry_json(&sb, st, include_ok = true)
	return strings.to_string(sb), false
}

// ── Unified MCP Dispatcher (`cua_stream` & `cua_act op:"stream"`) ────────────

stream_dispatch_mcp :: proc(
	ctx: ^Mcp_Context,
	args: json.Object,
	allocator := context.allocator,
) -> (payload: string, is_err: bool) {
	action := strings.to_lower(strings.trim_space(jstr(args, "action", "status")), context.temp_allocator)

	switch action {
	case "start":
		raw_surf := strings.trim_space(jstr(args, "surface"))
		if len(raw_surf) == 0 && ctx != nil do raw_surf = ctx.last_surface
		if len(raw_surf) == 0 {
			return strings.clone(`{"ok":false,"error":"cua_stream start requires surface (e.g. tab:..., win:..., mirror:..., phone, mac:<App>, web:<domain>)"}`, allocator), true
		}

		resolved := raw_surf
		if ctx != nil && ctx.reg != nil {
			rsid, rok, rerr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_surf, context.temp_allocator)
			if !rok {
				sb := strings.builder_make(allocator)
				strings.write_string(&sb, `{"ok":false,"error":`)
				write_json_string(&sb, rerr)
				strings.write_byte(&sb, '}')
				return strings.to_string(sb), true
			}
			resolved = rsid
		}

		sync.mutex_lock(&g_stream_mu)
		active_n := len(g_streams)
		// If this exact surface is already streaming, return its existing descriptor idempotently.
		for st in g_streams {
			if st.surface == resolved && st.active {
				sb := strings.builder_make(allocator)
				stream_write_entry_json(&sb, st, include_ok = true)
				sync.mutex_unlock(&g_stream_mu)
				return strings.to_string(sb), false
			}
		}
		sync.mutex_unlock(&g_stream_mu)

		if active_n >= STREAM_MAX_ACTIVE {
			return strings.clone(`{"ok":false,"error":"maximum concurrent live streams reached; stop an existing stream first"}`, allocator), true
		}

		bind := strings.to_lower(strings.trim_space(jstr(args, "bind", "local")), context.temp_allocator)
		if bind != "lan" && bind != "local" do bind = "local"
		max_fps := jint(args, "max_fps", STREAM_DEFAULT_FPS)
		max_width := jint(args, "max_width", STREAM_DEFAULT_WIDTH)
		bitrate_kbps := jint(args, "bitrate_kbps", STREAM_DEFAULT_BITRATE)
		port := max(0, jint(args, "port", 0))
		interactive := jbool(args, "interactive", true)

		if interactive && ctx != nil && ctx.reg != nil {
			if sinfo, ok_si := registry_resolve_surface(ctx.reg, ctx.sm, resolved, context.temp_allocator); ok_si {
				if blocked, breason := self_guard_check_surface(sinfo, context.temp_allocator); blocked {
					sb := strings.builder_make(allocator)
					strings.write_string(&sb, `{"ok":false,"error":`)
					write_json_string(&sb, fmt.tprintf("%s (pass interactive:false for read-only stream)", breason))
					strings.write_byte(&sb, '}')
					return strings.to_string(sb), true
				}
			}
		}

		pref := surface_id_prefix(resolved)
		is_ext := ext_is_surface(resolved)

		// Tier 1: macOS Desktop (`win:`), Mirrored iPhone (`mirror:`), or Extension browser window via `diri-reflex`.
		if pref == "win" || pref == "mirror" || is_ext {
			wid, wok := stream_resolve_window_id(ctx, resolved)
			if !wok || wid == 0 {
				return fmt.aprintf(`{{"ok":false,"error":"could not resolve native window_id for surface %s"}}`, resolved, allocator = allocator), true
			}
			return stream_start_reflex(resolved, wid, bind, max_fps, max_width, bitrate_kbps, port, interactive, allocator)
		}

		// Tier 2: Isolated Headless CDP browser tab (`tab:`).
		if pref == "tab" {
			return stream_start_cdp(resolved, bind, max_fps, max_width, bitrate_kbps, port, interactive, allocator)
		}

		return fmt.aprintf(`{{"ok":false,"error":"unsupported stream surface %s (use tab:, win:, mirror:, phone, mac:<App>, or web:<domain>)"}}`, resolved, allocator = allocator), true

	case "stop":
		want_id := strings.trim_space(jstr(args, "stream_id"))
		want_surf := strings.trim_space(jstr(args, "surface"))
		stop_all := want_id == "all" || want_surf == "all" || (len(want_id) == 0 && len(want_surf) == 0)

		if !stop_all && len(want_surf) > 0 && ctx != nil && ctx.reg != nil && continuity_is_logical_alias(want_surf) {
			if rsid, rok, _ := continuity_resolve_surface(ctx.reg, ctx.sm, want_surf, context.temp_allocator); rok {
				want_surf = rsid
			}
		}

		to_stop := make([dynamic]^Live_Stream, 0, 4, context.temp_allocator)
		sync.mutex_lock(&g_stream_mu)
		kept := 0
		for i := 0; i < len(g_streams); i += 1 {
			st := g_streams[i]
			match := stop_all ||
				(len(want_id) > 0 && (st.id == want_id || st.reflex_stream_id == want_id)) ||
				(len(want_surf) > 0 && st.surface == want_surf)
			if match {
				append(&to_stop, st)
			} else {
				if kept != i do g_streams[kept] = st
				kept += 1
			}
		}
		resize(&g_streams, kept)
		sync.mutex_unlock(&g_stream_mu)

		for st in to_stop {
			stream_destroy_entry(st)
		}

		// If caller passed a specific stream_id not in local table (e.g. direct Reflex stream), forward stop.
		extra_stopped := 0
		if len(to_stop) == 0 && len(want_id) > 0 && want_id != "all" {
			if rstop, ok := reflex_sidecar_stream_stop(want_id, 0, context.temp_allocator); ok {
				extra_stopped = rstop.stopped
			}
		}
		return fmt.aprintf(`{{"ok":true,"stopped":%d}}`, len(to_stop) + extra_stopped, allocator = allocator), false

	case "status":
		want_id := strings.trim_space(jstr(args, "stream_id"))
		want_surf := strings.trim_space(jstr(args, "surface"))

		// Refresh live stats for any tracked Reflex streams if daemon is listening.
		if reflex_sidecar_daemon_listening() {
			if rstat, rok := reflex_sidecar_stream_status(want_id, context.temp_allocator); rok {
				sync.mutex_lock(&g_stream_mu)
				for st in g_streams {
					if st.backend != .Reflex_H264 do continue
					for rs in rstat.streams {
						if (len(st.reflex_stream_id) > 0 && rs.stream_id == st.reflex_stream_id) ||
						   (st.window_id != 0 && rs.window_id == st.window_id) {
							sync.mutex_lock(&st.stat_mu)
							st.clients_count = rs.clients
							st.frames_sent = rs.frames_sent
							st.bytes_sent = rs.bytes_sent
							st.current_fps = rs.fps
							st.active = rs.active
							if rs.width > 0 do st.width = rs.width
							if rs.height > 0 do st.height = rs.height
							if rs.encode_ms > 0 do st.encode_ms = rs.encode_ms
							sync.mutex_unlock(&st.stat_mu)
						}
					}
				}
				sync.mutex_unlock(&g_stream_mu)
			}
		}

		sb := strings.builder_make(allocator)
		strings.write_string(&sb, `{"ok":true,"streams":[`)
		sync.mutex_lock(&g_stream_mu)
		shown := 0
		for st in g_streams {
			if len(want_id) > 0 && st.id != want_id && st.reflex_stream_id != want_id do continue
			if len(want_surf) > 0 && st.surface != want_surf do continue
			if shown > 0 do strings.write_byte(&sb, ',')
			stream_write_entry_json(&sb, st, include_ok = false)
			shown += 1
		}
		sync.mutex_unlock(&g_stream_mu)
		fmt.sbprintf(&sb, `],"count":%d}}`, shown)
		return strings.to_string(sb), false
	}

	return fmt.aprintf(`{{"ok":false,"error":"unknown cua_stream action %q (use start, stop, or status)"}}`, action, allocator = allocator), true
}
