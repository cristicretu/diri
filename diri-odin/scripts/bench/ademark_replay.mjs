#!/usr/bin/env node
// Local Anthropic Messages SSE replay server compatible with zqkra/ademark's
// bench/replay/sessions/*.jsonl fixtures (16 chars / 50 ms = 80 tok/s, 0 ms TTFB).
//
// Usage:
//   node scripts/bench/ademark_replay.mjs \
//     --sessions <ademark>/bench/replay/sessions \
//     --worktree <arena-dir> \
//     [--port 18787] [--log <path.jsonl>] [--native <ademark-native>]

import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { execFileSync } from "node:child_process";

const CHUNK_CHARS = 16;
const CHUNK_MS = 50;

function usage() {
  console.log(
    "usage: ademark_replay.mjs --sessions <dir> [--worktree <dir>] [--port 18787] [--log <jsonl>] [--native <bin>]"
  );
}

const args = process.argv.slice(2);
let port = 18787;
let sessionsDir = "";
let logPath = "";
let envWorktree = "";
let nativeBin = "";

for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === "-h" || a === "--help") {
    usage();
    process.exit(0);
  } else if (a === "--port") {
    port = Number(args[++i]);
  } else if (a === "--sessions") {
    sessionsDir = args[++i] || "";
  } else if (a === "--log") {
    logPath = args[++i] || "";
  } else if (a === "--worktree") {
    envWorktree = args[++i] || "";
  } else if (a === "--native") {
    nativeBin = args[++i] || "";
  } else {
    console.error(`unknown option: ${a}`);
    usage();
    process.exit(2);
  }
}

if (!sessionsDir || !fs.existsSync(sessionsDir)) {
  console.error("--sessions must point to an existing zqkra/ademark bench/replay/sessions directory");
  process.exit(2);
}

if (!nativeBin) {
  nativeBin = path.resolve(sessionsDir, "../../native/bin/ademark-native");
}

// Calibrate offset between process.hrtime.bigint() and ademark-native's CLOCK_UPTIME_RAW
// so request timestamps align directly with ademark-native watch/capture frame timestamps.
let clockOffsetNs = 0n;
if (fs.existsSync(nativeBin)) {
  try {
    const hrBefore = process.hrtime.bigint();
    const out = JSON.parse(execFileSync(nativeBin, ["now"], { encoding: "utf8" }));
    const hrAfter = process.hrtime.bigint();
    const hrMid = (hrBefore + hrAfter) / 2n;
    clockOffsetNs = BigInt(out.t_ns) - hrMid;
  } catch {}
}

function nowNs() {
  return Number(process.hrtime.bigint() + clockOffsetNs);
}

function loadSessions(dir) {
  const files = fs.readdirSync(dir).filter((f) => f.endsWith(".jsonl")).sort();
  return files.map((file) => {
    const full = path.join(dir, file);
    const lines = fs.readFileSync(full, "utf8").split(/\r?\n/).filter((l) => l.trim());
    const header = JSON.parse(lines[0]);
    const turns = lines.slice(1).map((l, idx) => {
      const r = JSON.parse(l);
      return {
        index: typeof r.index === "number" ? r.index : idx,
        blocks: r.blocks || [],
        stop_reason: r.stop_reason || "end_turn",
        usage: r.usage || {},
      };
    });
    turns.sort((a, b) => a.index - b.index);
    return {
      name: header.name || file,
      api: header.api,
      match: header.match,
      root: header.root || "",
      pacing: header.pacing || "fixed",
      turns,
    };
  });
}

const sessions = loadSessions(sessionsDir);
console.log(`Loaded ${sessions.length} sessions:`, sessions.map((s) => `${s.name}(${s.match})`).join(", "));

function extractUserTexts(body) {
  if (!body || !Array.isArray(body.messages)) return [];
  const texts = [];
  for (const m of body.messages) {
    if (m.role !== "user") continue;
    if (typeof m.content === "string") {
      texts.push(m.content);
    } else if (Array.isArray(m.content)) {
      for (const b of m.content) {
        if (typeof b === "string") texts.push(b);
        else if (b && b.type === "text" && typeof b.text === "string") texts.push(b.text);
      }
    }
  }
  return texts;
}

function matchSession(body) {
  const texts = extractUserTexts(body);
  for (const raw of texts) {
    const cleaned = raw.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, "").trim();
    for (const s of sessions) {
      if (cleaned === s.match || cleaned.startsWith(s.match + " ") || cleaned.includes(s.match)) {
        return s;
      }
    }
  }
  return null;
}

function assistantCount(body) {
  if (!body || !Array.isArray(body.messages)) return 0;
  return body.messages.filter((m) => m.role === "assistant").length;
}

function rewriteRoot(blocks, root, worktree) {
  if (!root || !worktree || root === worktree) return blocks;
  return JSON.parse(JSON.stringify(blocks).split(root).join(worktree));
}

function id(prefix) {
  return `${prefix}${crypto.randomBytes(12).toString("hex")}`;
}

function chunkText(text) {
  const out = [];
  for (let i = 0; i < text.length; i += CHUNK_CHARS) out.push(text.slice(i, i + CHUNK_CHARS));
  return out;
}

