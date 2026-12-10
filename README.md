# Writely

An on-device writing assistant for macOS, like Grammarly but private. It checks spelling, grammar and punctuation as you type, and rewrites text with a local AI. Your writing never leaves your Mac.

- **Editor window:** coloured underlines, one-click fixes, a writing score, word count and reading time.
- **Live checking in other apps:** Notes, Mail, Slack, WhatsApp, Discord and more. Hover an underline to fix it.
- **AI rewrites:** Fix grammar, Improve, Professional, Friendly, Shorter, Longer.
- **Browser extension:** the same checks in text boxes on websites (Chrome, Edge, Brave, Arc).

## Do I need Ollama?

**No. Writely opens and checks spelling and grammar without Ollama.** Ollama is only needed for the AI rewrite buttons.

| Feature | What it needs | Without it |
|---|---|---|
| Spelling checks | Nothing extra (built into macOS) | Always works |
| Full grammar checks | LanguageTool (free, one command below) | Falls back to the basic macOS checker |
| AI rewrites | [Ollama](https://ollama.com) + a Qwen model (free) | AI buttons say no model is available |
| Live checking in other apps | macOS permission (see below) | Works only in Writely's own editor |

Writely does not start Ollama when it opens. It starts Ollama only the first time you use an AI action.

## Install

You need a Mac with **macOS 14 or later** and the free **Xcode Command Line Tools** (install them with `xcode-select --install`). Full Xcode is not needed.

```bash
git clone https://github.com/tahatareqq/Writely.git
cd Writely
bash build.sh --install
```

This builds Writely and puts it in `/Applications`. If an older Writely is there, it is moved to the Trash.

### Full grammar checking (recommended)

```bash
bash scripts/install-languagetool.sh
```

This downloads LanguageTool and a private Java runtime (about 300 MB, from languagetool.org and adoptium.net) into `~/Library/Application Support/Writely/LanguageTool`. Then quit and reopen Writely. Settings → General shows "Grammar engine: LanguageTool" when it's active.

### AI rewrites (optional)

1. Install [Ollama](https://ollama.com/download).
2. Download a model. Qwen 3.5 4B is recommended (fast, accurate, about 4 GB):
   ```bash
   ollama pull qwen3.5:4b
   ```
   On a Mac with 8 GB of memory, use `qwen3.5:0.8b` instead.
3. Click any AI button in Writely. It starts Ollama and picks the best Qwen model automatically. You can choose a model in Settings → AI.

### Live checking in other apps

macOS needs your permission for Writely to read the text field you're typing in:

- **macOS 27 and later:** System Settings → Privacy & Security → **Device Control and Data Access** → turn on Writely.
- **Earlier versions:** System Settings → Privacy & Security → **Accessibility** → turn on Writely.

Writely's Settings window has an **Allow Access** button that opens the right page. If you rebuild Writely and live checking stops, remove Writely from that list with "–" and add it again: macOS ties the permission to each build.

## Browser extension

The extension uses the Writely app for its checks, so keep Writely running.

**Chrome Web Store:** coming soon (under review).

**Install from this repo now:**
1. Open `chrome://extensions` and turn on **Developer mode** (top right).
2. Click **Load unpacked** and select the `Extension` folder in this repo.
3. Click the Writely icon in the toolbar and choose **Enable Writely**.

The extension only talks to the Writely app on your own Mac (`127.0.0.1`). It never sends your text to a remote server. See [PRIVACY.md](PRIVACY.md).

## Troubleshooting

- **The extension says "Writely app isn't running":** open Writely (look for the pencil icon in the menu bar).
- **No underlines in other apps:** check the macOS permission above, and that the app isn't paused (menu bar icon → "Pause in …").
- **AI buttons say no model is available:** install Ollama and pull a model (see above), or check Settings → AI → Test AI.
- **Only spelling mistakes are found, no grammar:** run `bash scripts/install-languagetool.sh`.

## For developers

- `Sources/Writely/`: the macOS app (Swift, SwiftUI + AppKit).
- `Extension/`: the Chrome Manifest V3 extension.
- `scripts/install-languagetool.sh`: the grammar engine installer.
- `build.sh`: builds `dist/Writely.app` (`--install` copies it to `/Applications`).

The app is built with Swift Package Manager and needs only the Command Line Tools. Those can't load SwiftUI's macros, so the code uses `@LocalState` (`LocalState.swift`) instead of `@State`. Builds are signed ad hoc unless `WRITELY_SIGNING_IDENTITY` names a signing certificate.

An optional offline AI fallback (llama.cpp `llama-server` + a GGUF model) can be bundled by setting `WRITELY_AI_ENGINE` to a folder that contains them before running `build.sh`.
