# shellcheck shell=bash
# pkg-inputs.sh -- rebuild a buildroot package when OUR patches or configure
# options for it changed. Sourced by scripts/ga_build.sh. Bash. No side effects
# on load.
#
# WHY THIS FILE EXISTS
#   Buildroot decides "already patched / configured / built" from stamp files in
#   the package's build dir. It does not look at the patches in
#   BR2_GLOBAL_PATCH_DIR (buildroot-external/patches/<pkg>/) or at
#   <PKG>_CONF_OPTS again. A reused output tree (the `update` bake) therefore
#   keeps the old, unpatched libglib2 / xz and the old full-plugin fluent-bit
#   for ever, and the bake is green. A fix that never reaches the image is not a
#   fix. Same failure class as the Go toolchain (scripts/lib/go-toolchain.sh).
#
#   ga_build.sh records a fingerprint of those inputs per package after a
#   successful build; when it differs (or there is none), the package is
#   dircleaned before the build. Loud on purpose.
#
#   Fixtures: tests/ga_tests/build/pkg_inputs/selftest.sh (run in CI).

# Packages whose patches live in buildroot-external/patches/ or whose configure
# options are set in buildroot-external/ and must reach the image.
GA_PKG_INPUT_PACKAGES="libglib2 xz fluent-bit"

# ga_pkg_inputs_fingerprint PKG PATCH_ROOT [EXTRA]
# sha256 over EXTRA and every file (name + content) in PATCH_ROOT/PKG.
ga_pkg_inputs_fingerprint() {
  local _pkg="${1:?}" _root="${2:?}" _extra="${3:-}" _f
  {
    printf 'extra:%s\n' "$_extra"
    if [[ -d "$_root/$_pkg" ]]; then
      while IFS= read -r _f; do
        printf '%s %s\n' "$_f" "$(sha256sum < "$_root/$_pkg/$_f" | cut -d' ' -f1)"
      done < <(cd "$_root/$_pkg" && find . -type f | LC_ALL=C sort)
    fi
  } | sha256sum | cut -d' ' -f1
}

ga_pkg_inputs_stamp() { printf '%s/.ga-pkg-inputs/%s\n' "${1:?}" "${2:?}"; }

# ga_pkg_inputs_extra OUT BR2_EXTERNAL_PATH PKG -- the non-patch input of PKG:
# its configure options as buildroot resolved them (empty for packages without).
ga_pkg_inputs_extra() {
  local _out="${1:?}" _ext="${2:?}" _pkg="${3:?}" _up
  case "$_pkg" in
    fluent-bit)
      _up="FLUENT_BIT_CONF_OPTS"
      make -s O="$_out" BR2_EXTERNAL="$_ext" printvars VARS="$_up" 2>/dev/null | sed -n "s/^${_up}=//p"
      ;;
    *) printf '' ;;
  esac
}

# ga_pkg_inputs_rebuild_if_changed OUT BR2_EXTERNAL_PATH PATCH_ROOT
# Call after `make <defconfig>` on a reused OUT (update/partial/kernel).
ga_pkg_inputs_rebuild_if_changed() {
  local _out="${1:?}" _ext="${2:?}" _root="${3:?}" _p _fp _rec _extra
  for _p in $GA_PKG_INPUT_PACKAGES; do
    _extra="$(ga_pkg_inputs_extra "$_out" "$_ext" "$_p")" || return 1
    if [[ "$_p" == fluent-bit && -z "$_extra" ]]; then
      echo "ERROR: pkg-inputs: could not read FLUENT_BIT_CONF_OPTS (make printvars failed)" >&2
      return 1
    fi
    _fp="$(ga_pkg_inputs_fingerprint "$_p" "$_root" "$_extra")"
    _rec="$(cat "$(ga_pkg_inputs_stamp "$_out" "$_p")" 2>/dev/null || true)"
    if [[ "$_rec" == "$_fp" ]]; then
      echo "pkg-inputs: $_p: patches and configure options unchanged since the last good build -- no rebuild"
      continue
    fi
    echo "WARNING: pkg-inputs: $_p: our patches/configure options changed (or were never recorded in this tree) -- dircleaning $_p so they are applied"
    rm -f "$(ga_pkg_inputs_stamp "$_out" "$_p")"
    make O="$_out" BR2_EXTERNAL="$_ext" "${_p}-dirclean" || return 1
  done
}

