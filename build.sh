#!/bin/bash
# Builds Writely.app into ./dist. Usage:
#   ./build.sh            build only
#   ./build.sh --install  build, then replace /Applications/Writely.app (old copy goes to the Trash) and launch it
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
DIST="$ROOT/dist"
APP="$DIST/Writely.app"
C="$APP/Contents"
# Optional local llama.cpp engine and Qwen 2.5 GGUF model.
AI_ENGINE_DIR="${WRITELY_AI_ENGINE:-$HOME/Library/Application Support/Writely/AI_Engine}"
SUPPORT="$HOME/Library/Application Support/Writely"
VERSION="2.0.0"

echo "▸ Compiling (release)…"
cd "$ROOT"
swift build -c release 2>&1 | grep -vE "ld: warning: search path" || true
BIN="$(swift build -c release --show-bin-path)/Writely"
[[ -x "$BIN" ]] || { echo "Build failed"; exit 1; }

echo "▸ Assembling app bundle…"
rm -rf "$APP"
mkdir -p "$C/MacOS" "$C/Resources" "$C/Helpers"
cp "$BIN" "$C/MacOS/Writely"
cp "$ROOT/Resources/AppIcon.icns" "$ROOT/Resources/logo.png" "$C/Resources/"
ditto "$ROOT/Extension" "$C/Resources/Extension"

if [[ -x "$AI_ENGINE_DIR/llama-server" ]]; then
  echo "▸ Bundling llama-server (offline AI fallback)…"
  cp "$AI_ENGINE_DIR/llama-server" "$C/Helpers/"
  # -a keeps the version symlinks (libllama.0.dylib -> libllama.0.8.0.dylib) the binary links against.
  for lib in libggml libggml-base libggml-blas libggml-cpu libggml-metal libggml-rpc libllama libllama-common libllama-server-impl libmtmd; do
    cp -a "$AI_ENGINE_DIR/$lib".*dylib "$C/Helpers/" 2>/dev/null || true
  done
  if [[ -f "$AI_ENGINE_DIR/model.gguf" && ! -f "$SUPPORT/Models/model.gguf" ]]; then
    mkdir -p "$SUPPORT/Models"
    # A hard link costs no extra disk space; fall back to a copy across volumes.
    ln "$AI_ENGINE_DIR/model.gguf" "$SUPPORT/Models/model.gguf" 2>/dev/null || cp "$AI_ENGINE_DIR/model.gguf" "$SUPPORT/Models/model.gguf"
    echo "  linked Qwen 2.5 model into $SUPPORT/Models"
  fi
fi

cat > "$C/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Writely</string>
  <key>CFBundleIdentifier</key><string>local.writely.mac</string>
  <key>CFBundleName</key><string>Writely</string>
  <key>CFBundleDisplayName</key><string>Writely</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>On-device writing assistant</string>
  <key>NSAccessibilityUsageDescription</key><string>Writely reads the text field you are typing in to underline mistakes and apply your corrections.</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$C/PkgInfo"

echo "▸ Signing…"
IDENTITY="${WRITELY_SIGNING_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Writely Local Signing/ {print $2; exit}')"
fi
for f in "$C/Helpers/"*; do [[ -f "$f" && ! -L "$f" ]] && codesign --force --sign "${IDENTITY:--}" "$f" >/dev/null 2>&1 || true; done
if [[ -n "$IDENTITY" ]]; then
  codesign --force --sign "$IDENTITY" --identifier local.writely.mac "$APP"
else
  codesign --force --sign - --identifier local.writely.mac "$APP"
  echo "  (ad-hoc signature: macOS will ask for Accessibility again after each rebuild)"
fi

echo "✓ Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  echo "▸ Installing to /Applications…"
  pkill -x Writely 2>/dev/null || true
  pkill -f WritelyBrowserNativeHost 2>/dev/null || true
  sleep 1
  if [[ -d /Applications/Writely.app ]]; then
    TRASHED="$HOME/.Trash/Writely-old-$(date +%Y%m%d-%H%M%S).app"
    mv /Applications/Writely.app "$TRASHED"
    echo "  old app moved to $TRASHED"
  fi
  ditto "$APP" /Applications/Writely.app
  open /Applications/Writely.app
  echo "✓ Installed and launched /Applications/Writely.app"
fi
