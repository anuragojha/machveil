#!/usr/bin/env bash
# apps/iOS-Duo/build_ios_duo.sh
# Cross-compiles the bootstrapped engine C/C++ runtime + native iOS Metal/EDR Fast3D
# using Homebrew LLVM + xg2ptr32.dylib, compiles DuoDeckKit + XG2AppleKit + WristStickKit,
# and links MachVeilDuo.app with zero macOS Homebrew dylib dependencies.
#
# Usage:
#   ./build_ios_duo.sh                      # Default: IOS_TARGET=simulator (arm64-apple-ios26.0-simulator)
#   IOS_TARGET=device ./build_ios_duo.sh    # Device:  arm64-apple-ios26.0 (iphoneos SDK)

set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$APP_DIR/../.." && pwd)"
XG2_ROOT_RAW="${MACHVEIL_ENGINE_DIR:-$REPO_ROOT/engine/xg2-decomp}"
XG2_ROOT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$XG2_ROOT_RAW")"
PORT_DIR="$XG2_ROOT/port"
BUILD_ROOT="$APP_DIR/build"
if [ ! -d "$PORT_DIR" ]; then
    echo "error: missing bootstrapped engine at $XG2_ROOT (run ./scripts/bootstrap_engine.sh first)" >&2
    exit 1
fi

IOS_TARGET="${IOS_TARGET:-simulator}"
case "$IOS_TARGET" in
    simulator|sim)
        IOS_TARGET="simulator"
        SDK_NAME="iphonesimulator"
        TARGET_TRIPLE="arm64-apple-ios26.0-simulator"
        GAME_LIB="$BUILD_ROOT/libxg2game_iossim.a"
        CORE_LIB="$BUILD_ROOT/libxg2core_ios.a"
        SUB_BUILD="$BUILD_ROOT/iossim"
        APP_OUT="$BUILD_ROOT/MachVeilDuo.app"
        ;;
    device|ios|iphoneos)
        IOS_TARGET="device"
        SDK_NAME="iphoneos"
        TARGET_TRIPLE="arm64-apple-ios26.0"
        GAME_LIB="$BUILD_ROOT/libxg2game_ios.a"
        CORE_LIB="$BUILD_ROOT/libxg2core_ios_device.a"
        SUB_BUILD="$BUILD_ROOT/iosdevice"
        APP_OUT="$BUILD_ROOT/MachVeilDuo-device.app"
        ;;
    *)
        echo "error: unsupported IOS_TARGET='$IOS_TARGET' (expected 'simulator' or 'device')" >&2
        exit 1
        ;;
esac

SDK_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk "$SDK_NAME" --show-sdk-version 2>/dev/null || echo "unknown")"

# Locate Homebrew LLVM 22+ (required for __ptr32 + xg2ptr32 pass plugin)
LLVM_CC="${LLVM_CC:-}"
if [ -z "$LLVM_CC" ]; then
    for cand in \
        /opt/homebrew/opt/llvm/bin/clang \
        /opt/homebrew/opt/llvm@22/bin/clang \
        /opt/homebrew/opt/llvm@21/bin/clang \
        /opt/homebrew/opt/llvm@20/bin/clang \
        /opt/homebrew/opt/llvm@19/bin/clang; do
        if [ -x "$cand" ]; then
            LLVM_CC="$cand"
            break
        fi
    done
fi
if [ -z "$LLVM_CC" ] || [ ! -x "$LLVM_CC" ]; then
    echo "error: Homebrew LLVM clang not found at /opt/homebrew/opt/llvm/bin/clang" >&2
    exit 1
fi
LLVM_CXX="${LLVM_CXX:-${LLVM_CC}++}"
if [ -z "$LLVM_CXX" ] || [ ! -x "$LLVM_CXX" ]; then
    echo "error: Homebrew LLVM clang++ not found at '$LLVM_CXX'" >&2
    exit 1
fi

PLUGIN_DYLIB="${XG2_PLUGIN_DYLIB:-$PORT_DIR/build-macos/clang/xg2ptr32.dylib}"
if [ ! -f "$PLUGIN_DYLIB" ]; then
    echo "error: missing xg2ptr32 pass plugin at $PLUGIN_DYLIB" >&2
    exit 1
fi

APPLE_CC="$(xcrun --sdk "$SDK_NAME" --find clang)"
APPLE_CXX="$(xcrun --sdk "$SDK_NAME" --find clang++)"
APPLE_SWIFTC="$(xcrun --sdk "$SDK_NAME" --find swiftc)"
APPLE_LIBTOOL="$(xcrun --sdk "$SDK_NAME" --find libtool)"

GAME_OBJ_DIR="$SUB_BUILD/game_objs"
RUNTIME_OBJ_DIR="$SUB_BUILD/runtime_objs"
SWIFT_OBJ_DIR="$SUB_BUILD/swift_objs"
SWIFT_MOD_DIR="$SUB_BUILD/swift_mods"
CMOD_DIR="$SUB_BUILD/cmods"

mkdir -p "$BUILD_ROOT" "$GAME_OBJ_DIR" "$RUNTIME_OBJ_DIR" "$SWIFT_OBJ_DIR" "$SWIFT_MOD_DIR" "$CMOD_DIR"

# Serialize concurrent builds of the same target (iossim vs iosdevice) via an OS-level flock on fd 9
exec 9>"$SUB_BUILD/.build.lock"
python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'

