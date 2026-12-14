#!/usr/bin/env python3
"""JSON <-> BSON for Tabletop Simulator Workshop uploads.

TTS publishes a save to the Workshop as a single legacy Steam UGC file named
"WorkshopUpload". Its content is the save object serialised as BSON. On upload
TTS overwrites SaveName (with the Workshop title), EpochTime and Date. This
module reproduces that so a packed save JSON can be published without TTS.

Commands:
  encode  <save.json> <out.bson> [--save-name NAME] [--stamp | --epoch N]
  decode  <in.bson> <out.json>
  compare <save.json> <in.bson> [--ignore-header] [--float32]
  types   <in.bson>

Type mapping (matches what TTS emits, verified against item 3606647746):
  bool -> 0x08, int -> 0x10 int32 (0x12 int64 if it overflows, and always
  for INT64_KEYS such as OwnerSteamID),
  float -> 0x01 double, str -> 0x02, null -> 0x0A, dict -> 0x03, list -> 0x04.
Key order is preserved.
"""
from __future__ import annotations

import argparse
import datetime as _dt
import json
import struct
import sys
from typing import Any

HEADER_KEYS = ("SaveName", "EpochTime", "Date")
# Keys TTS declares as 64-bit (C# ulong/long) and always writes as BSON int64,
# whatever the value. Seen in live uploads: AttachedDecals[].OwnerSteamID.
INT64_KEYS = frozenset({"OwnerSteamID"})


# ---------------------------------------------------------------- encode
def _enc_doc(obj: Any, is_array: bool = False) -> bytes:
    items = enumerate(obj) if is_array else obj.items()
    body = bytearray()
    for k, v in items:
        key = str(k).encode("utf-8")
        if b"\x00" in key:
            raise ValueError(f"NUL in key {k!r}")
        key += b"\x00"
        if isinstance(v, bool):
            body += b"\x08" + key + (b"\x01" if v else b"\x00")
        elif isinstance(v, int):
            if not is_array and k in INT64_KEYS and -(2**63) <= v < 2**64:
                body += b"\x12" + key + struct.pack("<Q" if v >= 2**63 else "<q", v)
            elif -(2**31) <= v < 2**31:
                body += b"\x10" + key + struct.pack("<i", v)
            elif -(2**63) <= v < 2**63:
                body += b"\x12" + key + struct.pack("<q", v)
            else:
                raise OverflowError(f"int out of int64 range at key {k!r}")
        elif isinstance(v, float):
            body += b"\x01" + key + struct.pack("<d", v)
        elif isinstance(v, str):
            s = v.encode("utf-8") + b"\x00"
            body += b"\x02" + key + struct.pack("<i", len(s)) + s
        elif v is None:
            body += b"\x0A" + key
        elif isinstance(v, dict):
            body += b"\x03" + key + _enc_doc(v)
        elif isinstance(v, list):
            body += b"\x04" + key + _enc_doc(v, True)
        else:
            raise TypeError(f"unsupported type {type(v).__name__} at key {k!r}")
    return struct.pack("<i", len(body) + 5) + bytes(body) + b"\x00"


def tts_date(now: _dt.datetime) -> str:
    """TTS 'Date' format, e.g. '10/12/2026 9:44:21 AM' (local time)."""
    hour12 = now.hour % 12 or 12
    ampm = "AM" if now.hour < 12 else "PM"
    return f"{now.month}/{now.day}/{now.year} {hour12}:{now.minute:02d}:{now.second:02d} {ampm}"


def stamp_header(save: dict, save_name: str | None, epoch: int | None) -> dict:
    """Return a copy of save with SaveName/EpochTime/Date set like TTS does.
    Keys keep their original position. In all three live uploads checked
    (Riftbound 3606647746, GA 3430736587/3429965513) SaveName == GameMode,
    so that is the default when save_name is None."""
    out = dict(save)
    out["SaveName"] = save_name if save_name is not None else save.get("GameMode", save.get("SaveName", ""))
    if epoch is not None:
        out["EpochTime"] = int(epoch)
        out["Date"] = tts_date(_dt.datetime.fromtimestamp(int(epoch)))
    return out


