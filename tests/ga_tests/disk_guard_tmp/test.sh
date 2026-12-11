#!/bin/bash
# disk_guard_tmp — the LIVE ga_disk_guard and ga-host-stats with a real, small /tmp (Odoo #2112).
#
# Each case runs in a bubblewrap sandbox whose /tmp is a fresh 15 MB tmpfs, the size
# that failed on K181. Stubs: journalctl (records a vacuum) and docker.
# GA_DG points it at another guard (red proof).
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; OV="$ROOT/buildroot-external/rootfs-overlay/usr"
DG="${GA_DG:-$OV/sbin/ga_disk_guard}"; HS="$OV/libexec/ga-host-stats"
BW=""
for c in "bwrap" "sudo -n bwrap"; do timeout 20 $c --unshare-pid --ro-bind / / --proc /proc --dev /dev true 2>/dev/null && { BW="$c"; break; }; done
[ -n "$BW" ] || { echo "FAIL: bubblewrap cannot create a sandbox here - this suite must not pass without running"; exit 1; }
W="$(mktemp -d "${HOME}/.dgtmp-XXXXXX")" || exit 1; trap 'rm -rf "${W:?}"' EXIT
mkdir -p "$W/mnt/data/supervisor/share" "$W/run" "$W/bin"
printf '#!/bin/sh\ncase "$*" in *vacuum*) echo vacuum >> /run/journal ;; esac\nexit 0\n' > "$W/bin/journalctl"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/docker"; chmod +x "$W/bin/"*
pass=0; fail=0
case_() {   # NAME  SETUP  CHECK   (both run inside the sandbox; $OUT = the guard's output)
    local name="$1" prog
    prog="age() { touch -d \"\$1 minutes ago\" \"\$2\"; }; mb() { head -c \$(( \$2 * 1048576 )) /dev/zero > \"\$1\"; }
$2
OUT=\$(sh /run/dg 2>&1); $3"
    cp "$DG" "$W/run/dg"; cp "$HS" "$W/run/hs"; rm -f "$W/run/journal"; rm -rf "${W:?}/run/ga_disk_guard"
    if timeout 60 $BW --unshare-pid --ro-bind / / --proc /proc --dev /dev --size 15728640 --tmpfs /tmp --bind "$W/run" /run --bind "$W/mnt" /mnt \
        --ro-bind "$W/bin/journalctl" "$(readlink -f "$(command -v journalctl)")" --ro-bind "$OV/libexec" /usr/libexec \
        bash -c "$prog" > "$W/log" 2>&1
    then pass=$((pass+1)); echo "  PASS  $name"; else fail=$((fail+1)); echo "  FAIL  $name"; sed 's/^/        /' "$W/log" | head -5; fi
}
case_ "DGT-01 one forgotten file fills /tmp: deleted, logged with name, size and age" \
    'mb /tmp/export.bin 14; age 90 /tmp/export.bin' '[ ! -e /tmp/export.bin ] && echo "$OUT" | grep -q "deleted /tmp/export.bin (14336 KB, 90 min old)"'
case_ "DGT-02 the journal is not touched" 'mb /tmp/a 14; age 90 /tmp/a' '[ ! -e /run/journal ]'
case_ "DGT-03 a healthy /tmp: nothing deleted, journal untouched, silent (red if /tmp is added to MONITOR_PATHS)" \
    'mb /tmp/a 2; age 9000 /tmp/a' '[ -e /tmp/a ] && [ ! -e /run/journal ] && [ -z "$OUT" ]'
case_ "DGT-04 80 %: reported, nothing deleted" 'mb /tmp/a 12; age 90 /tmp/a' '[ -e /tmp/a ] && echo "$OUT" | grep -q "^<4>.*/tmp is 8[0-9]% full"'
case_ "DGT-05 ... and reported once, not every 5 minutes" 'mb /tmp/a 12; sh /run/dg >/dev/null' '[ -z "$OUT" ]'
case_ "DGT-06 younger than 1 h: kept, and said aloud" 'mb /tmp/a 14; age 30 /tmp/a' '[ -e /tmp/a ] && echo "$OUT" | grep -q "^<3>.*still 9[0-9]% full"'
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
D="$OV/lib/systemd/system/zram-tmp.service.d/10-ga-size.conf"
if [ "$(grep -c '^ExecStart=' "$D")" = 2 ] && [ "$(grep -m1 '^ExecStart=' "$D")" = "ExecStart=" ] && grep -qx 'ExecStart=/usr/libexec/haos-zram -t fs -m tmp -s 64M' "$D"
then pass=$((pass+1)); echo "  PASS  DGT-30 /tmp size override replaces upstream's command"; else fail=$((fail+1)); echo "  FAIL  DGT-30"; fi
echo "$((pass+fail)) checks, $fail failed"; [ $((pass+fail)) -eq 15 ] || exit 1; [ $fail = 0 ]
