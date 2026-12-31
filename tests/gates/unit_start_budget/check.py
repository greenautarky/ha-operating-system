#!/usr/bin/env python3
"""A unit's start timeout must cover what its start can wait for.

Two boot units had a 15 s start timeout around a helper that can wait 10 s for Docker
(once, or twice) while dockerd is still starting; one ended with Result=timeout at every
boot for weeks. This gate reads every unit of the board overlays, follows its Exec*
scripts, adds up the bounded waits written there, and demands

        start timeout  >=  waits + MARGIN

Counted per call site: the data-root resolver (its own `timeout N`, read LIVE), `timeout N`,
`curl --max-time/-m N`, `sleep N`, and GA helpers the script runs. A wait inside a loop
cannot be added up: it is a finding of its own ("unbounded") unless the script says what
the loop is bounded to with a line  `# ga-start-wait: <seconds>s <why>`  which then stands
for the whole file.

It is a LOWER bound where a variable has no literal value, and an UPPER bound where call
sites are in exclusive branches. It finds the class; it is not a proof of the boot time.

Which units have a timeout at all (systemd): TimeoutStartSec=/TimeoutSec= of the unit or a
drop-in; else infinite for Type=oneshot, else 90 s. What the timeout covers: ExecStartPre +
ExecStartPost always, ExecStart only for Type=oneshot/forking/notify/dbus.

Findings that predate the gate are listed in baseline.txt:  <unit> | <finding> | <why>.
The line exempts THAT finding only: <finding> pins the timeout, the added-up seconds and
the loops (script and wait, without line numbers). A new wait in a listed unit changes it
and fails. A listed unit that no longer has a finding is an error: the list only shrinks.

  check.py [--root <tree>] [--baseline <file>] [--report]
exit 0 ok, 1 finding, 2 could not look
"""
from __future__ import annotations

import argparse
import pathlib
import re
import sys

MARGIN = 10
DEFAULT_TIMEOUT = 90
OVERLAYS = ("buildroot-external/rootfs-overlay", "buildroot-ihost/rootfs-overlay",
            "buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay")
PACKAGE_DIRS = ("buildroot-external/package", "buildroot-ihost/package")
RESOLVER = "buildroot-external/rootfs-overlay/usr/libexec/ga-data-root.sh"
MIN_UNITS = 40  # coverage: fewer means the extraction stopped finding its subject


class CannotCheck(Exception):
    pass


def seconds(value: str) -> float | None:
    value = value.strip()
    if value in ("infinity", "0"):
        return float("inf")
    total, found = 0.0, False
    for num, unit in re.findall(r"(\d+(?:\.\d+)?)\s*(ms|min|h|sec|s|m)?", value):
        found = True
        total += float(num) * {"ms": 0.001, "min": 60, "m": 60, "h": 3600}.get(unit, 1)
    return total if found else None


