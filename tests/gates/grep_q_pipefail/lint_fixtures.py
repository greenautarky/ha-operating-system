#!/usr/bin/env python3
"""Fixtures for scripts/lint-grep-q-pipefail.py (drives the live scan_text + main)."""
import importlib.util, sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location("lg", ROOT / "scripts" / "lint-grep-q-pipefail.py")
lg = importlib.util.module_from_spec(spec); spec.loader.exec_module(lg)
PF = "#!/usr/bin/env bash\nset -euo pipefail\n"
MUST_FLAG = {
    "docker | grep -q": PF + 'docker logs x 2>&1 | grep -q "ready" && ok=1\n',
    "if ! cmd | grep -q (can report a miss that is a hit)": PF + 'if ! curl -s u | grep -q ok; then die; fi\n',
    "printf var | grep -qF": PF + "printf '%s' \"$out\" | grep -qF -- \"$n\" || ok=0\n",
    "grep -v | grep -q ERROR (hides an error)": PF + 'grep -v x f | grep -q ERROR && fail\n',
    "split flags -i -q": PF + 'echo "$o" | grep -i -q err && die\n',
    "workflow with shell: bash": "steps:\n  - shell: bash\n    run: |\n      echo \"$S\" | grep -q \"$R\" || exit 1\n",
}
MUST_NOT_FLAG = {
    "no pipefail in the file": "#!/bin/sh\nnslookup h 2>&1 | grep -q '^Name:'\n",
    "pipefail only mentioned in a comment (POSIX sh)": "#!/bin/sh\n# the callee runs under set -euo pipefail\nprintf '%s' \"$o\" | grep -qF x\n",
    "here-string": PF + 'grep -q ok <<<"$out"\n',
    "pipeline inside sh -c quotes": PF + 'docker run --rm img sh -c "find /a -name x | grep -q ." || fail\n',
    "comment": PF + "# never write `cmd | grep -q` under pipefail\n",
    "marker on the line": PF + 'x | grep -q y  # pipefail-ok: demo of the old idiom\n',
    "marker on the previous comment line": PF + "# pipefail-ok: demo\nx | grep -q y\n",
    "|| grep -q (an OR, not a pipe)": PF + '[ -z "$n" ] || grep -qF -- "$n" <<<"$o" || ok=0\n',
    "grep -c in a pipe (counts, reads all)": PF + "grep -c x f | sed 's/^/n=/'\n",
}
cases = fails = 0
for name, t in MUST_FLAG.items():
    cases += 1; ok = bool(lg.scan_text(t)); print(("  ok   " if ok else "  FAIL ") + "must-flag: " + name); fails += not ok
for name, t in MUST_NOT_FLAG.items():
    cases += 1; ok = not lg.scan_text(t); print(("  ok   " if ok else "  FAIL ") + "must-not-flag: " + name); fails += not ok
rc = lg.main([str(ROOT)])
cases += 1; ok = rc == 0; print(("  ok   " if ok else "  FAIL ") + "LIVE: the repository itself is clean"); fails += not ok
print(f"{cases} checks, {fails} failed")
sys.exit(1 if fails or cases < 16 else 0)
