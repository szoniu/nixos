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
    touch "${M}/nix/var/nix/db/db.sqlite"; mkdir -p "${M}/tmp"; touch "${M}${NEW_STORE_ON_TARGET}"; echo kernel > "${M}/nix/store/${H}-linux-6.18/bzImage"; chmod -w "${M}/nix/store/${H}-linux-6.18"
}
# _install <can the store be repaired: true|false> — the calls, in order
_install() {
    : > "${T}/calls"
    ( eval "nix-store() { echo \"nix-store \$*\" >> '${T}/calls'; $1; }"
      # Puts back what is not there; the database counts as well
      nixos-install() { echo "nixos-install, store: $(ls "${M}/nix/store" 2>/dev/null | wc -l | tr -d ' ')$([[ ! -e "${M}/nix/var/nix/db/db.sqlite" ]] || echo " and database")" >> "${T}/calls"
          if [[ ! -d "${M}/nix/store/${H}-linux-6.18" ]]; then mkdir -p "${M}/nix/store/${H}-linux-6.18"; echo kernel > "${M}/nix/store/${H}-linux-6.18/bzImage"; fi; }
      try() { shift; "$@"; }; mountpoint() { [[ ( "$*" == "-q ${M}" && -z "${NOT_MOUNTED:-}" ) || ( "$*" == "-q ${M}/nix" && -n "${NIX_ON:-}" ) ]]; }
      has_network() { [[ -z "${OFFLINE:-}" ]]; }; same_device() { [[ "$1" == "$2" ]]; }; ROOT_PARTITION=/dev/x2
      findmnt() { case "$*" in *TARGET*) echo "${M}"; [[ -z "${BELOW:-}" ]] || echo "${M}/nix/backup" ;; *SOURCE*) echo "${NIX_ON:-}[/@nix]" ;; esac; }
      run_nixos_install ) >/dev/null 2>&1 || echo "CODE $?" >> "${T}/calls"
    sed "s|${M}|T|g" "${T}/calls" | paste -sd'|'
}
VERIFY="nix-store --store T --verify --check-contents --repair"

echo "=== --resume from another medium (nixos#7) ==="
# _medium <stateVersion on the disk> <release of the medium, empty: it does not say>
_medium() {
    _fresh; mkdir -p "${M}/etc/nixos"; if [[ -n "$1" ]]; then printf '{\n  # system.stateVersion = "99.05";\n  system.stateVersion = "%s";\n}\n' "$1" > "${M}/etc/nixos/configuration.nix"; fi
    ( R="$2"; nixpkgs_release() { [[ -n "${R}" ]] && echo "${R}"; }; _install true ) | grep -oE 'nixos-install|CODE 1' || true
}
assert_eq "the one it was started with, or a newer one: goes on" "nixos-install nixos-install nixos-install" "$(_medium 27.05 27.05) $(_medium 26.11 27.05) $(_medium 24.11 27.05)"
# The services would take the data they set up now for data of the newer release
assert_eq "an older one: stop before anything is installed" "CODE 1 CODE 1" "$(_medium 27.05 26.11) $(_medium 27.05 "")"
assert_eq "…and the file stays as it is" "1" "$(grep -c '^  system.stateVersion = "27.05";' "${M}/etc/nixos/configuration.nix")"
assert_eq "no version in the file: nothing to compare" "nixos-install" "$(_medium "" 26.11)"

# Installed again after new answers in the wizard. "continue" after an error sets the
# checkpoint, and with the mark of the first time --resume would take it for done.
_skipped() { ( _fresh; mkdir -p "${M}/etc"; touch "${M}/etc/NIXOS"; nixpkgs_release() { echo 27.05; }; _repair_interrupted_store() { :; }; _mend_kernels() { :; }; nixos-install() { return 1; }; try() { shift; "$@" || true; }
    run_nixos_install >/dev/null 2>&1; if [[ -e "${M}/etc/NIXOS" ]]; then echo "marked"; else echo "not marked"; fi ); }
assert_eq "a second nixos-install that was skipped leaves no mark of the first" "not marked" "$(_skipped)"

