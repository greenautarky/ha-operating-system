#!/usr/bin/env python3
"""Fixtures for the grep-q-under-pipefail lint (drives the LIVE scan functions and main()).

Two copies are kept equal: ha-operating-system tests/gates/grep_q_pipefail/lint_fixtures.py
and ga-ops tests/lint_grep_q/run_fixtures.py; only LINT differs.
"""
import importlib.util
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = next(p for p in HERE.parents if (p / ".git").exists())
LINT = next(p for p in (ROOT / "scripts" / "lint-grep-q-pipefail.py", ROOT / "scripts" / "lint_grep_q_pipefail.py")
            if p.exists())
spec = importlib.util.spec_from_file_location("lg", LINT)
lg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lg)
PF = "#!/usr/bin/env bash\nset -euo pipefail\n"

SHELL_FLAG = {
    "docker | grep -q": PF + 'docker logs x 2>&1 | grep -q "ready" && ok=1\n',
    "if ! cmd | grep -q (can report a miss that is a hit)": PF + "if ! curl -s u | grep -q ok; then die; fi\n",
    "printf var | grep -qF": PF + "printf '%s' \"$out\" | grep -qF -- \"$n\" || ok=0\n",
    "grep -v | grep -q ERROR (hides an error)": PF + "grep -v x f | grep -q ERROR && fail\n",
    "split flags -i -q": PF + 'echo "$o" | grep -i -q err && die\n',
    "pipe at line end, grep -q on the next line": PF + "ssh h 'echo OK' 2>/dev/null |\n  grep -q OK || abort\n",
    "backslash continuation before the grep": PF + "openssl x509 -in c -noout -text \\\n  | grep -q 'CA:TRUE' && ca=yes\n",
    "--quiet": PF + "cmd | grep --quiet ok || fail\n",
    "--silent": PF + "cmd | grep --silent ok || fail\n",
    "-m1": PF + "v=$(cmd | grep -m1 x)\n",
    "-m 1": PF + "cmd | grep -m 1 x > f\n",
    "-e pat -q": PF + "cmd | grep -e ok -q || fail\n",
    "|& (stderr too)": PF + "cmd |& grep -q ok || fail\n",
    "egrep -q": PF + "cmd | egrep -q 'a|b' || fail\n",
    "fgrep -q": PF + "cmd | fgrep -q x || fail\n",
    "sudo grep -q": PF + "cmd | sudo grep -q x || fail\n",
    "command grep -q": PF + "cmd | command grep -q x || fail\n",
    "LC_ALL=C grep -q": PF + "cmd | LC_ALL=C grep -q x || fail\n",
    "/bin/grep -q": PF + "cmd | /bin/grep -q x || fail\n",
    "pipe inside \"$(...)\"": PF + 'r="$(cmd | grep -q x && echo yes)"\n',
}
WORKFLOW_FLAG = {
    "step with shell: bash": "jobs:\n  j:\n    steps:\n      - shell: bash\n        run: |\n          echo \"$S\" | grep -q \"$R\" || exit 1\n",
    "workflow defaults.run.shell: bash": "defaults:\n  run:\n    shell: bash\njobs:\n  j:\n    steps:\n      - run: |\n          cmd | grep -q x || exit 1\n",
    "job defaults.run.shell: bash": "jobs:\n  j:\n    defaults:\n      run:\n        shell: bash\n    steps:\n      - run: cmd | grep -q x || exit 1\n",
    "default shell but the script sets pipefail": "jobs:\n  j:\n    steps:\n      - run: |\n          set -euo pipefail\n          cmd | grep -q x || exit 1\n",
    "composite action step (shell: bash)": "runs:\n  using: composite\n  steps:\n    - shell: bash\n      run: |\n        cmd | grep -q x || exit 1\n",
}
SHELL_NOT = {
    "no pipefail in the file": "#!/bin/sh\nnslookup h 2>&1 | grep -q '^Name:'\n",
    "pipefail only mentioned in a comment (POSIX sh)": "#!/bin/sh\n# the callee runs under set -euo pipefail\nprintf '%s' \"$o\" | grep -qF x\n",
    "here-string": PF + 'grep -q ok <<<"$out"\n',
    "pipeline inside sh -c double quotes (another shell)": PF + 'docker run --rm img sh -c "find /a -name x | grep -q ." || fail\n',
    "pipeline inside single quotes": PF + "ssh h 'dmesg | grep -q oops' || fail\n",
    "comment": PF + "# never write `cmd | grep -q` under pipefail\n",
    "marker on the line": PF + "x | grep -q y  # pipefail-ok: demo of the old idiom\n",
    "marker on the previous comment line": PF + "# pipefail-ok: demo\nx | grep -q y\n",
    "|| grep -q (an OR, not a pipe)": PF + '[ -z "$n" ] || grep -qF -- "$n" <<<"$o" || ok=0\n',
    "grep -c in a pipe (reads all)": PF + "grep -c x f | sed 's/^/n=/'\n",
    "grep without -q/-m (reads all)": PF + "cmd | grep -v x > f\n",
}
LINT_YML_DEFAULT_SHELL = (  # the shape of ha-operating-system lint.yml:1936..1966 (default `bash -e`)
    "jobs:\n  j:\n    steps:\n      - name: wrapper as root prints usage\n        run: |\n          set -u\n"
    "          if ! { [ \"$rc\" -eq 2 ] && echo \"$out\" | grep -q '^usage: x'; }; then exit 1; fi\n"
    "          if echo \"$out\" | grep -q 'result: ok'; then exit 1; fi\n")