echo "=== MachVeilDuo Build ==="
echo "  IOS_TARGET    : $IOS_TARGET ($TARGET_TRIPLE)"
echo "  SDK_PATH      : $SDK_PATH"
echo "  LLVM_CC       : $LLVM_CC"
echo "  PLUGIN_DYLIB  : $PLUGIN_DYLIB"

# ---------------------------------------------------------------------------
# Step 1: Parallel Cross-Compile of All 1,040 Decompiled Game C Files
# ---------------------------------------------------------------------------
echo "[1/5] Cross-compiling bootstrapped game C translation units -> $(basename "$GAME_LIB")..."
python3 - "$PORT_DIR/gen/sources.cmake" "$XG2_ROOT" "$PORT_DIR" "$GAME_OBJ_DIR" "$GAME_LIB" \
    "$LLVM_CC" "$APPLE_LIBTOOL" "$TARGET_TRIPLE" "$SDK_PATH" "$PLUGIN_DYLIB" << 'PYEOF'
import concurrent.futures
import hashlib
import os
import re
import subprocess
import sys

(sources_cmake, xg2_root, port_dir, obj_dir, out_lib,
 llvm_cc, libtool_bin, target_triple, sdk_path, plugin_dylib) = sys.argv[1:11]

with open(sources_cmake, "r", encoding="utf-8") as f:
    text = f.read()

rel_matches = re.findall(r'"\$\{XG2_ROOT\}/([^"]+\.c)"', text)
if not rel_matches:
    raise SystemExit("Failed to parse game C files from sources.cmake")

def file_sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fp:
        while True:
            chunk = fp.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()

llvm_real = os.path.realpath(llvm_cc)
plugin_real = os.path.realpath(plugin_dylib)
libtool_real = os.path.realpath(libtool_bin)
llvm_stat = os.stat(llvm_real)
libtool_stat = os.stat(libtool_real)
plugin_sha = file_sha256(plugin_real)
llvm_ver = subprocess.check_output([llvm_real, "--version"], text=True).strip()

pc_compat = os.path.join(port_dir, "include", "pc_compat.h")
common_h = os.path.join(xg2_root, "include", "common.h")
hdr_files = {os.path.realpath(pc_compat), os.path.realpath(common_h)}
for inc_dir in (os.path.join(xg2_root, "include"), os.path.join(port_dir, "include")):
    if os.path.isdir(inc_dir):
        for root_d, _, files in os.walk(inc_dir):
            for fn in files:
                if fn.endswith((".h", ".hpp", ".inc")):
                    hdr_files.add(os.path.realpath(os.path.join(root_d, fn)))

hdr_hasher = hashlib.sha256()
for hp in sorted(hdr_files):
    rel_hp = os.path.relpath(hp, xg2_root)
    hdr_hasher.update(rel_hp.encode("utf-8") + b"\0")
    hdr_hasher.update(file_sha256(hp).encode("ascii") + b"\n")
headers_sha = hdr_hasher.hexdigest()

base_cmd = [
    llvm_cc,
    "-target", target_triple,
    "-isysroot", sdk_path,
    "-x", "c",
    "-std=gnu17",
    "-O2",
    "-fms-extensions",
    "-funsigned-char",
    "-Wno-everything",
    "-ffp-contract=off",
    "-fwrapv",
    "-fno-strict-aliasing",
    "-ftrivial-auto-var-init=zero",
    "-DTARGET_PC=1",
    "-DAVOID_UB=1",
    "-include", pc_compat,
    "-include", common_h,
    f"-I{os.path.join(xg2_root, 'include')}",
    f"-fpass-plugin={plugin_dylib}",
]

tasks = []
obj_paths = []
manifest_hasher = hashlib.sha256()

compile_stamp_path = os.path.join(obj_dir, ".compile_stamp")
want_compile_stamp = (
    "\n".join(base_cmd)
    + f"\nheaders_sha256={headers_sha}"
    + f"\nsdk_real={os.path.realpath(sdk_path)}|sdk_mtime={os.path.getmtime(sdk_path)}"
    + f"\nllvm_real={llvm_real}|ino={llvm_stat.st_ino}|sz={llvm_stat.st_size}|mt={llvm_stat.st_mtime_ns}|ver={llvm_ver}"
    + f"\nplugin_real={plugin_real}|sha256={plugin_sha}"
    + f"\nlibtool_real={libtool_real}|ino={libtool_stat.st_ino}|sz={libtool_stat.st_size}|mt={libtool_stat.st_mtime_ns}\n"
)
prev_compile_stamp = None
if os.path.exists(compile_stamp_path):
    with open(compile_stamp_path, "r", encoding="utf-8") as sf:
        prev_compile_stamp = sf.read()
force_all_objs = (prev_compile_stamp != want_compile_stamp)
if force_all_objs:
    # Remove old stamp, archive, and cached objects BEFORE compiling so an interrupted toolchain switch
    # can never leave mixed objects behind if the user reverts to the previous toolchain.
    if os.path.exists(compile_stamp_path):
        os.remove(compile_stamp_path)
    if os.path.exists(out_lib):
        os.remove(out_lib)
    if os.path.exists(out_lib + ".sha256"):
        os.remove(out_lib + ".sha256")
    for fn in os.listdir(obj_dir):
        if fn.endswith((".o", ".sha256")) or fn == "objects.filelist":
            os.remove(os.path.join(obj_dir, fn))

