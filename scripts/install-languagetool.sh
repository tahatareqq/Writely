#!/bin/bash
# Installs the offline grammar engine Writely uses: LanguageTool plus a private
# Java runtime, into ~/Library/Application Support/Writely/LanguageTool.
# Downloads about 300 MB from languagetool.org and adoptium.net (official sources).
# Usage: bash scripts/install-languagetool.sh
set -euo pipefail

LT_VERSION="6.6"
DEST="${WRITELY_LT_DEST:-$HOME/Library/Application Support/Writely/LanguageTool}"
case "$(uname -m)" in
  arm64) ARCH="aarch64" ;;
  x86_64) ARCH="x64" ;;
  *) echo "Unsupported Mac architecture: $(uname -m)"; exit 1 ;;
esac

if [[ -x "$DEST/JavaRuntime/Contents/Home/bin/java" && -f "$DEST/LanguageTool/LanguageTool-$LT_VERSION/languagetool-server.jar" ]]; then
  echo "LanguageTool $LT_VERSION is already installed in: $DEST"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$DEST"

echo "▸ Downloading Java 17 runtime (Eclipse Temurin, $ARCH)…"
curl -fL --progress-bar -o "$TMP/jre.tar.gz" \
  "https://api.adoptium.net/v3/binary/latest/17/ga/mac/$ARCH/jre/hotspot/normal/eclipse"
rm -rf "$DEST/JavaRuntime"
mkdir -p "$TMP/jre" && tar -xzf "$TMP/jre.tar.gz" -C "$TMP/jre"
mv "$TMP/jre/"*/ "$DEST/JavaRuntime"   # the archive has one top folder containing Contents/Home

echo "▸ Downloading LanguageTool $LT_VERSION…"
curl -fL --progress-bar -o "$TMP/lt.zip" "https://languagetool.org/download/LanguageTool-$LT_VERSION.zip"
mkdir -p "$DEST/LanguageTool"
rm -rf "$DEST/LanguageTool/LanguageTool-$LT_VERSION"
ditto -x -k "$TMP/lt.zip" "$DEST/LanguageTool"

xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
"$DEST/JavaRuntime/Contents/Home/bin/java" -version >/dev/null 2>&1 || { echo "Java did not install correctly."; exit 1; }
[[ -f "$DEST/LanguageTool/LanguageTool-$LT_VERSION/languagetool-server.jar" ]] || { echo "LanguageTool did not unpack correctly."; exit 1; }

echo "✓ Installed in: $DEST"
echo "  Quit and reopen Writely to use it."
