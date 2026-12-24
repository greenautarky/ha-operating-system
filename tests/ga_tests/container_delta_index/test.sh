#!/bin/bash
# container_delta_index — the WP6 container-delta index: checker, generator, and the fixtures that
# both must handle (seam page sections 2-4). Host-runnable: rauc, jq, openssl, tar, sha256sum.
# Keys are THROWAWAY test keys generated per run and deleted with the work dir; the OTA release key
# is never read. Every red case names the check that must refuse it and is asserted by that name
# (a case that finds nothing to check FAILS); the guards are also run against MUTANTS of the live
# checker and each mutant must make its case go green (rule 6/50); extraction failures FAIL, never skip.
#
#   CDI-01  good fixture passes, with a minimum number of checks (a checker that checks nothing fails)
#   CDI-02  must flag: unsigned, wrong key, index.json changed after signing, base diff_id mismatch,
#           wrong arch, wrong board, previous release's index, OS compatible, ratio >= 0.9 as built,
#           index.json.release != meta.release, plus missing/changed delta file, empty index, missing field
#   CDI-03  mutants of the live checker: each guard removed -> its red case is no longer flagged
#   CDI-04  generator: built (layout, fields, checker passes), not_worth (no file), off, no_base,
#           failed (nothing left behind), unchanged image, wrong-arch image, create tool not the pinned one
#   CDI-05  the generator publishes nothing when its own checker refuses (mutant checker)
#   CDI-06  the scripts hold no literal /tmp
#   CDI_VERBOSE=1 prints the checker's refusal lines of every red case
#   GA_CDX_REAL_CREATE=<ga-oci-delta-create binary> additionally runs the generator with the REAL tool
#   GA_CDX_REAL_FIXTURE=<dir> additionally checks a real fixture set (index.raucb, index.json, cert.pem, board arch release)
set -u
export GA_CDX_TEST=1   # the fake tools and pin overrides below are test-mode only; the gate cases unset it
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DIR="$ROOT/scripts/container-delta"
CHECK="$DIR/check-container-delta-index.sh"; GEN="$DIR/make-container-delta-index.sh"
MKOCI="$(dirname "$0")/mkoci.sh"
pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1${2:+ ($2)}"; fail=$((fail+1)); }
ok() { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-}"; fi; }
for t in rauc jq openssl tar sha256sum awk gzip; do command -v "$t" >/dev/null || { echo "FATAL: $t missing" >&2; exit 1; }; done
[ -x "$CHECK" ] && [ -x "$GEN" ] && [ -x "$MKOCI" ] || { echo "FATAL: checker, generator or mkoci missing" >&2; exit 1; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cdi-XXXXXX")"; [ -d "$WORK" ] || { echo "FATAL: no work dir" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
export TMPDIR="$WORK"
SHA() { sha256sum "$1" | cut -d' ' -f1; }
UMOCI="${GA_CDX_UMOCI:-}"
if [ -z "$UMOCI" ]; then UMOCI="$WORK/umoci"; "$ROOT/scripts/container-delta/fetch-umoci.sh" "$UMOCI" >/dev/null 2>&1 || { echo "FATAL: cannot fetch the pinned umoci (set GA_CDX_UMOCI)" >&2; exit 1; }; fi
mkkey() {  # <name>: a throwaway key and self-signed cert
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout "$WORK/$1.key" -out "$WORK/$1.crt" -subj "/CN=cdi-test-$1" -days 2 >/dev/null 2>&1 \
    || { echo "FATAL: cannot make a test key" >&2; exit 1; }
}
mkkey good; mkkey other
REL=BOSv1.6.3-rc2; PREV=BOSv1.6.2; D1='sha256:1111111111111111111111111111111111111111111111111111111111111111'
D2='sha256:2222222222222222222222222222222222222222222222222222222222222222'; D3='sha256:3333333333333333333333333333333333333333333333333333333333333333'

printf '{"architecture":"arm64","rootfs":{"type":"layers","diff_ids":["x"]}}' > "$WORK/cfg.blob"; printf 'another config' > "$WORK/cfg.other"
printf '{"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":["%s","%s"]},"container_config":{}}' "$D2" "$D3" > "$WORK/regcfg.json"
printf '{"architecture":"arm64","os":"linux","rootfs":{"type":"layers","diff_ids":["%s"]}}' "$D3" > "$WORK/regcfg.bad.json"
# fixture <dir> [key=good] [compat] [meta_release] [index_filter] [delta_bytes] — a signed index dir; returns nothing
#   index_filter: a jq filter applied to index.json BEFORE signing (so the signature covers it)
fixture() {
  local d="$1" key="${2:-good}" compat="${3:-haos-dsgw210-container-index}" mrel="${4:-$REL}" filt="${5:-.}" dbytes="${6:-2000}"
  rm -rf "$d"; mkdir -p "$d" "$WORK/b.$$"; rm -rf "$WORK/b.$$"; mkdir -p "$WORK/b.$$"
  head -c "$dbytes" /dev/zero | tr '\0' 'x' > "$d/core-1-2.ocidelta"; ( cd "$d" && sha256sum core-1-2.ocidelta > core-1-2.ocidelta.sha256 )
  cp "$WORK/regcfg.json" "$d/core-2.config.json"
  local ds; ds="$(SHA "$d/core-1-2.ocidelta")"
  jq -n --arg rel "$REL" --arg base "$PREV" --arg ds "$ds" --argjson sz "$dbytes" --arg d1 "$D1" --arg d2 "$D2" --arg d3 "$D3" --arg cd "sha256:$(SHA "$WORK/cfg.blob")" --arg rcd "sha256:$(SHA "$WORK/regcfg.json")" '
    {schema: 1, board: "dsgw210", arch: "aarch64", release: $rel, base_release: $base,
     deltas: [{name: "core", image: "ghcr.io/example/core-aarch64",
       from: {tag: "1", manifest_digest: $d1, diff_ids: [$d1, $d3]},
       to: {tag: "2", manifest_digest: $d2, config_digest: $cd, registry_config_digest: $rcd, registry_config_file: "core-2.config.json", diff_ids: [$d2, $d3], compressed_digests: [$d2, $d3]},
       file: "core-1-2.ocidelta", sha256: $ds, size: $sz,
       delta_bytes: $sz, replaced_bytes: 10000, ratio: ($sz / 10000), required_bytes: (($sz + 10000) * 12 / 10 | ceil),
       tool: {name: "oci-delta", commit: "15c02d0356635b40687523e20b5dadd34222cc83", patch: "oci-delta#97 blockwriter"}}],
     generator: {repo: "ga-ops", commit: "0000000", run: "0"}}' | jq "$filt" > "$d/index.json"
  cp "$d/index.json" "$WORK/b.$$/index.json"; openssl rand -out "$WORK/b.$$/padding.bin" 8192
  printf '[update]\ncompatible=%s\nversion=%s\n\n[bundle]\nformat=verity\n\n[meta.ga-container]\nindex_sha256=%s\nrelease=%s\nschema=1\n' \
    "$compat" "$mrel" "$(SHA "$d/index.json")" "$mrel" > "$WORK/b.$$/manifest.raucm"
  rauc bundle --cert="$WORK/$key.crt" --key="$WORK/$key.key" "$WORK/b.$$" "$d/index.raucb" >"$WORK/rauc.$$.log" 2>&1 || { echo "FATAL: rauc bundle failed: $(tail -2 "$WORK/rauc.$$.log")" >&2; exit 1; }
  rm -rf "$WORK/b.$$"
}
check() {  # <checker> <dir> [extra args] -> $OUT, $RC
  local c="$1" d="$2"; shift 2
  OUT="$("$c" --dir "$d" --keyring "$WORK/good.crt" --board dsgw210 --arch aarch64 --release "$REL" "$@" 2>&1)"; RC=$?
}
# red <label> <check-label-that-must-fail> <dir> [extra]: rc 1, and that very check named FAIL, and the checks ran
red() {
  local lbl="$1" want="$2" d="$3"; shift 3; check "$CHECK" "$d" "$@"
  ok "CDI-02 $lbl: refused (rc 1)" "[ $RC -eq 1 ]" "rc=$RC: $(echo "$OUT" | tail -2)"
  [ -z "${CDI_VERBOSE:-}" ] || echo "$OUT" | grep '^FAIL' | cut -c1-200 | sed 's/^/          checker: /'
  ok "CDI-02 $lbl: refused by '$want'" "echo \"\$OUT\" | grep -q '^FAIL $want'" "$(echo "$OUT" | grep '^FAIL' | head -3 | tr '\n' '|')"
}

# ── CDI-01: the good fixture ────────────────────────────────────────────────
fixture "$WORK/good"
check "$CHECK" "$WORK/good"; n="$(echo "$OUT" | sed -n 's/^checked \([0-9]*\) checks, 0 failed$/\1/p')"
ok "CDI-01 good fixture passes (rc 0)" "[ $RC -eq 0 ]" "rc=$RC: $(echo "$OUT" | grep '^FAIL')"
ok "CDI-01 good fixture ran at least 17 checks (found: ${n:-none})" "[ '${n:-0}' -ge 17 ]"
printf '%s\n%s\n' "$D1" "$D3" > "$WORK/base.good"; printf '%s\n%s\n' "$D2" "$D3" > "$WORK/base.bad"
check "$CHECK" "$WORK/good" --base "core=$WORK/base.good"
ok "CDI-01 good fixture passes the base check with the right diff_ids" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q '^ok   5 base core'" "$(echo "$OUT" | tail -2)"
# the same fixture dir twice must not be what a red case varies: every red case below is built by fixture() from the SAME generator

# ── CDI-02: must flag ───────────────────────────────────────────────────────
fixture "$WORK/r1"; ( cd "$WORK/r1" && rm index.raucb && printf 'not a bundle, no signature at all\n%.0s' $(seq 1 400) > index.raucb )
red "unsigned index.raucb (a plain file, no signature at all)" "1 signature" "$WORK/r1"
fixture "$WORK/r1c"; sz="$(stat -c %s "$WORK/r1c/index.raucb")"; head -c $((sz - 8)) "$WORK/r1c/index.raucb" > "$WORK/r1c/x"; head -c 8 /dev/zero >> "$WORK/r1c/x"; mv "$WORK/r1c/x" "$WORK/r1c/index.raucb"
red "index.raucb with its signature cut off (signature size 0)" "1 signature" "$WORK/r1c"
fixture "$WORK/r1b" other
red "index.raucb signed with a key that is not in the keyring" "1 signature" "$WORK/r1b"
fixture "$WORK/r2"; jq '.deltas[0].tag_note = "changed after signing"' "$WORK/r2/index.json" > "$WORK/r2/x" && mv "$WORK/r2/x" "$WORK/r2/index.json"
red "index.json changed after signing" "4 index: sha256(index.json)" "$WORK/r2"
fixture "$WORK/r3"
red "base diff_id mismatch" "5 base core" "$WORK/r3" --base "core=$WORK/base.bad"
fixture "$WORK/r4" good haos-dsgw210-container-index "$REL" '.arch = "armv7"'
red "wrong arch in index.json" "4 arch" "$WORK/r4"
fixture "$WORK/r5" good haos-ihost-container-index "$REL" '.board = "ihost"'
red "wrong board (compatible)" "2 compatible" "$WORK/r5"
red "wrong board (index.json.board)" "4 board" "$WORK/r5"
fixture "$WORK/r6" good haos-dsgw210-container-index "$PREV" ".release = \"$PREV\""
red "index of the previous release" "3 replay" "$WORK/r6"
fixture "$WORK/r7" good haos-dsgw210
red "index.raucb with the OS compatible" "2 compatible" "$WORK/r7"
fixture "$WORK/r8" good haos-dsgw210-container-index "$REL" '.' 9500
red "delta with ratio >= 0.9 published as built" "core Q3" "$WORK/r8"
fixture "$WORK/r9" good haos-dsgw210-container-index "$REL" ".release = \"$PREV\""
red "index.json.release != meta.release" "4 index: index.json.release" "$WORK/r9"
fixture "$WORK/r10"; rm "$WORK/r10/core-1-2.ocidelta"
red "delta file missing" "core file" "$WORK/r10"
fixture "$WORK/r11"; printf 'y' >> "$WORK/r11/core-1-2.ocidelta"
red "delta file changed (size and sha256)" "core size" "$WORK/r11"
red "delta file changed (sha256)" "core sha256" "$WORK/r11"
fixture "$WORK/r12" good haos-dsgw210-container-index "$REL" '.deltas = []'
red "empty index" "deltas" "$WORK/r12"
fixture "$WORK/r13" good haos-dsgw210-container-index "$REL" 'del(.deltas[0].required_bytes)'
red "a seam field is missing" "schema fields" "$WORK/r13"
fixture "$WORK/r14" good haos-dsgw210-container-index "$REL" '.schema = 2'
red "index.json.schema is not 1" "4 schema" "$WORK/r14"
fixture "$WORK/r15"
red "wrong to.config_digest (the target config blob hashes to something else)" "config_digest core" "$WORK/r15" --target-config "core=$WORK/cfg.other"
check "$CHECK" "$WORK/r15" --target-config "core=$WORK/cfg.blob"
ok "CDI-02 the same fixture passes with the RIGHT target config blob" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q '^ok   config_digest core'" "$(echo "$OUT" | tail -2)"
fixture "$WORK/r16" good haos-dsgw210-container-index "$REL" '.deltas[0].to.config_digest = "sha256:abc"'
red "malformed to.config_digest" "config_digest format" "$WORK/r16"
fixture "$WORK/r17" good haos-dsgw210-container-index "$REL" 'del(.deltas[0].to.config_digest)'
red "to.config_digest missing" "schema fields" "$WORK/r17"
fixture "$WORK/r18" good haos-dsgw210-container-index "$REL" '.deltas[0].required_bytes = 12000'
red "required_bytes below 1.2 x (delta + rebuilt layers) (12000 < 14400)" "core required_bytes" "$WORK/r18"
fixture "$WORK/r19" good haos-dsgw210-container-index "$REL" '.deltas[0].image = ""'
red "empty string counts as a missing field" "schema fields" "$WORK/r19"
fixture "$WORK/r20" good haos-dsgw210-container-index "$REL" '.deltas[0].to.compressed_digests = []'
red "empty list counts as a missing field" "schema fields" "$WORK/r20"
fixture "$WORK/r21" good haos-dsgw210-container-index "$REL" '.deltas[0].to.registry_config_digest = "sha256:0000000000000000000000000000000000000000000000000000000000000000"'
red "wrong to.registry_config_digest (the file hashes to something else)" "core registry_config_digest" "$WORK/r21"
fixture "$WORK/r22"; rm "$WORK/r22/core-2.config.json"
red "to.registry_config_file missing from the release directory" "core registry_config_file" "$WORK/r22"
fixture "$WORK/r23"; cp "$WORK/regcfg.bad.json" "$WORK/r23/core-2.config.json"
jq --arg d "sha256:$(SHA "$WORK/regcfg.bad.json")" '.deltas[0].to.registry_config_digest = $d' "$WORK/r23/index.json" > "$WORK/r23/x"; mv "$WORK/r23/x" "$WORK/r23/index.json"
# (re-sign: the index changed) -> rebuild the bundle around the new index.json
rm -rf "$WORK/b23"; mkdir "$WORK/b23"; cp "$WORK/r23/index.json" "$WORK/b23/"; openssl rand -out "$WORK/b23/padding.bin" 8192
printf '[update]\ncompatible=haos-dsgw210-container-index\nversion=%s\n\n[bundle]\nformat=verity\n\n[meta.ga-container]\nindex_sha256=%s\nrelease=%s\nschema=1\n' "$REL" "$(SHA "$WORK/r23/index.json")" "$REL" > "$WORK/b23/manifest.raucm"
rm "$WORK/r23/index.raucb"; rauc bundle --cert="$WORK/good.crt" --key="$WORK/good.key" "$WORK/b23" "$WORK/r23/index.raucb" >/dev/null 2>&1
red "the registry config's rootfs.diff_ids differ from to.diff_ids (digest and file consistent)" "core registry_config diff_ids" "$WORK/r23"
fixture "$WORK/r24" good haos-dsgw210-container-index "$REL" 'del(.deltas[0].to.registry_config_digest)'
red "to.registry_config_digest missing" "schema fields" "$WORK/r24"
# a TEST-ONLY marker is never publishable
fixture "$WORK/r25"; echo test > "$WORK/r25/TEST-ONLY"
red "a directory with a TEST-ONLY marker" "TEST-ONLY" "$WORK/r25"
check "$CHECK" "$WORK/r25" --allow-test-only
ok "CDI-02 the same directory passes with --allow-test-only in test mode (and only then)" "[ $RC -eq 0 ]" "$(echo "$OUT" | tail -2)"
OUT="$(env -u GA_CDX_TEST "$CHECK" --dir "$WORK/r25" --keyring "$WORK/good.crt" --board dsgw210 --arch aarch64 --release "$REL" --allow-test-only 2>&1)"; RC=$?
ok "CDI-02 --allow-test-only without GA_CDX_TEST=1 is still refused" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q '^FAIL TEST-ONLY'" "rc=$RC"
OUT="$(env -u GA_CDX_TEST GA_RAUC=/bin/true "$CHECK" --dir "$WORK/good" --keyring "$WORK/good.crt" --board dsgw210 --arch aarch64 --release "$REL" 2>&1)"; RC=$?
ok "CDI-02 the checker refuses GA_RAUC without GA_CDX_TEST=1 (exit 2)" "[ $RC -eq 2 ] && echo \"\$OUT\" | grep -q 'GA_RAUC is set without GA_CDX_TEST=1'" "rc=$RC $OUT"
# usage guards: the pinned board -> arch table
"$CHECK" --dir "$WORK/good" --keyring "$WORK/good.crt" --board dsgw210 --arch armv7 --release "$REL" >/dev/null 2>&1; rc=$?
ok "CDI-02 checker refuses board dsgw210 with arch armv7 (exit 2)" "[ $rc -eq 2 ]" "rc=$rc"

# ── CDI-03: mutants of the LIVE checker ─────────────────────────────────────
# mutant <name> <sed> <red dir> <label that must stop failing>
mutant() {
  local m="$WORK/mut.$1.sh"; sed "$2" "$CHECK" > "$m"; chmod +x "$m"
  if cmp -s "$CHECK" "$m"; then FAIL "CDI-03 mutant $1 did not change the checker (extraction broke)"; return; fi
  check "$m" "$3" "${@:5}"
  ok "CDI-03 mutant '$1' no longer flags '$4' (the guard is what flags it)" "! echo \"\$OUT\" | grep -q '^FAIL $4'" "still flagged"
}
mutant nosig 's/^if \[ "\$rc" -ne 0 \]; then$/if false; then/' "$WORK/r1b" "1 signature"
mutant nosha 's/\[ -n "\$M_SHA" \] && \[ "\$(sha "\$IJ")" = "\$M_SHA" \]/true/' "$WORK/r2" "4 index"
mutant nocompat 's/^if \[ "\$COMPAT" = "\$WANT_COMPAT" \]; then/if true; then/' "$WORK/r7" "2 compatible"
mutant noreplay 's/^if \[ "\$M_REL" = "\$REL" \]; then/if true; then/' "$WORK/r6" "3 replay"
mutant noratio 's/\[ \$((delta \* 10)) -lt \$((repl \* 9)) \]/true/' "$WORK/r8" "core Q3"
mutant nobase 's/elif \[ "\$have" = "\$want" \]; then/elif true; then/' "$WORK/r3" "5 base core" --base "core=$WORK/base.bad"
mutant noarch 's/= "\$ARCH" \] && ok "4 index.json.arch/= "$ARCH" -o 1 ] \&\& ok "4 index.json.arch/' "$WORK/r4" "4 arch"

mutant nocfg 's/elif \[ "\$have" = "sha256:\$(sha "\$bf")" \]; then/elif true; then/' "$WORK/r15" "config_digest core" --target-config "core=$WORK/cfg.other"
mutant noreq 's/\[ \$((req \* 10)) -ge \$(((delta + repl) \* 12)) \]/true/' "$WORK/r18" "core required_bytes"
mutant noempty 's/or \$v == "" or \$v == \[\]//' "$WORK/r19" "schema fields"

mutant norcd 's/\[ "sha256:\$(sha "\$DIR\/\$rcf")" = "\$rcd" \] \&\& ok/true \&\& ok/' "$WORK/r21" "core registry_config_digest"
mutant norcdi 's/^ *\[ "\$(jq -c .*&& ok "\$name: the registry config/         true \&\& ok "$name: the registry config/' "$WORK/r23" "core registry_config diff_ids"

# ── CDI-04: the generator ───────────────────────────────────────────────────
mkdir -p "$WORK/bin" "$WORK/fx" "$WORK/l1" "$WORK/l2" "$WORK/l3"
head -c 200000 /dev/urandom > "$WORK/l1/big.bin"; echo base > "$WORK/l1/f"; cp "$WORK/l1/big.bin" "$WORK/l2/big.bin"
printf X | dd of="$WORK/l2/big.bin" bs=1 seek=1000 conv=notrunc 2>/dev/null; echo new > "$WORK/l2/f"; echo common > "$WORK/l3/c"
"$MKOCI" "$WORK/fx/core-aarch64-1" arm64 "$WORK/l1" "$WORK/l3"; "$MKOCI" "$WORK/fx/core-aarch64-2" arm64 "$WORK/l2" "$WORK/l3"
"$MKOCI" "$WORK/fx/same-1" arm64 "$WORK/l3"; "$MKOCI" "$WORK/fx/same-2" arm64 "$WORK/l3"
"$MKOCI" "$WORK/fx/amd-2" amd64 "$WORK/l2" "$WORK/l3"
# fake skopeo: docker://<image>:<ref> -> $FX/<image basename>-<ref>
cat > "$WORK/bin/skopeo" <<'SK'
#!/bin/bash
[ -z "${FAKE_SKOPEO_LOG:-}" ] || echo "$*" >> "$FAKE_SKOPEO_LOG"
src=""; dst=""; for a in "$@"; do case "$a" in docker://*) src="${a#docker://}" ;; oci-archive:*) dst="${a#oci-archive:}" ;; esac; done
case "$src" in
  *@sha256:*) hex="${src##*@sha256:}"; [ -f "$FX/.map-$hex" ] || { echo "fake skopeo: unknown digest $hex" >&2; exit 1; }; f="$(cat "$FX/.map-$hex")" ;;
  *) f="$FX/$(basename "${src%:*}" | sed 's#.*/##')-${src##*:}"; [ -f "$f" ] || { echo "fake skopeo: no fixture $f" >&2; exit 1; } ;;
