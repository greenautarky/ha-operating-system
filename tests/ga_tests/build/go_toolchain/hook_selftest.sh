#!/usr/bin/env bash
# Fixtures for the go-modbump POST_PATCH hook itself (scripts/go-modbump.sh).
#
# WHY: BOSv1.5.1-rc3 failed in containerd's hook: the floor set pulls transitive
# requirements (x/crypto 0.57.0 -> x/sys 0.48.0, x/text 0.42.0 -> x/sync 0.23.0) that
# go-modfloor.sum did not pin, and buildroot's Go has no go.env, so GOSUMDB is empty
# and `go` stops with "verifying go.mod: missing GOSUMDB". Nothing exercised the hook
# before a bake did. This drives the LIVE hook with the REAL `go` against a tiny
# file:// module universe (fixtures/modbump; no network):
#   example.test/a v1.1.0 (used)  -> floor v1.2.0, which REQUIRES example.test/b v1.5.0
#   MH-1 complete pins, GOSUMDB poisoned like buildroot's  -> green, b vendored
#   MH-2 pins lack the transitive module b                 -> FAIL naming example.test/b@v1.5.0
#   MH-3 b's zip differs from the pinned hash              -> FAIL (checksum mismatch)
#   MH-4 floor already met                                 -> kept, nothing to pin
#   mutants of the LIVE hook (GOSUMDB left to the environment, audit not failing)
#   must each be caught by MH-1 / MH-2.
# The real packages are covered by running the hook on each source tree (see PR).
# Needs `go` on PATH: without it this FAILS, it never skips.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../../.." && pwd)"
HOOK="$REPO_ROOT/scripts/go-modbump.sh"
FX="$HERE/fixtures/modbump"
pass=0 fail=0
_pass() { echo "  PASS  $1"; pass=$((pass+1)); }
_fail() { echo "  FAIL  $1"; fail=$((fail+1)); }
echo "=== go-modbump hook: transitive pins ==="
GO="$(command -v go || true)"
[ -n "$GO" ] && [ -x "$HOOK" ] || { echo "  FAIL  MH-00: go ($GO) or hook ($HOOK) not found"; exit 1; }
[ -f "$FX/floors.mk" ] || { echo "  FAIL  MH-00: fixtures missing at $FX"; exit 1; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
chmod -R u+w "$W" 2>/dev/null

# _run HOOK SUMS [PROXYDIR] -> sets RC, OUT, TREE
_run() {
  local hook="$1" sums="$2" proxy="${3:-$FX/proxy}" t
  t="$(mktemp -d -p "$W")"; cp -a "$FX/pkg" "$t/pkg"; TREE="$t/pkg"
  OUT="$(env -i PATH="$PATH" HOME="$t" GOPATH="$t/gopath" GOMODCACHE="$t/mod" GOCACHE="$t/cache" \
      GOPROXY="file://$proxy" GOFLAGS=-mod=vendor GO111MODULE=on GOSUMDB=' ' GOTOOLCHAIN=local \
      "$hook" "$GO" "$TREE" "$FX/floors.mk" "$sums" 2>&1)"; RC=$?
  chmod -R u+w "$t" 2>/dev/null
}
mk_proxy_tampered() {
  local p="$W/proxy-tampered"; rm -rf "$p"; cp -a "$FX/proxy" "$p"
  cp "$p/example.test/b/@v/v1.5.0.tampered.zip" "$p/example.test/b/@v/v1.5.0.zip"; echo "$p"
}
# the two judgments the mutants are held to
_ok1() { [ "$RC" -eq 0 ] && [ -f "$TREE/vendor/example.test/b/b.go" ] && grep -q 'example.test/a v1.2.0' "$TREE/go.mod"; }
_ok2() { [ "$RC" -ne 0 ] && grep -q 'FATAL: unpinned go.sum entry for example.test/b@v1.5.0' <<<"$OUT"; }

