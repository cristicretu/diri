// Pull requests: open PRs, CI checks and review comments beside your chat.

const FILTERS = [
  { id: "open", label: "Open" },
  { id: "mine", label: "Mine" },
  { id: "review", label: "Needs review" },
];

const PR_FIELDS =
  "number,title,headRefName,baseRefName,author,isDraft,reviewDecision,statusCheckRollup,updatedAt,url,additions,deletions,mergeable";

let filter = "open";
let query = "";
let prs = [];
let selected = 0; // PR number, 0 = none
let detailOpen = false; // narrow layout: showing detail instead of list
let detailCache = {}; // number -> { loading, reviews, comments, files, err }
let branch = "";
let activeChat = null;
let loading = true;
let errorMsg = "";
let sentNotice = "";
let sentNoticeTimer = null;
let loadSeq = 0;

function flash(msg) {
  sentNotice = msg;
  if (sentNoticeTimer) clearTimeout(sentNoticeTimer);
  sentNoticeTimer = setTimeout(() => {
    sentNotice = "";
  }, 3500);
}

function ago(iso) {
  if (!iso) return "";
  const ms = Date.now() - Date.parse(iso);
  if (!isFinite(ms) || ms < 0) return "";
  const s = Math.floor(ms / 1000);
  if (s < 60) return "just now";
  const m = Math.floor(s / 60);
  if (m < 60) return `${m}m ago`;
  const h = Math.floor(m / 60);
  if (h < 24) return `${h}h ago`;
  const d = Math.floor(h / 24);
  if (d < 30) return `${d}d ago`;
  return new Date(iso).toLocaleDateString("en-US", { month: "short", day: "numeric" });
}

function summarizeChecks(rollup) {
  const list = Array.isArray(rollup) ? rollup : [];
  let passed = 0;
  let failed = 0;
  let pending = 0;
  const items = [];
  for (const c of list) {
    const name = c.name || c.context || "Check";
    const status = (c.status || "").toUpperCase();
    const conc = (c.conclusion || c.state || "").toUpperCase();
    const url = c.detailsUrl || c.targetUrl || "";
    let state = "pending";
    if (
      conc === "SUCCESS" ||
      conc === "NEUTRAL" ||
      conc === "SKIPPED"
    ) {
      state = "good";
      passed++;
    } else if (
      conc === "FAILURE" ||
      conc === "TIMED_OUT" ||
      conc === "CANCELLED" ||
      conc === "ACTION_REQUIRED" ||
      conc === "STARTUP_FAILURE" ||
      conc === "ERROR"
    ) {
      state = "bad";
      failed++;
    } else if (status === "COMPLETED" && !conc) {
      state = "good";
      passed++;
    } else {
      state = "warn";
      pending++;
    }
    items.push({ name, state, conc: conc || status || "PENDING", url });
  }
  // Failing first, then running, then passed.
  const order = { bad: 0, warn: 1, good: 2 };
  items.sort((a, b) => (order[a.state] ?? 3) - (order[b.state] ?? 3));
  return { total: items.length, passed, failed, pending, items };
}

function checkColor(summary) {
  if (!summary.total) return "muted";
  if (summary.failed > 0) return "bad";
  if (summary.pending > 0) return "warn";
  return "good";
}

function reviewText(pr) {
  if (pr.isDraft) return "Draft";
  if (pr.reviewDecision === "CHANGES_REQUESTED") return "Changes requested";
  if (pr.reviewDecision === "APPROVED") return "Approved";
  if (pr.reviewDecision === "REVIEW_REQUIRED") return "Review needed";
  return "";
}

function visiblePrs() {
  const q = query.trim().toLowerCase();
  if (!q) return prs;
  return prs.filter((p) => {
    const num = `#${p.number}`;
    const title = (p.title || "").toLowerCase();
    const head = (p.headRefName || "").toLowerCase();
    const author = (p.author && p.author.login ? p.author.login : "").toLowerCase();
    return num.includes(q) || title.includes(q) || head.includes(q) || author.includes(q);
  });
}

