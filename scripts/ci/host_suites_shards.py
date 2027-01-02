#!/usr/bin/env python3
"""host-suites shards: split the one long job into parallel shards, and check the split.

WHY: the `host-suites` job of .github/workflows/lint.yml ran 79-100 minutes (7 runs,
2026-12-23/24) and is the bottleneck of every merge. Its 130 suite steps are independent
enough to run in parallel jobs; an aggregator job keeps the check name `host-suites`.

  split  LINT_YML            rewrite the `host-suites` job into five shard jobs host-suites-<n>
                             plus the aggregator (text level, comments kept with their step)
  check  LINT_YML [--reference OLD_LINT_YML]
                             every suite step runs in exactly one shard (by name AND body),
                             every shard has the same setup prelude first, the aggregator
                             needs every shard; with --reference: the shards hold exactly the
                             steps of OLD's single host-suites job (the split loses nothing)

Setup steps (checkout, the haos submodule, package installs) are the PRELUDE: copied, in
their original order, to the top of every shard. Everything else is a suite step and is
assigned to exactly one shard by SHARDS below (first matching rule wins; unmatched -> rest).
Steps that depend on an earlier step's files or state must stay in one shard, in order:
DEPENDS pins such pairs and `check` fails when they are split or reordered.
"""
from __future__ import annotations

import re
import sys

import yaml

JOB = "host-suites"
PRELUDE = re.compile(r"^(actions/checkout@|haos/ submodule|Install )")
# (shard id, title, name prefixes). Order matters: first match wins.
SHARDS = [
    ("1", "build tests", ["build tests - "]),
    ("2", "uplink scenarios", ["uplink ladder scenario matrix", "uplink ladder (fallback", "NetworkManager dispatcher chain",
                               "Ethernet withdrawal guard", "Per-path uplink probe", "openstick one owner"]),
    ("3", "add-ons and device suites", ["ga-addon-prime", "On-device suites of", "Go toolchain inputs", "GOTC-",
                                        "go-modbump hook", "Go module floors", "netbird is built", "SBOM carries",
                                        "every NEEDED library"]),
    ("4", "OTA", ["OTA downloads use", "ota_bundle_name", "ota_resume", "ota_delta", "oci_delta_pin",
                  "container_delta_index", "OTA identity suite", "RAUC slot contract", "RAUC second-slot mirror"]),
    ("5", "guards, mesh and watchdogs", ["uplink ladder carrier guards", "Mesh path watchdog", "Storage-liveness watchdog",
                                        "mesh audit counters", "lte_rat", "Reset drill", "Disk guard for /tmp",
                                        "ga-manager-guard"]),
    # watchdog_log + link_repair + wifi_watchdog in one step: >17 min since #1282 (2026-12-27);
    # the medians of 2026-12-24 predate it
    ("6", "link repair and Wi-Fi watchdog", ["Link repair"]),
    # everything else (86 short steps, ~2.5 min in total, 2026-12-24) joins the uplink shard:
    # 17.1 + 2.5 min stays under the longest shard, so a sixth runner would buy nothing
    ("2", "uplink scenarios and the rest", [""]),
]
TITLES = {}
for _sid, _title, _ in SHARDS:
    TITLES[_sid] = _title  # the last title of a shard id names its job
SHARD_IDS = list(dict.fromkeys(sid for sid, _, _ in SHARDS))
# (earlier, later): the later step reads what the earlier one left behind. Same shard, same order.
# Analysed 2026-12-27 on the base with #1356: every suite step installs the packages it uses
# itself (rauc/xdelta3/qemu in ota_delta, nftables, busybox-static, device-tree-compiler, npm ci)
# or gets them from the setup prelude every shard runs; the one temp path (/tmp/expected.*) is
# written and read inside one step. No cross-step pair found, so nothing is pinned yet. The
# split PR's all-shards-green run is the proof that none was missed.
DEPENDS: list[tuple[str, str]] = []
# The single job installed these inline in some steps, and LATER steps relied on them being
# there (measured: pstore/ramoops needs dtc, which only the board matrix installed; its shard
# went red without it, run 52125550942). Every shard gets them after the original setup steps,
# so no shard depends on another shard's order. It is the only step `split` adds.
EXTRA_NAME = "Install the tools that earlier steps of the single job left installed"
EXTRA_TEXT = """
      # Added by scripts/ci/host_suites_shards.py: the single host-suites job installed these
      # inline in earlier steps (ota_delta, the board matrix, the nftables / busybox suites) and
      # later steps relied on them (pstore/ramoops needs dtc). Every shard gets them.
      - name: @NAME@
        run: |
          timeout 300 sudo apt-get update -qq || true
          timeout 300 sudo apt-get install -y -qq --no-install-recommends \\
            device-tree-compiler nftables busybox-static rauc xdelta3 squashfs-tools qemu-user openssl
          for c in dtc fdtget nft busybox rauc xdelta3 unsquashfs qemu-arm openssl; do
            command -v "$c" >/dev/null || [ -x "/usr/sbin/$c" ] || { echo "::error::$c missing after the install"; exit 1; }
          done
""".replace("@NAME@", EXTRA_NAME)
# A hung step must not hold a runner for GitHub's default 360 minutes. Longest shard measured
# 27.1 min (run 52128935213, 2026-12-27), so 60 leaves more than 2x; the aggregator takes seconds.
SHARD_TIMEOUT = 60
AGG_TIMEOUT = 10
MIN_SUITE_STEPS = 129   # the exact number of suite steps: raise it with every new one, else HS-1 goes red (a drop below is a lost suite)


