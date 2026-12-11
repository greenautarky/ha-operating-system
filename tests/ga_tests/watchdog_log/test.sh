#!/bin/sh
# watchdog_log — the LIVE ga-watchdog-log: order, bounds, parallel writers, damage, and "never fails the caller".
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; X="$ROOT/buildroot-external/rootfs-overlay/usr/libexec"
L="${GA_WDLOG:-$X/ga-watchdog-log}"; [ -f "$L" ] || { echo "FAIL: $L missing"; exit 1; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
W="$(mktemp -d -t wdlog-XXXXXX)"; trap 'rm -rf "$W"' EXIT; mkdir -p "$W/bin"; printf '#!/bin/sh\necho "$*" >> "%s/warn"\n' "$W" > "$W/bin/logger"; chmod +x "$W/bin/logger"
p=0; f=0; chk() { if eval "$2"; then p=$((p+1)); echo "  PASS  $1"; else f=$((f+1)); echo "  FAIL  $1"; fi; }
new() { rm -rf "$W/d" "$W/share" "$W/stage"; mkdir "$W/share"; : > "$W/warn"; D="$W/d"; }
l() { PATH="$W/bin:$PATH" GA_WDLOG_DIR="$D" GA_WDLOG_SHARE="$W/share/a.json" GA_SHARE_PUBLISH="$X/ga-share-publish" GA_SHARE_STAGE_DIR="$W/stage" sh "$L" "$@"; }
j() { jq -r "$1" "$W/share/a.json"; }
new; s=$(l action uplink-ladder driver-reload wifi "no route for 900s"); l result "$s" ok "online"
chk "WDLOG-01 action prints its seq" '[ "$s" = 1 ]'
chk "WDLOG-02 published entry is complete" '[ "$(j ".entries[0]|[.seq,.kind,.watchdog,.action,.medium,.reason]|@csv")" = "1,\"action\",\"uplink-ladder\",\"driver-reload\",\"wifi\",\"no route for 900s\"" ]'
chk "WDLOG-03 the result points to its action" '[ "$(j ".entries[1]|[.seq,.kind,.of,.result,.detail]|@csv")" = "2,\"result\",1,\"ok\",\"online\"" ]'
chk "WDLOG-04 the entry is on disk, not only in /share" 'grep -q "driver-reload" "$D/log"'
new; i=0; while [ $i -lt 60 ]; do l action mesh-watchdog restart mesh r >/dev/null; i=$((i+1)); done
chk "WDLOG-05 bounded to 50, the newest stay, seq goes on" '[ "$(j ".entries|length")" = 50 ] && [ "$(j ".entries[-1].seq")" = 60 ]'
rm "$D/seq"; l action mesh-watchdog restart mesh r >/dev/null; chk "WDLOG-06 a lost counter does not go backwards" '[ "$(j ".entries[-1].seq")" = 61 ]'
new; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do l action wifi-watchdog reload wifi "r$i" >/dev/null & done; wait
chk "WDLOG-07 12 writers at once: 12 entries, 12 different seq" '[ "$(j "[.entries[].seq]|unique|length")" = 12 ] && [ "$(j ".entries|length")" = 12 ]'
new; l action wifi-watchdog reload wifi 'a "quoted" \ back
line' >/dev/null; chk "WDLOG-08 quotes, backslash and newline keep the JSON valid" '[ "$(j ".entries[0].reason")" = "a quoted  back line" ]'
new; l action "evil;x" reload wifi r; l action w r usb r; l bogus; chk "WDLOG-09 bad calls: rc 0, nothing written, a warning each" '[ $? = 0 ] && [ ! -e "$D/log" ] && [ "$(wc -l < "$W/warn")" = 3 ]'
new; : > "$D"; o=$(l action wifi-watchdog reboot device r); r=$?; chk "WDLOG-10 log not writable: rc 0, no seq, a warning (the watchdog still acts)" '[ $r = 0 ] && [ -z "$o" ] && grep -q "not logged" "$W/warn"'
new; l result "" ok; chk "WDLOG-11 a result without a logged action is dropped quietly" '[ ! -e "$D/log" ] && [ ! -s "$W/warn" ]'
echo "$((p+f)) checks, $f failed"; [ $((p+f)) -eq 11 ] || exit 1; [ $f = 0 ]