esac
if [ "$1" = inspect ]; then   # the registry serves a DOCKER schema2 manifest naming a DOCKER-style config (the archive's OCI config + container_config)
  m="blobs/sha256/$(tar -xOf "$f" index.json | jq -r '.manifests[0].digest[7:]')"
  cfg="$(tar -xOf "$f" "blobs/sha256/$(tar -xOf "$f" "$m" | jq -r '.config.digest[7:]')" | jq -c '. + {container_config: {}}')"
  [ -z "${FAKE_MUTATE_CFG:-}" ] || cfg="$(printf '%s' "$cfg" | sed 's/"os":"linux"/"os":"linuw"/')"   # one byte changed; the manifest below names THIS config
  case " $* " in *" --config "*) printf '%s' "$cfg"; exit 0 ;; esac
  out="$(tar -xOf "$f" "$m" | jq -c --arg d "sha256:$(printf '%s' "$cfg" | sha256sum | cut -c1-64)" '.mediaType = "application/vnd.docker.distribution.manifest.v2+json" | .config.digest = $d')"
  printf '%s\n' "$out"
  printf '%s' "$f" > "$FX/.map-$(printf '%s\n' "$out" | sha256sum | cut -c1-64)"   # a digest the registry would serve this manifest under
  exit 0
fi
cp "$f" "$dst"
SK
chmod +x "$WORK/bin/skopeo"
# fake create tool: a file of $FAKE_DELTA_BYTES; pinned through a pin file of this test
cat > "$WORK/bin/ga-oci-delta-create" <<'CT'
#!/bin/bash
[ "$#" -eq 4 ] || exit 2
[ -z "${FAKE_FAIL:-}" ] || { echo "fake create failure" >&2; exit 1; }
head -c "${FAKE_DELTA_BYTES:-3000}" /dev/zero | tr '\0' 'd' > "$3"
CT
chmod +x "$WORK/bin/ga-oci-delta-create"
printf 'amd64\t%s\n' "$(SHA "$WORK/bin/ga-oci-delta-create")" > "$WORK/pins.tsv"
gen() {  # <outdir> [args...] -> $OUT $RC; runs with the fake tools
  local o="$1"; shift
  OUT="$(FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="${PINS:-$WORK/pins.tsv}" \
    "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$o" \
    --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "${TOOLBIN:-$WORK/bin/ga-oci-delta-create}" --key "$WORK/good.key" --cert "$WORK/good.crt" "$@" 2>&1)"; RC=$?
}
# fake decoder (a file; its sha256 is pinned for aarch64 here) and a fake verify script: rc FAKE_VERIFY_RC, or 4 when the delta file name matches FAKE_VERIFY_FAIL
echo 'fake decoder' > "$WORK/bin/fakeapply"; chmod +x "$WORK/bin/fakeapply"
printf 'aarch64\t%s\n' "$(SHA "$WORK/bin/fakeapply")" > "$WORK/pins.apply"; export GA_CDX_APPLY_PINS="$WORK/pins.apply"
cat > "$WORK/bin/fakeverify" <<'FV'
#!/bin/bash
[ -z "${FAKE_VERIFY_LOG:-}" ] || echo "$*" >> "$FAKE_VERIFY_LOG"
d=""; while [ $# -gt 0 ]; do [ "$1" = --delta ] && d="$(basename "$2")"; shift; done
echo "layers: 1 of 1 equal"
[ -z "${FAKE_VERIFY_FAIL:-}" ] || case "$d" in $FAKE_VERIFY_FAIL) echo "verify: DIGEST MISMATCH"; exit 4 ;; esac
exit "${FAKE_VERIFY_RC:-0}"
FV
chmod +x "$WORK/bin/fakeverify"; export GA_CDX_VERIFY="$WORK/bin/fakeverify"
IMG_CORE='core|ghcr.io/example/core-aarch64|1|2'
CD="releases/18.0/$REL/containers/dsgw210"
gen "$WORK/o1" --image "$IMG_CORE"
ok "CDI-04 built: rc 0 and 'status: built'" "[ $RC -eq 0 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ]" "rc=$RC: $(echo "$OUT" | tail -3)"
ok "CDI-04 built: layout releases/<os>/<release>/containers/<board>/ with index.raucb index.json delta + sidecar" \
  "[ -f '$WORK/o1/$CD/index.raucb' ] && [ -f '$WORK/o1/$CD/index.json' ] && [ -f '$WORK/o1/$CD/core-1-2.ocidelta' ] && [ -f '$WORK/o1/$CD/core-1-2.ocidelta.sha256' ]"
