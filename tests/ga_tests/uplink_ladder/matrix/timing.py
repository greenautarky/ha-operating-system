#!/usr/bin/env python3
"""Timing scenarios of the REAL ga-uplink-ladder (Odoo #2373): how long until the device is on a working
path, measured in SECONDS on a simulated clock, not in ticks.

The matrix (matrix.py) ticks the ladder every 120 s and applies world events only at a tick. That cannot say
how long a failure takes to be repaired: the fast re-check sleeps INSIDE one run, a cable pull happens
between two ticks, NetworkManager's own verdict is only as fresh as its last periodic check. Here:

  * the timer fires every 120 s (OnUnitActiveSec, from the start of the last run) at a chosen PHASE;
  * world events carry a time in seconds and are applied when that time is reached - also while a run is
    asleep in its re-check (fixtures/sleep -> `timing.py --hook-sleep`) or waiting for `connection up`;
  * a wired carrier loss runs the REAL NetworkManager dispatcher script (50-ga-uplink-ladder); if it asks
    systemd to start the ladder, one more run happens 3 s later (the script's own delay);
  * NetworkManager's cached verdict can be as stale as `[connectivity] interval=600` (SIM_NM_INTERVAL);
  * `connection up` costs 10 s of clock (SIM_UP_S): carrier, DHCP and the first probe.

Only the seam is simulated (as in matrix.py); the ladder and the dispatcher run unmodified.
Bounds are PINNED constants derived by hand from the design (rule 7), not read from the ladder.
"""
import json, os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import matrix as M   # noqa: E402

PERIOD = 120
UP_S = 10                       # a connection coming up
DISPATCH_DELAY = 3              # the dispatcher script waits this long before it starts the ladder
DISPATCHER = os.path.abspath(os.path.join(HERE, "../../../../buildroot-external/rootfs-overlay/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"))
WIRED = ("802-3-ethernet",)


# ----------------------------------------------------------------------------------------------------
# the world's clock and events, shared by the driver and by the `sleep` hook the ladder calls
# ----------------------------------------------------------------------------------------------------
def _rd(W, name, default=""):
    try: return open(os.path.join(W, name)).read().strip()
    except FileNotFoundError: return default


def _world(W):
    """a World object for an existing simulation dir (only what set_state / name / top need)"""
    w = M.World.__new__(M.World)
    w.W = W
    w.roles = {k: tuple(v) for k, v in json.load(open(os.path.join(W, "roles.json"))).items()}
    w.b = {"roles": list(w.roles.values())}
    return w


def _sample(W, t):
    w = _world(W)
    top = w.top()
    st = w.get_state(top) if top else None
    with open(os.path.join(W, "samples"), "a") as f: f.write(json.dumps([t, top, st]) + "\n")


def fire_events(W, upto, env=None):
    """apply every pending world event with time <= upto, in order; run the dispatcher for wired carrier loss"""
    tlp = os.path.join(W, "timeline.json")
    tl = json.load(open(tlp))
    due = [e for e in tl if e[0] <= upto]
    if not due: return
    json.dump([e for e in tl if e[0] > upto], open(tlp, "w"))
    w = _world(W)
    base = dict(env or os.environ)
    for t, role, st in due:
        w.set_state(role, st)
        subprocess.run([os.path.join(M.FX, "nmcli"), "__settle"], env=base, capture_output=True)
        if st == "nocarrier" and w.roles[role][2] in WIRED and base.get("SIM_DISPATCH", "1") == "1":
            env = dict(base, GA_LADDER_SYS_NET=f"{W}/sys", GA_LADDER_TRIGGER_STAMP=f"{W}/run/trigger.stamp",
                       GA_LADDER_TRIGGER_DEBOUNCE_S="0", GA_LADDER_TRIGGER_DELAY_S="0", GA_SYSTEMCTL=os.path.join(W, "bin/systemctl"),
                       GA_BOARD_CONF="/nonexistent")
            os.makedirs(f"{W}/run", exist_ok=True)
            subprocess.run(["sh", DISPATCHER, w.roles[role][3], "down"], env=env, capture_output=True)
            if os.path.exists(os.path.join(W, "systemctl.log")) and _rd(W, "systemctl.log"):
                open(os.path.join(W, "systemctl.log"), "w").close()
                with open(os.path.join(W, "triggers"), "a") as f: f.write(f"{t + DISPATCH_DELAY}\n")
        _sample(W, t)


def hook_sleep(W, secs):
    """fixtures/sleep: the ladder (or `connection up`) lets `secs` of simulated time pass"""
    now = int(_rd(W, "clock", "0")) + int(float(secs))
    fire_events(W, now)
    open(os.path.join(W, "clock"), "w").write(f"{now}\n")
    _sample(W, now)