function currentPr() {
  const list = visiblePrs();
  return list.find((p) => p.number === selected) || list[0] || null;
}

async function refreshChat() {
  try {
    activeChat = await diri.threads.active();
  } catch {
    activeChat = null;
  }
}

async function loadDetail(num, force = false) {
  if (!num) return;
  const cached = detailCache[num];
  if (!force && cached && (cached.loading || cached.loaded)) return;
  detailCache[num] = { loading: true, loaded: false, reviews: [], comments: [], files: [], err: "" };
  try {
    const r = await diri.exec("gh", [
      "pr",
      "view",
      String(num),
      "--json",
      "reviews,comments,files",
    ]);
    if (r.code !== 0) {
      detailCache[num] = { loading: false, loaded: true, reviews: [], comments: [], files: [], err: (r.stderr || "").trim() };
      return;
    }
    const d = JSON.parse(r.stdout || "{}");
    const reviews = (d.reviews || []).filter((rv) => (rv.body && rv.body.trim()) || rv.state === "CHANGES_REQUESTED");
    const comments = (d.comments || []).filter((cm) => cm.body && cm.body.trim());
    const files = d.files || [];
    detailCache[num] = { loading: false, loaded: true, reviews, comments, files, err: "" };
  } catch (e) {
    detailCache[num] = { loading: false, loaded: true, reviews: [], comments: [], files: [], err: String(e.message || e) };
  }
}

async function loadPrs(keepDetail = true) {
  const seq = ++loadSeq;
  loading = true;
  errorMsg = "";
  try {
    const st = await diri.git.status();
    branch = st ? st.branch || "" : "";
  } catch {
    branch = "";
  }
  await refreshChat();

  const args = ["pr", "list", "--state", "open", "--limit", "40", "--json", PR_FIELDS];
  if (filter === "mine") args.push("--author", "@me");
  else if (filter === "review") args.push("--search", "review-requested:@me");

  try {
    const r = await diri.exec("gh", args);
    if (seq !== loadSeq) return;
    if (r.code !== 0) {
      const err = (r.stderr || "").trim();
      prs = [];
      if (err.includes("not a git repository") || err.includes("no git remotes")) {
        errorMsg = "No GitHub repository for this project.";
      } else if (err.includes("gh auth login") || err.includes("not logged")) {
        errorMsg = "Sign in with gh auth login in a terminal to load pull requests.";
      } else {
        errorMsg = err.split("\n")[0] || "Couldn't load pull requests.";
      }
      loading = false;
      return;
    }
    const parsed = JSON.parse(r.stdout || "[]");
    prs = (Array.isArray(parsed) ? parsed : []).map((p) => ({
      ...p,
      _checks: summarizeChecks(p.statusCheckRollup),
    }));
    // Prefer PR matching current branch on first load.
    if (!prs.some((p) => p.number === selected)) {
      const onBranch = branch && prs.find((p) => p.headRefName === branch);
      selected = onBranch ? onBranch.number : prs[0] ? prs[0].number : 0;
    }
    if (!keepDetail) detailCache = {};
    loading = false;
    if (selected) loadDetail(selected, !keepDetail);
  } catch (e) {
    if (seq !== loadSeq) return;
    prs = [];
    const msg = String(e.message || e);
    errorMsg = msg.includes("isn't installed")
      ? "GitHub CLI (gh) is not installed."
      : msg;
    loading = false;
  }
}

function parseRunJob(url) {
  if (!url) return null;
  const m = url.match(/\/actions\/runs\/(\d+)(?:\/job\/(\d+))?/);
  return m ? { runId: m[1], jobId: m[2] || "" } : null;
}

async function sendToChat(text, label) {
  await refreshChat();
  if (!activeChat) {
    flash("Open a chat beside this tab first.");
    return;
  }
  try {
    await diri.threads.send(activeChat.id, text);
    flash(`Sent to ${activeChat.title || "chat"}`);
  } catch (e) {
    flash(String(e.message || e));
  }
}