function sse(event, data) {
  return `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const stats = { requests: 0, by_session: {}, unknown: 0 };

const server = http.createServer((req, res) => {
  const url = new URL(req.url, `http://127.0.0.1:${port}`);
  const pathname = url.pathname;

  if (req.method === "GET" && pathname === "/_ademark/health") {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ok: true }));
    return;
  }
  if (req.method === "GET" && pathname === "/_ademark/stats") {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify(stats));
    return;
  }
  if (req.method !== "POST") {
    res.writeHead(404, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "not_found" }));
    return;
  }

  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", async () => {
    const t_ns = nowNs();
    const buf = Buffer.concat(chunks);
    const raw = buf.toString("utf8");
    let body = null;
    try {
      body = JSON.parse(raw);
    } catch {}

    if (pathname === "/v1/messages/count_tokens") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ input_tokens: Math.ceil(buf.length / 4) }));
      return;
    }

    if (pathname !== "/v1/messages") {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "not_found" }));
      return;
    }

    const session = matchSession(body);
    stats.requests += 1;
    if (session) stats.by_session[session.name] = (stats.by_session[session.name] || 0) + 1;
    else stats.unknown += 1;

    const aCount = assistantCount(body);
    if (logPath) {
      fs.appendFileSync(
        logPath,
        JSON.stringify({
          t_ns,
          path: pathname,
          bytes: buf.length,
          session: session ? session.name : null,
          assistant_count: aCount,
          model: body?.model || "unknown",
          stream: body?.stream === true,
          tool_count: Array.isArray(body?.tools) ? body.tools.length : 0,
        }) + "\n"
      );
    }

    let turn;
    if (!session) {
      turn = { index: 0, blocks: [{ type: "text", text: "ok" }], stop_reason: "end_turn", usage: {} };
    } else {
      turn = session.turns[aCount] || {
        index: aCount,
        blocks: [{ type: "text", text: "ok" }],
        stop_reason: "end_turn",
        usage: {},
      };
      turn = { ...turn, blocks: rewriteRoot(turn.blocks, session.root, envWorktree) };
    }

    const model = typeof body?.model === "string" ? body.model : "claude-opus-5-5";
    const inputTokens = turn.usage.input_tokens ?? Math.ceil(buf.length / 4);
    const outputTokens = turn.usage.output_tokens ?? 16;
    const pacing = session?.pacing || "fixed";

    if (body?.stream !== true) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(
        JSON.stringify({
          id: id("msg_"),
          type: "message",
          role: "assistant",
          model,
          content: turn.blocks,
          stop_reason: turn.stop_reason,
          stop_sequence: null,
          usage: { input_tokens: inputTokens, output_tokens: outputTokens },
        })
      );
      return;
    }

    res.writeHead(200, {
      "content-type": "text/event-stream; charset=utf-8",
      "cache-control": "no-cache",
      connection: "keep-alive",
    });

    res.write(
      sse("message_start", {
        type: "message_start",
        message: {
          id: id("msg_"),
          type: "message",
          role: "assistant",
          model,
          content: [],
          stop_reason: null,
          stop_sequence: null,
          usage: { input_tokens: inputTokens, output_tokens: 0 },
        },
      })
    );

    let lastDeltaAt = 0;
    for (let idx = 0; idx < turn.blocks.length; idx++) {
      const b = turn.blocks[idx];
      if (b.type === "text") {
        res.write(
          sse("content_block_start", {
            type: "content_block_start",
            index: idx,
            content_block: { type: "text", text: "" },
          })
        );
        for (const ch of chunkText(b.text)) {
          if (pacing === "fixed" && lastDeltaAt !== 0) {
            const wait = lastDeltaAt + CHUNK_MS - performance.now();
            if (wait > 0) await sleep(wait + 0.5);
          }
          if (res.writableEnded) return;
          res.write(
            sse("content_block_delta", {
              type: "content_block_delta",
              index: idx,
              delta: { type: "text_delta", text: ch },
            })
          );
          if (pacing === "fixed") lastDeltaAt = performance.now();
        }
      } else if (b.type === "tool_use") {
        res.write(
          sse("content_block_start", {
            type: "content_block_start",
            index: idx,
            content_block: { type: "tool_use", id: b.id, name: b.name, input: {} },
          })
        );
        for (const ch of chunkText(JSON.stringify(b.input))) {
          if (pacing === "fixed" && lastDeltaAt !== 0) {
            const wait = lastDeltaAt + CHUNK_MS - performance.now();
            if (wait > 0) await sleep(wait + 0.5);
          }
          if (res.writableEnded) return;
          res.write(
            sse("content_block_delta", {
              type: "content_block_delta",
              index: idx,
              delta: { type: "input_json_delta", partial_json: ch },
            })
          );
          if (pacing === "fixed") lastDeltaAt = performance.now();
        }
      } else if (b.type === "thinking") {
        res.write(
          sse("content_block_start", {
            type: "content_block_start",
            index: idx,
            content_block: { type: "thinking", thinking: "" },
          })
        );
        for (const ch of chunkText(b.thinking)) {
          if (pacing === "fixed" && lastDeltaAt !== 0) {
            const wait = lastDeltaAt + CHUNK_MS - performance.now();
            if (wait > 0) await sleep(wait + 0.5);
          }
          if (res.writableEnded) return;
          res.write(
            sse("content_block_delta", {
              type: "content_block_delta",
              index: idx,
              delta: { type: "thinking_delta", thinking: ch },
            })
          );
          if (pacing === "fixed") lastDeltaAt = performance.now();
        }
      }
      res.write(sse("content_block_stop", { type: "content_block_stop", index: idx }));
    }

    res.write(
      sse("message_delta", {
        type: "message_delta",
        delta: { stop_reason: turn.stop_reason, stop_sequence: null },
        usage: { output_tokens: outputTokens },
      })
    );
    res.write(sse("message_stop", { type: "message_stop" }));
    res.end();
  });
});

process.on("SIGTERM", () => server.close(() => process.exit(0)));
process.on("SIGINT", () => server.close(() => process.exit(0)));

server.listen(port, "127.0.0.1", () => {
  console.log(`ADEMark replay server listening on http://127.0.0.1:${port}`);
});