ok "CDI-04 built: the checker passes on the published directory" "'$CHECK' --dir '$WORK/o1/$CD' --keyring '$WORK/good.crt' --board dsgw210 --arch aarch64 --release '$REL' --allow-test-only >/dev/null"
IJ="$WORK/o1/$CD/index.json"
ok "CDI-04 built: delta_bytes = file size 3000, replaced_bytes = compressed size of the changed layer, ratio = delta / replaced" \
  "[ \"\$(jq -r '.deltas[0].delta_bytes' '$IJ')\" = 3000 ] && [ \"\$(jq -r '.deltas[0].replaced_bytes' '$IJ')\" = \"\$(jq -r '.layers[0].size' <(tar -xOf '$WORK/fx/core-aarch64-2' blobs/sha256/\$(tar -xOf '$WORK/fx/core-aarch64-2' index.json | jq -r '.manifests[0].digest[7:]')))\" ]"
ok "CDI-04 built: from/to diff_ids and compressed digests come from the images (2 layers each, 1 shared)" \
  "[ \"\$(jq -r '.deltas[0] | [(.from.diff_ids|length), (.to.diff_ids|length), (.to.compressed_digests|length), (.from.diff_ids[1] == .to.diff_ids[1])] | @csv' '$IJ')\" = '2,2,2,true' ]"
ok "CDI-04 built: manifest_digest is the REGISTRY's (sha256 of the raw manifest it serves), not the converted OCI manifest of the archive" \
  "[ \"\$(jq -r '.deltas[0].to.manifest_digest' '$IJ')\" = \"sha256:\$(FX='$WORK/fx' '$WORK/bin/skopeo' inspect --raw docker://ghcr.io/example/core-aarch64:2 | sha256sum | cut -c1-64)\" ]"
ok "CDI-04 built: registry config published (exact bytes), sha256 = to.registry_config_digest = the config digest the registry's manifest names, file name signed" \
  "[ \"\$(jq -r '.deltas[0].to.registry_config_file' '$IJ')\" = core-2.config.json ] && [ \"sha256:\$(sha256sum '$WORK/o1/$CD/core-2.config.json' | cut -c1-64)\" = \"\$(jq -r '.deltas[0].to.registry_config_digest' '$IJ')\" ] && [ \"\$(jq -r '.deltas[0].to.registry_config_digest' '$IJ')\" = \"\$(FX='$WORK/fx' '$WORK/bin/skopeo' inspect --raw docker://ghcr.io/example/core-aarch64:2 | jq -r .config.digest)\" ]"
