#!/usr/bin/env bash
# `producer | grep -q` under pipefail can turn a HIT into a miss: grep exits at
# the first match, the producer is killed by SIGPIPE (141) when it writes
# again, and pipefail makes the whole pipeline fail. A check written as
# `if cmd | grep -q BAD` then hides BAD, and `cmd | grep -q GOOD || fail`
# fails on a good result. The safe form captures first: grep -q P <<<"$(cmd)".
#
# This selftest shows, deterministically and without hardware:
#   1. the live keyring audit's cert_records() reports a CA as a CA when
#      `openssl -text` keeps writing after "CA:TRUE" (the old form did not)
#   2. the variable-fed form (`echo "$out" | grep -q`, used for install and
#      boot-log checks) misses an early hit in a large output; the here-string
#      form used now does not
#   3. the lint (scripts/lint-grep-q-pipefail.py) flags/ignores its fixtures
#      and finds nothing in the live tree
# Each demonstration also runs the OLD form and requires it to fail, so a
# stub that no longer reproduces the race fails this selftest instead of
# proving nothing.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/../../.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/var/tmp}/grepq.XXXXXX")"; trap 'rm -rf "$W"' EXIT
fail=0; ok(){ echo "  ok    $*"; }; bad(){ echo "  FAIL  $*"; fail=1; }

# --- 1. keyring audit: the live cert_records() with a stub openssl ---------
mkdir -p "$W/bin"
cat > "$W/bin/openssl" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" -text "*) echo "        X509v3 Basic Constraints: critical"; echo "            CA:TRUE"
               sleep 0.05; for i in $(seq 200); do echo "    sig:$i:aa:bb:cc:dd"; done ;;
  *" -fingerprint "*) echo "sha256 Fingerprint=AA:BB" ;;
  *" -subject "*) echo "subject=CN = stub root" ;;
  *" -enddate "*) echo "notAfter=Jan  1 00:00:00 2036 GMT" ;;
esac
STUB
chmod +x "$W/bin/openssl"
printf -- '-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n' > "$W/k.pem"
fn="$(sed -n '/^cert_records() {/,/^}/p' "$ROOT/scripts/verify-rauc-keyring.sh")"
[ -n "$fn" ] || { bad "cert_records() not found in scripts/verify-rauc-keyring.sh — the demonstration lost its subject"; exit 1; }
eval "$fn"
new_no=0; for _ in $(seq 20); do r=$(PATH="$W/bin:$PATH" cert_records "$W/k.pem"); [ "${r##*$'\t'}" = yes ] || new_no=$((new_no+1)); done
[ "$new_no" -eq 0 ] && ok "keyring audit: a CA is reported as CA 20/20 with a writer that continues after CA:TRUE" \
                   || bad "keyring audit: CA reported as non-CA in $new_no/20 runs"
old_no=0; for _ in $(seq 20); do if PATH="$W/bin:$PATH" openssl x509 -in x -noout -text 2>/dev/null | grep -q 'CA:TRUE'; then :; else old_no=$((old_no+1)); fi; done  # pipefail-ok: the old form, on purpose
[ "$old_no" -gt 0 ] && ok "red: the old form reported non-CA in $old_no/20 runs against the same stub" \
                    || bad "the stub no longer reproduces the race (old form 0/20) — this demonstration proves nothing"

# --- 2. variable-fed checks (install / boot-log / disclosure patterns) ------
big="LastError: signature verification failed"$'\n'"$(head -c 300000 /dev/zero | tr '\0' a)"
old_miss=0; new_miss=0
for _ in $(seq 10); do
  echo "$big" | grep -qE "LastError:|signature verification failed" || old_miss=$((old_miss+1))  # pipefail-ok: the old form, on purpose
  grep -qE "LastError:|signature verification failed" <<<"$big" || new_miss=$((new_miss+1))
done
[ "$new_miss" -eq 0 ] && ok "here-string form finds an early error in a 300 KB output 10/10" || bad "here-string form missed $new_miss/10"
[ "$old_miss" -gt 0 ] && ok "red: the old form missed the same error in $old_miss/10 runs" \
                      || bad "the old form no longer misses (0/10) — this demonstration proves nothing"

# --- 3. the lint ----------------------------------------------------------
python3 "$HERE/lint_fixtures.py" || fail=1

[ "$fail" -eq 0 ] && echo "grep_q_pipefail selftest: PASS" || echo "grep_q_pipefail selftest: FAIL"
exit "$fail"
