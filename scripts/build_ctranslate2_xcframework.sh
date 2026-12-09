#!/usr/bin/env bash
# Build CTranslate2 (CPU INT8, Accelerate + Ruy, macOS arm64 static) + SentencePiece
# + minimal C bridge and package Vendor/CTranslate2Bridge.xcframework.
# Internal C++ and protobuf symbols are localized via `ld -r -exported_symbol` so
# CTranslate2Bridge never collides with libonnxruntime's bundled protobuf-lite.
set -euo pipefail

CT2_VERSION="v4.9.2"
SPM_VERSION="v0.2.1"
BUILD_TAG="${CT2_VERSION}_${SPM_VERSION}_v1"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/CTranslate2Bridge.xcframework"
MARKER="$OUT/.version"

if [ -d "$OUT" ] && [ "$(cat "$MARKER" 2>/dev/null)" = "$BUILD_TAG" ] \
   && [ -f "$OUT/macos-arm64/Headers/CTranslate2Bridge/module.modulemap" ]; then
  echo "CTranslate2Bridge.xcframework ($BUILD_TAG) already built at $OUT"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

JOBS="$(sysctl -n hw.ncpu)"
MIN_MACOS="15.0"

echo "Cloning SentencePiece $SPM_VERSION..."
git clone --depth 1 --branch "$SPM_VERSION" https://github.com/google/sentencepiece.git "$TMP/sentencepiece"

echo "Building SentencePiece static library (arm64)..."
cmake -S "$TMP/sentencepiece" -B "$TMP/build-spm" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DSPM_ENABLE_SHARED=OFF \
  -DSPM_ENABLE_TCMALLOC=OFF \
  -DSPM_USE_BUILTIN_PROTOBUF=ON \
  -DSPM_BUILD_TEST=OFF \
  -DCMAKE_INSTALL_PREFIX="$TMP/install-spm" >/dev/null
cmake --build "$TMP/build-spm" --target sentencepiece-static -j "$JOBS" >/dev/null

echo "Cloning CTranslate2 $CT2_VERSION (with submodules)..."
git clone --depth 1 --branch "$CT2_VERSION" https://github.com/OpenNMT/CTranslate2.git "$TMP/ctranslate2"
git -C "$TMP/ctranslate2" submodule update --init --recursive --depth 1

echo "Building CTranslate2 static library (CPU INT8, Accelerate + Ruy, arm64)..."
cmake -S "$TMP/ctranslate2" -B "$TMP/build-ct2" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_MACOS" \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DBUILD_SHARED_LIBS=OFF \
  -DBUILD_CLI=OFF \
  -DBUILD_TESTS=OFF \
  -DWITH_MKL=OFF \
  -DWITH_DNNL=OFF \
  -DWITH_OPENBLAS=OFF \
  -DWITH_CUDA=OFF \
  -DWITH_CUDNN=OFF \
  -DWITH_ACCELERATE=ON \
  -DWITH_RUY=ON \
  -DOPENMP_RUNTIME=NONE \
  -DENABLE_CPU_DISPATCH=ON \
  -DCMAKE_INSTALL_PREFIX="$TMP/install-ct2" >/dev/null
cmake --build "$TMP/build-ct2" --target ctranslate2 -j "$JOBS" >/dev/null
cmake --install "$TMP/build-ct2" >/dev/null

HEADERS="$TMP/headers"
MOD_HEADERS="$HEADERS/CTranslate2Bridge"
mkdir -p "$MOD_HEADERS"

cat > "$MOD_HEADERS/ct2_bridge.h" <<'EOF'
#ifndef CT2_BRIDGE_H
#define CT2_BRIDGE_H

#define CT2_BRIDGE_API __attribute__((visibility("default")))

#ifdef __cplusplus
extern "C" {
#endif

/// Create an INT8 CPU CTranslate2 Opus-MT translator with SentencePiece tokenization.
/// Returns NULL on error and populates *error_out (free with ct2_string_free).
CT2_BRIDGE_API void* ct2_translator_create(
    const char* model_dir,
    const char* target_token,
    int beam_size,
    int num_threads,
    char** error_out
);

/// Translate UTF-8 text into UTF-8 output.
/// Returns 0 on success (populating *output_out, free with ct2_string_free),
/// or non-zero on error (populating *error_out, free with ct2_string_free).
CT2_BRIDGE_API int ct2_translator_translate(
    void* handle,
    const char* text,
    char** output_out,
    char** error_out
);

/// Destroy a translator handle created by ct2_translator_create.
CT2_BRIDGE_API void ct2_translator_free(void* handle);

/// Free a string returned via output_out or error_out.
CT2_BRIDGE_API void ct2_string_free(char* str);

#ifdef __cplusplus
}
#endif