def encode(save: dict) -> bytes:
    if not isinstance(save, dict):
        raise TypeError("save root must be a JSON object")
    data = _enc_doc(save)
    validate(data)
    return data


# ---------------------------------------------------------------- decode
def decode(d: bytes, pos: int = 0, is_array: bool = False):
    n = struct.unpack_from("<i", d, pos)[0]
    end = pos + n - 1
    if d[end] != 0:
        raise ValueError(f"document at {pos} not NUL-terminated")
    pos += 4
    out: Any = [] if is_array else {}
    while pos < end:
        t = d[pos]
        pos += 1
        k_end = d.index(b"\x00", pos)
        k = d[pos:k_end].decode("utf-8")
        pos = k_end + 1
        if t == 0x01:
            v = struct.unpack_from("<d", d, pos)[0]; pos += 8
        elif t == 0x02:
            L = struct.unpack_from("<i", d, pos)[0]
            v = d[pos + 4:pos + 4 + L - 1].decode("utf-8"); pos += 4 + L
        elif t in (0x03, 0x04):
            L = struct.unpack_from("<i", d, pos)[0]
            v = decode(d, pos, t == 0x04); pos += L
        elif t == 0x08:
            v = d[pos] == 1; pos += 1
        elif t == 0x10:
            v = struct.unpack_from("<i", d, pos)[0]; pos += 4
        elif t == 0x12:
            v = struct.unpack_from("<q", d, pos)[0]; pos += 8
        elif t == 0x0A:
            v = None
        else:
            raise ValueError(f"unsupported BSON type {t:#x} at {pos}")
        if is_array:
            out.append(v)
        else:
            out[k] = v
    if pos != end:
        raise ValueError(f"document overrun at {pos} (end {end})")
    return out


def validate(data: bytes) -> None:
    """Structural check: root length == file length, everything decodes."""
    if len(data) < 5:
        raise ValueError("too short for BSON")
    n = struct.unpack_from("<i", data, 0)[0]
    if n != len(data):
        raise ValueError(f"BSON length header {n} != byte length {len(data)}")
    root = decode(data)
    if not isinstance(root, dict) or "ObjectStates" not in root:
        raise ValueError("decoded root has no ObjectStates; not a TTS save")


def type_stats(d: bytes, pos: int = 0, stats=None):
    stats = {} if stats is None else stats
    n = struct.unpack_from("<i", d, pos)[0]
    end = pos + n - 1
    pos += 4
    while pos < end:
        t = d[pos]; pos += 1
        pos = d.index(b"\x00", pos) + 1
        stats[t] = stats.get(t, 0) + 1
        if t == 0x01: pos += 8
        elif t == 0x02: pos += 4 + struct.unpack_from("<i", d, pos)[0]
        elif t in (0x03, 0x04):
            sub = struct.unpack_from("<i", d, pos)[0]; type_stats(d, pos, stats); pos += sub
        elif t == 0x08: pos += 1
        elif t in (0x09, 0x12): pos += 8
        elif t == 0x10: pos += 4
        elif t == 0x0A: pass
        else: raise ValueError(f"type {t:#x}")
    return stats


# ---------------------------------------------------------------- compare
def _f32(x: float) -> float:
    return struct.unpack("<f", struct.pack("<f", x))[0]


