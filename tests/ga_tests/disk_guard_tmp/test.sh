#!/bin/bash
# disk_guard_tmp — the LIVE ga_disk_guard and ga-host-stats with a real, small /tmp (Odoo #2112).
#
# The guard's rules act on /var/log and /var/tmp: the sandbox has its own, never this machine's.
# Each case runs in a bubblewrap sandbox whose /tmp is a fresh 15 MB tmpfs, the size
# that failed on a field device. Stubs: journalctl (records a vacuum) and docker.
# GA_DG points it at another guard (red proof).
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; OV="$ROOT/buildroot-external/rootfs-overlay/usr"
DG="${GA_DG:-$OV/sbin/ga_disk_guard}"; HS="${GA_HS:-$OV/libexec/ga-host-stats}"
BW=""
for c in "bwrap" "sudo -n bwrap"; do timeout 20 $c --unshare-pid --ro-bind / / --proc /proc --dev /dev true 2>/dev/null && { BW="$c"; break; }; done
[ -n "$BW" ] || { echo "FAIL: bubblewrap cannot create a sandbox here - this suite must not pass without running"; exit 1; }
W="$(mktemp -d "${HOME}/.dgtmp-XXXXXX")" || exit 1; trap 'rm -rf "${W:?}" 2>/dev/null || sudo -n rm -rf "${W:?}"' EXIT
mkdir -p "$W/mnt/data/supervisor/share" "$W/run" "$W/bin"
cp -a "$OV/libexec" "$W/libexec"; printf '#!/bin/sh\n[ -e /run/hang ] && sleep 60\n[ "$1" = action ] && echo 7\necho "$*" >> /run/wdlog\n' > "$W/libexec/ga-watchdog-log"; chmod 755 "$W/libexec/ga-watchdog-log"   # records what is reported
printf '#!/bin/sh\ncase "$*" in *vacuum*) echo "$*" >> /run/journal ;; esac\n[ -e /run/hangj ] && exec sleep 60\nexit 0\n' > "$W/bin/journalctl"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/docker"; chmod +x "$W/bin/"*
# The sandbox shows a long uptime: the guard distrusts files older than the boot, and a CI
# runner may have been up for less than the age of the test files. Only DGT-44 sets its own.
printf '1000000.00 900000.00\n' > "$W/run/uptime_big"; XB_BASE="--ro-bind $W/run/uptime_big /proc/uptime"
REALFIND="$(readlink -f "$(command -v find)")"; REALJQ="$(readlink -f "$(command -v jq)")"; mkdir -p "$W/stub"; cp "$REALFIND" "$W/run/realfind"; cp "$REALJQ" "$W/run/realjq"
mkdir -p "$W/stub"; REALSORT="$(readlink -f "$(command -v sort)")"; cp "$REALSORT" "$W/run/realsort"   # stubs of sort act between listing and delete
pass=0; fail=0; XB=""; fw_run=0; NS_ROOT=""
case_() {   # NAME  SETUP  CHECK   (both run inside the sandbox; $OUT = the guard's output)
    local name="$1" prog
    case "$name" in *firewall*) fw_run=$((fw_run+1)) ;; esac
    prog="age() { touch -d \"\$1 minutes ago\" \"\$2\"; }; mb() { head -c \$(( \$2 * 1048576 )) /dev/zero > \"\$1\"; }
$2
OUT=\$(sh /run/dg 2>&1); { $3; } || { echo \"--- guard output:\"; echo \"\$OUT\"; ls -la /tmp | head -20; ls /run; cat /run/first 2>/dev/null; false; }"
    cp "$DG" "$W/run/dg"; cp "$HS" "$W/run/hs"; rm -f "$W/run/journal" "$W/run/wdlog" "$W/run/hang" "$W/run/hangj" "$W/run/hangfind" "$W/run/jqmode" "$W/run/opened" "$W/run/swapped" "$W/run/first" "$W/run/mode"; rm -rf "${W:?}/run/ga_disk_guard" 2>/dev/null || sudo -n rm -rf "${W:?}/run/ga_disk_guard"
    if [ -n "$NS_ROOT" ]; then
        # Real root and its own mount and network namespace, for the firewall cases on a runner where
        # nft cannot load rules inside bubblewrap: /tmp, /var/log, /var/tmp, /run and /mnt are private.
        NSPROG="$prog" NSW="$W" timeout 90 sudo -n --preserve-env=NSPROG,NSW unshare -n -m -p -f --mount-proc bash -c '
            mount --make-rprivate / && mount -t tmpfs -o size=15728640 tmpfs /tmp && mount -t tmpfs tmpfs /var/log && mount -t tmpfs tmpfs /var/tmp \
            && mount --bind "$NSW/run" /run && mount --bind "$NSW/mnt" /mnt && mount --bind "$NSW/libexec" /usr/libexec \
            && mount --bind "$NSW/run/uptime_big" /proc/uptime && exec bash -c "$NSPROG"' > "$W/log" 2>&1
        rc=$?
    else
        timeout 60 $BW --unshare-pid --ro-bind / / --proc /proc --dev /dev --size 15728640 --tmpfs /tmp --tmpfs /var/log --tmpfs /var/tmp --bind "$W/run" /run --bind "$W/mnt" /mnt \
        --ro-bind "$W/bin/journalctl" "$(readlink -f "$(command -v journalctl)")" --ro-bind "$W/libexec" /usr/libexec $XB_BASE $XB \
        bash -c "$prog" > "$W/log" 2>&1
        rc=$?
    fi
    if [ "$rc" -eq 0 ]
    then pass=$((pass+1)); echo "  PASS  $name"; else fail=$((fail+1)); echo "  FAIL  $name"; sed 's/^/        /' "$W/log" | head -25; fi
}
case_ "DGT-01 one forgotten file fills /tmp: deleted, logged with name, size and age" \
    'mb /tmp/export.bin 14; age 90 /tmp/export.bin' '[ ! -e /tmp/export.bin ] && echo "$OUT" | grep -q "deleted /tmp/export.bin (14336 KB, 90 min old)"'
