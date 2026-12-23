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
new; l action "$(printf 'a%.0s' $(seq 1 65))" reload wifi r; chk "WDLOG-12 a word of 65 characters is refused (ga_manager would reject the whole file)" '[ ! -e "$D/log" ] && [ "$(wc -l < "$W/warn")" = 1 ]'
new; GA_WDLOG_UPTIME="$W/none" l action wifi-watchdog reload wifi r >/dev/null; chk "WDLOG-13 /proc/uptime unreadable: uptime_s is 0, the file stays valid JSON" '[ "$(j ".entries[0].uptime_s")" = 0 ]'
# The consumer's rules, pinned from greenautarky/ga_manager watchdog_log.py (main a3baeae, 2026-12-24): one entry that breaks them makes
# ga_manager reject the WHOLE file. Every shape the callers produce must pass: action, result ok, result failed, 50 entries.
new; s1=$(l action uplink-ladder wifi-driver wifi "no uplink for 900s"); l result "$s1" failed "x"; s2=$(l action wifi-watchdog reboot device "y"); l result "$s2" ok "z"; i=0; while [ $i -lt 55 ]; do l action mesh-watchdog downup mesh r >/dev/null; i=$((i+1)); done
chk "WDLOG-14 the consumer's schema: version 1, seq ints rising, at in the fixed format, words [a-z0-9_-]{1,64}, uptime_s int, result ok|failed" '[ "$(j "
  .schema_version == 1 and (.entries|type) == \"array\" and (.entries|length) > 0 and
  ([.entries[].seq] as \$s | [range(1; (\$s|length))] | all(\$s[.] > \$s[. - 1])) and
  ([.entries[] | (.seq|type) == \"number\" and (.uptime_s|type) == \"number\" and (.at|test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$\")) and
     ((.kind == \"action\" and ([.watchdog,.action,.medium]|all(test(\"^[a-z0-9_-]{1,64}$\"))) and (.reason|type) == \"string\") or
      (.kind == \"result\" and (.of|type) == \"number\" and (.result == \"ok\" or .result == \"failed\")))] | all)")" = true ]'
echo "$((p+f)) checks, $f failed"; [ $((p+f)) -eq 14 ] || exit 1; [ $f = 0 ]