# ----------------------------------------------------------------------------------------------------
class TWorld(M.World):
    def __init__(self, ladder, board, env_extra=None, shell="sh", nm_interval=0, nm_phase=0, dispatch=True, ethif_fix=0):
        super().__init__(ladder, board, 1, ethif_fix, shell, env_extra, False)
        self.nm_interval, self.nm_phase, self.dispatch = nm_interval, nm_phase, dispatch
        os.makedirs(f"{self.W}/run", exist_ok=True)
        json.dump({k: list(v) for k, v in self.roles.items()}, open(f"{self.W}/roles.json", "w"))
        json.dump([], open(f"{self.W}/timeline.json", "w"))
        for f in ("samples", "triggers", "systemctl.log"): open(f"{self.W}/{f}", "w").close()
        open(f"{self.W}/bin/systemctl", "w").write('#!/bin/sh\necho "$*" >> "$SIM_W/systemctl.log"\n'); os.chmod(f"{self.W}/bin/systemctl", 0o755)
        self.t = M.T0

    def env(self, now):
        e = super().env(now)
        e.pop("GA_LADDER_RECHECK", None)      # the device default: the re-check is ON here
        e.pop("GA_UPLINK_STRIKE_GAP_S", None)  # the shipped values: 30 s between the two Ethernet strike probes ...
        e.pop("GA_LADDER_RESCAN_WAIT_S", None)  # ... and 8 s for a Wi-Fi rescan (both go through the sleep seam)
        e.update({
            "SIM_TIMING_PY": os.path.abspath(__file__), "SIM_SLEEP_BIN": os.path.join(M.FX, "sleep"), "SIM_UP_S": str(UP_S),
            "SIM_NMCLI": self.nmcli, "SIM_DISPATCH": "1" if self.dispatch else "0",
            "GA_LADDER_SLEEP": os.path.join(M.FX, "sleep"),
        })
        if self.nm_interval: e["SIM_NM_INTERVAL"] = str(self.nm_interval)
        return e

    def set_clock(self, t):
        self.t = t
        open(f"{self.W}/clock", "w").write(f"{t}\n")

    def start(self, events):
        """initial NetworkManager cache and the event timeline (seconds from T0)"""
        self.settle()
        verdict = _rd(f"{self.W}/world", "verdict", "full")
        open(f"{self.W}/vcache", "w").write(verdict + "\n")
        open(f"{self.W}/vcache.t", "w").write(f"{M.T0 - self.nm_phase}\n")
        json.dump([[M.T0 + t, r, s] for t, r, s in sorted(events)], open(f"{self.W}/timeline.json", "w"))
        self.set_clock(M.T0)


def run_timeline(ladder, board, init, events, phase, until, env=None, nm_interval=0, nm_phase=0, dispatch=True, shell="sh", boot_blocked=(), keep=False):
    """-> dict(samples, runs, log, nm, w). events: [(seconds from start, role, state)]; phase: first timer firing."""
    w = TWorld(ladder, board, env, shell, nm_interval, nm_phase, dispatch)
    try:
        for r in w.roles: w.set_state(r, init.get(r, "full"))
        for r in boot_blocked:      # a rung NetworkManager will not bring up by itself (an earlier `connection down`)
            open(f"{w.W}/world/blk/{w.name(r)}", "w").close()
        w.start(events)
        _sample(w.W, M.T0)
        timer = M.T0 + phase
        end_t = M.T0 + until
        runs = []
        while True:
            trig = sorted(int(x) for x in _rd(w.W, "triggers").split() if x)
            tl = json.load(open(f"{w.W}/timeline.json"))
            t = min([timer] + trig[:1])
            if tl and tl[0][0] <= min(t, end_t):     # a world event comes first: apply it now (a wired carrier loss runs the dispatcher)
                fire_events(w.W, tl[0][0], w.env(tl[0][0]))
                if int(_rd(w.W, "clock")) < tl[0][0]: w.set_clock(tl[0][0])
                continue
            if t >= end_t: break
            if trig and t == trig[0]:
                open(f"{w.W}/triggers", "w").write("\n".join(str(x) for x in trig[1:]) + ("\n" if trig[1:] else ""))
            t = max(t, int(_rd(w.W, "clock", str(M.T0))))
            fire_events(w.W, t, w.env(t))
            w.set_clock(t)
            _sample(w.W, t)
            pre = w.top()
            p = subprocess.run([*w.shell, w.ladder], env=w.env(t), capture_output=True, text=True)
            fire_events(w.W, int(_rd(w.W, "clock")), w.env(t))
            w.settle()
            end = int(_rd(w.W, "clock"))
            _sample(w.W, end)
            runs.append({"start": t, "end": end, "rc": p.returncode, "stderr": p.stderr.strip()[-200:], "pre": pre, "post": w.top()})
            # systemd DROPS a start request that arrives while the unit is running (it is not queued): a dispatcher start that fell
            # inside this run is gone; only the ladder's own end-of-run look at the carrier can still react
            keep = [x for x in sorted(int(x) for x in _rd(w.W, "triggers").split() if x) if x > end]
            open(f"{w.W}/triggers", "w").write("".join(f"{x}\n" for x in keep))
            timer = max(t + PERIOD, end)
        samples = [json.loads(l) for l in _rd(w.W, "samples").split("\n") if l]
        log = [l.split("|", 2) for l in _rd(w.W, "log.txt").split("\n") if l.count("|") >= 2]
        nm = [l.split(" ", 1) for l in _rd(w.W, "nm.log").split("\n") if " " in l]
        res = {"samples": samples, "runs": runs, "log": log, "nm": nm, "names": {r: w.name(r) for r in w.roles}, "final_top": w.top(),
               "final_state": w.get_state(w.top()) if w.top() else None, "dir": w.W}
        return res
    finally:
        if not keep: w.close()


