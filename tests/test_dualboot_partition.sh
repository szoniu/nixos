#!/usr/bin/env bash
# tests/test_dualboot_partition.sh — dual-boot formats only the partition it created
#
# Runs the real disk_execute_plan and the real sfdisk, but on an image FILE.
# Everything else that writes is a stub that only records its arguments, so no
# block device is ever touched.
set -euo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

export _NIXOS_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export TUI_DIR="${SCRIPT_DIR}/tui"
export LOG_FILE="${TEST_TMPDIR}/test.log"
export DRY_RUN=1
export NON_INTERACTIVE=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"
source "${TUI_DIR}/disk_select.sh"
# Not /dev/mapper: this machine may have a cryptroot of its own
MAPPER_DIR="${TEST_TMPDIR}/mapper"; mkdir -p "${MAPPER_DIR}" "${TEST_TMPDIR}/busy"; : > "${TEST_TMPDIR}/busy/${LUKS_NAME}"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

SFDISK="$(PATH="${PATH}:/usr/sbin:/sbin" command -v sfdisk || true)"
if [[ -z "${SFDISK}" ]]; then
    echo "  FAIL: sfdisk (util-linux) is required by this test"
    exit 1
fi

# --- Stubs ------------------------------------------------------------------

# Destructive commands run as `bash -c "<cmd>"`, so they have to be shadowed
# through PATH — shell functions would not reach them.
STUBS="${TEST_TMPDIR}/bin"
DONE="${TEST_TMPDIR}/done"
mkdir -p "${STUBS}"
for _cmd in mkfs.ext4 mkfs.btrfs mkfs.xfs mkfs.vfat mkswap cryptsetup partprobe udevadm e2fsck resize2fs; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\n' "${_cmd}" "${DONE}" > "${STUBS}/${_cmd}"
done
printf '[ -z "$RESIZE_FAILS" ] || exit 1\n' >> "${STUBS}/resize2fs"
printf 'exit "${E2FSCK_SAYS:-0}"\n' >> "${STUBS}/e2fsck"
printf '[ -z "$MKFS_FAILS" ] || exit 1\n' >> "${STUBS}/mkfs.ext4"
# Smaller after resize2fs, unless a scenario says that it did less than it was asked for
printf '#!/bin/sh\necho "Block count:              ${EXT4_BLOCKS:-7680000}"\necho "Block size:               4096"\n' > "${STUBS}/dumpe2fs"
# Says no to a size in its trial run when a scenario wants that
cat > "${STUBS}/ntfsresize" <<STUB
#!/bin/sh
echo "ntfsresize \$*" >> "${DONE}"
case "\$*" in
    *--info*)      echo "Current volume size: \${NTFS_BYTES:-30000000000} bytes (30000 MB)" ;;
    *--no-action*) [ -z "\$NTFS_REFUSES" ] || exit 1 ;;
esac
STUB
chmod +x "${STUBS}/ntfsresize"
# A btrfs on two disks, this partition being the second device of it
cat > "${STUBS}/btrfs" <<STUB
#!/bin/sh
case "\$*" in
    "filesystem show"*) printf 'Label: none  uuid: 1\n\tTotal devices 2 FS bytes used 1\n\tdevid    1 size 99999997952 used 1 path /dev/elsewhere1\n\tdevid    2 size %s used 1 path %s\n' "\${BTRFS_BYTES:-31457280000}" "${TEST_TMPDIR}/dysk3" ;;
    "filesystem resize"*) echo "btrfs \$3" >> "${DONE}" ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' | tee "${STUBS}/mount" > "${STUBS}/umount"
# The kernel learns the new table from partprobe — unless a scenario says that
# something keeps the disk busy.
export SYSFS_BLOCK="${TEST_TMPDIR}/sys"
cat > "${STUBS}/partprobe" <<STUB
#!/usr/bin/env bash
[[ -z "\${KERNEL_BUSY:-}" ]] || exit 1
rm -rf "${SYSFS_BLOCK}"
echo "\$(basename "\$0")" >> "${TEST_TMPDIR}/reread"
"${SFDISK}" --dump "\${!#}" | sed -n 's|^\([^ ]*\) *: *start= *\([0-9]*\), *size= *\([0-9]*\).*|\1 \2 \3|p' | \
while read -r part start size; do
    mkdir -p "${SYSFS_BLOCK}/\${part##*/}"
    echo "\${start}" > "${SYSFS_BLOCK}/\${part##*/}/start"
    echo "\${size}" > "${SYSFS_BLOCK}/\${part##*/}/size"
