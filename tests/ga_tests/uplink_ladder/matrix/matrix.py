#!/usr/bin/env python3
"""Scenario-matrix simulation of the REAL ga-uplink-ladder (Odoo #2358), invariants I0..I8.

The ladder script runs UNMODIFIED, once per simulated 120 s tick, against a stateful world.
Only the seam is simulated (fixtures/): nmcli, ip, the per-path probe, mmcli, logger, and
the clock (GA_LADDER_NOW). Never the ladder (working-method rule 8).

Boards                      rungs (best first)
  ihost   : home-wifi (prio 10, wlan0)      GA-5320 = OpenStick dongle (metered, same radio)
  dsgw    : Wired connection 1 (end0)       DSGW-210 LTE (gsm on ttyUSB2, IP iface ppp0, BUILTIN_MODEM=1)
  ihost3  : Wired connection 1 (eth0)       home-wifi      GA-5320
Medium states a rung can be in over time
  full       NM full, probes 3/3                 lim3  NM limited, probes 3/3 (carries internet)
  lim1       NM limited, probes 1/3              dead  NM limited, probes 0/3
  nocarrier  no cable / SSID out of range / no usable modem
  nodhcp     carrier, profile activates, no default route
NM model: every autoconnect profile with a medium is activated (modem in PARALLEL with Ethernet,
route metric ranks them); one radio per Wi-Fi device; `connection down` blocks a profile until it
is brought up (or, NM_EAGER=1, until its autoconnect is switched back on).
"""
import argparse, json, os, re, shutil, subprocess, sys, tempfile, time
from multiprocessing import Pool

HERE = os.path.dirname(os.path.abspath(__file__))
FX = os.path.join(HERE, "fixtures")
TICK = 120
T0 = 1_800_000_000
STATES = ["full", "lim3", "lim1", "dead", "nocarrier", "nodhcp"]
ROUTEABLE = ("full", "lim3", "lim1", "dead")
INTERNET = ("full", "lim3")

BOARDS = {
    "ihost": {"modem": 0, "ethif": None, "roles": [
        ("prim", "home-wifi", "802-11-wireless", "wlan0", "wlan0", 600, 10),
        ("spare", "GA-5320", "802-11-wireless", "wlan0", "wlan0", 600, 0)]},
    "dsgw": {"modem": 1, "ethif": "end0", "roles": [
        ("prim", "Wired connection 1", "802-3-ethernet", "end0", "end0", 100, 0),
        ("spare", "DSGW-210 LTE", "gsm", "ttyUSB2", "ppp0", 700, 0)]},
    "ihost3": {"modem": 0, "ethif": "eth0", "roles": [
        ("eth", "Wired connection 1", "802-3-ethernet", "eth0", "eth0", 100, 0),
        ("prim", "home-wifi", "802-11-wireless", "wlan0", "wlan0", 600, 10),
        ("spare", "GA-5320", "802-11-wireless", "wlan0", "wlan0", 600, 0)]},
}
PARK = {"ihost": 900, "ihost3": 900, "dsgw": 600}      # COOLDOWN_S / GA_LADDER_MODEM_BACK_S of the code under test
UNSCORED_STAY_S = 1800

# --- field-configuration layouts (Odoo #2385, 2026-12-20): the iHost as it is REALLY configured -------------------------------
# ihx-<E><c?><d?>   E = e: Ethernet profile with autoconnect=yes (enabled by the fm; the cable may or may not be in)
#                       o: Ethernet profile present but autoconnect=no (the shipped default, "Ethernet off")
#                   c = a customer Wi-Fi profile ('home-wifi', priority 10)       d = the SIM dongle profile
# EVERY layout carries the image's install Wi-Fi ('GreenAutarky-Install', priority -10, seeded by the image) and names the dongle
# profile as ga-openstick-autoconnect does ('openstick-auto', priority -20) - the old boards call it 'GA-5320', a name the field never has.
ORDER = ("eth", "prim", "inst", "spare")         # rank, best first (Ethernet > customer Wi-Fi > install Wi-Fi > dongle)
def _ihx_roles(e, c, d):
    r = []
    if e in "eo": r.append(("eth", "Wired connection 1", "802-3-ethernet", "eth0", "eth0", 100, 0))
    if c: r.append(("prim", "home-wifi", "802-11-wireless", "wlan0", "wlan0", 600, 10))
    r.append(("inst", "GreenAutarky-Install", "802-11-wireless", "wlan0", "wlan0", 600, -10))
    if d: r.append(("spare", "openstick-auto", "802-11-wireless", "wlan0", "wlan0", 600, -20))
    return r
LAYOUTS = []
for _e in "eo":
    for _c in (0, 1):
        for _d in (0, 1):
            _k = f"ihx-{_e}{'c' if _c else ''}{'d' if _d else ''}"
            BOARDS[_k] = {"modem": 0, "ethif": "eth0", "roles": _ihx_roles(_e, _c, _d), "off": (["eth"] if _e == "o" else [])}
            PARK[_k] = 900
            LAYOUTS.append(_k)

# --- the stated bounds (pinned constants, derived from the code; NOT read from the ladder, rule 7) -------------
def bounds(board):
    p = PARK[board]
    return {
        "I1": 2 * p + 2 * TICK,          # on a 0/3 rung while another has 3/3: <= 2 park windows + 2 ticks
        "I5": 3 * p + 2 * TICK,          # ... while another has >0/3: <= 3 park windows + 2 ticks
        "I4_window": 15,                 # two trials of a dead higher-ranked rung >= 1800 s apart (the ladder's own RETURN_GAP_S) in a steady world
        "I4_tick": 2,                    # SWITCH lines per tick
        "I6a": 2,                        # ticks ending without default route that the LADDER caused (consecutive)
        "I6b": 6,                        # world-caused: 3 strikes + one TRIED-bar round (2) + 1 ticks
        "I7_healthy_gap": 15,            # a healthy SIM rung carrying the device: <= 1 probe per 1800 s
        "I8": UNSCORED_STAY_S + p + 3 * TICK,   # on a limited rung while another is `full`: N1 stay + park window + 3 ticks
        "I9": (PARK["dsgw"] + 2 * TICK) if board == "dsgw" else 2 * p + 2 * TICK,   # healed higher rung is back while the rung we stand on is `full`: 1 park window + 2 ticks (modem board; F5), 2 windows + 2 ticks (iHost)
        "I9_lim": (2 * PARK["dsgw"] + 2 * TICK) if board == "dsgw" else 2 * p + 2 * TICK,   # ... while the rung we stand on is limited: the #2358 hold may add one window ("<= ~20 min")
        "I10": 900,                      # #2358 stay: a limited-but-working rung (probes>0) is not left for a worse one before SCORE_MAX_AGE_S (900 s)
        "I11": UNSCORED_STAY_S + 2 * p + 3 * TICK,   # N1: a spare the ladder cannot rule out is tried within the unscored stay + 2 park windows + 3 ticks
    }


class Replay:
    """a saved trace, judged again without simulating (judge() needs only these members)"""
    def __init__(self, board, trace):
        self.board, self.trace, self.b = board, trace, BOARDS[board]
        self.roles = {r[0]: r for r in self.b["roles"]}
    def name(self, role): return self.roles[role][1]