async function sendPrToChat(pr) {
  const det = detailCache[pr.number];
  const lines = [
    `Look at PR #${pr.number} (${pr.headRefName}): ${pr.title}`,
    pr.url,
  ];
  const failed = pr._checks.items.filter((c) => c.state === "bad");
  if (failed.length) {
    lines.push("", `Failing checks (${failed.length}):`);
    for (const c of failed.slice(0, 6)) lines.push(`- ${c.name} (${c.conc})`);
  }
  if (det && det.reviews.length) {
    const last = det.reviews[det.reviews.length - 1];
    const who = last.author ? last.author.login : "reviewer";
    lines.push("", `Review (${who}): ${last.body.trim().slice(0, 400)}`);
  }
  await sendToChat(lines.join("\n"));
}

async function sendCheckToChat(pr, check) {
  const lines = [
    `Fix failing check "${check.name}" on PR #${pr.number} (${pr.headRefName}): ${pr.title}`,
  ];
  if (check.url) lines.push(check.url);
  const ids = parseRunJob(check.url);
  if (ids) {
    try {
      const args = ["run", "view", ids.runId, "--log-failed"];
      if (ids.jobId) args.push("--job", ids.jobId);
      // Stay well inside Diri's 5s click-gesture window before threads.send.
      const r = await Promise.race([
        diri.exec("gh", args),
        new Promise((res) => setTimeout(() => res(null), 2500)),
      ]);
      if (r && r.code === 0 && r.stdout && r.stdout.trim()) {
        const tail = r.stdout.trim().split("\n").slice(-35).join("\n");
        lines.push("", "Failure log tail:", "```", tail.slice(-3000), "```");
      }
    } catch {}
  }
  await sendToChat(lines.join("\n"));
}

async function sendNoteToChat(pr, author, body) {
  const text = [
    `Address this review comment on PR #${pr.number} (${pr.headRefName}):`,
    `@${author}: ${body.trim().slice(0, 1200)}`,
  ].join("\n\n");
  await sendToChat(text);
}

function drawStatusDot(x, y, colorName) {
  diri.draw.rect(x, y, 7, 7, colorName, 3.5);
}

function drawHeader(w) {
  const pad = 16;
  let x = pad;
  const narrow = w < 640;

  if (narrow && detailOpen) {
    if (diri.ui.button("back", "Back", x, 9, 54, 26, "ghost")) {
      detailOpen = false;
    }
    const pr = currentPr();
    if (pr) {
      diri.draw.text(`#${pr.number}`, w - pad - 60, 15, 60, 12, "muted", "tabular", "right");
    }
    diri.draw.rect(0, 44, w, 1, "border");
    return;
  }

  for (const f of FILTERS) {
    const tw = Math.ceil(diri.draw.textMeasure(f.label, 12.5, "regular")) + 20;
    if (diri.ui.tab(`filter:${f.id}`, f.label, x, 9, tw, 26, filter === f.id)) {
      if (filter !== f.id) {
        filter = f.id;
        loadPrs(true);
      }
    }
    x += tw + 4;
  }

  const refW = 28;
  const refX = w - pad - refW;
  if (diri.ui.button("refresh", "", refX, 9, refW, 26, "ghost", loading)) {
    loadPrs(false);
  }
  diri.draw.icon(refX + 7, 15, 14, "refresh-cw-01", loading ? "muted" : "secondary");

  const searchW = Math.min(200, refX - x - 12);
  if (searchW >= 110) {
    const inp = diri.ui.input("search", "Filter", refX - searchW - 8, 9, searchW, 26);
    if (inp.changed) query = inp.value;
  }

  diri.draw.rect(0, 44, w, 1, "border");
}

