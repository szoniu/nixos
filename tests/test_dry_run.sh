#!/usr/bin/env bash
# tests/test_dry_run.sh — --dry-run goes through every layout of the disk to the end, and changes nothing
#
# The real install.sh, without a terminal. Every program that changes a disk or a system is
# replaced by one that writes down that it was called; the disk does not exist.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

mkdir "${T}/bin"
for tool in sfdisk sgdisk parted partprobe wipefs mkfs.ext4 mkfs.xfs mkfs.btrfs mkfs.vfat mkswap swapon swapoff cryptsetup \
            mount umount chroot nix nix-env nix-store nixos-install nixos-enter nixos-generate-config efibootmgr grub-install update-grub bootctl \
            resize2fs ntfsresize btrfs useradd chpasswd hwclock reboot; do
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "${tool}" "${T}" > "${T}/bin/${tool}"; chmod +x "${T}/bin/${tool}"
done

# _dry <name> [NAME=value...] — one run in a directory of its own; says how it ended
_dry() {
    local d="${T}/$1" v rc=0; shift
    mkdir -p "${d}/tmp"
    { printf "%s='%s'\n" TARGET_DISK /dev/zz SWAP_TYPE zram HOSTNAME box TIMEZONE Europe/Warsaw LOCALE pl_PL.UTF-8 KEYMAP pl KERNEL_PACKAGE default \
          GPU_VENDOR intel DESKTOP_TYPE kde ENCRYPTION none USERNAME jan ROOT_PASSWORD_HASH x USER_PASSWORD_HASH x FILESYSTEM ext4
      for v in "$@"; do printf "%s='%s'\n" "${v%%=*}" "${v#*=}"; done; } > "${d}/config"
    cp "${d}/config" "${d}/before"
    # A session of its own has no terminal, whoever runs the test, nor a type of one
    PATH="${T}/bin:${PATH}" TERM=dumb TMPDIR="${d}/tmp" LOG_FILE="${d}/run.log" \
        setsid -w timeout 60 bash "${SCRIPT_DIR}/install.sh" --dry-run --install --config "${d}/config" --non-interactive < /dev/null > "${d}/said" 2>&1 || rc=$?
    echo "${rc} $(grep -c 'Checkpoint set: finalize' "${d}/said") $([[ "$(cat "${d}/config")" == "$(cat "${d}/before")" ]] && echo same || echo changed) $(find "${d}/tmp" -mindepth 1 | wc -l | tr -d ' ')"
}
DUAL=(PARTITION_SCHEME=dual-boot ESP_PARTITION=/dev/zz1 ESP_REUSE=yes)
# Side by side, each takes a few seconds
_start() { ( _dry "$@" > "${T}/$1.result" ) & }
_start ext4
_start btrfs FILESYSTEM=btrfs
_start xfs FILESYSTEM=xfs SWAP_TYPE=partition SWAP_SIZE_MIB=2048
_start gnome DESKTOP_TYPE=gnome SWAP_TYPE=file SWAP_SIZE_MIB=2048
wait
_start luks ENCRYPTION=luks
_start luks-btrfs ENCRYPTION=luks FILESYSTEM=btrfs
_start dual "${DUAL[@]}"
_start dual-luks "${DUAL[@]}" ENCRYPTION=luks FILESYSTEM=xfs
wait
_start dual-existing "${DUAL[@]}" ROOT_PARTITION=/dev/zz3 FILESYSTEM=btrfs
_start dual-shrink "${DUAL[@]}" SHRINK_PARTITION=/dev/zz2 SHRINK_PARTITION_FSTYPE=ntfs SHRINK_NEW_SIZE_MIB=40000
wait

for name in ext4 btrfs xfs gnome luks luks-btrfs dual dual-luks dual-existing dual-shrink; do
    assert_eq "${name}: to the last phase, the config as it was, nothing left behind" "0 1 same 0" "$(cat "${T}/${name}.result")"
done
assert_eq "no program that changes anything was called" "" "$(grep -v -- "--version$" "${T}/calls" 2>/dev/null | sort -u)"
assert_eq "nobody says that a system was installed" 0 "$(cat "${T}"/*/said | grep -ci 'successfully installed\|installed successfully\|Installed gum')"
assert_eq "…the last message is that it was a dry run" 1 "$(grep -c 'Dry Run Finished' "${T}/ext4/said")"

# A message counts as read there and a menu as "back": it went round between two screens for ever
rc=0; mkdir "${T}/wizard"
TMPDIR="${T}/wizard" LOG_FILE="${T}/wizard.log" setsid -w timeout 10 bash "${SCRIPT_DIR}/install.sh" --dry-run < /dev/null > "${T}/wizard.said" 2>&1 || rc=$?
assert_eq "the wizard without a terminal: stops and says why" "1 1" "${rc} $(grep -c 'The wizard needs a terminal' "${T}/wizard.said")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
