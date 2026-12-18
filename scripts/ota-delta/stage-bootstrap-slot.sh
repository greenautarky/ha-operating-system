#!/usr/bin/env bash
# stage-bootstrap-slot.sh - build a DELTA BOOTSTRAP slot LOCALLY (ADR-0056 amendment, Odoo #2176).
#
# Problem: a BOSv1.6.2 device's ga-rauc-install knows no delta. It fetches
#   releases/<os-version>/<ga_release>/haos_<board>-<os-version>.raucb
# and runs `rauc install` on whatever that file is. A delta bundle carries its own install hook and
# decoder (ADR-0056), so staged UNDER THE FULL BUNDLE'S NAME it is installed by that old client too:
# about 40 MB on the wire instead of about 200 MB. This script builds exactly that slot, into a local
# directory. It does not upload anything and contains no network command (the self-test greps for that).
#
#   stage-bootstrap-slot.sh --from <1.6.2 FINAL .raucb> --to <1.6.3-rcN .raucb> --decoder <static xdelta3> \
#       --key K --cert C --keyring R [--intermediate I] --out-root DIR --key-class test|release [--os-version V]
#
# Everything that names the slot is READ from the target bundle, never typed:
#   <ga_release>  = [meta.ga] release of --to   (the label MUST equal the release the device will run:
#                   ga_manager reconciles the job against /etc/ga-release after the reboot, and the
#                   1.6.2 installer refuses any label that is not BOSvX.Y.Z[-rcN|-devN])
#   <os-version>  = [update] version of --to    (what push-ota.sh stages under)
#   <board>       = [update] compatible of --to (haos-<board>); --from must be the same board
# Layout written under --out-root (refused if the slot directory is not empty):
#   releases/<os-version>/<ga_release>/haos_<board>-<os-version>.raucb          the DELTA, under the full name
#   releases/<os-version>/<ga_release>/haos_<board>-<os-version>.raucb.sha256   "<sha256>  <name>"
#   releases/<os-version>/<ga_release>/haos_<board>-<os-version>.raucb.meta.json  payload=delta-bootstrap, base, hashes, key class
#   releases/<os-version>/<ga_release>/_full/haos_<board>-<os-version>.raucb(+.sha256)  the real full bundle (swap-back / recovery)
#   releases/<os-version>/<ga_release>/BOOTSTRAP-SLOT.txt                         what this slot is and how to undo it
#
# DANGER IT DOES NOT REMOVE: while this slot is staged, EVERY device that fetches this label gets the
# delta. A device whose running image is not the --from image refuses it in install-check before any slot
# is touched (ADR-0056 B1) - but a 1.6.2 installer has no fallback, the job fails, and the device stays on
# its old release. Dispatch only the cohort whose base matches; see ga-ihost-docs
# DESIGN-ota-delta-bootstrap-1.6.2-to-1.6.3.md.
#
# --key-class test     signs with the key you give (a throw-away or bench CA). Writes TEST-KEY-DO-NOT-PUBLISH.
# --key-class release  signs with the release key. Needs GA_BOOTSTRAP_GO=go:<from-release>:<to-release>
#                      in the environment - Thomas' go for exactly this pair (friction, not security).
# Environment: GA_DELTA_* overrides of make-delta-bundle.sh (test pins / emulator) are passed through ONLY
# for --key-class test; for release they are removed.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
GEN="${GA_BOOTSTRAP_GEN:-$HERE/make-delta-bundle.sh}"
RAUC="${GA_RAUC:-rauc}"
die() { echo "stage-bootstrap-slot: $*" >&2; exit 1; }
FROM="" TO="" DECODER="" KEY="" CERT="" KEYRING="" INTER="" OUT="" CLASS="" OSV=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM="$2"; shift 2 ;; --to) TO="$2"; shift 2 ;; --decoder) DECODER="$2"; shift 2 ;;
    --key) KEY="$2"; shift 2 ;; --cert) CERT="$2"; shift 2 ;; --keyring) KEYRING="$2"; shift 2 ;;
    --intermediate) INTER="$2"; shift 2 ;; --out-root) OUT="$2"; shift 2 ;;
    --key-class) CLASS="$2"; shift 2 ;; --os-version) OSV="$2"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