case_ "DGT-02 the journal is not touched" 'mb /tmp/a 14; age 90 /tmp/a' '[ ! -e /run/journal ]'
case_ "DGT-03 a healthy /tmp: nothing deleted, journal untouched, silent (red if /tmp is added to MONITOR_PATHS)" \
    'mb /tmp/a 2; age 9000 /tmp/a' '[ -e /tmp/a ] && [ ! -e /run/journal ] && [ -z "$OUT" ]'
case_ "DGT-04 80 %: reported, nothing deleted" 'mb /tmp/a 12; age 90 /tmp/a' '[ -e /tmp/a ] && echo "$OUT" | grep -q "^<4>.*/tmp is 8[0-9]% full"'
case_ "DGT-05 ... and reported once, not every 5 minutes" 'mb /tmp/a 12; sh /run/dg >/dev/null' '[ -z "$OUT" ]'
case_ "DGT-06 younger than 1 h: kept, and said aloud" 'mb /tmp/a 14; age 30 /tmp/a' '[ -e /tmp/a ] && echo "$OUT" | grep -q "^<3>.*still 9[0-9]% full"'
case_ "DGT-13 completely full: from 10 minutes on it is deleted" 'head -c 20000000 /dev/zero > /tmp/a 2>/dev/null; age 15 /tmp/a' '[ ! -e /tmp/a ] && echo "$OUT" | grep -q "15 min old"'
case_ "DGT-14 completely full, but 5 minutes young: kept" 'head -c 20000000 /dev/zero > /tmp/a 2>/dev/null; age 5 /tmp/a' '[ -e /tmp/a ] && echo "$OUT" | grep -q "younger than 10 min"'
case_ "DGT-15 the cleanup is reported to ga_manager: what, how full before and after" 'mb "/tmp/my export" 14; age 90 "/tmp/my export"' \
    'grep -q "^action disk-guard tmp-cleanup device /tmp was 9[0-9]% full; deleted 1 file(s), biggest /tmp/my export (14336 KB, 90 min old)$" /run/wdlog && grep -q "^result 7 ok now 0% full$" /run/wdlog'
case_ "DGT-16 nothing deleted: no entry" 'mb /tmp/a 14; age 30 /tmp/a' '[ ! -e /run/wdlog ]'
case_ "DGT-07 an open file is kept" 'mb /tmp/a 14; age 90 /tmp/a; sleep 30 < /tmp/a & sleep 0.3' '[ -e /tmp/a ] && echo "$OUT" | grep -q "not deleting more"'
case_ "DGT-08 a mapped file without a descriptor is kept" \
    'mb /tmp/a 14; age 90 /tmp/a; python3 -c "import mmap,os,time
