#!/usr/bin/env bash
# tests/test_unknown_contents.sh — What nobody has looked into is formatted only after ERASE,
# and a disk without a partition table has no free space on it
#
# No disk is touched: the list of partitions is made up, the disks are files.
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
source "${TUI_DIR}/disk_select.sh"; source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# LIST is what the kernel and blkid know: "path type fstype", one per line
lsblk() {
    case "$*" in
        *PARTTYPE*) ;;
        *TYPE,FSTYPE*) printf '%s\n' "${LIST}" ;;
        *NAME,SIZE,FSTYPE,LABEL*) printf '%s\n' "${LIST}" | awk '{ sub("/dev/", "", $1); print $1, "200G", $3 }' ;;
        *PATH,FSTYPE*|*NAME,FSTYPE*) printf '%s\n' "${LIST}" | awk '{ print $1, $3 }' ;;
        *) printf '%s\n' "${LIST}" | awk '{ print $1 }' | grep -xF -- "${*: -1}" || true ;;
    esac
}

echo "=== It is formatted only after ERASE ==="
# _list <fstype> — what has to be confirmed with ERASE, and what the list says about it
_list() { ( LIST=$'/dev/zz disk\n/dev/zz1 part vfat\n/dev/zz2 part '"$1"; declare -gA DETECTED_OSES=()
    _get_partition_info_for_dialog /dev/zz /dev/zz1 2>/dev/null; echo "${DANGEROUS_PARTITIONS[/dev/zz2]:-nothing to ask}" ); }
_pool="part of a RAID or a storage pool, possibly with data on other disks"
assert_eq "a part of a RAID" "${_pool}" "$(_list linux_raid_member)"
assert_eq "…of one the firmware makes" "${_pool}" "$(_list isw_raid_member)"
assert_eq "…of a ZFS pool" "${_pool}" "$(_list zfs_member)"
assert_eq "…bcache" "${_pool}" "$(_list bcache)"
assert_eq "bcachefs, and whatever comes after it" "contents unknown, possibly a whole system" "$(_list bcachefs)"
assert_eq "macOS" "macOS" "$(_list apfs)"
assert_eq "the swap of a hibernated system" "the session of a hibernated system" "$(_list swsuspend)"
assert_eq "LUKS, as before" "encrypted data, possibly a whole system" "$(_list crypto_LUKS)"
for _type in "" ext4 xfs btrfs ntfs vfat swap; do assert_eq "'${_type}': looked into, or no system" "nothing to ask" "$(_list "${_type}")"; done
# What the list leaves out has to be looked into by somebody
_looks() { ( LIST="/dev/zz2 part $1"; ESP_PARTITIONS=(); _detect_linux_on_partition() { echo "$2" >&3; }; _detect_ntfs_on_partition() { echo ntfs >&3; }
    _is_bitlocker() { return 1; }; detect_installed_oses 3>&1 >/dev/null 2>&1 ) | sort -u; }
for _type in ext2 ext3 ext4 xfs btrfs ntfs; do assert_eq "${_type} is looked into" "${_type}" "$(_looks "${_type}")"; done

