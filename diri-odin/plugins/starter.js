"use strict";

const { draw, ui } = diri;

/** @type {DiriThread[]} */
let threads = [];

async function read() {
  threads = await diri.threads.list();
}

/** @type {DiriPlugin} */
globalThis.plugin = {
  init() {
    diri.on("threads", read);
    return read();
  },

  render({ w }) {
    const working = threads.filter((t) => t.running);
    draw.text(working.length ? "Working now" : "No agent is working", 28, 24, w - 56, 15, "text", "medium");
    let y = 58;
    for (const t of working) {
      if (ui.row(t.id, 16, y, w - 32, 34) & 1) diri.nav.openThread(t.id);
      draw.text(t.title, 28, y + 9, w - 56);
      y += 36;
    }
  },
};
