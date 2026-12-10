// Writely content script: underlines mistakes in text boxes and offers fixes and
// AI rewrites, using the Writely app on this Mac through the background worker.
(() => {
  if (window.__writelyV2) return;
  window.__writelyV2 = true;

  const CHECK_DELAY = 650;
  const MAX_TEXT = 20000;
  const MODES = [
    ["fix", "Fix grammar", "✓"],
    ["improve", "Improve", "✦"],
    ["professional", "Professional", "◆"],
    ["friendly", "Friendly", "☺"],
    ["concise", "Shorter", "↘"],
    ["expand", "Longer", "↗"]
  ];
  const COLORS = { spelling: "#ef4444", grammar: "#f59e0b", punctuation: "#eab308", style: "#3b82f6" };

  let enabled = false;
  let editor = null; // the focused text box
  let snapshot = ""; // text the current issues belong to
  let issues = [];
  let marks = []; // [{issue, rects:[DOMRect-like]}]
  let checking = false;
  let offline = false;
  let checkTimer = null;
  let checkSeq = 0;
  let aiSeq = 0;
  const ignored = new Set();
  let popup = null; // {kind:"issue", id} | {kind:"panel"} | {kind:"ai", ...}
  let hoverTimer = null;
  let leaveTimer = null;
  let renderQueued = false;

  // ---------- editors ----------

  const TEXT_INPUT_TYPES = new Set(["text", ""]);

  function isEditable(el) {
    if (!(el instanceof HTMLElement) || el.closest("[data-writely-ui]")) return false;
    if (el.closest(".monaco-editor, .CodeMirror, .cm-editor, .ace_editor, [data-writely-ignore]")) return false;
    if (el.getAttribute("spellcheck") === "false" && el.closest("pre, code")) return false;
    if (el instanceof HTMLTextAreaElement) return !el.disabled && !el.readOnly;
    if (el instanceof HTMLInputElement) {
      const type = (el.getAttribute("type") || "").toLowerCase();
      if (!TEXT_INPUT_TYPES.has(type) || el.disabled || el.readOnly) return false;
      const hint = `${el.name} ${el.id} ${el.placeholder} ${el.autocomplete} ${el.getAttribute("aria-label") || ""}`.toLowerCase();
      return !/search|email|user|login|pass|code|otp|zip|postal|phone|card|cvc|url|address/.test(hint) || el.value.includes(" ");
    }
    return el.isContentEditable;
  }

  function editableRoot(el) {
    if (!(el instanceof HTMLElement)) return null;
    if (el instanceof HTMLTextAreaElement || el instanceof HTMLInputElement) return isEditable(el) ? el : null;
    if (!el.isContentEditable) return null;
    let root = el;
    while (root.parentElement && root.parentElement.isContentEditable) root = root.parentElement;
    return isEditable(root) ? root : null;
  }

  const isControl = (el) => el instanceof HTMLTextAreaElement || el instanceof HTMLInputElement;

  // ---------- text model for contenteditable ----------

  const BLOCK = /^(P|DIV|LI|UL|OL|H[1-6]|BLOCKQUOTE|PRE|TR|TABLE|SECTION|ARTICLE|HEADER|FOOTER|FIGCAPTION)$/;

  function readModel(el) {
    if (isControl(el)) return { text: el.value, parts: null };
    const parts = [];
    let text = "";
    const walk = (node) => {
      if (node.nodeType === Node.TEXT_NODE) {
        const value = node.nodeValue || "";
        parts.push({ node, start: text.length, end: text.length + value.length });
        text += value;
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      if (node.tagName === "BR") { text += "\n"; return; }
      if (node.getAttribute && node.getAttribute("contenteditable") === "false") return;
      const block = BLOCK.test(node.tagName);
      if (block && text && !text.endsWith("\n")) text += "\n";
      for (let child = node.firstChild; child; child = child.nextSibling) walk(child);
      if (block && text && !text.endsWith("\n")) text += "\n";
    };
    walk(el);
    return { text, parts };
  }

  function domPoint(parts, offset, preferEnd) {
    for (const part of parts) {
      if (offset < part.end || (offset === part.end && preferEnd)) {
        if (offset >= part.start) return { node: part.node, offset: offset - part.start };
      }
    }
    const last = parts[parts.length - 1];
    return last ? { node: last.node, offset: last.node.nodeValue.length } : null;
  }

  function domRange(parts, start, end) {
    const a = domPoint(parts, start, false);
    const b = domPoint(parts, end, true);
    if (!a || !b) return null;
    const range = document.createRange();
    try {
      range.setStart(a.node, a.offset);
      range.setEnd(b.node, b.offset);
    } catch {
      return null;
    }
    return range;
  }

  function modelOffset(parts, node, offset) {
    for (const part of parts) if (part.node === node) return part.start + Math.min(offset, part.end - part.start);
    return null;
  }

  function selectionOffsets(el) {
    if (isControl(el)) return { start: el.selectionStart ?? el.value.length, end: el.selectionEnd ?? el.value.length };
    const sel = window.getSelection();
    if (!sel || !sel.rangeCount || !el.contains(sel.anchorNode)) return null;
    const { parts } = readModel(el);
    const range = sel.getRangeAt(0);
    const start = modelOffset(parts, range.startContainer, range.startOffset);
    const end = modelOffset(parts, range.endContainer, range.endOffset);
    return start === null || end === null ? null : { start, end };
  }

  // ---------- geometry ----------

  const MIRROR_PROPS = ["fontFamily", "fontSize", "fontWeight", "fontStyle", "fontVariant", "letterSpacing", "lineHeight",
    "textTransform", "wordSpacing", "textIndent", "tabSize", "direction", "paddingTop", "paddingRight", "paddingBottom", "paddingLeft"];

  function controlRects(el, list) {
    const cs = getComputedStyle(el);
    const mirror = document.createElement("div");
    for (const p of MIRROR_PROPS) mirror.style[p] = cs[p];
    const padX = parseFloat(cs.paddingLeft) + parseFloat(cs.paddingRight);
    Object.assign(mirror.style, {
      position: "fixed", left: "0", top: "0", visibility: "hidden", pointerEvents: "none", overflow: "hidden",
      boxSizing: "content-box", border: "0", margin: "0",
      width: `${Math.max(1, el.clientWidth - padX)}px`,
      whiteSpace: el instanceof HTMLInputElement ? "pre" : "pre-wrap",
      overflowWrap: "break-word", wordBreak: cs.wordBreak
    });
    const text = el.value;
    const spans = [];
    let cursor = 0;
    for (const issue of list) {
      if (issue.location < cursor) continue;
      mirror.appendChild(document.createTextNode(text.slice(cursor, issue.location)));
      const span = document.createElement("span");
      span.textContent = text.slice(issue.location, issue.location + issue.length);
      mirror.appendChild(span);
      spans.push([issue, span]);
      cursor = issue.location + issue.length;
    }
    mirror.appendChild(document.createTextNode(text.slice(cursor) + "​"));
    document.documentElement.appendChild(mirror);
    const m = mirror.getBoundingClientRect();
    const e = el.getBoundingClientRect();
    const left = e.left + parseFloat(cs.borderLeftWidth) - el.scrollLeft - m.left;
    let top = e.top + parseFloat(cs.borderTopWidth) - el.scrollTop - m.top;
    if (el instanceof HTMLInputElement) {
      // Inputs centre their single line vertically.
      const contentH = el.clientHeight - parseFloat(cs.paddingTop) - parseFloat(cs.paddingBottom);
      const lineH = mirror.getBoundingClientRect().height - parseFloat(cs.paddingTop) - parseFloat(cs.paddingBottom);
      top += Math.max(0, (contentH - lineH) / 2);
    }
    const result = spans.map(([issue, span]) => ({
      issue,
      rects: [...span.getClientRects()].map((r) => ({ left: r.left + left, top: r.top + top, right: r.right + left, bottom: r.bottom + top, width: r.width, height: r.height }))
    }));
    mirror.remove();
    return result;
  }

  function computeMarks() {
    if (!editor || !editor.isConnected) return [];
    const visible = visibleIssues();
    if (!visible.length) return [];
    const box = editor.getBoundingClientRect();
    const clip = (r) => r.width > 0 && r.bottom > box.top - 1 && r.top < box.bottom + 1 && r.right > box.left - 1 && r.left < box.right + 1;
    let raw;
    if (isControl(editor)) {
      raw = controlRects(editor, visible);
    } else {
      const { parts } = readModel(editor);
      raw = visible.map((issue) => {
        const range = domRange(parts, issue.location, issue.location + issue.length);
        return { issue, rects: range ? [...range.getClientRects()] : [] };
      });
    }
    return raw.map((m) => ({ issue: m.issue, rects: m.rects.filter(clip) })).filter((m) => m.rects.length);
  }

  const visibleIssues = () => issues.filter((i) => !ignored.has(`${i.ruleID}|${i.original.toLowerCase()}`));

  // ---------- overlay ----------

  const host = document.createElement("div");
  host.setAttribute("data-writely-ui", "");
  host.style.cssText = "all:initial;position:fixed;inset:0;pointer-events:none;z-index:2147483646;";
  const shadow = host.attachShadow({ mode: "closed" });
  shadow.innerHTML = `
    <style>
      :host { all: initial; }
      * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
      svg { position: fixed; inset: 0; width: 100vw; height: 100vh; overflow: visible; pointer-events: none; }
      .badge { position: fixed; width: 24px; height: 24px; border-radius: 50%; border: 2px solid #fff; color: #fff;
        display: grid; place-items: center; font: 700 11px/1 -apple-system, sans-serif; cursor: pointer; pointer-events: auto;
        box-shadow: 0 2px 6px rgba(0,0,0,.25); transition: transform .12s ease; user-select: none; }
      .badge:hover { transform: scale(1.1); }
      .badge.ok { background: #16a34a; } .badge.warn { background: #ef4444; } .badge.soft { background: #f59e0b; }
      .badge.busy { background: #64748b; } .badge.off { background: #94a3b8; }
      .spin { width: 10px; height: 10px; border: 2px solid rgba(255,255,255,.4); border-top-color: #fff; border-radius: 50%; animation: s .8s linear infinite; }
      @keyframes s { to { transform: rotate(360deg); } }
      .card { position: fixed; pointer-events: auto; background: #fff; color: #111827; border-radius: 12px; padding: 12px 13px;
        box-shadow: 0 10px 30px rgba(0,0,0,.18), 0 0 0 1px rgba(0,0,0,.06); font-size: 13px; line-height: 1.4; max-width: 380px; }
      .head { display: flex; align-items: center; gap: 6px; color: #6b7280; font-size: 11px; font-weight: 600; margin-bottom: 8px; }
      .dot { width: 8px; height: 8px; border-radius: 50%; flex: none; }
      .x { margin-left: auto; cursor: pointer; padding: 2px 4px; border-radius: 4px; color: #9ca3af; }
      .x:hover { background: rgba(0,0,0,.06); color: #111; }
      .opts { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 8px; }
      .opt { border: 0; border-radius: 7px; padding: 5px 10px; font-size: 14px; font-weight: 600; cursor: pointer; background: #eef2ff; color: #1f2937; }
      .opt.primary { background: #2563eb; color: #fff; }
      .opt:hover { filter: brightness(.95); }
      .msg { color: #6b7280; font-size: 12px; margin-bottom: 8px; }
      .links { display: flex; gap: 14px; border-top: 1px solid #f1f5f9; padding-top: 8px; }
      .link { color: #2563eb; cursor: pointer; font-size: 12px; background: none; border: 0; padding: 0; }
      .link:hover { text-decoration: underline; }
      .list { max-height: 190px; overflow: auto; margin: 4px 0 8px; }
      .row { display: flex; align-items: center; gap: 7px; padding: 4px 0; font-size: 13px; }
      .row .orig { color: #6b7280; text-decoration: line-through; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; max-width: 110px; }
      .row .fix { color: #2563eb; font-weight: 600; cursor: pointer; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; max-width: 150px; }
      .row .note { color: #9ca3af; font-size: 11.5px; }
      .row .rx { margin-left: auto; color: #cbd5e1; cursor: pointer; }
      .btn { width: 100%; border: 0; border-radius: 8px; padding: 7px; font-weight: 600; cursor: pointer; background: #2563eb; color: #fff; font-size: 13px; margin-bottom: 8px; }
      .label { font-size: 10px; letter-spacing: .06em; color: #6b7280; font-weight: 700; margin: 4px 0 6px; }
      .grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 6px; }
      .mode { border: 0; border-radius: 8px; padding: 7px 4px; background: #f1f5f9; cursor: pointer; font-size: 11.5px; color: #1f2937; }
      .mode b { display: block; font-size: 14px; margin-bottom: 2px; }
      .mode:hover { background: #e2e8f0; }
      .result { white-space: pre-wrap; max-height: 240px; overflow: auto; background: #f8fafc; border-radius: 8px; padding: 9px; margin: 6px 0 10px; }
      .actions { display: flex; gap: 8px; justify-content: flex-end; }
      .actions button { border: 0; border-radius: 7px; padding: 6px 12px; cursor: pointer; font-weight: 600; background: #f1f5f9; color: #1f2937; }
      .actions .go { background: #2563eb; color: #fff; }
      .foot { display: flex; justify-content: space-between; margin-top: 10px; }
      @media (prefers-color-scheme: dark) {
        .card { background: #1f2227; color: #f3f4f6; box-shadow: 0 10px 30px rgba(0,0,0,.5), 0 0 0 1px rgba(255,255,255,.08); }
        .opt, .mode, .actions button { background: #2d3139; color: #f3f4f6; } .mode:hover { background: #3a3f48; }
        .result { background: #2a2d33; } .links { border-color: #2d3139; } .x:hover { background: rgba(255,255,255,.08); color: #fff; }
        .opt.primary, .btn, .actions .go { background: #3b82f6; color: #fff; } .link, .row .fix { color: #60a5fa; }
      }
    </style>
    <svg></svg>
    <div class="badge" hidden></div>
    <div class="card" hidden></div>`;
  const svg = shadow.querySelector("svg");
  const badge = shadow.querySelector(".badge");
  const card = shadow.querySelector(".card");

  // Keep focus (and the caret) in the page's editor when clicking our UI.
  shadow.addEventListener("mousedown", (e) => e.preventDefault());

  function mount() {
    if (!host.isConnected) (document.body || document.documentElement).appendChild(host);
  }

  function queueRender() {
    if (renderQueued) return;
    renderQueued = true;
    requestAnimationFrame(() => { renderQueued = false; render(); });
  }

  function render() {
    if (!enabled || !editor || !editor.isConnected) { hideAll(); return; }
    mount();
    marks = computeMarks();
    // underlines
    let paths = "";
    for (const m of marks) {
      const color = COLORS[m.issue.category] || COLORS.grammar;
      for (const r of m.rects) {
        const y = r.bottom - 1;
        let d = `M${r.left.toFixed(1)} ${y.toFixed(1)}`;
        for (let x = r.left, up = true; x < r.right; up = !up) {
          const nx = Math.min(x + 2, r.right);
          d += ` Q${((x + nx) / 2).toFixed(1)} ${(y + (up ? -1.8 : 1.8)).toFixed(1)} ${nx.toFixed(1)} ${y.toFixed(1)}`;
          x = nx;
        }
        paths += `<path d="${d}" stroke="${color}" stroke-width="1.6" fill="none" stroke-linecap="round"/>`;
      }
    }
    svg.innerHTML = paths;
    renderBadge();
    if (popup) placeCard();
  }

  function renderBadge() {
    const box = editor.getBoundingClientRect();
    const words = (snapshot.match(/\S+/g) || []).length;
    if (box.width < 120 || box.height < 18 || box.bottom < 0 || box.top > innerHeight || (words < 3 && !visibleIssues().length)) {
      badge.hidden = true;
      return;
    }
    const count = visibleIssues().length;
    const serious = visibleIssues().some((i) => i.category === "spelling" || i.category === "grammar");
    badge.className = `badge ${offline ? "off" : checking && !count ? "busy" : count ? (serious ? "warn" : "soft") : "ok"}`;
    badge.innerHTML = offline ? "!" : checking && !count ? '<div class="spin"></div>' : count ? (count > 99 ? "99+" : String(count)) : "✓";
    badge.title = offline ? "Writely app isn't running" : "Writely";
    const size = 24;
    const inset = box.height > 56 ? 8 : Math.max(2, (box.height - size) / 2);
    const right = Math.min(box.right, innerWidth) - inset - size;
    const bottom = Math.min(box.bottom, innerHeight) - inset - size;
    badge.style.left = `${Math.max(0, right)}px`;
    badge.style.top = `${Math.max(0, bottom)}px`;
    badge.hidden = false;
  }

  function hideAll() {
    svg.innerHTML = "";
    badge.hidden = true;
    closePopup();
    marks = [];
  }

  badge.addEventListener("click", () => {
    if (offline) { openPopup({ kind: "message", text: "Open the Writely app on your Mac to check writing here." }); return; }
    popup && popup.kind === "panel" ? closePopup() : openPopup({ kind: "panel" });
  });

  // ---------- popup ----------

  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

  function openPopup(next) {
    popup = next;
    drawCard();
  }

  function closePopup() {
    popup = null;
    card.hidden = true;
    card.innerHTML = "";
  }

  function drawCard() {
    if (!popup) return closePopup();
    let html = "";
    if (popup.kind === "issue") {
      const issue = visibleIssues().find((i) => i.id === popup.id);
      if (!issue) return closePopup();
      const color = COLORS[issue.category] || COLORS.grammar;
      html += `<div class="head"><span class="dot" style="background:${color}"></span>${esc(issue.shortMessage)}<span class="x" data-a="close">✕</span></div>`;
      if (issue.replacements.length) {
        html += `<div class="opts">${issue.replacements.slice(0, 4).map((r, i) =>
          `<button class="opt ${i === 0 ? "primary" : ""}" data-a="apply" data-v="${esc(r)}">${r === "" ? `Remove “${esc(issue.original)}”` : esc(r)}</button>`).join("")}</div>`;
      }
      html += `<div class="msg">${esc(issue.message)}</div><div class="links"><button class="link" data-a="ignore">Dismiss</button>`;
      html += issue.category === "spelling"
        ? `<button class="link" data-a="dict">Add to dictionary</button>`
        : `<button class="link" data-a="rule">Turn off this rule</button>`;
      html += `</div>`;
      card.style.width = "auto";
    } else if (popup.kind === "panel") {
      const list = visibleIssues();
      html += `<div class="head" style="color:inherit;font-size:13px">Writely<span style="font-weight:500;color:#9ca3af;margin-left:6px">${list.length ? `${list.length} suggestion${list.length === 1 ? "" : "s"}` : "No issues"}</span><span class="x" data-a="close">✕</span></div>`;
      if (list.length) {
        html += `<div class="list">${list.slice(0, 40).map((i) => `<div class="row"><span class="dot" style="background:${COLORS[i.category]}"></span>
          <span class="orig">${esc(i.original)}</span>${i.replacements.length
            ? `→ <span class="fix" data-a="applyId" data-id="${esc(i.id)}">${esc(i.replacements[0] || "remove")}</span>`
            : `<span class="note">${esc(i.shortMessage)}</span>`}<span class="rx" data-a="ignoreId" data-id="${esc(i.id)}">✕</span></div>`).join("")}</div>`;
        if (list.some((i) => i.replacements.length)) html += `<button class="btn" data-a="all">Accept all suggestions</button>`;
      }
      const sel = editor && selectionOffsets(editor);
      html += `<div class="label">AI · ${sel && sel.end > sel.start ? "SELECTED TEXT" : "THIS TEXT BOX"}</div><div class="grid">`;
      html += MODES.map(([mode, title, icon]) => `<button class="mode" data-a="ai" data-v="${mode}"><b>${icon}</b>${title}</button>`).join("");
      html += `</div><div class="foot"><button class="link" data-a="site">Pause on this site</button></div>`;
      card.style.width = "330px";
    } else if (popup.kind === "aiWorking") {
      html = `<div class="head" style="margin:0"><div class="spin" style="border-color:#cbd5e1;border-top-color:#2563eb"></div>&nbsp;${esc(popup.title)}…<span class="x" data-a="close">✕</span></div>`;
      card.style.width = "auto";
    } else if (popup.kind === "aiResult") {
      html = `<div class="head">${esc(popup.title)}<span class="x" data-a="close">✕</span></div><div class="result">${esc(popup.rewritten.trim())}</div>
        <div class="actions"><button data-a="copy">Copy</button><button class="go" data-a="replace">Replace</button></div>`;
      card.style.width = "380px";
    } else if (popup.kind === "message") {
      html = `<div class="head" style="margin:0;color:inherit;font-weight:500;font-size:12.5px">${esc(popup.text)}<span class="x" data-a="close">✕</span></div>`;
      card.style.width = "auto";
    }
    card.innerHTML = html;
    card.hidden = false;
    placeCard();
  }

  function placeCard() {
    if (card.hidden) return;
    const w = card.offsetWidth, h = card.offsetHeight;
    let anchor;
    if (popup.kind === "issue") {
      const m = marks.find((x) => x.issue.id === popup.id);
      if (!m) return closePopup();
      anchor = m.rects[0];
      let x = anchor.left - 12, y = anchor.bottom + 6;
      if (y + h > innerHeight - 8) y = anchor.top - h - 6;
      card.style.left = `${Math.max(8, Math.min(x, innerWidth - w - 8))}px`;
      card.style.top = `${Math.max(8, y)}px`;
    } else {
      anchor = badge.hidden ? (editor ? editor.getBoundingClientRect() : { right: innerWidth / 2, top: 100, bottom: 100 }) : badge.getBoundingClientRect();
      // Prefer opening below the text box so the card doesn't cover what's being edited.
      const boxBottom = editor ? editor.getBoundingClientRect().bottom : anchor.bottom;
      let x = anchor.right - w, y = Math.max(anchor.bottom, boxBottom) + 8;
      if (y + h > innerHeight - 8) y = anchor.top - h - 8;
      card.style.left = `${Math.max(8, Math.min(x, innerWidth - w - 8))}px`;
      card.style.top = `${Math.max(8, Math.min(y, innerHeight - h - 8))}px`;
    }
  }

  card.addEventListener("click", (event) => {
    const target = event.target.closest("[data-a]");
    if (!target) return;
    const action = target.dataset.a;
    const current = popup && popup.kind === "issue" ? visibleIssues().find((i) => i.id === popup.id) : null;
    switch (action) {
      case "close": closePopup(); break;
      case "apply": if (current) applyIssue(current, target.dataset.v); break;
      case "applyId": {
        const issue = visibleIssues().find((i) => i.id === target.dataset.id);
        if (issue) applyIssue(issue, issue.replacements[0], true);
        break;
      }
      case "ignore": if (current) ignoreIssue(current); break;
      case "ignoreId": {
        const issue = visibleIssues().find((i) => i.id === target.dataset.id);
        if (issue) ignoreIssue(issue, true);
        break;
      }
      case "dict":
        if (current) {
          chrome.runtime.sendMessage({ type: "dictionary", word: current.original }).catch(() => {});
          const word = current.original.toLowerCase();
          issues = issues.filter((i) => !(i.category === "spelling" && i.original.toLowerCase() === word));
          closePopup(); queueRender();
        }
        break;
      case "rule":
        if (current) {
          chrome.runtime.sendMessage({ type: "ignoreRule", ruleID: current.ruleID }).catch(() => {});
          issues = issues.filter((i) => i.ruleID !== current.ruleID);
          closePopup(); queueRender();
        }
        break;
      case "all": acceptAll(); break;
      case "ai": runAI(target.dataset.v); break;
      case "copy":
        navigator.clipboard?.writeText(popup.rewritten.trim()).catch(() => {});
        closePopup();
        break;
      case "replace": acceptAI(); break;
      case "site":
        chrome.storage.local.get(["disabledHosts"], ({ disabledHosts = [] }) => {
          if (!disabledHosts.includes(location.hostname)) disabledHosts.push(location.hostname);
          chrome.storage.local.set({ disabledHosts });
        });
        setEnabled(false);
        break;
    }
  });

  // ---------- editing the page ----------

  function replaceText(el, start, end, expected, replacement) {
    const { text, parts } = readModel(el);
    if (text.slice(start, end) !== expected) return false;
    el.focus({ preventScroll: true });
    if (isControl(el)) {
      el.setSelectionRange(start, end);
      let ok = replacement === "" ? document.execCommand("delete") : document.execCommand("insertText", false, replacement);
      if (!ok || el.value.slice(start, start + replacement.length) !== replacement) {
        el.setRangeText(replacement, start, end, "end");
        el.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertReplacementText", data: replacement }));
      }
      return true;
    }
    const range = domRange(parts, start, end);
    if (!range) return false;
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
    let ok = replacement === "" ? document.execCommand("delete") : document.execCommand("insertText", false, replacement);
    if (!ok) {
      range.deleteContents();
      if (replacement) range.insertNode(document.createTextNode(replacement));
      el.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertReplacementText", data: replacement }));
    }
    return true;
  }

  function applyIssue(issue, replacement, keepPanel) {
    if (!editor) return;
    const ok = replaceText(editor, issue.location, issue.location + issue.length, issue.original, replacement);
    if (!ok) {
      openPopup({ kind: "message", text: "The text changed — Writely is checking it again." });
      scheduleCheck(0);
      return;
    }
    // Shift the remaining issues instead of waiting for the next check.
    const delta = replacement.length - issue.length;
    issues = issues.filter((i) => i.id !== issue.id).map((i) => i.location > issue.location ? { ...i, location: i.location + delta } : i);
    snapshot = readModel(editor).text;
    keepPanel && popup ? drawCard() : closePopup();
    queueRender();
    scheduleCheck();
  }

  function acceptAll() {
    if (!editor) return;
    const list = visibleIssues().filter((i) => i.replacements.length).sort((a, b) => b.location - a.location);
    for (const issue of list) replaceText(editor, issue.location, issue.location + issue.length, issue.original, issue.replacements[0]);
    issues = issues.filter((i) => !list.includes(i));
    closePopup();
    queueRender();
    scheduleCheck(200);
  }

  function ignoreIssue(issue, keepPanel) {
    ignored.add(`${issue.ruleID}|${issue.original.toLowerCase()}`);
    keepPanel && popup ? drawCard() : closePopup();
    queueRender();
  }

  // ---------- AI ----------

  function aiTarget() {
    const { text } = readModel(editor);
    const sel = selectionOffsets(editor);
    if (sel && sel.end > sel.start) return { start: sel.start, end: sel.end, text: text.slice(sel.start, sel.end) };
    if (text.length <= 2500) {
      const start = text.length - text.trimStart().length;
      const end = text.trimEnd().length;
      return { start, end, text: text.slice(start, end) };
    }
    // Long text: the paragraph around the caret.
    const caret = sel ? sel.start : text.length;
    let start = text.lastIndexOf("\n", Math.max(0, caret - 1)) + 1;
    let end = text.indexOf("\n", caret);
    if (end === -1) end = text.length;
    return { start, end, text: text.slice(start, end) };
  }

  function runAI(mode) {
    if (!editor) return;
    const targetText = aiTarget();
    if (!targetText.text.trim()) return openPopup({ kind: "message", text: "Type or select some text first." });
    const title = MODES.find((m) => m[0] === mode)?.[1] || "Rewrite";
    const seq = ++aiSeq;
    openPopup({ kind: "aiWorking", title });
    chrome.runtime.sendMessage({ type: "rewrite", text: targetText.text, mode }).then((res) => {
      if (seq !== aiSeq || !popup || popup.kind !== "aiWorking") return;
      if (!res || res.error) return openPopup({ kind: "message", text: res?.error || "The AI didn't respond." });
      const rewritten = res.text;
      if (!rewritten || rewritten.trim() === targetText.text.trim()) return openPopup({ kind: "message", text: "Looks good — nothing to change." });
      openPopup({ kind: "aiResult", title, rewritten, ...targetText });
    }).catch(() => openPopup({ kind: "message", text: "Couldn't reach the Writely app." }));
  }

  function acceptAI() {
    if (!editor || !popup || popup.kind !== "aiResult") return;
    const { start, end, text, rewritten } = popup;
    if (!replaceText(editor, start, end, text, rewritten.trim())) {
      navigator.clipboard?.writeText(rewritten.trim()).catch(() => {});
      openPopup({ kind: "message", text: "The text changed, so the rewrite was copied instead. Paste it with ⌘V." });
      return;
    }
    issues = [];
    closePopup();
    scheduleCheck(100);
  }

  // ---------- checking ----------

  function scheduleCheck(delay = CHECK_DELAY) {
    clearTimeout(checkTimer);
    checkTimer = setTimeout(check, delay);
  }

  async function check() {
    if (!enabled || !editor) return;
    const el = editor;
    const { text } = readModel(el);
    if (text.length > MAX_TEXT || !text.trim() || (text.match(/\S+/g) || []).length < 2) {
      snapshot = text;
      issues = [];
      queueRender();
      return;
    }
    const seq = ++checkSeq;
    checking = true;
    queueRender();
    let res;
    try {
      res = await chrome.runtime.sendMessage({ type: "check", text });
    } catch {
      res = { error: "extension reloaded", offline: true };
    }
    if (seq !== checkSeq || el !== editor) return;
    checking = false;
    if (res?.disabled) { setEnabled(false); return; }
    offline = !!res?.offline;
    // Ignore results for text that has changed since; a new check is already queued.
    if (readModel(el).text !== text) return;
    snapshot = text;
    issues = Array.isArray(res?.issues) ? res.issues : [];
    if (popup && popup.kind === "issue" && !issues.some((i) => i.id === popup.id)) closePopup();
    else if (popup && popup.kind === "panel") drawCard();
    queueRender();
  }

  function setEditor(next) {
    if (next === editor) return;
    if (editor) resizeObserver.unobserve(editor);
    editor = next;
    issues = [];
    snapshot = editor ? readModel(editor).text : "";
    closePopup();
    if (editor) {
      resizeObserver.observe(editor);
      scheduleCheck(150);
    }
    queueRender();
  }

  function setEnabled(value) {
    enabled = value;
    if (!enabled) { clearTimeout(checkTimer); issues = []; hideAll(); }
    else { const el = editableRoot(document.activeElement); if (el) { editor = null; setEditor(el); } }
  }

  const resizeObserver = new ResizeObserver(() => queueRender());

  // ---------- events ----------

  document.addEventListener("focusin", (e) => {
    if (!enabled) return;
    const target = e.composedPath ? e.composedPath()[0] : e.target;
    const el = editableRoot(target) || editableRoot(e.target);
    if (el) setEditor(el);
  }, true);

  document.addEventListener("focusout", () => {
    setTimeout(() => {
      if (!editor) return;
      const active = document.activeElement;
      if (active && (active === editor || editor.contains(active))) return;
      if (popup && (popup.kind === "aiWorking" || popup.kind === "aiResult" || popup.kind === "panel")) return;
      setEditor(null);
    }, 150);
  }, true);

  document.addEventListener("input", (e) => {
    if (!enabled || !editor) return;
    if (e.target !== editor && !editor.contains(e.target)) return;
    const text = readModel(editor).text;
    // Shift marks through the edit so underlines stay put while typing.
    if (snapshot && text !== snapshot) {
      let p = 0;
      while (p < text.length && p < snapshot.length && text[p] === snapshot[p]) p++;
      let s = 0;
      while (s < text.length - p && s < snapshot.length - p && text[text.length - 1 - s] === snapshot[snapshot.length - 1 - s]) s++;
      const oldEnd = snapshot.length - s, delta = text.length - snapshot.length;
      issues = issues.filter((i) => i.location + i.length <= p || i.location >= oldEnd)
        .map((i) => i.location >= oldEnd ? { ...i, location: i.location + delta } : i);
      snapshot = text;
    }
    if (popup && popup.kind === "issue") closePopup();
    queueRender();
    scheduleCheck();
  }, true);

  document.addEventListener("scroll", queueRender, { capture: true, passive: true });
  window.addEventListener("resize", queueRender, { passive: true });

  document.addEventListener("mousemove", (e) => {
    if (!marks.length) return;
    const hit = marks.find((m) => m.rects.some((r) => e.clientX >= r.left - 1 && e.clientX <= r.right + 1 && e.clientY >= r.top - 2 && e.clientY <= r.bottom + 3));
    const overCard = !card.hidden && (() => { const r = card.getBoundingClientRect(); return e.clientX >= r.left - 6 && e.clientX <= r.right + 6 && e.clientY >= r.top - 6 && e.clientY <= r.bottom + 6; })();
    if (popup && popup.kind !== "issue") return;
    if (hit) {
      clearTimeout(leaveTimer); leaveTimer = null;
      if (popup && popup.id === hit.issue.id) return;
      clearTimeout(hoverTimer);
      hoverTimer = setTimeout(() => openPopup({ kind: "issue", id: hit.issue.id }), popup ? 0 : 180);
    } else {
      clearTimeout(hoverTimer);
      if (popup && popup.kind === "issue" && !overCard && !leaveTimer) {
        leaveTimer = setTimeout(() => { leaveTimer = null; if (popup && popup.kind === "issue") closePopup(); }, 450);
      } else if (overCard) {
        clearTimeout(leaveTimer); leaveTimer = null;
      }
    }
  }, { passive: true });

  document.addEventListener("mousedown", (e) => {
    if (e.composedPath().includes(host)) return;
    if (popup && popup.kind !== "aiWorking") closePopup();
  }, true);

  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape" && popup) { closePopup(); }
  }, true);

  chrome.runtime.onMessage.addListener((message) => {
    if (message?.type === "settingsChanged") {
      chrome.runtime.sendMessage({ type: "siteEnabled" }).then((res) => setEnabled(!!res?.enabled)).catch(() => {});
    }
  });

  chrome.runtime.sendMessage({ type: "siteEnabled" }).then((res) => {
    enabled = !!res?.enabled;
    if (enabled) {
      const el = editableRoot(document.activeElement);
      if (el) setEditor(el);
    }
  }).catch(() => {});
})();