# ----------------------------------------------------------------------------------------------------
# measurements
# ----------------------------------------------------------------------------------------------------
def recovery_s(res, t_fault, good=None, hold=PERIOD):
    """seconds from the fault until the default route is on a rung with internet and STAYS there for `hold` s"""
    smp = [s for s in res["samples"] if s[0] >= M.T0 + t_fault]
    for i, (t, top, st) in enumerate(smp):
        if top is None or st not in M.INTERNET or (good and top not in good): continue
        if all(x[1] == top and x[2] in M.INTERNET for x in smp[i:] if x[0] <= t + hold): return t - (M.T0 + t_fault)
    return None


def return_s(res, t_heal, role):
    """seconds from the heal until the device is on `role` and stays there for a tick"""
    smp = [s for s in res["samples"] if s[0] >= M.T0 + t_heal]
    for i, (t, top, st) in enumerate(smp):
        if top == role and all(x[1] == role for x in smp[i:] if x[0] <= t + PERIOD): return t - (M.T0 + t_heal)
    return None


def switches(res):
    return sum(1 for l in res["log"] if l[2].startswith("SWITCH seq="))


def parks(res):
    return sum(1 for l in res["log"] if "parked '" in l[2] and "for " in l[2] and l[1] == "warning")


# ----------------------------------------------------------------------------------------------------
# the scenarios. Bounds are derived by hand from the design:
#   T1  a failure is noticed at the next tick (<= 120 s), confirmed by two re-checks 60 s apart (+120 s), the switch costs UP_S
#       -> 120 + 120 + 10 = 250 (+10 margin). The OLD ladder needs three ticks: 120 + 240 + 10 = 370.
#   T2  the same with NetworkManager's cached verdict as shipped (interval 600): + up to 600 s until NM itself looks -> 860.
#   T3  a short outage (< 120 s of continuous failure) never switches, whatever the phase; a long one always does.
#   T4  carrier lost on the wired rung with no second route up: DISPATCH_DELAY + UP_S + margin = 30 s. Old: three ticks.
#   T5  carrier BACK on a parked healed rung: on it again within one tick + a verified switch (140 s). Old: the next park window.
# ----------------------------------------------------------------------------------------------------
PHASES = (1, 50, 100, 119)
B_T1 = 260
B_T2 = 860
B_T4 = 30
B_T5 = 140


def _job(a):
    """one timeline + its measurement (top level: runs in a pool)"""
    kind, ladder, shell, board, init, events, ph, until, kw, arg = a
    r = run_timeline(ladder, board, init, events, ph, until, shell=shell, **kw)
    if kind == "rec": return recovery_s(r, arg)
    if kind == "ret": return return_s(r, arg[0], arg[1])
    if kind == "park": return parks(r)
    if kind == "rel": return sum(1 for l in r["log"] if "carrier is back - the old score" in l[2])
    if kind == "sw": return switches(r)