# ga_pkg_inputs_record OUT BR2_EXTERNAL_PATH PATCH_ROOT -- only after the build succeeded.
ga_pkg_inputs_record() {
  local _out="${1:?}" _ext="${2:?}" _root="${3:?}" _p _extra
  mkdir -p "$_out/.ga-pkg-inputs" || return 1
  for _p in $GA_PKG_INPUT_PACKAGES; do
    _extra="$(ga_pkg_inputs_extra "$_out" "$_ext" "$_p")" || return 1
    ga_pkg_inputs_fingerprint "$_p" "$_root" "$_extra" > "$(ga_pkg_inputs_stamp "$_out" "$_p")"
  done
}

# --- kernel (linux, linux-headers) ---------------------------------------------
# The kernel's patches are not in buildroot-external/patches/<pkg> alone: they come from every
# directory of BR2_GLOBAL_PATCH_DIR (board patches live under the board's external tree). A reused
# `update` tree kept a kernel built before bq25890 patches 0006/0007 landed (found 2026-11-28 on a
# DSGW bake: bq25890_charger.ko lacked the "poll-interval" string), the same class as the stale
# boot.scr. The fingerprint covers every non-.hash file under <patchdir>/<pkg>/ for each patch dir,
# so adding, editing, renaming or removing a kernel patch dircleans linux (and linux-headers).
# linux-headers applies the KERNEL's patches too (buildroot package/linux-headers/linux-headers.mk:
# LINUX_HEADERS_PATCHES = BR2_LINUX_KERNEL_PATCH + <each BR2_GLOBAL_PATCH_DIR>/linux), so its
# fingerprint covers <dir>/linux AND <dir>/linux-headers. Before 2026-12-01 it read linux-headers/
# only, recorded "none" and never rebuilt: the DSGW bake tree kept headers patched 2026-11-12 with
# 0005, which #1179 had moved to patches-held, and legal-info then failed on the missing file.
GA_PKG_INPUT_KERNEL_PACKAGES="linux linux-headers"
ga_pkg_inputs_kernel_subdirs() { case "${1:?}" in linux-headers) echo "linux linux-headers" ;; *) echo "$1" ;; esac; }

# ga_pkg_inputs_kernel_fingerprint PKG DIR... -> sha256 ("none" when no patch file exists at all)
ga_pkg_inputs_kernel_fingerprint() {
  local _pkg="${1:?}" _i=0 _d _f _n=0 _acc _s
  shift
  _acc="$(
    for _d in "$@"; do
      _i=$((_i+1))
      for _s in $(ga_pkg_inputs_kernel_subdirs "$_pkg"); do
        [[ -d "$_d/$_s" ]] || continue
        while IFS= read -r _f; do
          printf '%s:%s/%s %s\n' "$_i" "$_s" "$_f" "$(sha256sum < "$_d/$_s/$_f" | cut -d' ' -f1)"
        done < <(cd "$_d/$_s" && find . -type f ! -name '*.hash' | LC_ALL=C sort)
      done
    done
  )"
  if [[ -z "$_acc" ]]; then echo none; else printf '%s\n' "$_acc" | sha256sum | cut -d' ' -f1; fi
}

