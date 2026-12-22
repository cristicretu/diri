// Git Graph Viewer — First-party Diri plugin (QuickJS-NG, 100% native 120Hz GPU DAG)
// Renders branch & merge topology using Odin's anti-aliased Bezier curves and virtualized rows.

(function () {
  "use strict";

  const state = {
    commits: [],
    layout: [], // per-commit: { lane, colorIdx, edges: [{ fromLane, toLane, colorIdx, merge }] }
    maxLanes: 1,
    branch: "",
    dirty: 0,
    cwd: "",
    selectedSha: "",
    filter: "",
    loaded: false,
  };

  function computeDagLayout(commits) {
    const activeLanes = []; // commit sha expected next in each lane
    const laneColors = [];  // persistent color index per lane slot
    let nextColor = 0;
    const rows = [];
    let maxL = 1;

    for (let i = 0; i < commits.length; i++) {
      const c = commits[i];
      let lane = activeLanes.indexOf(c.sha);
      let colorIdx = 0;
      const hadParentStub = lane !== -1;

      if (lane === -1) {
        // Find an empty lane slot or allocate a new one
        lane = activeLanes.indexOf(null);
        if (lane === -1) {
          lane = activeLanes.length;
          activeLanes.push(c.sha);
          colorIdx = nextColor++ % 8;
          laneColors.push(colorIdx);
        } else {
          activeLanes[lane] = c.sha;
          colorIdx = nextColor++ % 8;
          laneColors[lane] = colorIdx;
        }
      } else {
        colorIdx = laneColors[lane] || 0;
      }

      // Close duplicate lanes converging onto this commit (branch merge point)
      const incoming = [];
      for (let l = 0; l < activeLanes.length; l++) {
        if (l !== lane && activeLanes[l] === c.sha) {
          incoming.push({ fromLane: l, toLane: lane, colorIdx: laneColors[l] || 0 });
          activeLanes[l] = null;
        }
      }

      // Pass-through rails before advancing to parents
      const passLanes = [];
      for (let l = 0; l < activeLanes.length; l++) {
        if (l !== lane && activeLanes[l] !== null) {
          passLanes.push({ lane: l, colorIdx: laneColors[l] || 0 });
        }
      }

      const parents = Array.isArray(c.parents) ? c.parents : [];
      const outgoing = [];
      if (parents.length === 0) {
        activeLanes[lane] = null;
      } else {
        // First parent continues straight in the same lane
        activeLanes[lane] = parents[0];
        outgoing.push({ fromLane: lane, toLane: lane, colorIdx: colorIdx, merge: false });

        // Additional parents (merge commits) branch out to an existing or new lane
        for (let p = 1; p < parents.length; p++) {
          const psha = parents[p];
          let targetLane = activeLanes.indexOf(psha);
          let pCol = 0;
          if (targetLane === -1) {
            targetLane = activeLanes.indexOf(null);
            if (targetLane === -1) {
              targetLane = activeLanes.length;
              activeLanes.push(psha);
              pCol = nextColor++ % 8;
              laneColors.push(pCol);
            } else {
              activeLanes[targetLane] = psha;
              pCol = nextColor++ % 8;
              laneColors[targetLane] = pCol;
            }
          } else {
            pCol = laneColors[targetLane] || 0;
          }
          outgoing.push({ fromLane: lane, toLane: targetLane, colorIdx: pCol, merge: true });
        }
      }

      // Trim trailing nulls
      while (activeLanes.length > 1 && activeLanes[activeLanes.length - 1] === null) {
        activeLanes.pop();
        laneColors.pop();
      }
      if (activeLanes.length > maxL) maxL = activeLanes.length;

      rows.push({
        lane: lane,
        colorIdx: colorIdx,
        hadParentStub: hadParentStub,
        isMerge: parents.length > 1,
        incoming: incoming,
        passLanes: passLanes,
        outgoing: outgoing,
      });
    }

    state.maxLanes = Math.min(maxL, 8);
    return rows;
  }

  function refreshGit() {
    try {
      const st = diri.git.status("") || {};
      state.branch = st.branch || "";
      state.dirty = st.dirty || 0;
      state.cwd = st.cwd || "";
    } catch (_) {}
    try {
      const log = diri.git.log("", 120);
      state.commits = Array.isArray(log) ? log : [];
      state.layout = computeDagLayout(state.commits);
      if (!state.selectedSha && state.commits.length > 0) {
        state.selectedSha = state.commits[0].sha;
      }
      state.loaded = true;
    } catch (_) {
      state.commits = [];
      state.layout = [];
    }
  }

  function formatAge(ts) {
    if (!ts) return "";
    const diff = Math.max(0, Math.floor(Date.now() / 1000) - ts);
    if (diff < 60) return "now";
    if (diff < 3600) return Math.floor(diff / 60) + "m";
    if (diff < 86400) return Math.floor(diff / 3600) + "h";
    if (diff < 86400 * 30) return Math.floor(diff / 86400) + "d";
    return Math.floor(diff / (86400 * 30)) + "mo";
  }

  function seriesColor(idx) {
    return diri.theme.color(diri.theme.SERIES_0 + (idx % 8));
  }

  globalThis.plugin = {
    init: function () {
      refreshGit();
    },

    paneContext: function () {
      const sel = state.commits.find((c) => c.sha === state.selectedSha);
      if (!sel) return "Git graph on branch " + (state.branch || "unknown");
      return "Git graph branch=" + state.branch + " selected_commit=" + sel.short + " author=" + sel.author + " subject=" + sel.subject;
    },

    render: function (ctx) {
      const w = ctx.w;
      const h = ctx.h;
      const pad = 24;
      const cText = diri.theme.color(diri.theme.TEXT);
      const cSec = diri.theme.color(diri.theme.TEXT_SECONDARY);
      const cMuted = diri.theme.color(diri.theme.TEXT_MUTED);
      const cBg = diri.theme.color(diri.theme.BG);

      // Compact controls row (tab title lives in Diri's native pane header)
      let y = 16;
      const btnTotalW = 74 + 8 + 82;
      const filtW = Math.max(120, Math.min(340, w - pad * 2 - btnTotalW - 16));
      const filt = diri.ui.input("gg_filter", "Filter commits, branches, or authors…", pad, y, filtW, 28);
      state.filter = (filt.value || "").trim().toLowerCase();

      let rx = w - pad;
      if (diri.ui.button("gg_refresh", "Refresh", rx - 74, y, 74, 28, 2, 0)) {
        refreshGit();
      }
      rx -= 82;
      if (diri.ui.button("gg_diff", "Open diff", rx - 82, y, 82, 28, 1, 0)) {
        try { diri.nav.openDiff(state.cwd, state.selectedSha); } catch (_) {}
      }
      rx -= 90;
      if (state.branch && rx > pad + filtW + 84) {
        diri.draw.text(state.branch, pad + filtW + 12, y + 5, rx - (pad + filtW + 16), 12.5, cMuted, 3, 0);
      }
      y += 40;

      // Filtered view
      const visible = [];
      for (let i = 0; i < state.commits.length; i++) {
        const c = state.commits[i];
        if (state.filter.length > 0) {
          const hay = (c.subject + " " + c.author + " " + c.short + " " + (c.refs || []).join(" ")).toLowerCase();
          if (hay.indexOf(state.filter) === -1) continue;
        }
        visible.push({ commit: c, lay: state.layout[i] || { lane: 0, colorIdx: 0, incoming: [], passLanes: [], outgoing: [] } });
      }

      // Reserve bottom detail bar when a commit is selected
      const selCommit = state.commits.find((c) => c.sha === state.selectedSha);
      const detailH = selCommit ? 66 : 0;
      const listTop = y;
      const listH = Math.max(100, h - listTop - detailH - 8);
      const rowH = 34;
      const contentH = visible.length * rowH + 12;
      const scrollY = diri.ui.scroll(pad, listTop, w - pad * 2, listH, contentH);

      const lanePitch = 16;
      const railW = Math.max(32, state.maxLanes * lanePitch + 16);
      const railX = pad + 10;

      diri.draw.clipPush(pad - 4, listTop, w - pad * 2 + 8, listH);

      // Virtualized visible window: O(visible rows) regardless of repo size!
      if (visible.length === 0) {
        diri.draw.text(state.filter.length > 0 ? "No matching commits" : "No git commits in this folder", pad, listTop + 12, w - pad * 2, 13, cMuted, 0, 0);
      }
      const startIdx = Math.max(0, Math.floor(scrollY / rowH) - 1);
      const endIdx = Math.min(visible.length, Math.ceil((scrollY + listH) / rowH) + 2);

      for (let i = startIdx; i < endIdx; i++) {
        const entry = visible[i];
        const c = entry.commit;
        const lay = entry.lay;
        const ry = listTop + i * rowH - scrollY;
        const midY = ry + rowH * 0.5;
        const isSel = c.sha === state.selectedSha;

        const rState = diri.ui.row("c_" + c.sha, pad, ry, w - pad * 2, rowH - 1, isSel);
        if ((rState & 1) !== 0) {
          state.selectedSha = c.sha;
        }

        // Draw DAG pass-through rails + Bezier curves (when unfiltered)
        if (state.filter.length === 0) {
          if (lay.hadParentStub) {
            const sx = railX + Math.min(lay.lane, 7) * lanePitch;
            diri.draw.line(sx, ry, sx, midY, 1.75, seriesColor(lay.colorIdx));
          }
          for (let k = 0; k < lay.passLanes.length; k++) {
            const pl = lay.passLanes[k];
            const lx = railX + Math.min(pl.lane, 7) * lanePitch;
            diri.draw.line(lx, ry, lx, ry + rowH, 1.75, seriesColor(pl.colorIdx));
          }
          for (let k = 0; k < lay.incoming.length; k++) {
            const e = lay.incoming[k];
            const x1 = railX + Math.min(e.fromLane, 7) * lanePitch;
            const x2 = railX + Math.min(e.toLane, 7) * lanePitch;
            diri.draw.curve(x1, ry, x1, midY, x2, ry + 4, x2, midY, 1.75, seriesColor(e.colorIdx));
          }
          for (let k = 0; k < lay.outgoing.length; k++) {
            const e = lay.outgoing[k];
            const x1 = railX + Math.min(e.fromLane, 7) * lanePitch;
            const x2 = railX + Math.min(e.toLane, 7) * lanePitch;
            if (e.fromLane === e.toLane) {
              diri.draw.line(x1, midY, x2, ry + rowH, 1.75, seriesColor(e.colorIdx));
            } else {
              diri.draw.curve(x1, midY, x1, ry + rowH - 4, x2, midY + 4, x2, ry + rowH, 1.75, seriesColor(e.colorIdx));
            }
          }
        }

        // Commit node dot (hollow ring for merge commits)
        const nx = railX + Math.min(lay.lane, 7) * lanePitch;
        const col = seriesColor(lay.colorIdx);
        const rad = lay.isMerge ? 4.5 : 3.8;
        if (lay.isMerge) {
          diri.draw.rect(nx - rad, midY - rad, rad * 2, rad * 2, cBg, rad, col, 1.8);
        } else {
          diri.draw.rect(nx - rad, midY - rad, rad * 2, rad * 2, col, rad, 0, 0);
        }

        // Ref pills (HEAD, branches, tags)
        let cx = pad + railW + 6;
        const refs = Array.isArray(c.refs) ? c.refs : [];
        for (let r = 0; r < Math.min(refs.length, 3); r++) {
          let rname = refs[r];
          let tone = 0;
          if (rname.indexOf("HEAD -> ") === 0) {
            rname = rname.slice(8);
            tone = 1;
          } else if (rname.indexOf("tag: ") === 0) {
            rname = rname.slice(5);
            tone = 3;
          }
          const pw = diri.ui.pill(rname, cx, ry + 7, 19, tone);
          cx += pw + 5;
        }

        // Right metadata adapts cleanly to split pane width (never overlaps subject!)
        const showAuthor = w >= 580;
        const rightMetaW = showAuthor ? 204 : 104;
        const metaX = w - pad - rightMetaW - 8;
        const subjW = metaX - cx - 12;
        if (subjW >= 24) {
          diri.draw.text(c.subject, cx, ry + 8, subjW, 13, cText, 0, 0);
        }

        if (showAuthor) {
          diri.draw.text(c.author, metaX, ry + 9, 92, 11.5, cMuted, 0, 2);
          diri.draw.text(formatAge(c.ts), metaX + 98, ry + 9, 34, 11.5, cMuted, 4, 2);
          diri.draw.text(c.short, metaX + 138, ry + 9, 64, 11.5, cSec, 3, 2);
        } else {
          diri.draw.text(formatAge(c.ts), metaX, ry + 9, 34, 11.5, cMuted, 4, 2);
          diri.draw.text(c.short, metaX + 40, ry + 9, 64, 11.5, cSec, 3, 2);
        }
      }

      diri.draw.clipPop();

      // Bottom selected commit footer
      if (selCommit) {
        const dy = h - detailH;
        diri.ui.divider(pad, dy, w - pad * 2);
        diri.draw.text(selCommit.subject, pad, dy + 12, Math.max(120, w - pad * 2 - 110), 13.5, cText, 1, 0);
        const sub = selCommit.short + "  ·  " + selCommit.author + (selCommit.parents && selCommit.parents.length > 1 ? "  ·  merge commit" : "");
        diri.draw.text(sub, pad, dy + 35, Math.max(120, w - pad * 2 - 110), 12, cMuted, 0, 0);
        if (diri.ui.button("gg_open_sel", "View diff", w - pad - 86, dy + 18, 86, 30, 0, 0)) {
          try { diri.nav.openDiff(state.cwd, selCommit.sha); } catch (_) {}
        }
      }
    },
  };
})();