class World:
    def __init__(self, ladder, board, eager=1, ethif_fix=0, shell="sh", env_extra=None, keep=False):
        import shlex
        self.ladder, self.board, self.eager = ladder, board, eager
        self.shell = shlex.split(shell) if isinstance(shell, str) else list(shell)
        self.ethif_fix, self.env_extra, self.keep = ethif_fix, env_extra or {}, keep
        self.b = BOARDS[board]
        self.roles = {r[0]: r for r in self.b["roles"]}
        self.W = tempfile.mkdtemp(prefix="ladder-matrix-")
        w = self.W
        for d in ("world/st", "world/act", "world/blk", "world/auto", "world/met", "run", "persist", "sys", "bin"):
            os.makedirs(os.path.join(w, d), exist_ok=True)
        with open(os.path.join(w, "world/rungs"), "w") as f:
            for role, name, typ, dev, ipif, met, prio in self.b["roles"]:
                f.write(f"{name}|{typ}|{dev}|{ipif}|{met}|{prio}\n")
                open(f"{w}/world/auto/{name}", "w").write("no\n" if role in self.b.get("off", ()) else "yes\n")
                os.makedirs(f"{w}/sys/{dev}", exist_ok=True)
                open(f"{w}/sys/{dev}/carrier", "w").write("1\n")
        shutil.copy(os.path.join(FX, "logger"), os.path.join(w, "bin/logger"))
        self.modem_name = next((r[1] for r in self.b["roles"] if r[2] == "gsm"), "")
        self.nmcli = os.path.join(FX, "nmcli")
        self.off = {"nm.log": 0, "log.txt": 0, "probe.log": 0}
        self.trace = []
        for f in self.off: open(os.path.join(w, f), "w").close()

    def close(self):
        if not self.keep: shutil.rmtree(self.W, ignore_errors=True)

    def name(self, role): return self.roles[role][1]

    def set_state(self, role, st):
        _, name, typ, dev, ipif, met, prio = self.roles[role]
        old = self.get_state(role)
        open(f"{self.W}/world/st/{name}", "w").write(st + "\n")
        open(f"{self.W}/sys/{dev}/carrier", "w").write(("0" if st == "nocarrier" else "1") + "\n")
        if old == "nocarrier" and st != "nocarrier":      # the medium is back: NM looks at the profile afresh
            try: os.remove(f"{self.W}/world/blk/{name}")
            except FileNotFoundError: pass

    def get_state(self, role):
        try: return open(f"{self.W}/world/st/{self.name(role)}").read().strip()
        except FileNotFoundError: return ""

    def env(self, now):
        # no host GA_* reaches the simulated device (a developer shell must not turn "default" into non-default);
        # every GA_* the ladder needs is set below
        e = {k: v for k, v in os.environ.items() if not k.startswith("GA_")}
        e.update({
            "PATH": f"{self.W}/bin:" + e["PATH"], "SIM_W": self.W, "SIM_NMCLI": self.nmcli, "NM_EAGER": str(self.eager),
            "SIM_MODEM": self.modem_name if self.b["modem"] else "",
            "GA_NMCLI": self.nmcli, "GA_IP": os.path.join(FX, "ip"),
            "GA_UPLINK_PATH_PROBE": os.path.join(FX, "path-probe"), "GA_MMCLI": os.path.join(FX, "mmcli"),
            "GA_SHARE_PUBLISH": os.path.join(FX, "publish"),
            "GA_BOARD_CONF": "/nonexistent", "GA_MODEM_HW": f"{self.W}/nohw",
            "GA_LADDER_STATE": f"{self.W}/run/state", "GA_LADDER_BOOT_MARK": f"{self.W}/run/booted",
            "GA_LADDER_PARK_DIR": f"{self.W}/run/parked", "GA_LADDER_TRIED_DIR": f"{self.W}/run/tried",
            "GA_LADDER_STATUS": f"{self.W}/run/status.json", "GA_LADDER_SYS_NET": f"{self.W}/sys",
            "GA_UPLINK_HIST_DIR": f"{self.W}/persist/ga-uplink.d",
            "GA_UPLINK_STRIKE_GAP_S": "0", "GA_LADDER_RESCAN_WAIT_S": "0", "GA_LADDER_NOW": str(now),
            # The tick matrix judges the per-tick strike logic: one strike per 120 s run (the behaviour its known findings and
            # mutant scenarios were established on). The device default (fast re-check inside a run, Odoo #2373) is covered by
            # the scenarios that set GA_LADDER_RECHECK=1, by the healthy-device golden run both ways, and by matrix/timing.py.
            "GA_LADDER_RECHECK": os.environ.get("MATRIX_RECHECK", "0"),   # MATRIX_RECHECK=1: run the WHOLE matrix with the device default
        })
        if self.b["modem"]: e["GA_BUILTIN_MODEM"] = "1"
        # The board's wired interface comes from ga-board.conf (GA_ETH_IFACE; end0 on the DSGW), as on a device. Before
        # F-A was fixed the ladder ignored it; ethif_fix=1 additionally sets the explicit override (both must agree).
        if self.b["ethif"]: e["GA_ETH_IFACE"] = self.b["ethif"]
        if self.ethif_fix and self.b["ethif"]: e["GA_UPLINK_ETH_IF"] = self.b["ethif"]
        e.update(self.env_extra)
        return e

    def settle(self):
        subprocess.run([self.nmcli, "__settle"], env=self.env(0), capture_output=True)

    def route_roles(self):
        try: names = open(f"{self.W}/world/route.names").read().split("\n")
        except FileNotFoundError: return []
        by = {r[1]: r[0] for r in self.b["roles"]}
        return [by[n] for n in names if n in by]

    def top(self):
        r = self.route_roles(); return r[0] if r else None

    def reboot(self):
        shutil.rmtree(f"{self.W}/run", ignore_errors=True); os.makedirs(f"{self.W}/run")
        for d in ("act", "blk", "met"):
            for f in os.listdir(f"{self.W}/world/{d}"): os.remove(f"{self.W}/world/{d}/{f}")

    def new_lines(self, f):
        with open(f"{self.W}/{f}") as fh:
            fh.seek(self.off[f]); data = fh.read(); self.off[f] = fh.tell()
        return [l for l in data.split("\n") if l]

    def tick(self, k, events, reboot):
        t = T0 + k * TICK
        for role, st in events: self.set_state(role, st)
        if reboot: self.reboot()
        self.settle()
        pre = self.top()
        states = {r: self.get_state(r) for r in self.roles}
        cmd = [*self.shell, self.ladder]
        if "busybox" in self.shell[0]: cmd = [*self.shell, os.path.join(FX, "busybox-wrap"), self.ladder]   # ash prefers its own `logger` applet over PATH
        p = subprocess.run(cmd, env=self.env(t), capture_output=True, text=True)
        self.settle()
        post = self.top()
        rec = {
            "k": k, "t": t, "ev": bool(events) or bool(reboot), "reboot": bool(reboot), "rc": p.returncode, "states": states,
            "pre": pre, "post": post,
            "nm": [l.split(" ", 1)[1] for l in self.new_lines("nm.log") if " " in l],
            "log": [tuple(l.split("|", 2)) for l in self.new_lines("log.txt") if l.count("|") >= 2],
            "probes": [(l.split()[1], int(l.split()[2].split("|")[0]), l.split("|", 1)[1]) for l in self.new_lines("probe.log")],
            "stderr": p.stderr.strip()[-300:],
        }
        self.trace.append(rec)
        return rec


def run_scenario(ladder, board, init, events=(), reboots=(), ticks=180, eager=1, ethif_fix=0, shell="sh",
                 env_extra=None, keep=False):
    w = World(ladder, board, eager, ethif_fix, shell, env_extra, keep)
    try:
        for r in w.roles: w.set_state(r, init.get(r, "full"))
        w.settle()
        ev = {}
        for k, r, s in events: ev.setdefault(k, []).append((r, s))
        for k in range(ticks): w.tick(k, ev.get(k, []), k in reboots)
        return w
    except BaseException:
        w.close(); raise


def sname(board, init, events, reboots, eager, ethif_fix, ticks, label=""):
    s = board + ":" + ",".join(f"{r}={v}" for r, v in sorted(init.items()))
    if label: s += "|" + label
    elif events: s += "|" + ",".join(f"{r}@{k}={v}" for k, r, v in events)
    if reboots: s += "|reboot@" + ",".join(map(str, reboots))
    if not eager: s += "|lazyNM"
    if ethif_fix: s += "|ethiffix"
    return s + f"|{ticks}t"


# ---------------------------------------------------------------------------------------------------
# invariants
# ---------------------------------------------------------------------------------------------------
def runs_of(flags):
    out, n, s = [], 0, 0
    for i, f in enumerate(list(flags) + [False]):
        if f:
            if n == 0: s = i
            n += 1
        elif n: out.append((s, n)); n = 0
    return out


