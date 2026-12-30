#!/usr/bin/env bash
# tests/test_interrupted_store.sh — what a power cut leaves in the store and on the ESP (void#57)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'chmod -R u+w "${T}"; rm -rf "${T}"' EXIT
export _NIXOS_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0 MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"
for _m in constants logging utils nixos_config; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
M="${MOUNTPOINT}" H=s8pga4pj15p7yhx2ksgcy12rif9xqbrc O=zzpga4pj15p7yhx2ksgcy12rif9xqbrc
_fresh() {
    chmod -R u+w "${M}" 2>/dev/null || true; rm -rf "${M}"; mkdir -p "${M}/nix/var/nix/db" "${M}/nix/store/${H}-linux-6.18" "${M}/boot/kernels"
    touch "${M}/nix/var/nix/db/db.sqlite"; echo kernel > "${M}/nix/store/${H}-linux-6.18/bzImage"; chmod -w "${M}/nix/store/${H}-linux-6.18"
}
# _install <can the store be repaired: true|false> — the calls, in order
_install() {
    : > "${T}/calls"
    ( eval "nix-store() { echo \"nix-store \$*\" >> '${T}/calls'; $1; }"
      nixos-install() { echo "nixos-install, store: $(ls "${M}/nix/store" 2>/dev/null | wc -l | tr -d ' ')" >> "${T}/calls"; }
      try() { shift; "$@"; }; mountpoint() { [[ "$*" == "-q ${M}" && -z "${NOT_MOUNTED:-}" ]]; }
      run_nixos_install ) >/dev/null 2>&1 || echo "CODE $?" >> "${T}/calls"
    sed "s|${M}|T|g" "${T}/calls" | paste -sd'|'
}
VERIFY="nix-store --store T --verify --check-contents --repair"

echo "=== The store ==="
_fresh
assert_eq "an interrupted one is checked and repaired first" "${VERIFY}|nixos-install, store: 1" "$(_install true)"
_fresh
assert_eq "it cannot be repaired: all of it again, not half a system" "${VERIFY}|nixos-install, store: 0" "$(_install false)"
mkdir -p "${T}/new"
assert_eq "a new installation has nothing to check" "nixos-install, store: 0" "$(M="${T}/new" MOUNTPOINT="${T}/new" _install true)"
_fresh
assert_eq "nothing is mounted there: the store of the live system is not ours" "nixos-install, store: 1" "$(NOT_MOUNTED=1 _install false)"

echo "=== Copies of the password hashes ==="
_fresh; mkdir -p "${M}/etc"; touch "${M}"/etc/{shadow.ciomTZntL,.tempAbC12,shadow+,passwd.lock,passwd.812,passwd,passwd-,shadow,.temp,.updated}
ROOT_PASSWORD_SET=no USERNAME="" set_nixos_passwords >/dev/null 2>&1
assert_eq "of an interrupted passwd or activation: gone, nothing else is" ".temp .updated passwd passwd- shadow" "$(ls -A "${M}/etc" | LC_ALL=C sort | paste -sd' ' -)"

echo "=== Kernels on the ESP ==="
# GRUB of NixOS copies a kernel only when there is no file by that name
_kernels() { find "${M}/boot/kernels" -type f -printf '%f\n' | cut -c1-2,33- | sort | paste -sd' ' -; }
_fresh; : > "${M}/boot/kernels/${H}-linux-6.18-bzImage"; _install true >/dev/null
assert_eq "an empty one goes, so that it is copied again" "" "$(_kernels)"
_fresh; echo kernel > "${M}/boot/kernels/${H}-linux-6.18-bzImage"; _install true >/dev/null
assert_eq "a whole one stays" "s8-linux-6.18-bzImage" "$(_kernels)"
_fresh; echo other > "${M}/boot/kernels/${O}-linux-6.12-bzImage"; _install true >/dev/null
assert_eq "one of another NixOS on this ESP is not touched" "zz-linux-6.12-bzImage" "$(_kernels)"
_fresh; : > "${M}/boot/kernels/${H}-linux-6.18-bzImage"; _install false >/dev/null
assert_eq "looked at before the store is emptied" "" "$(_kernels)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
