#!/usr/bin/env bash
# "Could not look" must never read as "no hit". Drives the LIVE functions of
#   scripts/ota-delta/make-delta-bundle.sh       kernel_hooks()
#   scripts/ops/ga-ssh-cert-plane-verify.sh      try() + check()
#   tests/gates/ssh_cert_plane/sshd_dryrun.sh    try()
# (extracted from the files, never copied) with stub inputs. The two selftests
# rauc_release_floor and ihost_gadget_serial carry their own red cases.
# Each red case also runs the PREVIOUS behaviour when GA_CNL_BASE names a
# commit to compare with (CI: not set; the PR text shows that run).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(cd "$HERE/../../.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/var/tmp}/cnl.XXXXXX")"; trap 'rm -rf "$W"' EXIT
fail=0; ok(){ echo "  ok    $*"; }; bad(){ echo "  FAIL  $*"; fail=1; }
fn() {  # <file> <function> -> the function's source, or fail
  local src; src="$(sed -n "/^$2() {/,/^}/p" "$1")"
  [[ -n "$src" ]] || { bad "$2() not found in $1 — lost subject"; return 1; }
  printf '%s\n' "$src"
}

# --- make-delta-bundle.sh: kernel_hooks -------------------------------------
MDB="$ROOT/scripts/ota-delta/make-delta-bundle.sh"
eval "$(fn "$MDB" mf_get)"; eval "$(fn "$MDB" kernel_hooks)"
printf '[image.kernel]\nfilename=kernel.img\nhooks=install\n' > "$W/m1.raucm"
printf '[image.kernel]\nfilename=kernel.img\nhooks=post-install\n' > "$W/m2.raucm"
out=$(kernel_hooks "$W/m1.raucm"); rc=$?; [[ $rc -eq 0 && "$out" == install ]] && ok "kernel_hooks reads a manifest (hooks=install)" || bad "kernel_hooks on a good manifest: rc=$rc out=$out"
out=$(kernel_hooks "$W/m2.raucm"); [[ "$out" == post-install ]] && ok "kernel_hooks reports a post-install hook" || bad "post-install not reported: $out"
kernel_hooks "$W/missing.raucm" >/dev/null; rc=$?
[[ $rc -eq 2 ]] && ok "red: an unreadable manifest is rc 2 (stop), not 'no hooks'" || bad "unreadable manifest read as rc $rc"

# --- stub ssh: refused port / permission denied / login ----------------------
mkdir -p "$W/bin"
cat > "$W/bin/ssh" <<'STUB'
#!/usr/bin/env bash
case "${GA_STUB_SSH:-}" in
  login)  echo LOGIN-OK ;;
  denied) echo "root@h: Permission denied (publickey)." >&2; exit 255 ;;
  hostkey) echo "Host key verification failed." >&2; exit 255 ;;
  *)      echo "ssh: connect to host h port 22222: Connection refused" >&2; exit 255 ;;
esac
STUB
chmod +x "$W/bin/ssh"

# --- ga-ssh-cert-plane-verify.sh: try + check ---------------------------------
V="$ROOT/scripts/ops/ga-ssh-cert-plane-verify.sh"
PORT=22222 LOGIN_USER=root HOST=h fails=0 unverified=0
skip() { echo "    UNVERIFIED  $1"; unverified=$((unverified+1)); }
eval "$(fn "$V" try)"; eval "$(fn "$V" check)"
for case in login:0 denied:1 hostkey:1 refused:2; do
  GA_STUB_SSH=${case%%:*} PATH="$W/bin:$PATH" try "$W/k" 2>/dev/null; rc=$?
  [[ $rc -eq ${case#*:} ]] && ok "verify try: ${case%%:*} -> rc $rc" || bad "verify try: ${case%%:*} -> rc $rc, want ${case#*:}"
done
fails=0 unverified=0
GA_STUB_SSH=refused PATH="$W/bin:$PATH" check refuse "unreachable host must not pass a refusal case" "$W/k" >/dev/null 2>&1
[[ $fails -eq 0 && $unverified -eq 1 ]] && ok "red: an unreachable host is UNVERIFIED, not 'login refused'" \
  || bad "unreachable host: fails=$fails unverified=$unverified (want 0/1)"

# --- sshd_dryrun.sh: try ------------------------------------------------------
D="$ROOT/tests/gates/ssh_cert_plane/sshd_dryrun.sh"
ME=root; : > "$W/client.log"
eval "$(fn "$D" try)"
for case in login:0 denied:1 refused:2; do
  : > "$W/client.log"
  GA_STUB_SSH=${case%%:*} PATH="$W/bin:$PATH" try "$W/k"; rc=$?
  [[ $rc -eq ${case#*:} ]] && ok "dry-run try: ${case%%:*} -> rc $rc" || bad "dry-run try: ${case%%:*} -> rc $rc, want ${case#*:}"
done

# --- optional: the previous behaviour, for the red demonstration -------------
if [[ -n "${GA_CNL_BASE:-}" ]]; then
  git -C "$ROOT" show "$GA_CNL_BASE:scripts/ops/ga-ssh-cert-plane-verify.sh" > "$W/v_old.sh"
  eval "$(fn "$W/v_old.sh" try)"; eval "$(fn "$W/v_old.sh" check)"; fails=0 unverified=0
  GA_STUB_SSH=refused PATH="$W/bin:$PATH" check refuse "unreachable" "$W/k" >/dev/null 2>&1
  echo "  base $GA_CNL_BASE verify: unreachable host -> fails=$fails unverified=$unverified (0/0 = counted as a passed refusal)"
  git -C "$ROOT" show "$GA_CNL_BASE:scripts/ota-delta/make-delta-bundle.sh" > "$W/m_old.sh"
  eval "$(fn "$W/m_old.sh" mf_get)"
  o=$(grep -c . <<<"$(mf_get "$W/missing.raucm" image.kernel hooks 2>/dev/null)")
  echo "  base $GA_CNL_BASE make-delta-bundle: unreadable manifest -> hooks lines=$o (0 = read as 'no hooks', bundle built)"
fi
[[ $fail -eq 0 ]] && echo "could_not_look selftest: PASS" || echo "could_not_look selftest: FAIL"
exit $fail
