#!/usr/bin/env bash
# apps/watchOS/build_watchos.sh
# Cross-compiles all 1,040 xg2game C functions + pure XG2Core runtime + SoftFast3D ARM NEON rasterizer
# + WristStickKit + two-mode SwiftUI MachVeilWatch.app for BOTH:
#   1. watchOS device     (arm64-apple-watchos26.0 via xcrun --sdk watchos)
#   2. watchOS simulator  (arm64-apple-watchos26.0-simulator via xcrun --sdk watchsimulator)
set -euo pipefail

WATCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$WATCH_DIR/../.." && pwd)"
XG2_ROOT_RAW="${MACHVEIL_ENGINE_DIR:-$REPO_ROOT/engine/xg2-decomp}"
XG2_ROOT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$XG2_ROOT_RAW")"
PORT_DIR="$XG2_ROOT/port"
if [[ ! -d "$PORT_DIR" ]]; then
  echo "ERROR: Missing bootstrapped engine at $XG2_ROOT (run ./scripts/bootstrap_engine.sh first)" >&2
  exit 1
fi
SOFT_DIR="$REPO_ROOT/engine/soft_fast3d"
WRIST_PKG_DIR="$REPO_ROOT/packages/WristStickKit/Sources/WristStickKit"
BUILD_ROOT="$WATCH_DIR/build"

LLVM_CLANG="/opt/homebrew/opt/llvm/bin/clang"
LLVM_CLANGXX="/opt/homebrew/opt/llvm/bin/clang++"
SWIFTC="$(xcrun --find swiftc)"
AR_BIN="$(xcrun --find ar)"
RANLIB_BIN="$(xcrun --find ranlib)"

PTR32_PLUGIN="$PORT_DIR/build-macos/clang/xg2ptr32.dylib"
ALIAS_LIST="$PORT_DIR/gen/data_alias.macho"
SOURCES_CMAKE="$PORT_DIR/gen/sources.cmake"

WATCHOS_SDK="$(xcrun --sdk watchos --show-sdk-path)"
WATCHSIM_SDK="$(xcrun --sdk watchsimulator --show-sdk-path)"

JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 8)"

if [[ ! -f "$PTR32_PLUGIN" ]]; then
  echo "ERROR: Missing xg2ptr32 clang pass plugin at $PTR32_PLUGIN" >&2
  exit 1
fi

mkdir -p "$BUILD_ROOT"
GAME_LIST_FILE="$BUILD_ROOT/xg2game_sources.txt"
sed -n 's|^[[:space:]]*"\${XG2_ROOT}/\(.*\.c\)"|\1|p' "$SOURCES_CMAKE" > "$GAME_LIST_FILE"
GAME_COUNT="$(wc -l < "$GAME_LIST_FILE" | tr -d ' ')"
echo "[watchOS] Discovered $GAME_COUNT xg2game C translation units from sources.cmake"

