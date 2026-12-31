#!/usr/bin/env bash
# check-images.sh survives a short outage and, when it does not end, says "the host did
# not answer" - not "image missing" / "publish the channel" (2026-12-27: HTTP 503 from
# raw.githubusercontent.com to hosted runners). Never retries an answer (404, manifest
# unknown). Drives the LIVE script; curl, skopeo and git are scripted stubs.
#   bash tests/gates/fetch_retry/selftest.sh            (CHECK_SCRIPT=<path> for a red proof)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
SCRIPT="${CHECK_SCRIPT:-$ROOT/scripts/check-images.sh}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/r/buildroot-external/package/hassio"
pins="$(sed -n 's/^GA_ADDON_PINS_ihost=//p' "$ROOT/scripts/lib/tree-paths.sh" | awk '{print $1}')"
mkdir -p "$(dirname "$W/r/$pins")"
echo '{"addons":{"a":{"image":"ghcr.io/greenautarky/a-{arch}","version":"1.0.0"}}}' > "$W/r/$pins"
cat > "$W/stable.json" <<'J'
{"supervisor":"1","core":"1","cli":"1","dns":"1","audio":"1","multicast":"1","observer":"1",
 "images":{"supervisor":"ghcr.io/x/s","core":"ghcr.io/x/c","cli":"ghcr.io/x/cli","dns":"ghcr.io/x/dns","audio":"ghcr.io/x/au","multicast":"ghcr.io/x/mc","observer":"ghcr.io/x/ob"}}
J
# plan: one word per call of a tool, the last one repeats
next() { local n; n=$(cat "$W/$1.n" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$W/$1.n"
         awk -v n="$n" '{print (n<=NF)?$n:$NF}' "$W/$1.plan"; }
export -f next; export W
cat > "$W/bin/curl" <<'C'
#!/usr/bin/env bash
out=""; prev=""; for a in "$@"; do [ "$prev" = -o ] && out="$a"; prev="$a"; done
s=$(next curl)
case "$s" in
  refused) printf 000; exit 7 ;;
  200) if [ -n "$out" ]; then cp "$W/stable.json" "$out"; printf 200; else cat "$W/stable.json"; fi ;;
  *) [ -n "$out" ] && : > "$out"; printf '%s' "$s"; case " $* " in *" -sf "*) exit 22 ;; esac ;;
esac
C
cat > "$W/bin/skopeo" <<'C'
#!/usr/bin/env bash
if [ "$1" = list-tags ]; then echo '{"Tags":["1.0.0"]}'; exit 0; fi
case "$*" in *ghcr.io/x/s:*) ;; *) echo '{}'; exit 0 ;; esac   # only the supervisor image misbehaves
s=$(next skopeo)
case "$s" in
  ok) echo '{}' ;;
  503) echo 'level=fatal msg="received unexpected HTTP status: 503 Service Unavailable"' >&2; exit 1 ;;
  404) echo 'level=fatal msg="manifest unknown"' >&2; exit 1 ;;
esac
C
cat > "$W/bin/git" <<'C'
#!/usr/bin/env bash
s=$(next git); dest="${@: -1}"
case "$s" in
  ok) mkdir -p "$dest/a"; printf 'slug: a\nversion: "1.0.0"\nimage: ghcr.io/greenautarky/a-{arch}\n' > "$dest/a/config.yaml" ;;
  503) echo "fatal: unable to access 'x': The requested URL returned error: 503" >&2; exit 128 ;;