echo "=== A system that lies deeper than others ==="
# Silverblue, Kinoite, Bazzite, CoreOS: on the partition are only boot and ostree
# _deep <os-release, from the top of the partition> — what is found there
_deep() { ( LIST="/dev/zz2 part ${FS:-ext4}"; ESP_PARTITIONS=(); WHAT="$1"; findmnt() { return 1; }; _is_bitlocker() { return 1; }; journal_is_empty() { return 0; }; _journal_replayed() { return 1; }; btrfs() { :; }
    mount_untouched() { mkdir -p "$3/${WHAT%/*}"; if [[ -n "${NAMED:-}" ]]; then echo "PRETTY_NAME=\"${NAMED}\"" > "$3/${WHAT}"; fi; }; release_untouched() { rm -rf "${1:?}"/*; }
    detect_installed_oses >/dev/null 2>&1; echo "${DETECTED_OSES[/dev/zz2]:-nothing} linux=${LINUX_DETECTED}" ); }
assert_eq "ostree on ext4" "Bazzite linux=1" "$(NAMED=Bazzite _deep ostree/deploy/default/deploy/0a1b.0/etc/os-release)"
assert_eq "…on btrfs, in the subvolume root" "Fedora Linux 45 (Silverblue) linux=1" "$(FS=btrfs NAMED="Fedora Linux 45 (Silverblue)" _deep root/ostree/deploy/fedora/deploy/0a1b.0/etc/os-release)"
assert_eq "…nothing in it says what it is" "Unknown Linux distribution linux=1" "$(_deep ostree/deploy/default/deploy/0a1b.0/usr/x)"
assert_eq "files of somebody: no system" "nothing linux=0" "$(NAMED=x _deep photos/2026/01/02/03/etc/notes)"

echo "=== --install with a file asks too ==="
# _said <scheme> <root in the file> <lines>
_said() { ( LIST="$3" PARTITION_SCHEME="$1" TARGET_DISK=/dev/zz ROOT_PARTITION="$2"; mount_untouched() { return 32; }; findmnt() { return 1; }; _finished_systems 2>/dev/null ); }
assert_eq "bcache" "/dev/zz2: bcache, a system in it cannot be seen" "$(_said auto "" $'/dev/zz disk\n/dev/zz2 part bcache')"
assert_eq "bcachefs" "/dev/zz2: bcachefs, a system in it cannot be seen" "$(_said dual-boot /dev/zz2 '/dev/zz2 part bcachefs')"

echo "=== A disk that is one filesystem, without a partition table ==="
if ! PATH="${PATH}:/usr/sbin:/sbin" command -v mkfs.vfat >/dev/null; then
    echo "  SKIP: no mkfs.vfat here"
else
    PATH="${PATH}:/usr/sbin:/sbin"
    DISK="${T}/stick"; truncate -s 20G "${DISK}"; mkfs.vfat -F 32 -I "${DISK}" >/dev/null 2>&1
    before=$(head -c 4M "${DISK}" | cksum)
    assert_eq "to sfdisk it is a table with nothing in it: this is why somebody has to ask" "dos" "$(sfdisk --dump "${DISK}" 2>/dev/null | sed -n 's/^label: //p')"
    # _plan <root> — what is planned for it
    _plan() { ( LIST="${DISK} disk vfat" TARGET_DISK="${DISK}" PARTITION_SCHEME=dual-boot ESP_PARTITION=/dev/zz1 FILESYSTEM=ext4 ROOT_PARTITION="$1"
        disk_plan_dualboot >/dev/null 2>"${T}/why" || exit 1; echo "${DISK_ACTIONS[*]}" ) || grep -o 'no free space on it. Nothing has been changed' "${T}/why"; }
    assert_eq "no partition is put over the files" "no free space on it. Nothing has been changed" "$(_plan "")"
    assert_eq "…and the disk is as it was" "${before}" "$(head -c 4M "${DISK}" | cksum)"
    # _wizard <disk> — the windows of the screen that asks for the disk
    _wizard() { ( AVAILABLE_DISKS=("zz|20G|Stick|usb") ESP_PARTITIONS=(/dev/zy1) WINDOWS_DETECTED=0 LINUX_DETECTED=1 WINDOWS_ESP="" RESUME_FOUND_PARTITION=""; declare -gA DETECTED_OSES=(); LIST="$1 disk"
        dialog_menu() { case "$1" in *"Target Disk"*) echo "${DISK_CHOSEN}" ;; *Scheme*) echo dual-boot ;; *ESP*) echo /dev/zy1 ;; *) return 1 ;; esac; }
        dialog_msgbox() { echo "$1" >&3; }; dialog_yesno() { return 1; }; disk_get_free_space_mib() { echo 99999; }; _shrink_wizard() { return 1; }
        rc=0; DISK_CHOSEN="$1"; screen_disk_select 3>&1 >/dev/null 2>&1 || rc=$?; echo "rc=${rc}" ) | paste -sd' ' -; }
    assert_eq "the wizard says so and goes back" "No Partition Table rc=${TUI_BACK}" "$(_wizard "${DISK}")"
    : > "${T}/parts"; truncate -s 20G "${T}/parts"; printf 'label: gpt\n,1G\n' | sfdisk -q "${T}/parts" >/dev/null 2>&1
    assert_eq "a disk with a table: on to the next question" "rc=${TUI_NEXT}" "$(_wizard "${T}/parts")"
    # Once written with the image of a live medium, and divided since: the old signature stays
    printf '\001CD001\001' | dd of="${T}/parts" bs=1 seek=32768 conv=notrunc 2>/dev/null
    assert_eq "…also with the signature of an ISO left on it" "iso9660 rc=${TUI_NEXT}" "$(fstype_on "${T}/parts") $(_wizard "${T}/parts")"
    DISK="${T}/parts"; assert_eq "…and there a partition is added" "Create root partition in free space" "$(_plan "" | grep -o 'Create root partition in free space')"
fi

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
