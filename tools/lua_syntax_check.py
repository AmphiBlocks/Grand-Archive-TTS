#!/usr/bin/env python3
"""Syntax-check every src/**/*.lua with luac (-p, no output file).

TTS runs Lua on MoonSharp (Lua 5.2 plus a few extensions). MoonSharp accepts `!=` as an
alias for `~=`, which stock luac rejects, so it is rewritten before checking (same length,
so reported line/column numbers stay correct).

usage: python tools/lua_syntax_check.py [--luac luac5.2]
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--luac", default=os.environ.get("LUAC", "luac"))
    parser.add_argument("paths", nargs="*", default=["src"])
    args = parser.parse_args()
    luac = shutil.which(args.luac) or args.luac
    files = []
    for p in args.paths:
        base = (ROOT / p)
        files.extend(sorted(base.rglob("*.lua")) if base.is_dir() else [base])
    failed = 0
    with tempfile.TemporaryDirectory() as tmp:
        for f in files:
            text = f.read_text(encoding="utf-8").replace("!=", "~=")
            probe = Path(tmp) / "probe.lua"
            probe.write_text(text, encoding="utf-8")
            proc = subprocess.run([luac, "-p", str(probe)], capture_output=True, text=True)
            if proc.returncode != 0:
                failed += 1
                msg = (proc.stderr or proc.stdout).strip().replace(str(probe), str(f.relative_to(ROOT)))
                print(f"error: {msg}")
    print(f"lua_syntax_check: {len(files)} files, {failed} with syntax errors")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
