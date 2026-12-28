#!/usr/bin/env python3
"""Derive the Grand Archive Pantheon (4P) save from the base (Fracturized, 2P) save.

The owner publishes Pantheon (Workshop 3429965513) by loading the Fracturized save in
TTS, pressing the "Toggle 2P / 4P" button, and uploading. This script reproduces what
that button's handler, Global `togglePlayerCount()`, does to the saved state:

  * every `moveObjectX(<table>.<Color>, <distVar>)` / `moveObjectXSnap(...)` call adds
    the 2P->4P distance to that object's Transform.posX
    (moveDistance=-20, hideDistance=-200, swapsidesDistance=-65, glimpseSwapDistance=-68 in the 2P->4P branch);
  * every `setPlayuatOverlay(<table>.<Color>, playmat_overlay_url)` call swaps that
    CardCustom's face to `playmat_overlay_pantheon`. TTS re-registers the face as a new
    CustomDeck id (max id + 1), so CardID/CustomDeck keys are renumbered the same way.

The GUID tables, distances and overlay URL are parsed from the save's own Global
LuaScript, so the derivation follows script changes. Unknown call forms fail loudly.

Not reproduced (runtime only, not saved state): refreshLifeCounterButtons(), physics
settling of unlocked objects after the smooth move.

Usage:
  python ga_derive_4p.py <fracturized.json> <out_pantheon.json>
  python ga_derive_4p.py --check <fracturized.json> <pantheon_reference.json|.bson>
"""
from __future__ import annotations

import argparse
import json
import re
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import tts_bson  # noqa: E402


def _f32(x: float) -> float:
    return struct.unpack("<f", struct.pack("<f", x))[0]


def _func_body(lua: str, name: str) -> str:
    m = re.search(rf"^function {re.escape(name)}\s*\(.*?\)\s*$", lua, re.M)
    if not m:
        raise SystemExit(f"Global LuaScript has no function {name}()")
    end = re.search(r"^end\s*$", lua[m.end():], re.M)
    if not end:
        raise SystemExit(f"cannot find end of {name}()")
    return lua[m.end():m.end() + end.start()]


def _lua_table(lua: str, name: str) -> dict[str, str]:
    m = re.search(rf"^{re.escape(name)}\s*=\s*\{{(.*?)^\}}", lua, re.M | re.S)
    if not m:
        raise SystemExit(f"Global LuaScript has no table {name}")
    return dict(re.findall(r'^\s*(\w+)\s*=\s*"([0-9a-f]{6})"', m.group(1), re.M))


def parse_toggle(lua: str):
    body = _func_body(lua, "togglePlayerCount")
    # 2P->4P values are the defaults declared before `if isFourPlayerMode() then`.
    pre = body.split("if isFourPlayerMode() then", 1)[0]
    dists = {k: float(v) for k, v in re.findall(r"local (\w+Distance)\s*=\s*(-?\d+(?:\.\d+)?)", pre)}
    if not dists:
        raise SystemExit("togglePlayerCount(): no *Distance locals found")
    url_m = re.search(r'^playmat_overlay_pantheon\s*=\s*"([^"]+)"', lua, re.M)
    if not url_m:
        raise SystemExit("Global LuaScript has no playmat_overlay_pantheon")

    moves, overlays, tables = [], [], {}
    for raw in body.splitlines():
        line = raw.split("--", 1)[0].strip()
        if not line:
            continue
        m = re.match(r"(moveObjectX|moveObjectXSnap)\((\w+)\.(\w+),\s*(\w+)\)$", line)
        if m:
            fn, tbl, color, var = m.groups()
            if var not in dists:
                raise SystemExit(f"togglePlayerCount(): unknown distance {var!r} in: {line}")
            tables.setdefault(tbl, _lua_table(lua, tbl))
            if color not in tables[tbl]:
                raise SystemExit(f"table {tbl} has no {color}")
            moves.append((tables[tbl][color], dists[var], f"{tbl}.{color}"))
            continue
        m = re.match(r"setPlayuatOverlay\((\w+)\.(\w+),\s*playmat_overlay_url\)$", line)
        if m:
            tbl, color = m.groups()
            tables.setdefault(tbl, _lua_table(lua, tbl))
            overlays.append((tables[tbl][color], f"{tbl}.{color}"))
            continue
        if re.match(r"(moveObject|setPlayuatOverlay|setObjectLock|moveObjectToX)\w*\(", line):
            raise SystemExit(f"togglePlayerCount(): unhandled call form: {line}")
    if not moves:
        raise SystemExit("togglePlayerCount(): no moveObjectX calls found")
    return moves, overlays, url_m.group(1)