_run "$HOOK" "$FX/sums-complete.sum"
_ok1 && _pass "MH-1: complete pins + empty GOSUMDB -> hook green, a lifted to v1.2.0, b vendored" || _fail "MH-1: rc=$RC :: $OUT"
_run "$HOOK" "$FX/sums-missing-transitive.sum"
_ok2 && _pass "MH-2: transitive module missing from the pins -> hook fails and names example.test/b@v1.5.0" || _fail "MH-2: rc=$RC, message not as expected :: $OUT"
_run "$HOOK" "$FX/sums-complete.sum" "$(mk_proxy_tampered)"
if [ "$RC" -ne 0 ] && grep -qiE 'checksum mismatch|SECURITY ERROR' <<<"$OUT"; then
  _pass "MH-3: a download that differs from the pinned hash is refused (checksum mismatch)"
else _fail "MH-3: tampered module accepted or wrong error: rc=$RC :: $OUT"; fi
# MH-4: floor already met -> kept, no change needed
t="$(mktemp -d -p "$W")"; cp -a "$FX/pkg" "$t/pkg"; sed -i 's#example.test/a v1.1.0#example.test/a v1.2.0#' "$t/pkg/go.mod"
printf 'example.test/a v1.2.0 %s\nexample.test/a v1.2.0/go.mod %s\n' \
  "$(sed -n 's#^example.test/a v1.2.0 ##p' "$FX/sums-complete.sum")" "$(sed -n 's#^example.test/a v1.2.0/go.mod ##p' "$FX/sums-complete.sum")" > "$t/pkg/go.sum"
grep -E '^example.test/b ' "$FX/sums-complete.sum" >> "$t/pkg/go.sum"
OUT="$(env -i PATH="$PATH" HOME="$t" GOPATH="$t/gopath" GOMODCACHE="$t/mod" GOCACHE="$t/cache" GOPROXY="file://$FX/proxy" GOFLAGS=-mod=vendor GOSUMDB=' ' GOTOOLCHAIN=local \
   "$HOOK" "$GO" "$t/pkg" "$FX/floors.mk" "$FX/sums-missing-transitive.sum" 2>&1)"; RC=$?; chmod -R u+w "$t" 2>/dev/null
[ "$RC" -eq 0 ] && grep -q 'example.test/a v1.2.0 >= floor v1.2.0 - kept' <<<"$OUT" && _pass "MH-4: a package already at the floor is kept and needs no extra pins" || _fail "MH-4: rc=$RC :: $OUT"

# MH-5 (Thomas 2026-12-16): the same module in two floor files (NetBird: global otel 1.41 +
# go-modfloor-netbird.mk otel 1.44). Both reaching `go get` makes it fail; one entry per
# module, the highest floor wins. Floors f1 a@v1.1.5 (does not even exist) + f2 a@v1.2.0.
_run5() {  # HOOK -> RC OUT TREE
  local t; t="$(mktemp -d -p "$W")"; cp -a "$FX/pkg" "$t/pkg"; TREE="$t/pkg"
  printf 'GA_GO_MODFLOOR += example.test/a@v1.1.5\n' > "$t/f1.mk"; printf 'GA_GO_MODFLOOR += example.test/a@v1.2.0\n' > "$t/f2.mk"
  OUT="$(env -i PATH="$PATH" HOME="$t" GOPATH="$t/gopath" GOMODCACHE="$t/mod" GOCACHE="$t/cache" \
      GOPROXY="file://$FX/proxy" GOFLAGS=-mod=vendor GO111MODULE=on GOSUMDB=' ' GOTOOLCHAIN=local \
      "$1" "$GO" "$TREE" "$t/f1.mk:$t/f2.mk" "$FX/sums-complete.sum" 2>&1)"; RC=$?
  chmod -R u+w "$t" 2>/dev/null
}
_ok5() { [ "$RC" -eq 0 ] && grep -q 'example.test/a v1.2.0' "$TREE/go.mod" && grep -q 'floor v1.1.5 raised to v1.2.0' <<<"$OUT"; }
_run5 "$HOOK"
_ok5 && _pass "MH-5: a module floored in two files -> one entry, the highest (v1.2.0) is lifted" || _fail "MH-5: rc=$RC :: $OUT"
m5="$W/mut-nodedupe.sh"; sed '/^FL=(); for mod in "\${ORDER\[@\]}"; do FL+=/d' "$HOOK" > "$m5"; chmod +x "$m5"
if cmp -s "$m5" "$HOOK"; then _fail "MH-5X: dedupe mutant did not apply - update it"; else
  _run5 "$m5"; if _ok5; then _fail "MH-5X: hook without the dedupe still passes MH-5 - not guarded"; else _pass "MH-5X: hook without the dedupe fails MH-5 (rc=$RC)"; fi; fi