esac
C
chmod +x "$W"/bin/*
pass=0; fail=0
run() { # <curl plan> <skopeo plan> <git plan>
    rm -f "$W"/*.n; echo "$1" > "$W/curl.plan"; echo "$2" > "$W/skopeo.plan"; echo "$3" > "$W/git.plan"
    env PATH="$W/bin:$PATH" REPO_ROOT="$W/r" CHECK_ARCH=armv7 CHECK_MACHINE=tinker CACHE_DIR="$W/none" \
        GA_FETCH_DELAYS=0,0,0 bash "$SCRIPT" http://channel.invalid/stable.json > "$W/out" 2>&1; RC=$?
}
calls() { cat "$W/$1.n" 2>/dev/null || echo 0; }
t() { # <name> <condition...>
    local name="$1"; shift
    if "$@"; then pass=$((pass+1)); echo "  ok    $name"
    else fail=$((fail+1)); echo "  FAIL  $name (rc=$RC curl=$(calls curl) skopeo=$(calls skopeo) git=$(calls git))"; grep -E 'ERROR|FAIL|UNREACH|WARN|UNVERIFIED' "$W/out" | head -4 | sed 's/^/          /'; fi
}
said() { grep -qE "$1" "$W/out"; }
is() { [ "$RC" = "$1" ]; }
all() { local c; for c in "$@"; do eval "$c" || return 1; done; }

run "200" "ok" "ok";                     t "baseline: everything answers -> 0"                          all 'is 0'
run "503 429 200" "ok" "ok";             t "channel file 503, 429, then 200 -> 0 after 3 requests"      all 'is 0' '[ $(calls curl) = 3 ]'
run "refused 200" "ok" "ok";             t "channel file: connection refused once -> 0"                 all 'is 0'
run "503" "ok" "ok";                     t "channel file 503 for good -> 2, UNREACHABLE, names the 503" all 'is 2' '[ $(calls curl) = 4 ]' 'said "UNREACHABLE.*HTTP 503"'
run "404 200" "ok" "ok";                 t "channel file 404 -> 1 after ONE request, names the 404"     all 'is 1' '[ $(calls curl) = 1 ]' 'said "HTTP 404"'
run "200" "503 503 503 503 ok" "ok";     t "registry 503 then ok -> 0"                                  all 'is 0'
run "200" "503" "ok";                    t "registry 503 for good -> 2, UNREACHABLE, never 'not found'" all 'is 2' 'said "UNREACHABLE.*ghcr.io/x/s:1"' '! said "not found in registry"'
run "200" "404" "ok";                    t "manifest unknown -> 1, not retried (plain + arch probe)"    all 'is 1' '[ $(calls skopeo) = 2 ]' 'said "not found in registry"'
run "200" "ok" "503 503 ok";             t "store clone 503 twice -> cloned, lockstep checked"          all 'is 0' '[ $(calls git) = 3 ]' 'said "vibe_addons in lockstep"'

# ga_build.sh's words for exit 2: it cannot tell the two causes apart, so it must name both.
# The LIVE pre-flight block, run against a check-images.sh that exits with $RC_STUB.
GB="${GA_BUILD_SCRIPT:-$ROOT/scripts/ga_build.sh}"
sed -n '/^if \[\[ "\$MODE" == "full" || "\$MODE" == "partial".*then$/,/^fi$/p' "$GB" > "$W/preflight.sh"
grep -q 'check-images.sh' "$W/preflight.sh" || { echo "FATAL: the pre-flight block was not found in $GB"; exit 2; }
mkdir -p "$W/stub"; echo 'exit "$RC_STUB"' > "$W/stub/check-images.sh"; chmod +x "$W/stub/check-images.sh"
preflight() { RC_STUB="$1" MODE=full BOARD=ihost SCRIPT_DIR="$W/stub" GA_SKIP_IMAGE_CHECK=0 bash -eu "$W/preflight.sh" > "$W/out" 2>&1; RC=$?; }
preflight 2; t "ga_build.sh on exit 2 stops and names BOTH causes: not reachable and missing login" all 'is 1' 'said "not reachable"' 'said "re-run"' 'said "missing registry login"' 'said "skopeo login"'
preflight 0; t "ga_build.sh on exit 0 goes on"                                                     all 'is 0' 'said "Pre-flight passed"'

# Every other selftest that runs check-images.sh points it at addresses that refuse on purpose. With the
# default waits each run burns the whole budget (2026-12-31: the lockstep selftest took 63 min instead of 8 s
# on a runner with skopeo, green all the way), so each of them must switch the waiting off.
RC=0; users=0; waiting=""
while IFS= read -r f; do
    [ "$f" = "tests/gates/fetch_retry/selftest.sh" ] && continue
    users=$((users+1)); grep -qE '^export GA_FETCH_DELAYS=""' "$ROOT/$f" || waiting="$waiting $f"
done < <(cd "$ROOT" && grep -lE '^GATE="\$ROOT/scripts/check-images\.sh"|(run|bash) .*"\$ROOT/scripts/check-images\.sh"' tests/gates/*/selftest.sh)
t "the $users other selftests that run check-images.sh never wait for a retry:${waiting:- none waits}" all '[ "$users" -ge 5 ]' '[ -z "$waiting" ]'

echo "$((pass+fail)) checks, $fail failed"
[ $((pass+fail)) -ge 12 ] || { echo "only $((pass+fail)) checks ran"; exit 2; }
[ "$fail" = 0 ]
