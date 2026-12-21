# shellcheck shell=bash
# needed-libs.sh - every shared library an ELF in the rootfs NEEDS must exist in that rootfs.
#
# WHY (BOSv1.6.3-dev2 on DUT2, 2026-12-21): #1297 deselected libtirpc for the DSGW-210. The next
# `ga_build.sh update` bake did not rebuild iproute2, which had been linked with -ltirpc on 12.11., so
# /usr/sbin/ip, ss, tc and 12 more shipped needing libtirpc.so.3 - absent from the image. The device
# booted, the build tests (364 passed) were green, and `ip` failed on the device. Same class as GOTC
# (a reused build dir that the dependency graph does not invalidate), different symptom.
#
# ga_needed_libs_scan ROOTFS [READELF]
#   Prints one line per missing library: "MISSING <lib> <- /<path of the ELF>", then a last line
#   "#SCAN elf=<n inspected> empty=<n zero-byte executables>" (the caller fails closed on elf=0;
#   a target of zero-byte executables is the build-test matrix's stripped fixture, see run_build_tests.sh).
#   A library counts as present when a regular file of that name exists anywhere in ROOTFS, or a symlink
#   of that name whose target (resolved INSIDE ROOTFS, absolute links included) is a regular file - a
#   dangling soname link does not count. An ELF readelf cannot read is reported as MISSING <unreadable>.
#   RPATH/ld.so.conf placement and symbol versions are NOT judged.
#   rc 0 = none missing, 1 = something missing, 2 = cannot check (no readelf, no rootfs).
# _ga_nl_present ROOTFS - the library names that resolve to a regular file inside ROOTFS (one per line)
_ga_nl_present() {
	local root="$1" p t hop
	find "$root" -xdev -type f -name '*.so*' -printf '%f\n' 2>/dev/null
	while IFS= read -r -d '' p; do
		t="$p"; hop=0
		while [ -L "$t" ] && [ "$hop" -lt 8 ]; do
			local l; l="$(readlink "$t")"
			case "$l" in /*) t="$root$l" ;; *) t="$(dirname "$t")/$l" ;; esac
			hop=$((hop + 1))
		done
		[ -f "$t" ] && [ ! -L "$t" ] && basename "$p"
	done < <(find "$root" -xdev -type l -name '*.so*' -print0 2>/dev/null)
}

ga_needed_libs_scan() {
	local root="$1" re="${2:-}" f lib n=0 e=0 miss=0 libs
	[ -d "$root" ] || { echo "#SCAN cannot check: no rootfs at $root"; return 2; }
	if [ -z "$re" ]; then re="$(command -v readelf 2>/dev/null || true)"; fi
	[ -n "$re" ] && "$re" --version >/dev/null 2>&1 || { echo "#SCAN cannot check: no working readelf (${re:-none})"; return 2; }
	libs="$(_ga_nl_present "$root")"
	while IFS= read -r -d '' f; do
		if [ ! -s "$f" ]; then
			case "$f" in */bin/*|*/sbin/*|*/libexec/*|*.so|*.so.*) e=$((e + 1)) ;; esac
			continue
		fi
		[ "$(head -c4 "$f" 2>/dev/null | od -An -c | tr -d ' ')" = '177ELF' ] || continue
		n=$((n + 1))
		# readelf exits 0 on a truncated file and only says "Error:" on stderr: both count as unreadable
		if ! _ga_nl_err="$("$re" -d "$f" 2>&1 >/dev/null)" || grep -q 'Error:' <<<"$_ga_nl_err"; then
			echo "MISSING <unreadable ELF: readelf failed> <- ${f#"$root"}"; miss=1; continue
		fi
		while IFS= read -r lib; do
			[ -n "$lib" ] || continue
			grep -qxF -- "$lib" <<<"$libs" || { echo "MISSING $lib <- ${f#"$root"}"; miss=1; }
		done < <("$re" -d "$f" 2>/dev/null | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
	done < <(find "$root" -xdev -type f -print0 2>/dev/null)
	echo "#SCAN elf=$n empty=$e"
	return "$miss"
}