done
STUB
# partx does the same, for the case when partprobe refuses because the ESP is mounted
sed 's|^\[\[ -z.*|[[ -z "\${KERNEL_BUSY:-}" ]] \|\| exit 1|' "${STUBS}/partprobe" > "${STUBS}/partx"
sed -i 's|^\[\[ -z.*|[[ -z "\${KERNEL_BUSY:-}\${ESP_MOUNTED:-}" ]] \|\| exit 1|' "${STUBS}/partprobe"
printf '#!/bin/sh\n[ "$1" = --getss ] && { echo 512; exit 0; }\ncase "$1" in --getro) echo 0; exit 0 ;; --setro|--setrw) exit 0 ;; esac\n[ -z "${KERNEL_BUSY:-}${ESP_MOUNTED:-}" ] || { echo "blockdev: ioctl error on BLKRRPART: Device or resource busy" >&2; exit 1; }\n' > "${STUBS}/blockdev"
# sfdisk is real unless a scenario asks for a failure
cat > "${STUBS}/sfdisk" <<STUB
#!/usr/bin/env bash
case "\${SFDISK_MODE:-real} \$*" in
    "unreadable "*--dump*) exit 1 ;;
    "nothing "*--append*)  cat >/dev/null; exit 0 ;;
    "two "*--append*)      printf 'size=12GiB\nsize=12GiB\n' | "${SFDISK}" -q --append --force --no-reread "\${!#}"; exit ;;