def judge(w):
    """-> {invariant: [message, ...]} (empty dict = all hold), info"""
    tr, board = w.trace, w.board
    B = bounds(board)
    bad = {}
    def flag(inv, k, msg): bad.setdefault(inv, []).append(f"t{k}: {msg}")
    n = len(tr)
    S = lambda rec, r: rec["states"][r]
    simname = {w.name("spare")} if "spare" in w.roles else set()
    avail = [r for r in w.roles if r not in w.b.get("off", ())]     # a profile with autoconnect=no is no rung (Ethernet default-off)
    nm_ = lambda rec: rec["nm"]
    text = lambda rec: "\n".join(f"{l[1]}|{l[2]}" for l in rec["log"])

    # I0 the script itself: exit 0 and no shell error
    for rec in tr:
        if rec["rc"] != 0 or re.search(r"unbound variable|syntax error|not found|Illegal", rec["stderr"]):
            flag("I0", rec["k"], f"rc={rec['rc']} stderr={rec['stderr'][:120]!r}"); break

    # I1 / I5: parked on a 0/3 rung while another rung carries internet (I1: 3/3, I5: any >0/3)
    for inv, good in (("I1", INTERNET), ("I5", INTERNET + ("lim1",))):
        fl = [rec["post"] is not None and S(rec, rec["post"]) == "dead"
              and any(S(rec, r) in good for r in avail if r != rec["post"]) for rec in tr]
        for s, ln in runs_of(fl):
            if ln * TICK > B[inv]:
                flag(inv, s, f"on a 0/3 rung '{tr[s]['post']}' for {ln * TICK}s (> {B[inv]}s) while another rung had {'3/3' if inv == 'I1' else '>0/3'} probes")

    # I2: every mutation of the ladder is logged with its reason (warning/notice), nothing silent
    gap_hits = 0
    for rec in tr:
        tx = text(rec)
        for c in nm_(rec):
            m = re.match(r"connection down (.+)$", c)
            if m and not re.search(r"warning\|parked '" + re.escape(m.group(1)) + r"' for \d+s \S.*\S", tx):
                flag("I2", rec["k"], f"'{c}' without a warning 'parked ... — <reason>' line")
            m = re.match(r"connection modify (.+) connection\.autoconnect no$", c)
            if m and not re.search(r"warning\|parked '" + re.escape(m.group(1)) + "'", tx):
                flag("I2", rec["k"], f"'{c}' without a warning 'parked' line")
            m = re.match(r"(?:-w \d+ )?connection up (.+)$", c)
            if m and not re.search(r"warning\|SWITCH seq=\d+ from=.* to=" + re.escape(m.group(1)) + r" reason=\S", tx):
                flag("I2", rec["k"], f"'{c}' without a 'SWITCH ... to={m.group(1)} reason=<text>' warning")
            if re.match(r"device (modify|reapply) ", c) and not re.search(r"warning\|SWITCH seq=\d+ .* reason=\S", tx):
                flag("I2", rec["k"], f"'{c}' without a SWITCH warning")
            if re.match(r"connection modify .* connection\.autoconnect yes$", c) and not re.search(r"notice\|(unparked|restored autoconnect)", tx):
                flag("I2", rec["k"], f"'{c}' without an unparked/restored notice")
    for i in range(1, n):          # a route-owner change NM made between two ticks must be seen (documented gap: the tick after our own switch)
        a, c = tr[i - 1], tr[i]
        if a["post"] is not None and c["pre"] != a["post"] and not c["reboot"]:
            if any("observed:" in l[2] for l in c["log"]): continue
            if any(re.search(r"connection (up|down) ", x) for x in a["nm"]): gap_hits += 1
            else: flag("I2b", c["k"], f"route owner moved '{a['post']}'->'{c['pre']}' between ticks with no 'observed' SWITCH line")

    # I4: no flapping. SWITCH lines per tick; ladder-made route-owner changes per 1800 s of a steady world
    for rec in tr:
        c = sum(1 for l in rec["log"] if l[2].startswith("SWITCH seq="))
        if c > B["I4_tick"]: flag("I4", rec["k"], f"{c} SWITCH lines in one tick")
    # I4: a HARM RUN = ticks on which the device is on a dead rung or has no default route although another rung carries internet.
    # The ladder makes harm runs by TRYING a rung it cannot know is bad (return / modem-return trial). Two harm runs that start
    # less than RETURN_GAP_S (1800 s, the ladder's own anti-flap constant for returns) apart in a steady world = a loop.
    order = [r for r in ORDER if r in avail]
    harm = [(rec["post"] is None or S(rec, rec["post"]) in ("dead", "nodhcp"))
            and any(S(rec, r) in INTERNET for r in avail if r != rec["post"]) for rec in tr]
    starts = [s for s, ln in runs_of(harm) if s > 0 and not tr[s]["ev"] and not tr[s - 1]["ev"]]
    for a_, b_ in zip(starts, starts[1:]):
        if b_ - a_ < B["I4_window"] and not any(tr[j]["ev"] for j in range(a_, b_ + 1)):
            flag("I4", a_, f"harm run (device on a dead rung / no default route while another rung has internet) starts at t{a_} and again at t{b_}: {(b_ - a_) * TICK}s apart (< {B['I4_window'] * TICK}s) - each costs the device its internet for a tick"); break

    # I10: the #2358 stay. Standing on a limited-but-working rung (probes > 0, NM says limited), the ladder does not move the device
    # to a worse rung (dead / no route) before SCORE_MAX_AGE_S - the parked rung's last score is fresh until then.
    for s, ln in runs_of([rec["post"] is not None and S(rec, rec["post"]) in ("lim3", "lim1") for rec in tr])[:1]:   # the FIRST stand only: later ones are the loop of I4
        j = s + ln
        if board == "dsgw" and tr[s]["post"] == "spare" and j < n and (tr[j]["post"] is None or S(tr[j], tr[j]["post"]) in ("dead", "nodhcp")) \
                and not any(tr[x]["ev"] for x in range(s, j + 1)) and (j - s) * TICK < B["I10"]:
            flag("I10", s, f"left a limited-but-working rung '{w.name(tr[s]['post'])}' ({S(tr[s], tr[s]['post'])}) after {(j - s) * TICK}s for a worse one (< {B['I10']}s, the #2358 stay)")

    # I11: N1 liveness. On a limited rung, a spare that has carrier but was never tried is tried (a `connection up` of it) within the bound.
    fl, last_try = [], {}
    for rec in tr:
        on = rec["post"]
        others = [r for r in avail if on is not None and r != on and S(rec, r) in ("full", "lim3", "lim1", "dead", "nodhcp")]
        fl.append(on is not None and S(rec, on) in ("lim3", "lim1") and bool(others))
    demoting = any(c.startswith("device modify") for rec in tr for c in rec["nm"])   # failover by metric: the spare is already up and probed every tick
    for s, ln in ([] if demoting else runs_of(fl)):
        t_last = s
        for x in range(s, s + ln):
            if any(re.match(r"(?:-w \d+ )?connection up ", c) for c in tr[x]["nm"]): t_last = x
            elif (x - t_last) * TICK > B["I11"]:
                flag("I11", s, f"on limited rung '{w.name(tr[s]['post'])}' for {(x - s) * TICK}s without ever trying a spare that has carrier (> {B['I11']}s)"); break

    # I6: default route
    usable = lambda rec: any(S(rec, r) in ROUTEABLE for r in avail)
    nr = [rec["post"] is None and usable(rec) for rec in tr]
    for s, ln in runs_of(nr):
        cause_ladder = tr[s]["pre"] is not None
        if cause_ladder and ln >= B["I6a"]:
            flag("I6a", s, f"the ladder left the device without a default route for {ln} ticks")
        if ln > B["I6b"]:
            flag("I6b", s, f"no default route for {ln} ticks ({ln * TICK}s) while a routeable rung existed (> {B['I6b']})")

    # I7: SIM rungs. (a) a SIM rung that is not carrying the device is never probed (b) a healthy SIM rung carrying it: <= 1 probe / 1800 s
    for rec in tr:
        for iface, nn, rg in rec["probes"]:
            if rg in simname and (rec["pre"] is None or w.name(rec["pre"]) != rg) and (rec["post"] is None or w.name(rec["post"]) != rg):
                flag("I7a", rec["k"], f"probe of the standby SIM rung '{rg}' ({iface}, {nn} attempts) while '{w.name(rec['pre']) if rec['pre'] else None}' carries the device")
    hk = [rec["k"] for rec in tr if any(rg in simname for _, _, rg in rec["probes"]) and rec["post"] is not None
          and w.name(rec["post"]) in simname and S(rec, rec["post"]) == "full" and rec["pre"] == rec["post"]
          and not any(l[2].startswith("SWITCH") for l in rec["log"])]
    for k in hk:
        if len([x for x in hk if k <= x < k + B["I7_healthy_gap"]]) > 1:
            flag("I7b", k, "healthy SIM rung carrying the device probed twice within 1800 s"); break

    # I8: on a limited rung (3/3 or 1/3 probes) while another rung is `full`
    fl = [rec["post"] is not None and S(rec, rec["post"]) in ("lim3", "lim1")
          and any(S(rec, r) == "full" for r in avail if r != rec["post"]) for rec in tr]
    for s, ln in runs_of(fl):
        if ln * TICK > B["I8"]:
            flag("I8", s, f"on limited rung '{tr[s]['post']}' ({S(tr[s], tr[s]['post'])}) for {ln * TICK}s (> {B['I8']}s) while another rung was full")
    # I9: a higher-ranked rung that is `full` again carries the device again (Ethernet > customer Wi-Fi > SIM)
    order = [r for r in ORDER if r in avail]
    for hi in order[:-1]:
        for tag, cond, bnd in (("full", lambda r: r == "full", B["I9"]), ("limited", lambda r: r != "full", B["I9_lim"])):
            fl = [rec["post"] is not None and rec["post"] != hi and order.index(rec["post"]) > order.index(hi)
                  and S(rec, hi) == "full" and cond(S(rec, rec["post"])) for rec in tr]
            for s, ln in runs_of(fl):
                if ln * TICK > bnd:
                    flag("I9", s, f"healed '{w.name(hi)}' is full but the device stays on lower rung '{w.name(tr[s]['post'])}' ({tag}) for {ln * TICK}s (> {bnd}s)")
    # I14: no silent stay (Odoo #2385, F-E). A higher-ranked rung that is `full` again and in range, with the device standing on a lower
    # rung that is `full` too, for more than 14 ticks (one park window + the return guards): the ladder must SAY something about that rung
    # in the run (a `return:` line - waiting, in range, no carrier ...). A stay without a single log line is a decision nobody can read.
    # Not judged on the modem board (its return path is the park-window one and logs differently).
    if not w.b["modem"]:
        order = [r for r in ORDER if r in avail] or [r for r in ("eth", "prim", "spare") if r in w.roles]
        for hi in order[:-1]:
            fl = [rec["post"] is not None and rec["post"] != hi and rec["post"] in order and order.index(rec["post"]) > order.index(hi)
                  and S(rec, hi) == "full" and S(rec, rec["post"]) == "full" for rec in tr]
            for s, ln in runs_of(fl):
                if ln > 14 and not any(w.name(hi) in l[2] and "return" in l[2] for x in range(s, s + ln) for l in tr[x]["log"]):
                    flag("I14", s, f"healed '{w.name(hi)}' is full for {ln} ticks while the device stays on '{w.name(tr[s]['post'])}' and the ladder logs nothing about '{w.name(hi)}'")
    # I13: no needless switch. Leaving a rung that is `full` (and has been for 3 ticks, no world event since) for a lower-ranked one
    # is a switch the world did not ask for (a healthy device must cost nothing: no probe storm, no park, no reconnect).
    nm2role = {w.name(r): r for r in w.roles}
    rank = lambda r: ORDER.index(r) if r in ORDER else 99
    for i, rec in enumerate(tr):
        if i < 3 or any(tr[j]["ev"] for j in range(i - 2, i + 1)): continue
        for l in rec["log"]:
            m = re.match(r"SWITCH seq=\d+ from=(.+?) to=(.+?) reason=", l[2])
            if not m or m.group(1) not in nm2role or m.group(2) not in nm2role: continue
            f_, t_ = nm2role[m.group(1)], nm2role[m.group(2)]
            if S(tr[i - 1], f_) == "full" and S(rec, f_) == "full" and rank(t_) > rank(f_):
                flag("I13", rec["k"], f"needless switch away from healthy rung '{m.group(1)}' to lower-ranked '{m.group(2)}' (no world event for 3 ticks)")
    return bad, {"gap_hits": gap_hits}


