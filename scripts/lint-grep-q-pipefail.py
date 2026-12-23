#!/usr/bin/env python3
"""Lint: no early-exiting grep at the end of a pipeline under pipefail.

TWO COPIES, KEPT EQUAL: greenautarky/ha-operating-system
scripts/lint-grep-q-pipefail.py and greenautarky/ga-ops
scripts/lint_grep_q_pipefail.py. Change both in the same week; only
REPO_EXCLUDE differs.

Why: `producer | grep -q PAT` exits at the first match and closes the pipe. A
producer that writes again dies on SIGPIPE (141); with `pipefail` the pipeline
fails. So a HIT reads as a miss: `if cmd | grep -q ERROR` hides the error,
`cmd | grep -q OK || fail` fails on a good result. Deterministic once the output
exceeds the pipe buffer, timing-dependent below it. Safe form: capture first,
`out=$(cmd); grep -q PAT <<<"$out"` (for `grep -v`: an empty capture must stay
"no line").

What counts as running under pipefail:
  * a shell file that SETS it (`set -o pipefail`, `set -euo pipefail`, ...;
    a comment that only mentions it does not count);
  * a shell file SOURCED by such a file (`. x.sh` / `source x.sh`, matched by
    file name), because a sourced library runs in the caller's shell;
  * a workflow / composite-action step whose shell is exactly `bash` (GitHub
    then runs `bash --noprofile --norc -eo pipefail`), set on the step or via
    `defaults.run.shell` of the job or workflow, or whose script sets pipefail.
    A step with the default shell (`bash -e`) does not run under pipefail.

What is flagged (after joining continuation lines and dropping single-quoted
strings; text inside "$(...)" IS inspected, other double-quoted text is not):
  `|` or `|&` followed by grep / egrep / fgrep (also behind sudo, command, env,
  VAR=value or an absolute path) with -q, --quiet, --silent, -m N, --max-count.
  Ignored: comments, lines marked `pipefail-ok: <reason>` (or a comment line
  carrying it directly above).

KNOWN LIMITS (not detected): other early-exiting readers (head, awk 'exit',
sed q, rg -q, read); pipefail switched on in a way other than `set` (SHELLOPTS,
`shopt -so`) or only inside a function; a library sourced through a variable
path that does not name the file; code built at run time (eval, bash -c with a
variable); YAML anchors in workflows.

Exit 1 = findings, 2 = could not look (no files, unreadable workflow YAML, PyYAML
missing), 0 = clean.
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

REPO_EXCLUDE = ("haos/", "buildroot/")  # vendored upstream trees: not ours to lint
MARK = "pipefail-ok:"
SET_PIPEFAIL = re.compile(r"^[^#\n]*\bset\b[^#\n]*(?:-o\s*pipefail|-[A-Za-z]*o\s+pipefail|pipefail)", re.M)
SOURCES = re.compile(r"^[^#\n]*?(?:^|[;&|{(]\s*|\s)(?:\.|source)\s+([^;&|\n]+)", re.M)
SOURCED_FILE = re.compile(r"([\w.-]+\.(?:sh|bash))\b")
GREP_CMD = r"(?:(?:sudo|command|env|nice|LC_ALL=\S+|LANG=\S+|[A-Z_]+=\S*)\s+)*(?:/usr)?(?:/s?bin/)?[ef]?grep\b"
EARLY = re.compile(r"(?:^|\s)(?:-[A-Za-z]*[qm][A-Za-z0-9]*|--quiet|--silent|--max-count(?:=\S+)?)(?=\s|$)")
PIPE = re.compile(r"(?<!\|)\|&?(?!\|)\s*(" + GREP_CMD + r")(?P<args>[^;&|)]*)")


def visible(line: str) -> str:
    """Drop comments and single-quoted text; keep only the $(...) parts of
    double-quoted text (a command substitution inherits pipefail)."""
    out, i, n = [], 0, len(line)
    while i < n:
        c = line[i]
        if c == "'":
            j = line.find("'", i + 1)
            i = n if j < 0 else j + 1
            continue
        if c == '"':
            i += 1
            while i < n and line[i] != '"':
                if line[i] == "\\":
                    i += 2
                    continue
                if line.startswith("$(", i):
                    depth, j = 0, i + 1
                    while j < n:
                        if line[j] == "(":
                            depth += 1
                        elif line[j] == ")":
                            depth -= 1
                            if depth == 0:
                                break
                        j += 1
                    out.append(" ; " + line[i + 2:j] + " ; ")  # own command, own args
                    i = j + 1
                    continue
                i += 1
            i += 1
            continue
        if c == "#" and (i == 0 or line[i - 1] in " \t;"):
            break
        out.append(c)
        i += 1
    return "".join(out)


def logical_lines(text: str) -> list[tuple[int, str, str]]:
    """(first physical line number, joined raw text, joined visible text):
    a line ending in `|`, `|&`, `&&`, `||` or `\\` continues on the next."""
    out, buf_raw, buf_vis, start = [], [], [], None
    for n, raw in enumerate(text.splitlines(), 1):
        if start is None:
            start = n
        vis = visible(raw)
        buf_raw.append(raw)
        buf_vis.append(vis.rstrip().rstrip("\\"))
        tail = vis.rstrip()
        if tail.endswith(("\\", "|", "&&", "|&")):
            continue
        out.append((start, "\n".join(buf_raw), " ".join(buf_vis)))
        buf_raw, buf_vis, start = [], [], None
    if buf_raw:
        out.append((start, "\n".join(buf_raw), " ".join(buf_vis)))
    return out


def scan_shell(text: str, line0: int = 0) -> list[tuple[int, str]]:
    hits = []
    lines = text.splitlines()
    for n, raw, vis in logical_lines(text):
        prev = lines[n - 2] if n > 1 else ""
        if MARK in raw or (MARK in prev and prev.strip().startswith("#")):
            continue
        for m in PIPE.finditer(vis):
            if EARLY.search(" " + m.group("args")):
                hits.append((line0 + n, raw.strip().splitlines()[0]))
                break
    return hits


def scan_text(text: str) -> list[tuple[int, str]]:
    """Shell file text: findings only if the file itself sets pipefail."""
    return scan_shell(text) if SET_PIPEFAIL.search(text) else []


def scan_workflow(text: str) -> list[tuple[int, str]]:
    import yaml  # noqa: PLC0415 — only workflows need it
    root = yaml.compose(text)
    hits: list[tuple[int, str]] = []

    def get(node, key):
        if isinstance(node, yaml.MappingNode):
            for k, v in node.value:
                if isinstance(k, yaml.ScalarNode) and k.value == key:
                    return v
        return None

    def default_shell(node, inherited):
        d = get(get(get(node, "defaults"), "run"), "shell")
        return d.value if isinstance(d, yaml.ScalarNode) else inherited

    def walk(node, shell):
        if isinstance(node, yaml.MappingNode):
            shell = default_shell(node, shell)
            run = get(node, "run")
            if isinstance(run, yaml.ScalarNode) and get(node, "uses") is None:
                own = get(node, "shell")
                eff = own.value if isinstance(own, yaml.ScalarNode) else shell
                body = run.value
                if (eff or "").strip() == "bash" or SET_PIPEFAIL.search(body):
                    base = run.start_mark.line + (1 if run.style in ("|", ">") else 0)
                    hits.extend(scan_shell(body, base))
            for k, v in node.value:
                if not (isinstance(k, yaml.ScalarNode) and k.value == "run"):
                    walk(v, shell)
        elif isinstance(node, yaml.SequenceNode):
            for v in node.value:
                walk(v, shell)

    walk(root, None)
    return hits


def files(root: Path) -> tuple[list[Path], list[Path]]:
    out = subprocess.run(["git", "-C", str(root), "ls-files"], capture_output=True, text=True,
                         check=True).stdout.split()
    sh, wf = [], []
    for f in out:
        if f.startswith(REPO_EXCLUDE):
            continue
        p = root / f
        if f.startswith(".github/") and f.endswith((".yml", ".yaml")):
            wf.append(p)
        elif f.endswith((".sh", ".bash")):
            sh.append(p)
        elif "." not in f.rsplit("/", 1)[-1] and p.is_file():
            try:
                with open(p, "rb") as fh:
                    first = fh.readline(200)
            except OSError:
                continue
            if first.startswith(b"#!") and b"bash" in first:
                sh.append(p)
    return sh, wf


def main(argv=None) -> int:
    root = Path(argv[0] if argv else ".").resolve()
    sh, wf = files(root)
    texts = {p: p.read_text(errors="replace") for p in sh}
    pf = {p for p, t in texts.items() if SET_PIPEFAIL.search(t)}
    sourced_names = {f for p in pf for m in SOURCES.finditer(texts[p]) for f in SOURCED_FILE.findall(m.group(1))}
    found = []
    for p, t in texts.items():
        if p in pf or p.name in sourced_names:
            found += [(p, n, l) for n, l in scan_shell(t)]
    try:
        for p in wf:
            found += [(p, n, l) for n, l in scan_workflow(p.read_text())]
    except ImportError:
        print("::error::PyYAML missing — workflows were NOT checked; not a pass")
        return 2
    except Exception as e:  # noqa: BLE001 — an unreadable workflow is 'could not look'
        print(f"::error::cannot parse a workflow ({e}) — not a pass")
        return 2
    for p, n, line in found:
        print(f"::error file={p.relative_to(root)},line={n}::`| grep -q` under pipefail — capture first "
              f"(out=$(…); grep -q … <<<\"$out\") or mark '# {MARK} <reason>': {line[:120]}")
    print(f"lint_grep_q_pipefail: {len(sh)} shell file(s) ({len(pf)} set pipefail, "
          f"{len(sourced_names)} sourced name(s)), {len(wf)} workflow(s), {len(found)} finding(s)")
    if not sh and not wf:
        print("::error::scanned zero files — not a pass")
        return 2
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