esac
exec "${SFDISK}" "\$@"
STUB
chmod +x "${STUBS}"/*
export PATH="${STUBS}:${PATH}"

cleanup_target_disk() { : > "${TEST_TMPDIR}/let-go"; }
wait_for_block_device() { return 0; }
sleep() { :; }
disk_get_partition_used_mib() { echo "${USED_MIB:-1000}"; }
# A stale signature left in the freed space; must not decide anything
# The old header is on a partition: the disk has a table
blkid() { [[ -n "${STALE_SIGNATURE:-}" && "${*: -1}" != "${TARGET_DISK}" ]] && echo "${STALE_SIGNATURE}"; return 0; }
# The kernel's view. udev re-reads the table on its own, and for a moment some
# partitions are missing: the first list here lacks the last one.
lsblk() {
    if [[ "$1" == -nsrpo ]]; then echo "${TARGET_DISK} disk"; return 0; fi
    local table
    table="$("${SFDISK}" --dump "${TARGET_DISK}" \
        | awk -v i="${TARGET_DISK}" 'index($1, i) == 1 { print $1, "part" }')"
    if [[ -e "${TEST_TMPDIR}/kernel-ready" ]]; then
        printf '%s\n' "${table}"
    else
        : > "${TEST_TMPDIR}/kernel-ready"
        sed '$d' <<< "${table}"
    fi
}

# _disk <layout> — a 60 GiB image:
#   hole    partitions 1, 2, 4, free space where 3 used to be
#   tight   the same, but the free space is only 1 GiB
#   holes   free areas of 8 and 6 GiB
#   dense   partitions 1, 2, free space after them
#   full    partitions 1, 3, no free space (3 is to be shrunk)
#   mbr     an MBR disk with free areas of 1, 2 and 38 GiB, in that order
#   mbr3    MBR, three primary partitions and an extended one with 24 GiB free inside;
#           more is free after it, but there is no place in the table
#   mbr4    MBR, four primary partitions
_disk() {
    _layout "$1"
    # What the kernel knows: the same
    rm -rf "${SYSFS_BLOCK}"; local part start size
    while read -r part start size; do
        mkdir -p "${SYSFS_BLOCK}/${part##*/}"; echo "${start}" > "${SYSFS_BLOCK}/${part##*/}/start"; echo "${size}" > "${SYSFS_BLOCK}/${part##*/}/size"
    done < <("${SFDISK}" --dump "${TARGET_DISK}" | sed -n 's|^\([^ ]*\) *: *start= *\([0-9]*\), *size= *\([0-9]*\).*|\1 \2 \3|p')
}
_layout() {
    TARGET_DISK="${TEST_TMPDIR}/dysk"
    rm -f "${TARGET_DISK}" "${TEST_TMPDIR}/kernel-ready"; truncate -s 60G "${TARGET_DISK}"
    if [[ "$1" == mbr ]]; then
        printf 'label: dos\nstart=1MiB, size=512MiB\nstart=1537MiB, size=10GiB\nstart=13825MiB, size=8GiB\n' | "${SFDISK}" -q "${TARGET_DISK}"
        return 0
    fi
    if [[ "$1" == mbr3 ]]; then
        printf 'label: dos\nstart=1MiB, size=512MiB\nsize=512MiB\nsize=512MiB\nsize=25001MiB, type=5\nsize=1GiB\n' | "${SFDISK}" -q "${TARGET_DISK}"
        return 0
    fi
    if [[ "$1" == mbr4 ]]; then
        printf 'label: dos\nstart=1MiB, size=512MiB\nsize=512MiB\nsize=512MiB\nsize=25GiB\n' | "${SFDISK}" -q "${TARGET_DISK}"
        return 0
    fi
    local layout='label: gpt\nstart=1MiB, size=512MiB, name=ESP\n' gone=""
    case "$1" in
        hole)  layout+='size=20GiB\nsize=15GiB, name=deleted\nsize=10GiB, name=someone-else\n'; gone=3 ;;
        tight) layout+='size=20GiB\nsize=1GiB, name=deleted\nname=someone-else\n'; gone=3 ;;
        holes) layout+='start=8705MiB, size=10GiB\nstart=25089MiB\n' ;;
        dense) layout+='size=20GiB\n' ;;
        full)  layout+='size=100MiB, name=deleted\nname=someone-else\n'; gone=2 ;;
    esac
    printf '%b' "${layout}" | "${SFDISK}" -q "${TARGET_DISK}"
    if [[ -n "${gone}" ]]; then "${SFDISK}" -q --delete "${TARGET_DISK}" "${gone}"; fi
}

# _run <layout> — real plan and real execution in a subshell. Prints what was
# formatted (paths relative to the image), then the final ROOT_PARTITION.
_run() {
    : > "${DONE}"; rm -f "${TEST_TMPDIR}/let-go"
    (
        _disk "$1"
        rm -f "${TARGET_DISK}3"; if [[ -n "${BITLOCKER:-}" ]]; then printf 'xxx-FVE-FS-' > "${TARGET_DISK}3"; fi
        if [[ -n "${KERNEL_STALE:-}" ]]; then echo 4096 > "${SYSFS_BLOCK}/dysk3/start"; fi
        unset ROOT_PARTITION LUKS_PARTITION SWAP_PARTITION BOOT_PARTITION SHRINK_PARTITION
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" ESP_REUSE=yes
        FILESYSTEM="${FS:-ext4}" SWAP_TYPE=none DISK_ACTIONS=() DISK_STDIN=() DRY_RUN=0
        if [[ "$1" == full || -n "${SHRINK:-}" ]]; then
            SHRINK_PARTITION="${TARGET_DISK}${SHRINK:-3}" SHRINK_PARTITION_FSTYPE="${SHRINK_FS-ext4}" SHRINK_NEW_SIZE_MIB=30000
        fi
        ENCRYPTION=none; if [[ -n "${LUKS:-}" ]]; then ENCRYPTION=luks; fi
        if [[ -n "${BUSY:-}" ]]; then MAPPER_DIR="${TEST_TMPDIR}/busy"; fi
        disk_execute_plan > "${TEST_TMPDIR}/out" 2>&1
        echo "ROOT=${ROOT_PARTITION:-} LUKS=${LUKS_PARTITION:-}" >> "${DONE}"
    ) || echo "ABORTED" >> "${DONE}"
    sed "s|${TEST_TMPDIR}/||g" "${DONE}" | awk '
        /^mkfs/                 { print $1, $NF }
        /^cryptsetup/           { for (i = 3; i <= NF; i++) if ($i ~ /^dysk/) print $2, $i }
        /^ROOT=/ || /^ABORTED/  { print }' | paste -sd'|' -
}
# _refused <text> — did the last run say why, and is the table as it was?
_refused() {
    if grep -qF "$1" "${TEST_TMPDIR}/out"; then echo -n "said why"; else tail -3 "${TEST_TMPDIR}/out"; fi
    echo ", partitions: $("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | grep -c "^${TEST_TMPDIR}/dysk")"
}