# ---------------------------------------------------------------------------------------------------
# timings measured on a scenario: ticks from a world event until the device is on the wanted rung
# ---------------------------------------------------------------------------------------------------
def first_post(w, role, k0):
    for rec in w.trace:
        if rec["k"] >= k0 and rec["post"] == role: return rec["k"] - k0
    return None


# ---------------------------------------------------------------------------------------------------
# scenario sets
# ---------------------------------------------------------------------------------------------------
def S_(board, init, events=(), reboots=(), ticks=180, eager=1, ethif_fix=0, label="", env=None):
    return dict(board=board, init=dict(init), events=list(events), reboots=list(reboots), ticks=ticks, eager=eager,
                ethif_fix=ethif_fix, label=label, env=dict(env or {}))


def full_matrix():
    return old_full_matrix() + class_matrix()


def old_full_matrix():
    out = []
    for b in ("ihost", "dsgw"):
        for p in STATES:
            for s in STATES:
                out.append(S_(b, {"prim": p, "spare": s}))                                  # static: every pair of rung states
        for p, s in (("dead", "full"), ("dead", "lim3"), ("lim1", "full"), ("full", "full"), ("nodhcp", "lim3"), ("dead", "dead")):
            out.append(S_(b, {"prim": p, "spare": s}, reboots=[50]))                        # ... with a reboot at an arbitrary tick
        for s0 in ("full", "lim3", "dead", "nocarrier"):                                     # primary full -> X at tick 30, heals at 90
            for x in ("lim3", "lim1", "dead", "nocarrier", "nodhcp"):
                out.append(S_(b, {"spare": s0}, [(30, "prim", x), (90, "prim", "full")]))
        for s0 in ("full", "lim3"):                                                          # ... never heals
            for x in ("lim1", "dead", "nocarrier", "nodhcp"):
                out.append(S_(b, {"spare": s0}, [(30, "prim", x)]))
        for x in ("dead", "nocarrier"):                                                      # ... flaps every 2 / 5 ticks
            for n in (2, 5):
                ev = []; k = 30; cur = x
                while k < 180: ev.append((k, "prim", cur)); cur = "full" if cur == x else x; k += n
                out.append(S_(b, {"spare": "full"}, ev, label=f"prim:{x}/full every {n} ticks from 30"))
        for pst in ("dead", "nocarrier"):                                                    # device on the spare; the spare then changes
            for x in ("lim3", "lim1", "dead", "nocarrier", "nodhcp"):
                out.append(S_(b, {"prim": pst}, [(40, "spare", x), (100, "spare", "full")]))
        out.append(S_(b, {"prim": "dead"}, [(40, "spare", "dead"), (80, "prim", "full"), (130, "spare", "full")]))
        out.append(S_(b, {"prim": "dead"}, [(60, "prim", "full")], reboots=[100]))
        out.append(S_(b, {"prim": "full"}, [(20, "prim", "dead")], reboots=[28]))             # reboot inside the park window
        out.append(S_(b, {"prim": "full"}, [(30, "prim", "dead"), (60, "prim", "full")], reboots=[40]))
    for p, s in (("full", "full"), ("dead", "full"), ("nocarrier", "full"), ("dead", "lim3")):
        for e in ("dead", "nodhcp"):
            out.append(S_("ihost3", {"eth": e, "prim": p, "spare": s}))
        out.append(S_("ihost3", {"eth": "full", "prim": p, "spare": s}, [(30, "eth", "dead"), (90, "eth", "full")]))
    for p, s in (("dead", "full"), ("dead", "lim3"), ("dead", "lim1"), ("nodhcp", "lim3")):
        out.append(S_("dsgw", {"prim": p, "spare": s}, eager=0))
        out.append(S_("dsgw", {"prim": p, "spare": s}, ethif_fix=1))
    out.append(S_("dsgw", {"prim": "dead", "spare": "lim3"}, [(60, "prim", "full")], eager=0))
    out.append(S_("dsgw", {"prim": "full", "spare": "full"}, [(40, "prim", "dead"), (100, "prim", "full")], ethif_fix=1))
    return out