def scenarios(ladder, shell="sh", jobs=0, only=None):
    """-> [(id, text, passed, detail)]; only = ids to run"""
    from multiprocessing import Pool
    out = []
    def add(i, text, ok, detail): out.append((i, text, bool(ok), detail))
    want = lambda i: only is None or i in only
    pool = Pool(jobs or os.cpu_count() or 2)
    def per_phase(kind, board, init, events, until, kw, arg, phases=None):
        return pool.map(_job, [(kind, ladder, shell, board, init, events, ph, until, kw(ph) if callable(kw) else kw, arg) for ph in (phases or PHASES)], chunksize=1)
    try:
        # --- T1 / T2: the customer Wi-Fi loses its internet while the dongle works (iHost)
        for tid, nm_i, bound, label in (("T1", 1, B_T1, "NetworkManager verdict fresh on every tick"), ("T2", 600, B_T2, "NetworkManager verdict as shipped (periodic check every 600 s); a REGRESSION BOUND only, the base ladder passes it too")):
            if not want(tid): continue
            vals = per_phase("rec", "ihost", {"spare": "full"}, [(1000, "prim", "dead")], 1500 if nm_i == 1 else 2400,
                             (lambda ph, nm_i=nm_i: dict(nm_interval=nm_i, nm_phase=(ph * 3) % 600 if nm_i > 1 else 0)), 1000)
            add(tid, f"Wi-Fi without internet, dongle works ({label}): on the dongle within {bound} s at every timer phase",
                all(v is not None and v <= bound for v in vals), f"seconds per phase {list(PHASES)}: {vals}")
        # --- T3: a short outage must not switch; a long one must
        for dur, expect in ((100, False), (110, False), (300, True)):
            if not want(f"T3-{dur}"): continue
            sw = per_phase("park", "ihost", {"spare": "full"}, [(1000, "prim", "dead"), (1000 + dur, "prim", "full")], 1000 + dur + 500, dict(nm_interval=1), None)
            add(f"T3-{dur}", f"Wi-Fi outage of {dur} s: " + ("parked at every phase (the check is not dead)" if expect else "never parked at any phase (no flapping on a blip)"),
                all(n > 0 for n in sw) if expect else all(n == 0 for n in sw), f"parks per phase {list(PHASES)}: {sw}")
        # --- T3b: the NEW switch window, written down as intended. An outage must be seen failing for 120 s in a row: it is first seen at
        # the next timer run (phase 41: run at +1 s; phase 39: run at -1 s, next at +119 s), then re-checked twice, 60 s apart.
        for dur, best_parks, worst_parks in ((125, True, False), (150, True, False), (200, True, False), (250, True, True)):
            if not want(f"T3-{dur}"): continue
            sw = per_phase("park", "ihost", {"spare": "full"}, [(1000, "prim", "dead"), (1000 + dur, "prim", "full")], 1000 + dur + 500, dict(nm_interval=1), None, phases=(41, 39))
            add(f"T3-{dur}", f"Wi-Fi outage of {dur} s: parked when first seen at once (phase 41) = {best_parks}, when first seen after 119 s (phase 39) = {worst_parks}",
                (sw[0] > 0) == best_parks and (sw[1] > 0) == worst_parks, f"parks at phase 41 / 39: {sw}")
        # --- T4: carrier lost, no second route comes up by itself (the modem rung was taken down earlier and NetworkManager will not retry it)
        vals = per_phase("rec", "dsgw", {"spare": "full"}, [(1000, "prim", "nocarrier")], 1500, dict(nm_interval=1, boot_blocked=("spare",)), 1000) if want("T4") else None
        if vals is not None: add("T4", f"cable pulled, no second route up (shipped defaults): on the modem within {B_T4} s at every timer phase", all(v is not None and v <= B_T4 for v in vals), f"seconds per phase {list(PHASES)}: {vals}")
        # --- T5: cable replugged on a parked, healed Ethernet while the modem carries
        vals = per_phase("ret", "dsgw", {"prim": "dead", "spare": "lim1"}, [(1900, "prim", "nocarrier"), (1960, "prim", "full")], 2600, dict(nm_interval=1), (1960, "prim")) if want("T5") else None
        if vals is not None: add("T5", f"cable replugged on a parked Ethernet while the modem does not work (shipped defaults): back on it within {B_T5} s at every timer phase", all(v is not None and v <= B_T5 for v in vals), f"seconds per phase {list(PHASES)}: {vals}")
        # --- T6: the cable comes back but the upstream is still dead (a switch or router that reboots): an edge every 11 min for 3 h.
        # A trial that failed blocks the early release of that profile for 60 min; the normal park window still applies.
        if want("T6"):
            edges = [e for k in range(15) for e in ((1900 + 660 * k, "prim", "nocarrier"), (1960 + 660 * k, "prim", "dead"))]
            n = per_phase("rel", "dsgw", {"prim": "dead", "spare": "lim1"}, edges, 12400, dict(nm_interval=1), None, phases=(1,))[0]
            add("T6", "cable returns every 11 min, upstream dead: at most one early release per 60 min (3 in 3 h), at least the first", 1 <= n <= 3, f"early releases in 3 h: {n}")
        # --- T6b: a trial that SUCCEEDS clears the block: dead upstream, edge (fails, block), upstream heals, the normal window brings the
        # Ethernet back (success), it dies again, edge while the old block would still stand -> released again (2 releases in all)
        if want("T6b"):
            ev = [(1900, "prim", "nocarrier"), (1960, "prim", "dead"), (3000, "prim", "full"), (4300, "prim", "dead"), (4800, "prim", "nocarrier"), (4860, "prim", "dead")]
            n = per_phase("rel", "dsgw", {"prim": "dead", "spare": "lim1"}, ev, 6000, dict(nm_interval=1), None, phases=(1,))[0]
            add("T6b", "a trial that succeeded cleared the block: the next carrier return releases again (2 early releases)", n == 2, f"early releases: {n}")
    finally:
        pool.close(); pool.join()
    return out