build_variant() {
  local variant_name="$1"   # watchos-device | watchos-sim
  local target_triple="$2"  # arm64-apple-watchos26.0 | arm64-apple-watchos26.0-simulator
  local sdk_path="$3"
  local archive_tag="$4"    # watchos | watchsim

  local out_dir="$BUILD_ROOT/$variant_name"
  local game_obj_dir="$out_dir/obj_game"
  local core_obj_dir="$out_dir/obj_core"
  local swift_obj_dir="$out_dir/obj_swift"
  local mod_dir="$out_dir/Modules"
  local app_dir="$out_dir/MachVeilWatch.app"
  local stage_app_dir="$out_dir/MachVeilWatch.app.staging"

  rm -rf "$stage_app_dir"
  mkdir -p "$game_obj_dir" "$core_obj_dir" "$swift_obj_dir" "$mod_dir" "$stage_app_dir"

  echo "================================================================"
  echo "[watchOS] Building $variant_name ($target_triple)"
  echo "[watchOS] SDK: $sdk_path"
  echo "================================================================"

  # 1. Compile all 1,040 xg2game C files in parallel with Homebrew LLVM + xg2ptr32 pass plugin
  local game_helper="$out_dir/compile_one_game.sh"
  local stamp_file="$out_dir/xg2game_deps.sha256"
  cat > "$game_helper" <<EOF
#!/usr/bin/env bash
set -euo pipefail
rel="\$1"
src="$XG2_ROOT/\$rel"
flat="\${rel//\//__}"
obj="$game_obj_dir/\${flat%.c}.o"
if [[ -f "\$obj" && "\$obj" -nt "\$src" && "\$obj" -nt "$stamp_file" ]]; then
  exit 0
fi
exec "$LLVM_CLANG" \\
  -O2 -g \\
  -target "$target_triple" \\
  -isysroot "$sdk_path" \\
  -x c -std=gnu17 -fms-extensions -funsigned-char \\
  -include "$PORT_DIR/include/pc_compat.h" \\
  -include "$XG2_ROOT/include/common.h" \\
  "-fpass-plugin=$PTR32_PLUGIN" \\
  -DTARGET_PC=1 -DAVOID_UB=1 \\
  -Wno-everything -ffp-contract=off -fwrapv -fno-strict-aliasing \\
  -ftrivial-auto-var-init=zero \\
  "-I$XG2_ROOT/include" \\
  -c "\$src" -o "\$obj"
EOF
  chmod +x "$game_helper"

  # Track digest of compiler script + forced headers + common headers + xg2ptr32 pass plugin
  local new_digest
  new_digest="$(
    {
      "$LLVM_CLANG" --version
      shasum -a 256 "$game_helper" "$PTR32_PLUGIN" "$PORT_DIR/include/pc_compat.h"
      find "$XG2_ROOT/include" -type f -name '*.h' -print0 | sort -z | xargs -0 shasum -a 256
    } | shasum -a 256 | awk '{print $1}'
  )"
  if [[ ! -f "$stamp_file" ]] || [[ "$(cat "$stamp_file")" != "$new_digest" ]]; then
    echo "[watchOS][$variant_name] Dependency/flag digest changed -> invalidating cached game objects"
    rm -rf "$game_obj_dir"
    mkdir -p "$game_obj_dir"
    printf '%s\n' "$new_digest" > "$stamp_file"
  fi

  echo "[watchOS][$variant_name] Compiling $GAME_COUNT xg2game C files ($JOBS jobs)..."
  xargs -P "$JOBS" -n 1 "$game_helper" < "$GAME_LIST_FILE"

  local lib_game="$out_dir/libxg2game_${archive_tag}.a"
  local game_manifest="$out_dir/xg2game_objects.txt"
  rm -f "$lib_game" "$game_manifest"
  while IFS= read -r rel; do
    [[ -z "$rel" ]] && continue
    local flat="${rel//\//__}"
    printf '%s\n' "$game_obj_dir/${flat%.c}.o" >> "$game_manifest"
  done < "$GAME_LIST_FILE"
  xargs "$AR_BIN" crs "$lib_game" < "$game_manifest"
  "$RANLIB_BIN" "$lib_game"
  echo "[watchOS][$variant_name] Archived $lib_game from exact $GAME_COUNT manifest entries"

  # 2. Compile pure XG2Core runtime + SoftFast3D ARM NEON rasterizer + WatchEngineBridge
  local common_flags=(
    -O2 -g
    -target "$target_triple"
    -isysroot "$sdk_path"
    -fms-extensions -fwrapv -fno-strict-aliasing -ffp-contract=off
    -Wno-microsoft -Wno-ignored-attributes
    "-fpass-plugin=$PTR32_PLUGIN"
    "-I$WATCH_DIR/NativeBridge"
    "-I$SOFT_DIR/include"
    "-I$SOFT_DIR/include/shim"
    "-I$REPO_ROOT/include"
    "-I$PORT_DIR/src"
    "-I$PORT_DIR"
  )
  local cxx_sdk_flags=(
    -nostdinc++
    -isystem "$sdk_path/usr/include/c++/v1"
    -Wno-deprecated-declarations
  )

  echo "[watchOS][$variant_name] Compiling XG2Core + SoftFast3D + WatchEngineBridge..."
  # lowmem.cpp compiled to lowmem.o and ALSO passed FIRST at link time so constructor(101) sets g_xg2_ptr_base first!
  "$LLVM_CLANGXX" -std=c++20 "${cxx_sdk_flags[@]}" "${common_flags[@]}" \
    -c "$PORT_DIR/src/lowmem.cpp" -o "$core_obj_dir/lowmem.o"

  local cxx_srcs=(
    "$SOFT_DIR/src/gfx_soft_neon.cpp"
    "$SOFT_DIR/src/xg2_pure_runtime_glue.cpp"
    "$WATCH_DIR/NativeBridge/watchos_posix_preempt.cpp"
    "$PORT_DIR/src/romdata.cpp"
    "$PORT_DIR/src/ultra.cpp"
    "$PORT_DIR/src/assets.cpp"
    "$PORT_DIR/src/gfxconv.cpp"
    "$PORT_DIR/src/interp.cpp"
    "$PORT_DIR/src/testmode.cpp"
    "$PORT_DIR/src/flarez.cpp"
    "$PORT_DIR/src/pcmusic.cpp"
    "$PORT_DIR/src/pcsfx.cpp"
    "$REPO_ROOT/engine/apple_port/apple_bridge.cpp"
    "$PORT_DIR/src/posix.cpp"
  )

  local core_objs=()
  for src in "${cxx_srcs[@]}"; do
    local base
    base="$(basename "${src%.*}")"
    local obj="$core_obj_dir/${base}.o"
    "$LLVM_CLANGXX" -std=c++20 "${cxx_sdk_flags[@]}" "${common_flags[@]}" \
      -include "$WATCH_DIR/NativeBridge/watchos_compat.h" \
      -c "$src" -o "$obj"
    core_objs+=("$obj")
  done

  # Objective-C++ WatchEngineBridge.mm (uses Xcode clang++ against the watchOS SDK Objective-C/AVFAudio headers)
  xcrun clang++ -std=c++20 -fobjc-arc -O2 -g \
    -target "$target_triple" \
    -isysroot "$sdk_path" \
    "-I$WATCH_DIR/NativeBridge" \
    "-I$SOFT_DIR/include" \
    "-I$REPO_ROOT/include" \
    "-I$PORT_DIR/src" \
    -c "$WATCH_DIR/NativeBridge/WatchEngineBridge.mm" \
    -o "$core_obj_dir/WatchEngineBridge.o"
  core_objs+=("$core_obj_dir/WatchEngineBridge.o")

  local c_srcs=(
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
  for src in "${c_srcs[@]}"; do
    local base
    base="$(basename "${src%.*}")"
    local obj="$core_obj_dir/${base}.o"
    "$LLVM_CLANG" -std=gnu17 "${common_flags[@]}" -w -c "$src" -o "$obj"
    core_objs+=("$obj")
  done

  for src in "$PORT_DIR/gen/data64.S" "$PORT_DIR/src/stack64.S"; do
    local base
    base="$(basename "${src%.*}")"
    local obj="$core_obj_dir/${base}.o"
    "$LLVM_CLANG" -target "$target_triple" -isysroot "$sdk_path" -c "$src" -o "$obj"
    core_objs+=("$obj")
  done

  local lib_core="$out_dir/libxg2core_${archive_tag}.a"
  rm -f "$lib_core"
  "$AR_BIN" crs "$lib_core" "$core_obj_dir/lowmem.o" "${core_objs[@]}"
  "$RANLIB_BIN" "$lib_core"
  echo "[watchOS][$variant_name] Archived $lib_core"

  # 3. Compile WristStickKit Swift module for this watchOS target
  echo "[watchOS][$variant_name] Compiling WristStickKit Swift module..."
  local lib_wrist="$out_dir/libWristStickKit_${archive_tag}.a"
  rm -f "$lib_wrist"
  "$SWIFTC" \
    -O \
    -target "$target_triple" \
    -sdk "$sdk_path" \
    -module-name WristStickKit \
    -parse-as-library \
    -emit-module -emit-module-path "$mod_dir/WristStickKit.swiftmodule" \
    -emit-library -static -o "$lib_wrist" \
    "$WRIST_PKG_DIR/MotionSample.swift" \
    "$WRIST_PKG_DIR/MotionSteeringFilter.swift" \
    "$WRIST_PKG_DIR/RecoilImpulseDetector.swift" \
    "$WRIST_PKG_DIR/WristLinkPacket.swift" \
    "$WRIST_PKG_DIR/WristLinkTransport.swift"

  # 4. Compile & link MachVeilWatch.app binary (with lowmem.o FIRST, -force_load libxg2game, -alias_list data_alias.macho)
  echo "[watchOS][$variant_name] Compiling and linking MachVeilWatch.app..."
  "$SWIFTC" \
    -O \
    -target "$target_triple" \
    -sdk "$sdk_path" \
    -module-name MachVeilWatch \
    -parse-as-library \
    -I "$mod_dir" \
    -Xcc "-I$WATCH_DIR/NativeBridge" \
    -Xcc "-I$REPO_ROOT/include" \
    -import-objc-header "$WATCH_DIR/NativeBridge/WatchEngineBridge.h" \
    "$WATCH_DIR/Sources/WatchRomReceiver.swift" \
    "$WATCH_DIR/Sources/WatchMotionController.swift" \
    "$WATCH_DIR/Sources/PairedControllerView.swift" \
    "$WATCH_DIR/Sources/StandaloneWatchGameView.swift" \
    "$WATCH_DIR/Sources/MachVeilWatchApp.swift" \
    "$core_obj_dir/lowmem.o" \
    "$lib_wrist" \
    "$lib_core" \
    -Xlinker -w \
    -Xlinker -force_load -Xlinker "$lib_game" \
    -Xlinker -alias_list -Xlinker "$ALIAS_LIST" \
    -lc++ \
    -framework Foundation \
    -framework SwiftUI \
    -framework WatchKit \
    -framework WatchConnectivity \
    -framework CoreMotion \
    -framework Network \
    -framework AVFAudio \
    -framework CoreGraphics \
    -o "$stage_app_dir/MachVeilWatch"

  cp "$WATCH_DIR/Info.plist" "$stage_app_dir/Info.plist"
  printf "APPL????" > "$stage_app_dir/PkgInfo"

  # Verify clean bundle manifest (strictly executable + Info.plist + PkgInfo, zero ROM files)
  if find "$stage_app_dir" \( -name "*.z64" -o -name "*.n64" -o -name "*.v64" \) | grep -q .; then
    echo "ERROR: Prohibited ROM file detected in $stage_app_dir!" >&2
    rm -rf "$stage_app_dir"
    exit 1
  fi
  local file_count
  file_count="$(find "$stage_app_dir" -type f | wc -l | tr -d ' ')"
  if [[ "$file_count" != "3" ]]; then
    echo "ERROR: Unexpected file count ($file_count != 3) in $stage_app_dir!" >&2
    find "$stage_app_dir" -type f >&2
    exit 1
  fi

  rm -rf "$app_dir"
  mv "$stage_app_dir" "$app_dir"

  echo "[watchOS][$variant_name] Built clean ROM-free bundle $app_dir/MachVeilWatch successfully!"
}

build_variant "watchos-device" "arm64-apple-watchos26.0" "$WATCHOS_SDK" "watchos"
build_variant "watchos-sim" "arm64-apple-watchos26.0-simulator" "$WATCHSIM_SDK" "watchsim"

echo "[watchOS] Both watchOS device and watchOS simulator builds succeeded!"