# ---------------------------------------------------------------------------------------------------
# the field-configuration matrix (Odoo #2385): layout x initial wiring x failure sequence, for the iHost
# ---------------------------------------------------------------------------------------------------
def _variants(lay):
    """initial states per layout: (tag, {role: state}). Wi-Fi 'in range' = full, out of range = nocarrier."""
    roles = [r[0] for r in BOARDS[lay]["roles"]]
    has = lambda r: r in roles
    out = []
    def mk(tag, **kw):
        init = {r: kw.get(r, "full") for r in roles}
        out.append((tag, init))
    mk("allin")                                                  # everything in range / plugged, all with internet
    mk("siteok", inst="nocarrier")                               # customer site: install Wi-Fi out of range
    if has("eth"): mk("nocable", eth="nocarrier", inst="nocarrier")   # Ethernet profile armed, no cable in the socket (F-E)
    if has("prim"): mk("nocust", prim="nocarrier")               # customer Wi-Fi out of range, install Wi-Fi in range
    if has("eth"): mk("nocable-install", eth="nocarrier", **{k: "nocarrier" for k in ("prim",) if has(k)})   # install phase: Ethernet armed without cable, only the install Wi-Fi (+ dongle) in range
    mk("dongleonly", **{k: "nocarrier" for k in ("prim", "inst") if has(k)})   # only the cable (if any) and the dongle
    seen, res = set(), []
    for t, i in out:
        key = tuple(sorted(i.items()))
        if key in seen or _primary(lay, i) is None: continue
        seen.add(key); res.append((t, i))
    return res


def _primary(lay, init):
    """the rung that should carry the device: best-ranked ENABLED rung that has internet"""
    off = BOARDS[lay].get("off", ())
    for r in ORDER:
        if r in init and r not in off and init[r] in INTERNET: return r
    return None


def _sequences(lay, init, P):
    seqs = [("idle", [], [])]
    if P is None: return seqs
    ranked = [r for r in ORDER if r in init and r not in BOARDS[lay].get("off", ()) and r != P and init[r] in INTERNET]   # in range
    seqs += [("P-dead", [(20, P, "dead")], []),
             ("P-dead-heal", [(20, P, "dead"), (50, P, "full")], []),
             ("P-nocarrier-heal", [(20, P, "nocarrier"), (50, P, "full")], []),
             ]
    # A rung passing 1 of 3 probes: the path-probe fixture answers the FIRST attempt of every probe, so the Ethernet failover's
    # single-attempt strike probe always passes and the Ethernet is never demoted (I8). With real loss the strike probe fails
    # about 2 of 3 times, so this is a fixture artefact, not a ladder finding: not generated for Ethernet (see report, "unproven").
    if P != "eth": seqs.append(("P-lim-heal", [(20, P, "lim1"), (50, P, "full")], []))
    if P == "eth": seqs.append(("P-nodhcp-heal", [(20, P, "nodhcp"), (50, P, "full")], []))
    seqs.append(("all-dead-heal", [(20, r, "dead") for r in [P] + ranked] + [(50, P, "full")], []))
    if "spare" in init and P != "spare":   # F-D: everything but the SIM dongle dies together (one router, one line)
        seqs.append(("router-dead-heal", [(20, r, "dead") for r in ranked + [P] if r != "spare"] + [(50, P, "full")], []))
    seqs.append(("reboot-on-fallback", [(20, P, "dead"), (70, P, "full")], [50]))
    ev, k, cur = [], 20, "dead"
    while k < 110: ev.append((k, P, cur)); cur = "full" if cur == "dead" else "dead"; k += 3
    seqs.append(("P-flap3", ev, []))
    if "eth" in init and P != "eth" and "eth" not in BOARDS[lay].get("off", ()):
        seqs.append(("cable-plugged-later", [(30, "eth", "full")], []))
    if P == "eth": seqs.append(("cable-pulled-replugged", [(20, "eth", "nocarrier"), (60, "eth", "full")], []))
    return seqs


def class_matrix():
    out = []
    for lay in LAYOUTS:
        for tag, init in _variants(lay):
            P = _primary(lay, init)
            for sn, ev, rb in _sequences(lay, init, P):
                s = S_(lay, init, ev, rb, ticks=120, label=f"{tag}|{sn}|P={P}")
                s["P"] = P; s["seq"] = sn; s["variant"] = tag
                out.append(s)
    return out


# the sample the CI job runs: one or more per behaviour, ~6 h each
CI_SET = [
    S_("dsgw", {}),                                                                                         # healthy (all rungs full); the I3 golden covers the iHost too
    S_("ihost", {"spare": "full"}, [(30, "prim", "dead"), (90, "prim", "full")]),                           # Wi-Fi dies, dongle carries, Wi-Fi heals and returns
    S_("dsgw", {"spare": "full"}, [(30, "prim", "dead"), (90, "prim", "full")]),                            # Ethernet dies, modem carries, Ethernet heals and returns
    S_("dsgw", {"prim": "dead", "spare": "lim3"}),                                                          # #2358: dead Ethernet, modem NM-limited but passing probes
    S_("dsgw", {"prim": "nodhcp", "spare": "lim3"}),                                                        # Ethernet with carrier but no DHCP, working modem (F3 / N1)
    S_("dsgw", {"prim": "dead", "spare": "lim3"}, [(60, "prim", "full")], reboots=[100], eager=0),          # healed Ethernet, NM does not help, reboot wipes the scores
    S_("ihost", {"prim": "nodhcp", "spare": "full"}),                                                       # Wi-Fi associated without DHCP, dongle works
    S_("ihost3", {"eth": "dead", "prim": "dead", "spare": "full"}),                                         # Ethernet + Wi-Fi dead behind one router, dongle works
    S_("dsgw", {"prim": "dead", "spare": "lim3"}, env={"GA_UPLINK_FAILOVER": "0"}),                         # #2358 rung logic on the DSGW with the metric failover off (F-A fixed: with it on, end0 is demoted first)
    S_("dsgw", {"prim": "dead", "spare": "lim1"}),                                                          # default config: dead end0 + modem passing 1/3 -> failover hands over to the rung logic
]


# Odoo #2373: the device default (fast re-check ON) over the same behaviours: every invariant must hold, no known finding listed for them
_RC1 = {"GA_LADDER_RECHECK": "1"}
CI_SET += [
    S_("ihost", {"spare": "full"}, [(30, "prim", "dead"), (90, "prim", "full")], env=_RC1),                 # Wi-Fi dies, dongle carries, Wi-Fi heals and returns
    S_("dsgw", {"spare": "full"}, [(30, "prim", "dead"), (90, "prim", "full")], env=_RC1),                  # Ethernet dies, modem carries, Ethernet heals and returns
    S_("dsgw", {"prim": "dead", "spare": "lim3"}, env=_RC1),                                                # #2358 on the device default
    S_("ihost", {"prim": "nodhcp", "spare": "full"}, env=_RC1),
    S_("ihost3", {"eth": "dead", "prim": "dead", "spare": "full"}, env=_RC1),                               # F-D class: router dead, dongle works
    S_("dsgw", {"spare": "full"}, [(30, "prim", "nocarrier"), (60, "prim", "full")], env=_RC1),             # cable pulled and replugged
]


def _cls(lay, variant, seq):
    for s_ in class_matrix():
        if s_["board"] == lay and s_["variant"] == variant and s_["seq"] == seq: return s_
    raise SystemExit(f"class scenario {lay}/{variant}/{seq} no longer generated")


# Field-configuration scenarios (Odoo #2385). F-E RED PROOF: Ethernet enabled (profile armed) but NO cable, customer Wi-Fi dies and heals while the
# dongle carries: the device must go back to the Wi-Fi (I9); on the head it stays on the SIM for ever (known-findings F-E). The two known-good twins
# differ in exactly one thing each (Ethernet off / cable plugged) and stay green.
CI_SET += [
    _cls("ihx-ecd", "nocable", "P-dead-heal"),           # F-E (red on the head, listed in known-findings.txt)
    _cls("ihx-ocd", "siteok", "P-dead-heal"),            # known good: same wiring, Ethernet profile OFF -> returns to the Wi-Fi
    _cls("ihx-ecd", "siteok", "P-dead-heal"),            # known good (I9/I14; F-F only): Ethernet armed WITH cable and internet, Ethernet dies and heals -> returns
    _cls("ihx-e", "allin", "P-dead-heal"),               # known good, every invariant: Ethernet enabled + cable, install Wi-Fi, no dongle (the commonest prod class)
    _cls("ihx-oc", "allin", "P-dead-heal"),              # known good, every invariant: Ethernet off, customer + install Wi-Fi, no dongle
    _cls("ihx-ecd", "allin", "router-dead-heal"),        # F-D on the iHost with Ethernet enabled
    _cls("ihx-ocd", "nocust", "P-dead-heal"),            # F-G: customer Wi-Fi profile out of range hides a healed install Wi-Fi
]


