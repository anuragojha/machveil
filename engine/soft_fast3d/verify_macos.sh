#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
XG2_ROOT_RAW="${MACHVEIL_ENGINE_DIR:-$REPO_ROOT/engine/xg2-decomp}"
XG2_ROOT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$XG2_ROOT_RAW")"
PORT_DIR="$XG2_ROOT/port"
if [[ ! -d "$PORT_DIR" ]]; then
  echo "ERROR: Missing bootstrapped engine at $XG2_ROOT (run ./scripts/bootstrap_engine.sh first)" >&2
  exit 1
fi
BUILD_DIR="$SCRIPT_DIR/build-macos"

TIMESTAMP="${XG2_EVIDENCE_TS:-$(date +%Y%m%d-%H%M%S)}"
EVIDENCE_DIR="${XG2_EVIDENCE_DIR:-$REPO_ROOT/evidence/watchos-$TIMESTAMP}"
ROM_PATH="${XG2_ROM_PATH:-$HOME/Downloads/baserom.us.z64}"

LLVM_CLANG="/opt/homebrew/opt/llvm/bin/clang"
LLVM_CLANGXX="/opt/homebrew/opt/llvm/bin/clang++"
PTR32_PLUGIN="$PORT_DIR/build-macos/clang/xg2ptr32.dylib"
LIBXG2GAME="$PORT_DIR/build-macos/libxg2game.a"
ALIAS_LIST="$PORT_DIR/gen/data_alias.macho"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"

mkdir -p "$BUILD_DIR/obj" "$EVIDENCE_DIR"

COMMON_FLAGS=(
  -O2 -g
  -target arm64-apple-macos15.0
  -isysroot "$MACOS_SDK"
  -fms-extensions -fwrapv -fno-strict-aliasing -ffp-contract=off
  -Wno-microsoft -Wno-ignored-attributes
  "-fpass-plugin=$PTR32_PLUGIN"
  "-I$SCRIPT_DIR/include"
  "-I$SCRIPT_DIR/include/shim"
  "-I$REPO_ROOT/include"
  "-I$PORT_DIR/src"
  "-I$PORT_DIR"
)

echo "[soft_fast3d] Compiling SoftFast3D + pure XG2 runtime objects..."

CXX_RUNTIME_SRCS=(
  "$PORT_DIR/src/lowmem.cpp"
  "$SCRIPT_DIR/src/gfx_soft_neon.cpp"
  "$SCRIPT_DIR/src/xg2_pure_runtime_glue.cpp"
  "$PORT_DIR/src/romdata.cpp"
  "$PORT_DIR/src/ultra.cpp"
  "$PORT_DIR/src/assets.cpp"
  "$PORT_DIR/src/gfxconv.cpp"
  "$PORT_DIR/src/interp.cpp"
  "$PORT_DIR/src/testmode.cpp"
  "$PORT_DIR/src/flarez.cpp"
  "$PORT_DIR/src/pcmusic.cpp"
  "$PORT_DIR/src/pcsfx.cpp"
  "$PORT_DIR/src/apple_bridge.cpp"
  "$PORT_DIR/src/posix.cpp"
  "$SCRIPT_DIR/tests/soft_replay_harness.cpp"
)

C_RUNTIME_SRCS=(
  "$PORT_DIR/src/gamecode.c"
  "$PORT_DIR/src/audio_alsyn.c"
  "$PORT_DIR/src/audio_alfilters.c"
  "$PORT_DIR/src/audio_alseq.c"
  "$PORT_DIR/src/audio_rsp.c"
  "$PORT_DIR/src/audio_glue.c"
  "$PORT_DIR/third_party/stb/stb_vorbis.c"
  "$PORT_DIR/gen/data_recipe.c"
  "$PORT_DIR/gen/stubs_lib.c"
)

ASM_RUNTIME_SRCS=(
  "$PORT_DIR/gen/data64.S"
  "$PORT_DIR/src/stack64.S"
)

CXX_SDK_FLAGS=(
  -nostdinc++
  -isystem "$MACOS_SDK/usr/include/c++/v1"
  -Wno-deprecated-declarations
)

OBJS=()
for src in "${CXX_RUNTIME_SRCS[@]}"; do
  base="$(basename "${src%.*}")"
  obj="$BUILD_DIR/obj/${base}.o"
  "$LLVM_CLANGXX" -std=c++20 "${CXX_SDK_FLAGS[@]}" "${COMMON_FLAGS[@]}" -c "$src" -o "$obj"
  OBJS+=("$obj")
done

for src in "${C_RUNTIME_SRCS[@]}"; do
  base="$(basename "${src%.*}")"
  obj="$BUILD_DIR/obj/${base}.o"
  "$LLVM_CLANG" -std=gnu17 "${COMMON_FLAGS[@]}" -w -c "$src" -o "$obj"
  OBJS+=("$obj")
done

for src in "${ASM_RUNTIME_SRCS[@]}"; do
  base="$(basename "${src%.*}")"
  obj="$BUILD_DIR/obj/${base}.o"
  "$LLVM_CLANG" -target arm64-apple-macos15.0 -isysroot "$MACOS_SDK" -c "$src" -o "$obj"
  OBJS+=("$obj")
done

echo "[soft_fast3d] Linking $BUILD_DIR/soft_replay_harness..."
"$LLVM_CLANGXX" \
  -target arm64-apple-macos15.0 \
  -isysroot "$MACOS_SDK" \
  -Wl,-w \
  -nostdlib++ "$MACOS_SDK/usr/lib/libc++.tbd" \
  "${OBJS[@]}" \
  "-Wl,-force_load,$LIBXG2GAME" \
  "-Wl,-alias_list,$ALIAS_LIST" \
  -framework CoreFoundation \
  -framework CoreGraphics \
  -framework ImageIO \
  -o "$BUILD_DIR/soft_replay_harness"

echo "[soft_fast3d] Running menus.xg2r replay [360, 720, 1080, 1440]..."
XG2_PAK="$BUILD_DIR/test_menus.mpk" \
XG2_REPLAY="$XG2_ROOT/tests/replays/menus.xg2r" \
  "$BUILD_DIR/soft_replay_harness" \
  --rom "$ROM_PATH" \
  --out-dir "$EVIDENCE_DIR" \
  --prefix menus \
  --max-frame 1440 2>&1 | tee "$EVIDENCE_DIR/soft_neon_menus.log"

echo "[soft_fast3d] Running race.xg2r replay [360, 720, 1080, 1440]..."
XG2_PAK="$BUILD_DIR/test_race.mpk" \
XG2_REPLAY="$XG2_ROOT/tests/replays/race.xg2r" \
  "$BUILD_DIR/soft_replay_harness" \
  --rom "$ROM_PATH" \
  --out-dir "$EVIDENCE_DIR" \
  --prefix race \
  --max-frame 1440 2>&1 | tee "$EVIDENCE_DIR/soft_neon_race.log"

echo "[soft_fast3d] Stitching contact sheet..."
"$BUILD_DIR/soft_replay_harness" \
  --stitch "$EVIDENCE_DIR" "$EVIDENCE_DIR/soft_neon_menus_and_race.png" \
  2>&1 | tee -a "$EVIDENCE_DIR/soft_neon_race.log"

echo "[soft_fast3d] Evidence ready at: $EVIDENCE_DIR/soft_neon_menus_and_race.png"
