// Stands in for a password manager: focus a field and it puts a page of its own next to it.
document.addEventListener("focusin", (e) => {
  if (e.target.type !== "email" || document.querySelector("autofill-menu")) return;
  const host = document.createElement("autofill-menu");
  const frame = document.createElement("iframe");
  frame.src = chrome.runtime.getURL("menu.html");
  const r = e.target.getBoundingClientRect();
  frame.style.cssText = `position:fixed;left:${r.left}px;top:${r.bottom + 4}px;width:220px;height:60px;border:1px solid #ccc;background:#fff`;
  host.attachShadow({ mode: "closed" }).append(frame);
  document.documentElement.append(host);
});