class Tree:
    def __init__(self, root: pathlib.Path):
        self.root = root
        res = root / RESOLVER
        if not res.is_file():
            raise CannotCheck(f"{RESOLVER} not found")
        m = re.search(r'_gdr_to_cmd="timeout (\d+)"', res.read_text())
        if not m:
            raise CannotCheck("cannot read the data-root resolver's own timeout")
        self.resolver_wait = float(m.group(1))
        self.units: dict[str, list[pathlib.Path]] = {}
        self.scripts: dict[str, pathlib.Path] = {}
        for base in OVERLAYS + PACKAGE_DIRS:
            d = root / base
            if not d.is_dir():
                continue
            for p in sorted(d.rglob("*")):
                if not p.is_file():
                    continue
                if p.suffix == ".service" and not p.is_symlink():
                    self.units.setdefault(self._key(p), [p])
                elif p.suffix != ".conf" and (p.name.startswith(("ga", "dsgw")) or "/libexec/" in p.as_posix()):
                    self.scripts.setdefault(p.name, p)
        for base in OVERLAYS:
            for p in sorted((root / base).rglob("*.conf")) if (root / base).is_dir() else []:
                if p.parent.name.endswith(".service.d"):
                    name = p.parent.name[:-2]
                    for key in self.units:
                        if key.split(":")[-1] == name:
                            self.units[key].append(p)

    def _key(self, p: pathlib.Path) -> str:
        # one name can exist per board (ga-bluetooth.service): the DSGW one is its own unit
        return ("dsgw210:" if "buildroot-dsgw210" in p.as_posix() else "") + p.name

    def waits(self, script: pathlib.Path, seen: tuple = ()) -> tuple[float, list[str], list[str]]:
        """(bounded seconds, what they are, loops that cannot be added up)."""
        if script in seen:
            return 0.0, [], []
        try:
            text = script.read_text()
        except UnicodeDecodeError:
            return 0.0, [], []
        said = re.search(r"^#\s*ga-start-wait:\s*(\d+)s\s+\S", text, re.M)
        if said:
            return float(said.group(1)), [f"{script.name}: declared {said.group(1)}s"], []
        values = dict(re.findall(r"^\s*([A-Za-z_]\w*)=\"?(?:\$\{\w+:-)?(\d+(?:\.\d+)?)\}?\"?\s*(?:#.*)?$", text, re.M))

        def num(token: str) -> float | None:
            token = token.strip("\"'")
            m = re.fullmatch(r"\$\{?\w+:-(\d+(?:\.\d+)?)\}?", token)
            if m:
                return float(m.group(1))
            m = re.fullmatch(r"\$\{?(\w+)\}?", token)
            if m:
                return float(values[m.group(1)]) if m.group(1) in values else None
            return float(token) if re.fullmatch(r"\d+(?:\.\d+)?", token) else None

        total, what, loops, depth = 0.0, [], [], 0
        for n, raw in enumerate(text.splitlines(), 1):
            line = re.sub(r"(^|\s)#.*$", "", raw)
            if not line.strip():
                continue
            bare = re.sub(r"\"[^\"]*\"|'[^']*'", '""', line)
            opens, closes = len(re.findall(r"(?:^|;|\s)do(?=\s|;|$)", bare)), len(re.findall(r"(?:^|;|\s)done(?=\s|;|\)|$|\||<|>|&)", bare))
            in_loop = depth > 0 or opens > 0
            depth = max(0, depth + opens - closes)
            found: list[tuple[str, float | None]] = []
            if not re.search(r"ga_data_root\w*\s*\(\)", line):
                for _ in re.findall(r"(?<![\w-])ga_data_root(?:_or_unresolved)?(?![\w-])", line):
                    found.append(("data-root resolver", self.resolver_wait))
            for tok in re.findall(r"(?<![\w-])timeout\s+(\"?\$\{?[\w:-]+\}?\"?|\d+)", line):
                found.append((f"timeout {tok}", num(tok)))
            if "curl" in line.lower() and not re.search(r"(?<![\w-])timeout\s", line):
                for tok in re.findall(r"(?:--max-time|(?<=\s)-m)\s+(\"?\$\{?[\w:-]+\}?\"?|\d+)", line):
                    found.append((f"curl max-time {tok}", num(tok)))
            for tok in re.findall(r"(?<![\w-])sleep\s+(\"?\$\{?[\w:-]+\}?\"?|\d+(?:\.\d+)?)", bare if '"$' not in line else line):
                found.append((f"sleep {tok}", num(tok)))
            for label, secs in found:
                if in_loop:  # a sleep, or a timed command: either one repeats
                    loops.append(f"{script.name}:{n} {label} in a loop")
                    continue
                if secs is None:
                    continue
                total += secs
                what.append(f"{script.name}:{n} {label}={secs:g}s")
            # GA helpers this line RUNS (not the ones it only names)
            for helper in re.findall(r"(?:^\s*|[;&|(]\s*|\$\(\s*|\bexec\s+|\"\$\{\w+:-)(?:/usr/(?:libexec|sbin|bin)/)((?:ga|dsgw)[\w.-]*)", line):
                sub = self.scripts.get(helper)
                if sub and not helper.endswith(".sh"):
                    s, w, lp = self.waits(sub, seen + (script,))
                    if in_loop and s:
                        loops.append(f"{script.name}:{n} {helper} (waits {s:g}s) in a loop")
                        s, w = 0.0, []
                    total, what, loops = total + s, what + w, loops + lp
        return total, what, loops

    def unit(self, key: str) -> dict:
        lines = []
        for p in self.units[key]:
            lines += [l.strip() for l in p.read_text().splitlines()]

        def last(*names):
            v = [l.split("=", 1)[1] for l in lines if l.split("=", 1)[0] in names and "=" in l]
            return v[-1].strip() if v else None

        kind = last("Type") or "simple"
        raw = last("TimeoutStartSec", "TimeoutSec")
        if raw is not None:
            limit = seconds(raw)
            if limit is None:
                raise CannotCheck(f"{key}: unreadable timeout {raw!r}")
        else:
            limit = float("inf") if kind == "oneshot" else float(DEFAULT_TIMEOUT)
        counted = ("ExecStartPre", "ExecStartPost") + (("ExecStart",) if kind in ("oneshot", "forking", "notify", "dbus") else ())
        total, what, loops = 0.0, [], []
        for l in lines:
            name, _, cmd = l.partition("=")
            if name not in counted or not cmd:
                continue
            for tok in re.findall(r"(?<![\w-])sleep\s+(\d+)", cmd):
                total, what = total + float(tok), what + [f"{name} sleep {tok}s"]
            m = re.search(r"/usr/(?:libexec|sbin|bin)/((?:ga|dsgw)[\w.-]*)", cmd)
            if m and m.group(1) in self.scripts:
                s, w, lp = self.waits(self.scripts[m.group(1)])
                total, what, loops = total + s, what + w, loops + lp
        return {"limit": limit, "type": kind, "waits": total, "what": what, "loops": loops}


