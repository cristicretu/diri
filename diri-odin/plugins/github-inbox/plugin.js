// GitHub inbox: quiet, filterable notifications with repo/org muting, project grouping,
// native Markdown + image rendering, and one-click agent handoff.

const DIRECT_REASONS = new Set([
  "mention",
  "review_requested",
  "assign",
  "author",
  "comment",
]);

const REASON_LABELS = {
  mention: "Mentioned",
  review_requested: "Review requested",
  assign: "Assigned",
  author: "Author",
  comment: "Comment",
  ci_activity: "CI",
  security_alert: "Security",
  state_change: "Status",
  team_mention: "Team mention",
  subscribed: "Subscribed",
  manual: "Manual",
};

const MUTE_KEY = "muted_rules_v1";
const SORT_KEY = "sort_mode_v1";

let tab = "inbox"; // inbox | issues | direct | muted
let sortMode = "recent"; // recent | repo
let repoFilter = ""; // "" = all, otherwise full_name (lowercase)
let currentRepo = ""; // detected from current Diri project via gh repo view
let query = "";
let items = [];
let muted = []; // array of "org/*" or "owner/repo" (lowercase)
let selectedId = "";
let detailOpen = false;
let detailCache = {}; // notifId -> { loading, loaded, subject, comment, commentBlocks, bodyBlocks, err }
let imageCache = {}; // url -> { status: "loading"|"ok"|"err", img }
let activeChat = null;
let loading = true;
let errorMsg = "";
let notice = "";
let noticeTimer = null;
let loadSeq = 0;

function flash(msg) {
  notice = msg;
  if (noticeTimer) clearTimeout(noticeTimer);
  noticeTimer = setTimeout(() => {
    notice = "";
  }, 3000);
}

function ago(iso, compact = false) {
  if (!iso) return "";
  const ms = Date.now() - Date.parse(iso);
  if (!isFinite(ms) || ms < 0) return "";
  const s = Math.floor(ms / 1000);
  if (s < 60) return compact ? "now" : "just now";
  const m = Math.floor(s / 60);
  if (m < 60) return compact ? `${m}m` : `${m}m ago`;
  const h = Math.floor(m / 60);
  if (h < 24) return compact ? `${h}h` : `${h}h ago`;
  const d = Math.floor(h / 24);
  if (d < 30) return compact ? `${d}d` : `${d}d ago`;
  return new Date(iso).toLocaleDateString("en-US", { month: "short", day: "numeric" });
}

function repoName(n) {
  return (n.repository && n.repository.full_name) || "";
}

function shortRepo(full) {
  const i = full.indexOf("/");
  return i >= 0 ? full.slice(i + 1) : full;
}

function orgOf(repo) {
  const i = repo.indexOf("/");
  return i > 0 ? repo.slice(0, i) : "";
}

function matchingMuteRule(repo) {
  const low = (repo || "").toLowerCase();
  if (!low) return "";
  const org = orgOf(low);
  for (const r of muted) {
    if (r === low) return r;
    if (org && r === `${org}/*`) return r;
  }
  return "";
}

function isMuted(n) {
  return Boolean(matchingMuteRule(repoName(n)));
}

async function loadPrefs() {
  try {
    const saved = await diri.storage.get(MUTE_KEY);
    if (Array.isArray(saved)) {
      muted = saved.filter((s) => typeof s === "string" && s.length > 0);
    }
    const savedSort = await diri.storage.get(SORT_KEY);
    if (savedSort === "repo" || savedSort === "recent") {
      sortMode = savedSort;
    }
  } catch {}
}

async function saveMuted() {
  try {
    await diri.storage.set(MUTE_KEY, muted);
  } catch {}
}

async function toggleSortMode() {
  sortMode = sortMode === "repo" ? "recent" : "repo";
  try {
    await diri.storage.set(SORT_KEY, sortMode);
  } catch {}
}

async function addMuteRule(rule) {
  const low = rule.toLowerCase();
  if (!low || muted.includes(low)) return;
  muted = [...muted, low];
  await saveMuted();
  if (repoFilter && matchingMuteRule(repoFilter)) repoFilter = "";
  flash(`Muted ${low}`);
  ensureValidSelection();
}

async function removeMuteRule(rule) {
  const low = rule.toLowerCase();
  muted = muted.filter((r) => r !== low);
  await saveMuted();
  if (muted.length === 0 && tab === "muted") tab = "inbox";
  flash(`Unmuted ${low}`);
  ensureValidSelection();
}

function apiPath(url) {
  if (!url || !url.startsWith("https://api.github.com/")) return "";
  return url.slice("https://api.github.com/".length);
}

function webUrl(n, det) {
  if (det && det.comment && det.comment.html_url) return det.comment.html_url;
  if (det && det.subject && det.subject.html_url) return det.subject.html_url;
  const sub = n.subject && n.subject.url;
  if (sub && sub.startsWith("https://api.github.com/repos/")) {
    return sub
      .replace("https://api.github.com/repos/", "https://github.com/")
      .replace(/\/pulls\/(\d+)$/, "/pull/$1")
      .replace(/\/commits\/([0-9a-f]+)$/, "/commit/$1");
  }
  return (n.repository && n.repository.html_url) || "https://github.com/notifications";
}

function subjectNumber(n, det) {
  if (det && det.subject && det.subject.number) return `#${det.subject.number}`;
  const sub = (n.subject && n.subject.url) || "";
  const m = sub.match(/\/(?:issues|pulls|discussions)\/(\d+)$/);
  return m ? `#${m[1]}` : "";
}

function typeLabel(n) {
  const t = (n.subject && n.subject.type) || "";
  if (t === "PullRequest") return "PR";
  if (t === "CheckSuite") return "CI";
  return t || "Update";
}

function reasonLabel(n) {
  return REASON_LABELS[n.reason] || n.reason || "";
}

function dotColor(n) {
  if (n.reason === "security_alert" || n.reason === "ci_activity") return "bad";
  if (n.reason === "mention" || n.reason === "review_requested" || n.reason === "assign") return "warn";
  if (n.subject && n.subject.type === "Issue") return "accent";
  return "muted";
}

function decodeEntities(s) {
  return s
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;|&apos;/gi, "'")
    .replace(/&mdash;/gi, "—")
    .replace(/&ndash;/gi, "–")
    .replace(/&middot;/gi, "·");
}

