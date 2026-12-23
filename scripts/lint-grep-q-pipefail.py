#!/usr/bin/env python3
"""Lint: no `producer | grep -q` under pipefail.

Why: `grep -q` exits at the first match and closes the pipe. A producer that
writes after that dies on SIGPIPE (141); `pipefail` makes the pipeline fail.
So a HIT reads as a miss - a valid config "FAILED" (the ota-mesh-only-proof
flake) or, worse, `if cmd | grep -q ERROR` HIDES an error and
`if ! … | grep -q` reports one that is not there. The safe form captures first:
`out=$(cmd); grep -q PAT <<<"$out"`.

Scope: shell scripts that enable pipefail, and workflow files (GitHub's
`shell: bash` runs with -o pipefail; most steps here also `set -o pipefail`).
Ignored: comments, pipelines inside a quoted string (e.g. `sh -c "… | grep -q ."`
runs in a shell without pipefail), and lines marked `pipefail-ok: <reason>`.
Exit 1 = findings, 2 = scanned nothing (a lint that looked at nothing is not green).
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

PIPE_GREP_Q = re.compile(r"(?<!\|)\|(?!\|)\s*grep\s+(?:-[A-Za-z]*q[A-Za-z]*\b|(?:-[A-Za-z]+\s+)+-[A-Za-z]*q)")
# pipefail must be SET (outside a comment), or the step runs under `shell: bash`
# (GitHub adds -o pipefail). A comment that merely mentions pipefail is not it.
PIPEFAIL = re.compile(r"^[^#\n]*\bset\b[^#\n]*pipefail|^[^#\n]*-o\s*pipefail|^\s*(?:-\s*)?shell:\s*bash\s*$", re.M)
MARK = "pipefail-ok:"


def strip_quotes(line: str) -> str:
    out, q, i = [], None, 0
    while i < len(line):
        c = line[i]
        if q:
            if c == "\\" and q == '"':
                i += 2; continue
            if c == q:
                q = None
        elif c in "'\"":
            q = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t;"):
            break
        else:
            out.append(c)
        i += 1
    return "".join(out)


def scan_text(text: str) -> list[tuple[int, str]]:
    if not PIPEFAIL.search(text):
        return []
    lines = text.splitlines()
    hits = []
    for n, raw in enumerate(lines, 1):
        if MARK in raw or (n > 1 and MARK in lines[n - 2] and lines[n - 2].strip().startswith("#")):
            continue
        if PIPE_GREP_Q.search(strip_quotes(raw)):
            hits.append((n, raw.strip()))
    return hits


def files(root: Path) -> list[Path]:
    """Tracked shell scripts (by extension or by a bash shebang) and workflows.
    The vendored upstream trees (haos/, buildroot/) are not ours to lint."""
    out = subprocess.run(["git", "-C", str(root), "ls-files"], capture_output=True, text=True,
                         check=True).stdout.split()
    keep = []
    for f in out:
        if f.startswith(("haos/", "buildroot/")):
            continue
        p = root / f
        if f.endswith((".sh", ".bash")) or (f.startswith(".github/") and f.endswith((".yml", ".yaml"))):
            keep.append(p)
        elif "." not in f.rsplit("/", 1)[-1] and p.is_file():
            try:
                with open(p, "rb") as fh:
                    first = fh.readline(200)
                if first.startswith(b"#!") and b"bash" in first:
                    keep.append(p)
            except OSError:
                pass
    return keep


def main(argv=None) -> int:
    root = Path(argv[0] if argv else ".").resolve()
    fs = files(root)
    found = 0
    for f in fs:
        for n, line in scan_text(f.read_text(errors="replace")):
            found += 1
            print(f"::error file={f.relative_to(root)},line={n}::`| grep -q` under pipefail — capture first "
                  f"(out=$(…); grep -q … <<<\"$out\") or mark '# {MARK} <reason>': {line[:120]}")
    print(f"lint_grep_q_pipefail: {len(fs)} file(s) scanned, {found} finding(s)")
    if not fs:
        print("::error::scanned zero files — not a pass")
        return 2
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
