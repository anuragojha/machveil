#!/usr/bin/env bash
# scripts/bootstrap_engine.sh
# Idempotently clones pinned upstream engine repositories into engine/xg2-decomp/ (gitignored),
# applies MachVeil's Apple Silicon / Metal / EDR patches and local 64->32 pointer transforms,
# installs first-party Apple overlay sources from packages/Ptr32Arm64 and engine/apple_port,
# and verifies the complete resulting checkout diff state via SHA-256 stamps.
#
# No decompiled game code, ROM-derived audio filter code, or ROM assets are stored in this repository.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ENGINE_DIR_RAW="${MACHVEIL_ENGINE_DIR:-$REPO_ROOT/engine/xg2-decomp}"
ENGINE_DIR="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$ENGINE_DIR_RAW")"
LUS_DIR="$ENGINE_DIR/port/libultraship"

XG2_DECOMP_REPO="${XG2_DECOMP_REPO:-https://github.com/jrnelluc/xg2-decomp.git}"
XG2_DECOMP_COMMIT="359ee85ebd18d80f11dda5e79478cf9d625508ee"

LUS_REPO="${LUS_REPO:-https://github.com/Kenix3/libultraship.git}"
LUS_COMMIT="c6ecfdb491cc3a0d08aa04eff2f17f0bf5946297"

XG2_PATCH="$REPO_ROOT/patches/xg2-decomp-apple-arm64.patch"
LUS_APPLE_PATCH="$REPO_ROOT/patches/libultraship-apple-metal.patch"
STAMP_FILE="$ENGINE_DIR/.machveil_bootstrap_stamp"

ensure_pinned_repo() {
    local target_dir="$1"
    local remote_url="$2"
    local pinned_commit="$3"
    local label="$4"

    if [ ! -d "$target_dir/.git" ]; then
        echo "[bootstrap] Cloning $label ($remote_url)..."
        mkdir -p "$(dirname "$target_dir")"
        git clone --quiet "$remote_url" "$target_dir"
        git -C "$target_dir" -c advice.detachedHead=false checkout --quiet "$pinned_commit"
    fi

    local head_commit
    head_commit="$(git -C "$target_dir" rev-parse HEAD)"
    if [ "$head_commit" != "$pinned_commit" ]; then
        if ! git -C "$target_dir" cat-file -e "${pinned_commit}^{commit}" 2>/dev/null; then
            echo "[bootstrap] Fetching $label updates from origin..."
            git -C "$target_dir" fetch --quiet origin
        fi
        git -C "$target_dir" reset --hard --quiet
        git -C "$target_dir" -c advice.detachedHead=false checkout --force --quiet "$pinned_commit"
        head_commit="$(git -C "$target_dir" rev-parse HEAD)"
    fi
    if [ "$head_commit" != "$pinned_commit" ]; then
        echo "error: $label at $target_dir is at $head_commit (expected $pinned_commit)" >&2
        exit 1
    fi
}

apply_local_audio_ptr32_transform() {
    local target_c="$ENGINE_DIR/port/src/audio_alfilters.c"
    if [ ! -f "$target_c" ]; then
        echo "error: missing upstream $target_c" >&2
        exit 1
    fi
    python3 - "$target_c" << 'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
txt = p.read_text(encoding="utf-8")

rules = [
    ("(s32)(uintptr_t)f->table->base", "(s32)xg2_p32_encode(f->table->base)", 4),
    ("(s32)(uintptr_t)t->base", "(s32)xg2_p32_encode(t->base)", 2),
    ("a->dramout = (s32)(intptr_t)param;", "a->dramout = (s32)xg2_p32_al_addr((uintptr_t)param);", 1),
]

for old, new, expected_count in rules:
    c_old = txt.count(old)
    c_new = txt.count(new)
    if c_old == expected_count and c_new == 0:
        txt = txt.replace(old, new)
    elif c_old == 0 and c_new == expected_count:
        continue
    else:
        sys.exit(
            f"error: unexpected audio_alfilters.c pointer pattern count for '{old}' "
            f"(found old={c_old}, new={c_new}, expected={expected_count})"
        )

p.write_text(txt, encoding="utf-8")
PY
}