# ---------------------------------------------------------------------------
echo "=== Dual-boot: a hole in the partition numbering ==="

# sfdisk --append reuses the first free NUMBER. With partitions 1, 2, 4 the new
# one is 3; "number of partitions + 1" and "last line of the dump" are both 4,
# which is somebody else's data.
assert_eq "partitions 1,2,4: only the new partition 3 is formatted" \
    "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(_run hole)"
assert_eq "same with btrfs" \
    "mkfs.btrfs dysk3|ROOT=dysk3 LUKS=" "$(FS=btrfs _run hole)"
assert_eq "partitions 1,2: the new partition is 3" \
    "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(_run dense)"
assert_eq "partition 3 shrunk first: the new partition is 2" \
    "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(_run full)"
assert_eq "and 3 has the requested size" "$(( 30000 * 2048 ))" \
    "$("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk3 :.*size= *\([0-9]*\).*|\1|p')"

# On an MBR disk sfdisk takes the first area that is free, not the largest, and it
# does not know the GPT type: the partition got type 0, "empty".
assert_eq "MBR: the largest free area, whichever comes first" "mkfs.ext4 dysk4|ROOT=dysk4 LUKS=" "$(_run mbr)"
assert_eq "... all of it, as a Linux partition" "start=22017MiB size=39423MiB type=83" \
    "$("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk4 : start= *\([0-9]*\), size= *\([0-9]*\), type=\(.*\)|\1 \2 \3|p' | awk '{ printf "start=%dMiB size=%dMiB type=%s", $1/2048, $2/2048, $3 }')"

assert_eq "MBR with four places taken: inside the extended partition" "mkfs.ext4 dysk6|ROOT=dysk6 LUKS=" "$(_run mbr3)"
assert_eq "... up to its very end, whatever the number of the last sector looks like" "3145729 54349824" \
    "$(_disk mbr3 >/dev/null; _mbr_room "${TARGET_DISK}" | awk '{ print $1 - 2047, $2 }')"
assert_eq "MBR with four places taken and no extended one: stop" "ABORTED" "$(_run mbr4)"
assert_eq "... before anything is changed" "said why, partitions: 4" "$(_refused "all four places taken")"
assert_eq "... also before shrinking for a partition with no place" "ABORTED" "$(SHRINK=4 _run mbr3)"
assert_eq "... with a reason" "said why, partitions: 5" "$(_refused "could not be used")"

assert_eq "a disk named by a link (/dev/disk/by-id): the same answers" "none inside" \
    "$(_link() { _disk "$1" >/dev/null; ln -sfn "${TARGET_DISK}" "${TEST_TMPDIR}/by-id"; _mbr_room "${TEST_TMPDIR}/by-id"; }; echo "$(_link mbr4) $([[ "$(_link mbr3)" =~ ^[0-9]+\ [0-9]+$ ]] && echo inside)")"

# 1 GiB + 100 sectors free from sector 100: what is left after aligning the start
assert_eq "free space is counted from the aligned start" "1 1023" \
    "$(sfdisk() { printf '%s\n' "Start End Sectors Size" "100 2097251 2097152 1G"; }; _largest_free_area /dev/x)"

# ---------------------------------------------------------------------------
echo "=== Dual-boot with LUKS: the container goes on the new partition ==="

