#!/usr/bin/env python3
"""Extract / pack Tabletop Simulator save scripts to and from a GUID-keyed ``src/`` tree.

This file is vendored (copied verbatim) into each mod repo that uses it. Keep the
copies identical; repo-specific settings live in ``tools/pipeline.json``.

Layout produced by ``extract``::

    src/manifest.json                              # maps files <-> save JSON locations
    src/global/LuaScript.lua                       # Global script
    src/global/XmlUI.xml                           # Global UI
    src/objects/<guid>-<slug>/LuaScript.lua        # top-level object
    src/objects/<bagguid>.<guid>-<slug>/...        # object inside a bag/deck (GUID chain)

Commands (run from anywhere; paths default to the repo this file lives in)::

    python tools/tts_pipeline.py extract          # save JSON  -> src/
    python tools/tts_pipeline.py pack             # src/       -> save JSON
    python tools/tts_pipeline.py pack --check     # CI: exit 1 if save JSON != pack(src/)
    python tools/tts_pipeline.py context          # build/context/*.md|json for humans/AI

Line endings: files in ``src/`` are always LF. Many scripts in existing saves contain
CRLF (TTS's editor writes it). ``extract`` records where CRLFs were in the manifest so
that ``pack`` reproduces untouched scripts byte-for-byte; a script that was edited is
packed with plain LF. ``pack --normalize-eol`` drops all recorded CRLFs.

Safety: the manifest stores the SHA-256 of each script as of the last extract/pack.
``pack`` refuses to overwrite a script that changed in the save JSON since then (for
example, edited in TTS and saved via the symlink) and ``extract`` refuses to overwrite
``src/`` files with unpacked edits. Use ``--force`` to override either.

Only the Python standard library is used (Python 3.9+).
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import re
import sys
from collections import Counter
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Tuple

TOOL_VERSION = 2
REPO_ROOT = Path(__file__).resolve().parents[1]
CONFIG_PATH = Path(__file__).resolve().with_name("pipeline.json")
DEFAULT_FIELDS = {"LuaScript": ".lua", "XmlUI": ".xml"}


class PipelineError(Exception):
    pass


# --------------------------------------------------------------------------- utils

def sha256(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def read_text(path: Path) -> str:
    with path.open("r", encoding="utf-8", newline="") as handle:
        return handle.read()


def write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as handle:
        handle.write(text)


def dump_json(data: Any) -> str:
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def slugify(value: str) -> str:
    cleaned = re.sub(r"[^a-zA-Z0-9]+", "-", value).strip("-").lower()
    return cleaned[:48].strip("-") or "object"


def to_lf(text: str) -> str:
    return text.replace("\r\n", "\n")


def split_eol(text: str) -> Tuple[str, Any]:
    """Return (lf_text, crlf_spec). crlf_spec is None, "all" or [[first, last], ...]
    (inclusive 0-based indices of lines whose terminator was CRLF)."""
    lines = text.split("\n")
    terminated = len(lines) - 1
    crlf_idx = [i for i in range(terminated) if lines[i].endswith("\r")]
    if not crlf_idx:
        return text, None
    for i in crlf_idx:
        lines[i] = lines[i][:-1]
    lf_text = "\n".join(lines)
    if len(crlf_idx) == terminated:
        return lf_text, "all"
    ranges: List[List[int]] = []
    for i in crlf_idx:
        if ranges and ranges[-1][1] == i - 1:
            ranges[-1][1] = i
        else:
            ranges.append([i, i])
    return lf_text, ranges


def join_eol(lf_text: str, spec: Any) -> str:
    if not spec:
        return lf_text
    lines = lf_text.split("\n")
    terminated = len(lines) - 1
    if spec == "all":
        return "\r\n".join(lines)
    crlf = set()
    for first, last in spec:
        crlf.update(range(first, last + 1))
    out = []
    for i, line in enumerate(lines):
        out.append(line)
        if i < terminated:
            out.append("\r\n" if i in crlf else "\n")
    return "".join(out)


# --------------------------------------------------------------------------- config

def load_config(args: argparse.Namespace) -> Dict[str, Any]:
    config: Dict[str, Any] = {}
    if CONFIG_PATH.exists():
        config = json.loads(read_text(CONFIG_PATH))
    root = Path(args.root).resolve() if getattr(args, "root", None) else REPO_ROOT
    save = getattr(args, "save", None) or config.get("save")
    if not save:
        raise PipelineError(f"No save configured: pass --save or set 'save' in {CONFIG_PATH}")
    src = getattr(args, "src", None) or config.get("src", "src")
    return {
        "root": root,
        "save": (root / save).resolve(),
        "src": (root / src).resolve(),
        "fields": config.get("fields", DEFAULT_FIELDS),
        "clear_vector_lines": bool(config.get("clear_vector_lines", True)),
        "build": (root / config.get("build", "build")).resolve(),
    }


def load_save(path: Path) -> Tuple[str, Dict[str, Any]]:
    if not path.exists():
        raise PipelineError(f"Save JSON not found: {path}")
    raw = read_text(path)
    return raw, json.loads(raw)


# --------------------------------------------------------------------------- save walking

def walk(save: Dict[str, Any]) -> Iterator[Tuple[List[str], Dict[str, Any], str]]:
    """Yield (guid_chain, object, location) for every object, including contained ones.

    Objects inside alternate ``States`` are yielded with location 'states' so callers
    can refuse them (they are not addressable by GUID chain)."""

    def rec(obj: Dict[str, Any], chain: List[str], location: str):
        yield chain, obj, location
        for child in obj.get("ContainedObjects") or []:
            yield from rec(child, chain + [str(child.get("GUID", ""))], location)
        for state in (obj.get("States") or {}).values():
            yield from rec(state, chain + [str(state.get("GUID", ""))], "states")

    for obj in save.get("ObjectStates") or []:
        yield from rec(obj, [str(obj.get("GUID", ""))], "objects")


def resolve(save: Dict[str, Any], chain: List[str]) -> Dict[str, Any]:
    if not chain:
        return save
    container = save.get("ObjectStates") or []
    obj: Optional[Dict[str, Any]] = None
    for depth, guid in enumerate(chain):
        hits = [o for o in container if str(o.get("GUID", "")) == guid]
        where = "top level" if depth == 0 else f"inside {'.'.join(chain[:depth])}"
        if not hits:
            raise PipelineError(f"Object {'.'.join(chain)}: GUID {guid} not found at {where}")
        if len(hits) > 1:
            raise PipelineError(
                f"Object {'.'.join(chain)}: GUID {guid} is ambiguous at {where} "
                f"({len(hits)} objects). Give the objects unique GUIDs in TTS."
            )
        obj = hits[0]
        container = obj.get("ContainedObjects") or []
    assert obj is not None
    return obj


def scripted_locations(save: Dict[str, Any], fields: Dict[str, str]) -> List[Tuple[List[str], str, str, Dict[str, Any]]]:
    """All non-empty script fields in the save: (chain, field, location, object)."""
    found = []
    for field in fields:
        if save.get(field):
            found.append(([], field, "global", save))
    for chain, obj, location in walk(save):
        for field in fields:
            if obj.get(field):
                found.append((chain, field, location, obj))
    return found


def entry_key(entry: Dict[str, Any]) -> Tuple[str, str]:
    return ".".join(entry["guid_path"]), entry["field"]


# --------------------------------------------------------------------------- manifest

def manifest_path(cfg: Dict[str, Any]) -> Path:
    return cfg["src"] / "manifest.json"


def load_manifest(cfg: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    path = manifest_path(cfg)
    if not path.exists():
        return None
    return json.loads(read_text(path))


def relpath(path: Path, root: Path) -> str:
    try:
        return path.relative_to(root).as_posix()
    except ValueError:
        return str(path)


# --------------------------------------------------------------------------- extract

def build_entries(save: Dict[str, Any], fields: Dict[str, str]) -> List[Dict[str, Any]]:
    entries = []
    seen: Counter = Counter()
    for chain, field, location, obj in scripted_locations(save, fields):
        if location == "states":
            raise PipelineError(
                f"Object {'.'.join(chain)} has a {field} inside an alternate state (States). "
                "This layout cannot address it; move the script to the active state."
            )
        seen[(".".join(chain), field)] += 1
        if chain:
            label = slugify(str(obj.get("Nickname") or obj.get("Name") or "object"))
            rel = f"objects/{'.'.join(chain)}-{label}/{field}{fields[field]}"
        else:
            rel = f"global/{field}{fields[field]}"
        entry = {"file": rel, "guid_path": chain, "field": field}
        if chain:
            entry["name"] = str(obj.get("Name", ""))
            entry["nickname"] = str(obj.get("Nickname", ""))
        entries.append(entry)
    dupes = [k for k, n in seen.items() if n > 1]
    if dupes:
        raise PipelineError(
            "Duplicate GUID chains with scripts (give these objects unique GUIDs in TTS): "
            + ", ".join(f"{k[0]}:{k[1]}" for k in dupes)
        )
    return entries


def src_files(src: Path) -> List[Path]:
    out = []
    for sub in ("global", "objects"):
        base = src / sub
        if base.exists():
            out.extend(p for p in base.rglob("*") if p.is_file())
    return sorted(out)


def command_extract(args: argparse.Namespace) -> int:
    cfg = load_config(args)
    _, save = load_save(cfg["save"])
    old = load_manifest(cfg)
    if old and not args.force:
        dirty = []
        for entry in old.get("entries", []):
            path = cfg["src"] / entry["file"]
            if path.exists() and sha256(to_lf(read_text(path))) != entry.get("sha256"):
                dirty.append(entry["file"])
        if dirty:
            raise PipelineError(
                "src/ has edits that were never packed; extract would overwrite them:\n  "
                + "\n  ".join(dirty)
                + "\nRun `pack` first, or `extract --force` to discard them."
            )

    entries = build_entries(save, cfg["fields"])
    for path in src_files(cfg["src"]):
        path.unlink()
    for sub in ("global", "objects"):
        base = cfg["src"] / sub
        if base.exists():
            for d in sorted((p for p in base.rglob("*") if p.is_dir()), reverse=True):
                if not any(d.iterdir()):
                    d.rmdir()

    for entry in entries:
        obj = resolve(save, entry["guid_path"])
        lf_text, spec = split_eol(str(obj.get(entry["field"]) or ""))
        write_text(cfg["src"] / entry["file"], lf_text)
        entry["sha256"] = sha256(lf_text)
        if spec:
            entry["crlf"] = spec

    manifest = {
        "schema_version": TOOL_VERSION,
        "save": relpath(cfg["save"], cfg["root"]),
        "note": "Generated by tools/tts_pipeline.py. Do not edit by hand; run extract/pack.",
        "entries": entries,
    }
    write_text(manifest_path(cfg), dump_json(manifest))
    print(f"Extracted {len(entries)} script fields from {relpath(cfg['save'], cfg['root'])} "
          f"into {relpath(cfg['src'], cfg['root'])}/")
    return 0


# --------------------------------------------------------------------------- pack

def plan_pack(cfg: Dict[str, Any], force: bool, normalize_eol: bool):
    raw, save = load_save(cfg["save"])
    manifest = load_manifest(cfg)
    if manifest is None:
        raise PipelineError(f"No manifest at {manifest_path(cfg)}; run extract first.")
    errors: List[str] = []
    changed: List[str] = []
    new_entries = []
    listed = set()

    for entry in manifest["entries"]:
        listed.add(entry["file"])
        path = cfg["src"] / entry["file"]
        if not path.exists():
            errors.append(f"missing file {entry['file']} (listed in manifest)")
            continue
        try:
            obj = resolve(save, entry["guid_path"])
        except PipelineError as exc:
            errors.append(str(exc))
            continue
        file_lf = to_lf(read_text(path))
        current = str(obj.get(entry["field"]) or "")
        sha_file = sha256(file_lf)
        sha_save = sha256(to_lf(current))
        recorded = entry.get("sha256")
        if sha_save != recorded and sha_save != sha_file and not force:
            if sha_file == recorded:
                errors.append(
                    f"{entry['file']}: the save JSON has a newer version of this script than src/ "
                    "(edited in TTS or by hand?). Run `extract` to pull it into src/, or "
                    "`pack --force` to overwrite it."
                )
            else:
                errors.append(
                    f"{entry['file']}: changed in BOTH src/ and the save JSON since the last "
                    "extract/pack. Merge by hand, then `pack --force`."
                )
            continue
        spec = entry.get("crlf")
        keep_crlf = bool(spec) and sha_file == recorded and not normalize_eol
        output = join_eol(file_lf, spec) if keep_crlf else file_lf
        if output != current:
            changed.append(entry["file"])
        obj[entry["field"]] = output
        new_entry = {k: v for k, v in entry.items() if k not in ("sha256", "crlf")}
        new_entry["sha256"] = sha_file
        if keep_crlf:
            new_entry["crlf"] = spec
        new_entries.append(new_entry)

    for path in src_files(cfg["src"]):
        rel = path.relative_to(cfg["src"]).as_posix()
        if rel not in listed:
            errors.append(
                f"{rel} is not in src/manifest.json, so it would never be packed. New scripted "
                "objects must be created in TTS, saved, then `extract`ed."
            )

    known = {(".".join(e["guid_path"]), e["field"]) for e in manifest["entries"]}
    for chain, field, location, _ in scripted_locations(save, cfg["fields"]):
        if (".".join(chain), field) not in known:
            label = ".".join(chain) or "global"
            errors.append(
                f"save JSON has a {field} on {label} that is not in src/ "
                "(added in TTS?). Run `extract` to pick it up."
            )

    if cfg["clear_vector_lines"] and save.get("VectorLines"):
        save["VectorLines"] = []  # drop lines drawn in TTS; an absent key stays absent
    new_manifest = dict(manifest)
    new_manifest["schema_version"] = TOOL_VERSION
    new_manifest["entries"] = new_entries
    return raw, save, manifest, new_manifest, errors, changed


def command_pack(args: argparse.Namespace) -> int:
    cfg = load_config(args)
    raw, save, manifest, new_manifest, errors, changed = plan_pack(cfg, args.force, args.normalize_eol)
    save_rel = relpath(cfg["save"], cfg["root"])
    if errors:
        print("pack: problems found:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    out_text = dump_json(save)
    manifest_text = dump_json(new_manifest)
    manifest_current = read_text(manifest_path(cfg))

    if args.check:
        ok = True
        if changed:
            ok = False
            print(f"pack --check: {save_rel} is out of date with src/ for:", file=sys.stderr)
            for rel in changed:
                print(f"  - {rel}", file=sys.stderr)
        elif out_text != raw:
            ok = False
            print(
                f"pack --check: {save_rel} is not in canonical pack format "
                "(saved by TTS or edited by hand).",
                file=sys.stderr,
            )
        if manifest_text != manifest_current:
            ok = False
            print("pack --check: src/manifest.json is out of date.", file=sys.stderr)
        if not ok:
            print("Fix: run `python tools/tts_pipeline.py pack` and commit the result.", file=sys.stderr)
            return 1
        print(f"pack --check: OK ({len(new_manifest['entries'])} script fields, {save_rel} up to date)")
        return 0

    output = Path(args.output).resolve() if args.output else cfg["save"]
    write_text(output, out_text)
    if output == cfg["save"]:
        write_text(manifest_path(cfg), manifest_text)
    print(f"Packed {len(new_manifest['entries'])} script fields into {relpath(output, cfg['root'])} "
          f"({len(changed)} changed)")
    for rel in changed:
        print(f"  ~ {rel}")
    return 0


# --------------------------------------------------------------------------- context

def lua_symbols(text: str) -> Dict[str, List[str]]:
    defs = set(re.findall(r"^\s*function\s+([A-Za-z_][\w\.:]*)\s*\(", text, flags=re.M))
    locals_ = set(re.findall(r"^\s*local\s+function\s+([A-Za-z_]\w*)\s*\(", text, flags=re.M))
    return {
        "functions": sorted(defs),
        "local_functions": sorted(locals_),
        "global_calls": sorted(set(re.findall(r"Global\.call\s*\(\s*['\"]([^'\"]+)['\"]", text))),
        "global_get_vars": sorted(set(re.findall(r"Global\.getVar\s*\(\s*['\"]([^'\"]+)['\"]", text))),
        "guid_refs": sorted(set(re.findall(r"getObjectFromGUID\s*\(\s*['\"]([0-9a-fA-F]{6})['\"]", text))),
    }


def command_context(args: argparse.Namespace) -> int:
    cfg = load_config(args)
    _, save = load_save(cfg["save"])
    manifest = load_manifest(cfg)
    if manifest is None:
        raise PipelineError("No manifest; run extract first.")
    rows = []
    global_defs: set = set()
    all_calls: set = set()
    all_refs: set = set()
    all_guids = {".".join(c).split(".")[-1] for c, _, _ in walk(save)}
    for entry in manifest["entries"]:
        text = read_text(cfg["src"] / entry["file"])
        sym = lua_symbols(text) if entry["field"] == "LuaScript" else {}
        if not entry["guid_path"] and entry["field"] == "LuaScript":
            global_defs.update(sym.get("functions", []))
        all_calls.update(sym.get("global_calls", []))
        all_refs.update(sym.get("guid_refs", []))
        rows.append({
            "file": "src/" + entry["file"],
            "guid": ".".join(entry["guid_path"]) or "global",
            "name": entry.get("name", ""),
            "nickname": entry.get("nickname", ""),
            "field": entry["field"],
            "length": len(text),
            "lines": text.count("\n") + 1,
            **sym,
        })
    calls = {
        "generated_at": dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat(),
        "global_function_defs": sorted(global_defs),
        "unresolved_global_calls": sorted(c for c in all_calls if c not in global_defs),
        "unresolved_guid_refs": sorted(g for g in all_refs if g not in all_guids),
        "scripts": rows,
    }
    out = cfg["build"] / "context"
    write_text(out / "CALLS.json", dump_json(calls))
    lines = [
        f"# TTS context: {save.get('SaveName', '')}",
        "",
        f"- Save: `{relpath(cfg['save'], cfg['root'])}` (TTS {save.get('VersionNumber', '')})",
        f"- ObjectStates: {len(save.get('ObjectStates') or [])}; script fields: {len(rows)}",
        f"- Unresolved Global.call names: {', '.join(calls['unresolved_global_calls']) or 'none'}",
        f"- Unresolved GUID refs: {', '.join(calls['unresolved_guid_refs']) or 'none'}",
        "",
        "| Lines | GUID | Nickname | Field | File |",
        "| ---: | --- | --- | --- | --- |",
    ]
    for row in sorted(rows, key=lambda r: r["length"], reverse=True):
        nick = (row["nickname"] or row["name"]).replace("|", "\\|")
        lines.append(f"| {row['lines']} | {row['guid']} | {nick} | {row['field']} | {row['file']} |")
    write_text(out / "CONTEXT.md", "\n".join(lines) + "\n")
    print(f"Context written to {relpath(out, cfg['root'])}/")
    return 0


# --------------------------------------------------------------------------- cli

def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", help="Repo root (default: parent of tools/).")
    parser.add_argument("--save", help="Save JSON path relative to root (default from tools/pipeline.json).")
    parser.add_argument("--src", help="src directory relative to root (default: src).")
    sub = parser.add_subparsers(dest="command", required=True)

    ext = sub.add_parser("extract", help="Save JSON -> src/ (overwrites src/global and src/objects).")
    ext.add_argument("--force", action="store_true", help="Discard unpacked edits in src/.")
    ext.set_defaults(func=command_extract)

    pack = sub.add_parser("pack", help="src/ -> save JSON.")
    pack.add_argument("--check", action="store_true", help="Do not write; exit 1 if the save is out of date.")
    pack.add_argument("--force", action="store_true", help="Overwrite scripts that changed in the save JSON.")
    pack.add_argument("--normalize-eol", action="store_true", help="Write every script with LF line endings.")
    pack.add_argument("--output", help="Write the packed save somewhere else (manifest is not updated).")
    pack.set_defaults(func=command_pack)

    check = sub.add_parser("check", help="Alias for `pack --check`.")
    check.set_defaults(func=command_pack, check=True, force=False, normalize_eol=False, output=None)

    ctx = sub.add_parser("context", help="Write build/context/{CONTEXT.md,CALLS.json}.")
    ctx.set_defaults(func=command_context)
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return int(args.func(args))
    except PipelineError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