compute_live_state_digest() {
    {
        printf "xg2_head=%s\n" "$(git -C "$ENGINE_DIR" rev-parse HEAD)"
        printf "lus_head=%s\n" "$(git -C "$LUS_DIR" rev-parse HEAD)"
        shasum -a 256 \
            "$XG2_PATCH" \
            "$ENGINE_DIR/port/patches/libultraship.patch" \
            "$LUS_APPLE_PATCH" \
            "$REPO_ROOT/packages/Ptr32Arm64/src/xg2_ptr32.cpp" \
            "$REPO_ROOT/engine/apple_port/apple_bridge.cpp" \
            "$REPO_ROOT/engine/apple_port/build_macos.sh" \
            "$REPO_ROOT/include/xg2_apple_bridge.h" | awk '{print $1}'
        git -C "$ENGINE_DIR" diff HEAD -- . ':!port/clang/xg2_ptr32.cpp' | shasum -a 256 | awk '{print $1}'
        git -C "$LUS_DIR" diff HEAD | shasum -a 256 | awk '{print $1}'
        shasum -a 256 \
            "$ENGINE_DIR/port/clang/xg2_ptr32.cpp" \
            "$ENGINE_DIR/port/src/apple_bridge.cpp" \
            "$ENGINE_DIR/port/build_macos.sh" \
            "$ENGINE_DIR/port/include/xg2_apple_bridge.h" | awk '{print $1}'
    } | shasum -a 256 | awk '{print $1}'
}

install_overlays() {
    mkdir -p "$ENGINE_DIR/port/clang" "$ENGINE_DIR/port/src" "$ENGINE_DIR/port/include"
    cp -f "$REPO_ROOT/packages/Ptr32Arm64/src/xg2_ptr32.cpp" "$ENGINE_DIR/port/clang/xg2_ptr32.cpp"
    cp -f "$REPO_ROOT/engine/apple_port/apple_bridge.cpp" "$ENGINE_DIR/port/src/apple_bridge.cpp"
    cp -f "$REPO_ROOT/engine/apple_port/build_macos.sh" "$ENGINE_DIR/port/build_macos.sh"
    cp -f "$REPO_ROOT/include/xg2_apple_bridge.h" "$ENGINE_DIR/port/include/xg2_apple_bridge.h"
    chmod +x "$ENGINE_DIR/port/build_macos.sh"
}

echo "=== MachVeil Engine Bootstrap ==="
ensure_pinned_repo "$ENGINE_DIR" "$XG2_DECOMP_REPO" "$XG2_DECOMP_COMMIT" "xg2-decomp"
ensure_pinned_repo "$LUS_DIR" "$LUS_REPO" "$LUS_COMMIT" "libultraship"

for req_file in "$XG2_PATCH" "$LUS_APPLE_PATCH"; do
    if [ ! -f "$req_file" ]; then
        echo "error: missing required patch file $req_file" >&2
        exit 1
    fi
done

install_overlays

if [ -f "$STAMP_FILE" ] && [ -f "$ENGINE_DIR/port/patches/libultraship.patch" ]; then
    recorded_stamp="$(cat "$STAMP_FILE" 2>/dev/null || true)"
    current_stamp="$(compute_live_state_digest)"
    if [ -n "$recorded_stamp" ] && [ "$recorded_stamp" = "$current_stamp" ]; then
        echo "[bootstrap] Verified full engine & libultraship patch state ($current_stamp)."
        echo "[bootstrap] Ready at $ENGINE_DIR"
        exit 0
    fi
    echo "[bootstrap] Existing checkout state differs from verified stamp; resetting tracked files to pinned commits..."
elif [ -f "$STAMP_FILE" ]; then
    echo "[bootstrap] Missing upstream patch file before reset; resetting tracked files to pinned commits..."
fi

# Cleanly reset both index and working tree of tracked upstream files to their exact pinned commits.
git -C "$ENGINE_DIR" reset --hard "$XG2_DECOMP_COMMIT" --quiet
git -C "$LUS_DIR" reset --hard "$LUS_COMMIT" --quiet

if [ ! -f "$ENGINE_DIR/port/patches/libultraship.patch" ]; then
    echo "error: missing upstream $ENGINE_DIR/port/patches/libultraship.patch after git reset" >&2
    exit 1
fi

echo "[bootstrap] Applying patches/xg2-decomp-apple-arm64.patch..."
git -C "$ENGINE_DIR" apply "$XG2_PATCH"

echo "[bootstrap] Applying local AArch64 64->32 pointer encoding transform..."
apply_local_audio_ptr32_transform

echo "[bootstrap] Applying upstream port/patches/libultraship.patch..."
git -C "$LUS_DIR" apply --ignore-whitespace "$ENGINE_DIR/port/patches/libultraship.patch"

echo "[bootstrap] Applying patches/libultraship-apple-metal.patch..."
git -C "$LUS_DIR" apply --ignore-whitespace "$LUS_APPLE_PATCH"

install_overlays

verified_stamp="$(compute_live_state_digest)"
printf "%s\n" "$verified_stamp" > "$STAMP_FILE"
echo "[bootstrap] Verified full engine & libultraship patch state ($verified_stamp)."
echo "[bootstrap] Ready at $ENGINE_DIR"
