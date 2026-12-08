#!/usr/bin/env python3
"""Compare a Periphery JSON scan with the checked-in dead-code baseline.

Usage:
  periphery_baseline.py check  --results scan.json --baseline .periphery-baseline.json [--root DIR]
  periphery_baseline.py update --results scan.json --baseline .periphery-baseline.json [--root DIR]

check   exits 1 and names each unused declaration that is not in the baseline; baseline entries
        that are no longer reported are listed as a warning only, so deleting dead code never
        breaks the check.
update  rewrites the baseline from the scan (sorted, repo-relative paths, no line numbers).

Exit codes: 0 no new dead code, 1 new dead code, 2 unreadable or malformed scan or baseline
(fails closed: a scan that is not a JSON list of result objects never counts as clean).

A declaration is matched by its USR (Periphery's "ids"), which survives line moves and edits to
the declaration's body. Results without ids (unused imports) match on file, kind, name and hint.
"""

import argparse
import json
import sys
from pathlib import Path

BASELINE_VERSION = 1
UPDATE_COMMAND = "Scripts/check-deadcode.sh --update-baseline"


def relative_path(location: str, root: str) -> tuple[str, str]:
    """Split Periphery's "path:line:column" into a repo-relative path and the line."""
    path, line = location, ""
    parts = location.rsplit(":", 2)
    if len(parts) == 3 and parts[1].isdigit() and parts[2].isdigit():
        path, line = parts[0], parts[1]
    root = root.rstrip("/") + "/" if root else ""
    if root and path.startswith(root):
        path = path[len(root):]
    return path, line


def normalise(results: list[dict], root: str) -> list[dict]:
    """Reduce raw scan results to stable entries, one per declaration."""
    entries = {}
    for result in results:
        path, line = relative_path(result.get("location", ""), root)
        entry = {
            "file": path,
            "kind": result.get("kind", ""),
            "name": result.get("name") or "",
            "hint": ",".join(result.get("hints") or []),
            "usrs": sorted(set(result.get("ids") or [])),
            "line": line,
        }
        entries.setdefault(key(entry), entry)
    return sorted(entries.values(), key=lambda e: (e["file"], e["kind"], e["name"], key(e)))


def key(entry: dict) -> str:
    if entry["usrs"]:
        return "usr:" + "|".join(entry["usrs"])
    return "decl:" + "|".join([entry["file"], entry["kind"], entry["name"], entry["hint"]])


class InputError(Exception):
    """The scan or baseline file cannot be trusted; the check must not pass."""


def read_json(path: Path, what: str):
    try:
        return json.loads(path.read_text())
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise InputError(f"{what} {path} is not readable JSON: {error}") from error


def load_results(path: Path) -> list[dict]:
    data = read_json(path, "scan results")
    if not isinstance(data, list):
        raise InputError(f"scan results {path} must be a JSON list of results, "
                         f"got {type(data).__name__}")
    for index, item in enumerate(data):
        if not isinstance(item, dict):
            raise InputError(f"scan results {path}: item {index} must be an object, "
                             f"got {type(item).__name__}")
    return data


def load_baseline(path: Path) -> list[dict]:
    if not path.exists():
        return []
    data = read_json(path, "baseline")
    if not isinstance(data, dict):
        raise InputError(f"baseline {path} must be a JSON object, got {type(data).__name__}")
    if data.get("version") != BASELINE_VERSION:
        raise InputError(f"baseline {path}: unsupported version {data.get('version')!r}")
    entries = data.get("entries")
    if not isinstance(entries, list):
        raise InputError(f"baseline {path}: \"entries\" must be a list")
    for index, entry in enumerate(entries):
        if not (isinstance(entry, dict) and isinstance(entry.get("usrs"), list)
                and all(isinstance(entry.get(k), str) for k in ("file", "kind", "name", "hint"))):
            raise InputError(f"baseline {path}: entry {index} must be an object with file, kind, "
                             f"name, hint and a usrs list")
    return entries


def is_baselined(entry: dict, usrs: set[str], decl_keys: set[str]) -> bool:
    if entry["usrs"]:
        return any(usr in usrs for usr in entry["usrs"])
    return key(entry) in decl_keys


def describe(entry: dict) -> str:
    where = f"{entry['file']}:{entry['line']}" if entry.get("line") else entry["file"]
    hint = entry["hint"] or "unused"
    return f"{where}: {entry['kind']} {entry['name']} ({hint})"


def check(entries: list[dict], baseline: list[dict], baseline_path: str) -> int:
    usrs = {usr for b in baseline for usr in b["usrs"]}
    decl_keys = {key(b) for b in baseline if not b["usrs"]}
    new = [e for e in entries if not is_baselined(e, usrs, decl_keys)]

    current_usrs = {usr for e in entries for usr in e["usrs"]}
    current_decls = {key(e) for e in entries if not e["usrs"]}
    stale = [
        b for b in baseline
        if not (any(u in current_usrs for u in b["usrs"]) if b["usrs"] else key(b) in current_decls)
    ]

    if stale:
        print(f"warning: {len(stale)} baseline entr{'y is' if len(stale) == 1 else 'ies are'} "
              f"no longer reported (deleted or now used); drop them with {UPDATE_COMMAND}:")
        for b in stale:
            print(f"  {describe(b)}")

    if not new:
        print(f"dead code: 0 new unused declarations ({len(entries)} reported, "
              f"{len(entries) - len(new)} in {baseline_path})")
        return 0

    print(f"error: dead code: {len(new)} new unused declaration"
          f"{'' if len(new) == 1 else 's'} not in {baseline_path}:")
    for e in new:
        print(f"  {describe(e)}")
    print("Fix one of these ways:")
    print("  1. Delete the unused code (preferred).")
    print("  2. If it is reached dynamically (selector, KVC, reflection, Interface Builder), add")
    print("     `// periphery:ignore - <reason>` above it, or a narrow retain rule in .periphery.yml.")
    print(f"  3. To defer it on purpose, run {UPDATE_COMMAND} and commit {baseline_path}.")
    return 1


def update(entries: list[dict], baseline_path: Path) -> int:
    stored = [{k: v for k, v in e.items() if k != "line"} for e in entries]
    data = {"version": BASELINE_VERSION, "entries": stored}
    baseline_path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    print(f"dead code: wrote {len(stored)} baseline entries to {baseline_path}")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("mode", choices=["check", "update"])
    parser.add_argument("--results", required=True, type=Path)
    parser.add_argument("--baseline", required=True, type=Path)
    parser.add_argument("--root", default="", help="prefix stripped from result paths")
    args = parser.parse_args(argv)

    try:
        entries = normalise(load_results(args.results), args.root)
        if args.mode == "update":
            return update(entries, args.baseline)
        return check(entries, load_baseline(args.baseline), str(args.baseline))
    except InputError as error:
        print(f"error: periphery-results-invalid: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