ok "CDI-04 built: to.config_digest (the decoder's OCI config) differs from the registry's docker config digest, as it must" "[ \"\$(jq -r '.deltas[0].to.config_digest' '$IJ')\" != \"\$(jq -r '.deltas[0].to.registry_config_digest' '$IJ')\" ]"
ok "CDI-04 built: tool pin recorded (commit 15c02d03...)" "[ \"\$(jq -r '.deltas[0].tool.commit' '$IJ')\" = 15c02d0356635b40687523e20b5dadd34222cc83 ]"
ok "CDI-04 built: the signed index.raucb is the OS-incompatible container index" \
  "rauc info --keyring='$WORK/good.crt' '$WORK/o1/$CD/index.raucb' 2>&1 | grep -q \"Compatible: *'haos-dsgw210-container-index'\""
# the payload inside the bundle is index.json itself (extract the verified bundle)
if command -v unsquashfs >/dev/null; then
  rm -rf "$WORK/x1"; unsquashfs -no-progress -d "$WORK/x1" "$WORK/o1/$CD/index.raucb" >/dev/null 2>&1
  ok "CDI-04 built: the bundle payload holds index.json (identical) and an 8 KiB padding.bin" "cmp -s '$WORK/x1/index.json' '$IJ' && [ \"\$(stat -c %s '$WORK/x1/padding.bin')\" = 8192 ]"
