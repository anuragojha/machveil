#!/usr/bin/env python3
"""
scripts/audit_github_safety.py

Automated pre-publication safety audit for MachVeil:
  1. Audits the exact Git candidate publication set: reads staged index blobs via `git cat-file blob`
     when staged entries exist AND reads working-tree files, rejecting any staged-vs-working-tree drift.
  2. Verifies gitignore isolation (zero trackable files in engine/xg2-decomp/, evidence/, or build dirs)
     and inspects unified `.patch` target headers to forbid decompiled `src/*.c` (`80*.c`) or ROM-derived
     libaudio filter files (`audio_alsyn.c`, `audio_alseq.c`, `audio_alfilters.c`).
  3. Verifies zero binary, image, ROM, save, archive, or Mach-O/ELF/PE files are trackable.
  4. Validates the normalized reference ROM against the exact canonical 12,582,912-byte `.z64` SHA-256
     (`0b5d9904cf45a92396396308506da0ae258afe44a902c96e50d0ff4969c67500`) and runs an uncapped 1-byte
     sliding 32-byte overlap scan (raw bytes + hex-literal arrays) across `.z64`, `.v64`, and `.n64`,
     excluding only 32-byte single-character constant runs (`b == b[:1] * 32`).
  5. Scans for PII (`/Users/<name>`, `/home/<name>`) and credentials, reporting only detector + file:line
     with matched values strictly redacted (`[<REDACTED>]`).
  6. Scans normalized 1..4-token n-grams against opaque SHA-256 digests of forbidden pre-release SDK
     identifiers (across all files) and proprietary bike/weapon roster terms (across source files and
     added `+` lines in patches), without embedding those sensitive literals in this script.
  7. Verifies presence of root & per-package MIT LICENSE files, THIRD_PARTY_NOTICES.md, and README.md,
     and prints both the verified ROM SHA-256 and the audited file-manifest SHA-256.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

CANONICAL_Z64_BYTE_LENGTH = 12_582_912
CANONICAL_Z64_SHA256 = "0b5d9904cf45a92396396308506da0ae258afe44a902c96e50d0ff4969c67500"

FORBIDDEN_DIR_PREFIXES = (
    "engine/xg2-decomp/",
    "engine/upstream-pr-xg2-decomp/",
    "evidence/",
    "build/",
    ".build/",
    "DerivedData/",
)

FORBIDDEN_EXTENSIONS = {
    ".z64", ".v64", ".n64", ".rom", ".mpk", ".sav",
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".icns", ".raw",
    ".o", ".a", ".dylib", ".so", ".dll", ".exe", ".pdb", ".map",
    ".ipa", ".mobileprovision", ".provisionprofile", ".cer", ".p12", ".pem", ".key",
    ".pyc", ".pyo",
}

BINARY_MAGICS = (
    (b"\xcf\xfa\xed\xfe", "Mach-O 64-bit binary"),
    (b"\xce\xfa\xed\xfe", "Mach-O 32-bit binary"),
    (b"\xca\xfe\xba\xbe", "Universal Mach-O / Java class"),
    (b"\x7fELF", "ELF binary"),
    (b"MZ\x90\x00", "PE/COFF executable"),
    (b"\x89PNG\r\n\x1a\n", "PNG image"),
    (b"PK\x03\x04", "ZIP archive"),
    (b"\x80\x37\x12\x40", "Big-endian .z64 ROM"),
    (b"\x37\x80\x40\x12", "Byte-swapped .v64 ROM"),
    (b"\x40\x12\x37\x80", "Word-swapped .n64 ROM"),
)

DECOMP_OR_LIBAUDIO_PATH_RE = re.compile(
    r"(^|/)(src/(funcs|overlay_[0-9]+)/.*|drafts/80[0-9A-Fa-f]{6}\.c|80[0-9A-Fa-f]{6}\.c|"
    r"audio_alsyn\.c|audio_alseq\.c|audio_alfilters\.c)$"
)

PATCH_HEADER_PATH_RE = re.compile(r"^(?:diff --git a/(\S+) b/(\S+)|\+\+\+ b/(\S+)|--- a/(\S+))$")

PII_AND_SECRET_PATTERNS = (
    (re.compile(r"/Users/[A-Za-z0-9._-]+"), "Hardcoded macOS user home path"),
    (re.compile(r"/home/[A-Za-z0-9._-]+"), "Hardcoded Linux user home path"),
    (re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"), "PEM private key header"),
    (re.compile(r"\b(ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,})\b"), "GitHub token"),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "AWS access key"),
)

# Opaque SHA-256 digests of space-joined lowercased alphanumeric 1..4-grams for pre-release SDK identifiers
FORBIDDEN_PRERELEASE_SDK_NGRAM_SHA256 = frozenset({
    "03c557286c78e022c86561b2950a391014404bcd384caa054dfea7e96cb9850b",
    "ecbec764131bdd26fd9b1ec34ec03793fac18c8caea633f06d7022c82d970571",
    "3aa4a42f67f941f90679ce67deb32849da38d810acdae5b02da1ae55d77edc34",
    "74de31dd0cbcdb887499829c50bcec3bc3cacb17f3fdc128b6b5db05dab00e19",
    "d0faa65852105276ccffcab5370afa1181483280d62e2ec496c21f2727d09b8a",
    "29d9df94e9991fe3c2ee3d66aecc7eb0937d38d0bbca0aa51c2adc21e4dc1182",
    "6ad52dea71efa5af6b5c07322a87f04f4d350efc62be33eccece1a28e3446e72",
    "5b8067c4f35b87a113b4eeb81d9ea6441cb580bb08b5e77b2f963b9f52d79f62",
    "f6b27e3b1a2af5dc23d288312f7cfb33dca01ade93bc8b952b2ecb2ceec17e42",
    "dcb888cbb2dafb0ce5920a8d7d725d581ce6b489199ecf3e85f6dc00cc00322b",
    "16023471919ae8c5f42f173a385c01389891eec4e1c8c13b2471c1433f6f2e35",
    "92bb953fe0990472848bc1d60161f48a6cb0918fb85c8836963f8e1d896fe38a",
    "829ce0848b9c2235707eeec2d7faf842ecee1641c3a5186d1596fc300e6c84ed",
    "8e35458e5e6e2aec995f38281aa6812c849c9e4c827256c3367a5358ffc330df",
    "23bde86c7d7d5a1db11d92c2780c3192b42792330a015a9aa7c048264bf0d211",
    "2584db61af11774b0c764dd1b3012dee78bd322937f22f26f761632ed810272d",
    "4ffc9f6c3a9daf393c0dbb10608aae33c1cb0cd2009c9484d06fccfc4642ae83",
})

# Opaque SHA-256 digests of space-joined lowercased alphanumeric 1..4-grams for proprietary roster/weapon labels
FORBIDDEN_ROSTER_NGRAM_SHA256 = frozenset({
    "f445e8be036e357cef057bb5102afb45cf243283a8d8d552b5566e4a05ace6cd",
    "29783734a66fd99388a312d496fea83d97acd0e50a86dd036da117e26f2fa5d1",
    "1c5e3678b6afa1fbfd89da5258684cab489a4e0737e559691375b31c27a571be",
    "485536a9b62caed128b130a3cfc96243aa316096055adc4970df54bf5f15c3fe",
    "b00ef262afae566b51f740124a6b12d982a2cff1bbf2ab5632cb548e98da6feb",
    "2fa125a4a23810c5ed36a258948dcb34844834c58611d17b22fe3c6a23916d81",
    "0f18504bc3a797576240785612defe151f5627c76bd41f5c2b8b9145cdd662e3",
    "e7dec210816bb0604188f6d07d3a78c80d762d106257ac0c56e367673dd18355",
    "fe5dc387fb0a10c954b0e1d53aa1d9824714d3bae155bfc945ca1fe9d92f8f02",
    "018c1e922868938f9cc94939993317a8e871391ccbedb4b6ef57a5f9dbc4c0ef",
    "a19a111545d67670ff60fe87371cc49d82f6ca4055121ed8717bd74c96f637e1",
    "e375ef770a195e1230015b55451ccffa9b265e045af19f75b672b747fdf225f1",
    "099462b5e458704e44ed4e4fbb927e8b5e0bf858063145b094c14a4f88ae9fe0",
    "9ab3b071cffcb9fac32b19f85acbe7d82ca9a2e3108b864d33b79379c7985dfe",
    "1ba9b7f7564a7456cd148447d441ad14afdfa1ffe0f2bbe60ee9785f78471b01",
    "f978d98169c711d48515c09dc433c530fc1e31e4493c011bd43d7bb0f9149938",
    "83e6f0409c60278c6f52dcf8f38f8191a89b740ab4adc3c8027b30eecffee185",
    "ca4b30d2f460dc350c45f7ff40cbff1ea813bba5a26c489a0d06f52e13137e16",
    "4505331bf1a932d62ebddc03d843d8be27c1d0d3fcf9918d6c918582dcd47d49",
    "ddddc584b6168d669aa27fd7003b823a95365fd307287df677b293a46425f426",
    "865cc1fb12d8d50cac6a940a7a665f6c697372c70cb1cadcc26ad98c96ac41b9",
    "7621a1363843ae19091908a216d957e51d1c44243072b57a439752d6ffcf3ceb",
    "34a6aeab19581d4acc2ae83a7650e4b1f458321bef59fbfa64dbc803ffcfda6f",
})

REQUIRED_FILES = (
    "LICENSE",
    "README.md",
    "THIRD_PARTY_NOTICES.md",
    "packages/Ptr32Arm64/LICENSE",
    "packages/WristStickKit/LICENSE",
    "packages/DuoDeckKit/LICENSE",
    "packages/XG2AppleKit/LICENSE",
    "engine/soft_fast3d/LICENSE",
    "scripts/bootstrap_engine.sh",
    "patches/xg2-decomp-apple-arm64.patch",
    "patches/libultraship-apple-metal.patch",
)

HEX_BYTE_RE = re.compile(r"0x([0-9A-Fa-f]{2})\b")
TOKEN_RE = re.compile(r"[A-Za-z0-9_]+")


@dataclass(frozen=True)
class CandidateBlob:
    rel_path: str
    source: str  # "worktree" or "index:<oid>"
    raw: bytes


def unquote_git_path(raw: str) -> str:
    """Unquotes a Git C-quoted path token if enclosed in double quotes."""
    raw = raw.strip()
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        inner = raw[1:-1]
        out = bytearray()
        i = 0
        escapes = {"n": ord("\n"), "t": ord("\t"), "r": ord("\r"), "\\": ord("\\"), '"': ord('"'), "a": 7, "b": 8, "f": 12, "v": 11}
        while i < len(inner):
            ch = inner[i]
            if ch == "\\" and i + 1 < len(inner):
                nxt = inner[i + 1]
                if nxt in "01234567" and i + 3 < len(inner) and all(c in "01234567" for c in inner[i + 1 : i + 4]):
                    out.append(int(inner[i + 1 : i + 4], 8))
                    i += 4
                    continue
                if nxt in escapes:
                    out.append(escapes[nxt])
                    i += 2
                    continue
            out.extend(ch.encode("utf-8"))
            i += 1
        return out.decode("utf-8", errors="replace")
    return raw


def parse_patch_header_paths(line: str) -> list[str]:
    """Extracts repo-relative target paths from unified diff header lines (quoted, unquoted, or mixed, with spaces)."""
    paths: list[str] = []

    def append_clean(raw_token: str) -> None:
        uq = unquote_git_path(raw_token)
        if uq == "/dev/null":
            return
        if uq.startswith(("a/", "b/")):
            paths.append(uq[2:])
        elif uq:
            paths.append(uq)

    q_full_re = re.compile(r'^"(?:[^"\\]|\\.)*"$')

    if line.startswith("diff --git "):
        rest = line[len("diff --git ") :].strip()
        if rest.startswith('"'):
            # Left path is C-quoted; right path may be either C-quoted or unquoted (possibly containing spaces).
            m_left = re.match(r'^("(?:[^"\\]|\\.)*")(?:\s+(.*))?$', rest)
            if m_left:
                append_clean(m_left.group(1))
                right = (m_left.group(2) or "").strip()
                if right:
                    append_clean(right)
        else:
            # Left path is unquoted; check first if right path is a trailing C-quoted string ` "..."`
            matched_mixed_right = False
            pos = 0
            while True:
                q_idx = rest.find(' "', pos)
                if q_idx == -1:
                    break
                cand_right = rest[q_idx + 1 :].strip()
                if q_full_re.match(cand_right):
                    append_clean(rest[:q_idx])
                    append_clean(cand_right)
                    matched_mixed_right = True
                    break
                pos = q_idx + 2

            if not matched_mixed_right:
                # Both left and right paths are unquoted (may contain spaces): `a/<p1> b/<p2>`
                if rest.startswith("a/"):
                    body = rest[2:]
                    mid = len(body) - 3
                    if mid > 0 and mid % 2 == 0:
                        half = mid // 2
                        if body[half : half + 3] == " b/" and body[:half] == body[half + 3 :]:
                            paths.append(body[:half])
                            paths.append(body[half + 3 :])
                            return paths
                pos = 0
                found_split = False
                while True:
                    idx = rest.find(" b/", pos)
                    if idx == -1:
                        break
                    append_clean(rest[:idx])
                    append_clean(rest[idx + 1 :])
                    found_split = True
                    pos = idx + 3
                if not found_split:
                    for tok in rest.split()[:2]:
                        append_clean(tok)
    elif line.startswith(("+++ ", "--- ")):
        rest = line[4:].split("\t", 1)[0].strip()
        if rest.startswith('"'):
            q_match = re.match(r'^("(?:[^"\\]|\\.)*")', rest)
            if q_match:
                append_clean(q_match.group(1))
        elif rest:
            append_clean(rest)
    elif line.startswith(("rename from ", "rename to ", "copy from ", "copy to ")):
        for prefix in ("rename from ", "rename to ", "copy from ", "copy to "):
            if line.startswith(prefix):
                rest = line[len(prefix) :].strip()
                if rest:
                    append_clean(rest)
                break
    return paths


def collect_candidate_blobs(repo_root: Path) -> tuple[list[CandidateBlob], list[str], str]:
    """Collects both staged index blobs and non-ignored working-tree entries using NUL-delimited Git output."""
    failures: list[str] = []
    blobs: list[CandidateBlob] = []

    staged_raw = subprocess.check_output(
        ["git", "-C", str(repo_root), "ls-files", "-z", "--stage"],
    )
    staged_by_path: dict[str, str] = {}
    for entry in staged_raw.split(b"\x00"):
        if not entry:
            continue
        meta_bytes, rel_bytes = entry.split(b"\t", 1)
        rel = rel_bytes.decode("utf-8", errors="surrogateescape")
        parts = meta_bytes.decode("ascii").split()
        mode, oid = parts[0], parts[1]
        staged_by_path[rel] = oid
        staged_bytes = subprocess.check_output(["git", "-C", str(repo_root), "cat-file", "blob", oid])
        blobs.append(CandidateBlob(rel_path=rel, source=f"index:{oid[:12]}", raw=staged_bytes))
        if mode == "120000":
            failures.append(f"Symlink entry staged in git index (mode 120000): {rel}")

        disk_path = repo_root / rel
        if disk_path.is_symlink():
            link_bytes = os.readlink(disk_path).encode("utf-8", errors="surrogateescape")
            failures.append(f"Symlink present in working tree for staged path: {rel}")
            if link_bytes != staged_bytes:
                blobs.append(CandidateBlob(rel_path=rel, source="worktree:symlink", raw=link_bytes))
        elif not disk_path.exists():
            failures.append(f"Staged file missing from working tree: {rel}")
        elif not disk_path.is_file():
            failures.append(f"Staged path is not a regular file in working tree: {rel}")
        else:
            disk_bytes = disk_path.read_bytes()
            if disk_bytes != staged_bytes:
                failures.append(
                    f"Staged index bytes differ from working-tree bytes for {rel} "
                    f"(re-stage or reconcile before auditing commit state)"
                )
                blobs.append(CandidateBlob(rel_path=rel, source="worktree", raw=disk_bytes))

    untracked_raw = subprocess.check_output(
        ["git", "-C", str(repo_root), "ls-files", "-z", "--others", "--exclude-standard"],
    )
    for rel_bytes in untracked_raw.split(b"\x00"):
        if not rel_bytes:
            continue
        rel = rel_bytes.decode("utf-8", errors="surrogateescape")
        if rel in staged_by_path:
            continue
        disk_path = repo_root / rel
        if disk_path.is_symlink():
            link_bytes = os.readlink(disk_path).encode("utf-8", errors="surrogateescape")
            failures.append(f"Forbidden untracked symlink candidate: {rel}")
            blobs.append(CandidateBlob(rel_path=rel, source="worktree:symlink", raw=link_bytes))
        elif disk_path.is_file():
            blobs.append(CandidateBlob(rel_path=rel, source="worktree", raw=disk_path.read_bytes()))
        else:
            failures.append(f"Unhandled non-regular candidate entry reported by git: {rel}")

    blobs.sort(key=lambda b: (b.rel_path, b.source))

    manifest_hasher = hashlib.sha256()
    for b in blobs:
        file_digest = hashlib.sha256(b.raw).hexdigest()
        manifest_hasher.update(f"{b.source}:{b.rel_path}\0{file_digest}\n".encode("utf-8"))
    return blobs, failures, manifest_hasher.hexdigest()


def reconstruct_unified_diff_sides(patch_text: str) -> list[str]:
    """Reconstructs BOTH new-side (context + '+') and old-side (context + '-') source streams from a unified diff."""
    new_lines: list[str] = []
    old_lines: list[str] = []
    for line in patch_text.splitlines():
        if line.startswith(("diff --git ", "--- ", "+++ ", "@@ ")):
            new_lines.append("")
            old_lines.append("")
        elif line.startswith("+"):
            new_lines.append(line[1:])
        elif line.startswith("-"):
            old_lines.append(line[1:])
        elif line.startswith(" "):
            new_lines.append(line[1:])
            old_lines.append(line[1:])
    return ["\n".join(new_lines), "\n".join(old_lines)]


def extract_hex_literal_runs(text: str, min_len: int = 32, is_patch: bool = False) -> list[bytes]:
    scan_texts = [text]
    if is_patch:
        scan_texts.extend(reconstruct_unified_diff_sides(text))
    runs: list[bytes] = []
    seq_re = re.compile(r"(?:0x[0-9A-Fa-f]{2}\s*,\s*){31,}0x[0-9A-Fa-f]{2}")
    for candidate_text in scan_texts:
        for match in seq_re.finditer(candidate_text):
            vals = [int(h, 16) for h in HEX_BYTE_RE.findall(match.group(0))]
            if len(vals) >= min_len:
                runs.append(bytes(vals))
    return runs


def is_single_byte_constant_run(buf: bytes) -> bool:
    return len(buf) > 0 and buf == buf[:1] * len(buf)


def swap16(data: bytes) -> bytes:
    b = bytearray(data)
    b[0::2], b[1::2] = data[1::2], data[0::2]
    return bytes(b)


def swap32(data: bytes) -> bytes:
    b = bytearray(data)
    b[0::4], b[1::4], b[2::4], b[3::4] = data[3::4], data[2::4], data[1::4], data[0::4]
    return bytes(b)


def check_rom_overlap(blobs: list[CandidateBlob], rom_path: Path) -> tuple[list[str], str]:
    failures: list[str] = []
    raw_rom = rom_path.read_bytes()
    if len(raw_rom) < 4 or (len(raw_rom) % 4) != 0:
        return [f"Reference ROM at {rom_path} has invalid byte length ({len(raw_rom)} bytes)"], ""

    magic = raw_rom[:4]
    if magic == b"\x80\x37\x12\x40":
        rom_z64 = raw_rom
    elif magic == b"\x37\x80\x40\x12":
        rom_z64 = swap16(raw_rom)
    elif magic == b"\x40\x12\x37\x80":
        rom_z64 = swap32(raw_rom)
    else:
        return [
            f"Reference ROM at {rom_path} does not have a valid .z64/.v64/.n64 header (magic=0x{magic.hex()})"
        ], ""

    rom_sha256 = hashlib.sha256(rom_z64).hexdigest()
    if len(rom_z64) != CANONICAL_Z64_BYTE_LENGTH or rom_sha256 != CANONICAL_Z64_SHA256:
        return [
            f"Normalized reference ROM failed canonical verification: size={len(rom_z64)} "
            f"(expected {CANONICAL_Z64_BYTE_LENGTH}), sha256={rom_sha256} (expected {CANONICAL_Z64_SHA256})"
        ], rom_sha256

    rom_variants = [
        ("big-endian .z64", rom_z64),
        ("byte-swapped .v64", swap16(rom_z64)),
        ("word-swapped .n64", swap32(rom_z64)),
    ]

    # Exact uncapped 1-byte sliding 32-byte overlap index:
    # Every 32-byte match at arbitrary ROM offset j contains a 29-byte match at 4-byte-aligned ROM offset
    # (j + r) where r = (4 - (j % 4)) % 4 <= 3. Only constant single-byte 32B runs (`b == b[:1] * 32`) are
    # excluded; if a 32-byte window is non-constant, wait: could a non-constant 32-byte window contain a
    # 29-byte constant sub-window (e.g. 29 zeros + 3 non-zero bytes)? Yes! Therefore we do NOT filter 29-byte
    # probes at all—only the final 32-byte verified match checks `not is_single_byte_constant_run(win32)`,
    # and bucket lists are completely uncapped!
    probe_len = 29
    window_len = 32
    probe_index: dict[bytes, list[tuple[str, int, bytes]]] = {}

    for blob in blobs:
        base_label = f"{blob.rel_path} ({blob.source})"
        streams: list[tuple[str, bytes]] = [(base_label, blob.raw)]
        try:
            txt = blob.raw.decode("utf-8")
            for idx, hex_run in enumerate(
                extract_hex_literal_runs(txt, min_len=window_len, is_patch=blob.rel_path.endswith(".patch"))
            ):
                streams.append((f"{base_label}#hex_array_{idx}", hex_run))
        except UnicodeDecodeError:
            pass

        for label, buf in streams:
            limit = len(buf)
            if limit < window_len:
                continue
            for i in range(0, limit - probe_len + 1):
                lo = max(0, i - 3)
                hi = min(limit, i + window_len)
                if hi - lo < window_len:
                    continue
                slice_bytes = buf[lo:hi]
                if is_single_byte_constant_run(slice_bytes):
                    continue
                sub29 = buf[i : i + probe_len]
                probe_index.setdefault(sub29, []).append((label, lo, slice_bytes))

    seen_hits: set[tuple[str, int, str, int]] = set()
    for variant_name, rom_bytes in rom_variants:
        rlen = len(rom_bytes)
        for j_aligned in range(0, rlen - probe_len + 1, 4):
            sub29 = rom_bytes[j_aligned : j_aligned + probe_len]
            candidates = probe_index.get(sub29)
            if not candidates:
                continue
            rom_lo = max(0, j_aligned - 3)
            rom_hi = min(rlen, j_aligned + window_len)
            rom_slice = rom_bytes[rom_lo:rom_hi]
            for label, repo_lo, repo_slice in candidates:
                for off in range(0, len(repo_slice) - window_len + 1):
                    win32 = repo_slice[off : off + window_len]
                    if is_single_byte_constant_run(win32):
                        continue
                    pos = rom_slice.find(win32)
                    if pos != -1:
                        hit_key = (label, repo_lo + off, variant_name, rom_lo + pos)
                        if hit_key in seen_hits:
                            continue
                        seen_hits.add(hit_key)
                        failures.append(
                            f"32-byte ROM overlap in {label} (repo offset {repo_lo + off}) "
                            f"matches {variant_name} at 0x{rom_lo + pos:06X}"
                        )
                        if len(failures) >= 15:
                            return failures, rom_sha256
    return failures, rom_sha256


def scan_line_ngrams(line: str, digest_set: frozenset[str]) -> str | None:
    tokens = [t.lower() for t in TOKEN_RE.findall(line)]
    n_tok = len(tokens)
    for k in (1, 2, 3, 4):
        for i in range(0, n_tok - k + 1):
            phrase = " ".join(tokens[i : i + k])
            digest = hashlib.sha256(phrase.encode("utf-8")).hexdigest()
            if digest in digest_set:
                return digest[:16]
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description="Audit MachVeil git publication set for GitHub safety.")
    parser.add_argument(
        "--rom",
        default=os.environ.get("XG2_ROM_PATH", ""),
        help="Path to canonical USA reference ROM (.z64/.v64/.n64) for 32-byte sliding overlap verification.",
    )
    parser.add_argument(
        "--allow-no-rom",
        action="store_true",
        help="Allow audit to pass without a local reference ROM (skips ROM byte-overlap check).",
    )
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    blobs, failures, manifest_sha256 = collect_candidate_blobs(repo_root)

    if not blobs:
        print("FAIL: git ls-files returned 0 candidate files.", file=sys.stderr)
        return 1

    unique_paths = sorted({b.rel_path for b in blobs})
    path_set = set(unique_paths)
    for req in REQUIRED_FILES:
        if req not in path_set:
            failures.append(f"Missing required tracked file: {req}")

    for blob in blobs:
        rel = blob.rel_path
        loc_tag = f"{rel} ({blob.source})"

        for prefix in FORBIDDEN_DIR_PREFIXES:
            if rel.startswith(prefix):
                failures.append(f"Forbidden directory tracked by git: {loc_tag}")

        if DECOMP_OR_LIBAUDIO_PATH_RE.search(rel):
            failures.append(f"Decompiled game / ROM-derived libaudio file tracked by git: {loc_tag}")

        ext = Path(rel).suffix.lower()
        if ext in FORBIDDEN_EXTENSIONS:
            failures.append(f"Forbidden binary/media/ROM extension tracked by git: {loc_tag}")

        for magic, desc in BINARY_MAGICS:
            if blob.raw.startswith(magic):
                failures.append(f"Binary file ({desc}) tracked by git: {loc_tag}")

        if b"\x00" in blob.raw:
            failures.append(f"File contains NUL bytes (binary data): {loc_tag}")
            continue

        try:
            text = blob.raw.decode("utf-8")
        except UnicodeDecodeError:
            failures.append(f"Non-UTF-8 file tracked by git: {loc_tag}")
            continue

        is_self = rel == "scripts/audit_github_safety.py"
        is_patch = rel.endswith(".patch")
        is_legal_doc = rel in ("README.md", "THIRD_PARTY_NOTICES.md")

        for lineno, line in enumerate(text.splitlines(), 1):
            # 1. Pre-release SDK n-gram check runs on EVERY file in the repository (including docs, patches & self!)
            sdk_hit = scan_line_ngrams(line, FORBIDDEN_PRERELEASE_SDK_NGRAM_SHA256)
            if sdk_hit is not None:
                failures.append(
                    f"Forbidden pre-release SDK identifier (digest {sdk_hit}...) at {rel}:{lineno} [{blob.source}]"
                )

            # 2. Redacted PII & credential check (never echoes matched secret/path value)
            if not is_self:
                for rx, desc in PII_AND_SECRET_PATTERNS:
                    if rx.search(line):
                        failures.append(f"{desc} at {rel}:{lineno} [<REDACTED>] [{blob.source}]")

            # 3. Unified patch target path & added-line roster check
            if is_patch:
                for grp in parse_patch_header_paths(line):
                    if DECOMP_OR_LIBAUDIO_PATH_RE.search(grp):
                        failures.append(
                            f"Patch modifies forbidden decompiled/libaudio target '{grp}' at {rel}:{lineno}"
                        )
                if line.startswith("+") and not line.startswith("+++"):
                    roster_hit = scan_line_ngrams(line[1:], FORBIDDEN_ROSTER_NGRAM_SHA256)
                    if roster_hit is not None:
                        failures.append(
                            f"Proprietary roster/branding term (digest {roster_hit}...) in patch addition at {rel}:{lineno}"
                        )
            elif not is_self and not is_legal_doc:
                roster_hit = scan_line_ngrams(line, FORBIDDEN_ROSTER_NGRAM_SHA256)
                if roster_hit is not None:
                    failures.append(
                        f"Proprietary roster/branding term (digest {roster_hit}...) at {rel}:{lineno} [{blob.source}]"
                    )

    rom_checked = False
    rom_sha256 = ""
    if args.rom:
        rom_path = Path(args.rom).expanduser()
        if not rom_path.is_file():
            failures.append(f"Specified --rom file does not exist: {rom_path}")
        else:
            rom_failures, rom_sha256 = check_rom_overlap(blobs, rom_path)
            failures.extend(rom_failures)
            rom_checked = (len(rom_failures) == 0 and rom_sha256 == CANONICAL_Z64_SHA256)
    elif not args.allow_no_rom:
        failures.append("No --rom / XG2_ROM_PATH supplied for 32-byte ROM overlap scan (pass --rom <path>).")

    print("=== MachVeil GitHub Safety Audit ===")
    print(f"  Candidate paths audited     : {len(unique_paths)} ({len(blobs)} blob(s) across index/worktree)")
    print(f"  Audited manifest SHA-256    : {manifest_sha256}")
    if args.rom:
        print(f"  Reference ROM (.z64) SHA-256: {rom_sha256 or 'INVALID'}")
        print(
            f"  32-byte sliding ROM scan    : "
            f"{'VERIFIED (.z64 + .v64 + .n64; uncapped; excludes only 32B single-byte constant runs)' if rom_checked else 'FAILED'}"
        )
    else:
        print("  32-byte sliding ROM scan    : SKIPPED (--allow-no-rom)")

    if failures:
        print(f"  Result                      : FAILED ({len(failures)} issue(s))", file=sys.stderr)
        for item in failures:
            print(f"    - {item}", file=sys.stderr)
        return 1

    if rom_checked:
        print("  Result                      : PASSED (0 ROM overlaps, 0 binaries, 0 PII/secrets, 0 forbidden symbols)")
    else:
        print("  Result                      : PASSED_WITHOUT_ROM_SCAN (ROM overlap scan skipped; 0 binaries, 0 PII/secrets, 0 forbidden symbols)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
