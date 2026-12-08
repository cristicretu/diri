// Diri Tab Bridge — zero-interference background tab bridge for `diri-cua`.
// Attaches `chrome.debugger` strictly to the specific tab leased by an agent,
// leaving the user's active tab, window focus, and cursor completely untouched.

const BRIDGE_URL = "ws://127.0.0.1:9444";
const attachedTabs = new Set();
let ws = null;
let reconnectTimer = null;

function connect() {
  if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) {
    return;
  }
  try {
    ws = new WebSocket(BRIDGE_URL);
  } catch {
    scheduleReconnect();
    return;
  }

  ws.onopen = () => {
    send({ ev: "hello", kind: "chrome-extension", version: "0.1.0" });
  };

  ws.onmessage = async (event) => {
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch {
      return;
    }
    const { id, op } = msg;
    try {
      if (op === "list_tabs") {
        const tabs = await chrome.tabs.query({});
        send({
          id,
          ok: true,
          tabs: tabs
            .filter((t) => typeof t.id === "number" && t.url && !t.url.startsWith("chrome://"))
            .map((t) => ({
              tabId: t.id,
              windowId: t.windowId,
              active: Boolean(t.active),
              title: t.title || "",
              url: t.url || "",
              attached: attachedTabs.has(t.id),
            })),
        });
      } else if (op === "attach") {
        const tabId = Number(msg.tabId);
        if (!attachedTabs.has(tabId)) {
          await chrome.debugger.attach({ tabId }, "1.3");
          attachedTabs.add(tabId);
        }
        send({ id, ok: true, tabId });
      } else if (op === "detach") {
        const tabId = Number(msg.tabId);
        if (attachedTabs.has(tabId)) {
          await chrome.debugger.detach({ tabId });
          attachedTabs.delete(tabId);
        }
        send({ id, ok: true, tabId });
      } else if (op === "cdp") {
        const tabId = Number(msg.tabId);
        if (!attachedTabs.has(tabId)) {
          await chrome.debugger.attach({ tabId }, "1.3");
          attachedTabs.add(tabId);
        }
        const result = await chrome.debugger.sendCommand(
          { tabId },
          msg.method,
          msg.params || {}
        );
        send({ id, ok: true, result: result || {} });
      } else if (op === "spawn_tab") {
        // Opens a new background tab without activating it or stealing focus
        const tab = await chrome.tabs.create({
          url: msg.url || "about:blank",
          active: false,
        });
        send({ id, ok: true, tabId: tab.id, url: tab.url || msg.url || "about:blank" });
      } else {
        send({ id, ok: false, error: `Unknown op: ${op}` });
      }
    } catch (err) {
      send({ id, ok: false, error: String(err && err.message ? err.message : err) });
    }
  };

  ws.onclose = () => {
    ws = null;
    scheduleReconnect();
  };
  ws.onerror = () => {
    try { ws && ws.close(); } catch {}
  };
}

function send(obj) {
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify(obj));
  }
}

function scheduleReconnect() {
  if (reconnectTimer) return;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connect();
  }, 2000);
}

chrome.debugger.onDetach.addListener((source) => {
  if (source && typeof source.tabId === "number") {
    attachedTabs.delete(source.tabId);
  }
});

connect();
