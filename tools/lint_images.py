#!/usr/bin/env python3
"""Lint card images in card_images/grand_archive/ (stdlib only; used by CI).

Every image: <10-char id>.jpg (the card's edition/image id, as used by the TCG Arena list),
             a real JPEG, portrait card aspect (w/h 0.68-0.76), width >= 280 px.
New/changed images (vs --base git ref): width < 600 px is reported as a warning.

usage: python tools/lint_images.py [--base origin/master]
"""
from __future__ import annotations

import argparse
import re
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IMG_DIR = ROOT / "card_images" / "grand_archive"
NAME = re.compile(r"^[0-9A-Za-z]{10}$")


def jpeg_size(data: bytes):
    if data[:2] != b"\xff\xd8":
        return None
    i = 2
    while i + 9 < len(data):
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        length = struct.unpack(">H", data[i + 2:i + 4])[0]
        if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
            h, w = struct.unpack(">HH", data[i + 5:i + 9])
            return w, h
        i += 2 + length
    return None


def changed_files(base: str):
    out = subprocess.run(
        ["git", "diff", "--name-only", "--diff-filter=AMR", f"{base}...HEAD", "--", str(IMG_DIR.relative_to(ROOT))],
        cwd=ROOT, capture_output=True, text=True, check=True,
    ).stdout
    return {Path(p).name for p in out.splitlines() if p.strip()}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", help="git ref to diff against for new-image checks")
    args = parser.parse_args()
    new = changed_files(args.base) if args.base else set()
    errors, warnings = [], []
    count = 0
    for path in sorted(IMG_DIR.iterdir()):
        if path.is_dir():
            continue
        name = path.name
        if path.suffix != ".jpg":
            errors.append(f"{name}: only .jpg files belong in {IMG_DIR.relative_to(ROOT).as_posix()}/")
            continue
        count += 1
        if not NAME.match(path.stem):
            errors.append(f"{name}: expected a 10-character image id file name")
        size = jpeg_size(path.read_bytes())
        if size is None:
            errors.append(f"{name}: not a valid JPEG (PNG/WebP renamed to .jpg do not load)")
            continue
        w, h = size
        if not 0.68 <= w / h <= 0.76:
            errors.append(f"{name}: {w}x{h} is not a portrait card aspect")
        if w < 280:
            errors.append(f"{name}: {w}x{h} is too small")
        if name in new and w < 600:
            warnings.append(f"{name}: {w}x{h} is low resolution")
    for w in warnings:
        print(f"warning: {w}")
    for e in errors:
        print(f"error: {e}")
    scope = f", {len(new)} new/changed vs {args.base}" if args.base else ""
    print(f"lint_images: {count} images checked{scope}: {len(errors)} errors, {len(warnings)} warnings")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