function drawList(x, y, w, h, narrow) {
  const list = visiblePrs();
  if (loading && prs.length === 0) {
    diri.draw.text("Loading pull requests…", x + 16, y + 20, w - 32, 13, "muted");
    return;
  }
  if (errorMsg) {
    diri.draw.text(errorMsg, x + 16, y + 20, w - 32, 13, "secondary");
    return;
  }
  if (list.length === 0) {
    const empty = query.trim() ? "No matching pull requests." : "No open pull requests.";
    diri.draw.text(empty, x + 16, y + 20, w - 32, 13, "muted");
    return;
  }

  const rowH = 54;
  const contentH = list.length * rowH + 16;
  const top = y + 8 - diri.ui.scroll(x, y, w, h, contentH);
  diri.draw.clipPush(x, y, w, h);

  const cur = currentPr();
  for (let i = 0; i < list.length; i++) {
    const pr = list[i];
    const ry = top + i * rowH;
    if (ry + rowH < y || ry > y + h) continue;
    const isSel = cur && cur.number === pr.number;
    const r = diri.ui.row(`pr:${pr.number}`, x + 8, ry, w - 16, rowH - 2, isSel);
    if (r & 1) {
      selected = pr.number;
      if (narrow) detailOpen = true;
      loadDetail(pr.number);
    }

    drawStatusDot(x + 18, ry + 15, checkColor(pr._checks));

    const stats = `+${pr.additions || 0} -${pr.deletions || 0}`;
    const statsW = Math.ceil(diri.draw.textMeasure(stats, 11, "tabular")) + 8;
    const titleX = x + 34;
    const titleW = Math.max(40, w - 34 - statsW - 18);
    diri.draw.text(pr.title || "(untitled)", titleX, ry + 9, titleW, 13, isSel ? "text" : "text", "medium");
    diri.draw.text(stats, x + w - 16 - statsW, ry + 11, statsW, 11, "muted", "tabular", "right");

    const author = pr.author && pr.author.login ? pr.author.login : "";
    const rev = reviewText(pr);
    const metaParts = [`#${pr.number}`, pr.headRefName || "", author, ago(pr.updatedAt)].filter(Boolean);
    if (rev) metaParts.push(rev);
    diri.draw.text(metaParts.join(" · "), titleX, ry + 30, Math.max(40, w - 50), 11.5, "muted");
  }

  diri.draw.clipPop();
}