def step_name(s: dict) -> str:
    return s.get("name") or s.get("uses") or "?"


def step_key(s: dict) -> tuple:
    body = {k: v for k, v in s.items() if k != "name"}
    return (step_name(s), yaml.safe_dump(body, sort_keys=True))


def shard_of(name: str) -> str:
    for sid, _, prefixes in SHARDS:
        if any(name.startswith(p) for p in prefixes):
            return sid
    raise SystemExit(f"no shard for {name!r}")


def chunks(lines: list[str]) -> list[list[str]]:
    """Step chunks of a job's `steps:` list; comments/blank lines before a step belong to it."""
    out: list[list[str]] = []
    pending: list[str] = []
    for ln in lines:
        if ln.startswith("      - "):
            out.append(pending + [ln])
            pending = []
        elif out and (ln.startswith("        ") or (ln.strip() == "" and not pending)):
            out[-1].append(ln)
        else:
            pending.append(ln)
    # trailing blank/comment lines of a chunk belong to the next step
    fixed: list[list[str]] = []
    carry: list[str] = []
    for c in out:
        c = carry + c
        carry = []
        while len(c) > 1 and (c[-1].strip() == "" or c[-1].startswith("      #")):
            carry.insert(0, c.pop())
        fixed.append(c)
    if fixed:
        fixed[-1] += carry
    return fixed


def split(path: str) -> None:
    text = open(path).read()
    lines = text.split("\n")
    start = next(i for i, ln in enumerate(lines) if ln == f"  {JOB}:")
    end = next(i for i in range(start + 1, len(lines)) if re.match(r"^  [a-z][a-z0-9_-]*:$", lines[i]))
    job = lines[start:end]
    si = job.index("    steps:")
    header = job[1:si]
    if header != ["    runs-on: ubuntu-latest"]:
        raise SystemExit(f"unexpected job header {header!r}: adapt split()")
    steps = yaml.safe_load(text)["jobs"][JOB]["steps"]
    cs = chunks(job[si + 1:])
    if len(cs) != len(steps):
        raise SystemExit(f"text chunks {len(cs)} != yaml steps {len(steps)}")
    prelude, per = [], {sid: [] for sid in SHARD_IDS}
    for c, s in zip(cs, steps):
        if PRELUDE.match(step_name(s)):
            prelude.append(c)
        else:
            per[shard_of(step_name(s))].append(c)
    new: list[str] = []
    ids = [f"{JOB}-{sid}" for sid in SHARD_IDS]
    for sid in SHARD_IDS:
        new += [f"  {JOB}-{sid}:", f"    name: {JOB} ({sid} {TITLES[sid]})", "    runs-on: ubuntu-latest",
                f"    timeout-minutes: {SHARD_TIMEOUT}", "    steps:"]
        for c in prelude:
            new += c
        new += EXTRA_TEXT.rstrip("\n").split("\n")
        for c in per[sid]:
            new += c
        if new[-1].strip():
            new.append("")
    new += AGGREGATOR.format(ids=", ".join(ids), agg_timeout=AGG_TIMEOUT).split("\n")
    lines[start:end] = new
    open(path, "w").write("\n".join(lines))


AGGREGATOR = """  # The one check name branch protection and people read. Red unless EVERY shard succeeded:
  # a failed, cancelled or skipped shard is red (if: always() makes this job run in all cases,
  # the step judges each result itself). It also re-checks the split from the live file:
  # every suite step in exactly one shard, every shard with the same setup prelude.
  host-suites:
    if: always()
    needs: [{ids}]
    runs-on: ubuntu-latest
    timeout-minutes: {agg_timeout}
    steps:
      - uses: actions/checkout@v4
      - name: every shard succeeded (failed, cancelled or skipped is red)
        env:
          NEEDS: ${{{{ toJSON(needs) }}}}
        run: python3 scripts/ci/host_suites_shards.py results .github/workflows/lint.yml
      - name: every suite step runs in exactly one shard
        run: python3 scripts/ci/host_suites_shards.py check .github/workflows/lint.yml
"""


def shard_jobs(doc: dict) -> dict:
    return {k: v for k, v in doc["jobs"].items() if re.fullmatch(rf"{JOB}-\d+", k)}