def run_one(args):
    sc, ladder, shell, out = args
    name = sc_name(sc)
    t0 = time.time()
    w = run_scenario(ladder, sc["board"], sc["init"], sc["events"], sc["reboots"], sc["ticks"], sc["eager"],
                     sc["ethif_fix"], shell, env_extra=sc.get("env") or None, keep=False)
    try:
        bad, info = judge(w)
        res = {"name": name, "bad": {k: v[:3] for k, v in bad.items()}, "n_bad": {k: len(v) for k, v in bad.items()},
               "gap_hits": info["gap_hits"], "secs": round(time.time() - t0, 1),
               "switches": sum(1 for r in w.trace for l in r["log"] if l[2].startswith("SWITCH seq=")),
               "extra": measure(w, sc)}
        if out:
            import gzip
            os.makedirs(out, exist_ok=True)
            with gzip.open(os.path.join(out, re.sub(r"[^A-Za-z0-9_.=@,|-]+", "_", name)[:180] + ".json.gz"), "wt") as f:
                json.dump({"name": name, "board": sc["board"], "sc": sc, "trace": w.trace}, f)
        return res
    finally:
        w.close()



def healthy_digest(ladder, board, shell="sh", ticks=14, ethif_fix=0, env_extra=None):
    """every nmcli call, log line and probe call of a healthy device (all rungs full), one block per tick - the I3 comparison text"""
    w = run_scenario(ladder, board, {}, (), (), ticks, 1, ethif_fix, shell, env_extra=env_extra)
    try:
        out = []
        for rec in w.trace:
            out += [f"{rec['k']:02d} nm  {c}" for c in rec["nm"]]
            out += [f"{rec['k']:02d} log {l[1]}|{l[2]}" for l in rec["log"]]
            out += [f"{rec['k']:02d} probe {i} {n} {r}" for i, n, r in rec["probes"]]
            out.append(f"{rec['k']:02d} route {rec['post']}")
        return "\n".join(out) + "\n"
    finally:
        w.close()

def measure(w, sc):
    """named timings for the report: ticks from a world event to the wanted rung"""
    ex = {}
    ev = sc["events"]
    spare = "spare"
    P = sc.get("P")
    if P:   # class matrix: seconds from the first failure of P to a working other rung, and from P's last heal back onto P
        ok = lambda rec, r: rec["states"][r] in INTERNET
        fails = [k for k, r, s_ in ev if r == P and s_ != "full"]
        heals = [k for k, r, s_ in ev if r == P and s_ == "full"]
        if fails:
            k0 = fails[0]
            ex["to_fallback_s"] = next(((r["k"] - k0) * TICK for r in w.trace if r["k"] >= k0 and r["post"] not in (None, P) and ok(r, r["post"])), None)
        if heals:
            k1 = heals[-1]
            ex["return_s"] = next(((r["k"] - k1) * TICK for r in w.trace if r["k"] >= k1 and r["post"] == P), None)
        ex["final"] = w.name(w.trace[-1]["post"]) if w.trace[-1]["post"] else None
        ex["final_on_P"] = w.trace[-1]["post"] == P
        ex["switches"] = sum(1 for r in w.trace for l in r["log"] if l[2].startswith("SWITCH seq="))
    for k, r, s in ev:
        if r == "prim" and s in ("dead", "lim1", "nocarrier", "nodhcp", "lim3") and "to_spare" not in ex and sc["init"].get("prim", "full") == "full":
            d = first_post(w, spare, k)
            if d is not None: ex["to_spare_ticks"] = d; ex["to_spare_cause"] = s
        if r == "prim" and s == "full" and ex.get("to_spare_ticks") is not None and "return_ticks" not in ex:
            d = first_post(w, "prim", k)
            ex["return_ticks"] = d
            ex["return_k"] = k
    return ex



# ---------------------------------------------------------------------------------------------------
# mutants: the ladder with ONE rule broken. Each must turn its own invariant red on its own scenario
# while the unmodified ladder stays green on that scenario (red/green proof, rules 6, 45, 50, 51).
# ---------------------------------------------------------------------------------------------------
MUTANTS = [
    # id, what is broken, old text (must occur exactly `n` times), new text, n
    ("M01-no-stay", "the #2358 stay is removed: rung_stay always says 'go'",
     '_mode="${3:-strike}"; _have=1; _skip=""', 'return 1; _mode="${3:-strike}"; _have=1; _skip=""', 1),
    ("M02-inverted-score", "the #2358 score comparison is inverted (stays on the WORSE rung)",
     'if [ $((_cok * _tof)) -gt $((_tok * _cof)) ]; then', 'if [ $((_cok * _tof)) -lt $((_tok * _cof)) ]; then', 1),
    ("M03-n1-unbounded", "the N1 bound is dropped: UNSCORED_STAY_S 1800 -> never",
     'UNSCORED_STAY_S="${GA_UPLINK_UNSCORED_STAY_S:-1800}"', 'UNSCORED_STAY_S="${GA_UPLINK_UNSCORED_STAY_S:-99999999}"', 1),
    ("M04-f1-clobber", "F1 re-introduced: probe_now uses the loop variable _r of release_expired",
     '_pnr', '_r', 5),
    ("M05-f2-same-tick-strike", "F2 re-introduced: the strike path also runs on the tick that switched back to a healed rung",
     '[ "$_rec_before" = 0 ]; then', '[ "$_rec_before" = 9 ]; then', 1),
    ("M06-score-age-unbounded", "the score age bound is dropped: an old score is trusted for ever",
     'SCORE_MAX_AGE_S="${GA_UPLINK_SCORE_MAX_AGE_S:-900}"', 'SCORE_MAX_AGE_S="${GA_UPLINK_SCORE_MAX_AGE_S:-99999999}"', 1),
    ("M07-silent-park", "a park is silent (no warning line, no reason)",
     '    log warning "parked \'$_c\' for ${_cd}s', '    : "parked \'$_c\' for ${_cd}s', 1),
    ("M08-silent-switch", "a switch is not logged (record_switch writes no SWITCH line)",
     'log warning "SWITCH seq=', ': "SWITCH seq=', 1),
    ("M09-no-tried-bar", "a candidate that failed verification is not barred (no TRIED cooldown)",
     'echo $((NOW + TRIED_COOLDOWN_S)) > "$TRIED_DIR/$_cand"', ': "$TRIED_DIR/$_cand"', 1),
    ("M10-metered-cadence", "the dongle's metered probe cadence is dropped (probed like any path)",
     'printf \'%s\' "$_conn" | grep -Eq "$METERED_RE" && _every="$PATHS_METERED_S"', ':', 1),
    ("M11-f5-hold-healed", "F5 re-introduced: a healed Ethernet is held on the score even while the modem is NM-full",
     '[ "$(cached_verdict)" != full ] && rung_stay "$_ACTIVE_NOW" "$_r" expiry', 'rung_stay "$_ACTIVE_NOW" "$_r" expiry', 1),
    ("M12-f3-no-working-modem-stay", "F3 removed: a working modem is parked for an unscored spare",
     '[ "$_cok" -gt 0 ]; then', '[ "$_cok" -gt 99 ]; then', 1),
    ("M13-no-orphan-restore", "the reboot restore of parked profiles (park_restore_orphans) is not called",
     '    park_restore_orphans\n', '    :\n', 1),
    ("M14-healthy-chatter", "a healthy device is probed on every tick (the 'fast only when suspicious' rule removed)",
     'if [ "$_verdict" != "full" ] || [ "$_had_switch" = 1 ]; then', 'if true; then', 1),
]

