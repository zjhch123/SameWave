#!/usr/bin/env bash
# Fetch official k2-fsa/sherpa-onnx v2.0.3 macOS arm64 static C-API libraries,
# merge them cleanly, and package Vendor/SherpaOnnx.xcframework.
set -euo pipefail

VERSION="v2.0.3"
ARCHIVE_NAME="sherpa-onnx-${VERSION}-osx-arm64-static-no-tts-lib.tar.bz2"
ARCHIVE_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/${VERSION}/${ARCHIVE_NAME}"
ARCHIVE_SHA256="02d0059b66a8fcd20d711962943b37b59b499536077e6c3a42bb64c3d750455f"

HEADER_URL="https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/${VERSION}/sherpa-onnx/c-api/c-api.h"
HEADER_SHA256="1f738de63a206328253ff471edda96b011fa1bd6f2a028f82967a7761abc2edd"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/SherpaOnnx.xcframework"
MARKER="$OUT/.version"

if [ -d "$OUT" ] && [ "$(cat "$MARKER" 2>/dev/null)" = "$VERSION" ] \
   && [ -f "$OUT/macos-arm64/Headers/SherpaOnnx/module.modulemap" ]; then
  echo "SherpaOnnx.xcframework ($VERSION) already built at $OUT"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading sherpa-onnx $VERSION static arm64 libraries..."
curl -fL --retry 3 -o "$TMP/$ARCHIVE_NAME" "$ARCHIVE_URL"
echo "$ARCHIVE_SHA256  $TMP/$ARCHIVE_NAME" | shasum -a 256 -c - >/dev/null

echo "Downloading sherpa-onnx $VERSION C API header..."
curl -fL --retry 3 -o "$TMP/c-api.h" "$HEADER_URL"
echo "$HEADER_SHA256  $TMP/c-api.h" | shasum -a 256 -c - >/dev/null

tar -xjf "$TMP/$ARCHIVE_NAME" -C "$TMP"
LIB_DIR="$TMP/sherpa-onnx-${VERSION}-osx-arm64-static-no-tts-lib/lib"

STATIC_LIBS=()
for lib in "$LIB_DIR"/*.a; do
  base="$(basename "$lib")"
  if [ "$base" = "libsherpa-onnx-portaudio_static.a" ]; then
    continue
  fi
  STATIC_LIBS+=("$lib")
done

echo "Merging ${#STATIC_LIBS[@]} static libraries into libsherpa_onnx_all.a..."
MERGED="$TMP/libsherpa_onnx_all.a"
libtool -static -o "$MERGED" "${STATIC_LIBS[@]}"

HEADERS="$TMP/headers"
mkdir -p "$HEADERS/SherpaOnnx/sherpa-onnx/c-api"
cp "$TMP/c-api.h" "$HEADERS/SherpaOnnx/sherpa-onnx/c-api/c-api.h"
cat > "$HEADERS/SherpaOnnx/module.modulemap" <<'EOF'
module SherpaOnnx {
    header "sherpa-onnx/c-api/c-api.h"
    export *
}
EOF

echo "Verifying required C API symbols..."
REQUIRED_SYMBOLS=(
  _SherpaOnnxCreateVoiceActivityDetector
  _SherpaOnnxDestroyVoiceActivityDetector
  _SherpaOnnxVoiceActivityDetectorAcceptWaveform
  _SherpaOnnxVoiceActivityDetectorDetected
  _SherpaOnnxVoiceActivityDetectorFront
  _SherpaOnnxVoiceActivityDetectorPop
  _SherpaOnnxVoiceActivityDetectorFlush
  _SherpaOnnxVoiceActivityDetectorReset
  _SherpaOnnxCreateOfflineRecognizer
  _SherpaOnnxDestroyOfflineRecognizer
  _SherpaOnnxCreateOfflineStream
  _SherpaOnnxCreateOfflineStreamWithHotwords
  _SherpaOnnxAcceptWaveformOffline
  _SherpaOnnxDecodeOfflineStream
  _SherpaOnnxGetOfflineStreamResult
  _SherpaOnnxDestroyOfflineRecognizerResult
  _SherpaOnnxCreateSpeakerEmbeddingExtractor
  _SherpaOnnxDestroySpeakerEmbeddingExtractor
  _SherpaOnnxSpeakerEmbeddingExtractorDim
  _SherpaOnnxSpeakerEmbeddingExtractorCreateStream
  _SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding
  _SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding
)

DEFINED_SYMBOLS="$(nm -gU "$MERGED")"
for sym in "${REQUIRED_SYMBOLS[@]}"; do
  if ! grep -q " ${sym}$" <<< "$DEFINED_SYMBOLS"; then
    echo "ERROR: Required symbol $sym not found in merged library" >&2
    exit 1
  fi
done

mkdir -p "$ROOT/Vendor"
rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$MERGED" \
  -headers "$HEADERS" \
  -output "$OUT" >/dev/null

echo "$VERSION" > "$MARKER"
echo "SherpaOnnx.xcframework ($VERSION) ready at $OUT ($(du -sh "$OUT" | cut -f1))"
