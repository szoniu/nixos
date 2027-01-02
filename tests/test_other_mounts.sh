#!/usr/bin/env bash
# tests/test_other_mounts.sh — --resume mounts all the installation was begun with, not only the
# root and the ESP
#
# No disk is touched: mount is a stand-in.
set -euo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _NIXOS_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/log" DRY_RUN=0 NON_INTERACTIVE=1 CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" TMPDIR="${T}"
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

mountpoint() { grep -qxF -- "${*: -1}" "${T}/mounted" 2>/dev/null; }
mount() { [[ "$1" != --make* ]] || return 0; echo "$*" >> "${T}/args"; if [[ "${*: -2:1}" == "${BROKEN:-none}" ]]; then return 32; fi; echo "${*: -1}" >> "${T}/mounted"; echo "${*: -2:1}${*: -1}" | sed "s|${MOUNTPOINT}|:|; s|:\$|:/|" >> "${T}/did"; }
get_uuid() { case "$1" in /dev/zz1) echo ESP-1 ;; /dev/zz2) echo ROOT-2 ;; /dev/zz3) echo NIX-3 ;; /dev/yy1) echo HOME-4 ;; esac; }
lsblk() { case "$*" in *PATH,TYPE*) printf '%s part\n' /dev/zz1 /dev/zz2 ${NO_NIX:+/dev/none} ${NO_NIX:-/dev/zz3} /dev/yy1 ;; esac; }
NO_NIX=""

# What nixos-generate-config has written, read by the real function
mkdir -p "${T}/root/etc/nixos"
# _written <entry>... — "mount point|uuid|type"
_written() {
    { echo '{'; local e p u f; for e in "$@"; do IFS='|' read -r p u f <<< "${e}"; printf '  fileSystems."%s" =\n    { device = "%s";\n      fsType = "%s";\n    };\n' "${p}" "${u}" "${f}"; done; echo '  swapDevices = [ ];'; echo '}'; } > "${T}/root/etc/nixos/hardware-configuration.nix"
    RESUME_FSTAB=$(_installed_fstab "${T}/root")
}
_id=/dev/disk/by-uuid
# _mounts — what is mounted, in this order, or why it stops
_mounts() {
    rm -f "${T}/mounted" "${T}/did"; rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}"
    ( _KEEP_DISK="${KEEP-1}" ROOT_PARTITION=/dev/zz2 ESP_PARTITION=/dev/zz1 FILESYSTEM="${FS:-ext4}" ENCRYPTION=none SWAP_TYPE=none BTRFS_SUBVOLUMES=""; mount_filesystems >/dev/null 2>"${T}/why" && paste -sd' ' "${T}/did" ) || grep -o "'/[a-z]*' of this installation.*Nothing was installed" "${T}/why" | sed 's/ is on .*Nothing/ … Nothing/' | head -1
}

echo "=== A /nix on a partition of its own ==="
_written "/|${_id}/ROOT-2|ext4" "/nix|${_id}/NIX-3|ext4" "/boot|${_id}/ESP-1|vfat"
assert_eq "it is mounted again: without it the system was installed below it, and did not start" "/dev/zz2:/ /dev/zz1:/boot /dev/zz3:/nix" "$(_mounts)"
assert_eq "its disk is not connected: stop" "'/nix' of this installation … Nothing was installed" "$(NO_NIX=/dev/none _mounts)"
assert_eq "it cannot be mounted: stop" "'/nix' of this installation … Nothing was installed" "$(BROKEN=/dev/zz3 _mounts)"
assert_eq "a new installation knows nothing of it" "/dev/zz2:/ /dev/zz1:/boot" "$(KEEP=0 _mounts)"

echo "=== Others ==="
_written "/home/jan/docs|${_id}/NIX-3|ext4" "/|${_id}/ROOT-2|ext4" "/home|${_id}/HOME-4|xfs"
assert_eq "what lies above goes first" "/dev/zz2:/ /dev/zz1:/boot /dev/yy1:/home /dev/zz3:/home/jan/docs" "$(_mounts)"
_written "/|${_id}/ROOT-2|btrfs" "/old|${_id}/ROOT-2|btrfs" "/tmp|tmpfs|tmpfs" "/../etc|${_id}/NIX-3|ext4"
assert_eq "a subvolume of the root was left out on purpose, tmpfs is no disk, and nothing leads out of the new system" "/dev/zz2:/ /dev/zz1:/boot" "$(FS=ext4 _mounts)"


echo "=== The list comes from a disk that can be anybody's ==="
_written "/|${_id}/ROOT-2|ext4" "/nix|${_id}/NIX-3|ext4"
: > "${T}/args"; RESUME_FSTAB=$'UUID=ROOT-2 / ext4 defaults 0 0\nUUID=NIX-3 /nix btrfs subvol=@nix,bind,X-mount.mkdir,loop 0 0'; _mounts >/dev/null
assert_eq "of the options only the subvolume is taken" "-o subvol=@nix /dev/zz3 ${MOUNTPOINT}/nix" "$(grep zz3 "${T}/args")"
RESUME_FSTAB=$'UUID=ROOT-2 / ext4 defaults 0 0\nUUID=NIX-3 /nix btrfs noatime,subvolid=257 0 0'; : > "${T}/args"; _mounts >/dev/null
assert_eq "…also by its number" "-o subvolid=257 /dev/zz3 ${MOUNTPOINT}/nix" "$(grep zz3 "${T}/args")"
RESUME_FSTAB=$'UUID=ROOT-2 / ext4 defaults 0 0\n/dev/../etc/passwd /nix ext4 defaults 0 0'
assert_eq "a path that is no disk" "'/nix' of this installation … Nothing was installed" "$(_mounts)"
RESUME_FSTAB=$'UUID=ROOT-2 / ext4 defaults 0 0\nUUID=NIX-3 /etc ext4 defaults 0 0\nUUID=NIX-3 /run/x ext4 defaults 0 0'
assert_eq "not over /etc or /run" "/dev/zz2:/ /dev/zz1:/boot" "$(_mounts)"
# _linked — /nix of the new system is a link that leads out of it
RESUME_FSTAB=$'UUID=ROOT-2 / ext4 defaults 0 0\nUUID=NIX-3 /nix ext4 defaults 0 0'
_linked() { ( eval "$(declare -f mount | sed '1s/mount/_plain_mount/')"; mount() { _plain_mount "$@"; [[ "${*: -1}" != "${MOUNTPOINT}" ]] || ln -sfn "${T}/live" "${MOUNTPOINT}/nix"; }; mkdir -p "${T}/live"; _mounts ); }
assert_eq "a link that leads out of the new system" "'/nix' of this installation … Nothing was installed" "$(_linked)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