#endif /* CT2_BRIDGE_H */
EOF

cat > "$MOD_HEADERS/module.modulemap" <<'EOF'
module CTranslate2Bridge {
    header "ct2_bridge.h"
    export *
}
EOF

cat > "$TMP/ct2_bridge.cpp" <<'EOF'
#include "ct2_bridge.h"

#include <algorithm>
#include <cctype>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

#include <ctranslate2/translator.h>
#include <sentencepiece_processor.h>

namespace {

char* copy_cstr(const std::string& s) {
    char* out = static_cast<char*>(std::malloc(s.size() + 1));
    if (out) {
        std::memcpy(out, s.c_str(), s.size() + 1);
    }
    return out;
}

void set_error(char** error_out, const std::string& message) {
    if (error_out) {
        *error_out = copy_cstr(message);
    }
}

std::string trim_whitespace(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && std::isspace(static_cast<unsigned char>(s[start]))) {
        ++start;
    }
    size_t end = s.size();
    while (end > start && std::isspace(static_cast<unsigned char>(s[end - 1]))) {
        --end;
    }
    return s.substr(start, end - start);
}

struct TranslatorHandle {
    std::unique_ptr<ctranslate2::Translator> translator;
    sentencepiece::SentencePieceProcessor sp_source;
    sentencepiece::SentencePieceProcessor sp_target;
    std::string target_token;
    size_t beam_size = 1;
    size_t max_decoding_length = 256;
};

}  // namespace

extern "C" {

void* ct2_translator_create(
    const char* model_dir,
    const char* target_token,
    int beam_size,
    int num_threads,
    char** error_out
) {
    if (error_out) {
        *error_out = nullptr;
    }
    if (!model_dir || !*model_dir) {
        set_error(error_out, "Model directory path is empty.");
        return nullptr;
    }
    try {
        std::filesystem::path dir(model_dir);
        const char* required[] = {
            "config.json",
            "model.bin",
            "shared_vocabulary.json",
            "source.spm",
            "target.spm"
        };
        for (const char* filename : required) {
            if (!std::filesystem::exists(dir / filename)) {
                set_error(error_out, std::string("Opus-MT model folder is missing ") + (dir / filename).string());
                return nullptr;
            }
        }

        auto handle = std::make_unique<TranslatorHandle>();
        handle->target_token = target_token ? std::string(target_token) : std::string();
        handle->beam_size = static_cast<size_t>(std::max(1, beam_size));

        auto src_status = handle->sp_source.Load((dir / "source.spm").string());
        if (!src_status.ok()) {
            set_error(error_out, std::string("Failed to load source.spm: ") + src_status.ToString());
            return nullptr;
        }
        auto tgt_status = handle->sp_target.Load((dir / "target.spm").string());
        if (!tgt_status.ok()) {
            set_error(error_out, std::string("Failed to load target.spm: ") + tgt_status.ToString());
            return nullptr;
        }

        ctranslate2::ReplicaPoolConfig pool_config;
        pool_config.num_threads_per_replica = static_cast<size_t>(std::max(1, num_threads));

        handle->translator = std::make_unique<ctranslate2::Translator>(
            dir.string(),
            ctranslate2::Device::CPU,
            ctranslate2::ComputeType::INT8,
            std::vector<int>{0},
            false,
            pool_config
        );
        return handle.release();
    } catch (const std::exception& e) {
        set_error(error_out, std::string("Failed to initialize CTranslate2 translator: ") + e.what());
        return nullptr;
    } catch (...) {
        set_error(error_out, "Failed to initialize CTranslate2 translator: unknown error");
        return nullptr;
    }
}

int ct2_translator_translate(
    void* raw_handle,
    const char* text,
    char** output_out,
    char** error_out
) {
    if (output_out) {
        *output_out = nullptr;
    }
    if (error_out) {
        *error_out = nullptr;
    }
    if (!raw_handle) {
        set_error(error_out, "Translator handle is null.");
        return -1;
    }
    try {
        auto* handle = static_cast<TranslatorHandle*>(raw_handle);
        std::string input = text ? trim_whitespace(std::string(text)) : std::string();
        if (input.empty()) {
            if (output_out) {
                *output_out = copy_cstr("");
            }
            return 0;
        }

        std::vector<std::string> pieces;
        if (!handle->target_token.empty()) {
            pieces.push_back(handle->target_token);
        }
        std::vector<std::string> encoded;
        auto encode_status = handle->sp_source.Encode(input, &encoded);
        if (!encode_status.ok()) {
            set_error(error_out, std::string("SentencePiece encode failed: ") + encode_status.ToString());
            return -2;
        }
        pieces.insert(pieces.end(), encoded.begin(), encoded.end());
        pieces.push_back("</s>");

        ctranslate2::TranslationOptions options;
        options.beam_size = handle->beam_size;
        options.max_decoding_length = handle->max_decoding_length;

        auto results = handle->translator->translate_batch({pieces}, options);
        if (results.empty() || results[0].hypotheses.empty()) {
            set_error(error_out, "Opus-MT returned no hypothesis.");
            return -3;
        }

        const auto& hyp = results[0].output();
        std::vector<int> ids;
        ids.reserve(hyp.size());
        int unk_id = handle->sp_target.unk_id();
        for (const auto& piece : hyp) {
            if (piece == "</s>" || piece == "<pad>" || piece == "<unk>") {
                continue;
            }
            int id = handle->sp_target.PieceToId(piece);
            ids.push_back(id >= 0 ? id : unk_id);
        }

        std::string decoded;
        auto decode_status = handle->sp_target.Decode(ids, &decoded);
        if (!decode_status.ok()) {
            set_error(error_out, std::string("SentencePiece decode failed: ") + decode_status.ToString());
            return -4;
        }

        if (output_out) {
            *output_out = copy_cstr(trim_whitespace(decoded));
        }
        return 0;
    } catch (const std::exception& e) {
        set_error(error_out, std::string("CTranslate2 translation failed: ") + e.what());
        return -5;
    } catch (...) {
        set_error(error_out, "CTranslate2 translation failed: unknown error");
        return -5;
    }
}

void ct2_translator_free(void* raw_handle) {
    if (!raw_handle) {
        return;
    }
    delete static_cast<TranslatorHandle*>(raw_handle);
}

void ct2_string_free(char* str) {
    std::free(str);
}

}  // extern "C"
EOF

