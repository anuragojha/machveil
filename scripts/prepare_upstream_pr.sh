#!/usr/bin/env bash
# scripts/prepare_upstream_pr.sh
# Generates a clean, self-contained upstream PR branch (`macos-arm64`) against jrnelluc/xg2-decomp@v1.0.3
# inside gitignored `engine/upstream-pr-xg2-decomp/` (or `$1` if supplied).
#
# The resulting tree contains ONLY the vanilla macOS Apple Silicon (arm64 + Metal) port:
#   - 0 diff on port/src/version.h ("SkylineDrop" 1.0.3), port/src/input.cpp, src/*.c, or port/drafts/*.c
#   - 0 EDR/HDR, WristLink, iOS Duo, or watchOS extras
#   - Single combined port/patches/libultraship.patch + port/build_macos.sh + docs/BUILDING.md

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

OUT_DIR_RAW="${1:-$REPO_ROOT/engine/upstream-pr-xg2-decomp}"
OUT_DIR="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUT_DIR_RAW")"

XG2_DECOMP_REPO="${XG2_DECOMP_REPO:-https://github.com/jrnelluc/xg2-decomp.git}"
XG2_DECOMP_COMMIT="359ee85ebd18d80f11dda5e79478cf9d625508ee"

LUS_REPO="${LUS_REPO:-https://github.com/Kenix3/libultraship.git}"
LUS_COMMIT="c6ecfdb491cc3a0d08aa04eff2f17f0bf5946297"

REF_XG2="$REPO_ROOT/engine/xg2-decomp"
REF_LUS="$REPO_ROOT/engine/xg2-decomp/port/libultraship"

echo "=== Preparing Upstream SkylineDrop macOS PR Branch ==="
if [ ! -d "$OUT_DIR/.git" ]; then
    mkdir -p "$(dirname "$OUT_DIR")"
    if [ -d "$REF_XG2/.git" ]; then
        git clone --quiet --reference-if-able "$REF_XG2" "$XG2_DECOMP_REPO" "$OUT_DIR"
    else
        git clone --quiet "$XG2_DECOMP_REPO" "$OUT_DIR"
    fi
fi

if ! git -C "$OUT_DIR" cat-file -e "${XG2_DECOMP_COMMIT}^{commit}" 2>/dev/null; then
    git -C "$OUT_DIR" fetch --quiet origin
fi

git -C "$OUT_DIR" checkout -B macos-arm64 "$XG2_DECOMP_COMMIT" --quiet
git -C "$OUT_DIR" reset --hard "$XG2_DECOMP_COMMIT" --quiet
git -C "$OUT_DIR" clean -fd --quiet -e port/libultraship -e port/build-macos

echo "[upstream-pr] Applying vanilla macOS arm64 patch..."
git -C "$OUT_DIR" apply "$REPO_ROOT/patches/xg2-decomp-apple-arm64.patch"

echo "[upstream-pr] Restoring upstream SkylineDrop naming..."
git -C "$OUT_DIR" checkout HEAD -- port/src/version.h

python3 - "$OUT_DIR/port/src/romdata.cpp" "$OUT_DIR/port/src/main.cpp" "$OUT_DIR/port/src/rompicker.cpp" << 'PY'
import sys
from pathlib import Path

romdata_p, main_p, picker_p = [Path(p) for p in sys.argv[1:4]]

rt = romdata_p.read_text(encoding="utf-8")
rt = rt.replace('#include "version.h"\n', "")
rt = rt.replace(
    'return "That is Extreme-G 2, but not the US release " XG2_NAME " needs (a modified or bad dump?).";',
    'return "That is Extreme-G 2, but not the US release SkylineDrop needs (a modified or bad dump?).";',
)
romdata_p.write_text(rt, encoding="utf-8")

for p in (main_p, picker_p):
    p.write_text(p.read_text(encoding="utf-8").replace("MachVeil", "SkylineDrop"), encoding="utf-8")
PY

echo "[upstream-pr] Applying AArch64 P32 encoding transform to port/src/audio_alfilters.c..."
python3 - "$OUT_DIR/port/src/audio_alfilters.c" << 'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8")
rules = [
    ("(s32)(uintptr_t)f->table->base", "(s32)xg2_p32_encode(f->table->base)", 4),
    ("(s32)(uintptr_t)t->base", "(s32)xg2_p32_encode(t->base)", 2),
    ("a->dramout = (s32)(intptr_t)param;", "a->dramout = (s32)xg2_p32_al_addr((uintptr_t)param);", 1),
]
for old, new, expected in rules:
    assert txt.count(old) == expected, f"unexpected count for {old}"
    txt = txt.replace(old, new)