def check(path: str, reference: str | None) -> int:
    doc = yaml.safe_load(open(path))
    sj = shard_jobs(doc)
    errs: list[str] = []
    if len(sj) < 2:
        errs.append(f"{len(sj)} shard job(s) {JOB}-<n> found")
    agg = doc["jobs"].get(JOB, {})
    if sorted(agg.get("needs") or []) != sorted(sj):
        errs.append(f"aggregator {JOB} needs {agg.get('needs')} != shards {sorted(sj)}")
    if agg.get("if") != "always()":
        errs.append(f"aggregator {JOB} must run with if: always()")
    for jid, j in sj.items():
        if j.get("timeout-minutes") != SHARD_TIMEOUT:
            errs.append(f"{jid}: timeout-minutes is {j.get('timeout-minutes')}, pinned {SHARD_TIMEOUT}")
    if agg.get("timeout-minutes") != AGG_TIMEOUT:
        errs.append(f"aggregator {JOB}: timeout-minutes is {agg.get('timeout-minutes')}, pinned {AGG_TIMEOUT}")
    preludes, seen = {}, {}
    order: dict[str, tuple[str, int]] = {}
    for jid, j in sj.items():
        st = j.get("steps") or []
        pre = [step_key(s) for s in st if PRELUDE.match(step_name(s))]
        preludes[jid] = pre
        suites = [s for s in st if not PRELUDE.match(step_name(s))]
        first_suite = next((i for i, s in enumerate(st) if not PRELUDE.match(step_name(s))), len(st))
        if any(PRELUDE.match(step_name(s)) for s in st[first_suite:]):
            errs.append(f"{jid}: a setup step after the first suite step")
        if not suites:
            errs.append(f"{jid}: no suite step")
        for i, s in enumerate(suites):
            k = step_key(s)
            if k in seen:
                errs.append(f"suite step {k[0]!r} in {seen[k]} AND {jid}")
            seen[k] = jid
            order[k[0]] = (jid, i)
    if len({tuple(p) for p in preludes.values()}) > 1:
        errs.append("the shards' setup preludes differ")
    for jid, p in preludes.items():
        if not p or p[-1][0] != EXTRA_NAME:
            errs.append(f"{jid}: the setup prelude does not end with {EXTRA_NAME!r}")
    for a, b in DEPENDS:
        if a not in order or b not in order:
            errs.append(f"dependency {a!r} -> {b!r}: step missing")
        elif order[a][0] != order[b][0] or order[a][1] > order[b][1]:
            errs.append(f"dependency {a!r} -> {b!r} split or reordered ({order[a]} / {order[b]})")
    if len(seen) < MIN_SUITE_STEPS:
        errs.append(f"{len(seen)} suite steps, at least {MIN_SUITE_STEPS} expected (pinned)")
    if reference:
        ref = yaml.safe_load(open(reference))["jobs"].get(JOB, {})
        rst = ref.get("steps") or []
        if not rst:
            errs.append(f"reference has no single {JOB} job with steps")
        rsuite = sorted(step_key(s) for s in rst if not PRELUDE.match(step_name(s)))
        rpre = [step_key(s) for s in rst if PRELUDE.match(step_name(s))]
        lost = [k[0] for k in rsuite if k not in seen]
        new = [k[0] for k in seen if k not in rsuite]
        if lost:
            errs.append(f"{len(lost)} suite step(s) of the reference are in no shard: {lost}")
        if new:
            errs.append(f"{len(new)} suite step(s) in the shards are not in the reference: {new}")
        if preludes and any([k for k in p if k[0] != EXTRA_NAME] != rpre for p in preludes.values()):
            errs.append("a shard's setup prelude differs from the reference's setup steps")
        print(f"reference: {len(rsuite)} suite steps + {len(rpre)} setup steps in the single {JOB} job")
    print(f"shards: {len(sj)}, suite steps: {len(seen)}, per shard: "
          + ", ".join(f"{j}={sum(1 for v in seen.values() if v == j)}" for j in sorted(sj)))
    for e in errs:
        print(f"::error::host-suites shards: {e}")
    return 1 if errs else 0


def results(path: str) -> int:
    import json, os
    doc = yaml.safe_load(open(path))
    want = sorted(shard_jobs(doc))
    needs = json.loads(os.environ.get("NEEDS") or "{}")
    bad = []
    for jid in want:
        r = (needs.get(jid) or {}).get("result")
        print(f"{jid}: {r}")
        if r != "success":
            bad.append(f"{jid} is {r or 'missing'}")
    extra = sorted(set(needs) - set(want))
    if extra:
        bad.append(f"needs names jobs that are not shards: {extra}")
    if not want:
        bad.append("no shard jobs in the workflow")
    for b in bad:
        print(f"::error::host-suites: {b}")
    return 1 if bad else 0


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["split"] and len(a) == 2:
        split(a[1])
    elif a[:1] == ["check"] and len(a) in (2, 4) and (len(a) == 2 or a[2] == "--reference"):
        sys.exit(check(a[1], a[3] if len(a) == 4 else None))
    elif a[:1] == ["results"] and len(a) == 2:
        sys.exit(results(a[1]))
    else:
        sys.exit(__doc__)