def finding(u: dict) -> str | None:
    if u["limit"] == float("inf"):
        return None
    if u["loops"]:
        return f"unbounded: {u['loops'][0]} (timeout {u['limit']:g}s); state the bound with '# ga-start-wait: <n>s <why>'"
    if u["waits"] and u["limit"] < u["waits"] + MARGIN:
        return f"timeout {u['limit']:g}s < waits {u['waits']:g}s + {MARGIN}s: " + "; ".join(u["what"])
    return None


def signature(u: dict) -> str:
    """What a baseline line pins. Line numbers are left out: unrelated edits move them."""
    loops = sorted(re.sub(r":\d+ ", ":", l, count=1).removesuffix(" in a loop") for l in u["loops"])
    return f"limit={u['limit']:g}s waits={u['waits']:g}s loops={', '.join(loops) or '-'}"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=str(pathlib.Path(__file__).resolve().parents[3]))
    ap.add_argument("--baseline", default=str(pathlib.Path(__file__).resolve().parent / "baseline.txt"))
    ap.add_argument("--report", action="store_true", help="print every unit that waits")
    a = ap.parse_args(argv)
    try:
        tree = Tree(pathlib.Path(a.root))
        units = {k: tree.unit(k) for k in sorted(tree.units)}
        base = {}
        for line in pathlib.Path(a.baseline).read_text().splitlines():
            if line.strip() and not line.startswith("#"):
                name, _, rest = (x.strip() for x in line.partition("|"))
                pinned, _, why = (x.strip() for x in rest.rpartition("|"))
                if not (name and pinned and why):
                    raise CannotCheck(f"baseline line is not '<unit> | <finding> | <reason>': {line[:80]}")
                if name in base:
                    raise CannotCheck(f"baseline lists {name} twice")
                base[name] = pinned
    except (CannotCheck, OSError) as e:
        print(f"CANNOT CHECK: {e}")
        return 2
    if len(units) < MIN_UNITS:
        print(f"CANNOT CHECK: only {len(units)} units found, expected >= {MIN_UNITS}")
        return 2
    bad, known, waiting = [], [], 0
    for key, u in units.items():
        waiting += bool(u["waits"] or u["loops"])
        if a.report and (u["waits"] or u["loops"]):
            print(f"  {key}: type={u['type']} timeout={u['limit']:g} waits={u['waits']:g} loops={len(u['loops'])}")
        f = finding(u)
        if f and base.get(key) == signature(u):
            known.append(f"{key}: {f}")
        elif f and key in base:
            bad.append(f"{key}: the finding differs from the baselined one.\n  baselined: {base[key]}\n  now:       {signature(u)}")
        elif f:
            bad.append(f"{key}: {f}")
    stale = [k for k in base if k not in units or not finding(units[k])]
    for k in known:
        print(f"OPEN (baseline) {k}")
    for k in bad:
        print(f"FAIL {k}")
    for k in stale:
        print(f"FAIL {k}: listed in the baseline but has no finding any more - remove the line")
    print(f"{len(units)} units inspected, {waiting} with waits, {len(known)} known open, {len(bad) + len(stale)} failing")
    return 1 if bad or stale else 0


if __name__ == "__main__":
    sys.exit(main())
