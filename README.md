# Writely

Writely is an on-device writing assistant for macOS. It checks spelling, grammar, punctuation, and style in its editor and supported text fields in other apps. A companion browser extension adds suggestions to text boxes on websites.

Writely sends text to local services on your Mac: LanguageTool for proofreading and Ollama or the optional `llama-server` fallback for rewrites. The browser extension communicates with Writely over a loopback address. The source repository does not include language packs, Java, AI models, or compiled application bundles.

## Features

- A macOS editor with inline marks, suggestions, word count, and reading time.
- Live proofreading and rewrite actions in supported app text fields, using macOS Accessibility access.
- A Chrome Manifest V3 extension for text boxes on websites. The extension has per-site and global controls.
- Local AI rewrite modes: fix, improve, professional, friendly, shorter, and longer.

## Requirements

- macOS 14 or later.
- Xcode Command Line Tools and Swift 5.9 or later.
- LanguageTool and a Java runtime for full spelling and grammar checks. Writely falls back to the macOS spell checker when LanguageTool is unavailable.
- For AI rewrites, Ollama with a supported model, or a separately configured local `llama-server` and GGUF model. Ollama is not required just to open Writely or use basic proofreading; AI rewrite actions are unavailable until a local AI backend is ready.

LanguageTool, Ollama, and AI models are installed separately and are not included in this repository. When Ollama is installed, Writely tries to start it when the app opens so AI rewrites are ready. You must have a supported model available in Ollama; Writely does not download model files as part of this repository.

## Build

```bash
./build.sh
```

The script builds `dist/Writely.app`. To install it in `/Applications` and launch it:

```bash
./build.sh --install
```

The install option replaces an existing `/Applications/Writely.app`; the previous copy is moved to the user's Trash. Builds are ad-hoc signed unless `WRITELY_SIGNING_IDENTITY` points to a signing identity.

For the optional bundled AI fallback, set `WRITELY_AI_ENGINE` to a directory containing `llama-server`, its required dynamic libraries, and optionally `model.gguf`. The model is linked or copied to `~/Library/Application Support/Writely/Models/` when needed. Large generated assets are ignored by Git.

## Accessibility

Live checking in other apps requires granting Writely access in **System Settings → Privacy & Security → Accessibility**. Ad-hoc signing can cause macOS to request this access again after rebuilding.

## Browser extension

1. Build and open Writely.
2. In Chrome, Edge, Brave, or Arc, open the browser's extensions page and enable Developer mode.
3. Choose **Load unpacked** and select the `Extension` directory.

The extension talks to the app on `127.0.0.1`. It reads text from editable fields on pages where it is enabled so Writely can provide proofreading and rewrite suggestions. The extension does not send that text to a remote server.

## Project layout

- `Sources/Writely/` — macOS app source.
- `Extension/` — browser extension source and icons.
- `Resources/` — app icon and logo.
- `Package.swift` — Swift package definition.
- `build.sh` — app build and optional install script.

## Privacy

See [PRIVACY.md](PRIVACY.md) for the extension's data practices and Chrome Web Store Limited Use statement. The extension asks for your consent before it reads text from web page fields.
