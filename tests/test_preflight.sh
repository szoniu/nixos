#!/usr/bin/env bash
# tests/test_preflight.sh — what the installer demands of the live system before it starts
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _NIXOS_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"

PASS=0 FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
# _tools <directory> <name...> — a PATH with nothing but these
_tools() { local d="$1" t; shift; mkdir -p "${d}"; for t in "$@"; do printf '#!/bin/sh\nexit 0\n' > "${d}/${t}"; chmod +x "${d}/${t}"; done; }

echo "=== The Minimal ISO has everything that is asked for ==="
# Found there with `command -v` (27.05). It has no bc and no dialog.
ISO=(bash sfdisk mount umount blkid lsblk partprobe cryptsetup mkfs.btrfs mkfs.ext4 mkfs.vfat curl ping nixos-install nixos-generate-config nixos-enter)
_tools "${T}/iso" "${ISO[@]}"
rc=0; PATH="${T}/iso" check_dependencies > /dev/null 2>&1 || rc=$?
assert_eq "Minimal ISO: accepted" 0 "${rc}"
rm "${T}/iso/nixos-install"
rc=0; PATH="${T}/iso" check_dependencies > /dev/null 2>&1 || rc=$?
assert_eq "without nixos-install: refused" 1 "${rc}"

echo "=== A medium whose nixpkgs does not say its release (nixos#7) ==="
# The real function out of install.sh. Said here, before anything is partitioned.
eval "$(sed -n '/^preflight_checks()/,/^}/p' "${SCRIPT_DIR}/install.sh")"
# _pre <release of nixpkgs> <DRY_RUN>
_pre() {
    ( is_root() { :; }; is_efi() { :; }; has_network() { :; }; check_dependencies() { :; }; nix-instantiate() { [[ -n "${V}" ]] && echo "\"${V}\""; }; V="$1" DRY_RUN="$2"
      ( preflight_checks ) > "${T}/pre" 2>&1 && echo -n "went on" || echo -n "stopped"; echo " $(grep -c 'which NixOS release.*Nothing was changed' "${T}/pre" || true)" )
}
assert_eq "it says: goes on" "went on 0" "$(_pre 27.05 0)"
assert_eq "it does not: stop with a reason" "stopped 1" "$(_pre "" 0)"
assert_eq "a dry run on another system goes on" "went on 0" "$(_pre "" 1)"

echo "=== A network that drops ping ==="
_net() { # <ping: 0|1> <curl: 0|1>
    ( eval "ping() { return $1; }; curl() { echo \"\$*\" > '${T}/asked'; return $2; }"
      rc=0; has_network || rc=1; echo "${rc}" )
}
assert_eq "ping works" 0 "$(_net 0 1)"
assert_eq "ping dropped, HTTPS works" 0 "$(_net 1 0)"
assert_eq "…the binary cache was asked, with a time limit" "yes" "$([[ "$(cat "${T}/asked")" == *--max-time*cache.nixos.org* ]] && echo yes || echo no)"
assert_eq "nothing works" 1 "$(_net 1 1)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