# Per-file symbol renames for iOS Duo NativeBridge wrappers (keeps engine/xg2-decomp/ 100% untouched
# while preserving the `func_` prefix expected by xg2ptr32's IsN64FuncName check).
per_file_extra_flags = {
    "src/overlay_0/800A85BC.c": ["-Dfunc_800A85BC=func_800A85BC_orig"],
    "port/drafts/800F3938.c": ["-Dfunc_800F3938=func_800F3938_orig"],
    "port/drafts/800F3F74.c": ["-Dfunc_800F3F74=func_800F3F74_orig"],
}

for rel in rel_matches:
    src = os.path.join(xg2_root, rel)
    safe_name = rel.replace("/", "__") + ".o"
    dst = os.path.join(obj_dir, safe_name)
    sidecar = dst + ".sha256"
    src_sha = file_sha256(src)
    extra_flags = per_file_extra_flags.get(rel, [])
    if extra_flags:
        want_key = f"{src_sha}:{headers_sha}:{' '.join(extra_flags)}\n"
    else:
        want_key = f"{src_sha}:{headers_sha}\n"
    manifest_hasher.update(rel.encode("utf-8") + b":" + want_key.encode("ascii"))
    obj_paths.append(dst)
    prev_key = None
    if (not force_all_objs) and os.path.exists(dst) and os.path.exists(sidecar):
        with open(sidecar, "r", encoding="utf-8") as kf:
            prev_key = kf.read()
    if force_all_objs or (prev_key != want_key):
        tasks.append((src, dst, sidecar, want_key, extra_flags))

print(f"      Parsed {len(obj_paths)} game sources ({len(tasks)} need compile)...")

def compile_one(item):
    src, dst, sidecar, want_key, extra_flags = item
    if os.path.exists(sidecar):
        os.remove(sidecar)
    cmd = base_cmd + extra_flags + ["-c", src, "-o", dst]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Compile failed for {src}:\n{res.stderr}")
    with open(sidecar, "w", encoding="utf-8") as kf:
        kf.write(want_key)

if tasks:
    workers = min(16, max(4, (os.cpu_count() or 8)))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [pool.submit(compile_one, t) for t in tasks]
        for idx, fut in enumerate(concurrent.futures.as_completed(futures), 1):
            fut.result()
            if idx % 200 == 0 or idx == len(tasks):
                print(f"      Compiled {idx}/{len(tasks)} game objects...")

if force_all_objs or not os.path.exists(compile_stamp_path):
    with open(compile_stamp_path, "w", encoding="utf-8") as sf:
        sf.write(want_compile_stamp)

filelist_path = os.path.join(obj_dir, "objects.filelist")
want_filelist = "".join(o + "\n" for o in obj_paths)
prev_filelist = None
if os.path.exists(filelist_path):
    with open(filelist_path, "r", encoding="utf-8") as fl:
        prev_filelist = fl.read()

lib_sidecar = out_lib + ".sha256"
want_lib_sha = f"{want_compile_stamp}\nmanifest={manifest_hasher.hexdigest()}\n"
prev_lib_sha = None
if os.path.exists(lib_sidecar):
    with open(lib_sidecar, "r", encoding="utf-8") as lf:
        prev_lib_sha = lf.read()

need_archive = (not os.path.exists(out_lib)) or bool(tasks) or (prev_filelist != want_filelist) or (prev_lib_sha != want_lib_sha)

if need_archive:
    with open(filelist_path, "w", encoding="utf-8") as fl:
        fl.write(want_filelist)
    if os.path.exists(out_lib):
        os.remove(out_lib)
    if os.path.exists(lib_sidecar):
        os.remove(lib_sidecar)
    subprocess.run([libtool_bin, "-static", "-no_warning_for_no_symbols", "-o", out_lib, "-filelist", filelist_path], check=True)
    with open(lib_sidecar, "w", encoding="utf-8") as lf:
        lf.write(want_lib_sha)
print(f"      Archive ready: {out_lib}")
PYEOF

# ---------------------------------------------------------------------------
# Step 2: Compile Core Engine Runtime + Native iOS Metal Fast3D & Host
# ---------------------------------------------------------------------------
echo "[2/5] Compiling core XG2 runtime + NativeBridge -> $(basename "$CORE_LIB")..."

COMMON_PORT_FLAGS=(
    -target "$TARGET_TRIPLE"
    -isysroot "$SDK_PATH"
    -O2
    -fms-extensions
    -fwrapv
    -fno-strict-aliasing
    -ffp-contract=off
    -Wno-microsoft
    -Wno-ignored-attributes
    "-fpass-plugin=$PLUGIN_DYLIB"
    "-I$APP_DIR/NativeBridge/include"
    "-I$PORT_DIR/src"
    "-I$XG2_ROOT/include"
    "-I$REPO_ROOT/include"
)

OBJCXX_FLAGS=(
    -target "$TARGET_TRIPLE"
    -isysroot "$SDK_PATH"
    -std=gnu++20
    -fobjc-arc
    -O2
    "-I$APP_DIR/NativeBridge"
    "-I$APP_DIR/NativeBridge/include"
    "-I$PORT_DIR/src"
    "-I$XG2_ROOT/include"
    "-I$REPO_ROOT/include"
)

RUNTIME_OBJS=()