echo "Compiling ct2_bridge.cpp..."
clang++ -std=c++17 -O2 -arch arm64 -mmacosx-version-min="$MIN_MACOS" \
  -fvisibility=hidden \
  -I"$MOD_HEADERS" \
  -I"$TMP/install-ct2/include" \
  -I"$TMP/sentencepiece/src" \
  -c "$TMP/ct2_bridge.cpp" -o "$TMP/ct2_bridge.o"

# Collect all static libraries produced by CTranslate2 (including ruy/cpu_features) and SentencePiece.
DEP_LIBS=("$TMP/build-spm/src/libsentencepiece.a")
while IFS= read -r lib; do
  DEP_LIBS+=("$lib")
done < <(find "$TMP/build-ct2" -name "*.a" | sort)

echo "Localizing internal C++/protobuf symbols into single object (${#DEP_LIBS[@]} archives)..."
ld -r -arch arm64 \
  -exported_symbol _ct2_translator_create \
  -exported_symbol _ct2_translator_translate \
  -exported_symbol _ct2_translator_free \
  -exported_symbol _ct2_string_free \
  "$TMP/ct2_bridge.o" \
  "${DEP_LIBS[@]}" \
  -o "$TMP/ct2_bridge_localized.o"

MERGED="$TMP/libCTranslate2Bridge.a"
libtool -static -o "$MERGED" "$TMP/ct2_bridge_localized.o"

echo "Verifying exported C API symbols..."
EXPORTED="$(nm -gU "$MERGED")"
for sym in _ct2_translator_create _ct2_translator_translate _ct2_translator_free _ct2_string_free; do
  if ! grep -q " ${sym}$" <<< "$EXPORTED"; then
    echo "ERROR: Missing exported symbol $sym" >&2
    exit 1
  fi
done
EXPORT_COUNT="$(echo "$EXPORTED" | grep -c ' T ' || true)"
echo "Exported global text symbols in libCTranslate2Bridge.a: $EXPORT_COUNT"

mkdir -p "$ROOT/Vendor"
rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$MERGED" \
  -headers "$HEADERS" \
  -output "$OUT" >/dev/null

echo "$BUILD_TAG" > "$MARKER"
echo "CTranslate2Bridge.xcframework ($BUILD_TAG) ready at $OUT ($(du -sh "$OUT" | cut -f1))"
