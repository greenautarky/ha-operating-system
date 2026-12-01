# shellcheck shell=bash
# scripts/lib/legal-info.sh -- is a failed or thin legal-info fatal for THIS bake? (sourced by ga_build.sh)
#
# legal-info is the GPL/CE delivery evidence. Until 2026-12-01 a failure was a WARN and the bake
# stayed green: the DSGW archive shipped with 2 packages (gcc-final, glibc) from 2026-11-12 on,
# unnoticed for weeks. Now:
#   rc and final bakes  -> FATAL (the bake fails)
#   dev bakes (-devN)   -> loud warning, the bake continues
#   any other label     -> FATAL (fail closed: an unrecognised label is not proof of a dev bake)
# "Thin" counts as failed: fewer than GA_LEGAL_MIN_PACKAGES target packages in manifest.csv.

GA_LEGAL_MIN_PACKAGES="${GA_LEGAL_MIN_PACKAGES:-20}"

# ga_legal_info_policy LABEL -> prints fatal|warn
ga_legal_info_policy() {
  case "${1:-}" in
    BOSv[0-9]*.[0-9]*.[0-9]*-dev[0-9]*) echo warn ;;
    *) echo fatal ;;
  esac
}

# ga_legal_info_packages MANIFEST -> number of target packages (0 when missing)
ga_legal_info_packages() {
  [[ -s "${1:-}" ]] || { echo 0; return 0; }
  echo $(( $(wc -l < "$1") - 1 ))
}

# ga_legal_info_verdict LABEL MAKE_RC MANIFEST -> 0 = ship it / continue; 1 = the bake must fail.
# Prints one line for a pass, a banner for a warn, ERROR lines for a fatal.
ga_legal_info_verdict() {
  local _label="${1:-}" _rc="${2:-1}" _man="${3:-}" _n _why="" _pol
  _n="$(ga_legal_info_packages "$_man")"
  if [[ "$_rc" != 0 ]]; then _why="make legal-info failed (rc=$_rc)"
  elif [[ "$_n" -lt "$GA_LEGAL_MIN_PACKAGES" ]]; then _why="manifest.csv lists $_n target packages (< $GA_LEGAL_MIN_PACKAGES): legal-info is incomplete"
  fi
  if [[ -z "$_why" ]]; then echo "legal-info: OK, $_n target packages"; return 0; fi
  _pol="$(ga_legal_info_policy "$_label")"
  if [[ "$_pol" == warn ]]; then
    echo "################################################################"
    echo "WARNING: legal-info: $_why"
    echo "WARNING: $_label is a dev bake: it continues, but it ships NO valid legal-info."
    echo "WARNING: an rc or final bake of this tree WILL FAIL here."
    echo "################################################################"
    return 0
  fi
  echo "ERROR: legal-info: $_why"
  echo "ERROR: $_label is not a dev bake: no image without complete legal-info (GPL/CE). Fix legal-info, do not skip it."
  return 1
}