function plainSummary(raw) {
  if (!raw) return "";
  return decodeEntities(
    String(raw)
      .replace(/\r\n/g, "\n")
      .replace(/<!--[\s\S]*?-->/g, "")
      .replace(/<img\b[^>]*>/gi, "")
      .replace(/<[^>]+>/g, " ")
      .replace(/!\[[^\]]*\]\([^)]+\)/g, "")
      .replace(/\[([^\]]+)\]\([^)]+\)/g, "$1")
      .replace(/[`*_~#]/g, "")
      .replace(/\s+/g, " ")
      .trim()
  );
}

// ── Remote image loading ─────────────────────────────────────────────────────

function ensureImage(url) {
  if (!url || !url.startsWith("https://")) return null;
  if (imageCache[url]) return imageCache[url];
  imageCache[url] = { status: "loading", img: null };
  diri.net
    .image(url)
    .then((img) => {
      imageCache[url] = { status: "ok", img };
    })
    .catch(() => {
      imageCache[url] = { status: "err", img: null };
    });
  return imageCache[url];
}

function isBadgeUrl(url) {
  return /^https:\/\/(?:img\.shields\.io|badgen\.net|badge\.fury\.io)\//i.test(url || "");
}

function badgeTone(url, alt) {
  const s = `${url} ${alt}`.toLowerCase();
  if (/(?:22c55e|16a34a|4c1|brightgreen|green|pass|success|grade-a)/i.test(s)) return "good";
  if (/(?:ef4444|dc2626|e05d44|red|fail|error|critical)/i.test(s)) return "bad";
  if (/(?:ea580c|f59e0b|eab308|orange|yellow|warn|high)/i.test(s)) return "warn";
  if (/(?:3b82f6|0ea5e9|blue|info)/i.test(s)) return "info";
  return "neutral";
}

function extractHtmlImages(html) {
  const out = [];
  if (!html) return out;
  const re = /<img\b[^>]*>/gi;
  let m;
  while ((m = re.exec(html)) !== null) {
    const tag = m[0];
    const srcM = tag.match(/\bsrc=["']([^"']+)["']/i);
    if (!srcM) continue;
    const src = decodeEntities(srcM[1]);
    if (isBadgeUrl(src)) continue;
    const altM = tag.match(/\balt=["']([^"']*)["']/i);
    out.push({ src, alt: altM ? decodeEntities(altM[1]) : "" });
  }
  return out;
}

function resolveSignedImageUrl(rawUrl, htmlImages, imgIdx) {
  if (!rawUrl) return "";
  // Private GitHub attachment URLs need the signed URL from body_html.
  const uuidM = rawUrl.match(/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})/i);
  if (uuidM) {
    const found = htmlImages.find((h) => h.src.includes(uuidM[1]));
    if (found) return found.src;
  }
  const filePart = rawUrl.split("/").pop()?.split("?")[0] || "";
  if (filePart && filePart.length > 6) {
    const found = htmlImages.find((h) => h.src.includes(filePart));
    if (found) return found.src;
  }
  if (imgIdx < htmlImages.length) {
    const cand = htmlImages[imgIdx].src;
    if (rawUrl.includes("github.com/user-attachments/") || rawUrl.includes("githubusercontent.com")) {
      return cand;
    }
  }
  return rawUrl;
}

// ── Rich Markdown parser & layout ────────────────────────────────────────────

function parseInline(raw) {
  const runs = [];
  if (!raw) return runs;
  let s = decodeEntities(
    String(raw)
      .replace(/<img\b[^>]*>/gi, "")
      .replace(/<a\b[^>]*href=["']([^"']+)["'][^>]*>([\s\S]*?)<\/a>/gi, (_, href, label) => {
        const cleanLabel = label.replace(/<[^>]+>/g, "").trim() || href;
        return `[${cleanLabel}](${href})`;
      })
      .replace(/<code\b[^>]*>([\s\S]*?)<\/code>/gi, (_, inner) => `\`${inner.replace(/<[^>]+>/g, "")}\``)
      .replace(/<(?:strong|b)\b[^>]*>([\s\S]*?)<\/(?:strong|b)>/gi, (_, inner) => `**${inner.replace(/<[^>]+>/g, "")}**`)
      .replace(/<[^>]+>/g, "")
  );

  // Tokenize `code`, **bold**, __bold__, [label](url), bare https:// URLs, and plain text.
  const re = /(`[^`\n]+`|\*\*[^*\n]+\*\*|__[^_\n]+__|\[[^\]\n]+\]\([^)\s]+\)|https:\/\/[^\s<>()]+[^\s<>().,:;!?])/g;
  let last = 0;
  let m;
  const pushPlain = (txt) => {
    const cleaned = txt.replace(/~~([^~\n]+)~~/g, "$1").replace(/(^|\s)\*([^*\n]+)\*(?=\s|[.,:;!?)]|$)/g, "$1$2");
    if (cleaned) runs.push({ kind: "text", text: cleaned });
  };
  while ((m = re.exec(s)) !== null) {
    if (m.index > last) pushPlain(s.slice(last, m.index));
    const tok = m[0];
    if (tok.startsWith("`")) {
      runs.push({ kind: "code", text: tok.slice(1, -1) });
    } else if (tok.startsWith("**") || tok.startsWith("__")) {
      runs.push({ kind: "bold", text: tok.slice(2, -2) });
    } else if (tok.startsWith("[")) {
      const lm = tok.match(/^\[([^\]]+)\]\(([^)]+)\)$/);
      if (lm) {
        const url = lm[2];
        runs.push({
          kind: url.startsWith("https://") ? "link" : "text",
          text: lm[1],
          url: url.startsWith("https://") ? url : "",
        });
      }
    } else if (tok.startsWith("https://")) {
      runs.push({ kind: "link", text: tok, url: tok });
    }
    last = re.lastIndex;
  }
  if (last < s.length) pushPlain(s.slice(last));
  return runs;
}

function splitTableRow(line) {
  let s = line.trim();
  if (s.startsWith("|")) s = s.slice(1);
  if (s.endsWith("|")) s = s.slice(0, -1);
  const cells = [];
  let cur = "";
  let inCode = false;
  for (let i = 0; i < s.length; i++) {
    const ch = s[i];
    if (ch === "\\" && i + 1 < s.length && s[i + 1] === "|") {
      cur += "|";
      i++;
    } else if (ch === "`") {
      inCode = !inCode;
      cur += ch;
    } else if (ch === "|" && !inCode) {
      cells.push(cur.trim());
      cur = "";
    } else {
      cur += ch;
    }
  }
  cells.push(cur.trim());
  return cells;
}

function isTableSep(line) {
  const s = line.trim();
  if (!s.includes("-") || !s.includes("|")) return false;
  return /^\|?(?:\s*:?-+:?\s*\|)+\s*(?::?-+:?\s*)?\|?$/.test(s);
}

function parseImgAttrDim(tag, name) {
  const re = new RegExp(`\\b${name}=["']?(\\d+)(?:px)?["']?`, "i");
  const m = tag.match(re);
  return m ? parseInt(m[1], 10) || 0 : 0;
}

