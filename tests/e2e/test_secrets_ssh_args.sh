#!/usr/bin/env bash
# run-with-device-secrets.sh --device-ip must resolve the Core port over the SAME ssh options the specs use
# (E2E_SSH_ARGS / PINRESET_SSH_ARGS: certificate + pinned host key + target). Before this fixture the port
# lookup used a static key line and failed closed on every device that has only a short-lived certificate
# (first device run of the onboarding gate, 2026-12-22). No device, no secrets: ssh and curl are stubs.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/run-with-device-secrets.sh"
[[ -x "$SCRIPT" ]] || { echo "FAIL: $SCRIPT not executable - refusing to report a pass"; exit 1; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"
cat > "$W/bin/ssh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SSH_LOG"
echo '{"result":"ok","data":{"version":"2026.10.4.8","port":80}}'
STUB
cat > "$W/bin/curl" <<'STUB'
#!/usr/bin/env bash
exit 7
STUB
chmod +x "$W/bin/ssh" "$W/bin/curl"
echo token > "$W/tok"
pass=0; fail=0
run() {  # name, env-assignment, must-contain, must-not-contain
  : > "$W/ssh.log"
  env -i PATH="$W/bin:$PATH" HOME="$W" SSH_LOG="$W/ssh.log" GA_FM_URL=http://127.0.0.1:9 "$2" \
    "$SCRIPT" --device-ip 192.0.2.7 --token-file "$W/tok" -- --list >"$W/out" 2>&1
  local log; log="$(cat "$W/ssh.log")"
  if [[ "$log" == *"$3"* && ( -z "$4" || "$log" != *"$4"* ) ]]; then echo "  PASS  $1"; pass=$((pass+1))
  else echo "  FAIL  $1"; echo "        ssh saw: $log"; fail=$((fail+1)); fi
}
echo "=== run-with-device-secrets.sh port lookup ssh options ==="
run "E2E_SSH_ARGS is used (certificate, target)" "E2E_SSH_ARGS=-o CertificateFile=/x/cert.pub root@192.0.2.7" "CertificateFile=/x/cert.pub" "StrictHostKeyChecking=no"
run "PINRESET_SSH_ARGS is the fallback" "PINRESET_SSH_ARGS=-o CertificateFile=/y/cert.pub root@192.0.2.7" "CertificateFile=/y/cert.pub" "StrictHostKeyChecking=no"
run "neither set: the static-key line is kept" "X=1" "StrictHostKeyChecking=no" ""
echo "--- $pass passed, $fail failed ---"
[[ $((pass + fail)) -eq 3 ]] || { echo "FAIL: fixtures did not all run"; exit 1; }
[[ $fail -eq 0 ]]