function drawDetail(x, y, w, h) {
  const pr = currentPr();
  if (!pr) {
    if (!loading && !errorMsg) {
      diri.draw.text("Select a pull request.", x + 20, y + 20, w - 40, 13, "muted");
    }
    return;
  }

  const det = detailCache[pr.number];
  const pad = 20;
  const innerW = Math.max(120, w - pad * 2);

  // Measure content height for scroll area.
  const checks = pr._checks.items;
  const reviews = det ? det.reviews : [];
  const comments = det ? det.comments : [];
  const notes = [
    ...reviews.map((rv) => ({
      key: `rv:${rv.id || rv.submittedAt}`,
      author: rv.author ? rv.author.login : "reviewer",
      body: rv.body || (rv.state === "CHANGES_REQUESTED" ? "Requested changes" : ""),
      when: ago(rv.submittedAt),
    })),
    ...comments.map((cm) => ({
      key: `cm:${cm.id || cm.createdAt}`,
      author: cm.author ? cm.author.login : "commenter",
      body: cm.body || "",
      when: ago(cm.createdAt),
    })),
  ].slice(-12);

  let estH = 128;
  if (checks.length) estH += 34 + checks.length * 32 + 16;
  if (notes.length) estH += 34 + notes.length * 52 + 16;
  if (det && det.files.length) estH += 34 + Math.min(det.files.length, 12) * 24 + 16;

  const top = y + 16 - diri.ui.scroll(x, y, w, h, estH);
  diri.draw.clipPush(x, y, w, h);

  let cy = top;
  const lx = x + pad;

  // Title & metadata
  diri.draw.text(pr.title || "(untitled)", lx, cy, innerW, 15, "text", "semibold");
  cy += 24;
  const author = pr.author && pr.author.login ? pr.author.login : "";
  const sub = [`#${pr.number}`, pr.headRefName, author, ago(pr.updatedAt), `+${pr.additions || 0} -${pr.deletions || 0}`]
    .filter(Boolean)
    .join(" · ");
  diri.draw.text(sub, lx, cy, innerW, 12, "muted");
  cy += 24;

  // Primary actions
  let bx = lx;
  if (activeChat) {
    const sendW = Math.ceil(diri.draw.textMeasure("Send to chat", 12.5, "medium")) + 26;
    if (diri.ui.button(`send-pr:${pr.number}`, "Send to chat", bx, cy, sendW, 28, "primary")) {
      sendPrToChat(pr);
    }
    bx += sendW + 8;
  }
  const openW = Math.ceil(diri.draw.textMeasure("Open on GitHub", 12.5, "regular")) + 26;
  if (diri.ui.button(`open-pr:${pr.number}`, "Open on GitHub", bx, cy, openW, 28, activeChat ? "outline" : "secondary", !pr.url)) {
    diri.nav.openUrl(pr.url);
  }
  cy += 38;

  if (sentNotice) {
    diri.draw.text(sentNotice, lx, cy, innerW, 12, "good");
    cy += 22;
  }

  // Checks section (only when checks exist)
  if (checks.length > 0) {
    diri.ui.divider(lx, cy, innerW);
    cy += 14;
    const summaryParts = [];
    if (pr._checks.failed) summaryParts.push(`${pr._checks.failed} failed`);
    if (pr._checks.pending) summaryParts.push(`${pr._checks.pending} running`);
    if (pr._checks.passed) summaryParts.push(`${pr._checks.passed} passed`);
    diri.draw.text("Checks", lx, cy, 100, 12.5, "text", "medium");
    diri.draw.text(summaryParts.join(", "), lx + 70, cy, innerW - 70, 12, "muted", "tabular", "right");
    cy += 24;

    for (let i = 0; i < checks.length; i++) {
      const c = checks[i];
      const rowId = `chk:${pr.number}:${i}`;
      const rh = 30;
      const r = diri.ui.row(rowId, lx - 6, cy, innerW + 12, rh, false);
      drawStatusDot(lx + 2, cy + 11, c.state);
      const canFix = c.state === "bad" && Boolean(activeChat);
      const fixW = canFix ? 86 : 0;
      const statusW = canFix ? 0 : 72;
      diri.draw.text(c.name, lx + 16, cy + 7, Math.max(40, innerW - 22 - fixW - statusW), 12.5, c.state === "bad" ? "text" : "secondary");
      if (canFix) {
        if ((r & 2) || (r & 1)) {
          if (diri.ui.button(`fix:${pr.number}:${i}`, "Fix in chat", lx + innerW - fixW, cy + 3, fixW, 24, "secondary") || (r & 1)) {
            sendCheckToChat(pr, c);
          }
        } else {
          diri.draw.text("Failed", lx + innerW - fixW, cy + 8, fixW, 11.5, "bad", "regular", "right");
        }
      } else {
        const label = c.state === "good" ? "Passed" : c.state === "bad" ? "Failed" : "Running";
        diri.draw.text(label, lx + innerW - statusW, cy + 8, statusW, 11.5, c.state === "good" ? "muted" : c.state, "regular", "right");
      }
      cy += rh + 2;
    }
    cy += 10;
  }

  // Reviews & comments section (only when present)
  if (notes.length > 0) {
    diri.ui.divider(lx, cy, innerW);
    cy += 14;
    diri.draw.text("Comments", lx, cy, innerW, 12.5, "text", "medium");
    cy += 24;

    for (let i = 0; i < notes.length; i++) {
      const n = notes[i];
      const rh = 48;
      const r = diri.ui.row(`note:${pr.number}:${i}`, lx - 6, cy, innerW + 12, rh, false);
      const meta = n.when ? `${n.author} · ${n.when}` : n.author;
      const btnW = activeChat && (r & 2) ? 92 : 0;
      diri.draw.text(meta, lx, cy + 6, Math.max(40, innerW - btnW - 8), 11.5, "muted");
      const oneLine = n.body.replace(/\s+/g, " ").trim();
      diri.draw.text(oneLine, lx, cy + 24, Math.max(40, innerW - btnW - 8), 12.5, "text");
      if (btnW > 0) {
        if (diri.ui.button(`snote:${pr.number}:${i}`, "Send to chat", lx + innerW - btnW, cy + 12, btnW, 24, "secondary")) {
          sendNoteToChat(pr, n.author, n.body);
        }
      } else if (r & 1 && activeChat) {
        sendNoteToChat(pr, n.author, n.body);
      }
      cy += rh + 4;
    }
    cy += 10;
  } else if (det && det.loading) {
    diri.draw.text("Loading details…", lx, cy + 6, innerW, 12, "muted");
    cy += 28;
  }

  // Changed files (only when loaded and non-empty)
  if (det && det.files.length > 0) {
    diri.ui.divider(lx, cy, innerW);
    cy += 14;
    diri.draw.text(`Files (${det.files.length})`, lx, cy, innerW, 12.5, "text", "medium");
    cy += 22;
    for (const f of det.files.slice(0, 12)) {
      const diff = `+${f.additions || 0} -${f.deletions || 0}`;
      const dw = Math.ceil(diri.draw.textMeasure(diff, 11, "tabular")) + 8;
      diri.draw.text(f.path || "", lx, cy + 3, Math.max(40, innerW - dw - 8), 12, "secondary", "mono");
      diri.draw.text(diff, lx + innerW - dw, cy + 4, dw, 11, "muted", "tabular", "right");
      cy += 22;
    }
  }

  diri.draw.clipPop();
}