f=open(\"/tmp/a\",\"rb\"); m=mmap.mmap(f.fileno(),0,prot=mmap.PROT_READ); f.close(); os.closerange(3,50); time.sleep(30)" & sleep 1' '[ -e /tmp/a ]'
case_ "DGT-09 private directories, lost+found and sockets are not touched" \
    'mkdir -p /tmp/systemd-private-x/tmp /tmp/lost+found; mb /tmp/systemd-private-x/tmp/a 7; mb /tmp/lost+found/b 7; age 90 /tmp/systemd-private-x/tmp/a; age 90 /tmp/lost+found/b
     python3 -c "import socket; socket.socket(socket.AF_UNIX).bind(\"/tmp/s\")"; age 90 /tmp/s' '[ -e /tmp/systemd-private-x/tmp/a ] && [ -e /tmp/lost+found/b ] && [ -S /tmp/s ]'
case_ "DGT-10 largest first, and no more than needed" 'mb /tmp/big 10; mb /tmp/small 4; age 90 /tmp/big; age 90 /tmp/small' '[ ! -e /tmp/big ] && [ -e /tmp/small ]'
case_ "DGT-11 a name with spaces" 'mb "/tmp/my export file" 14; age 90 "/tmp/my export file"' '[ ! -e "/tmp/my export file" ]'
case_ "DGT-12 the guard for /mnt/data still runs" 'mb /tmp/a 14; age 90 /tmp/a' 'grep -q "\"worst_mountpoint\"" /run/ga_disk_guard/state.json'
case_ "DGT-20 host stats name the usage and the biggest file" 'mb "/tmp/my export" 12; age 90 "/tmp/my export"; mb /tmp/b 1; sh /run/hs' \
    'jq -e ".tmp.used_pct>=80 and .tmp.largest.path==\"/tmp/my export\" and .tmp.largest.kb==12288 and .tmp.largest.age_s>=5400" /mnt/data/supervisor/share/ga-host-stats.json'
case_ "DGT-21 host stats with an empty /tmp" 'sh /run/hs' 'jq -e ".tmp.used_pct==0 and .tmp.largest==null and .nproc>0" /mnt/data/supervisor/share/ga-host-stats.json'
printf '#!/bin/sh\ncat > /dev/null\necho "99999999999 abc /tmp/garbage"\n' > "$W/stub/sort_garbage"; chmod 755 "$W/stub/sort_garbage"
XB="--ro-bind $W/stub/sort_garbage $REALSORT"
case_ "DGT-56 host stats: a garbage line from the scan cannot cost the other stats or the usage; the biggest file is then null" \
    'mb /tmp/a 3; sh /run/hs' \
    'jq -e ".nproc>0 and .boot_id!=null and .tmp.used_pct>=0 and .tmp.largest==null" /mnt/data/supervisor/share/ga-host-stats.json'
XB=""
case_ "DGT-56b host stats: names that could forge a list line are not listed" \
    'for n in "/tmp/x\n99999999999 abc /tmp/y" "/tmp/ 12 34 z" ; do n=$(printf "$n"); mkdir -p "$(dirname "$n")"; head -c 100000 /dev/zero > "$n"; done; sh /run/hs' \
    'jq -e ".nproc>0 and .tmp.used_pct>=0 and (.tmp.largest.path|startswith(\"/tmp/\"))" /mnt/data/supervisor/share/ga-host-stats.json'
case_ "DGT-57 host stats: 15000 files in /tmp are scanned in a few seconds" \
    'T0=$(date +%s); mkdir /tmp/d; i=0; while [ $i -lt 15000 ]; do : > /tmp/d/f$i; i=$((i+1)); done; T1=$(date +%s); sh /run/hs; echo "scan $(( $(date +%s) - T1 )) s" >&2' \
    '[ -s /mnt/data/supervisor/share/ga-host-stats.json ] && jq -e ".tmp.used_pct>=0" /mnt/data/supervisor/share/ga-host-stats.json >/dev/null'

# --- attacks on the cleanup (Odoo #2112) ---------------------------------------------
# A name with a line break could forge a second line of the file list. Two forged lines, one
# per list format (the old guard's and this one's), both naming a young file of someone else.
case_ "DGT-40 a name with a line break cannot get another file deleted, and is reported" \
    'mb /tmp/victim 1; age 5 /tmp/victim; d=$(stat -c %d:%i /tmp/victim); t=$(( $(date +%s) - 10800 ))
     n1=$(printf "/tmp/x\n1 %s /tmp/victim" "$t"); n2=$(printf "/tmp/y\n1 %s %s /tmp/victim" "$t" "$d")
     for n in "$n1" "$n2"; do mkdir -p "$(dirname "$n")"; mb "$n" 7; age 90 "$n"; done' \
    '[ -e /tmp/victim ] && echo "$OUT" | grep -q "line break"'
case_ "DGT-41 links are never followed: not the link, not its target, not a linked directory" \
    'mkdir -p /run/outdir; mb /run/outdir/f 1; age 90 /run/outdir/f; mb /run/target 1; age 90 /run/target; ln -s /run/outdir /tmp/dl; ln -s /run/target /tmp/l2
     mb /tmp/big 14; age 90 /tmp/big' '[ -e /run/outdir/f ] && [ -e /run/target ] && [ -L /tmp/dl ] && [ -L /tmp/l2 ] && [ ! -e /tmp/big ]'
# The directory is swapped for a link between the listing and the delete (the sort stub runs exactly there).
mkdir -p "$W/stub"; REALSORT="$(readlink -f "$(command -v sort)")"; cp "$REALSORT" "$W/run/realsort"
printf '#!/bin/sh\n/run/realsort "$@"; rc=$?\nif [ "$1" = -rn ] && [ -d /tmp/d ] && [ ! -e /run/swapped ]; then : > /run/swapped; mv /tmp/d /tmp/d.moved; ln -s /run/outside /tmp/d; fi\nexit $rc\n' > "$W/stub/sort"; chmod 755 "$W/stub/sort"
XB="--ro-bind $W/stub/sort $REALSORT"
case_ "DGT-42 a directory swapped for a link between listing and delete: the file behind the link stays" \
    'mkdir -p /tmp/d /run/outside; mb /tmp/d/f 14; age 90 /tmp/d/f; mb /run/outside/f 1; age 90 /run/outside/f; rm -f /run/swapped' \
    '[ -e /run/swapped ] && [ -e /run/outside/f ]'
XB=""
printf '#!/bin/sh\n/run/realsort "$@"; rc=$?\nif [ "$1" = -rn ] && [ -f /tmp/f ] && [ ! -e /run/swapped ]; then : > /run/swapped; rm -f /tmp/f; head -c 14000000 /dev/zero > /tmp/f; fi\nexit $rc\n' > "$W/stub/sort"
XB="--ro-bind $W/stub/sort $REALSORT"
case_ "DGT-46 the file is replaced by a new one between listing and delete: the new one stays" \
    'mb /tmp/f 14; age 90 /tmp/f; rm -f /run/swapped' '[ -e /run/swapped ] && [ -s /tmp/f ] && [ "$(stat -c %s /tmp/f)" = 14000000 ]'
XB=""
# The clock: no RTC at boot means every file looks young or ancient.
case_ "DGT-43 files from the future or from 1970 are not judged old: kept, and said aloud" \
    'mb /tmp/future 7; mb /tmp/epoch 7; head -c 3000000 /dev/zero >> /tmp/epoch 2>/dev/null; touch -d "3 hours" /tmp/future; touch -d @1000 /tmp/epoch' \
    '[ -e /tmp/future ] && [ -e /tmp/epoch ] && echo "$OUT" | grep -q "still [0-9]*% full"'
printf '120.00 100.00\n' > "$W/run/uptime"; XB_BASE=""; XB="--ro-bind $W/run/uptime /proc/uptime"
case_ "DGT-44 the system is two minutes old: nothing is deleted, whatever the file times say" \
    'mb /tmp/a 14; age 90 /tmp/a' '[ -e /tmp/a ] && echo "$OUT" | grep -q "system is younger than 60 min"'
XB=""; XB_BASE="--ro-bind $W/run/uptime_big /proc/uptime"

# --- second review round (Odoo #2112) -------------------------------------------------
# A process opens the file AFTER the guard listed the open files (the sort stub acts in that gap).
printf '#!/bin/sh\n/run/realsort "$@"; rc=$?\nif [ "$1" = -rn ] && [ -f /tmp/a ] && [ ! -e /run/opened ]; then : > /run/opened; ( sleep 40 < /tmp/a >/dev/null 2>&1 & ); sleep 0.3; fi\nexit $rc\n' > "$W/stub/sort"
XB="--ro-bind $W/stub/sort $REALSORT"
case_ "DGT-47 a file opened after the open-file list was taken is not deleted" 'mb /tmp/a 14; age 90 /tmp/a; rm -f /run/opened' '[ -e /run/opened ] && [ -e /tmp/a ]'
XB=""
XB="--tmpfs /tmp/m"
case_ "DGT-48 a second mount below /tmp is not entered (-xdev): its old files stay" 'mb /tmp/m/inner 40; age 90 /tmp/m/inner; mb /tmp/outer 14; age 90 /tmp/outer' '[ -e /tmp/m/inner ] && [ ! -e /tmp/outer ]'
XB=""
case_ "DGT-49 the lock: a run while another holds the lock does nothing" 'mkdir /run/ga_disk_guard.lock; mb /tmp/a 14; age 90 /tmp/a' '[ -e /tmp/a ] && [ -z "$OUT" ]'
case_ "DGT-50 /tmp is handled by one rule only: with /mnt/data low, a 4-day-old file in /tmp (and in a private dir) stays" \
    'mkdir -p /tmp/systemd-private-x/tmp; mb /tmp/old 1; age 6000 /tmp/old; mb /tmp/systemd-private-x/tmp/p 1; age 6000 /tmp/systemd-private-x/tmp/p; mb /mnt/data/fill 1' \
    '[ -e /tmp/old ] && [ -e /tmp/systemd-private-x/tmp/p ] && ! grep -q "/tmp" /run/ga_disk_guard/state.json'
XB="--size 104857600 --tmpfs /mnt/data"
case_ "DGT-51 ... and with /mnt/data really low the /mnt/data cleanup still runs and leaves /tmp's files alone" \
    'mkdir -p /mnt/data/supervisor/share /var/tmp; mb /tmp/old 1; age 6000 /tmp/old; mkdir -p /mnt/data/x; head -c 80000000 /dev/zero > /mnt/data/x/f' \
    '[ -e /tmp/old ] && grep -Eq "soft|hard" /run/ga_disk_guard/state.json'
XB=""
case_ "DGT-52 the report hangs: the guard still finishes (timeout) and has deleted the file" \
    'touch /run/hang; export GA_DG_REPORT_TIMEOUT=2; T0=$(date +%s); mb /tmp/a 14; age 90 /tmp/a' '[ ! -e /tmp/a ] && [ $(( $(date +%s) - T0 )) -lt 25 ]'
case_ "DGT-53 no ga-watchdog-log on this system (#1282 not there yet): the file is deleted and one notice line says the report is skipped" \
    'sed -i "s|^WDLOG=.*|WDLOG=/nonexistent|" /run/dg; mb /tmp/a 14; age 90 /tmp/a' '[ ! -e /tmp/a ] && echo "$OUT" | grep -q "^<5>ga_disk_guard: cleanup of /tmp not reported to ga_manager"'
case_ "DGT-54 a runaway writer: two cleanups within the hour are one entry in the shared log, both are in the journal" \
    'mb /tmp/a 14; age 90 /tmp/a; sh /run/dg > /run/first 2>&1; mb /tmp/b 14; age 90 /tmp/b' \
    '[ ! -e /tmp/b ] && [ "$(grep -c "^action " /run/wdlog)" = 1 ] && echo "$OUT" | grep -q "deleted /tmp/b"'
case_ "DGT-55 many files: 2000 files of 30 KB fill /tmp, a 2 s budget: stops on time, says so, the /mnt/data part has run" \
    'export GA_DG_BUDGET_S=2; T0=$(date +%s); i=0; while [ $i -lt 2000 ]; do head -c 30720 /dev/zero > /tmp/f$i 2>/dev/null; i=$((i+1)); done; find /tmp -type f -exec touch -d "2 hours ago" {} +' \
    '[ $(( $(date +%s) - T0 )) -lt 40 ] && echo "$OUT" | grep -q "work stopped after 2s" && [ -s /run/ga_disk_guard/state.json ]'
case_ "DGT-59 15000 old files and one big one in a full /tmp: the run takes seconds, not minutes" \
    'T0=$(date +%s); mkdir /tmp/d; i=0; while [ $i -lt 15000 ]; do : > /tmp/d/f$i; i=$((i+1)); done; mb /tmp/big 14; find /tmp -type f -exec touch -d "3 hours ago" {} +; T1=$(date +%s)' \
    '[ ! -e /tmp/big ] && [ $(( $(date +%s) - T1 )) -lt 12 ]'
XB="--size 104857600 --tmpfs /mnt/data"
case_ "DGT-60 /tmp comes first: /mnt/data low and its journal vacuum hanging, the guard (killed after 6 s) has freed /tmp" \
    'touch /run/hangj; export GA_DG_DATA_BUDGET_S=100; mkdir -p /mnt/data/supervisor/share /mnt/data/x; head -c 80000000 /dev/zero > /mnt/data/x/f; mv /run/dg /run/dg.real; printf "#!/bin/sh\ntimeout -k 2 6 sh /run/dg.real > /run/dgout 2>&1 < /dev/null\ncat /run/dgout\n" > /run/dg; mb /tmp/a 14; age 90 /tmp/a' '[ ! -e /tmp/a ]'
case_ "DGT-63 the /mnt/data part has a time limit: a hanging journal vacuum ends after the budget, and the log says so" \
    'touch /run/hangj; export GA_DG_DATA_BUDGET_S=4; T0=$(date +%s); mkdir -p /mnt/data/supervisor/share /mnt/data/x; head -c 80000000 /dev/zero > /mnt/data/x/f' \
    '[ $(( $(date +%s) - T0 )) -lt 30 ] && echo "$OUT" | grep -q "the /mnt/data cleanup stopped after 4s"'
case_ "DGT-62 a state file that cannot be written does not stop the cleanup: the hard step still runs" \
    ': > /run/ga_disk_guard; mkdir -p /mnt/data/supervisor/share /mnt/data/x; head -c 80000000 /dev/zero > /mnt/data/x/f' \
    'grep -q "vacuum-size=200M" /run/journal && grep -q "vacuum-size=80M" /run/journal'
XB=""
case_ "DGT-64 at most MAX candidates per run (cap 5 of 70 files), and the log says so" \
    'export GA_DG_MAX_FILES=5; head -c 5000000 /dev/zero > /tmp/filler; i=0; while [ $i -lt 70 ]; do head -c 143360 /dev/zero > /tmp/f$i; age 180 /tmp/f$i; i=$((i+1)); done' \
    '[ "$(ls /tmp | wc -l)" = 66 ] && echo "$OUT" | grep -q "only the largest 5 candidates"'
printf '#!/bin/sh\n[ -e /run/hangfind ] && exec sleep 60\nexec /run/realfind "$@"\n' > "$W/stub/find"; chmod 755 "$W/stub/find"
XB="--ro-bind $W/stub/find $REALFIND"
case_ "DGT-65 the scan has a time limit: a hanging find ends after the budget, nothing is deleted, the log says so" \
    'touch /run/hangfind; export GA_DG_BUDGET_S=3; T0=$(date +%s); mb /tmp/a 14; age 90 /tmp/a' \
    '[ -e /tmp/a ] && [ $(( $(date +%s) - T0 )) -lt 25 ] && echo "$OUT" | grep -q "not finished within the 3s budget"'
case_ "DGT-66 host stats: a hanging scan costs at most its timeout, the other stats and the usage are published" \
    'touch /run/hangfind; T0=$(date +%s); mb /tmp/a 3; sh /run/hs' \
    '[ $(( $(date +%s) - T0 )) -lt 25 ] && jq -e ".nproc>0 and .tmp.used_pct>=0 and .tmp.largest==null" /mnt/data/supervisor/share/ga-host-stats.json'
XB=""
printf '#!/bin/sh\ncase " $* " in *" --arg big "*) case "$(cat /run/jqmode 2>/dev/null)" in garbage) echo garbage; exit 1 ;; empty) exit 0 ;; esac ;; esac\nexec /run/realjq "$@"\n' > "$W/stub/jq"; chmod 755 "$W/stub/jq"
XB="--ro-bind $W/stub/jq $REALJQ"
case_ "DGT-67 host stats: the tmp program fails with garbage on stdout: only tmp is null" \
    'echo garbage > /run/jqmode; sh /run/hs' 'jq -e ".nproc>0 and .tmp==null" /mnt/data/supervisor/share/ga-host-stats.json'
case_ "DGT-68 host stats: the tmp program prints nothing and succeeds: only tmp is null" \
    'echo empty > /run/jqmode; sh /run/hs' 'jq -e ".nproc>0 and .tmp==null" /mnt/data/supervisor/share/ga-host-stats.json'
XB=""
if grep -q '^TMP_BUDGET_S="${GA_DG_BUDGET_S:-30}"' "$DG" && grep -q '^TMP_REPORT_TIMEOUT="${GA_DG_REPORT_TIMEOUT:-20}"' "$DG" \
   && grep -q '^TMP_MAX_FILES="${GA_DG_MAX_FILES:-5000}"' "$DG" && grep -q '^DATA_BUDGET_S="${GA_DG_DATA_BUDGET_S:-90}"' "$DG"
then pass=$((pass+1)); echo "  PASS  DGT-69 the shipped defaults are 30 s, 20 s, 5000 files, 90 s (the suite overrides them by environment)"; else fail=$((fail+1)); echo "  FAIL  DGT-69 shipped default changed"; fi
# The firewall script used the shared /tmp. REAL nft in its own network namespace.
cp "${GA_FW:-$OV/libexec/ga-firewall-gate}" "$W/run/fw"; NFT=$(command -v nft || ls /usr/sbin/nft 2>/dev/null); [ -n "$NFT" ] || { echo "FAIL: nft missing"; exit 1; }
BW_SAVED="$BW"
# Which sandbox can really load nft rules differs: a user namespace with CAP_NET_ADMIN on a laptop, a
# separate network namespace under real root on a runner. The first one that loads a table is used; if
# none does, the suite FAILS (the firewall cases must never be skipped or pass without running).
NETBW=""
c="$BW_SAVED --unshare-net --unshare-user --uid 0 --gid 0 --cap-add CAP_NET_ADMIN"
if err=$(timeout 60 $c --unshare-pid --ro-bind / / --proc /proc --dev /dev "$NFT" add table inet ga_probe 2>&1); then NETBW="$c"
else
    echo "  note: bubblewrap with a user namespace cannot load nft rules: $(echo "$err" | head -n 1)"
    if err=$(timeout 60 sudo -n unshare -n "$NFT" add table inet ga_probe 2>&1); then NETBW="$BW_SAVED"; NS_ROOT=1
    else echo "  note: root with its own network namespace cannot load nft rules either: $(echo "$err" | head -n 1)"; fi
fi
[ -n "$NETBW" ] || { echo "FAIL: nft cannot load rules in any network namespace here - the firewall cases must not pass without running"; exit 1; }
if [ -n "$NS_ROOT" ]; then echo "  note: firewall cases run as root in their own mount and network namespace"; else echo "  note: firewall cases run in [$NETBW]"; fi
BW="$NETBW"
RULES_ON='nft list table inet ga_firewall 2>/dev/null | grep -q "dport 22222\|dport { 80, 8123, 22222 }\|22222"'
case_ "DGT-33 firewall: loads although /tmp is full (the script no longer uses it)" 'head -c 20000000 /dev/zero > /tmp/a 2>/dev/null; sh /run/fw > /run/fw.out 2>&1' "$RULES_ON"' && grep -q "active (allowlist)" /run/fw.out'
case_ "DGT-34 firewall: loading twice gives exactly the same rules, nothing doubled" 'sh /run/fw >/dev/null 2>&1; nft list ruleset > /run/before; sh /run/fw >/dev/null 2>&1' '[ -s /run/before ] && nft list ruleset | cmp -s - /run/before'
case_ "DGT-35 firewall: a ruleset that does not load leaves the active one in place, and says so" \
    'sh /run/fw >/dev/null 2>&1; nft list table inet ga_firewall > /run/before; sed "s/^HOST_ALLOW_TCP=.*/HOST_ALLOW_TCP=\"22222 oops\"/" /run/fw > /run/fwbad; sh /run/fwbad > /run/fw.out 2>&1' \
    '[ -s /run/before ] && nft list table inet ga_firewall | cmp -s - /run/before && grep -q "KEEPING the active one" /run/fw.out && grep -q "\"source\": \"kept-previous\"" /mnt/data/supervisor/share/ga-firewall-status.json && grep -q "\"ruleset_loaded\": true" /mnt/data/supervisor/share/ga-firewall-status.json'
case_ "DGT-36 firewall: no ruleset active and the new one does not load -> reported as unfiltered" \
    'sed "s/^HOST_ALLOW_TCP=.*/HOST_ALLOW_TCP=\"22222 oops\"/" /run/fw > /run/fwbad; sh /run/fwbad > /run/fw.out 2>&1' 'nft list ruleset >/dev/null 2>&1 && [ -z "$(nft list ruleset)" ] && grep -q UNFILTERED /run/fw.out'
case_ "DGT-37 firewall: a ruleset that cannot be written leaves the active one in place, never reported as loaded" \
    'sh /run/fw >/dev/null 2>&1; nft list table inet ga_firewall > /run/before; head -c 20000000 /dev/zero > /tmp/a 2>/dev/null; TMPDIR=/tmp sh /run/fw > /run/fw.out 2>&1' \
    '[ -s /run/before ] && nft list table inet ga_firewall | cmp -s - /run/before && grep -q "KEEPING the active one" /run/fw.out && ! grep -q "active (allowlist)" /run/fw.out'
case_ "DGT-38 firewall: a ruleset that cannot be written, with none active -> reported as unfiltered" \
    'head -c 20000000 /dev/zero > /tmp/a 2>/dev/null; TMPDIR=/tmp sh /run/fw > /run/fw.out 2>&1' 'grep -q UNFILTERED /run/fw.out && grep -q "\"ruleset_loaded\": false" /mnt/data/supervisor/share/ga-firewall-status.json'
case_ "DGT-39 firewall: nft says ok but loads nothing -> not reported as loaded" \
    'sh /run/fw >/dev/null 2>&1; nft list ruleset | grep -q "table inet ga_firewall" || exit 3; nft delete table inet ga_firewall   # real nft loads here, so a table is really there
     mkdir -p /run/p; printf "#!/bin/sh\n[ \"\$1\" != list ]\n" > /run/p/nft; chmod 755 /run/p/nft; PATH=/run/p:$PATH sh /run/fw > /run/fw.out 2>&1; rm -rf /run/p' 'grep -q UNFILTERED /run/fw.out && ! grep -q "active (allowlist)" /run/fw.out'
case_ "DGT-45 firewall: running the gate again (also twice at once) keeps the rules in place, same rules at the end" \
    'sh /run/fw >/dev/null 2>&1; nft list ruleset > /run/before; rm -f /run/done /run/gaps
     ( for i in $(seq 1 25); do sh /run/fw >/dev/null 2>&1 & sh /run/fw >/dev/null 2>&1 & wait; done; : > /run/done ) &
     n=0; g=0; while [ ! -e /run/done ]; do n=$((n+1)); nft list table inet ga_firewall >/dev/null 2>&1 || g=$((g+1)); done; echo "$n $g" > /run/gaps' \
    '[ -s /run/before ] && grep -q "table inet ga_firewall" /run/before && [ "$(cut -d" " -f1 /run/gaps)" -gt 20 ] && [ "$(cut -d" " -f2 /run/gaps)" = 0 ] && nft list ruleset | cmp -s - /run/before'
case_ "DGT-58 firewall: the ruleset file is private (mode 600) even when mktemp would not make it so" \
    'mkdir -p /run/p; printf "#!/bin/sh\nf=\"\${1%%/*}/ga-firewall.stub\$\$\"; : > \"\$f\"; echo \"\$f\"\n" > /run/p/mktemp; printf "#!/bin/sh\nif [ \"\$1\" = -f ]; then stat -c %%a \"\$2\" > /run/mode; fi\n[ \"\$1\" != list ]\n" > /run/p/nft; chmod 755 /run/p/nft /run/p/mktemp; umask 022; PATH=/run/p:$PATH sh /run/fw > /run/fw.out 2>&1; rm -rf /run/p' \
    '[ "$(cat /run/mode)" = 600 ]'
BW="$BW_SAVED"; NS_ROOT=""
D="$OV/lib/systemd/system/zram-tmp.service.d/10-ga-size.conf"
if [ "$(grep -c '^ExecStart=' "$D")" = 2 ] && [ "$(grep -m1 '^ExecStart=' "$D")" = "ExecStart=" ] && grep -qx 'ExecStart=/usr/libexec/haos-zram -t fs -m tmp -s 64M' "$D"
then pass=$((pass+1)); echo "  PASS  DGT-30 /tmp size override replaces upstream's command"; else fail=$((fail+1)); echo "  FAIL  DGT-30"; fi
# nothing of ours may depend on the shared /tmp any more
# Everything that runs on a device, both boards, the bundle hook, any file name. Only the files that
# MEAN /tmp (the guard, its stats, its unit, the last-resort crash bundle) are exempt, by name.
SCAN="buildroot-external/rootfs-overlay buildroot-external/package buildroot-dsgw210/board buildroot-ihost/rootfs-overlay scripts/ota-delta/rauc-hook-delta scripts/container-delta buildroot-external/patches-haos"
left=$(cd "$ROOT" && { grep -rnIE '/tmp([/}"'"'"' ]|$)' $SCAN; grep -rnIE 'mktemp( +-[a-zA-Z]+)* *[)`|;&]' $SCAN; grep -rnIE 'mktemp[^#|;)]* -[a-zA-Z]*t([ a-zA-Z]|$)' $SCAN; } 2>/dev/null \
    | grep -vE ':[0-9]+: *#|/mnt/data|\.md:|/(ga_disk_guard|ga-host-stats|ga-disk-guard\.service|collect_crash_bundle\.sh|build-ga-oci-delta-apply\.sh):|0110-ga-rauc-signing-keyring' )   # 0110: a genimage build-host script, not on a device
if [ -z "$left" ]; then pass=$((pass+1)); echo "  PASS  DGT-31 no GA script writes to /tmp"; else fail=$((fail+1)); echo "  FAIL  DGT-31 $left"; fi
T="$OV/lib/tmpfiles.d/ga-docker-tmp.conf"
# Both daemons need the entry. containerd passes it on to the shims and runc. dockerd resets TMPDIR to a
# directory below its data root, but the mount package inside it reads the variable once at process start.
own_tmp() { grep -qx 'Environment=TMPDIR=/run/ga-docker-tmp' "$1" && grep -q '^ExecStartPre=-/bin/mkdir -p -m 0700 /run/ga-docker-tmp$' "$1" && grep -qx 'd /run/ga-docker-tmp 0700 root root -' "$T"; }
if own_tmp "$OV/lib/systemd/system/containerd.service.d/20-ga-tmpdir.conf"
then pass=$((pass+1)); echo "  PASS  DGT-32 containerd (and so the shims and runc) has its own temp directory, made at boot, and its failure cannot stop containerd"; else fail=$((fail+1)); echo "  FAIL  DGT-32"; fi
if own_tmp "$OV/lib/systemd/system/docker.service.d/20-ga-tmpdir.conf"
then pass=$((pass+1)); echo "  PASS  DGT-70 dockerd has it from process start, so a full /tmp cannot stop it from creating a container"; else fail=$((fail+1)); echo "  FAIL  DGT-70"; fi
U="$ROOT/buildroot-external/rootfs-overlay/etc/systemd/system/ga-disk-guard.service"
if grep -Eq '^TimeoutStartSec=[0-9]+s?$' "$U"; then pass=$((pass+1)); echo "  PASS  DGT-61 ga-disk-guard.service has a start timeout"; else fail=$((fail+1)); echo "  FAIL  DGT-61 ga-disk-guard.service has no TimeoutStartSec"; fi
echo "$((pass+fail)) checks executed, 0 skipped, $fail failed ($fw_run firewall cases executed)"
[ "$fw_run" -eq 9 ] || { echo "FAIL: $fw_run of 9 firewall cases ran"; exit 1; }
[ $((pass+fail)) -eq 60 ] || { echo "FAIL: expected 60 checks"; exit 1; }
[ $fail = 0 ]