_luks_ok="luksFormat dysk3|open dysk3|mkfs.ext4 /dev/mapper/cryptroot|ROOT=/dev/mapper/cryptroot LUKS=dysk3"
assert_eq "partitions 1,2,4: container on 3, mkfs inside it" "${_luks_ok}" "$(LUKS=1 _run hole)"
# The freed space can still hold the header of a deleted container. A partition
# created a moment ago has nothing worth opening.
assert_eq "an old LUKS header in the free space does not skip luksFormat" "${_luks_ok}" \
    "$(LUKS=1 STALE_SIGNATURE=crypto_LUKS _run hole)"
# The computer the installer runs on has a cryptroot already
assert_eq "the name is taken: abort, nothing formatted" "ABORTED" "$(BUSY=1 LUKS=1 _run hole)"
assert_eq "... with a reason, before changing the table" "said why, partitions: 3" "$(_refused "is in use by another disk")"
assert_eq "without encryption the name does not matter" \
    "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(BUSY=1 _run hole)"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: refuse before formatting when the result is unclear ==="

# The kernel stub first hides partition 4 and then shows it. Taken from the
# kernel instead of the disk, that would look like the newly created one.
assert_eq "sfdisk created nothing: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=nothing _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "found 0")"
assert_eq "two new partitions: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=two _run dense)"
assert_eq "... with a reason" "said why, partitions: 4" "$(_refused "found 2")"
assert_eq "free space below the minimum: abort before changing the table" "ABORTED" "$(_run tight)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "no partition has been created")"
assert_eq "two free areas do not add up: the larger one counts" "8192" \
    "$(_disk holes; DRY_RUN=0 disk_get_free_space_mib "${TARGET_DISK}")"
assert_eq "unreadable table: abort before changing it" "ABORTED" "$(SFDISK_MODE=unreadable _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "refusing to change it")"
assert_eq "unknown filesystem: abort before changing the table" "ABORTED" "$(FS=reiserfs _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "Unsupported FILESYSTEM")"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: the plan never names a guessed partition ==="

_plan() {
    (
        _disk hole
        unset ROOT_PARTITION SHRINK_PARTITION
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" FILESYSTEM=ext4
        disk_plan_dualboot >/dev/null 2>&1
        echo "actions=${#DISK_ACTIONS[@]} root=[${ROOT_PARTITION:-}]"
    )
}
assert_eq "only sfdisk is planned, the partition is still unknown" "actions=1 root=[]" "$(_plan)"

# ---------------------------------------------------------------------------
echo "=== Wizard: an earlier choice does not survive a second pass ==="

# Answers are read in order from the arguments. The first pass picks an existing
# partition with an OS on it and does NOT confirm with ERASE; the second pass
# asks for a new partition. The refused partition must not be formatted.
_wizard() {
    (
        ANSWERS="${TEST_TMPDIR}/answers"
        printf '%s\n' "$@" > "${ANSWERS}"
        _next() { head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { _next; }
        dialog_inputbox() { _next; }
        dialog_msgbox() { :; }
        dialog_yesno() { return 0; }
        _get_partition_info_for_dialog() {
            part_items=(/dev/dysk2 "windows"); declare -gA DANGEROUS_PARTITIONS=([/dev/dysk2]=Windows)
        }
        disk_get_free_space_mib() { echo "${FREE:-999999}"; }
        _shrink_wizard() { return 1; }
        AVAILABLE_DISKS=("dysk|60G|test|sata") ESP_PARTITIONS=(/dev/dysk1)
        WINDOWS_DETECTED=1 WINDOWS_ESP=/dev/dysk1
        # Left over from an earlier pass over another disk
        LUKS_PARTITION=/dev/other8 SWAP_PARTITION=/dev/other9
        SHRINK_PARTITION=/dev/other7 SHRINK_PARTITION_FSTYPE=ntfs SHRINK_NEW_SIZE_MIB=100
        # The disk under a partition
        lsblk() { if [[ "$1" == -nsrpo ]]; then echo "$(_partition_to_disk "${*: -1}") disk"; fi; }
        screen_disk_select >/dev/null 2>&1 || true
        rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
        left=""
        for var in ROOT_PARTITION LUKS_PARTITION SWAP_PARTITION SHRINK_PARTITION SHRINK_PARTITION_FSTYPE \
                   SHRINK_NEW_SIZE_MIB; do
            left+="${!var:+ ${var}=${!var}}"
        done
        echo "rc=${rc}${left}"
    )
}
assert_eq "ERASE refused, then 'new': nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot new)"
assert_eq "an existing partition confirmed with ERASE is kept" "rc=0 ROOT_PARTITION=/dev/dysk2" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot existing /dev/dysk2 ERASE)"
assert_eq "dual-boot, then the whole disk: nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 ERASE /dev/dysk auto ERASE)"

