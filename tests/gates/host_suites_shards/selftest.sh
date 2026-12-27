#!/usr/bin/env bash
# Self-test for scripts/ci/host_suites_shards.py (the LIVE checker) over the LIVE lint.yml.
#   HS-0  the live lint.yml: shards partition the suite steps, aggregator wired -> pass
#   HS-1  one suite step dropped                    -> red, below the pinned minimum
#   HS-2  one suite step in two shards              -> red, names both shards
#   HS-3  the aggregator does not need one shard    -> red
#   HS-4  the aggregator without if: always()       -> red
#   HS-5  a setup step after a suite step           -> red
#   HS-6  one shard's prelude differs               -> red
#   HS-7  a shard with no suite step                -> red
#   HS-10 a shard without its pinned timeout-minutes -> red
#   HS-8  results: every shard success              -> pass
#   HS-9  results: failure / cancelled / skipped / missing shard -> red, each named
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
tool="$repo/scripts/ci/host_suites_shards.py"
wf="$repo/.github/workflows/lint.yml"
[ -f "$tool" ] && [ -f "$wf" ] || { echo "FAIL: checker or lint.yml missing"; exit 1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
python3 - "$tool" "$wf" "$tmp" <<'EOF'
import copy, json, os, subprocess, sys
import yaml
tool, wf, tmp = sys.argv[1:4]
live = yaml.safe_load(open(wf))
shards = sorted(k for k in live["jobs"] if k.startswith("host-suites-"))
bad = 0
def run(args, env=None):
    p = subprocess.run([sys.executable, tool] + args, capture_output=True, text=True, env={**os.environ, **(env or {})})
    return p.returncode, p.stdout + p.stderr
def case(label, doc, want_rc, msg):
    global bad
    path = os.path.join(tmp, "lint.yml")
    yaml.safe_dump(doc, open(path, "w"))
    rc, out = run(["check", path])
    ok = (rc == 0) if want_rc == 0 else (rc != 0 and msg in out)
    print(("  ok    " if ok else "  FAIL  ") + label + ("" if ok else f" :: rc={rc} {out[-300:]}"))
    bad |= not ok
def suites(doc, j):
    return [s for s in doc["jobs"][j]["steps"] if not str(s.get("name") or s.get("uses")).startswith(("actions/checkout@", "haos/ submodule", "Install "))]
if len(shards) < 2:
    print(f"  FAIL  HS-0 only {len(shards)} shard job(s) in the live lint.yml"); sys.exit(1)
rc, out = run(["check", wf])
print(("  ok    " if rc == 0 else "  FAIL  ") + f"HS-0 the live lint.yml passes ({out.strip().splitlines()[-1] if out.strip() else ''})")
bad |= rc != 0
big = max(shards, key=lambda j: len(suites(live, j)))
d = copy.deepcopy(live); last = suites(d, big)[-1]; d["jobs"][big]["steps"].remove(last)
case("HS-1 a dropped suite step is red", d, 1, "expected (pinned)")
d = copy.deepcopy(live); other = next(j for j in shards if j != big); d["jobs"][other]["steps"].append(copy.deepcopy(suites(live, big)[-1]))
case("HS-2 a step in two shards is red", d, 1, " AND ")
d = copy.deepcopy(live); d["jobs"]["host-suites"]["needs"] = [j for j in shards if j != shards[0]]
case("HS-3 the aggregator not needing a shard is red", d, 1, "needs")
d = copy.deepcopy(live); d["jobs"]["host-suites"].pop("if", None)
case("HS-4 the aggregator without if: always() is red", d, 1, "if: always()")
d = copy.deepcopy(live); st = d["jobs"][big]["steps"]; inst = next(s for s in st if str(s.get("name", "")).startswith("Install ")); st.remove(inst); st.append(inst)
case("HS-5 a setup step after a suite step is red", d, 1, "setup step after the first suite step")
d = copy.deepcopy(live); st = d["jobs"][other]["steps"]; inst = next(s for s in st if str(s.get("name", "")).startswith("Install ")); st.remove(inst)
case("HS-6 one shard's prelude differs is red", d, 1, "preludes differ")
d = copy.deepcopy(live); small = min(shards, key=lambda j: len(suites(live, j)))
for s in suites(d, small): d["jobs"][small]["steps"].remove(s); d["jobs"][big]["steps"].append(s)
case("HS-7 a shard with no suite step is red", d, 1, "no suite step")
d = copy.deepcopy(live); d["jobs"][big].pop("timeout-minutes", None)
case("HS-10 a shard without its pinned timeout-minutes is red", d, 1, "timeout-minutes is None")
allok = {j: {"result": "success"} for j in shards}
rc, out = run(["results", wf], {"NEEDS": json.dumps(allok)})
print(("  ok    " if rc == 0 else "  FAIL  ") + "HS-8 results: every shard success passes"); bad |= rc != 0
for res in ("failure", "cancelled", "skipped", None):
    n = copy.deepcopy(allok)
    if res: n[shards[-1]] = {"result": res}
    else: n.pop(shards[-1])
    rc, out = run(["results", wf], {"NEEDS": json.dumps(n)})
    want = f"{shards[-1]} is {res or 'missing'}"
    ok = rc != 0 and want in out
    print(("  ok    " if ok else "  FAIL  ") + f"HS-9 results: a shard that is {res or 'missing'} is red ({want})"); bad |= not ok
print("host_suites_shards self-test: " + ("FAILED" if bad else "all cases passed"))
sys.exit(1 if bad else 0)
EOF