def diff(a: Any, b: Any, path: str = "$", float32: bool = False, out=None, limit: int = 50):
    """Strict structural diff: key order, types (bool/int/float distinct), values."""
    out = [] if out is None else out
    if len(out) >= limit:
        return out
    ta, tb = type(a), type(b)
    if ta is not tb:
        out.append(f"{path}: type {ta.__name__} != {tb.__name__}")
    elif isinstance(a, dict):
        if list(a.keys()) != list(b.keys()):
            sa, sb = set(a), set(b)
            if sa != sb:
                out.append(f"{path}: keys only-left={sorted(sa - sb)[:5]} only-right={sorted(sb - sa)[:5]}")
            else:
                out.append(f"{path}: key order differs")
        for k in a:
            if k in b:
                diff(a[k], b[k], f"{path}.{k}", float32, out, limit)
    elif isinstance(a, list):
        if len(a) != len(b):
            out.append(f"{path}: len {len(a)} != {len(b)}")
        for i, (x, y) in enumerate(zip(a, b)):
            diff(x, y, f"{path}[{i}]", float32, out, limit)
    elif isinstance(a, float):
        if not (a == b or (float32 and _f32(a) == _f32(b)) or (a != a and b != b)):
            out.append(f"{path}: {a!r} != {b!r}")
    elif a != b:
        out.append(f"{path}: {str(a)[:60]!r} != {str(b)[:60]!r}")
    return out


# ---------------------------------------------------------------- cli
def _load_json(path: str) -> dict:
    with open(path, encoding="utf-8-sig") as f:
        return json.load(f)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    e = sub.add_parser("encode", help="save JSON -> WorkshopUpload BSON")
    e.add_argument("json"); e.add_argument("out")
    e.add_argument("--save-name", help="set SaveName (default: the save's GameMode, as TTS uploads do)")
    g = e.add_mutually_exclusive_group()
    g.add_argument("--stamp", action="store_true", help="set EpochTime/Date to now")
    g.add_argument("--epoch", type=int, help="set EpochTime/Date to this unix time")

    d = sub.add_parser("decode", help="BSON -> JSON (indent=2)")
    d.add_argument("bson"); d.add_argument("out")

    c = sub.add_parser("compare", help="semantic compare of a save JSON with a BSON file")
    c.add_argument("json"); c.add_argument("bson")
    c.add_argument("--ignore-header", action="store_true", help="ignore SaveName/EpochTime/Date")
    c.add_argument("--float32", action="store_true", help="treat floats equal if equal as float32 (TTS-made uploads)")

    t = sub.add_parser("types", help="count BSON element types")
    t.add_argument("bson")

    a = ap.parse_args(argv)

    if a.cmd == "encode":
        save = _load_json(a.json)
        epoch = int(_dt.datetime.now().timestamp()) if a.stamp else a.epoch
        save = stamp_header(save, a.save_name, epoch)
        data = encode(save)
        with open(a.out, "wb") as f:
            f.write(data)
        print(f"wrote {a.out} ({len(data)} bytes) SaveName={save.get('SaveName')!r} "
              f"EpochTime={save.get('EpochTime')} Date={save.get('Date')!r}")
        return 0

    if a.cmd == "decode":
        data = open(a.bson, "rb").read()
        validate(data)
        with open(a.out, "w", encoding="utf-8", newline="\n") as f:
            json.dump(decode(data), f, indent=2, ensure_ascii=False)
        print(f"wrote {a.out}")
        return 0

    if a.cmd == "compare":
        left = _load_json(a.json)
        data = open(a.bson, "rb").read()
        validate(data)
        right = decode(data)
        if a.ignore_header:
            for k in HEADER_KEYS:
                if k in left and k in right:
                    right[k] = left[k]
        problems = diff(left, right, float32=a.float32)
        if problems:
            print(f"DIFFERENT ({len(problems)} shown):")
            for p in problems:
                print("  " + p)
            return 1
        print(f"EQUAL: {a.json} == {a.bson} (objects={len(left.get('ObjectStates', []))}"
              f"{', header ignored' if a.ignore_header else ''})")
        return 0

    if a.cmd == "types":
        print({hex(k): v for k, v in sorted(type_stats(open(a.bson, "rb").read()).items())})
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