fi
# Q3: delta >= 0.9 x replaced
repl="$(jq -r '.deltas[0].replaced_bytes' "$IJ")"
OUT="$(FAKE_DELTA_BYTES=$((repl * 95 / 100)) FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o2" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-04 not_worth: rc 0, 'status: not_worth'" "[ $RC -eq 0 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: not_worth' ]" "rc=$RC: $(echo "$OUT" | tail -2)"
ok "CDI-04 not_worth: no delta file, no index published" "[ ! -e '$WORK/o2/$CD/core-1-2.ocidelta' ] && [ ! -e '$WORK/o2/$CD/index.raucb' ] && [ ! -e '$WORK/o2/$CD/index.json' ]"
OUT="$(FAKE_DELTA_BYTES=$((repl * 89 / 100)) FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o2b" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-04 0.89 x replaced is still built (the boundary is 0.9)" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ]" "$(echo "$OUT" | tail -2)"
# off / no_base
gen "$WORK/o3" --image "$IMG_CORE" --off
ok "CDI-04 off: 'status: off', rc 0, nothing written" "[ $RC -eq 0 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: off' ] && [ ! -e '$WORK/o3' ]"
OUT="$(FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "" --out "$WORK/o4" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-04 no_base: 'status: no_base', rc 0, nothing written" "[ $RC -eq 0 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: no_base' ] && [ ! -e '$WORK/o4' ]"
# failed: create tool fails -> nothing left behind
OUT="$(FAKE_FAIL=1 FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o5" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-04 failed: create tool error -> rc 1, 'status: failed', no file published" "[ $RC -eq 1 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && [ -z \"\$(find '$WORK/o5' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -2)"
# a wrong-arch image
gen "$WORK/o6" --image 'amd|ghcr.io/example/amd|1|2'
cp "$WORK/fx/core-aarch64-1" "$WORK/fx/amd-1"; gen "$WORK/o6" --image 'amd|ghcr.io/example/amd|1|2'
ok "CDI-04 an image of the wrong architecture fails (config architecture amd64, board needs arm64)" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'image architecture is .amd64.' && [ -z \"\$(find '$WORK/o6' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -2)"
# an unchanged image gets no entry; the changed one is still built
gen "$WORK/o7" --image 'same|ghcr.io/example/same|1|2' --image "$IMG_CORE"
ok "CDI-04 an image with unchanged layers gets no delta; the other is built" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && [ \"\$(jq -r '[.deltas[].name] | join(\",\")' '$WORK/o7/$CD/index.json')\" = core ] && jq -e '.images[] | select(.name == \"same\" and .status == \"unchanged\")' '$WORK/o7/$CD/status.json' >/dev/null" "$(echo "$OUT" | tail -2)"
# the create tool must be the pinned one
printf 'amd64\t%s\n' "$(printf 'x' | sha256sum | cut -d' ' -f1)" > "$WORK/pins.wrong"
PINS="$WORK/pins.wrong" gen "$WORK/o8" --image "$IMG_CORE"
ok "CDI-04 a create tool that is not the pinned build is refused before anything runs" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'does not match its pin' && [ ! -e '$WORK/o8' ]" "rc=$RC $(echo "$OUT" | tail -2)"
# an unknown board and a board/arch mismatch
OUT="$(GA_SKOPEO="$WORK/bin/skopeo" "$GEN" --board toaster --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o9" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-04 an unknown board is refused" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q \"unknown board\"" "rc=$RC"

# ── CDI-09: the hard publish rule (an image whose apply proof fails gets NO delta) ──
cp "$WORK/fx/core-aarch64-1" "$WORK/fx/other-1"; cp "$WORK/fx/core-aarch64-2" "$WORK/fx/other-2"
OUT="$(FAKE_VERIFY_FAIL='core-*' FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o12" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" --image 'other|ghcr.io/example/other|1|2' 2>&1)"; RC=$?
O12="$WORK/o12/$CD"
ok "CDI-09 an image that fails the apply proof gets no delta; the other is published; the log is loud" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q 'VERIFY FAILED for core' && [ ! -e '$O12/core-1-2.ocidelta' ] && [ -f '$O12/other-1-2.ocidelta' ] && [ \"\$(jq -r '[.deltas[].name] | join(\",\")' '$O12/index.json')\" = other ]" "rc=$RC $(echo "$OUT" | tail -3)"
ok "CDI-09 status.json says {failed, verify_failed} for the refused image" "jq -e '.images[] | select(.name == \"core\" and .status == \"failed\" and .reason == \"verify_failed\")' '$O12/status.json' >/dev/null"
ok "CDI-09 the index published for the rest passes the checker" "'$CHECK' --dir '$O12' --keyring '$WORK/good.crt' --board dsgw210 --arch aarch64 --release '$REL' --allow-test-only >/dev/null"
OUT="$(FAKE_VERIFY_RC=4 FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o13" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-09 when no delta passes the proof: 'status: failed', rc 1, nothing published" "[ $RC -eq 1 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && [ -z \"\$(find '$WORK/o13' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -3)"
# the decoder must be the pinned one
printf 'aarch64\t%s\n' "$(printf y | sha256sum | cut -d' ' -f1)" > "$WORK/pins.apply.wrong"
OUT="$(GA_CDX_APPLY_PINS="$WORK/pins.apply.wrong" FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o14" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-09 a decoder that is not the pinned build is refused before anything runs" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'apply decoder does not match its pin' && [ ! -e '$WORK/o14' ]" "rc=$RC $(echo "$OUT" | tail -2)"
OUT="$(FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o15" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-09 no --apply-tool, no delta: the generator refuses to run without the apply proof" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'apply-tool is required' && [ ! -e '$WORK/o15' ]" "rc=$RC"
# mutant: the verify call removed -> the refused image is published (the guard is what stops it)
mkdir -p "$WORK/gv/scripts"; cp -r "$DIR" "$WORK/gv/scripts/container-delta"; cp -r "$ROOT/scripts/lib" "$WORK/gv/scripts/lib"
sed -i 's/vrc=0; "\$VERIFY" --apply/vrc=0; true --apply/' "$WORK/gv/scripts/container-delta/make-container-delta-index.sh"
cmp -s "$GEN" "$WORK/gv/scripts/container-delta/make-container-delta-index.sh" && FAIL "CDI-09 mutant (verify removed) did not change the generator (extraction broke)"
OUT="$(FAKE_VERIFY_RC=4 FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$WORK/gv/scripts/container-delta/make-container-delta-index.sh" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o16" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-09 MUTANT without the verify step publishes the delta the proof would have refused (red as intended)" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && [ -f '$WORK/o16/$CD/core-1-2.ocidelta' ]" "rc=$RC $(echo "$OUT" | tail -2)"

# ── CDI-10: no bypass from the environment; the output of a test run is marked ──
GENARGS=(--board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE")
for ovr in GA_CDX_VERIFY=/bin/true GA_SKOPEO="$WORK/bin/skopeo" GA_RAUC=/usr/bin/rauc GA_CDX_APPLY_PINS="$WORK/pins.apply" GA_CDX_CREATE_PINS="$WORK/pins.tsv" GA_OCI_DELTA_PINS="$WORK/pins.tsv"; do
  OUT="$(env -u GA_CDX_TEST "$ovr" FX="$WORK/fx" PATH="$PATH" "$GEN" "${GENARGS[@]}" --out "$WORK/o20" 2>&1)"; RC=$?
  ok "CDI-10 ${ovr%%=*} without GA_CDX_TEST=1: refused (hard error, status failed, nothing written)" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'set without GA_CDX_TEST=1: refused' && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && [ ! -e '$WORK/o20' ]" "rc=$RC $(echo "$OUT" | tail -2)"
done
OUT="$(env -u GA_CDX_TEST GA_CDX_VERIFY=/bin/true "$GEN" "${GENARGS[@]}" --out "$WORK/o20" 2>&1)"; RC=$?
ok "CDI-10 red proof: GA_CDX_VERIFY=/bin/true alone (no GA_CDX_TEST) is refused before anything is fetched" "[ $RC -eq 1 ] && ! echo \"\$OUT\" | grep -q 'apply proof ok'" "rc=$RC"
OUT="$(FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --out "$WORK/o21" 2>&1)"; RC=$?
ok "CDI-10 with GA_CDX_TEST=1 every override is announced loudly" "echo \"\$OUT\" | grep -q 'TEST MODE' && echo \"\$OUT\" | grep -q 'OVERRIDE ACTIVE: GA_SKOPEO' && echo \"\$OUT\" | grep -q 'OVERRIDE ACTIVE: GA_CDX_VERIFY' && echo \"\$OUT\" | grep -q 'OVERRIDE ACTIVE: GA_CDX_APPLY_PINS'" "$(echo "$OUT" | head -4)"
ok "CDI-10 a test-mode output carries the TEST-ONLY marker, and the checker refuses it (without --allow-test-only)" "[ -f '$WORK/o21/$CD/TEST-ONLY' ] && ! '$CHECK' --dir '$WORK/o21/$CD' --keyring '$WORK/good.crt' --board dsgw210 --arch aarch64 --release '$REL' >/dev/null 2>&1" "rc=$RC"

# ── CDI-11: the tools run are private copies; the runner is allow-listed and recorded ──
LOG="$WORK/fv.log"; rm -f "$LOG"
OUT="$(FAKE_VERIFY_LOG="$LOG" FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --out "$WORK/o22" 2>&1)"; RC=$?
ap="$(sed -n 's/.*--apply \([^ ]*\).*/\1/p' "$LOG" | head -1)"
ok "CDI-11 the decoder the proof runs is a copy in the run's private temp dir, not the path given (check-then-use gap closed)" "[ -n '$ap' ] && [ '$ap' != '$WORK/bin/fakeapply' ] && case '$ap' in $WORK/ga-cdx.*/bin/ga-oci-delta-apply) true ;; *) false ;; esac" "ap=$ap"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/qemu-aarch64-static"; chmod +x "$WORK/bin/qemu-aarch64-static"; cp "$WORK/bin/qemu-aarch64-static" "$WORK/bin/qemu-arm-static"
OUT="$(FAKE_VERIFY_LOG="$LOG" FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --apply-runner "$WORK/bin/qemu-aarch64-static" --out "$WORK/o23" 2>&1)"; RC=$?
ok "CDI-11 --apply-runner qemu-aarch64-static is accepted for dsgw210 and its sha256 is recorded in status.json (not pinned)" "[ $RC -eq 0 ] && [ \"\$(jq -r '.runner.sha256' '$WORK/o23/$CD/status.json')\" = \"$(SHA "$WORK/bin/qemu-aarch64-static")\" ] && [ \"\$(jq -r '.runner.pinned' '$WORK/o23/$CD/status.json')\" = false ] && [ \"\$(jq -r '.decoder_sha256' '$WORK/o23/$CD/status.json')\" = \"$(SHA "$WORK/bin/fakeapply")\" ]" "rc=$RC out=$(echo "$OUT" | grep "apply runner") runner=$(jq -c .runner "$WORK/o23/$CD/status.json" 2>&1) want=$(SHA "$WORK/bin/qemu-aarch64-static") dec=$(jq -r .decoder_sha256 "$WORK/o23/$CD/status.json" 2>&1) fakeapply=$(SHA "$WORK/bin/fakeapply")"
for r in 'bash' 'qemu-aarch64-static --foo' '/bin/sh -c id' 'qemu-arm-static' 'qemu-x86_64-static'; do
  OUT="$(FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --apply-runner "$r" --out "$WORK/o24" 2>&1)"; RC=$?
  ok "CDI-11 --apply-runner '$r' is refused (allow-list: one word, qemu-aarch64-static for aarch64 / qemu-arm-static for armv7)" "[ $RC -eq 1 ] && [ ! -e '$WORK/o24' ] && echo \"\$OUT\" | grep -q 'apply-runner'" "rc=$RC $(echo "$OUT" | tail -2)"
done

# ── CDI-12: "reused" layers are checked (verify script, fake decoder output) ──
VER="$DIR/verify-container-delta-apply.sh"
mkout() {  # <to archive> <out> <digest-to-omit>...   a decoder-like output archive: the target without the omitted layer blobs
  local t="$1" o="$2"; shift 2; rm -rf "$WORK/mo"; mkdir "$WORK/mo"; tar -xf "$t" -C "$WORK/mo"
  for d in "$@"; do rm -f "$WORK/mo/blobs/sha256/${d#sha256:}"; done
  tar -cf "$o" -C "$WORK/mo" index.json oci-layout blobs
}
tm="$(tar -xOf "$WORK/fx/core-aarch64-2" index.json | jq -r '.manifests[0].digest[7:]')"
lay=($(tar -xOf "$WORK/fx/core-aarch64-2" "blobs/sha256/$tm" | jq -r '.layers[].digest'))   # [changed layer, shared layer]
mkout "$WORK/fx/core-aarch64-2" "$WORK/out.good.tar" "${lay[1]}"
mkout "$WORK/fx/core-aarch64-2" "$WORK/out.neither.tar" "${lay[0]}" "${lay[1]}"
cat > "$WORK/bin/fakedec" <<'FD'
#!/bin/bash
echo "VmHWM: 1 kB"; cp "$FAKE_OUT" "$2"; echo "apply took 0 s, result: ok"
FD
chmod +x "$WORK/bin/fakedec"; echo x > "$WORK/dummy.delta"
vfy() { OUT="$(FAKE_OUT="$1" "$VER" --umoci "$UMOCI" --apply "$WORK/bin/fakedec" --delta "$WORK/dummy.delta" --from "${2:-$WORK/fx/core-aarch64-1}" --to "$WORK/fx/core-aarch64-2" 2>&1)"; RC=$?; }
vfy "$WORK/out.good.tar"
ok "CDI-12 a decoder output that carries only the rebuilt layer passes: the shared layer is the base's (diff_id, digest, blob re-hashed)" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q 'layers: 2 of 2 equal' && echo \"\$OUT\" | grep -q 'layer 1 reused equal'" "rc=$RC $(echo "$OUT" | tail -3)"
vfy "$WORK/out.neither.tar"
ok "CDI-12 a target layer neither rebuilt nor in the base is refused (rc 4)" "[ $RC -eq 4 ] && echo \"\$OUT\" | grep -q 'layer 0: neither rebuilt nor in the base image'" "rc=$RC $(echo "$OUT" | tail -3)"
GA_MKOCI_GZIP='gzip -n -1 -c' "$MKOCI" "$WORK/fx/base-gz1.tar" arm64 "$WORK/l1" "$WORK/l3"
vfy "$WORK/out.good.tar" "$WORK/fx/base-gz1.tar"
ok "CDI-12 a reused layer whose compressed digest is not the base's for that diff_id is refused" "[ $RC -eq 4 ] && echo \"\$OUT\" | grep -q 'layer 1: the base.s layer for this diff_id has another compressed digest'" "rc=$RC $(echo "$OUT" | tail -3)"
OUT="$(GA_CDX_TEST=1 FAKE_OUT="$WORK/out.good.tar" "$VER" --umoci "$UMOCI" --apply "$WORK/bin/fakedec" --delta "$WORK/dummy.delta" --from "$WORK/fx/core-aarch64-1" --to "$WORK/fx/core-aarch64-2" --runner 'sh -c id' 2>&1)"; RC=$?
ok "CDI-12 the verify script refuses a free-form --runner (exit 2)" "[ $RC -eq 2 ]" "rc=$RC"
OUT="$(FAKE_OUT="$WORK/out.good.tar" "$VER" --umoci "$UMOCI" --apply "$WORK/bin/fakedec" --delta "$WORK/dummy.delta" --from "$WORK/fx/core-aarch64-1" --to "$WORK/fx/core-aarch64-2" --registry-config "$WORK/regcfg.json" --registry-config-digest "sha256:$(SHA "$WORK/regcfg.json")" --load-proof classic=unix:///var/run/docker.sock=/var/lib/docker 2>&1)"; RC=$?
ok "CDI-12 the verify script refuses the default docker socket for the load proof (exit 2)" "[ $RC -eq 2 ] && echo \"\$OUT\" | grep -q 'default docker socket'" "rc=$RC $OUT"

# ── CDI-14: the image stores of the load proof are a BOARD TABLE entry, not an option ──
"$MKOCI" "$WORK/fx/ih-1" arm "$WORK/l1" "$WORK/l3"; "$MKOCI" "$WORK/fx/ih-2" arm "$WORK/l2" "$WORK/l3"
printf 'aarch64\t%s\narmv7\t%s\n' "$(SHA "$WORK/bin/fakeapply")" "$(SHA "$WORK/bin/fakeapply")" > "$WORK/pins.apply2"
OUT="$(GA_CDX_APPLY_PINS="$WORK/pins.apply2" FX="$WORK/fx" PATH="$WORK/bin:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --out "$WORK/o40" 2>&1)"; RC=$?
ok "CDI-14 board dsgw210: the load proof must pass on classic,containerd" "echo \"\$OUT\" | grep -q 'board dsgw210: the load proof must pass on the image store(s): classic,containerd'" "$(echo "$OUT" | head -5)"
OUT="$(GA_CDX_APPLY_PINS="$WORK/pins.apply2" FX="$WORK/fx" PATH="$WORK/bin:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" --board ihost --arch armv7 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image 'ih|ghcr.io/example/ih|1|2' --out "$WORK/o41" 2>&1)"; RC=$?
ok "CDI-14 board ihost: classic,containerd (the fleet has both stores)" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q 'board ihost: the load proof must pass on the image store(s): classic,containerd$'" "rc=$RC $(echo "$OUT" | tail -4)"
OUT="$(FX="$WORK/fx" PATH="$WORK/bin:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --docker-stores classic --out "$WORK/o42" 2>&1)"; RC=$?
ok "CDI-14 there is no --docker-stores option any more (the board table decides)" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'unknown argument' && [ ! -e '$WORK/o42' ]" "rc=$RC"

# ── CDI-13: tags are resolved once; partial summary; socket path; hostile layers ──
SL="$WORK/skopeo.log"; rm -f "$SL"
OUT="$(FAKE_SKOPEO_LOG="$SL" FX="$WORK/fx" PATH="$WORK/bin:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --out "$WORK/o30" 2>&1)"; RC=$?
ok "CDI-13 each tag is resolved ONCE (one tag-form call per ref); every other registry call goes by @sha256" "[ \"\$(grep docker:// '$SL' | grep -vc '@sha256:')\" = 2 ] && [ \"\$(grep -c '@sha256:' '$SL')\" -ge 5 ]" "$(cat "$SL" | head -9)"
cd_copy="$(grep '^copy ' "$SL" | grep -o '@sha256:[0-9a-f]*' | sort -u)"; cd_read="$(grep inspect "$SL" | grep -o '@sha256:[0-9a-f]*' | sort -u)"
missing="$(comm -23 <(printf '%s\n' "$cd_copy") <(printf '%s\n' "$cd_read"))"
ok "CDI-13 the fetch and the manifest read use the same digest (every copied digest is a digest whose manifest was read)" "[ -n '$(echo $cd_copy)' ] && [ -z '$missing' ]" "copy=$cd_copy read=$cd_read"
ok "CDI-13 status.json records the digests the tags were resolved to" "jq -e '.images[0] | (.from_resolved_digest | test(\"^sha256:[0-9a-f]{64}$\")) and (.to_resolved_digest | test(\"^sha256:[0-9a-f]{64}$\"))' '$WORK/o30/$CD/status.json' >/dev/null"
ok "CDI-13 a partial result prints a loud summary and says partial: true" "echo \"\$(cat \"\$WORK/o12.out\" 2>/dev/null)\" >/dev/null; jq -e '.partial == true' '$WORK/o12/$CD/status.json' >/dev/null"
OUT="$(FAKE_VERIFY_FAIL='core-*' FX="$WORK/fx" PATH="$WORK/bin:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --image 'other|ghcr.io/example/other|1|2' --out "$WORK/o31" 2>&1)"; RC=$?
ok "CDI-13 partial: exit 0, loud 'PARTIAL: 1 of 2 images WITHOUT delta: core', partial: true in status.json" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q 'PARTIAL: 1 of 2 images WITHOUT delta: core' && jq -e '.partial == true' '$WORK/o31/$CD/status.json' >/dev/null" "rc=$RC $(echo "$OUT" | tail -3)"
ok "CDI-13 a complete result carries no partial flag" "! jq -e '.partial' '$WORK/o30/$CD/status.json' >/dev/null 2>&1"
LONGT="$WORK/$(printf 'a%.0s' $(seq 1 60))"; mkdir -p "$LONGT"
OUT="$(TMPDIR="$LONGT" FX="$WORK/fx" PATH="$WORK/bin:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$GEN" "${GENARGS[@]}" --out "$WORK/o32" 2>&1)"; RC=$?
ok "CDI-13 a TMPDIR whose dockerd socket path would exceed 100 characters is refused with a clear message" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'too long: the throwaway dockerd socket path' && [ ! -e '$WORK/o32' ]" "rc=$RC $(echo "$OUT" | tail -2)"

# hostile layers in the BASE image: whiteouts that point outside the work dir are refused before anything is deleted
HL="$WORK/hostile"; mkdir -p "$HL"; echo keep > "$WORK/sentinel"
python3 - "$HL" "$WORK" <<'PY'
import sys, tarfile, io
d, work = sys.argv[1:3]
def add(t, name, data=b"", typ=tarfile.REGTYPE, link=""):
    i = tarfile.TarInfo(name); i.type = typ; i.linkname = link; i.size = len(data) if typ == tarfile.REGTYPE else 0
    t.addfile(i, io.BytesIO(data) if typ == tarfile.REGTYPE else None)
with tarfile.open(d + "/dotdot.tar", "w") as t: add(t, "../../.wh.sentinel")            # whiteout for ../../sentinel = outside the work dir
with tarfile.open(d + "/sym1.tar", "w") as t: add(t, "lnk", typ=tarfile.SYMTYPE, link=work)  # a symlink out of the root
with tarfile.open(d + "/sym2.tar", "w") as t: add(t, "lnk/.wh.sentinel")                  # a whiteout THROUGH it
# write-through: layer 1 makes a symlink to an ABSOLUTE host dir / a relative escape chain, layer 2 writes a file through it
os_out = work + "/outdir"
with tarfile.open(d + "/wt1.tar", "w") as t: add(t, "var/run", typ=tarfile.SYMTYPE, link=os_out)
with tarfile.open(d + "/wt2.tar", "w") as t: add(t, "var/run/x", b"pwn")
with tarfile.open(d + "/rel1.tar", "w") as t: add(t, "a", typ=tarfile.SYMTYPE, link="../../..")
with tarfile.open(d + "/rel2.tar", "w") as t: add(t, "a/x", b"pwn")
with tarfile.open(d + "/bare.tar", "w") as t: add(t, ".wh.")
with tarfile.open(d + "/nl.tar", "w") as t: add(t, "dir/a\nb", b"x")
# legitimate: an ABSOLUTE symlink (as real images have: /bin -> /usr/bin) and a whiteout through it, then a RELATIVE one
with tarfile.open(d + "/legit1.tar", "w") as t:
    add(t, "usr/bin/x", b"x"); add(t, "usr/bin/y", b"y"); add(t, "bin", typ=tarfile.SYMTYPE, link="/usr/bin"); add(t, "sbin", typ=tarfile.SYMTYPE, link="usr/bin")
with tarfile.open(d + "/legit2.tar", "w") as t: add(t, "bin/.wh.x"); add(t, "sbin/.wh.y")
PY
"$MKOCI" "$WORK/fx/hostile-dotdot.tar" arm64 "$WORK/l3" "@$HL/dotdot.tar"
"$MKOCI" "$WORK/fx/hostile-sym.tar" arm64 "@$HL/sym1.tar" "@$HL/sym2.tar"
"$MKOCI" "$WORK/fx/legit.tar" arm64 "$WORK/l3" "@$HL/legit1.tar" "@$HL/legit2.tar"
vfy "$WORK/out.good.tar" "$WORK/fx/legit.tar"
ok "CDI-13 legitimate image layers (an absolute and a relative symlink, whiteouts through them) are NOT refused" "[ $RC -eq 0 ] && echo \"\$OUT\" | grep -q 'verify: VERIFIED'" "rc=$RC $(echo "$OUT" | tail -3)"
vfy "$WORK/out.good.tar" "$WORK/fx/hostile-dotdot.tar"
ok "CDI-13 a base layer with a '../' whiteout is refused before anything is extracted (rc 4); the file outside is still there" "[ $RC -eq 4 ] && echo \"\$OUT\" | grep -q 'unsafe path' && [ -f '$WORK/sentinel' ]" "rc=$RC $(echo "$OUT" | tail -2)"
vfy "$WORK/out.good.tar" "$WORK/fx/hostile-sym.tar"
ok "CDI-13 a whiteout THROUGH an absolute symlink that points at the host path of a file cannot touch it: the file outside is still there" "[ -f '$WORK/sentinel' ]" "rc=$RC $(echo "$OUT" | tail -2)"
mkdir -p "$WORK/outdir"
"$MKOCI" "$WORK/fx/wt.tar" arm64 "@$HL/wt1.tar" "@$HL/wt2.tar"
"$MKOCI" "$WORK/fx/rel.tar" arm64 "@$HL/rel1.tar" "@$HL/rel2.tar"
"$MKOCI" "$WORK/fx/bare.tar" arm64 "$WORK/l3" "@$HL/bare.tar"
"$MKOCI" "$WORK/fx/nl.tar" arm64 "$WORK/l3" "@$HL/nl.tar"
# the hazard is real: plain GNU tar, extracting the same two layers one after the other (what the old loop did), writes OUTSIDE the root
rm -rf "$WORK/tarroot"; mkdir "$WORK/tarroot"; tar -xpf "$HL/wt1.tar" -C "$WORK/tarroot"; tar -xpf "$HL/wt2.tar" -C "$WORK/tarroot" 2>/dev/null
if [ -f "$WORK/outdir/x" ]; then PASS "CDI-13 RED (the old way): GNU tar $(tar --version | head -1 | awk '{print $NF}') extracting 'var/run -> <abs dir>' then 'var/run/x' writes OUTSIDE the root (the hazard is real here)"
else echo "  note  this GNU tar ($(tar --version | head -1)) did not follow the symlink here; the hazard demonstration is skipped, the umoci cases below do not depend on it"; fi
rm -f "$WORK/outdir/x"
# the same two layers through verify (umoci): nothing outside, the file lands inside the root (checked with umoci directly)
vfy "$WORK/out.good.tar" "$WORK/fx/wt.tar"
ok "CDI-13 absolute symlink then write-through: nothing is written outside the root" "[ ! -e '$WORK/outdir/x' ]" "rc=$RC"
rm -rf "$WORK/ul"; mkdir "$WORK/ul"; tar -xf "$WORK/fx/wt.tar" -C "$WORK/ul" index.json oci-layout blobs; jq '.manifests[0].annotations["org.opencontainers.image.ref.name"]="t"' "$WORK/ul/index.json" > "$WORK/ul/i"; mv "$WORK/ul/i" "$WORK/ul/index.json"
"$UMOCI" unpack --rootless --image "$WORK/ul:t" "$WORK/ulb" >/dev/null 2>&1
ok "CDI-13 ... and umoci put it INSIDE the rootfs (resolved relative to the root)" "[ -f \"\$(find '$WORK/ulb/rootfs' -name x -type f | head -1)\" ] && [ ! -e '$WORK/outdir/x' ]" "$(find "$WORK/ulb/rootfs" | head -5)"
vfy "$WORK/out.good.tar" "$WORK/fx/rel.tar"
ok "CDI-13 relative escape chain (a -> ../../.., then a/x): nothing outside the root (no x next to the work dirs)" "[ ! -e '$WORK/x' ] && [ ! -e '$(dirname "$WORK")/x' ] && [ ! -e '$WORK/ga-vcda-x' ]" "rc=$RC"
rm -rf "$WORK/ul2" "$WORK/ulb2"; mkdir "$WORK/ul2"; tar -xf "$WORK/fx/rel.tar" -C "$WORK/ul2" index.json oci-layout blobs; jq '.manifests[0].annotations["org.opencontainers.image.ref.name"]="t"' "$WORK/ul2/index.json" > "$WORK/ul2/i"; mv "$WORK/ul2/i" "$WORK/ul2/index.json"
"$UMOCI" unpack --rootless --image "$WORK/ul2:t" "$WORK/ulb2" >/dev/null 2>&1
ok "CDI-13 ... it landed as rootfs/x" "[ -f '$WORK/ulb2/rootfs/x' ] && [ ! -e '$WORK/ulb2/x' ] && [ ! -e '$WORK/x' ]"
vfy "$WORK/out.good.tar" "$WORK/fx/bare.tar"
ok "CDI-13 a bare '.wh.' entry is refused (rc 4)" "[ $RC -eq 4 ] && echo \"\$OUT\" | grep -q 'unsafe path'" "rc=$RC $(echo "$OUT" | tail -2)"
vfy "$WORK/out.good.tar" "$WORK/fx/nl.tar"
ok "CDI-13 a file name with a newline is refused explicitly (rc 4)" "[ $RC -eq 4 ] && echo \"\$OUT\" | grep -q 'file name with a newline'" "rc=$RC $(echo "$OUT" | tail -2)"
ok "CDI-13 a wrong umoci (not the pinned binary) is refused (exit 2)" "printf 'not umoci' > '$WORK/fakeumoci'; chmod +x '$WORK/fakeumoci'; FAKE_OUT='$WORK/out.good.tar' '$VER' --umoci '$WORK/fakeumoci' --apply '$WORK/bin/fakedec' --delta '$WORK/dummy.delta' --from '$WORK/fx/core-aarch64-1' --to '$WORK/fx/core-aarch64-2' >/dev/null 2>&1; [ \$? -eq 2 ]"

# ── CDI-05: the generator publishes nothing when its own checker refuses ───
mkdir -p "$WORK/gm/scripts"; cp -r "$DIR" "$WORK/gm/scripts/container-delta"; cp -r "$ROOT/scripts/lib" "$WORK/gm/scripts/lib"
# a mutant checker that always refuses: the generator must stop and leave nothing
sed -i 's/^done_() { echo "checked \$n checks, \$bad failed";/done_() { echo "checked $n checks, 1 failed"; exit 1;/' "$WORK/gm/scripts/container-delta/check-container-delta-index.sh"
cmp -s "$CHECK" "$WORK/gm/scripts/container-delta/check-container-delta-index.sh" && FAIL "CDI-05 mutant checker did not change the checker (extraction broke)"
OUT="$(FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.tsv" "$WORK/gm/scripts/container-delta/make-container-delta-index.sh" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/o10" --apply-tool "$WORK/bin/fakeapply" --umoci "$UMOCI" --create-tool "$WORK/bin/ga-oci-delta-create" --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$IMG_CORE" 2>&1)"; RC=$?
ok "CDI-05 a generator whose own checker refuses publishes nothing (rc 1, status failed, no files)" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'fails its own checker' && [ -z \"\$(find '$WORK/o10' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -2)"

# ── CDI-06: no literal /tmp in the scripts ─────────────────────────────────
ok "CDI-06 no literal /tmp in the generator, the checker or the build wrapper" "! grep -nE '(^|[ \"=:(])/tmp' '$GEN' '$CHECK' '$DIR/build-ga-oci-delta-create.sh' | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#'"

# ── CDI-07: the create tool pin (amd64 only) and its build wrapper ─────────
CP="$DIR/ga-oci-delta-create-pins.tsv"; CB="$DIR/build-ga-oci-delta-create.sh"
cbody="$(grep -v '^#' "$CP" | grep -v '^$')"
ok "CDI-07 the create pin file holds exactly one pin: amd64, 64 lowercase hex" "[ \"\$(printf '%s\\n' \"$cbody\" | awk -F'\\t' 'NF == 2 && \$1 == \"amd64\" && \$2 ~ /^[0-9a-f]{64}\$/' | wc -l)\" = 1 ] && [ \"\$(printf '%s\\n' \"$cbody\" | wc -l)\" = 1 ]" "$cbody"
"$CB" aarch64 "$WORK/x" >/dev/null 2>&1; rc=$?
ok "CDI-07 the create wrapper refuses an architecture that is not pinned (aarch64, exit 2, nothing produced)" "[ $rc -eq 2 ] && [ ! -e '$WORK/x' ]" "rc=$rc"
head -c 100 /dev/urandom > "$WORK/notool"
"$CB" --verify amd64 "$WORK/notool" >/dev/null 2>&1; rc=$?
ok "CDI-07 --verify refuses a file that is not the pinned build (exit 1)" "[ $rc -eq 1 ]" "rc=$rc"
printf 'amd64\t%s\n' "$(SHA "$WORK/notool")" > "$WORK/pins.notool"
GA_OCI_DELTA_PINS="$WORK/pins.notool" "$CB" --verify amd64 "$WORK/notool" >/dev/null 2>&1; rc=$?
ok "CDI-07 --verify accepts a file whose hash is in the pin file (the same check goes green)" "[ $rc -eq 0 ]" "rc=$rc"

# ── optional: the REAL create tool, and a real fixture set ─────────────────
if [ -n "${GA_CDX_REAL_CREATE:-}" ]; then
  printf 'amd64\t%s\n' "$(SHA "$GA_CDX_REAL_CREATE")" > "$WORK/pins.real"
  PINS="$WORK/pins.real" TOOLBIN="$GA_CDX_REAL_CREATE" gen "$WORK/o11" --image "$IMG_CORE"
  ok "CDI-04 REAL create tool: built, checker passes, delta is smaller than the changed layer" \
    "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && [ \"\$(jq -r '.deltas[0].ratio < 1' '$WORK/o11/$CD/index.json')\" = true ]" "rc=$RC $(echo "$OUT" | tail -3)"
elif [ -n "${GA_CDX_REQUIRE_REAL:-}" ]; then FAIL "CDI-04 REAL create tool required (GA_CDX_REQUIRE_REAL) but GA_CDX_REAL_CREATE is not set"
else echo "  note  GA_CDX_REAL_CREATE not set: the generator ran with the fake create tool only"; fi
# the apply proof with the REAL create and apply tools (needs root: the decoder refuses otherwise)
if [ -n "${GA_CDX_REAL_CREATE:-}" ] && [ -n "${GA_CDX_REAL_APPLY:-}" ]; then
  VER="$DIR/verify-container-delta-apply.sh"; SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo env TMPDIR=$TMPDIR PATH=$PATH"
  # the committed pair fixtures/apply-{from,to}.oci.tar: layers compressed with Go compress/gzip (default level) like the
  # registry's, so the decoder's recompression is comparable; made by mkoci.sh with GA_MKOCI_GZIP=<a Go gzip filter>
  FXD="$(dirname "$0")/fixtures"; cp "$FXD/apply-from.oci.tar" "$WORK/vfrom.tar"; cp "$FXD/apply-to-go126.oci.tar" "$WORK/vto.tar"
  "$GA_CDX_REAL_CREATE" "$WORK/vfrom.tar" "$WORK/vto.tar" "$WORK/v.ocidelta" "$WORK" >/dev/null 2>&1
  VOUT="$($SUDO "$VER" --umoci "$UMOCI" --apply "$GA_CDX_REAL_APPLY" --delta "$WORK/v.ocidelta" --from "$WORK/vfrom.tar" --to "$WORK/vto.tar" 2>&1)"; rc=$?
  ok "CDI-08 apply proof: the real tools rebuild the target layer with the registry's compressed digest and diff_id" "[ $rc -eq 0 ] && echo \"\$VOUT\" | grep -q '^verify: VERIFIED' && echo \"\$VOUT\" | grep -q 'layers: 1 of 1 equal'" "rc=$rc $(echo "$VOUT" | tail -3)"
  VOUT="$($SUDO "$VER" --umoci "$UMOCI" --apply "$GA_CDX_REAL_APPLY" --delta "$WORK/v.ocidelta" --from "$WORK/vfrom.tar" --to "$WORK/vto.tar" --source "$WORK/vto.tar" 2>&1)"; rc=$?
  ok "CDI-08 a WRONG source root (the target's) is refused (rc 3 = decoder, rc 4 = digest verify; never 0)" "[ $rc -eq 3 ] || [ $rc -eq 4 ]" "rc=$rc $(echo "$VOUT" | tail -3)"
  echo "        wrong-source verdict: $(echo "$VOUT" | tail -1)"
  # the generator with the REAL create and apply tools: the go1.26-packed target is published, the go1.27-packed one is NOT
  cp "$FXD/apply-from.oci.tar" "$WORK/fx/g126-1"; cp "$FXD/apply-to-go126.oci.tar" "$WORK/fx/g126-2"
  cp "$FXD/apply-from.oci.tar" "$WORK/fx/g127-1"; cp "$FXD/apply-to-go127.oci.tar" "$WORK/fx/g127-2"
  printf 'aarch64\t%s\n' "$(SHA "$GA_CDX_REAL_APPLY")" > "$WORK/pins.apply.real"; printf 'amd64\t%s\n' "$(SHA "$GA_CDX_REAL_CREATE")" > "$WORK/pins.create.real"
  realgen() {  # <script> <outdir> <image-spec> -> $OUT $RC   (root: the apply proof runs the decoder, which refuses non-root)
    OUT="$($SUDO env -u GA_CDX_VERIFY GA_CDX_TEST=1 ${REALENV[@]+"${REALENV[@]}"} TMPDIR="$TMPDIR" FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.create.real" GA_CDX_APPLY_PINS="$WORK/pins.apply.real" \
      "$1" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$2" --umoci "$UMOCI" --create-tool "$GA_CDX_REAL_CREATE" --apply-tool "$GA_CDX_REAL_APPLY" \
      --key "$WORK/good.key" --cert "$WORK/good.crt" --image "$3" "${@:4}" 2>&1)"; RC=$?
  }
  REALENV=()
  realgen "$GEN" "$WORK/q1" 'g126|ghcr.io/example/g126|1|2'
  ok "CDI-08 generator, real tools, target packed with go1.26 gzip: delta published (built)" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && [ -f '$WORK/q1/$CD/g126-1-2.ocidelta' ] && [ -f '$WORK/q1/$CD/g126-2.config.json' ] && echo \"\$OUT\" | grep -q 'throwaway dockerd up'" "rc=$RC $(echo "$OUT" | tail -9)"
  realgen "$GEN" "$WORK/q2" 'g127|ghcr.io/example/g127|1|2'
  ok "CDI-08 generator, real tools, target packed with go1.27 gzip: NO delta (VERIFY FAILED, status failed, nothing published)" "[ $RC -eq 1 ] && echo \"\$OUT\" | grep -q 'VERIFY FAILED for g127' && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && [ -z \"\$(find '$WORK/q2' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -9)"
  realgen "$WORK/gv/scripts/container-delta/make-container-delta-index.sh" "$WORK/q3" 'g127|ghcr.io/example/g127|1|2'
  ok "CDI-08 MUTANT (verify step removed) publishes the go1.27 delta (red as intended)" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && [ -f '$WORK/q3/$CD/g127-1-2.ocidelta' ]" "rc=$RC $(echo "$OUT" | tail -3)"
  VOUT="$($SUDO env TMPDIR="$TMPDIR" "$VER" --umoci "$UMOCI" --apply "$GA_CDX_REAL_APPLY" --delta "$WORK/q3/$CD/g127-1-2.ocidelta" --from "$WORK/fx/g127-1" --to "$WORK/fx/g127-2" 2>&1)"; rc=$?
  ok "CDI-08 the delta the mutant published really is broken: the apply proof refuses it (rc 4, digest mismatch)" "[ $rc -eq 4 ] && echo \"\$VOUT\" | grep -q 'DIFFERS'" "rc=$rc $(echo "$VOUT" | tail -2)"

  # (a) GREEN: the throwaway dockerd's loaded image ID equals the registry config digest, and the log names both values
  realgen "$GEN" "$WORK/q5" 'g126|ghcr.io/example/g126|1|2'
  ok "CDI-08 load proof GREEN: the log names the loaded image ID and the registry config digest, equal" "echo \"\$OUT\" | grep -qE 'load proof classic store \(Docker [^)]*\): loaded image ID (sha256:[0-9a-f]{64}) == registry config digest \\1' && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && echo \"\$OUT\" | grep -q 'config file .*daemon.json'" "rc=$RC $(echo "$OUT" | grep -E 'load proof|dockerd up' | head -3)"
  # (b) RED: one byte of the registry config changed ("linux" -> "linuw"), the registry's manifest names the changed blob, so
  # sha256(file) = registry_config_digest and the diff_ids all agree; only the dockerd load can refuse it
  REALENV=(FAKE_MUTATE_CFG=1); realgen "$GEN" "$WORK/q6" 'g126|ghcr.io/example/g126|1|2'; REALENV=()
  ok "CDI-08 load proof RED: a one-byte-changed registry config (every hash and diff_id consistent) gets NO delta; refused by the dockerd load, not by an earlier check" "[ $RC -eq 1 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && echo \"\$OUT\" | grep -q 'VERIFY FAILED for g126' && echo \"\$OUT\" | grep -q 'refused the image built from the registry config' && ! echo \"\$OUT\" | grep -qE 'registry config: (the file hashes|rootfs.diff_ids differ)' && [ -z \"\$(find '$WORK/q6' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -5)"
  echo "        red verdict: $(echo "$OUT" | grep -E 'refused the image|VERIFY FAILED' | cut -c1-240 | tr '\n' '|')"
  # (c) the containerd image store (Docker's containerd snapshotter, as on the DSGW): for board dsgw210 the BOARD TABLE requires it
  # (a second throwaway daemon, no option): the default run above already passed on both stores
  ok "CDI-08 containerd store (dsgw210 default): RootFS.Layers == to.diff_ids and the stored config blob == to.registry_config_digest (the image ID is the manifest digest there); daemon versions in status.json" "jq -e '.docker.containerd and .docker.classic' '$WORK/q5/$CD/status.json' >/dev/null"
  realgen "$GEN" "$WORK/q7" 'g126|ghcr.io/example/g126|1|2'
  ok "CDI-08 dsgw210 runs the load proof on BOTH stores by default (log lines for classic and containerd)" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && echo \"\$OUT\" | grep -qE 'load proof classic store \(Docker [^)]*\): loaded image ID' && echo \"\$OUT\" | grep -qE 'load proof containerd store \(Docker [0-9][^)]*\): RootFS.Layers == to.diff_ids \([0-9]+ layers\) and config blob sha256:[0-9a-f]{64} == registry config digest' && jq -e '.docker.containerd and .docker.classic' '$WORK/q7/$CD/status.json' >/dev/null" "rc=$RC $(echo "$OUT" | tail -6)"
  echo "        stores: $(echo "$OUT" | grep -E 'load proof|dockerd up' | cut -c1-200 | tr '\n' '|')"
  # dsgw210 where the containerd-store daemon cannot be started: the run fails and publishes nothing (a dockerd shim that refuses the snapshotter)
  mkdir -p "$WORK/shim"; DR="$(command -v dockerd)"
  cat > "$WORK/shim/dockerd" <<SH
#!/bin/bash
args=("\$@"); c=""
for ((i = 0; i < \${#args[@]}; i++)); do [ "\${args[i]}" = --config-file ] && c="\${args[i+1]}"; done
if [ -n "\$c" ] && grep -q containerd-snapshotter "\$c"; then echo "shim: the containerd snapshotter is not available" >&2; exit 1; fi
exec "$DR" "\${args[@]}"
SH
  chmod +x "$WORK/shim/dockerd"
  OUT="$($SUDO env -u GA_CDX_VERIFY GA_CDX_TEST=1 TMPDIR="$TMPDIR" FX="$WORK/fx" PATH="$WORK/shim:$PATH" GA_SKOPEO="$WORK/bin/skopeo" GA_CDX_CREATE_PINS="$WORK/pins.create.real" GA_CDX_APPLY_PINS="$WORK/pins.apply.real" \
    "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/q9" --umoci "$UMOCI" --create-tool "$GA_CDX_REAL_CREATE" --apply-tool "$GA_CDX_REAL_APPLY" \
    --key "$WORK/good.key" --cert "$WORK/good.crt" --image 'g126|ghcr.io/example/g126|1|2' 2>&1)"; RC=$?
  ok "CDI-08 dsgw210 without a working containerd-store daemon is REFUSED: rc 1, status failed, nothing published" "[ $RC -eq 1 ] && [ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && echo \"\$OUT\" | grep -q 'throwaway dockerd (containerd) exited' && [ -z \"\$(find '$WORK/q9' -type f 2>/dev/null)\" ]" "rc=$RC $(echo "$OUT" | tail -4)"
  # cleanup under set -e: dockerd killed before the cleanup -> no leftover mounts, processes or directories
  REALENV=(GA_CDX_TEST_KILL_DOCKERD=1); realgen "$GEN" "$WORK/q8" 'g126|ghcr.io/example/g126|1|2'; REALENV=()
  ok "CDI-08 dockerd killed before the EXIT trap: the run fails cleanly and leaves no directory, no mount, no process of its own" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: failed' ] && [ -z \"\$(ls -d '$TMPDIR'/ga-cdx.* 2>/dev/null)\" ] && [ \"\$(awk -v p='$TMPDIR/ga-cdx.' 'index(\$2, p) == 1 { c++ } END { print c + 0 }' /proc/mounts)\" = 0 ] && ! pgrep -f '$TMPDIR/ga-cdx.' >/dev/null" "rc=$RC left=$(ls -d "$TMPDIR"/ga-cdx.* 2>&1 | head -2) $(echo "$OUT" | tail -3)"
  # the qemu --apply-runner path with the REAL pinned aarch64 decoder (no pin override): GA_CDX_REAL_APPLY_AARCH64 + qemu-aarch64-static
  if [ -n "${GA_CDX_REAL_APPLY_AARCH64:-}" ] && command -v qemu-aarch64-static >/dev/null 2>&1; then
    OUT="$($SUDO env -u GA_CDX_VERIFY -u GA_CDX_APPLY_PINS -u GA_CDX_CREATE_PINS GA_CDX_TEST=1 TMPDIR="$TMPDIR" FX="$WORK/fx" PATH="$PATH" GA_SKOPEO="$WORK/bin/skopeo" \
      "$GEN" --board dsgw210 --arch aarch64 --os-version 18.0 --ga-release "$REL" --base-release "$PREV" --out "$WORK/q4" --umoci "$UMOCI" --create-tool "$GA_CDX_REAL_CREATE" \
      --apply-tool "$GA_CDX_REAL_APPLY_AARCH64" --apply-runner qemu-aarch64-static --key "$WORK/good.key" --cert "$WORK/good.crt" --image 'g126|ghcr.io/example/g126|1|2' 2>&1)"; RC=$?
    ok "CDI-08 qemu --apply-runner: the REAL pinned aarch64 decoder (real pin files, no override of them) run under qemu-aarch64-static publishes the go1.26 delta; runner sha256 recorded" "[ \"\$(echo \"\$OUT\" | tail -1)\" = 'status: built' ] && [ -n \"\$(jq -r '.runner.sha256 // empty' '$WORK/q4/$CD/status.json')\" ]" "rc=$RC $(echo "$OUT" | tail -9)"
  elif [ -n "${GA_CDX_REQUIRE_REAL:-}" ]; then FAIL "CDI-08 qemu runner case required but GA_CDX_REAL_APPLY_AARCH64 or qemu-aarch64-static is missing"
  else echo "  note  qemu runner case not run (GA_CDX_REAL_APPLY_AARCH64 / qemu-aarch64-static)"; fi
  $SUDO chown -R "$(id -u)" "$WORK" 2>/dev/null || true
elif [ -n "${GA_CDX_REQUIRE_REAL:-}" ]; then FAIL "CDI-08 apply proof required but GA_CDX_REAL_APPLY is not set"; fi
if [ -n "${GA_CDX_REAL_FIXTURE:-}" ]; then
  f="$GA_CDX_REAL_FIXTURE"; read -r rb ra rr < "$f/params"
  OUT="$("$CHECK" --dir "$f" --keyring "$f/cert.pem" --board "$rb" --arch "$ra" --release "$rr" 2>&1)"; RC=$?
  ok "CDI-01 REAL fixture $(basename "$f") passes" "[ $RC -eq 0 ]" "$(echo "$OUT" | grep '^FAIL' | head -3)"
fi

echo "container_delta_index: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
