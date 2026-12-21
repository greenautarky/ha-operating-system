#!/usr/bin/env bash
# Self-test for the rc bake source (Odoo #1610): runs the LIVE bake-source-file.sh and the LIVE
# patched hassio.mk (scripts/apply-haos-patches.sh --cat), never a copy of either.
#   must-rc / must-stable: the rule table
#   make-level: an rc label bakes rc.json while /etc/ga-version-url and the updater channel still
#               name the STABLE line; a 1.6 final bakes rc.json too (decision 2026-11-26)
# Zero cases is a failure.
set -u
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
RULE="$REPO/buildroot-external/package/hassio/bake-source-file.sh"
fails=0 n=0
ok()   { n=$((n+1)); }
bad()  { n=$((n+1)); fails=$((fails+1)); echo "FAIL $*"; }
[ -x "$RULE" ] || { echo "FAIL: $RULE missing or not executable (fail closed)"; exit 1; }

expect() { # release channel want
  local got; got=$("$RULE" "$1" "$2" 2>&1); [ "$got" = "$3" ] && ok || bad "rule($1,$2) = '$got', want '$3'"
}
expect BOSv1.6.0-rc3  stable rc
expect BOSv1.6.12-rc10 stable rc
expect BOSv1.6.0      stable rc          # a 1.6 final bakes the same file as its gated rc
expect BOSv1.6.12     stable rc
expect BOSv1.6.0      dev    dev         # a dev-channel board never reads rc.json, final or not
expect BOSv1.5.3      stable stable      # the 1.5 line has no rc.json
expect BOSv1.6.0x     stable stable
expect BOSv1.7.0      stable stable      # another line: not this rule
expect BOSv1.6.0-dev2 stable stable
expect BOSv1.6.0-dev2 dev    dev
expect BOSv1.6.0-rc3  dev    dev         # a dev-channel board never reads rc.json
expect BOSv1.6.0-rc3  beta   beta
expect BOSv1.5.3-rc1  stable stable      # the 1.5 line has no rc.json
expect BOSv1.6.0-rc3x stable stable
expect ""             stable stable      # developer make without GA_RELEASE
"$RULE" BOSv1.6.0-rc3 latest >/dev/null 2>&1 && bad "unknown channel accepted" || ok
"$RULE" onlyone >/dev/null 2>&1 && bad "wrong arg count accepted" || ok

# reachability (a rule nobody calls is dead): every consumer must call the one script
for f in tests/ga_tests/os_integrity/gen_expected.sh scripts/scan-cves.sh; do
  grep -q 'bake-source-file.sh' "$REPO/$f" && ok || bad "$f does not call bake-source-file.sh"
done
grep -q 'bake-source-file.sh' <("$REPO/scripts/apply-haos-patches.sh" --cat buildroot-external/package/hassio/hassio.mk) && ok || bad "patched hassio.mk does not call bake-source-file.sh"

# --- make level: the live patched hassio.mk -------------------------------------------------
mk=$(mktemp -d); trap 'rm -rf "$mk"' EXIT
"$REPO/scripts/apply-haos-patches.sh" --cat buildroot-external/package/hassio/hassio.mk > "$mk/hassio.mk" 2>"$mk/err" \
  || { echo "FAIL: cannot read the patched hassio.mk: $(head -3 "$mk/err")"; exit 1; }