function parseMarkdown(md, html) {
  const blocks = [];
  if (!md) return blocks;
  const htmlImages = extractHtmlImages(html);
  let imgCounter = 0;

  let src = String(md)
    .replace(/\r\n/g, "\n")
    .replace(/<!--[\s\S]*?-->/g, "")
    .replace(/<(?:script|style)[^>]*>[\s\S]*?<\/(?:script|style)>/gi, "");

  // Preserve <br> as real line breaks before stripping wrapper tags.
  src = src.replace(/<br\s*\/?>/gi, "\n\n");

  // Unwrap <a href="..."><img ...></a> so linked images/icons are handled cleanly.
  src = src.replace(/<a\b[^>]*>\s*(<img\b[\s\S]*?>)\s*<\/a>/gi, "$1");

  // Handle HTML <img ...>: drop tiny inline icons (<= 36px declared size or icon URLs inside text),
  // and put badges / real images on their own lines so block scanning catches them cleanly.
  src = src.replace(/<img\b[\s\S]*?>/gi, (tag) => {
    const flat = tag.replace(/\s+/g, " ");
    const srcM = flat.match(/\bsrc=["']([^"']+)["']/i);
    const url = srcM ? decodeEntities(srcM[1]) : "";
    const w = parseImgAttrDim(flat, "width");
    const h = parseImgAttrDim(flat, "height");
    if (url && isBadgeUrl(url)) return `\n${flat}\n`;
    if ((w > 0 && w <= 36) || (h > 0 && h <= 36)) return "";
    if (/\/(?:icon|logo|favicon|pages-icon|cloudflare)[^/]*\.(?:png|svg|webp)/i.test(url)) return "";
    return `\n${flat}\n`;
  });

  // Keep <sub>...</sub> on its own line.
  src = src.replace(/<sub\b[^>]*>([\s\S]*?)<\/sub>/gi, (_, inner) => `\n@@SUB@@${inner.replace(/\s+/g, " ").trim()}\n`);
  // Drop wrapper tags like <picture>, <details>, <summary>, <p>, <div> while keeping inner content.
  src = src
    .replace(/<\/?(?:picture|details|p|div|section|center|figure|figcaption)\b[^>]*>/gi, "\n")
    .replace(/<summary\b[^>]*>([\s\S]*?)<\/summary>/gi, "\n### $1\n")
    .replace(/<source\b[^>]*>/gi, "");

  const lines = src.split("\n");
  let i = 0;
  let badgeBuf = [];
  const flushBadges = () => {
    if (badgeBuf.length > 0) {
      blocks.push({ kind: "badges", items: badgeBuf });
      badgeBuf = [];
    }
  };

  while (i < lines.length && blocks.length < 80) {
    const rawLine = lines[i];
    const trimmed = rawLine.trim();

    if (!trimmed) {
      i++;
      continue;
    }

    // Fenced code block
    if (trimmed.startsWith("```")) {
      flushBadges();
      const lang = trimmed.slice(3).trim();
      const codeLines = [];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith("```")) {
        if (codeLines.length < 28) codeLines.push(lines[i]);
        i++;
      }
      if (i < lines.length) i++;
      if (codeLines.length > 0) blocks.push({ kind: "code", lang, lines: codeLines });
      continue;
    }

    // GFM pipe table: header row + separator row + body rows
    if (trimmed.includes("|") && i + 1 < lines.length && isTableSep(lines[i + 1])) {
      flushBadges();
      const rawHeaders = splitTableRow(trimmed);
      const colCount = Math.max(1, rawHeaders.length);
      const headers = rawHeaders.map((c) => parseInline(c));
      const rows = [];
      i += 2;
      while (i < lines.length && lines[i].trim().includes("|") && rows.length < 30) {
        const rawCells = splitTableRow(lines[i]);
        while (rawCells.length < colCount) rawCells.push("");
        rows.push(rawCells.slice(0, colCount).map((c) => parseInline(c)));
        i++;
      }
      blocks.push({ kind: "table", colCount, headers, rows, rawHeaders });
      continue;
    }

    // <sub> footnote line
    if (trimmed.startsWith("@@SUB@@")) {
      flushBadges();
      const runs = parseInline(trimmed.slice(7));
      if (runs.length > 0) blocks.push({ kind: "sub", runs });
      i++;
      continue;
    }

    // HTML <img ...> line (badge or real image)
    if (/^<img\b/i.test(trimmed)) {
      const srcM = trimmed.match(/\bsrc=["']([^"']+)["']/i);
      const altM = trimmed.match(/\balt=["']([^"']*)["']/i);
      const url = srcM ? decodeEntities(srcM[1]) : "";
      const alt = altM ? decodeEntities(altM[1]).trim() : "";
      const maxW = parseImgAttrDim(trimmed, "width");
      const maxH = parseImgAttrDim(trimmed, "height");
      if (url && isBadgeUrl(url)) {
        if (alt) badgeBuf.push({ label: alt, tone: badgeTone(url, alt) });
      } else if (url.startsWith("https://")) {
        flushBadges();
        const fetchUrl = resolveSignedImageUrl(url, htmlImages, imgCounter++);
        blocks.push({ kind: "image", alt, url, fetchUrl, maxW, maxH });
      }
      i++;
      continue;
    }

    // Markdown image ![alt](url) on its own line
    const mdImg = trimmed.match(/^!\[([^\]]*)\]\((https:\/\/[^)\s]+)\)$/);
    if (mdImg) {
      const alt = mdImg[1].trim();
      const url = decodeEntities(mdImg[2]);
      if (isBadgeUrl(url)) {
        if (alt) badgeBuf.push({ label: alt, tone: badgeTone(url, alt) });
      } else {
        flushBadges();
        const fetchUrl = resolveSignedImageUrl(url, htmlImages, imgCounter++);
        blocks.push({ kind: "image", alt, url, fetchUrl, maxW: 0, maxH: 0 });
      }
      i++;
      continue;
    }

    flushBadges();

    // Horizontal rule
    if (/^[-*_]{3,}$/.test(trimmed)) {
      blocks.push({ kind: "hr" });
      i++;
      continue;
    }

    // Heading
    const headM = trimmed.match(/^(#{1,6})\s+(.+)$/);
    if (headM) {
      const runs = parseInline(headM[2]);
      if (runs.length > 0) blocks.push({ kind: "heading", level: headM[1].length, runs });
      i++;
      continue;
    }

    // Blockquote
    if (trimmed.startsWith(">")) {
      const qLines = [];
      while (i < lines.length && lines[i].trim().startsWith(">")) {
        qLines.push(lines[i].trim().replace(/^>\s?/, ""));
        i++;
      }
      const runs = parseInline(qLines.join(" "));
      if (runs.length > 0) blocks.push({ kind: "quote", runs });
      continue;
    }

    // Checklist / bullet / numbered list item
    const checkM = trimmed.match(/^[-*+]\s+\[([ xX])\]\s+(.+)$/);
    if (checkM) {
      const runs = parseInline(checkM[2]);
      if (runs.length > 0) blocks.push({ kind: "list", marker: checkM[1].toLowerCase() === "x" ? "checked" : "unchecked", runs });
      i++;
      continue;
    }
    const ulM = trimmed.match(/^[-*+]\s+(.+)$/);
    if (ulM) {
      const runs = parseInline(ulM[1]);
      if (runs.length > 0) blocks.push({ kind: "list", marker: "bullet", runs });
      i++;
      continue;
    }
    const olM = trimmed.match(/^(\d+\.)\s+(.+)$/);
    if (olM) {
      const runs = parseInline(olM[2]);
      if (runs.length > 0) blocks.push({ kind: "list", marker: olM[1], runs });
      i++;
      continue;
    }

    // Paragraph (join contiguous plain lines, respecting explicit hard breaks and **Key:** lines)
    const pLines = [trimmed];
    let prevHardBreak = /  $|\\$/.test(rawLine);
    i++;
    while (i < lines.length && !prevHardBreak) {
      const rawNext = lines[i];
      const nt = rawNext.trim();
      if (
        !nt ||
        nt.startsWith("```") ||
        nt.startsWith("@@SUB@@") ||
        /^<img\b/i.test(nt) ||
        /^!\[/.test(nt) ||
        /^[-*_]{3,}$/.test(nt) ||
        /^#{1,6}\s+/.test(nt) ||
        nt.startsWith(">") ||
        /^[-*+]\s+/.test(nt) ||
        /^\d+\.\s+/.test(nt) ||
        /^\*\*[^*]+:\*\*/.test(nt) ||
        (nt.includes("|") && i + 1 < lines.length && isTableSep(lines[i + 1]))
      ) {
        break;
      }
      pLines.push(nt);
      prevHardBreak = /  $|\\$/.test(rawNext);
      i++;
    }
    const runs = parseInline(pLines.join(" "));
    if (runs.length > 0) blocks.push({ kind: "para", runs });
  }
  flushBadges();
  return blocks;
}

function layoutRuns(runs, maxW, size, baseColor, baseStyle = "regular") {
  const lines = [];
  if (!runs || runs.length === 0 || maxW < 16) return lines;
  const codeSize = Math.max(10.5, size - 1);
  const codePadX = 4;
  let curLine = [];
  let curX = 0;

  const pushLine = () => {
    if (curLine.length > 0) {
      lines.push(curLine);
      curLine = [];
      curX = 0;
    }
  };

  for (const run of runs) {
    if (run.kind === "code") {
      const tw = Math.ceil(diri.draw.textMeasure(run.text, codeSize, "mono"));
      const boxW = Math.min(maxW, tw + codePadX * 2);
      if (curX > 0 && curX + boxW > maxW) pushLine();
      curLine.push({
        kind: "code",
        text: run.text,
        x: curX,
        w: boxW,
        size: codeSize,
        style: "mono",
        color: "text",
      });
      curX += boxW;
      continue;
    }

    const rStyle = run.kind === "bold" ? "semibold" : baseStyle;
    const rColor = run.kind === "bold" ? "text" : run.kind === "link" ? "series-0" : baseColor;
    // Split preserving spaces so inline transitions stay natural.
    const parts = run.text.split(/(\s+)/).filter((p) => p.length > 0);
    for (const part of parts) {
      const isSpace = /^\s+$/.test(part);
      if (isSpace && curX === 0) continue;
      const piece = isSpace ? " " : part;
      const pw = diri.draw.textMeasure(piece, size, rStyle);
      if (!isSpace && curX > 0 && curX + pw > maxW) {
        pushLine();
      }
      // Coalesce adjacent spans of identical style/kind/url on the same line to cut draw ops.
      const prev = curLine[curLine.length - 1];
      if (
        prev &&
        prev.kind === run.kind &&
        prev.style === rStyle &&
        prev.color === rColor &&
        prev.url === (run.url || "") &&
        Math.abs(prev.x + prev.w - curX) < 1
      ) {
        prev.text += piece;
        prev.w = diri.draw.textMeasure(prev.text, size, rStyle);
        curX = prev.x + prev.w;
      } else {
        curLine.push({
          kind: run.kind,
          text: piece,
          url: run.url || "",
          x: curX,
          w: Math.min(maxW - curX, pw),
          size,
          style: rStyle,
          color: rColor,
        });
        curX += pw;
      }
    }
  }
  pushLine();
  return lines;
}

function measureMarkdownBlocks(blocks, innerW, baseSize, baseColor) {
  const laid = [];
  let totalH = 0;

  for (let i = 0; i < blocks.length; i++) {
    const b = blocks[i];
    if (b.kind === "badges") {
      let bx = 0;
      let rows = 1;
      for (const item of b.items) {
        const bw = Math.ceil(diri.draw.textMeasure(item.label, 11.5, "medium")) + 18;
        if (bx > 0 && bx + bw > innerW) {
          bx = 0;
          rows++;
        }
        bx += bw + 6;
      }
      const h = rows * 28 + 4;
      laid.push({ b, h });
      totalH += h;
    } else if (b.kind === "image") {
      const st = ensureImage(b.fetchUrl);
      let h = 34;
      let drawW = 0;
      let drawH = 0;
      if (st && st.status === "ok" && st.img && st.img.w > 0 && st.img.h > 0) {
        const capW = b.maxW > 0 ? Math.min(innerW, b.maxW) : innerW;
        const capH = b.maxH > 0 ? Math.min(320, b.maxH) : 320;
        const scale = Math.min(1, capW / st.img.w, capH / st.img.h);
        drawW = Math.max(24, Math.round(st.img.w * scale));
        drawH = Math.max(20, Math.round(st.img.h * scale));
        h = drawH + 12;
      } else if (st && st.status === "err" && !b.alt) {
        h = 0;
      }
      laid.push({ b, h, st, drawW, drawH });
      totalH += h;
    } else if (b.kind === "table") {
      const cellSize = 11.5;
      const cellLineH = 18;
      const padX = 8;
      const padY = 6;
      const minColW = 64;
      const stacked = innerW < b.colCount * 92;
      if (stacked) {
        const cards = [];
        let h = 6;
        for (const row of b.rows) {
          const pairs = [];
          let rh = 6;
          for (let c = 0; c < b.colCount; c++) {
            const label = (b.rawHeaders[c] || "").trim();
            const cellRuns = row[c] || [];
            if (cellRuns.length === 0) continue;
            const combined = label ? [{ kind: "bold", text: `${label}: ` }, ...cellRuns] : cellRuns;
            const lines = layoutRuns(combined, Math.max(60, innerW - 16), cellSize, baseColor);
            const ph = lines.length * cellLineH + 3;
            pairs.push({ lines, h: ph });
            rh += ph;
          }
          rh += 8;
          cards.push({ pairs, h: rh });
          h += rh;
        }
        laid.push({ b, h: h + 8, stacked: true, cards, cellLineH });
        totalH += h + 8;
      } else {
        // Compute natural column weights from actual measured widths so short columns stay compact and code fits.
        const weights = new Array(b.colCount).fill(minColW);
        const runsW = (rs) =>
          rs.reduce((acc, r) => acc + Math.ceil(diri.draw.textMeasure(r.text || "", cellSize, r.kind === "code" ? "mono" : "regular")) + (r.kind === "code" ? 8 : 0), 0);
        for (let c = 0; c < b.colCount; c++) {
          let maxW = runsW(b.headers[c] || []);
          for (const row of b.rows) maxW = Math.max(maxW, runsW(row[c] || []));
          weights[c] = Math.min(260, Math.max(minColW, maxW + padX * 2 + 4));
        }
        const totalW = weights.reduce((a, v) => a + v, 0);
        const colWidths = weights.map((wt) => Math.max(minColW, Math.floor((wt / totalW) * innerW)));
        // Adjust rounding delta so sum(colWidths) === innerW without crushing any column below minColW.
        let diff = innerW - colWidths.reduce((a, v) => a + v, 0);
        let widest = 0;
        for (let c = 1; c < colWidths.length; c++) if (colWidths[c] > colWidths[widest]) widest = c;
        colWidths[widest] = Math.max(minColW, colWidths[widest] + diff);

        const headCells = [];
        let headH = 0;
        for (let c = 0; c < b.colCount; c++) {
          const lines = layoutRuns(b.headers[c] || [], Math.max(20, colWidths[c] - padX * 2), cellSize, "text", "semibold");
          headCells.push(lines);
          headH = Math.max(headH, Math.max(1, lines.length) * cellLineH + padY * 2);
        }

        const bodyRows = [];
        let tableH = headH;
        for (const row of b.rows) {
          const cells = [];
          let rh = 0;
          for (let c = 0; c < b.colCount; c++) {
            const lines = layoutRuns(row[c] || [], Math.max(20, colWidths[c] - padX * 2), cellSize, baseColor);
            cells.push(lines);
            rh = Math.max(rh, Math.max(1, lines.length) * cellLineH + padY * 2);
          }
          bodyRows.push({ cells, h: rh });
          tableH += rh;
        }
        laid.push({ b, h: tableH + 12, stacked: false, colWidths, headCells, headH, bodyRows, padX, padY, cellLineH });
        totalH += tableH + 12;
      }
    } else if (b.kind === "table") {
      if (item.stacked) {
        let ry = cy + 2;
        for (let ri = 0; ri < item.cards.length; ri++) {
          const card = item.cards[ri];
          if (ri > 0) diri.draw.rect(lx, ry - 4, innerW, 1, "border");
          let py = ry + 2;
          for (let pi = 0; pi < card.pairs.length; pi++) {
            const pair = card.pairs[pi];
            drawInlineLines(pair.lines, lx + 4, py, item.cellLineH, `${idPrefix}:ts:${i}:${ri}:${pi}`);
            py += pair.h;
          }
          ry += card.h;
        }
      } else {
        const boxH = item.h - 12;
        diri.draw.rect(lx, cy, innerW, boxH, "bg", 6, "border", 1);
        diri.draw.rect(lx + 1, cy + 1, innerW - 2, item.headH - 1, "surface", 5);
        diri.draw.rect(lx, cy + item.headH, innerW, 1, "border");
        let cx = lx;
        for (let c = 0; c < item.colWidths.length; c++) {
          drawInlineLines(item.headCells[c], cx + item.padX, cy + item.padY, item.cellLineH, `${idPrefix}:th:${i}:${c}`);
          cx += item.colWidths[c];
        }
        let ry = cy + item.headH;
        for (let ri = 0; ri < item.bodyRows.length; ri++) {
          const row = item.bodyRows[ri];
          if (ri > 0) diri.draw.rect(lx, ry, innerW, 1, "border");
          let rx = lx;
          for (let c = 0; c < item.colWidths.length; c++) {
            drawInlineLines(row.cells[c], rx + item.padX, ry + item.padY, item.cellLineH, `${idPrefix}:td:${i}:${ri}:${c}`);
            rx += item.colWidths[c];
          }
          ry += row.h;
        }
      }
    } else if (b.kind === "hr") {
      laid.push({ b, h: 16 });
      totalH += 16;
    } else if (b.kind === "heading") {
      const sz = b.level === 1 ? 14.5 : b.level === 2 ? 13.5 : 13;
      const lines = layoutRuns(b.runs, innerW, sz, "text", "semibold");
      const topGap = i > 0 ? 8 : 0;
      const h = topGap + lines.length * (sz + 7) + 4;
      laid.push({ b, h, lines, topGap, lineH: sz + 7 });
      totalH += h;
    } else if (b.kind === "code") {
      const h = 16 + b.lines.length * 17 + 10;
      laid.push({ b, h });
      totalH += h;
    } else if (b.kind === "quote") {
      const lines = layoutRuns(b.runs, Math.max(60, innerW - 14), baseSize, "secondary");
      const h = lines.length * 19 + 10;
      laid.push({ b, h, lines });
      totalH += h;
    } else if (b.kind === "list") {
      const indent = b.marker.length > 2 && b.marker !== "bullet" && b.marker !== "checked" && b.marker !== "unchecked" ? 26 : 20;
      const lines = layoutRuns(b.runs, Math.max(60, innerW - indent), baseSize, baseColor);
      const h = lines.length * 20 + 6;
      laid.push({ b, h, lines, indent });
      totalH += h;
    } else if (b.kind === "sub") {
      const lines = layoutRuns(b.runs, innerW, 11.5, "muted");
      const h = lines.length * 18 + 8;
      laid.push({ b, h, lines });
      totalH += h;
    } else if (b.kind === "para") {
      const lines = layoutRuns(b.runs, innerW, baseSize, baseColor);
      const h = lines.length * 20 + 10;
      laid.push({ b, h, lines });
      totalH += h;
    }
  }
  return { laid, totalH };
}

function drawInlineLines(lines, x, y, lineH, idPrefix) {
  let cy = y;
  for (let li = 0; li < lines.length; li++) {
    const line = lines[li];
    for (let si = 0; si < line.length; si++) {
      const sp = line[si];
      const sx = x + sp.x;
      if (sp.kind === "code") {
        diri.draw.rect(sx, cy - 1, sp.w, lineH - 2, "surface", 4, "border", 1);
        diri.draw.text(sp.text, sx + 4, cy + 1, Math.max(10, sp.w - 8), sp.size, "text", "mono");
      } else if (sp.kind === "link" && sp.url) {
        const hitId = `${idPrefix}:${li}:${si}`;
        const clicked = diri.ui.hit(hitId, sx, cy, sp.w, lineH);
        const hov = diri.ui.hovered(hitId);
        if (hov) diri.ui.setCursor("pointer");
        diri.draw.text(sp.text, sx, cy, sp.w + 2, sp.size, hov ? "text" : "series-0", sp.style);
        if (clicked) diri.nav.openUrl(sp.url);
      } else {
        diri.draw.text(sp.text, sx, cy, sp.w + 2, sp.size, sp.color, sp.style);
      }
    }
    cy += lineH;
  }
}

function drawMarkdownBlocks(laid, lx, y0, innerW, idPrefix, clipTop, clipBottom) {
  let cy = y0;
  for (let i = 0; i < laid.length; i++) {
    const item = laid[i];
    const b = item.b;
    if (item.h === 0) continue;
    const endY = cy + item.h;
    if (endY < clipTop || cy > clipBottom) {
      cy = endY;
      continue;
    }

    if (b.kind === "badges") {
      let bx = lx;
      let by = cy;
      for (const badge of b.items) {
        const estW = Math.ceil(diri.draw.textMeasure(badge.label, 11.5, "medium")) + 18;
        if (bx > lx && bx + estW > lx + innerW) {
          bx = lx;
          by += 28;
        }
        const pw = diri.ui.pill(badge.label, bx, by, 22, badge.tone);
        bx += (pw || estW) + 6;
      }
    } else if (b.kind === "image") {
      if (item.st && item.st.status === "ok" && item.st.img) {
        diri.draw.image(item.st.img, lx, cy + 2, item.drawW, item.drawH, 8);
      } else if (item.st && item.st.status === "loading") {
        diri.draw.rect(lx, cy + 2, Math.min(innerW, 220), 26, "surface", 6, "border", 1);
        diri.draw.text(b.alt ? `Loading ${b.alt}…` : "Loading image…", lx + 10, cy + 8, Math.min(innerW, 200), 11.5, "muted");
      } else if (b.alt && b.url) {
        const hitId = `${idPrefix}:img:${i}`;
        const label = `Open image: ${b.alt}`;
        const tw = Math.min(innerW, Math.ceil(diri.draw.textMeasure(label, 12, "regular")) + 4);
        if (diri.ui.hit(hitId, lx, cy + 4, tw, 20)) diri.nav.openUrl(b.url);
        diri.draw.text(label, lx, cy + 6, tw, 12, "series-0");
      }
    } else if (b.kind === "table") {
      if (item.stacked) {
        let ry = cy + 2;
        for (let ri = 0; ri < item.cards.length; ri++) {
          const card = item.cards[ri];
          if (ri > 0) diri.draw.rect(lx, ry - 4, innerW, 1, "border");
          let py = ry + 2;
          for (let pi = 0; pi < card.pairs.length; pi++) {
            const pair = card.pairs[pi];
            drawInlineLines(pair.lines, lx + 4, py, item.cellLineH, `${idPrefix}:ts:${i}:${ri}:${pi}`);
            py += pair.h;
          }
          ry += card.h;
        }
      } else {
        const boxH = item.h - 12;
        diri.draw.rect(lx, cy, innerW, boxH, "bg", 6, "border", 1);
        diri.draw.rect(lx + 1, cy + 1, innerW - 2, item.headH - 1, "surface", 5);
        diri.draw.rect(lx, cy + item.headH, innerW, 1, "border");
        let cx = lx;
        for (let c = 0; c < item.colWidths.length; c++) {
          drawInlineLines(item.headCells[c], cx + item.padX, cy + item.padY, item.cellLineH, `${idPrefix}:th:${i}:${c}`);
          cx += item.colWidths[c];
        }
        let ry = cy + item.headH;
        for (let ri = 0; ri < item.bodyRows.length; ri++) {
          const row = item.bodyRows[ri];
          if (ri > 0) diri.draw.rect(lx, ry, innerW, 1, "border");
          let rx = lx;
          for (let c = 0; c < item.colWidths.length; c++) {
            drawInlineLines(row.cells[c], rx + item.padX, ry + item.padY, item.cellLineH, `${idPrefix}:td:${i}:${ri}:${c}`);
            rx += item.colWidths[c];
          }
          ry += row.h;
        }
      }
    } else if (b.kind === "hr") {
      diri.ui.divider(lx, cy + 6, innerW);
    } else if (b.kind === "heading") {
      drawInlineLines(item.lines, lx, cy + item.topGap, item.lineH, `${idPrefix}:h:${i}`);
    } else if (b.kind === "code") {
      const boxH = item.h - 8;
      diri.draw.rect(lx, cy, innerW, boxH, "surface", 6, "border", 1);
      let ly = cy + 8;
      for (const cl of b.lines) {
        diri.draw.text(cl, lx + 10, ly, Math.max(40, innerW - 20), 11.5, "text", "mono");
        ly += 17;
      }
    } else if (b.kind === "quote") {
      diri.draw.rect(lx + 2, cy + 2, 2, item.h - 10, "border-strong", 1);
      drawInlineLines(item.lines, lx + 14, cy, 19, `${idPrefix}:q:${i}`);
    } else if (b.kind === "list") {
      if (b.marker === "bullet") {
        diri.draw.rect(lx + 6, cy + 7, 4, 4, "muted", 2);
      } else if (b.marker === "checked" || b.marker === "unchecked") {
        diri.draw.rect(lx + 3, cy + 4, 11, 11, b.marker === "checked" ? "good" : "surface", 3, "border-strong", 1);
        if (b.marker === "checked") diri.draw.icon(lx + 4, cy + 5, 9, "check", "primary-fg");
      } else {
        diri.draw.text(b.marker, lx, cy, item.indent - 4, 12, "muted", "tabular");
      }
      drawInlineLines(item.lines, lx + item.indent, cy, 20, `${idPrefix}:l:${i}`);
    } else if (b.kind === "sub") {
      drawInlineLines(item.lines, lx, cy, 18, `${idPrefix}:s:${i}`);
    } else if (b.kind === "para") {
      drawInlineLines(item.lines, lx, cy, 20, `${idPrefix}:p:${i}`);
    }

    cy = endY;
  }
}

// ── Filtering & repo grouping ────────────────────────────────────────────────

function tabItems() {
  return items.filter((n) => {
    const m = isMuted(n);
    if (tab === "muted") return m;
    if (m) return false;
    if (tab === "issues" && (!n.subject || n.subject.type !== "Issue")) return false;
    if (tab === "direct" && !DIRECT_REASONS.has(n.reason)) return false;
    return true;
  });
}

function repoChoices() {
  const counts = {};
  const newest = {};
  for (const n of tabItems()) {
    const r = repoName(n);
    if (!r) continue;
    const low = r.toLowerCase();
    counts[low] = (counts[low] || 0) + 1;
    const ts = Date.parse(n.updated_at || "") || 0;
    if (!newest[low] || ts > newest[low]) newest[low] = ts;
  }
  const curLow = currentRepo.toLowerCase();
  if (curLow && tab !== "muted" && !matchingMuteRule(curLow) && !(curLow in counts)) {
    counts[curLow] = 0;
    newest[curLow] = 0;
  }
  const list = Object.keys(counts).map((low) => {
    const match = items.find((n) => repoName(n).toLowerCase() === low);
    const full = match ? repoName(match) : currentRepo;
    return {
      low,
      full,
      short: shortRepo(full),
      count: counts[low],
      newest: newest[low] || 0,
      isCurrent: low === curLow,
    };
  });
  list.sort((a, b) => {
    if (a.isCurrent !== b.isCurrent) return a.isCurrent ? -1 : 1;
    if (b.count !== a.count) return b.count - a.count;
    return b.newest - a.newest;
  });
  return list;
}

function visibleItems() {
  const q = query.trim().toLowerCase();
  return tabItems().filter((n) => {
    if (repoFilter && repoName(n).toLowerCase() !== repoFilter) return false;
    if (!q) return true;
    const title = ((n.subject && n.subject.title) || "").toLowerCase();
    const repo = repoName(n).toLowerCase();
    const reason = reasonLabel(n).toLowerCase();
    return title.includes(q) || repo.includes(q) || reason.includes(q);
  });
}

function displayRows() {
  const list = visibleItems();
  if (sortMode !== "repo" || repoFilter) {
    return list.map((n) => ({ kind: "item", item: n }));
  }
  const groups = new Map();
  for (const n of list) {
    const r = repoName(n) || "Other";
    const low = r.toLowerCase();
    if (!groups.has(low)) {
      groups.set(low, { repo: r, low, items: [], hasDirect: false, newest: 0 });
    }
    const g = groups.get(low);
    g.items.push(n);
    if (DIRECT_REASONS.has(n.reason) || (n.subject && n.subject.type === "Issue")) {
      g.hasDirect = true;
    }
    const ts = Date.parse(n.updated_at || "") || 0;
    if (ts > g.newest) g.newest = ts;
  }
  const curLow = currentRepo.toLowerCase();
  const ordered = Array.from(groups.values()).sort((a, b) => {
    const aCur = curLow && a.low === curLow;
    const bCur = curLow && b.low === curLow;
    if (aCur !== bCur) return aCur ? -1 : 1;
    if (a.hasDirect !== b.hasDirect) return a.hasDirect ? -1 : 1;
    return b.newest - a.newest;
  });
  const rows = [];
  for (const g of ordered) {
    rows.push({ kind: "group", repo: g.repo, count: g.items.length });
    for (const n of g.items) rows.push({ kind: "item", item: n });
  }
  return rows;
}

function orderedVisibleItems() {
  return displayRows()
    .filter((r) => r.kind === "item")
    .map((r) => r.item);
}

function currentItem() {
  const list = orderedVisibleItems();
  return list.find((n) => n.id === selectedId) || list[0] || null;
}

function ensureValidSelection() {
  const list = orderedVisibleItems();
  if (!list.some((n) => n.id === selectedId)) {
    selectedId = list[0] ? list[0].id : "";
    if (!selectedId) detailOpen = false;
    else loadDetail(list[0]);
  }
}

async function refreshChat() {
  try {
    activeChat = await diri.threads.active();
  } catch {
    activeChat = null;
  }
}

async function detectProjectRepo() {
  try {
    const r = await diri.exec("gh", ["repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"]);
    if (r.code === 0 && r.stdout) {
      const name = r.stdout.trim();
      if (/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/.test(name)) {
        currentRepo = name;
        return;
      }
    }
  } catch {}
  currentRepo = "";
}

async function loadDetail(n, force = false) {
  if (!n || !n.id) return;
  const cached = detailCache[n.id];
  if (!force && cached && (cached.loading || cached.loaded)) return;
  const subPath = apiPath(n.subject && n.subject.url);
  const cmtPath = apiPath(n.subject && n.subject.latest_comment_url);
  if (!subPath) {
    detailCache[n.id] = { loading: false, loaded: true, subject: null, comment: null, commentBlocks: [], bodyBlocks: [], err: "" };
    return;
  }
  detailCache[n.id] = { loading: true, loaded: false, subject: null, comment: null, commentBlocks: [], bodyBlocks: [], err: "" };
  try {
    // Request full+json so GitHub returns both Markdown `body` and `body_html` (with signed private image URLs).
    const fullHeader = ["api", "-H", "Accept: application/vnd.github.full+json"];
    const subReq = diri.exec("gh", [...fullHeader, subPath]);
    const cmtReq =
      cmtPath && cmtPath !== subPath
        ? diri.exec("gh", [...fullHeader, cmtPath])
        : Promise.resolve(null);
    const [subRes, cmtRes] = await Promise.all([subReq, cmtReq]);
    const subject = subRes && subRes.code === 0 ? JSON.parse(subRes.stdout || "null") : null;
    const comment = cmtRes && cmtRes.code === 0 ? JSON.parse(cmtRes.stdout || "null") : null;
    const commentBlocks = comment && comment.body ? parseMarkdown(comment.body, comment.body_html || "") : [];
    const bodyBlocks = subject && subject.body ? parseMarkdown(subject.body, subject.body_html || "") : [];
    detailCache[n.id] = {
      loading: false,
      loaded: true,
      subject,
      comment,
      commentBlocks,
      bodyBlocks,
      err: subRes && subRes.code !== 0 ? (subRes.stderr || "").trim().split("\n")[0] : "",
    };
  } catch (e) {
    detailCache[n.id] = { loading: false, loaded: true, subject: null, comment: null, commentBlocks: [], bodyBlocks: [], err: String(e.message || e) };
  }
}

async function loadNotifications(keepDetail = true) {
  const seq = ++loadSeq;
  loading = true;
  errorMsg = "";
  await Promise.all([refreshChat(), detectProjectRepo()]);
  if (seq !== loadSeq) return;

  try {
    const collected = [];
    const seen = new Set();

    const repoReq = currentRepo
      ? diri.exec("gh", ["api", `repos/${currentRepo}/notifications?all=false&per_page=50`]).catch(() => null)
      : Promise.resolve(null);

    const firstReq = diri.exec("gh", ["api", "notifications?all=false&per_page=50&page=1"]);
    const [repoRes, firstRes] = await Promise.all([repoReq, firstReq]);
    if (seq !== loadSeq) return;

    if (firstRes.code !== 0) {
      const err = (firstRes.stderr || "").trim();
      items = [];
      if (err.includes("gh auth login") || err.includes("not logged") || err.includes("401")) {
        errorMsg = "Sign in with gh auth login in a terminal to load notifications.";
      } else {
        errorMsg = err.split("\n")[0] || "Couldn't load notifications.";
      }
      loading = false;
      return;
    }

    const addBatch = (raw) => {
      const parsed = JSON.parse(raw || "[]");
      const batch = Array.isArray(parsed) ? parsed : [];
      for (const n of batch) {
        if (n && n.id && !seen.has(n.id)) {
          seen.add(n.id);
          collected.push(n);
        }
      }
      return batch.length;
    };

    const firstLen = addBatch(firstRes.stdout);
    if (repoRes && repoRes.code === 0) {
      try {
        addBatch(repoRes.stdout);
      } catch {}
    }

    if (firstLen >= 50) {
      for (let page = 2; page <= 3; page++) {
        const unmutedCount = collected.filter((n) => !isMuted(n)).length;
        if (unmutedCount >= 20) break;
        const r = await diri.exec("gh", ["api", `notifications?all=false&per_page=50&page=${page}`]);
        if (seq !== loadSeq) return;
        if (r.code !== 0) break;
        const got = addBatch(r.stdout);
        if (got < 50) break;
      }
    }

    collected.sort((a, b) => (Date.parse(b.updated_at || "") || 0) - (Date.parse(a.updated_at || "") || 0));

    items = collected;
    if (!keepDetail) detailCache = {};
    loading = false;
    ensureValidSelection();
    const cur = currentItem();
    if (cur) loadDetail(cur, !keepDetail);
  } catch (e) {
    if (seq !== loadSeq) return;
    items = [];
    const msg = String(e.message || e);
    errorMsg = msg.includes("isn't installed")
      ? "GitHub CLI (gh) is not installed."
      : msg;
    loading = false;
  }
}

async function markDone(n) {
  if (!n || !/^\d+$/.test(String(n.id))) return;
  const listBefore = orderedVisibleItems();
  const idx = listBefore.findIndex((x) => x.id === n.id);
  items = items.filter((x) => x.id !== n.id);
  const listAfter = orderedVisibleItems();
  if (listAfter.length > 0) {
    const next = listAfter[Math.min(idx, listAfter.length - 1)];
    selectedId = next.id;
    loadDetail(next);
  } else {
    selectedId = "";
    detailOpen = false;
  }
  try {
    const r = await diri.exec("gh", ["api", "-X", "PATCH", `notifications/threads/${n.id}`]);
    if (r.code !== 0) flash("Couldn't mark as done on GitHub.");
  } catch {
    flash("Couldn't mark as done on GitHub.");
  }
}

async function sendToChat(n) {
  await refreshChat();
  if (!activeChat) {
    flash("Open a chat beside this tab first.");
    return;
  }
  const det = detailCache[n.id];
  const repo = repoName(n);
  const num = subjectNumber(n, det);
  const title = (n.subject && n.subject.title) || "(untitled)";
  const lines = [
    `Look at ${typeLabel(n)} ${repo}${num ? ` ${num}` : ""}: ${title}`,
    webUrl(n, det),
  ];
  if (det && det.comment && det.comment.body) {
    const who = (det.comment.user && det.comment.user.login) || "commenter";
    lines.push("", `Latest comment (@${who}):`, plainSummary(det.comment.body).slice(0, 1200));
  }
  if (det && det.subject && det.subject.body) {
    lines.push("", "Description:", plainSummary(det.subject.body).slice(0, 1500));
  }
  try {
    await diri.threads.send(activeChat.id, lines.join("\n"));
    flash(`Sent to ${activeChat.title || "chat"}`);
  } catch (e) {
    flash(String(e.message || e));
  }
}

function wrapPlainTitle(text, maxW, size, style, maxLines) {
  const out = [];
  if (!text || maxW < 40) return out;
  const words = text.trim().split(/\s+/);
  let line = "";
  for (const w of words) {
    const cand = line ? `${line} ${w}` : w;
    if (!line || diri.draw.textMeasure(cand, size, style) <= maxW) {
      line = cand;
    } else {
      out.push(line);
      if (out.length >= maxLines) return out;
      line = w;
    }
  }
  if (line) out.push(line);
  return out;
}

function drawHeader(w) {
  const pad = 16;
  let x = pad;
  const narrow = w < 640;

  if (narrow && detailOpen) {
    if (diri.ui.button("back", "Back", x, 9, 54, 26, "ghost")) {
      detailOpen = false;
    }
    const cur = currentItem();
    if (cur) {
      const repo = repoName(cur);
      const num = subjectNumber(cur, detailCache[cur.id]);
      const tag = num ? `${repo} ${num}` : repo;
      diri.draw.text(tag, x + 64, 15, Math.max(40, w - pad - x - 64), 12, "muted", "regular", "right");
    }
    diri.draw.rect(0, 44, w, 1, "border");
    return 45;
  }

  const tabs = [
    { id: "inbox", label: "Inbox" },
    { id: "issues", label: "Issues" },
    { id: "direct", label: "Direct" },
  ];
  if (muted.length > 0) tabs.push({ id: "muted", label: "Muted" });

  for (const t of tabs) {
    const tw = Math.ceil(diri.draw.textMeasure(t.label, 12.5, "regular")) + 20;
    if (diri.ui.tab(`tab:${t.id}`, t.label, x, 9, tw, 26, tab === t.id)) {
      if (tab !== t.id) {
        tab = t.id;
        repoFilter = "";
        ensureValidSelection();
      }
    }
    x += tw + 4;
  }

  const refW = 28;
  const refX = w - pad - refW;
  if (diri.ui.button("refresh", "", refX, 9, refW, 26, "ghost", loading)) {
    loadNotifications(false);
  }
  diri.draw.icon(refX + 7, 15, 14, "refresh-cw-01", loading ? "muted" : "secondary");

  let rightEdge = refX - 6;

  if (!repoFilter) {
    const sortLabel = sortMode === "repo" ? "By repo" : "Recent";
    const sortW = Math.ceil(diri.draw.textMeasure(sortLabel, 12, "regular")) + 20;
    if (rightEdge - sortW > x + 8) {
      const sortX = rightEdge - sortW;
      if (diri.ui.button("sort-mode", sortLabel, sortX, 9, sortW, 26, sortMode === "repo" ? "secondary" : "ghost")) {
        toggleSortMode();
      }
      rightEdge = sortX - 6;
    }
  }

  const searchW = Math.min(190, rightEdge - x - 8);
  if (searchW >= 96) {
    const inp = diri.ui.input("search", "Filter", rightEdge - searchW, 9, searchW, 26);
    if (inp.changed) {
      query = inp.value;
      ensureValidSelection();
    }
  }

  diri.draw.rect(0, 44, w, 1, "border");

  const repos = repoChoices();
  if (repos.length > 1 || (repos.length === 1 && currentRepo)) {
    let rx = pad;
    const maxX = w - pad;
    const allW = Math.ceil(diri.draw.textMeasure("All repos", 11.5, "regular")) + 16;
    if (diri.ui.tab("repo:all", "All repos", rx, 50, allW, 24, repoFilter === "")) {
      if (repoFilter !== "") {
        repoFilter = "";
        ensureValidSelection();
      }
    }
    rx += allW + 4;
    for (const rc of repos) {
      const label = rc.count > 0 ? `${rc.short} ${rc.count}` : rc.short;
      const rw = Math.ceil(diri.draw.textMeasure(label, 11.5, "regular")) + 16;
      if (rx + rw > maxX) break;
      if (diri.ui.tab(`repo:${rc.low}`, label, rx, 50, rw, 24, repoFilter === rc.low)) {
        repoFilter = repoFilter === rc.low ? "" : rc.low;
        ensureValidSelection();
      }
      rx += rw + 4;
    }
    diri.draw.rect(0, 80, w, 1, "border");
    return 81;
  }

  return 45;
}

function drawList(x, y, w, h, narrow) {
  if (loading && items.length === 0) {
    diri.draw.text("Loading notifications…", x + 16, y + 20, w - 32, 13, "muted");
    return;
  }
  if (errorMsg) {
    diri.draw.text(errorMsg, x + 16, y + 20, w - 32, 13, "secondary");
    return;
  }

  let listY = y;
  let listH = h;
  if (tab === "muted" && muted.length > 0) {
    let rx = x + 16;
    let ry = y + 10;
    const maxX = x + w - 16;
    for (const rule of muted) {
      const label = `Unmute ${rule}`;
      const bw = Math.ceil(diri.draw.textMeasure(label, 11.5, "regular")) + 20;
      if (rx + bw > maxX && rx > x + 16) {
        rx = x + 16;
        ry += 30;
      }
      if (diri.ui.button(`unmute:${rule}`, label, rx, ry, bw, 24, "outline")) {
        removeMuteRule(rule);
      }
      rx += bw + 6;
    }
    const barEnd = ry + 34;
    diri.draw.rect(x, barEnd, w, 1, "border");
    listY = barEnd + 1;
    listH = Math.max(0, h - (listY - y));
  }

  const rows = displayRows();
  if (rows.length === 0) {
    let empty = "All caught up.";
    if (query.trim()) empty = "No matching notifications.";
    else if (repoFilter) empty = `No unread notifications for ${shortRepo(repoFilter)}.`;
    else if (tab === "issues") empty = "No unread issues.";
    else if (tab === "direct") empty = "No direct mentions or review requests.";
    else if (tab === "muted") empty = "No unread notifications in muted repos.";
    diri.draw.text(empty, x + 16, listY + 20, w - 32, 13, "muted");
    return;
  }

  const groupH = 30;
  const rowH = 54;
  let contentH = 16;
  for (const r of rows) contentH += r.kind === "group" ? groupH : rowH;

  const top = listY + 8 - diri.ui.scroll(x, listY, w, listH, contentH);
  diri.draw.clipPush(x, listY, w, listH);

  const cur = currentItem();
  let ry = top;
  for (let i = 0; i < rows.length; i++) {
    const entry = rows[i];
    if (entry.kind === "group") {
      if (ry + groupH >= listY && ry <= listY + listH) {
        const gh = diri.ui.row(`grp:${entry.repo}`, x + 8, ry, w - 16, groupH - 2, false);
        const hovered = Boolean(gh & 2);
        const muteW = hovered && tab !== "muted" ? 50 : 0;
        diri.draw.text(entry.repo, x + 18, ry + 8, Math.max(40, w - 36 - muteW), 11.5, "secondary", "medium");
        if (muteW > 0) {
          if (diri.ui.button(`gmute:${entry.repo}`, "Mute", x + w - 16 - muteW, ry + 3, muteW, 22, "ghost")) {
            addMuteRule(entry.repo);
          }
        } else {
          const cnt = String(entry.count);
          const cw = Math.ceil(diri.draw.textMeasure(cnt, 11, "tabular")) + 6;
          diri.draw.text(cnt, x + w - 18 - cw, ry + 8, cw, 11, "muted", "tabular", "right");
        }
      }
      ry += groupH;
      continue;
    }

    const n = entry.item;
    if (ry + rowH >= listY && ry <= listY + listH) {
      const isSel = cur && cur.id === n.id;
      const r = diri.ui.row(`notif:${n.id}`, x + 8, ry, w - 16, rowH - 2, isSel);
      if (r & 1) {
        selectedId = n.id;
        if (narrow) detailOpen = true;
        loadDetail(n);
      }

      diri.draw.rect(x + 18, ry + 15, 7, 7, dotColor(n), 3.5);

      const hovered = Boolean(r & 2);
      const doneW = hovered ? 52 : 0;
      const when = ago(n.updated_at, true);
      const whenW = hovered ? 0 : Math.ceil(diri.draw.textMeasure(when, 11, "tabular")) + 8;
      const titleX = x + 34;
      const rightReserve = Math.max(doneW, whenW);
      const titleW = Math.max(40, w - 34 - rightReserve - 18);

      const title = (n.subject && n.subject.title) || "(untitled)";
      diri.draw.text(title, titleX, ry + 9, titleW, 13, "text", "medium");
      if (hovered) {
        if (diri.ui.button(`rowdone:${n.id}`, "Done", x + w - 16 - doneW, ry + 13, doneW, 24, "secondary")) {
          markDone(n);
        }
      } else {
        diri.draw.text(when, x + w - 16 - whenW, ry + 11, whenW, 11, "muted", "tabular", "right");
      }

      const showRepo = sortMode !== "repo" && !repoFilter;
      const meta = [showRepo ? repoName(n) : "", typeLabel(n), reasonLabel(n)].filter(Boolean).join(" · ");
      diri.draw.text(meta, titleX, ry + 30, Math.max(40, w - 34 - (hovered ? doneW + 10 : 18)), 11.5, "muted");
    }
    ry += rowH;
  }

  diri.draw.clipPop();
}

function drawDetail(x, y, w, h) {
  const n = currentItem();
  if (!n) {
    if (!loading && !errorMsg) {
      const msg = orderedVisibleItems().length === 0 ? "" : "Select a notification.";
      if (msg) diri.draw.text(msg, x + 20, y + 20, w - 40, 13, "muted");
    }
    return;
  }

  const det = detailCache[n.id];
  const pad = 20;
  const innerW = Math.max(120, w - pad * 2);
  const repo = repoName(n);
  const org = orgOf(repo);
  const rule = matchingMuteRule(repo);

  const title = (n.subject && n.subject.title) || "(untitled)";
  const titleLines = wrapPlainTitle(title, innerW, 15, "semibold", 3);

  const actions = [];
  if (activeChat) {
    actions.push({ id: `send:${n.id}`, label: "Send to chat", variant: "primary", onClick: () => sendToChat(n) });
  }
  actions.push({ id: `done:${n.id}`, label: "Done", variant: activeChat ? "outline" : "secondary", onClick: () => markDone(n) });
  actions.push({ id: `open:${n.id}`, label: "Open on GitHub", variant: "outline", onClick: () => diri.nav.openUrl(webUrl(n, det)) });
  if (rule) {
    actions.push({ id: `unmute-d:${n.id}`, label: `Unmute ${rule}`, variant: "ghost", onClick: () => removeMuteRule(rule) });
  } else {
    if (repo) {
      actions.push({ id: `muterepo:${n.id}`, label: "Mute repo", variant: "ghost", onClick: () => addMuteRule(repo) });
    }
    if (org) {
      actions.push({ id: `muteorg:${n.id}`, label: `Mute ${org}/*`, variant: "ghost", onClick: () => addMuteRule(`${org}/*`) });
    }
  }

  let actionRows = 1;
  {
    let bx = 0;
    for (const act of actions) {
      const bw = Math.ceil(diri.draw.textMeasure(act.label, 12.5, act.variant === "primary" ? "medium" : "regular")) + 24;
      if (bx + bw > innerW && bx > 0) {
        bx = 0;
        actionRows++;
      }
      bx += bw + 8;
    }
  }

  const commentLayout =
    det && det.commentBlocks && det.commentBlocks.length > 0
      ? measureMarkdownBlocks(det.commentBlocks, innerW, 12.5, "text")
      : { laid: [], totalH: 0 };
  const bodyLayout =
    det && det.bodyBlocks && det.bodyBlocks.length > 0
      ? measureMarkdownBlocks(det.bodyBlocks, innerW, 12.5, "secondary")
      : { laid: [], totalH: 0 };

  let estH = 92 + titleLines.length * 22 + actionRows * 34;
  if (notice) estH += 22;
  if (det && (det.loading || det.err)) estH += 40;
  if (commentLayout.laid.length) estH += 46 + commentLayout.totalH;
  if (bodyLayout.laid.length) estH += 46 + bodyLayout.totalH;

  const top = y + 16 - diri.ui.scroll(x, y, w, h, estH);
  diri.draw.clipPush(x, y, w, h);

  let cy = top;
  const lx = x + pad;

  for (const tl of titleLines) {
    diri.draw.text(tl, lx, cy, innerW, 15, "text", "semibold");
    cy += 22;
  }
  cy += 2;

  const num = subjectNumber(n, det);
  const stateStr =
    det && det.subject
      ? det.subject.merged
        ? "Merged"
        : det.subject.draft
          ? "Draft"
          : det.subject.state === "closed"
            ? "Closed"
            : det.subject.state === "open"
              ? "Open"
              : ""
      : "";
  const sub = [num ? `${repo} ${num}` : repo, typeLabel(n), stateStr, reasonLabel(n), ago(n.updated_at)]
    .filter(Boolean)
    .join(" · ");
  diri.draw.text(sub, lx, cy, innerW, 12, "muted");
  cy += 24;

  let bx = lx;
  for (const act of actions) {
    const bw = Math.ceil(diri.draw.textMeasure(act.label, 12.5, act.variant === "primary" ? "medium" : "regular")) + 24;
    if (bx + bw > lx + innerW && bx > lx) {
      bx = lx;
      cy += 34;
    }
    if (diri.ui.button(act.id, act.label, bx, cy, bw, 28, act.variant)) {
      act.onClick();
    }
    bx += bw + 8;
  }
  cy += 38;

  if (notice) {
    diri.draw.text(notice, lx, cy, innerW, 12, "secondary");
    cy += 22;
  }

  if (det && det.loading) {
    diri.ui.divider(lx, cy, innerW);
    cy += 16;
    diri.draw.text("Loading details…", lx, cy, innerW, 12, "muted");
    cy += 24;
  } else if (det && det.err) {
    diri.ui.divider(lx, cy, innerW);
    cy += 16;
    diri.draw.text(det.err, lx, cy, innerW, 12, "muted");
    cy += 24;
  }

  const clipTop = y - 40;
  const clipBottom = y + h + 40;

  if (commentLayout.laid.length > 0) {
    diri.ui.divider(lx, cy, innerW);
    cy += 14;
    const who = (det.comment.user && det.comment.user.login) || "comment";
    const when = ago(det.comment.updated_at || det.comment.created_at);
    diri.draw.text("Latest comment", lx, cy, 140, 12.5, "text", "medium");
    diri.draw.text(when ? `${who} · ${when}` : who, lx + 120, cy, innerW - 120, 12, "muted", "regular", "right");
    cy += 24;
    drawMarkdownBlocks(commentLayout.laid, lx, cy, innerW, `cm:${n.id}`, clipTop, clipBottom);
    cy += commentLayout.totalH + 8;
  }

  if (bodyLayout.laid.length > 0) {
    diri.ui.divider(lx, cy, innerW);
    cy += 14;
    const who = (det.subject.user && det.subject.user.login) || "";
    const when = ago(det.subject.created_at);
    diri.draw.text(typeLabel(n) === "PR" ? "Pull request" : "Description", lx, cy, 140, 12.5, "text", "medium");
    if (who) {
      diri.draw.text(when ? `${who} · ${when}` : who, lx + 120, cy, innerW - 120, 12, "muted", "regular", "right");
    }
    cy += 24;
    drawMarkdownBlocks(bodyLayout.laid, lx, cy, innerW, `bd:${n.id}`, clipTop, clipBottom);
    cy += bodyLayout.totalH + 8;
  }

  diri.draw.clipPop();
}

globalThis.plugin = {
  async init() {
    await loadPrefs();
    diri.on("shown", () => loadNotifications(true));
    diri.on("project", () => {
      repoFilter = "";
      loadNotifications(true);
    });
    diri.on("threads", () => refreshChat());
    setInterval(() => {
      if (!loading) loadNotifications(true);
    }, 60000);
    await loadNotifications(false);
  },

  render(view) {
    const { w, h } = view;
    const bodyY = drawHeader(w);
    const bodyH = Math.max(0, h - bodyY);
    const narrow = w < 640;

    if (narrow) {
      if (detailOpen) drawDetail(0, bodyY, w, bodyH);
      else drawList(0, bodyY, w, bodyH, true);
      return;
    }

    const listW = Math.round(Math.min(430, Math.max(270, w * 0.44)));
    drawList(0, bodyY, listW, bodyH, false);
    diri.draw.rect(listW, bodyY, 1, bodyH, "border");
    drawDetail(listW + 1, bodyY, w - listW - 1, bodyH);
  },

  key(ev) {
    const list = orderedVisibleItems();
    if (ev.key === "Escape" && detailOpen) {
      detailOpen = false;
      return;
    }
    if (ev.key === "ArrowDown" || ev.key === "ArrowUp") {
      if (!list.length) return;
      const idx = Math.max(0, list.findIndex((n) => n.id === selectedId));
      const next = ev.key === "ArrowDown" ? Math.min(list.length - 1, idx + 1) : Math.max(0, idx - 1);
      selectedId = list[next].id;
      loadDetail(list[next]);
    } else if (ev.key === "Enter" && selectedId) {
      const cur = currentItem();
      if (cur) {
        detailOpen = true;
        loadDetail(cur);
      }
    } else if (ev.key === "Backspace" || ev.key === "Delete") {
      const cur = currentItem();
      if (cur) markDone(cur);
    }
  },

  paneContext() {
    const n = currentItem();
    if (!n) return "";
    const det = detailCache[n.id];
    const repo = repoName(n);
    const num = subjectNumber(n, det);
    const title = (n.subject && n.subject.title) || "(untitled)";
    const lines = [
      `GitHub ${typeLabel(n)} ${repo}${num ? ` ${num}` : ""}: ${title}`,
      `Reason: ${reasonLabel(n)} · ${webUrl(n, det)}`,
    ];
    if (det && det.comment && det.comment.body) {
      const who = (det.comment.user && det.comment.user.login) || "commenter";
      lines.push(`Latest comment (${who}): ${plainSummary(det.comment.body).slice(0, 260)}`);
    } else if (det && det.subject && det.subject.body) {
      lines.push(`Body: ${plainSummary(det.subject.body).slice(0, 260)}`);
    }
    return lines.join("\n");
  },
};