# mutants of the NEW code: each must turn its own timing scenario red, the head stays green on it (rules 6, 45, 50)
TIMING_MUTANTS = [
    ("TM1-no-recheck", "the fast re-check is off by default", 'RECHECK="${GA_LADDER_RECHECK:-1}"', 'RECHECK="${GA_LADDER_RECHECK:-0}"', "T1"),
    ("TM2-recheck-too-eager", "the re-check comes after 10 s: two strikes in 20 s", 'RECHECK_S="${GA_LADDER_RECHECK_S:-60}"', 'RECHECK_S="${GA_LADDER_RECHECK_S:-10}"', "T3-100"),
    ("TM3-carrier-loss-waits", "a lost carrier still waits for the strike threshold", '_strikes=$FAIL_THRESHOLD; echo "$_strikes" > "$STATE"', ':', "T4"),
    ("TM5-no-trial-block", "a failed trial blocks nothing (block 0 s)", 'CARRIER_BLOCK_S="${GA_LADDER_CARRIER_BLOCK_S:-3600}"', 'CARRIER_BLOCK_S="${GA_LADDER_CARRIER_BLOCK_S:-0}"', "T6"),
    ("TM6-success-keeps-block", "a successful trial does not clear the block", '    _tk=$(park_key "$1"); rm -f "$TRIAL_D/$_tk" "$BLOCK_D/$_tk"', '    _tk=$(park_key "$1"); rm -f "$TRIAL_D/$_tk"', "T6b"),
    ("TM4-stale-score-kept", "a returning carrier does not drop the old score / park", '[ "$_cp" = 0 ] && [ "$_cc" = 1 ] || return 0', 'return 0', "T5"),
]


def timing_mutants(ladder, shell, jobs, rep):
    import tempfile
    tmp = tempfile.mkdtemp(prefix="ladder-tmut-")
    try:
        src = open(ladder).read()
        for mid, why, old, new, sid in TIMING_MUTANTS:
            if src.count(old) != 1:
                rep.bad(f"timing mutant {mid} does not apply", f"{src.count(old)} occurrences of its target, expected 1"); continue
            dst = os.path.join(tmp, mid + ".sh"); open(dst, "w").write(src.replace(old, new))
            mu = scenarios(dst, shell, jobs, only=[sid])
            hd = scenarios(ladder, shell, jobs, only=[sid])
            if mu and hd and not mu[0][2] and hd[0][2]: rep.ok(f"timing mutant {mid} ({why}): {sid} red ({mu[0][3][:90]}); green on the head")
            else: rep.bad(f"timing mutant {mid} ({why})", f"expected {sid} red on the mutant and green on the head; mutant={[(x[0], x[2]) for x in mu]} head={[(x[0], x[2]) for x in hd]}")
    finally:
        import shutil; shutil.rmtree(tmp, ignore_errors=True)


def main():
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--hook-sleep", nargs=2, metavar=("W", "SECS"))
    ap.add_argument("--ladder")
    ap.add_argument("--shell", default="sh")
    ap.add_argument("--jobs", type=int, default=0)
    a = ap.parse_args()
    if a.hook_sleep:
        hook_sleep(*a.hook_sleep); return
    bad = 0
    for i, text, ok, detail in scenarios(a.ladder, a.shell.split(), a.jobs):
        print(f"  {'PASS' if ok else 'FAIL'}  {i}: {text}\n        {detail}")
        bad += 0 if ok else 1
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
