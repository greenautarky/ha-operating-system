#!/bin/sh
# limits.sh - the time limits of the uplink handover tests, in ONE place.
#
# THOMAS DECIDES THESE. Every test reads its limit from here and from nowhere
# else (a limit written into a scenario is a limit nobody reviews).
#
# GA_HANDOVER_FAILOVER_LIMIT_S is the one that matters: from the moment the
# uplink stops carrying internet to the moment the device stands on the next
# one. Thomas, 2026-12-11: 3 to 5 min, only after 2 min without internet.
# 330 s = the code's worst case [calculated, not measured]: up to 135 s to the next
# tick (120 s timer + 15 s accuracy), 135 s to the confirming tick, and about 45 s
# for the last check, the rescan and the bounded `connection up`.
# Before the ladder probed the Wi-Fi itself it was 1200 s (K10, 2026-12-09:
# 7:06, 14:07, 16:18).
: "${GA_HANDOVER_FAILOVER_LIMIT_S:=330}"

# Derived or smaller limits. They follow from constants of the ladder itself and
# are listed so a change of THAT constant shows up as a failing limit here.
: "${GA_HANDOVER_RETURN_LIMIT_S:=1800}"    # park cooldown 900 + dwell/3 in-range ticks (~400) + margin; K10 measured 1113-1122 s on the dongle
: "${GA_HANDOVER_ETH_LIMIT_S:=300}"        # eth0 <-> Wi-Fi is decided on the per-path probe within one tick, no NM interval involved
: "${GA_HANDOVER_RECOVER_LIMIT_S:=300}"    # all uplinks gone, one returns: the next tick or two (strikes are already past the threshold)
: "${GA_HANDOVER_BOOT_LIMIT_S:=600}"       # OnBootSec=120 + a tick or two; the device-side clock starts at boot
: "${GA_HANDOVER_MESH_LIMIT_S:=600}"       # management + signal + one relay/peer after a switch (ladder nudge window is 900 s; K10 needed 242 s)
: "${GA_HANDOVER_NOFLAP_S:=$([ "${GA_HANDOVER_PROFILE:-gate}" = weekly ] && echo 1800 || echo 600)}"   # dongle in range, Wi-Fi healthy: weekly 1800 s, gate 600 s
: "${GA_HANDOVER_FAULT_TTL_S:=2700}"       # dead-man deadline of every injected fault on the device (45 min)
: "${GA_HANDOVER_BLIP_S:=100}"              # C1: the drop is shorter than one tick and than NM's probe interval
: "${GA_HANDOVER_SETTLE_S:=600}"           # C1: how long to watch after a blip (4+ ticks)
: "${GA_HANDOVER_TWO_GAPS_S:=3600}"        # C4: two RETURN_GAP periods of the ladder (30 min each)
