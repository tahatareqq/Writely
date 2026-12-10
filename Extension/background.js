// Writely background worker: relays requests from pages to the Writely app
// running on this Mac (http://127.0.0.1:47821). Text never leaves the machine.

const PORTS = [47821, 47822, 47823];
let workingPort = null;

async function callApp(path, body) {
  const ports = workingPort ? [workingPort, ...PORTS.filter((p) => p !== workingPort)] : PORTS;
  let lastError = "Writely app is not running";
  for (const port of ports) {
    try {
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), path === "/rewrite" ? 90000 : 15000);
      const response = await fetch(`http://127.0.0.1:${port}${path}`, {
        method: body ? "POST" : "GET",
        headers: body ? { "Content-Type": "application/json", "X-Writely": "1" } : {},
        body: body ? JSON.stringify(body) : undefined,
        signal: controller.signal
      });
      clearTimeout(timeout);
      const data = await response.json().catch(() => ({}));
      if (data && data.app === undefined && path === "/status") continue;
      workingPort = port;
      if (!response.ok) return { error: data.error || `Writely returned ${response.status}` };
      return data;
    } catch (error) {
      if (error && error.name === "AbortError") return { error: "Writely took too long to respond." };
      lastError = "Writely app is not running";
    }
  }
  workingPort = null;
  return { error: lastError, offline: true };
}

async function isSiteEnabled(url) {
  const { privacyAccepted = false } = await chrome.storage.local.get("privacyAccepted");
  if (!privacyAccepted) return false;
  const { disabledHosts = [], globallyDisabled = false } = await chrome.storage.local.get(["disabledHosts", "globallyDisabled"]);
  if (globallyDisabled) return false;
  try {
    return !disabledHosts.includes(new URL(url).hostname);
  } catch {
    return true;
  }
}

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  (async () => {
    switch (message?.type) {
      case "status":
        return callApp("/status");
      case "check": {
        if (!(await hasPrivacyConsent())) return { issues: [], disabled: true };
        if (sender.tab && !(await isSiteEnabled(sender.url || sender.tab.url))) return { issues: [], disabled: true };
        return callApp("/check", { text: String(message.text || "").slice(0, 20000) });
      }
      case "rewrite":
        if (!(await hasPrivacyConsent())) return { error: "Enable Writely in the extension popup first." };
        return callApp("/rewrite", { text: String(message.text || "").slice(0, 8000), mode: message.mode || "improve" });
      case "dictionary":
        return callApp("/dictionary", { word: String(message.word || "") });
      case "ignoreRule":
        return callApp("/ignore-rule", { ruleID: String(message.ruleID || "") });
      case "siteEnabled":
        return { enabled: await isSiteEnabled(sender.url || sender.tab?.url || "") };
      default:
        return { error: "Unknown request" };
    }
  })().then(sendResponse, (error) => sendResponse({ error: String(error) }));
  return true; // async response
});

async function hasPrivacyConsent() {
  const { privacyAccepted = false } = await chrome.storage.local.get("privacyAccepted");
  return privacyAccepted === true;
}

// Tell open tabs when the user flips a site or the global switch in the popup.
chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== "local" || (!changes.disabledHosts && !changes.globallyDisabled && !changes.privacyAccepted)) return;
  chrome.tabs.query({}, (tabs) => {
    for (const tab of tabs) {
      if (tab.id !== undefined) chrome.tabs.sendMessage(tab.id, { type: "settingsChanged" }).catch(() => {});
    }
  });
});
