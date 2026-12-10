const $ = (id) => document.getElementById(id);

async function init() {
  const { privacyAccepted = false } = await chrome.storage.local.get(["privacyAccepted"]);
  $("consent").hidden = privacyAccepted;
  $("controls").hidden = !privacyAccepted;
  if (!privacyAccepted) {
    $("consent-button").addEventListener("click", async () => {
      await chrome.storage.local.set({ privacyAccepted: true });
      init();
    }, { once: true });
    return;
  }

  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const { disabledHosts = [], globallyDisabled = false } = await chrome.storage.local.get(["disabledHosts", "globallyDisabled"]);
  let host = null;
  try {
    const url = new URL(tab?.url || "");
    if (/^https?:$/.test(url.protocol)) host = url.hostname;
  } catch {}

  $("global-toggle").checked = !globallyDisabled;
  if (host) {
    $("site-name").textContent = host;
    $("site-toggle").checked = !disabledHosts.includes(host);
  } else {
    $("site-name").textContent = "This page";
    $("site-hint").textContent = "Writely works on websites";
    $("site-toggle").disabled = true;
  }

  $("site-toggle").addEventListener("change", async (e) => {
    const data = await chrome.storage.local.get(["disabledHosts"]);
    let list = data.disabledHosts || [];
    list = e.target.checked ? list.filter((h) => h !== host) : [...new Set([...list, host])];
    await chrome.storage.local.set({ disabledHosts: list });
  });
  $("global-toggle").addEventListener("change", (e) => chrome.storage.local.set({ globallyDisabled: !e.target.checked }));

  const status = await chrome.runtime.sendMessage({ type: "status" }).catch(() => null);
  if (status && status.app) {
    $("app-status").innerHTML = '<span class="ok">●</span> Connected to the Writely app';
    $("details").textContent = `Grammar: ${status.engine === "none" ? "LanguageTool" : status.engine} · AI: ${status.aiReady ? status.ai : "off"}`;
  } else {
    $("app-status").innerHTML = '<span class="bad">●</span> Writely app isn’t running';
    $("details").textContent = "Open Writely on your Mac — the extension uses it to check your writing on-device.";
  }
}

init();