globalThis.plugin = {
  async init() {
    diri.on("git", () => loadPrs(true));
    diri.on("project", () => {
      selected = 0;
      detailCache = {};
      loadPrs(false);
    });
    diri.on("shown", () => loadPrs(true));
    diri.on("threads", () => refreshChat());
    await loadPrs(false);
  },

  render(view) {
    const { w, h } = view;
    drawHeader(w);
    const bodyY = 45;
    const bodyH = Math.max(0, h - bodyY);
    const narrow = w < 640;

    if (narrow) {
      if (detailOpen) drawDetail(0, bodyY, w, bodyH);
      else drawList(0, bodyY, w, bodyH, true);
      return;
    }

    const listW = Math.round(Math.min(420, Math.max(260, w * 0.44)));
    drawList(0, bodyY, listW, bodyH, false);
    diri.draw.rect(listW, bodyY, 1, bodyH, "border");
    drawDetail(listW + 1, bodyY, w - listW - 1, bodyH);
  },

  key(ev) {
    const list = visiblePrs();
    if (ev.key === "Escape" && detailOpen) {
      detailOpen = false;
      return;
    }
    if (ev.key === "ArrowDown" || ev.key === "ArrowUp") {
      if (!list.length) return;
      const idx = Math.max(0, list.findIndex((p) => p.number === selected));
      const next = ev.key === "ArrowDown" ? Math.min(list.length - 1, idx + 1) : Math.max(0, idx - 1);
      selected = list[next].number;
      loadDetail(selected);
    } else if (ev.key === "Enter" && selected) {
      detailOpen = true;
      loadDetail(selected);
    }
  },

  paneContext() {
    const pr = currentPr();
    if (!pr) return "";
    const lines = [
      `PR #${pr.number} (${pr.headRefName}): ${pr.title}`,
      `Checks: ${pr._checks.passed} passed, ${pr._checks.failed} failed, ${pr._checks.pending} running`,
    ];
    const failed = pr._checks.items.filter((c) => c.state === "bad").map((c) => c.name);
    if (failed.length) lines.push(`Failing: ${failed.slice(0, 5).join(", ")}`);
    const det = detailCache[pr.number];
    if (det && det.reviews.length) {
      const rv = det.reviews[det.reviews.length - 1];
      const who = rv.author ? rv.author.login : "reviewer";
      lines.push(`Review (${who}): ${(rv.body || rv.state || "").replace(/\s+/g, " ").slice(0, 220)}`);
    }
    return lines.join("\n");
  },
};
