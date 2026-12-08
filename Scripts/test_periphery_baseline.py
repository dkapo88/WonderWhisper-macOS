#!/usr/bin/env python3
"""Self-check for periphery_baseline.py. Run: python3 Scripts/test_periphery_baseline.py

Guards the dead-code gate: new unused code must fail, baselined code must pass even after it
moves, and code removed from the baseline must only warn.
"""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).with_name("periphery_baseline.py")
ROOT = "/Users/runner/work/WonderWhisper"


def result(name: str, usr: str, line: int, path: str = "WonderWhisper/Foo.swift") -> dict:
    return {
        "kind": "function.method.instance",
        "name": name,
        "ids": [usr] if usr else [],
        "hints": ["unused"],
        "location": f"{ROOT}/{path}:{line}:5",
    }


def run(work: Path, mode: str, results: list[dict]) -> subprocess.CompletedProcess:
    scan = work / "scan.json"
    scan.write_text(json.dumps(results))
    return subprocess.run(
        [sys.executable, str(SCRIPT), mode, "--results", str(scan),
         "--baseline", str(work / "baseline.json"), "--root", ROOT],
        capture_output=True, text=True,
    )


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        old = [result("legacy()", "s:legacy", 10), result("unusedImport", "", 1)]

        # No baseline yet: everything reported is new and the check fails, naming file:line.
        first = run(work, "check", old)
        assert first.returncode == 1, first.stdout
        assert "WonderWhisper/Foo.swift:10: function.method.instance legacy() (unused)" in first.stdout

        # The baseline is repo-relative, sorted and free of line numbers.
        assert run(work, "update", old).returncode == 0
        stored = (work / "baseline.json").read_text()
        assert ROOT not in stored and '"line"' not in stored, stored
        assert run(work, "update", list(reversed(old))).returncode == 0
        assert (work / "baseline.json").read_text() == stored, "baseline is not deterministic"

        # Baselined code passes after it moves to another line.
        moved = [result("legacy()", "s:legacy", 42), result("unusedImport", "", 3)]
        passed = run(work, "check", moved)
        assert passed.returncode == 0, passed.stdout
        assert "0 new unused declarations" in passed.stdout

        # A new unused declaration fails and is named with the fixes.
        probe = moved + [result("probe()", "s:probe", 7, "WonderWhisper/Bar.swift")]
        failed = run(work, "check", probe)
        assert failed.returncode == 1, failed.stdout
        assert "WonderWhisper/Bar.swift:7: function.method.instance probe() (unused)" in failed.stdout
        assert "legacy()" not in failed.stdout.split("error:")[1]
        assert "--update-baseline" in failed.stdout

        # Deleting baselined dead code only warns about the stale entry.
        cleaned = run(work, "check", [result("unusedImport", "", 1)])
        assert cleaned.returncode == 0, cleaned.stdout
        assert "warning: 1 baseline entry is no longer reported" in cleaned.stdout
        assert "legacy()" in cleaned.stdout

        # Null ids or hints (as some Periphery versions emit) do not crash the comparison.
        nulls = [dict(result("nullable()", "", 2), ids=None, hints=None)]
        tolerant = run(work, "check", nulls)
        assert tolerant.returncode == 1 and "nullable() (unused)" in tolerant.stdout, tolerant

        # A malformed scan or baseline fails closed with exit 2, never as a clean pass.
        scan = work / "scan.json"
        for bad in ["{}", '{"error": "boom"}', "[123]", "[{}, 5]", "not json", ""]:
            scan.write_text(bad)
            for mode in ("check", "update"):
                out = subprocess.run(
                    [sys.executable, str(SCRIPT), mode, "--results", str(scan),
                     "--baseline", str(work / "baseline.json")],
                    capture_output=True, text=True,
                )
                assert out.returncode == 2, (bad, mode, out.returncode, out.stdout)
                assert "periphery-results-invalid" in out.stderr, out.stderr
        for bad in ["[]", "{}", '{"version": 1, "entries": {}}', '{"version": 1, "entries": [1]}',
                    "not json"]:
            (work / "baseline.json").write_text(bad)
            out = run(work, "check", [result("legacy()", "s:legacy", 10)])
            assert out.returncode == 2, (bad, out.returncode, out.stdout)
            assert "periphery-results-invalid" in out.stderr, out.stderr

    print("periphery_baseline: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