for v in FROM TO DECODER KEY CERT KEYRING OUT CLASS; do [ -n "${!v}" ] || die "--$(echo "$v" | tr '[:upper:]_' '[:lower:]-' | sed 's/^out$/out-root/; s/^class$/key-class/') is required"; done
case "$CLASS" in test|release) ;; *) die "--key-class must be test or release" ;; esac
for f in "$FROM" "$TO" "$DECODER" "$KEY" "$CERT" "$KEYRING" "$GEN"; do [ -f "$f" ] || die "no such file: $f"; done
for t in unsquashfs sha256sum awk "$RAUC"; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done

# the output must be a LOCAL scratch tree, never the OTA store and never a remote spec
case "$OUT" in
  *:*) die "--out-root '$OUT' looks like a remote spec (host:path): this script only writes locally" ;;
esac
OUTABS="$(mkdir -p "$OUT" && cd "$OUT" && pwd -P)"
for bad in /srv/ota /data/ota /srv/ota/releases /data/ota/releases "${OTA_SERVER_PATH:-/nonexistent-ota-path}"; do
  case "$OUTABS/" in "$bad"/*|"$bad") die "--out-root $OUTABS is inside the OTA store ($bad): stage locally, upload with push-ota.sh after review" ;; esac
done

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
mf() { unsquashfs -cat "$1" manifest.raucm 2>/dev/null | tr -d '\r'; }
mfget() {  # <manifest text> <group> <key>
  printf '%s\n' "$1" | awk -v g="[$2]" -v k="$3" '/^\[/ { on = ($0 == g); next } on { i = index($0, "="); if (i && substr($0, 1, i - 1) == k) { print substr($0, i + 1); exit } }'
}
for b in "$FROM" "$TO"; do "$RAUC" info --keyring "$KEYRING" "$b" >/dev/null 2>&1 || die "$b does not verify against $KEYRING"; done
FM="$(mf "$FROM")"; TM="$(mf "$TO")"
FROM_REL="$(mfget "$FM" meta.ga release)"; TO_REL="$(mfget "$TM" meta.ga release)"
COMPAT="$(mfget "$TM" update compatible)"; [ "$COMPAT" = "$(mfget "$FM" update compatible)" ] || die "the two bundles are for different boards"
BOARD="${COMPAT#haos-}"; case "$BOARD" in ihost|dsgw210) ;; *) die "unknown board '$BOARD'" ;; esac
OSVER="$(mfget "$TM" update version)"
re='^BOSv[0-9]+\.[0-9]+\.[0-9]+(-(rc|dev)[0-9]+)?$'
[[ "$FROM_REL" =~ $re ]] && [[ "$TO_REL" =~ $re ]] || die "both bundles need a [meta.ga] release label like BOSvX.Y.Z[-rcN] (from '$FROM_REL', to '$TO_REL')"
[ "$FROM_REL" != "$TO_REL" ] || die "from and to are the same release ($TO_REL)"
[[ "$OSVER" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "the target's [update] version '$OSVER' is not digits and dots (the 1.6.2 installer refuses anything else)"
[ -z "$OSV" ] || [ "$OSV" = "$OSVER" ] || die "--os-version $OSV but the target bundle says $OSVER"
if [ "$CLASS" = release ]; then
  [ "${GA_BOOTSTRAP_GO:-}" = "go:$FROM_REL:$TO_REL" ] || die "--key-class release needs GA_BOOTSTRAP_GO=go:$FROM_REL:$TO_REL (Thomas' go for exactly this pair)"
  unset GA_DELTA_DECODER_PINS GA_DELTA_EMU_armv7 GA_DELTA_EMU_aarch64
fi

SLOT="$OUTABS/releases/$OSVER/$TO_REL"
FULLNAME="haos_${BOARD}-${OSVER}.raucb"
if [ -d "$SLOT" ] && [ -n "$(ls -A "$SLOT" 2>/dev/null)" ]; then die "$SLOT is not empty - refusing to overwrite a staged slot"; fi

# build the delta with the real generator (its self-check decodes with the shipped decoder, byte for byte)
ARGS=(--from "$FROM" --to "$TO" --decoder "$DECODER" --key "$KEY" --cert "$CERT" --keyring "$KEYRING" --out "$WORK/gen")
[ -z "$INTER" ] || ARGS+=(--intermediate "$INTER")
"$GEN" "${ARGS[@]}" >&2 || die "make-delta-bundle.sh failed - nothing staged"
D="$(ls "$WORK/gen"/*.delta-from-*.raucb 2>/dev/null | head -n 1)"; [ -f "$D" ] || die "the generator wrote no delta bundle"
"$RAUC" info --keyring "$KEYRING" "$D" >/dev/null 2>&1 || die "the delta bundle does not verify"
case "$(basename "$D")" in *".delta-from-$FROM_REL.raucb") ;; *) die "the generator named the delta '$(basename "$D")', expected ...delta-from-$FROM_REL.raucb" ;; esac
DM="$(mf "$D")"
[ "$(mfget "$DM" meta.ga release)" = "$TO_REL" ] || die "the delta's release is not the target's"
FROM_SHA_ROOTFS="$(mfget "$DM" meta.ga-delta rootfs_from_sha256)"
FROM_SHA_KERNEL="$(mfget "$DM" meta.ga-delta kernel_from_sha256)"
[ -n "$FROM_SHA_ROOTFS" ] && [ -n "$FROM_SHA_KERNEL" ] || die "the delta manifest carries no base hashes"
DSIZE="$(stat -c %s "$D")"; FSIZE="$(stat -c %s "$TO")"
[ "$DSIZE" -lt "$FSIZE" ] || die "the delta ($DSIZE bytes) is not smaller than the full bundle ($FSIZE) - nothing to bootstrap"
DSHA="$(sha256sum "$D" | awk '{print $1}')"; FSHA="$(sha256sum "$TO" | awk '{print $1}')"

mkdir -p "$SLOT/_full"
cp "$D" "$SLOT/$FULLNAME"
printf '%s  %s\n' "$DSHA" "$FULLNAME" > "$SLOT/$FULLNAME.sha256"
cp "$TO" "$SLOT/_full/$FULLNAME"
printf '%s  %s\n' "$FSHA" "$FULLNAME" > "$SLOT/_full/$FULLNAME.sha256"
cat > "$SLOT/$FULLNAME.meta.json" <<JSON
{"ga_release":"$TO_REL","haos_version":"$OSVER","board":"$BOARD","bundle":"$FULLNAME","sha256":"$DSHA","payload":"delta-bootstrap","delta_from_release":"$FROM_REL","base_rootfs_sha256":"$FROM_SHA_ROOTFS","base_kernel_sha256":"$FROM_SHA_KERNEL","full_sha256":"$FSHA","full_bytes":$FSIZE,"delta_bytes":$DSIZE,"key_class":"$CLASS"}
JSON
[ "$CLASS" != test ] || printf 'Signed with a TEST key: devices that trust only the release root refuse this bundle. Never upload.\n' > "$SLOT/TEST-KEY-DO-NOT-PUBLISH"
cat > "$SLOT/BOOTSTRAP-SLOT.txt" <<TXT
DELTA BOOTSTRAP SLOT for $TO_REL (board $BOARD, OS version $OSVER)
  $FULLNAME in this directory is NOT the full bundle: it is the delta from $FROM_REL ($DSIZE bytes; full is $FSIZE).
  Only devices running EXACTLY the $FROM_REL image (rootfs sha256 $FROM_SHA_ROOTFS) can install it.
  Anything else refuses it in install-check (nothing written) and a $FROM_REL installer has no fallback.
Undo / recovery (swap the full bundle back, same names):
  cp _full/$FULLNAME $FULLNAME && cp _full/$FULLNAME.sha256 $FULLNAME.sha256   (then re-stage meta.json without payload=delta-bootstrap)
TXT
echo "stage-bootstrap-slot: slot $SLOT"
echo "stage-bootstrap-slot: delta $DSIZE bytes (full $FSIZE) from $FROM_REL to $TO_REL, board $BOARD, key class $CLASS"