echo ""
echo "=== Shrinking that did not work ends the run (void#47) ==="
# The entry in the table is cut after the filesystem. Cut alone, it ends in the middle of
# somebody else's data, so "continue" is not offered and typed all the same it is no answer.
_sizes() { "${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's/.*size= *\([0-9]*\),.*/\1/p' | paste -sd' ' -; }
_failing() {
    MENU="${TEST_TMPDIR}/menu"; : > "${MENU}"
    dialog_menu() { shift; printf '%s ' "$@" >> "${MENU}"; echo >> "${MENU}"; if [[ $(wc -l < "${MENU}") -lt 2 ]]; then echo continue; else echo abort; fi; }
    DIALOG_CMD=true NON_INTERACTIVE=0; export RESIZE_FAILS=1
    _run full
}
_disk full; _before=$(_sizes)
assert_eq "resize2fs failed: nothing is formatted" "ABORTED" "$(_failing)"
assert_eq "the table is as it was" "${_before}" "$(_sizes)"
assert_eq "the menu has no \"continue\", and asks again" "2 0" "$(wc -l < "${TEST_TMPDIR}/menu") $(grep -c 'continue' "${TEST_TMPDIR}/menu" || true)"
# The program works on what the kernel calls dysk3, sfdisk on entry 3 of the table. Changed by
# hand while the disk was busy, these are two places.
assert_eq "the kernel has an older table: stops" "ABORTED" "$(export KERNEL_STALE=1; _run full)"
assert_eq "nothing was run" "0" "$(grep -cE '^(resize2fs|e2fsck)' "${DONE}" || true)"
assert_eq "the table is as it was, and it says why" "${_before} 1" "$(_sizes) $(grep -c "older partition table.*Nothing has been changed" "${TEST_TMPDIR}/out" || true)"
assert_eq "…before anything on it has been unmounted" "no" "$([[ -e "${TEST_TMPDIR}/let-go" ]] && echo yes || echo no)"
# _extended <start of partition 2 in the kernel> <partition to shrink> — an MS-DOS table, 2 is the extended one
_extended() { (
    SYSFS_BLOCK="${TEST_TMPDIR}/ext"; rm -rf "${SYSFS_BLOCK}"; mkdir -p "${SYSFS_BLOCK}"/zz{1,2,5}
    echo 2048 > "${SYSFS_BLOCK}/zz1/start"; echo 1000 > "${SYSFS_BLOCK}/zz1/size"; echo "$1" > "${SYSFS_BLOCK}/zz2/start"; echo 2 > "${SYSFS_BLOCK}/zz2/size"
    echo 6144 > "${SYSFS_BLOCK}/zz5/start"; echo 2000 > "${SYSFS_BLOCK}/zz5/size"
    sfdisk() { printf '/dev/%s\n' 'zz1 : start= 2048, size= 1000, type=83' 'zz2 : start= 4096, size= 9000, type=5' 'zz5 : start= 6144, size= 2000, type=83'; }
    TARGET_DISK=/dev/zz SHRINK_PARTITION="/dev/$2"; if _kernel_sees_table; then echo same; else echo other; fi ); }
assert_eq "an extended partition: its size in the kernel says nothing, its start does" "same other" "$(_extended 4096 zz5) $(_extended 8192 zz5)"
assert_eq "…and it is never the one to shrink" "other" "$(_extended 4096 zz2)"
assert_eq "…also under the name of a link" "other" "$(ln -sfn /dev/zz2 "${TEST_TMPDIR}/zz-part2"; _extended 4096 "..${TEST_TMPDIR}/zz-part2")"
# Behind an NTFS there is a copy of its first sector, in the MiB that is kept for it
assert_eq "NTFS is as big as the partition will be: stops, the table is as it was" "ABORTED ${_before}" "$(export SHRINK_FS=ntfs NTFS_BYTES=$(( 30000 * 1048576 )) NON_INTERACTIVE=1; _run full) $(_sizes)"
# mount (util-linux 2.42) asks udev what is on a partition: right after mkfs it was "wrong fs type", 12 times out of 12
_run dense >/dev/null
assert_eq "udev is waited for after mkfs, before anything is mounted" "mkfs.ext4 udevadm" "$(grep -oE '^(mkfs\.ext4|udevadm settle)' "${DONE}" | cut -d' ' -f1 | tail -2 | paste -sd' ' -)"
# Refused while it is planned, so nothing has run
_says() { echo "$(_sizes) $(grep -cE '^(resize2fs|e2fsck|btrfs|ntfsresize)' "${DONE}" || true) $(grep -c "Refusing to shrink.*$1.*Nothing has been changed" "${TEST_TMPDIR}/out" || true)"; }
assert_eq "BitLocker, whatever the configuration calls it: stops" "ABORTED" "$(export BITLOCKER=1 SHRINK_FS=ntfs; _run full)"
assert_eq "nothing was run, and it says why" "${_before} 0 1" "$(_says BitLocker)"
assert_eq "less than what is used and 1 GiB: stops" "ABORTED" "$(export USED_MIB=28977; _run full)"
assert_eq "nothing was run, and it says why" "${_before} 0 1" "$(_says "used space 28977 MiB")"
assert_eq "exactly that much is enough" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(export USED_MIB=28976; _run full)"
assert_eq "NTFS: first a trial, then the size, then it is read back" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS= trial real info" \
    "$(export SHRINK_FS=ntfs; _run full) $(sed -n 's/^ntfsresize .*--info.*/info/p; s/^ntfsresize --no-action .*/trial/p; s/^ntfsresize --force --size.*/real/p' "${DONE}" | paste -sd' ' -)"
# An M of ntfsresize is a million bytes, so close to what is used the wizard said yes and it said no.
# One MiB less than the partition, for the copy of the boot sector behind the filesystem.
assert_eq "both times the size in bytes, 1 MiB less than the partition" "--size 31456231424" "$( (export SHRINK_FS=ntfs; _run full) >/dev/null; grep -o -- '--size [^ ]*' "${DONE}" | sort -u | paste -sd' ' -)"
assert_eq "the trial says no: stops before the size is changed" "ABORTED 0" "$(export SHRINK_FS=ntfs NTFS_REFUSES=1; _run full) $(grep -c '^ntfsresize --force --size' "${DONE}" || true)"
assert_eq "and the table is as it was" "${_before}" "$(_sizes)"
assert_eq "a disk named by a link (/dev/disk/by-id) is the same disk" "0" "$( (_disk full; ln -sfn "${TARGET_DISK}" "${TEST_TMPDIR}/by-id"; TARGET_DISK="${TEST_TMPDIR}/by-id"; _kernel_sees_table) >/dev/null 2>&1; echo $?)"
# Anything else may have been done by hand in the shell of the same menu
_by_hand() {
    MENU="${TEST_TMPDIR}/menu"; : > "${MENU}"
    dialog_menu() { shift; printf '%s ' "$@" >> "${MENU}"; echo >> "${MENU}"; if [[ $(wc -l < "${MENU}") -lt 2 ]]; then echo continue; else echo abort; fi; }
    DIALOG_CMD=true NON_INTERACTIVE=0; export MKFS_FAILS=1
    _run full
}
assert_eq "a step after the shrinking can be skipped as before" "ROOT=dysk2 LUKS= 1" \
    "$(_by_hand | sed 's/.*|//') $(grep -c continue "${TEST_TMPDIR}/menu" || true)"
# A program that ends with 0 and has done less than it was asked for is believed by nobody
assert_eq "ext4 is still too big: stops" "ABORTED" "$(export EXT4_BLOCKS=9000000; _run full)"
assert_eq "the table is as it was" "${_before}" "$(_sizes)"
assert_eq "btrfs is still too big: stops" "ABORTED" "$(export SHRINK_FS=btrfs BTRFS_BYTES=63000000000; _run full)"
assert_eq "the table is as it was" "${_before}" "$(_sizes)"
# Without the type only the entry in the table would be cut
for _type in "" xfs; do
    assert_eq "filesystem '${_type}': stops" "ABORTED" "$(export SHRINK_FS="${_type}"; _run full)"
    assert_eq "and says why" "1" "$(grep -c "Refusing to shrink .*ntfs, ext4 or btrfs.*Nothing has been changed" "${TEST_TMPDIR}/out" || true)"
    assert_eq "the table is as it was" "${_before}" "$(_sizes)"
    assert_eq "and the configuration is refused before that" "1" "$( ( SHRINK_PARTITION=/dev/x1 SHRINK_PARTITION_FSTYPE="${_type}" SHRINK_NEW_SIZE_MIB=100; validate_config 2>/dev/null || true ) | grep -c 'SHRINK_PARTITION_FSTYPE=' || true)"
done
# Without a number btrfs resizes its first device, which here is on another disk
_out=$(export SHRINK_FS=btrfs; _run full)
assert_eq "btrfs on two disks: the device that is in this partition" "btrfs 2:30000M" "$(grep '^btrfs' "${DONE}" || true)"
assert_eq "and it goes on" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "${_out}"
# After a power cut e2fsck finds something to mend, and its 1 means "mended"
assert_eq "e2fsck has mended something: goes on" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(export E2FSCK_SAYS=1; _run full)"
# Something else on the disk is in use, as a mounted ESP is: partprobe says so with an error
assert_eq "partprobe ends with an error: goes on" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(ESP_MOUNTED=1 _run full)"
# The old second partition has the name of the new one: mkfs on the old boundaries
assert_eq "the kernel keeps the old table: abort, nothing formatted" "ABORTED" "$(KERNEL_BUSY=1 _run hole)"
assert_eq "... with a reason" "said why, partitions: 4" "$(_refused "still uses the old one")"
assert_eq "e2fsck could not mend it: stops" "ABORTED" "$(export E2FSCK_SAYS=4; _run full)"
assert_eq "and the table is as it was" "${_before}" "$(_sizes)"

echo "=== Only a partition of this disk is shrunk ==="
# The number for the table was taken from the end of the name: /dev/md2 cut off partition 2
_shrink_number() { (
    DISK_ACTIONS=() DISK_STDIN=(); SHRINK_PARTITION="$1" TARGET_DISK="$2" SHRINK_PARTITION_FSTYPE=ext4 SHRINK_NEW_SIZE_MIB=20000
    if disk_plan_shrink >/dev/null 2>&1; then printf '%s\n' "${DISK_ACTIONS[@]}" | sed -n 's/.*sfdisk .*-N \([0-9]*\) .*/entry \1/p'; else echo "refused ${#DISK_ACTIONS[@]}"; fi ); }
for _part in /dev/mapper/vg-root2 /dev/dm-2 /dev/md2 /dev/vdb2 /dev/vda; do
    assert_eq "${_part}: refused, nothing planned" "refused 0" "$(_shrink_number "${_part}" /dev/vda)"
done
assert_eq "a partition of the disk: its own number" "entry 3" "$(_shrink_number /dev/vda3 /dev/vda)"
assert_eq "the same where the disk ends in a digit" "entry 12" "$(_shrink_number /dev/nvme0n1p12 /dev/nvme0n1)"
assert_eq "there another disk is not a partition" "refused 0" "$(_shrink_number /dev/nvme0n12 /dev/nvme0n1)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