ga_pkg_inputs_kernel_roots() { # OUT -> global patch dirs, one per line; fails closed
  local _cb; _cb="$(dirname "${BASH_SOURCE[0]}")/../check-clean-bake.sh"
  [[ -x "$_cb" ]] || { echo "ERROR: pkg-inputs: $_cb not found" >&2; return 1; }
  "$_cb" patchroots --out "${1:?}" || { echo "ERROR: pkg-inputs: cannot resolve BR2_GLOBAL_PATCH_DIR" >&2; return 1; }
}

# ga_pkg_inputs_kernel_rebuild_if_changed OUT BR2_EXTERNAL_PATH
ga_pkg_inputs_kernel_rebuild_if_changed() {
  local _out="${1:?}" _ext="${2:?}" _p _fp _rec _roots
  _roots="$(ga_pkg_inputs_kernel_roots "$_out")" || return 1
  local -a _dirs; mapfile -t _dirs <<<"$_roots"
  for _p in $GA_PKG_INPUT_KERNEL_PACKAGES; do
    _fp="$(ga_pkg_inputs_kernel_fingerprint "$_p" "${_dirs[@]}")"
    _rec="$(cat "$(ga_pkg_inputs_stamp "$_out" "$_p")" 2>/dev/null || true)"
    if [[ "$_rec" == "$_fp" ]]; then
      echo "pkg-inputs: $_p: patches unchanged since the last good build -- no rebuild"
      continue
    fi
    if [[ -z "$_rec" && "$_fp" == none ]]; then
      echo "pkg-inputs: $_p: carries no patch and none recorded -- nothing to apply, no rebuild"
      continue
    fi
    echo "WARNING: pkg-inputs: $_p: our patches changed (or were never recorded in this tree) -- dircleaning $_p so they are applied"
    rm -f "$(ga_pkg_inputs_stamp "$_out" "$_p")"
    make O="$_out" BR2_EXTERNAL="$_ext" "${_p}-dirclean" || return 1
  done
}

# ga_pkg_inputs_kernel_record OUT -- only after the build succeeded.
ga_pkg_inputs_kernel_record() {
  local _out="${1:?}" _p _roots
  _roots="$(ga_pkg_inputs_kernel_roots "$_out")" || return 1
  local -a _dirs; mapfile -t _dirs <<<"$_roots"
  mkdir -p "$_out/.ga-pkg-inputs" || return 1
  for _p in $GA_PKG_INPUT_KERNEL_PACKAGES; do
    ga_pkg_inputs_kernel_fingerprint "$_p" "${_dirs[@]}" > "$(ga_pkg_inputs_stamp "$_out" "$_p")"
  done
}

# --- U-Boot (uboot) --------------------------------------------------------------------------
# Odoo #1277 / ADR-0047. The RAUC hook writes the bootloader only when its bytes differ, so the bytes
# must follow OUR inputs: the pinned SOURCE_DATE_EPOCH (buildroot-external/uboot-reproducible.mk),
# the U-Boot patches (every BR2_GLOBAL_PATCH_DIR's uboot/), the config fragments, the blob and
# firmware versions (rkbin, rockchip-blobs, ATF) and U-Boot's own version. Buildroot tracks none of
# them on a reused tree (measured: a changed pin and `make uboot` rebuilt nothing). The fingerprint
# is recorded after a good build; a different one dircleans uboot before the build.
GA_PKG_INPUT_UBOOT_VARS="UBOOT_VERSION UBOOT_MAKE_OPTS UBOOT_KCONFIG_FRAGMENT_FILES UBOOT_PATCH ROCKCHIP_RKBIN_VERSION ROCKCHIP_BLOBS_VERSION ARM_TRUSTED_FIRMWARE_VERSION ARM_TRUSTED_FIRMWARE_MAKE_OPTS"