def _max_deck_id(o, cur=0):
    if isinstance(o, dict):
        cd = o.get("CustomDeck")
        if isinstance(cd, dict):
            cur = max([cur] + [int(k) for k in cd if k.isdigit()])
        for v in o.values():
            cur = _max_deck_id(v, cur)
    elif isinstance(o, list):
        for v in o:
            cur = _max_deck_id(v, cur)
    return cur


def is_four_player(save: dict, red_mat_guid: str) -> bool:
    for o in save["ObjectStates"]:
        if o.get("GUID") == red_mat_guid:
            return o["Transform"]["posX"] < -10  # same test as Global isFourPlayerMode()
    return True


def derive(save: dict, log=print) -> dict:
    lua = save.get("LuaScript") or ""
    moves, overlays, url = parse_toggle(lua)
    red_mat = _lua_table(lua, "playmats").get("Red")
    if is_four_player(save, red_mat):
        raise SystemExit("input save is already in 4P mode (Red playmat posX < -10); expected the 2P base save")

    out = json.loads(json.dumps(save))  # deep copy, preserves key order
    by_guid: dict[str, list[dict]] = {}
    for o in out["ObjectStates"]:
        by_guid.setdefault(o.get("GUID"), []).append(o)

    def one(guid, label):
        objs = by_guid.get(guid, [])
        if len(objs) != 1:
            raise SystemExit(f"{label} ({guid}): expected 1 top-level object, found {len(objs)}")
        return objs[0]

    for guid, dx, label in moves:
        t = one(guid, label)["Transform"]
        old = t["posX"]
        t["posX"] = _f32(_f32(old) + dx)  # Unity stores float32
        log(f"  move  {label:<32} {guid}  posX {old:g} -> {t['posX']:g}")

    next_id = _max_deck_id(out)
    for guid, label in overlays:
        o = one(guid, label)
        (old_id, deck), = o["CustomDeck"].items()
        next_id += 1
        deck = dict(deck)
        deck["FaceURL"] = url
        o["CustomDeck"] = {str(next_id): deck}
        o["CardID"] = next_id * 100 + int(o["CardID"]) % 100
        log(f"  face  {label:<32} {guid}  CustomDeck {old_id} -> {next_id}, FaceURL -> pantheon overlay")
    return out


def _load(path: str) -> dict:
    if path.lower().endswith(".json"):
        return json.load(open(path, encoding="utf-8-sig"))
    data = open(path, "rb").read()
    tts_bson.validate(data)
    return tts_bson.decode(data)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="store_true",
                    help="derive from INPUT and compare with REFERENCE (a Pantheon .json or .bson) instead of writing")
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("input")
    ap.add_argument("output", help="output JSON, or the reference file with --check")
    a = ap.parse_args(argv)
    log = (lambda *_: None) if a.quiet else print

    base = _load(a.input)
    derived = derive(base, log)
    if a.check:
        ref = _load(a.output)
        for k in tts_bson.HEADER_KEYS:
            if k in derived and k in ref:
                ref[k] = derived[k]
        problems = tts_bson.diff(ref, derived, float32=True, limit=500)
        if problems:
            print(f"DIFFERENCES derived vs {a.output} ({len(problems)}):")
            for p in problems:
                print("  " + p)
            return 1
        print(f"EQUAL: derived 4P == {a.output} (header ignored, float32 compare)")
        return 0
    with open(a.output, "w", encoding="utf-8", newline="\n") as f:
        json.dump(derived, f, indent=2, ensure_ascii=False)
    log(f"wrote {a.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