# Record resolved realpath + inode/mtime/size + compiler version + plugin SHA-256 stamp so replacing any tool (even via symlink or older timestamp) invalidates cached objects
TOOLCHAIN_STAMP="$RUNTIME_OBJ_DIR/.toolchain_stamp"
TOOL_STATS="$(python3 - "$LLVM_CC" "$LLVM_CXX" "$APPLE_CC" "$APPLE_CXX" "$PLUGIN_DYLIB" << 'STAMP_PY'
import hashlib, os, subprocess, sys
parts = []
for p in sys.argv[1:5]:
    rp = os.path.realpath(p)
    st = os.stat(rp)
    ver = subprocess.check_output([rp, "--version"], text=True).splitlines()[0].strip()
    parts.append(f"{rp}:{st.st_ino}:{st.st_size}:{st.st_mtime_ns}:{ver}")
plug = os.path.realpath(sys.argv[5])
with open(plug, "rb") as f:
    psha = hashlib.sha256(f.read()).hexdigest()
parts.append(f"{plug}:{psha}")
print(";".join(parts))
STAMP_PY
)"
WANT_STAMP="$TARGET_TRIPLE|$SDK_PATH|$SDK_VERSION|$TOOL_STATS|${COMMON_PORT_FLAGS[*]}|${OBJCXX_FLAGS[*]}"
TOOLCHAIN_CHANGED=0
if [ ! -f "$TOOLCHAIN_STAMP" ] || [ "$(cat "$TOOLCHAIN_STAMP" 2>/dev/null || true)" != "$WANT_STAMP" ]; then
    TOOLCHAIN_CHANGED=1
    rm -f "$TOOLCHAIN_STAMP" "$CORE_LIB" "$RUNTIME_OBJ_DIR"/*.o "$RUNTIME_OBJ_DIR"/*.d "$RUNTIME_OBJ_DIR"/*.sha256
fi

compute_dep_sha256() {
    local src="$1"
    local dep="$2"
    local extra_flags="${3:-}"
    python3 - "$src" "$dep" "$WANT_STAMP" "$extra_flags" "$REPO_ROOT" << 'DEP_SHA_PY'
import hashlib, os, sys
src_path, dep_path, want_stamp, extra_flags, repo_root = sys.argv[1:6]
repo_real = os.path.realpath(repo_root)

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fp:
        while True:
            chunk = fp.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()

if not os.path.exists(src_path):
    print("MISSING")
    sys.exit(0)

h = hashlib.sha256()
h.update(want_stamp.encode("utf-8") + b"\n")
h.update(extra_flags.encode("utf-8") + b"\n")
h.update(os.path.realpath(src_path).encode("utf-8") + b":" + sha256_file(src_path).encode("ascii") + b"\n")

if dep_path and os.path.exists(dep_path):
    with open(dep_path, "r", encoding="utf-8") as f:
        raw = f.read().replace("\\\n", " ")
    parts = raw.split(":", 1)
    if len(parts) < 2:
        print("INVALID_DEP")
        sys.exit(0)
    tokens = []
    cur = []
    esc = False
    for ch in parts[1]:
        if esc:
            cur.append(ch)
            esc = False
        elif ch == "\\":
            esc = True
        elif ch.isspace():
            if cur:
                tokens.append("".join(cur))
                cur = []
        else:
            cur.append(ch)
    if cur:
        tokens.append("".join(cur))
    for dep in sorted(set(tokens)):
        if not os.path.exists(dep):
            print("MISSING_DEP")
            sys.exit(0)
        rp = os.path.realpath(dep)
        # Skip hashing static Apple SDK system headers outside REPO_ROOT for speed; SDK path/version is in WANT_STAMP
        if rp == repo_real or rp.startswith(repo_real + os.sep):
            h.update(rp.encode("utf-8") + b":" + sha256_file(rp).encode("ascii") + b"\n")
        else:
            st = os.stat(rp)
            h.update(f"{rp}:{st.st_size}:{st.st_mtime_ns}\n".encode("utf-8"))
elif dep_path:
    print("NO_DEP")
    sys.exit(0)

print(h.hexdigest())
DEP_SHA_PY
}

obj_needs_rebuild() {
    local obj="$1"
    local src="$2"
    local extra_flags="${3:-}"
    local dep="${obj}.d"
    local sidecar="${obj}.sha256"
    if [ ! -f "$obj" ] || [ ! -f "$dep" ] || [ ! -f "$sidecar" ] || [ "$TOOLCHAIN_CHANGED" -eq 1 ]; then
        return 0
    fi
    local cur_key
    cur_key="$(compute_dep_sha256 "$src" "$dep" "$extra_flags")"
    if [[ "$cur_key" == MISSING* ]] || [[ "$cur_key" == INVALID* ]] || [[ "$cur_key" == NO_DEP* ]]; then
        return 0
    fi
    local prev_key
    prev_key="$(cat "$sidecar" 2>/dev/null || true)"
    [ "$cur_key" != "$prev_key" ]
}

record_obj_sha256() {
    local obj="$1"
    local src="$2"
    local extra_flags="${3:-}"
    local dep="${obj}.d"
    compute_dep_sha256 "$src" "$dep" "$extra_flags" > "${obj}.sha256"
}

compile_port_cxx() {
    local idx="$1"
    local rel="$2"
    shift 2
    local extra_flags=("$@")
    local extra_joined="${extra_flags[*]:-}"
    local src="$PORT_DIR/$rel"
    if [[ "$rel" == /* ]]; then src="$rel"; fi
    local base
    base="$(basename "$rel")"
    local obj="$RUNTIME_OBJ_DIR/${idx}_${base}.o"
    if obj_needs_rebuild "$obj" "$src" "$extra_joined"; then
        rm -f "${obj}.sha256"
        "$LLVM_CXX" -std=gnu++20 "${COMMON_PORT_FLAGS[@]}" ${extra_flags[@]+"${extra_flags[@]}"} -MMD -MF "${obj}.d" -c "$src" -o "$obj"
        record_obj_sha256 "$obj" "$src" "$extra_joined"
    fi
    RUNTIME_OBJS+=("$obj")
}

compile_port_c() {
    local idx="$1"
    local rel="$2"
    local src="$PORT_DIR/$rel"
    if [[ "$rel" == /* ]]; then src="$rel"; fi
    local base
    base="$(basename "$rel")"
    local obj="$RUNTIME_OBJ_DIR/${idx}_${base}.o"
    if obj_needs_rebuild "$obj" "$src" ""; then
        rm -f "${obj}.sha256"
        "$LLVM_CC" -std=gnu17 "${COMMON_PORT_FLAGS[@]}" -MMD -MF "${obj}.d" -c "$src" -o "$obj"
        record_obj_sha256 "$obj" "$src" ""
    fi
    RUNTIME_OBJS+=("$obj")
}

compile_port_asm() {
    local idx="$1"
    local rel="$2"
    local src="$PORT_DIR/$rel"
    if [[ "$rel" == /* ]]; then src="$rel"; fi
    local base
    base="$(basename "$rel")"
    local obj="$RUNTIME_OBJ_DIR/${idx}_${base}.o"
    local sidecar="${obj}.sha256"
    local cur_key
    cur_key="$(compute_dep_sha256 "$src" "" "asm")"
    if [ ! -f "$obj" ] || [ ! -f "$sidecar" ] || [ "$TOOLCHAIN_CHANGED" -eq 1 ] || [ "$(cat "$sidecar" 2>/dev/null || true)" != "$cur_key" ]; then
        rm -f "$sidecar"
        "$LLVM_CC" -target "$TARGET_TRIPLE" -isysroot "$SDK_PATH" -c "$src" -o "$obj"
        printf "%s\n" "$cur_key" > "$sidecar"
    fi
    RUNTIME_OBJS+=("$obj")
}

# CRITICAL: lowmem.cpp MUST be index 00 (first in link order!)
compile_port_cxx "00" "src/lowmem.cpp"
compile_port_cxx "01" "src/romdata.cpp"
# Wrap func_8007CE48 (osSendMesg) so IOSXG2EngineHost captures exact physics steps synchronously on the physics thread
compile_port_cxx "02" "src/ultra.cpp" "-Dfunc_8007CE48=xg2_ultra_osSendMesg_real"
compile_port_cxx "03" "src/assets.cpp"
compile_port_cxx "04" "src/gfxconv.cpp"
compile_port_c   "05" "src/gamecode.c"
# Compile flarez.cpp untouched while providing a full 448x336-capable xg2_flare_zbuf in IOSXG2EngineHost
compile_port_cxx "06" "src/flarez.cpp" "-Dxg2_flare_zbuf=xg2_flare_zbuf_legacy320"
compile_port_cxx "07" "src/testmode.cpp"
compile_port_cxx "08" "src/posix.cpp"
compile_port_cxx "09" "$REPO_ROOT/engine/apple_port/apple_bridge.cpp"
compile_port_c   "10" "src/audio_alsyn.c"
compile_port_c   "11" "src/audio_alfilters.c"
compile_port_c   "12" "src/audio_alseq.c"
compile_port_c   "13" "src/audio_rsp.c"
compile_port_c   "14" "src/audio_glue.c"
compile_port_c   "15" "gen/data_recipe.c"
compile_port_c   "16" "gen/stubs_lib.c"
compile_port_asm "17" "gen/data64.S"
compile_port_asm "18" "src/stack64.S"

# Native iOS Metal + EDR Fast3D Renderer & Engine/Audio Host (Objective-C++ ARC)
if obj_needs_rebuild "$RUNTIME_OBJ_DIR/19_IOSMetalFast3D.o" "$APP_DIR/NativeBridge/IOSMetalFast3D.mm" "objcxx"; then
    rm -f "$RUNTIME_OBJ_DIR/19_IOSMetalFast3D.o.sha256"
    "$APPLE_CXX" "${OBJCXX_FLAGS[@]}" -MMD -MF "$RUNTIME_OBJ_DIR/19_IOSMetalFast3D.o.d" \
        -c "$APP_DIR/NativeBridge/IOSMetalFast3D.mm" -o "$RUNTIME_OBJ_DIR/19_IOSMetalFast3D.o"
    record_obj_sha256 "$RUNTIME_OBJ_DIR/19_IOSMetalFast3D.o" "$APP_DIR/NativeBridge/IOSMetalFast3D.mm" "objcxx"
fi
if obj_needs_rebuild "$RUNTIME_OBJ_DIR/20_IOSXG2EngineHost.o" "$APP_DIR/NativeBridge/IOSXG2EngineHost.mm" "objcxx"; then
    rm -f "$RUNTIME_OBJ_DIR/20_IOSXG2EngineHost.o.sha256"
    "$APPLE_CXX" "${OBJCXX_FLAGS[@]}" -MMD -MF "$RUNTIME_OBJ_DIR/20_IOSXG2EngineHost.o.d" \
        -c "$APP_DIR/NativeBridge/IOSXG2EngineHost.mm" -o "$RUNTIME_OBJ_DIR/20_IOSXG2EngineHost.o"
    record_obj_sha256 "$RUNTIME_OBJ_DIR/20_IOSXG2EngineHost.o" "$APP_DIR/NativeBridge/IOSXG2EngineHost.mm" "objcxx"
fi
RUNTIME_OBJS+=("$RUNTIME_OBJ_DIR/19_IOSMetalFast3D.o" "$RUNTIME_OBJ_DIR/20_IOSXG2EngineHost.o")

rm -f "$CORE_LIB"
"$APPLE_LIBTOOL" -static -no_warning_for_no_symbols -o "$CORE_LIB" "${RUNTIME_OBJS[@]}"
if [ "$TOOLCHAIN_CHANGED" -eq 1 ] || [ ! -f "$TOOLCHAIN_STAMP" ]; then
    printf "%s" "$WANT_STAMP" > "$TOOLCHAIN_STAMP"
fi

# ---------------------------------------------------------------------------
# Step 3: Compile Shared Swift Packages (WristStickKit, DuoDeckKit, XG2AppleKit)
# ---------------------------------------------------------------------------
echo "[3/5] Compiling WristStickKit, DuoDeckKit, and XG2AppleKit..."

cat > "$CMOD_DIR/module.modulemap" << EOF
module XG2AppleBridgeC {
    header "$REPO_ROOT/packages/XG2AppleKit/Sources/XG2AppleBridgeC/include/XG2AppleBridgeC.h"
    export *
}
EOF

"$APPLE_CC" -target "$TARGET_TRIPLE" -isysroot "$SDK_PATH" -O2 \
    "-I$REPO_ROOT/include" \
    "-I$REPO_ROOT/packages/XG2AppleKit/Sources/XG2AppleBridgeC/include" \
    -c "$REPO_ROOT/packages/XG2AppleKit/Sources/XG2AppleBridgeC/xg2_apple_bridge_anchor.c" \
    -o "$SWIFT_OBJ_DIR/xg2_apple_bridge_anchor.o"

"$APPLE_SWIFTC" -target "$TARGET_TRIPLE" -sdk "$SDK_PATH" -O -whole-module-optimization \
    -parse-as-library \
    -module-name WristStickKit \
    -emit-module -emit-module-path "$SWIFT_MOD_DIR/WristStickKit.swiftmodule" \
    -c "$REPO_ROOT"/packages/WristStickKit/Sources/WristStickKit/*.swift \
    -o "$SWIFT_OBJ_DIR/WristStickKit.o"

"$APPLE_SWIFTC" -target "$TARGET_TRIPLE" -sdk "$SDK_PATH" -O -whole-module-optimization \
    -parse-as-library \
    -module-name DuoDeckKit \
    -emit-module -emit-module-path "$SWIFT_MOD_DIR/DuoDeckKit.swiftmodule" \
    -c "$REPO_ROOT"/packages/DuoDeckKit/Sources/DuoDeckKit/*.swift \
    -o "$SWIFT_OBJ_DIR/DuoDeckKit.o"

"$APPLE_SWIFTC" -target "$TARGET_TRIPLE" -sdk "$SDK_PATH" -O -whole-module-optimization \
    -parse-as-library \
    -module-name XG2AppleKit \
    -I "$SWIFT_MOD_DIR" \
    -I "$CMOD_DIR" \
    -I "$REPO_ROOT/include" \
    -emit-module -emit-module-path "$SWIFT_MOD_DIR/XG2AppleKit.swiftmodule" \
    -c "$REPO_ROOT"/packages/XG2AppleKit/Sources/XG2AppleKit/*.swift \
    -o "$SWIFT_OBJ_DIR/XG2AppleKit.o"

# ---------------------------------------------------------------------------
# Step 4: Compile MachVeilDuo SwiftUI App Sources
# ---------------------------------------------------------------------------
echo "[4/5] Compiling MachVeilDuo SwiftUI sources..."

"$APPLE_SWIFTC" -target "$TARGET_TRIPLE" -sdk "$SDK_PATH" -O -whole-module-optimization \
    -parse-as-library \
    -module-name MachVeilDuo \
    -I "$SWIFT_MOD_DIR" \
    -I "$CMOD_DIR" \
    -I "$REPO_ROOT/include" \
    -import-objc-header "$APP_DIR/NativeBridge/IOSXG2EngineHost.h" \
    -c "$APP_DIR"/Sources/*.swift \
    -o "$SWIFT_OBJ_DIR/MachVeilDuo.o"

# ---------------------------------------------------------------------------
# Step 5: Link & Bundle MachVeilDuo.app (lowmem.o FIRST + force_load + alias_list)
# ---------------------------------------------------------------------------
echo "[5/5] Linking and bundling $(basename "$APP_OUT")..."

rm -rf "$APP_OUT"
mkdir -p "$APP_OUT"
cp -f "$APP_DIR/Info.plist" "$APP_OUT/Info.plist"
printf "APPL????" > "$APP_OUT/PkgInfo"

"$APPLE_SWIFTC" -target "$TARGET_TRIPLE" -sdk "$SDK_PATH" \
    -o "$APP_OUT/MachVeilDuo" \
    "$RUNTIME_OBJ_DIR/00_lowmem.cpp.o" \
    -Xlinker -force_load -Xlinker "$GAME_LIB" \
    -Xlinker -alias_list -Xlinker "$PORT_DIR/gen/data_alias.macho" \
    "$CORE_LIB" \
    "$SWIFT_OBJ_DIR/xg2_apple_bridge_anchor.o" \
    "$SWIFT_OBJ_DIR/WristStickKit.o" \
    "$SWIFT_OBJ_DIR/DuoDeckKit.o" \
    "$SWIFT_OBJ_DIR/XG2AppleKit.o" \
    "$SWIFT_OBJ_DIR/MachVeilDuo.o" \
    -lc++ -lz \
    -framework UIKit \
    -framework SwiftUI \
    -framework Foundation \
    -framework Metal \
    -framework QuartzCore \
    -framework CoreGraphics \
    -framework AudioToolbox \
    -framework AVFoundation \
    -framework CoreHaptics \
    -framework CoreMotion \
    -framework Network \
    -framework UniformTypeIdentifiers

SIGN_ID="${CODESIGN_IDENTITY:--}"
SIGN_ARGS=(--force --sign "$SIGN_ID")
TEMP_ENTITLEMENTS=""
TEMP_CMS_PLIST=""
cleanup_codesign_tmp() {
    if [ -n "$TEMP_ENTITLEMENTS" ] && [ -f "$TEMP_ENTITLEMENTS" ]; then
        rm -f "$TEMP_ENTITLEMENTS"
    fi
    if [ -n "$TEMP_CMS_PLIST" ] && [ -f "$TEMP_CMS_PLIST" ]; then
        rm -f "$TEMP_CMS_PLIST"
    fi
}
trap cleanup_codesign_tmp EXIT

if [ "$IOS_TARGET" = "device" ]; then
    if [ "${IOS_DEVICE_INSTALLABLE:-0}" = "1" ]; then
        if [ "$SIGN_ID" = "-" ] || [ -z "${CODESIGN_PROVISIONING_PROFILE:-}" ]; then
            echo "ERROR: IOS_DEVICE_INSTALLABLE=1 requires both CODESIGN_IDENTITY and CODESIGN_PROVISIONING_PROFILE." >&2
            exit 1
        fi
    fi
    if [ "$SIGN_ID" != "-" ] && [ -z "${CODESIGN_PROVISIONING_PROFILE:-}" ]; then
        echo "ERROR: CODESIGN_IDENTITY set for IOS_TARGET=device without CODESIGN_PROVISIONING_PROFILE." >&2
        exit 1
    fi
    if [ "$SIGN_ID" = "-" ] && [ -n "${CODESIGN_PROVISIONING_PROFILE:-}" ]; then
        echo "ERROR: CODESIGN_PROVISIONING_PROFILE set for IOS_TARGET=device without CODESIGN_IDENTITY." >&2
        exit 1
    fi
    if [ -n "${CODESIGN_PROVISIONING_PROFILE:-}" ]; then
        if [ ! -f "$CODESIGN_PROVISIONING_PROFILE" ]; then
            echo "ERROR: CODESIGN_PROVISIONING_PROFILE not found: $CODESIGN_PROVISIONING_PROFILE" >&2
            exit 1
        fi
        cp "$CODESIGN_PROVISIONING_PROFILE" "$APP_OUT/embedded.mobileprovision"
        TEMP_CMS_PLIST="$BUILD_ROOT/iosdevice/decoded_profile.plist"
        security cms -D -i "$CODESIGN_PROVISIONING_PROFILE" > "$TEMP_CMS_PLIST"
        if [ -z "${CODESIGN_ENTITLEMENTS:-}" ]; then
            TEMP_ENTITLEMENTS="$BUILD_ROOT/iosdevice/extracted_profile_entitlements.plist"
        fi
        python3 - "$APP_OUT/Info.plist" "$TEMP_CMS_PLIST" "${CODESIGN_ENTITLEMENTS:-}" "${TEMP_ENTITLEMENTS:-}" <<'PY'
import plistlib
import sys

info_path, cms_path, caller_ent_path, out_ent_path = sys.argv[1:5]
with open(info_path, "rb") as f:
    bundle_id = plistlib.load(f).get("CFBundleIdentifier", "")
if not bundle_id:
    sys.exit("ERROR: Missing CFBundleIdentifier in Info.plist.")

with open(cms_path, "rb") as f:
    profile = plistlib.load(f)
prof_ent = dict(profile.get("Entitlements", {}))
raw_app_id = str(prof_ent.get("application-identifier", ""))
if "." not in raw_app_id:
    sys.exit(f"ERROR: Provisioning profile missing valid application-identifier ('{raw_app_id}').")

prefix, pattern = raw_app_id.split(".", 1)
if not prefix or "*" in prefix:
    sys.exit(f"ERROR: Invalid team/app prefix in provisioning profile application-identifier ('{raw_app_id}').")

def pattern_covers_bundle(pat: str, bid: str) -> bool:
    if pat == bid or pat == "*":
        return True
    if pat.endswith(".*") and "*" not in pat[:-2]:
        stem = pat[:-1]  # keeps trailing dot, e.g. "com.machveil."
        return bid.startswith(stem) and len(bid) > len(stem)
    return False

if not pattern_covers_bundle(pattern, bundle_id):
    sys.exit(
        f"ERROR: Provisioning profile application-identifier '{raw_app_id}' does not cover bundle ID '{bundle_id}'."
    )

expanded_full_app_id = f"{prefix}.{bundle_id}"

def contains_wildcard(obj) -> bool:
    if isinstance(obj, str):
        return "*" in obj
    if isinstance(obj, dict):
        return any(contains_wildcard(k) or contains_wildcard(v) for k, v in obj.items())
    if isinstance(obj, (list, tuple)):
        return any(contains_wildcard(v) for v in obj)
    return False

if caller_ent_path:
    with open(caller_ent_path, "rb") as f:
        caller_ent = plistlib.load(f)
    if contains_wildcard(caller_ent):
        sys.exit("ERROR: CODESIGN_ENTITLEMENTS contains unresolved '*' wildcard value(s); Apple TN2415 requires concrete values.")
    caller_app_id = str(caller_ent.get("application-identifier", ""))
    if caller_app_id != expanded_full_app_id:
        sys.exit(
            f"ERROR: CODESIGN_ENTITLEMENTS application-identifier '{caller_app_id}' must equal '{expanded_full_app_id}'."
        )
    prof_team = prof_ent.get("com.apple.developer.team-identifier")
    if "com.apple.developer.team-identifier" in caller_ent and prof_team is not None:
        if caller_ent["com.apple.developer.team-identifier"] != prof_team:
            sys.exit("ERROR: CODESIGN_ENTITLEMENTS com.apple.developer.team-identifier does not match provisioning profile.")
    if "get-task-allow" in caller_ent and "get-task-allow" in prof_ent:
        if bool(caller_ent["get-task-allow"]) != bool(prof_ent["get-task-allow"]):
            sys.exit("ERROR: CODESIGN_ENTITLEMENTS get-task-allow does not match provisioning profile.")
else:
    # Apple TN2415: synthesize ONLY the minimal concrete base entitlements subset required by MachVeilDuo
    # (never copy arbitrary capability wildcards such as ubiquity-kvstore-identifier or iCloud containers from the profile).
    minimal_ent = {
        "application-identifier": expanded_full_app_id,
    }
    prof_team = prof_ent.get("com.apple.developer.team-identifier")
    if isinstance(prof_team, str) and prof_team and "*" not in prof_team:
        minimal_ent["com.apple.developer.team-identifier"] = prof_team
    if isinstance(prof_ent.get("get-task-allow"), bool):
        minimal_ent["get-task-allow"] = prof_ent["get-task-allow"]
    kag = prof_ent.get("keychain-access-groups")
    if isinstance(kag, list):
        covers_app_kag = False
        for item in kag:
            s = str(item)
            if s == expanded_full_app_id:
                covers_app_kag = True
                break
            if "." in s:
                kp, kpat = s.split(".", 1)
                if kp == prefix and pattern_covers_bundle(kpat, bundle_id):
                    covers_app_kag = True
                    break
        if covers_app_kag:
            minimal_ent["keychain-access-groups"] = [expanded_full_app_id]
    if contains_wildcard(minimal_ent):
        sys.exit("ERROR: Provisioning profile contains unresolved wildcard base entitlements; supply concrete CODESIGN_ENTITLEMENTS.")
    with open(out_ent_path, "wb") as f:
        plistlib.dump(minimal_ent, f)
PY
        rm -f "$TEMP_CMS_PLIST"
        if [ -z "${CODESIGN_ENTITLEMENTS:-}" ]; then
            SIGN_ARGS+=(--entitlements "$TEMP_ENTITLEMENTS")
        fi
    else
        rm -f "$APP_OUT/embedded.mobileprovision"
    fi
    if [ -n "${CODESIGN_ENTITLEMENTS:-}" ]; then
        if [ ! -f "$CODESIGN_ENTITLEMENTS" ]; then
            echo "ERROR: CODESIGN_ENTITLEMENTS not found: $CODESIGN_ENTITLEMENTS" >&2
            exit 1
        fi
        python3 - "$APP_OUT/Info.plist" "$CODESIGN_ENTITLEMENTS" <<'PY'
import plistlib
import sys

def contains_wildcard(obj) -> bool:
    if isinstance(obj, str):
        return "*" in obj
    if isinstance(obj, dict):
        return any(contains_wildcard(k) or contains_wildcard(v) for k, v in obj.items())
    if isinstance(obj, (list, tuple)):
        return any(contains_wildcard(v) for v in obj)
    return False

info_path, ent_path = sys.argv[1:3]
with open(info_path, "rb") as f:
    bundle_id = plistlib.load(f).get("CFBundleIdentifier", "")
with open(ent_path, "rb") as f:
    ent = plistlib.load(f)
if contains_wildcard(ent):
    sys.exit("ERROR: CODESIGN_ENTITLEMENTS must not contain unresolved '*' wildcards.")
if "application-identifier" in ent:
    aid = str(ent["application-identifier"])
    if "*" in aid or not aid.endswith("." + bundle_id):
        sys.exit(
            f"ERROR: CODESIGN_ENTITLEMENTS application-identifier '{aid}' must contain no wildcard and end with '.{bundle_id}'."
        )
PY
        SIGN_ARGS+=(--entitlements "$CODESIGN_ENTITLEMENTS")
    fi
    if [ "$SIGN_ID" = "-" ]; then
        SIGN_ARGS+=(--timestamp=none)
        echo "      [codesign] Signing arm64 iPhoneOS bundle ad-hoc for cross-compile/re-sign verification (pass CODESIGN_IDENTITY + CODESIGN_PROVISIONING_PROFILE for direct physical-device install)..."
    else
        echo "      [codesign] Signing provisioned arm64 iPhoneOS bundle with identity '$SIGN_ID'..."
    fi
else
    rm -f "$APP_OUT/embedded.mobileprovision"
    SIGN_ARGS+=(--timestamp=none)
fi

codesign "${SIGN_ARGS[@]}" "$APP_OUT"
codesign --verify --deep --strict "$APP_OUT"

echo "=== Build Succeeded: $APP_OUT ==="
otool -L "$APP_OUT/MachVeilDuo"