# MH-6: the proxy cannot be reached while the hook asks for a module's version. That is not
# "the package does not use it": the floor would be skipped and the hook green (seen with
# NetBird's go-jose on 2026-12-24: one failed lookup, "not in the module graph - skipped").
# MH-7: a module the package really does not use is still skipped.
export GA_GO_MODBUMP_RETRY_S=0
_run6() {  # HOOK PROXYDIR FLOORS -> RC OUT
  local t; t="$(mktemp -d -p "$W")"; cp -a "$FX/pkg" "$t/pkg"
  OUT="$(env -i PATH="$PATH" HOME="$t" GOPATH="$t/gopath" GOMODCACHE="$t/mod" GOCACHE="$t/cache" GA_GO_MODBUMP_RETRY_S=0 \
      GOPROXY="file://$2" GOFLAGS=-mod=vendor GO111MODULE=on GOSUMDB=' ' GOTOOLCHAIN=local \
      "$1" "$GO" "$t/pkg" "$3" "$FX/sums-complete.sum" 2>&1)"; RC=$?
  chmod -R u+w "$t" 2>/dev/null
}
_ok6() { [ "$RC" -ne 0 ] && grep -q 'FATAL: cannot read the version of example.test/a' <<<"$OUT"; }
_run6 "$HOOK" "$W/no-such-proxy" "$FX/floors.mk"
_ok6 && _pass "MH-6: module proxy unreachable -> hook fails and names example.test/a, never 'skipped'" || _fail "MH-6: rc=$RC :: $OUT"
cat "$FX/floors.mk" > "$W/floors-unused.mk"; printf 'GA_GO_MODFLOOR += example.test/unused@v1.0.0\n' >> "$W/floors-unused.mk"
_run6 "$HOOK" "$FX/proxy" "$W/floors-unused.mk"
[ "$RC" -eq 0 ] && grep -q 'example.test/unused not in the module graph' <<<"$OUT" && _pass "MH-7: a module the package does not use is skipped, hook green" || _fail "MH-7: rc=$RC :: $OUT"
m6="$W/mut-listerr.sh"; sed 's/^  return 1$/  return 0/' "$HOOK" > "$m6"; chmod +x "$m6"
if cmp -s "$m6" "$HOOK"; then _fail "MH-6X: mutant did not apply - update it"; else
  _run6 "$m6" "$W/no-such-proxy" "$FX/floors.mk"; if [ "$RC" -ne 0 ]; then _fail "MH-6X: hook that reads a failed lookup as 'not used' still fails MH-6's case (rc=$RC) - not guarded"; else _pass "MH-6X: a hook that reads a failed lookup as 'not used' is green with no floor applied - MH-6 is what catches it"; fi; fi

# --- mutants of the LIVE hook ---------------------------------------------------
_mut() {  # $1 label, $2 sed expr, $3 judgment (_ok1|_ok2) the mutant must FAIL, $4 sums file
  local m="$W/mut-hook.sh"; sed "$2" "$HOOK" > "$m"; chmod +x "$m"
  if cmp -s "$m" "$HOOK"; then _fail "MH-X: mutant '$1' did not apply - the hook changed shape; update the mutant"; return; fi
  _run "$m" "$FX/$4"
  if "$3"; then _fail "MH-X: mutant '$1' still satisfies the fixture - not guarded"; else _pass "MH-X: mutant '$1' caught"; fi
}
_mut "GOSUMDB left to the environment" 's/else export GOSUMDB=off; fi/else :; fi/' _ok2 sums-missing-transitive.sum
_mut "unpinned entries are not fatal" '/FATAL: unpinned/,/bad=1/s/bad=1/bad=0/' _ok2 sums-missing-transitive.sum
_mut "audit loop skipped" 's/^  grep -qxF -- "\$line" "\$KNOWN" \&\& continue/  continue/' _ok2 sums-missing-transitive.sum

echo ""
echo "=== go-modbump hook fixtures: ${pass} passed, ${fail} failed ==="
[ "$fail" -eq 0 ]