# RC_TEST_MK_SED: red-proof hook only (mutates the extracted copy, never the tree)
[ -z "${RC_TEST_MK_SED:-}" ] || sed -i "$RC_TEST_MK_SED" "$mk/hassio.mk"
cat > "$mk/Makefile" <<MK
BR2_EXTERNAL_GA_HAOS_PATH := $REPO/buildroot-external
BR2_EXTERNAL_HAOS_PATH := $REPO/buildroot-external
BR2_PACKAGE_HASSIO_CHANNEL_STABLE := y
BR2_PACKAGE_HASSIO_MACHINE := "tinker"
TARGET_DIR := $mk/target
qstrip = \$(strip \$(subst ",,\$(1)))
define generic-package
endef
include $mk/hassio.mk
show:
	@echo "BAKE_URL=\$(HASSIO_VERSION_URL)\$(HASSIO_BAKE_FILE).json"
	@echo "DEVICE_URL=\$(HASSIO_VERSION_URL)\$(HASSIO_VERSION_CHANNEL).json"
	@mkdir -p $mk/target; \$(HASSIO_INSTALL_TARGET_CMDS); echo "ETC_GA_VERSION_URL=\$\$(cat $mk/target/etc/ga-version-url)"
MK
run() { GA_RELEASE="$1" make -s -f "$mk/Makefile" show 2>&1; }
STABLE_URL='https://raw.githubusercontent.com/greenautarky/haos-version/main/line/1.6/'
for rel in BOSv1.6.0-rc3 BOSv1.6.0; do
  out=$(run "$rel"); want=rc
  echo "$out" | grep -qE "^BAKE_URL=.*line/1\.6/.*$want\"?\.json" && ok || bad "$rel: bake url not $want: $out"
  echo "$out" | grep -qE "^DEVICE_URL=.*line/1.6/.*stable" && ok || bad "$rel: device url is not the stable line: $out"
  echo "$out" | grep -qxF "ETC_GA_VERSION_URL=$STABLE_URL" && ok || bad "$rel: /etc/ga-version-url is not the stable line URL: $out"
  echo "$out" | grep -q 'BAKE_URL=.*stable' && bad "$rel: the bake still reads stable"
done
# --- board channel directory (Odoo #2176 B1b): the DSGW's own line/1.6/dsgw210/ files -------
DIR_RULE="$REPO/buildroot-external/package/hassio/board-channel-dir.sh"
[ -x "$DIR_RULE" ] && ok || bad "$DIR_RULE missing or not executable"
dexpect() { # board channel want   (want "ERR" = must refuse)
  local got rc; got=$(sh "$DIR_RULE" "$1" "$2" 2>/dev/null); rc=$?
  if [ "$3" = ERR ]; then [ "$rc" -ne 0 ] && ok || bad "dir($1,$2) accepted ('$got'), must refuse"
  else [ "$rc" -eq 0 ] && [ "$got" = "$3" ] && ok || bad "dir($1,$2) = '$got' rc=$rc, want '$3'"; fi
}
dexpect ihost   stable none
dexpect ihost   beta   none
dexpect ihost   dev    none
dexpect dsgw210 stable dsgw210/
dexpect dsgw210 dev    none
dexpect dsgw210 beta   ERR
dexpect tinker  stable ERR
dexpect ihost   latest ERR
grep -q 'board-channel-dir.sh' <("$REPO/scripts/apply-haos-patches.sh" --cat buildroot-external/package/hassio/hassio.mk) && ok || bad "patched hassio.mk does not call board-channel-dir.sh"
for f in tests/ga_tests/run_build_tests.sh scripts/scan-cves.sh scripts/check-images.sh scripts/probe-ga-version-url.sh; do
  grep -q 'board-channel-dir.sh' "$REPO/$f" && ok || bad "$f does not call board-channel-dir.sh"
done
# make level, per board x channel: what the bake reads, what the device polls, what is baked
# into /etc/ga-version-url (the REAL install recipe). iHost rows must equal the rows above.
board_mk() { # board channel -> Makefile path
  local f="$mk/Makefile.$1.$2" ext=""
  [ "$1" = dsgw210 ] && ext="BR2_EXTERNAL_DSGW210_PATH := $REPO/buildroot-dsgw210"
  local ch; ch=$(echo "$2" | tr '[:lower:]' '[:upper:]')
  cat > "$f" <<MK2
BR2_EXTERNAL_GA_HAOS_PATH := $REPO/buildroot-external
BR2_EXTERNAL_HAOS_PATH := $REPO/buildroot-external
$ext
BR2_PACKAGE_HASSIO_CHANNEL_$ch := y
BR2_PACKAGE_HASSIO_MACHINE := "x"
TARGET_DIR := $mk/target.$1.$2
qstrip = \$(strip \$(subst ",,\$(1)))
define generic-package
endef
include $mk/hassio.mk
cfg:
	\$(file >$mk/cfg.$1.$2,\$(HASSIO_CONFIGURE_CMDS))
show:
	@echo "BAKE_URL=\$(HASSIO_DEVICE_URL)\$(HASSIO_BAKE_FILE).json"
	@echo "DEVICE_URL=\$(HASSIO_DEVICE_URL)\$(HASSIO_VERSION_CHANNEL).json"
	@mkdir -p $mk/target.$1.$2; \$(HASSIO_INSTALL_TARGET_CMDS); echo "ETC_GA_VERSION_URL=\$\$(cat $mk/target.$1.$2/etc/ga-version-url)"
MK2
  echo "$f"
}
L='https://raw.githubusercontent.com/greenautarky/haos-version/main/line/1.6/'
bexpect() { # board channel release bake device etc
  local f out; f=$(board_mk "$1" "$2"); out=$(GA_RELEASE="$3" make -s -f "$f" show 2>&1)
  echo "$out" | sed 's/"//g' | grep -qxF "BAKE_URL=$L$4.json" && ok || bad "$1/$2/$3: bake url, want $L$4.json, got: $(echo "$out" | grep BAKE_URL)"
  echo "$out" | sed 's/"//g' | grep -qxF "DEVICE_URL=$L$5.json" && ok || bad "$1/$2/$3: device url, want $L$5.json, got: $(echo "$out" | grep DEVICE_URL)"
  echo "$out" | grep -qxF "ETC_GA_VERSION_URL=$L$6" && ok || bad "$1/$2/$3: /etc/ga-version-url, want $L$6, got: $(echo "$out" | grep -m1 -E 'ETC_GA|rror|FATAL')"
  # the REAL configure recipe (HASSIO_CONFIGURE_CMDS, expanded by make, not run): the URL its curl fetches
  # version.json from, quotes removed the way the shell joins them. A recipe that falls back to the bare
  # HASSIO_VERSION_URL would bake the iHost files for a DSGW.
  rm -f "$mk/cfg.$1.$2"; GA_RELEASE="$3" make -s -f "$f" cfg >/dev/null 2>&1
  local cu; cu=$(grep -oE 'curl -fsS [^ ]+\.json' "$mk/cfg.$1.$2" 2>/dev/null | tail -n 1 | sed 's/"//g; s/^curl -fsS //')
  [ "$cu" = "$L$4.json" ] && ok || bad "$1/$2/$3: the configure recipe curls '$cu', want $L$4.json"
  grep -q 'case "none\|case "dsgw210/' "$mk/cfg.$1.$2" 2>/dev/null && ok || bad "$1/$2/$3: the configure recipe has no board-channel check"
}
bexpect ihost   stable BOSv1.6.3-rc1  rc             stable          ""
bexpect ihost   stable BOSv1.6.3      rc             stable          ""
bexpect dsgw210 stable BOSv1.6.3-rc1  dsgw210/rc     dsgw210/stable  dsgw210/
bexpect dsgw210 stable BOSv1.6.3      dsgw210/rc     dsgw210/stable  dsgw210/
bexpect dsgw210 dev    BOSv1.6.3-dev2 dev            dev             ""
# a DSGW channel without files must stop the bake, never fall back to the iHost files
f=$(board_mk dsgw210 beta); out=$(GA_RELEASE=BOSv1.6.3-rc1 make -s -f "$f" show 2>&1); rc=$?
# the install recipe must STOP (no file written at all), not write some other URL
[ "$rc" -ne 0 ] && ! echo "$out" | grep -q '^ETC_GA_VERSION_URL=' && [ ! -e "$mk/target.dsgw210.beta/etc/ga-version-url" ] && echo "$out" | grep -q 'board-channel-dir.sh refused' \
  && ok || bad "dsgw210/beta: the install recipe did not stop: rc=$rc $out"
# ... and the configure recipe carries the refusal (it would stop before any curl)
rm -f "$mk/cfg.dsgw210.beta"; GA_RELEASE=BOSv1.6.3-rc1 make -s -f "$f" cfg >/dev/null 2>&1
grep -q 'case "REFUSED"' "$mk/cfg.dsgw210.beta" 2>/dev/null && grep -q 'board-channel-dir.sh refused' "$mk/cfg.dsgw210.beta" \
  && ok || bad "dsgw210/beta: the configure recipe does not carry the refusal"

[ "$n" -ge 15 ] || { echo "FAIL: only $n cases ran"; exit 1; }
echo "rc-bake-source self-test: $n case(s), $fails failure(s)"
[ "$fails" -eq 0 ]
