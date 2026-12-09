#!/usr/bin/env bash
# Fetch and SHA256-verify the official llama.cpp macOS arm64 release (llama-server
# and its @loader_path dylibs) into Vendor/llama.cpp.
set -euo pipefail

BUILD="b11785"
SHA256="55729a3b847d85c340b9083a936a3bbaa1c0ebfdfd0474b16e7bbd56485b28dc"
URL="https://github.com/ggml-org/llama.cpp/releases/download/${BUILD}/llama-${BUILD}-bin-macos-arm64.tar.gz"

FILES=(
  llama-server
  libllama-server-impl.dylib
  libllama-common.0.dylib
  libmtmd.0.dylib
  libllama.0.dylib
  libggml.0.dylib
  libggml-base.0.dylib
  libggml-cpu.0.dylib
  libggml-blas.0.dylib
  libggml-metal.0.dylib
  libggml-rpc.0.dylib
  LICENSE
)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/llama.cpp"

is_complete() {
  [ "$(cat "$OUT/BUILD" 2>/dev/null)" = "$BUILD" ] || return 1
  for f in "${FILES[@]}"; do
    [ -f "$OUT/$f" ] || return 1
  done
}

if is_complete; then
  echo "llama-server $BUILD already present in $OUT"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading llama.cpp $BUILD (macOS arm64)..."
curl -fL --retry 3 -o "$TMP/llama.tgz" "$URL"
echo "$SHA256  $TMP/llama.tgz" | shasum -a 256 -c - >/dev/null
tar -xzf "$TMP/llama.tgz" -C "$TMP"

rm -rf "$OUT"
mkdir -p "$OUT"
for f in "${FILES[@]}"; do
  cp -L "$TMP/llama-${BUILD}/$f" "$OUT/$f"
done
chmod 755 "$OUT/llama-server"
echo "$BUILD" > "$OUT/BUILD"

"$OUT/llama-server" --version >/dev/null
echo "llama-server $BUILD ready in $OUT ($(du -sh "$OUT" | cut -f1))"