# id -> (scenario, invariant that must go red on the mutant and stay green on the head). M04 (F1 clobber) and M05 (F2 same-tick strike)
# are applied too but no invariant turns red on any scenario in this world - see MUTANT_NOT_OBSERVABLE.
_T = S_
# The plain DSGW cases of the RUNG logic (#2358 stay, score age, F5) switch the metric failover off (_FO0) to drive the
# rung code directly: since F-A is fixed (the ladder reads GA_ETH_IFACE=end0) a dead Ethernet is demoted by metric
# first. GA_UPLINK_FAILOVER=0 is a supported setting. The "@default" cases below cover the same mutants with it on.
_FO0 = {"GA_UPLINK_FAILOVER": "0"}
# DEFAULT-CONFIGURATION COVERAGE (review of #1337, closed 2026-12-22): with F-A fixed a dead end0 is DEMOTED by metric
# before the rung logic runs, so the "@default" cases reach the rung logic WITHOUT _FO0 by other paths:
#   M01/M02/M06: dead end0 + a modem passing only 1 of 3 probes - the failover hands over ("Ethernet and the
#                alternative both not clean") and the #2358 stay / score age decide;
#   M11 (F5):    end0 and modem both dead, then both heal (modem first): end0 gets PARKED by the rung logic (no default
#                route, so failover_tick does not act) and release_expired reaches the F5 branch (found by the review of
#                #1338 in a 360-scenario search; my first claim "unreachable" was wrong).
MUTANT_CASES = {
    "M01-no-stay": (_T("dsgw", {"prim": "dead", "spare": "lim3"}, ticks=40, env=_FO0), "I10"),
    "M01-no-stay@default": (_T("dsgw", {"prim": "dead", "spare": "lim1"}, ticks=60), "I10"),
    "M02-inverted-score@default": (_T("dsgw", {"prim": "dead", "spare": "lim1"}, ticks=60), "I10"),
    "M06-score-age-unbounded@default": (_T("dsgw", {"prim": "dead", "spare": "lim1"}, ticks=60), "I11"),
    "M11-f5-hold-healed@default": (_T("dsgw", {"prim": "dead", "spare": "dead"}, [(15, "spare", "full"), (16, "prim", "full")], ticks=100), "I9"),
    "M02-inverted-score": (_T("dsgw", {"prim": "dead", "spare": "lim3"}, ticks=40, env=_FO0), "I10"),
    "M03-n1-unbounded": (_T("dsgw", {"prim": "nodhcp", "spare": "lim3"}, ticks=100), "I11"),
    "M06-score-age-unbounded": (_T("dsgw", {"prim": "full", "spare": "lim3"}, [(20, "prim", "dead"), (60, "prim", "full")], ticks=120, env=_FO0), "I9"),
    "M07-silent-park": (_T("ihost", {"spare": "full"}, [(20, "prim", "dead"), (60, "prim", "full")], ticks=80), "I2"),
    "M08-silent-switch": (_T("ihost", {"spare": "full"}, [(20, "prim", "dead"), (60, "prim", "full")], ticks=80), "I2"),
    "M09-no-tried-bar": (_T("ihost", {"prim": "nodhcp", "spare": "full"}, ticks=60), "I6b"),
    "M10-metered-cadence": (_T("ihost", {"prim": "nocarrier", "spare": "full"}, ticks=60), "I7b"),
    "M11-f5-hold-healed": (_T("dsgw", {"prim": "dead", "spare": "full"}, [(3, "prim", "full")], ticks=40, env=_FO0), "I9"),
    "M12-f3-no-working-modem-stay": (_T("dsgw", {"prim": "nodhcp", "spare": "lim3"}, ticks=60), "I10"),
    "M13-no-orphan-restore": (_T("ihost", {}, [(10, "prim", "dead"), (40, "prim", "full")], reboots=[14], ticks=100), "I9"),
    "M14-healthy-chatter": ("ihost", "I3"),
}
MUTANT_NOT_OBSERVABLE = {
    "M04-f1-clobber": "release_expired's `_r` is clobbered only after a fresh-score comparison that says 'go'; every scenario that reaches it ends the same way without the clobber (the fallback path unparks the rung anyway)",
    "M05-f2-same-tick-strike": "the same-tick strike path acts on the NEW route (eth), parks the dead rung again at once - no worse than the verified fallback, so no invariant sees it; it needs a modem that is carrying the device while `connection up` of the healed rung returns early (real NM timing)",
}


def make_mutant(src_path, mid, dst):
    for m_id, why, old, new, n in MUTANTS:
        if m_id == mid.split("@", 1)[0]:     # "M01-no-stay@default" = the same mutant in another scenario
            src = open(src_path).read()
            if src.count(old) != n:
                raise SystemExit(f"mutant {mid} does not apply: {src.count(old)} occurrences of its target, expected {n}")
            open(dst, "w").write(src.replace(old, new))
            return why
    raise SystemExit("no such mutant " + mid)

# ---------------------------------------------------------------------------------------------------
# known findings: scenario-name glob + invariant expected to fail on the head until fixed (fixtures/known-findings.txt)
# ---------------------------------------------------------------------------------------------------
def load_known(path):
    import fnmatch
    out = []
    if os.path.exists(path):
        for l in open(path):
            l = l.split("#", 1)[0].strip()
            if not l: continue
            pat, inv, fid = l.split(None, 2)
            out.append((pat, inv, fid))
    return out


def sc_name(s):
    n = sname(s["board"], s["init"], s["events"], s["reboots"], s["eager"], s["ethif_fix"], s["ticks"], s.get("label", ""))
    if not s.get("env"): return n
    head, ticks = n.rsplit("|", 1)          # the env goes before the trailing |<ticks>t, which readers parse
    return head + "|" + ",".join(f"{k.replace('GA_UPLINK_', '').lower()}{v}" for k, v in sorted(s["env"].items())) + "|" + ticks


def run_pool(sets, ladder, shell, jobs, out):
    with Pool(max(1, min(jobs, len(sets)))) as p:
        return p.map(run_one, [(s, ladder, shell, out) for s in sets], chunksize=1)


class Report:
    def __init__(self): self.p = 0; self.f = 0
    def ok(self, msg): print("  PASS  " + msg); self.p += 1
    def bad(self, msg, why=""): print(f"  FAIL  {msg}" + (f"\n        {why}" if why else "")); self.f += 1


def check_known(res, known, rep):
    import fnmatch
    inv_count, knownhit = {}, []
    for r in res:
        exp = {inv for pat, inv, fid in known if fnmatch.fnmatch(r["name"], pat)}
        got = set(r["bad"])
        for inv in got: inv_count[inv] = inv_count.get(inv, 0) + 1
        for inv in sorted(got - exp): rep.bad(f"{inv} {r['name']}", r["bad"][inv][0])
        for inv in sorted(got & exp):
            fid = [f for pat, i, f in known if i == inv and fnmatch.fnmatch(r["name"], pat)][0]
            knownhit.append((fid, inv, r["name"]))
        for pat, inv, fid in known:
            if "*" not in pat and pat == r["name"] and inv not in got:
                rep.bad(f"STALE known finding {fid} {inv} {r['name']}", "no longer reproduces - remove it from matrix/known-findings.txt")
    return inv_count, knownhit


def golden_check(ladder, shell, rep, golden_dir, write=False):
    for b in ("ihost", "dsgw", "ihost3"):
        d = healthy_digest(ladder, b, shell)
        gp = os.path.join(golden_dir, f"healthy-{b}.txt")
        if write:
            open(gp, "w").write(d); print("wrote", gp); continue
        g = open(gp).read() if os.path.exists(gp) else None
        if g is None: rep.bad(f"I3 healthy {b}: golden file missing", gp)
        elif g == d:
            rep.ok(f"I3 healthy {b} (all rungs full, {d.count(chr(10))} lines of nmcli calls + log lines + probes): identical to release/1.6.2")
            d2 = healthy_digest(ladder, b, shell, env_extra={"GA_LADDER_RECHECK": "1"})
            if d2 == g: rep.ok(f"I3 healthy {b} with the fast re-check ON (the device default): identical - a healthy device costs nothing extra")
            else: rep.bad(f"I3 healthy {b} with the fast re-check on differs from release/1.6.2", "the re-check must not touch a healthy tick")
        else:
            import difflib
            df = list(difflib.unified_diff(g.splitlines(), d.splitlines(), "release/1.6.2", "head", lineterm="", n=0))
            rep.bad(f"I3 healthy {b}: differs from release/1.6.2 ({len(df)} diff lines)", "\n        ".join(df[:8]))



