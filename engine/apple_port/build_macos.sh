#!/bin/bash
# Configure and build the native Apple Silicon (arm64 + Metal) macOS port of MachVeil
# into $XG2_BUILD_DIR (default port/build-macos), plus a Retina macOS app bundle MachVeil.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ -n "${MACHVEIL_ENGINE_DIR:-}" ]; then
    ROOT="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$MACHVEIL_ENGINE_DIR")"
    PORT="$ROOT/port"
elif [ -f "$SCRIPT_DIR/gen_sources.py" ]; then
    PORT="$SCRIPT_DIR"
    ROOT="$(dirname "$PORT")"
else
    REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
    ROOT="$REPO_ROOT/engine/xg2-decomp"
    PORT="$ROOT/port"
fi
if [ ! -f "$PORT/gen_sources.py" ]; then
    echo "build_macos.sh: missing bootstrapped engine at $ROOT (run ./scripts/bootstrap_engine.sh first)" >&2
    exit 1
fi
BUILD_RAW="${XG2_BUILD_DIR:-$PORT/build-macos}"
BUILD="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$BUILD_RAW")"
SDKROOT="${SDKROOT:-$(xcrun --show-sdk-path)}"

# Find Homebrew LLVM 19+ (required for -fms-extensions __ptr32 + xg2ptr32 LLVM pass plugin)
CC="${CC:-}"
if [ -z "$CC" ]; then
    for cand in /opt/homebrew/opt/llvm/bin/clang /opt/homebrew/opt/llvm@22/bin/clang /opt/homebrew/opt/llvm@21/bin/clang /opt/homebrew/opt/llvm@20/bin/clang /opt/homebrew/opt/llvm@19/bin/clang; do
        if [ -x "$cand" ]; then
            CC="$cand"
            CXX="${cand}++"
            break
        fi
    done
fi
if [ -z "$CC" ]; then
    echo "build_macos.sh: Homebrew LLVM 19+ is required (brew install llvm)" >&2
    exit 1
fi
CXX="${CXX:-${CC}++}"

cd "$ROOT"
python3 "$PORT/gen_sources.py"
python3 "$PORT/gen_stubs.py"
python3 "$PORT/gen_data.py"
if [ -d "$PORT/libultraship/.git" ] && [ -f "$PORT/patches/libultraship.patch" ] && git -C "$PORT/libultraship" apply --check "$PORT/patches/libultraship.patch" > /dev/null 2>&1; then
    git -C "$PORT/libultraship" apply "$PORT/patches/libultraship.patch"
fi

for subcache in "$BUILD/_deps/"*-subbuild/CMakeCache.txt; do
    if [ -f "$subcache" ] && ! grep -Fq "CMAKE_HOME_DIRECTORY:INTERNAL=$BUILD/_deps/" "$subcache" 2>/dev/null; then
        rm -rf "$BUILD/_deps/"*-subbuild "$BUILD/_deps/"*-build
        break
    fi
done
if [ -f "$BUILD/CMakeCache.txt" ] && { ! grep -Fq "CMAKE_HOME_DIRECTORY:INTERNAL=$PORT" "$BUILD/CMakeCache.txt" 2>/dev/null || ! grep -q "^CMAKE_OSX_DEPLOYMENT_TARGET:STRING=14.0$" "$BUILD/CMakeCache.txt" 2>/dev/null; }; then
    rm -rf "$BUILD/CMakeCache.txt" "$BUILD/CMakeFiles" "$BUILD/build.ninja" "$BUILD/.ninja_deps" "$BUILD/.ninja_log" "$BUILD/cmake_install.cmake" "$BUILD/libultraship/CMakeFiles" "$BUILD/libultraship/cmake_install.cmake" "$BUILD/_deps/"*-subbuild "$BUILD/_deps/"*-build
fi

if [ ! -f "$BUILD/CMakeCache.txt" ] || ! grep -q "^CMAKE_OSX_DEPLOYMENT_TARGET:STRING=14.0$" "$BUILD/CMakeCache.txt" 2>/dev/null; then
    EXTRA=()
    for dep in imgui metalcpp monocypher prism threadpool; do
        src="$PORT/build-macos/_deps/$dep-src"
        if [ "$BUILD" != "$PORT/build-macos" ] && [ -d "$src" ]; then
            dep_upper="$(printf '%s' "$dep" | tr '[:lower:]' '[:upper:]')"
            EXTRA+=("-DFETCHCONTENT_SOURCE_DIR_${dep_upper}=$src")
        fi
    done
    cmake -S "$PORT" -B "$BUILD" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
        -DCMAKE_OSX_SYSROOT="$SDKROOT" \
        -DCMAKE_PREFIX_PATH="/opt/homebrew" \
        -DCMAKE_C_COMPILER="$CC" \
        -DCMAKE_CXX_COMPILER="$CXX" \
        -DCMAKE_OBJC_COMPILER="$CC" \
        -DCMAKE_OBJCXX_COMPILER="$CXX" \
        ${EXTRA[@]+"${EXTRA[@]}"}
fi

cmake --build "$BUILD" --target xg2game
cmake --build "$BUILD"

# Assemble Retina macOS App Bundle (MachVeil.app) beside the CLI binary
APP="$BUILD/MachVeil.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -f "$BUILD/xg2" "$APP/Contents/MacOS/xg2"
rm -rf "$APP/Contents/MacOS/assets" "$APP/Contents/Resources/assets"
cp -R "$BUILD/assets" "$APP/Contents/MacOS/assets"
cp -R "$BUILD/assets" "$APP/Contents/Resources/assets"
if [ -f "$PORT/appimage/xg2.png" ]; then
    cp -f "$PORT/appimage/xg2.png" "$APP/Contents/Resources/xg2.png"
fi

cat > "$APP/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>MachVeil</string>
    <key>CFBundleExecutable</key>
    <string>xg2</string>
    <key>CFBundleIdentifier</key>
    <string>com.machveil.macos</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MachVeil</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.3</string>
    <key>CFBundleVersion</key>
    <string>103</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "built $BUILD/xg2 and $APP"