# ga_pkg_inputs_uboot_extra OUT BR2_EXTERNAL_PATH -> the non-patch input (stdout); fails closed
ga_pkg_inputs_uboot_extra() {
  local _out="${1:?}" _ext="${2:?}" _vars _f _mk
  _vars="$(make -s O="$_out" BR2_EXTERNAL="$_ext" printvars VARS="$GA_PKG_INPUT_UBOOT_VARS" 2>/dev/null)" || return 1
  grep -q '^UBOOT_MAKE_OPTS=.\+' <<<"$_vars" || { echo "ERROR: pkg-inputs: could not read UBOOT_MAKE_OPTS (make printvars failed)" >&2; return 1; }
  printf '%s\n' "$_vars"
  for _f in $(sed -n 's/^UBOOT_KCONFIG_FRAGMENT_FILES=//p' <<<"$_vars"); do
    printf 'fragment %s %s\n' "$_f" "$(sha256sum < "$_f" 2>/dev/null | cut -d' ' -f1)"
  done
  for _mk in ${_ext//:/ }; do
    [[ -f "$_mk/uboot-reproducible.mk" ]] && printf 'mk %s\n' "$(sha256sum < "$_mk/uboot-reproducible.mk" | cut -d' ' -f1)"
  done
}

# ga_pkg_inputs_uboot_fingerprint EXTRA DIR... -> sha256 over EXTRA and every uboot patch of every DIR
ga_pkg_inputs_uboot_fingerprint() {
  local _extra="${1-}" _p
  shift
  _p="$(ga_pkg_inputs_kernel_fingerprint uboot "$@")"
  printf 'extra:%s\npatches:%s\n' "$_extra" "$_p" | sha256sum | cut -d' ' -f1
}

# ga_pkg_inputs_uboot_rebuild_if_changed OUT BR2_EXTERNAL_PATH
ga_pkg_inputs_uboot_rebuild_if_changed() {
  local _out="${1:?}" _ext="${2:?}" _roots _extra _fp _rec
  _roots="$(ga_pkg_inputs_kernel_roots "$_out")" || return 1
  local -a _dirs; mapfile -t _dirs <<<"$_roots"
  _extra="$(ga_pkg_inputs_uboot_extra "$_out" "$_ext")" || return 1
  _fp="$(ga_pkg_inputs_uboot_fingerprint "$_extra" "${_dirs[@]}")"
  _rec="$(cat "$(ga_pkg_inputs_stamp "$_out" uboot)" 2>/dev/null || true)"
  if [[ "$_rec" == "$_fp" ]]; then
    echo "pkg-inputs: uboot: pin, patches, fragments and blobs unchanged since the last good build -- no rebuild"
    return 0
  fi
  echo "WARNING: pkg-inputs: uboot: its pin, patches, fragments or blobs changed (or were never recorded in this tree) -- dircleaning uboot so they are applied"
  rm -f "$(ga_pkg_inputs_stamp "$_out" uboot)"
  make O="$_out" BR2_EXTERNAL="$_ext" uboot-dirclean || return 1
  # the DSGW-210 links TF-A's BL31 into the bootloader, and TF-A carries its own build time (pinned in
  # uboot-reproducible.mk): it is rebuilt with U-Boot, on boards that have it
  if grep -q '^ARM_TRUSTED_FIRMWARE_VERSION=.' <<<"$_extra"; then
    make O="$_out" BR2_EXTERNAL="$_ext" arm-trusted-firmware-dirclean || return 1
  fi
}

# ga_pkg_inputs_uboot_record OUT BR2_EXTERNAL_PATH -- only after the build succeeded.
ga_pkg_inputs_uboot_record() {
  local _out="${1:?}" _ext="${2:?}" _roots _extra
  _roots="$(ga_pkg_inputs_kernel_roots "$_out")" || return 1
  local -a _dirs; mapfile -t _dirs <<<"$_roots"
  _extra="$(ga_pkg_inputs_uboot_extra "$_out" "$_ext")" || return 1
  mkdir -p "$_out/.ga-pkg-inputs" || return 1
  ga_pkg_inputs_uboot_fingerprint "$_extra" "${_dirs[@]}" > "$(ga_pkg_inputs_stamp "$_out" uboot)"
}