echo "=== The store ==="
_fresh
assert_eq "an interrupted one is checked and repaired first" "${VERIFY}|nixos-install, store: 1 and database" "$(_install true)"
_fresh
assert_eq "it cannot be repaired: all of it again, not half a system" "${VERIFY}|nixos-install, store: 0" "$(_install false)"
mkdir -p "${T}/new"
assert_eq "…with @nix on the same disk" "${VERIFY}|nixos-install, store: 0" "$(_fresh; NIX_ON=/dev/x2 _install false)"
assert_eq "…not when /nix is on another disk" "${VERIFY}|CODE 1" "$(_fresh; NIX_ON=/dev/y1 _install false)"
assert_eq "…nor when something is mounted in there" "${VERIFY}|CODE 1" "$(_fresh; BELOW=1 _install false)"
assert_eq "…nor without a network, it could not be downloaded again" "${VERIFY}|CODE 1" "$(_fresh; OFFLINE=1 _install false)"
assert_eq "…and all of it is still there" "1" "$(ls "${M}/nix/store" | wc -l | tr -d ' ')"
_fresh; rm "${M}${NEW_STORE_ON_TARGET}"
assert_eq "a store kept from an earlier NixOS is never emptied" "${VERIFY}|nixos-install, store: 1 and database" "$(_KEEP_DISK=1 _install false)"
assert_eq "…what is left to do is said at the end" "Repairing the Nix store" "$(cut -f2 "${SKIPPED_LOG}")"
echo "something else" >> "${SKIPPED_LOG}"; _KEEP_DISK=1 _install false >/dev/null
assert_eq "…once, however often it is tried" "1" "$(grep -c 'Repairing the Nix store' "${SKIPPED_LOG}")"
_KEEP_DISK=1 _install true >/dev/null
assert_eq "…and no more when it could be repaired after all" "something else" "$(cat "${SKIPPED_LOG}")"
assert_eq "…and when nothing was interrupted it is not even read" "nixos-install, store: 1 and database" "$(_install false)"
assert_eq "a new installation has nothing to check" "nixos-install, store: 0" "$(M="${T}/new" MOUNTPOINT="${T}/new" _install true)"
assert_eq "…and marks the store it begins as its own" "yes" "$([[ -e "${T}/new${NEW_STORE_ON_TARGET}" ]] && echo yes || echo no)"
_fresh
assert_eq "nothing is mounted there: the store of the live system is not ours" "nixos-install, store: 1 and database" "$(NOT_MOUNTED=1 _install false)"

echo "=== Copies of the password hashes ==="
_fresh; mkdir -p "${M}/etc"; touch "${M}"/etc/{shadow.ciomTZntL,.tempAbC12,shadow+,passwd.lock,passwd.812,passwd.20261230,shadow.1.bak,passwd,passwd-,shadow,.temp,.updated}
ROOT_PASSWORD_SET=no USERNAME="" set_nixos_passwords >/dev/null 2>&1
assert_eq "of an interrupted passwd or activation: gone, nothing else is" ".temp .updated passwd passwd- passwd.20261230 shadow shadow.1.bak" "$(ls -A "${M}/etc" | LC_ALL=C sort | paste -sd' ' -)"

echo "=== Kernels on the ESP ==="
# GRUB of NixOS copies a kernel only when there is no file by that name
_kernels() { local f; for f in "${M}"/boot/kernels/*; do printf '%s=%s ' "$(basename "${f}" | cut -c1-2,33-)" "$(cat "${f}")"; done; }
_fresh; : > "${M}/boot/kernels/${H}-linux-6.18-bzImage"; _install true >/dev/null
assert_eq "an empty one is copied again from the store" "s8-linux-6.18-bzImage=kernel " "$(_kernels)"
_fresh; echo other > "${M}/boot/kernels/${O}-linux-6.12-bzImage"; _install true >/dev/null
assert_eq "one of another NixOS on this ESP is not touched" "zz-linux-6.12-bzImage=other " "$(_kernels)"
# Both empty: compared before the store was emptied they looked the same, and the empty one stayed
_fresh; : > "${M}/boot/kernels/${H}-linux-6.18-bzImage"; chmod -R u+w "${M}/nix"; : > "${M}/nix/store/${H}-linux-6.18/bzImage"; _install false >/dev/null
assert_eq "the one in the store was empty as well" "s8-linux-6.18-bzImage=kernel " "$(_kernels)"
# The same kernel can be in use by another NixOS on this ESP
_fresh; echo kernel > "${M}/boot/kernels/${H}-linux-6.18-bzImage"; chmod -R u+w "${M}/nix"; : > "${M}/nix/store/${H}-linux-6.18/bzImage"; OFFLINE=1 _install false >/dev/null
assert_eq "only ours in the store is damaged, and the installation stops: the good one stays" "s8-linux-6.18-bzImage=kernel " "$(_kernels)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