p.write_text(txt, encoding="utf-8")
PY

echo "[upstream-pr] Installing port/clang/xg2_ptr32.cpp and port/build_macos.sh..."
cp -f "$REPO_ROOT/packages/Ptr32Arm64/src/xg2_ptr32.cpp" "$OUT_DIR/port/clang/xg2_ptr32.cpp"

python3 - "$REPO_ROOT/engine/apple_port/build_macos.sh" "$OUT_DIR/port/build_macos.sh" << 'PY'
import sys
from pathlib import Path

src, dst = Path(sys.argv[1]), Path(sys.argv[2])
txt = src.read_text(encoding="utf-8")

old_header = """# Configure and build the native Apple Silicon (arm64 + Metal) macOS port of MachVeil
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
fi"""

new_header = """# Configure and build the PC port for macOS on Apple Silicon (arm64 + Metal; docs/BUILDING.md)
# into $XG2_BUILD_DIR (default port/build-macos), plus a Retina macOS app bundle SkylineDrop.app.
set -euo pipefail

PORT="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$PORT")" """

assert old_header in txt, "unexpected build_macos.sh header"
txt = txt.replace(old_header, new_header)
txt = txt.replace("MachVeil", "SkylineDrop").replace("com.machveil.macos", "com.skylinedrop.macos")
dst.write_text(txt, encoding="utf-8")
PY
chmod +x "$OUT_DIR/port/build_macos.sh"

echo "[upstream-pr] Combining upstream + Apple Metal diffs into port/patches/libultraship.patch..."
LUS_OUT="$OUT_DIR/port/libultraship"
if [ ! -d "$LUS_OUT/.git" ]; then
    if [ -d "$REF_LUS/.git" ]; then
        git clone --quiet --reference-if-able "$REF_LUS" "$LUS_REPO" "$LUS_OUT"
    else
        git clone --quiet "$LUS_REPO" "$LUS_OUT"
    fi
fi
if ! git -C "$LUS_OUT" cat-file -e "${LUS_COMMIT}^{commit}" 2>/dev/null; then
    git -C "$LUS_OUT" fetch --quiet origin
fi
git -C "$LUS_OUT" checkout --force --quiet "$LUS_COMMIT"
git -C "$LUS_OUT" reset --hard "$LUS_COMMIT" --quiet
git -C "$LUS_OUT" apply --ignore-whitespace "$OUT_DIR/port/patches/libultraship.patch"
git -C "$LUS_OUT" apply --ignore-whitespace "$REPO_ROOT/patches/libultraship-apple-metal.patch"
git -C "$LUS_OUT" diff HEAD > "$OUT_DIR/port/patches/libultraship.patch"
git -C "$LUS_OUT" reset --hard "$LUS_COMMIT" --quiet

echo "[upstream-pr] Adding macOS build instructions to docs/BUILDING.md..."
python3 - "$OUT_DIR/docs/BUILDING.md" << 'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8")
marker = "## Checking your build"
macos_sec = """## macOS (Apple Silicon)

You need macOS 14.0+, Xcode Command Line Tools, Homebrew LLVM 19 or newer (`__ptr32` + `port/clang/xg2_ptr32.cpp`), cmake 3.26+, ninja, Python 3, git, and the libraries SDL3 and libultraship build against:

```sh
brew install llvm cmake ninja pkg-config sdl3 glew libzip nlohmann-json tinyxml2 spdlog fmt

git clone https://github.com/Kenix3/libultraship port/libultraship
git -C port/libultraship checkout c6ecfdb491cc3a0d08aa04eff2f17f0bf5946297

bash port/build_macos.sh
```

The game is `port/build-macos/xg2` and `port/build-macos/SkylineDrop.app`. `vcpkg` (`--triplet arm64-osx`) is also supported when `$VCPKG_ROOT` (or `port/vcpkg`) is present.

"""
assert marker in txt, "missing marker in docs/BUILDING.md"
if "## macOS (Apple Silicon)" not in txt:
    txt = txt.replace(marker, macos_sec + marker, 1)
    p.write_text(txt, encoding="utf-8")
PY

echo "[upstream-pr] Ready at $OUT_DIR (branch macos-arm64 off $XG2_DECOMP_COMMIT)"
git -C "$OUT_DIR" status --short
