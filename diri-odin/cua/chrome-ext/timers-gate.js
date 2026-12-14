// Diri: runs at document_start in every page while agents own tabs, just before timers.js
// (see background.js, markAgentTabs). Only documents loaded in an agent tab carry the
// "diri-agent" server timing; anywhere else this tells timers.js to leave the page alone.
(() => {
  let agent = false;
  try {
    const nav = performance.getEntriesByType("navigation")[0];
    agent = !!nav && nav.serverTiming.some((e) => e.name === "diri-agent");
  } catch {}
  if (!agent) window.__diriSkip = true;
})();