WORKFLOW_NOT = {
    "default shell (bash -e, no pipefail): the five lint.yml lines": LINT_YML_DEFAULT_SHELL,
    "custom shell 'bash -e {0}'": "jobs:\n  j:\n    steps:\n      - shell: bash -e {0}\n        run: cmd | grep -q x\n",
    "a uses: step has no shell": "jobs:\n  j:\n    steps:\n      - uses: actions/checkout@v7\n",
}

cases = fails = 0


def check(name, ok):
    global cases, fails
    cases += 1
    fails += not ok
    print(("  ok   " if ok else "  FAIL ") + name)


for name, t in SHELL_FLAG.items():
    check("must-flag (shell): " + name, bool(lg.scan_text(t)))
for name, t in WORKFLOW_FLAG.items():
    check("must-flag (workflow): " + name, bool(lg.scan_workflow(t)))
for name, t in SHELL_NOT.items():
    check("must-not-flag (shell): " + name, not lg.scan_text(t))
for name, t in WORKFLOW_NOT.items():
    check("must-not-flag (workflow): " + name, not lg.scan_workflow(t))
hit = lg.scan_workflow(WORKFLOW_FLAG["step with shell: bash"])
check("workflow finding reports the file line of the run line (6)", hit and hit[0][0] == 6)

# A library without its own pipefail, sourced by a script that sets it, runs under pipefail.
with tempfile.TemporaryDirectory() as d:
    d = Path(d)
    subprocess.run(["git", "init", "-q", str(d)], check=True)
    (d / "lib").mkdir()
    (d / "lib/gate.sh").write_text("check() { cmd | grep -q ok; }\n")
    (d / "main.sh").write_text(PF + '. "$(dirname "$0")/lib/gate.sh"\ncheck\n')
    (d / "lone.sh").write_text("check2() { cmd | grep -q ok; }\n")
    subprocess.run(["git", "-C", str(d), "add", "-A"], check=True)
    sys_stdout = sys.stdout
    import io
    sys.stdout = io.StringIO()
    try:
        rc = lg.main([str(d)])
        out = sys.stdout.getvalue()
    finally:
        sys.stdout = sys_stdout
    check("must-flag: a library sourced by a pipefail script (no pipefail of its own)",
          rc == 1 and "lib/gate.sh" in out)
    check("must-not-flag: the same code in a file nobody sources under pipefail", "lone.sh" not in out)

rc = lg.main([str(ROOT)])
check("LIVE: the repository itself is clean", rc == 0)
print(f"{cases} checks, {fails} failed")
sys.exit(1 if fails or cases < 43 else 0)
