#!/bin/zsh
# Fetches the pinned official Ruffle WebAssembly selfhosted release into Native/prebuilt/ruffle/RuffleWeb/
# alongside OmniPlay's host page (Native/ruffle/index.html) and Adobe's shared libraries (Native/ruffle/swz.sha256),
# and writes Native/manifests/ruffle.json.
#
# Usage: build-ruffle.sh
source "$(dirname "$0")/common.sh"
cd "$NATIVE_ROOT"
require_tools curl unzip python3

VERSION="0.8.0"
ZIP_NAME="ruffle-${VERSION}-web-selfhosted.zip"
ZIP_SHA256="9c08a0220a79dbe410435499d576d7ce6d0f146b4691ceb1e4e4d46ed2cf0bc4"
ZIP_URL="https://github.com/ruffle-rs/ruffle/releases/download/v${VERSION}/${ZIP_NAME}"

CACHE="Native/build/ruffle/${ZIP_NAME}"
STAGE="Native/build/ruffle/unpacked"
OUT="Native/prebuilt/ruffle/RuffleWeb/__omniplay_ruffle"

fetch_pinned "$CACHE" "$ZIP_SHA256" "$ZIP_URL"

/bin/rm -rf "$STAGE" "Native/prebuilt/ruffle"
mkdir -p "$STAGE" "$OUT"
unzip -q "$CACHE" -d "$STAGE"

# Copy runtime JS and WebAssembly files (skip source maps and docs).
for f in "$STAGE"/*.js "$STAGE"/*.wasm(N); do
  [[ -f "$f" ]] || continue
  /bin/cp "$f" "$OUT/"
done
[[ -f "$OUT/ruffle.js" ]] || { echo "ruffle.js missing from $ZIP_NAME" >&2; exit 1; }

/bin/cp "Native/ruffle/index.html" "$OUT/index.html"

# The text layout and Flex libraries AS3 games load from Adobe's site at start: without them no game code runs.
mkdir -p "$OUT/swz"
while read -r sha file; do
  fetch_pinned "Native/build/ruffle/swz/$file" "$sha" "https://cdn.ruffle.rs/pub/swz/$file"
  /bin/cp "Native/build/ruffle/swz/$file" "$OUT/swz/"
done < Native/ruffle/swz.sha256

# Refresh LICENSES/ruffle.txt from the release's license files if present.
if [[ -f "$STAGE/LICENSE_MIT" || -f "$STAGE/LICENSE_APACHE" ]]; then
  {
    echo "Ruffle ${VERSION} (https://github.com/ruffle-rs/ruffle)"
    echo "Dual-licensed under MIT and Apache-2.0."
    echo ""
    [[ -f "$STAGE/LICENSE_MIT" ]] && { echo "=== MIT ==="; cat "$STAGE/LICENSE_MIT"; echo ""; }
    [[ -f "$STAGE/LICENSE_APACHE" ]] && { echo "=== Apache-2.0 ==="; cat "$STAGE/LICENSE_APACHE"; }
  } > LICENSES/ruffle.txt
fi

Scripts/native/manifest.sh ruffle Native/prebuilt/ruffle