def board_conf_check(ladder, shell, root, rep, known):
    """A-1: the Ethernet interface the ladder fails over on is the board's (GA_ETH_IFACE in ga-board.conf = end0 on the DSGW).
    The real DSGW board file is sourced; an Ethernet that is dead while the modem is clean must be demoted by metric
    (`device modify end0 ipv4.route-metric`, D1/D3) - on the head the ladder only knows eth0, so that never happens."""
    conf = os.path.join(root, "buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay/usr/share/ga-board.conf")
    if not os.path.exists(conf):
        rep.bad("A-1 DSGW board file not found", conf); return
    w = World(ladder, "dsgw", 1, 0, shell, {"GA_BOARD_CONF": conf, "GA_MODEM_RESET_PORT": ""})
    try:
        w.set_state("prim", "dead"); w.set_state("spare", "full"); w.settle()
        for k in range(8): w.tick(k, [], False)
        demoted = any(c.startswith("device modify end0 ipv4.route-metric") for r in w.trace for c in r["nm"])
    finally:
        w.close()
    fid = [f for pat, inv, f in known if inv == "A-1"]
    if demoted and not fid: rep.ok("A-1 the ladder fails over on the board's Ethernet interface (end0): dead Ethernet demoted by metric")
    elif demoted and fid: rep.bad("STALE known finding A-1", "fixed - remove it from matrix/known-findings.txt")
    elif fid: rep.ok(f"known finding {fid[0]} (A-1) reproduces: with GA_ETH_IFACE=end0 from the real DSGW board file the ladder still watches eth0 - no metric failover on the DSGW")
    else: rep.bad("A-1 dead Ethernet (end0) was not demoted by metric", "ETH_IF defaults to eth0, GA_ETH_IFACE of ga-board.conf is not read")


def mutant_check(ladder, shell, jobs, rep):
    tmp = tempfile.mkdtemp(prefix="ladder-mutants-")
    try:
        cases = [(mid, sc, expect) for mid, (sc, expect) in MUTANT_CASES.items() if expect != "I3"]
        sets, whys = [], {}
        for mid, sc, expect in cases:
            dst = os.path.join(tmp, mid + ".sh")
            whys[mid] = make_mutant(ladder, mid, dst)
            sets += [(sc, dst, shell, ""), (sc, ladder, shell, "")]
        with Pool(max(1, min(jobs, len(sets)))) as p: res = p.map(run_one, sets, chunksize=1)
        for n_, (mid, sc, expect) in enumerate(cases):
            mu, head = res[2 * n_], res[2 * n_ + 1]
            if expect in mu["bad"] and expect not in head["bad"]:
                rep.ok(f"mutant {mid} ({whys[mid]}): {expect} red ({mu['bad'][expect][0][:110]}); the head is green on {expect} in the same scenario")
            else:
                rep.bad(f"mutant {mid} ({whys[mid]})", f"expected {expect} red on the mutant and green on the head; mutant={sorted(mu['bad'])} head={sorted(head['bad'])} scenario={mu['name']}")
        for mid, (board, expect) in MUTANT_CASES.items():
            if expect != "I3": continue
            dst = os.path.join(tmp, mid + ".sh"); why = make_mutant(ladder, mid, dst)
            d = healthy_digest(dst, board, shell, ticks=14)
            g = open(os.path.join(HERE, "golden", f"healthy-{board}.txt")).read()
            if d != g: rep.ok(f"mutant {mid} ({why}): I3 red against the release/1.6.2 golden ({len(set(d.splitlines()) ^ set(g.splitlines()))} differing lines)")
            else: rep.bad(f"mutant {mid} ({why})", "I3 did not notice")
        for mid, why in MUTANT_NOT_OBSERVABLE.items():
            dst = os.path.join(tmp, mid + ".sh"); make_mutant(ladder, mid, dst)   # it must still APPLY (a mutant that no longer applies is a stale test)
            print(f"  NOTE  mutant {mid} applies but no invariant can see it in this world: {why}")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def timing_check(ladder, shell, jobs, rep):
    """Odoo #2373: seconds, not ticks - the timing scenarios of matrix/timing.py (fast re-check, carrier loss, stale scores)"""
    sys.path.insert(0, HERE)
    import timing
    for i, text, ok, detail in timing.scenarios(ladder, shell, jobs):
        if ok: rep.ok(f"{i}: {text}"); print(f"        {detail}")
        else: rep.bad(f"{i}: {text}", detail)
    timing.timing_mutants(ladder, shell, jobs, rep)


def main():
    import shlex, fnmatch
    ap = argparse.ArgumentParser()
    ap.add_argument("--ladder", required=True)
    ap.add_argument("--mode", choices=("ci", "full", "mutants", "timing", "digest", "write-golden", "rejudge"), default="ci")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 2)
    ap.add_argument("--shell", default="sh")
    ap.add_argument("--out", default="")
    ap.add_argument("--known", default=os.path.join(HERE, "known-findings.txt"))
    ap.add_argument("--only", default="")
    ap.add_argument("--json", default="")
    ap.add_argument("--board", default="dsgw")
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--resume", action="store_true")
    ap.add_argument("--root", default=os.path.abspath(os.path.join(HERE, "../../../..")))
    a = ap.parse_args()
    if a.full: a.mode = "full"
    shell = shlex.split(a.shell)
    rep = Report()
    golden_dir = os.path.join(HERE, "golden")
    if a.mode == "digest":
        sys.stdout.write(healthy_digest(a.ladder, a.board, shell)); return
    if a.mode == "write-golden":
        os.makedirs(golden_dir, exist_ok=True); golden_check(a.ladder, shell, rep, golden_dir, write=True); return
    t0 = time.time()
    known = load_known(a.known)
    print(f"ladder under test: {a.ladder}  (shell: {a.shell})")
    if a.mode in ("ci", "full"):
        golden_check(a.ladder, shell, rep, golden_dir)
        board_conf_check(a.ladder, shell, a.root, rep, known)
        sets = CI_SET if a.mode == "ci" else full_matrix()
        if a.only: sets = [s for s in sets if a.only in sc_name(s)]
        if a.resume and a.out:
            done = {f for f in os.listdir(a.out)} if os.path.isdir(a.out) else set()
            sets = [s for s in sets if re.sub(r"[^A-Za-z0-9_.=@,|-]+", "_", sc_name(s))[:180] + ".json.gz" not in done]
        res = run_pool(sets, a.ladder, shell, a.jobs, a.out)
        inv_count, knownhit = check_known(res, known, rep)
        nbad = sum(1 for r in res if not r["bad"])
        for n_, r in enumerate(res):
            if not r["bad"]: pass
        print(f"matrix: {len(res)} scenarios, {sum(1 for r in res if not r['bad'])} clean, {sum(1 for r in res if r['bad'])} with invariant violations (6 h of 120 s ticks each = {sum(int(r['name'].rsplit('|',1)[1][:-1]) for r in res)} ladder runs)")
        print("scenarios per violated invariant:", json.dumps(inv_count, sort_keys=True))
        seen = {}
        for fid, inv, n_ in knownhit: seen.setdefault((fid, inv), []).append(n_)
        for (fid, inv), names in sorted(seen.items()): rep.ok(f"known finding {fid} ({inv}) reproduces in {len(names)} scenario(s), e.g. {names[0]}")
        clean = [r for r in res if not r["bad"]]
        if clean: rep.ok(f"{len(clean)} scenario(s) satisfy every invariant I0-I9")
        if a.json: json.dump(res, open(a.json, "w"))
    if a.mode == "mutants" or (a.mode == "ci" and not a.only):
        mutant_check(a.ladder, shell, a.jobs, rep)
    if a.mode in ("timing", "ci", "full") and not a.only:
        timing_check(a.ladder, shell, a.jobs, rep)
    print(f"\nResults: {rep.p} passed, {rep.f} failed  ({time.time() - t0:.0f}s)")
    sys.exit(min(rep.f, 125))


if __name__ == "__main__":
    main()
