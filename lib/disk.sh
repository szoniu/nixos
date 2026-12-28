#!/usr/bin/env bash
# disk.sh — Two-phase disk operations (plan -> execute), UUID persistence, shrink helpers
# Uses sfdisk (util-linux) for atomic GPT partitioning
source "${LIB_DIR}/protection.sh"

# Action queue for two-phase disk operations
declare -ga DISK_ACTIONS=()
declare -ga DISK_STDIN=()

# --- Phase 1: Planning ---

# Dual-boot root created in free space: 1 = its device is still to be found
# after sfdisk, and the partitions that were on the disk right before.
_DUALBOOT_RESOLVE_ROOT=0
_DUALBOOT_PARTS_BEFORE=""

# disk_plan_reset — Clear the action queue
disk_plan_reset() {
    DISK_ACTIONS=()
    DISK_STDIN=()
    _DUALBOOT_RESOLVE_ROOT=0
    _DUALBOOT_PARTS_BEFORE=""
}

# disk_plan_add — Add an action to the queue (no stdin)
# Usage: disk_plan_add "description" command [args...]
disk_plan_add() {
    local desc="$1"
    shift
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("")
}

# disk_plan_add_stdin — Add an action with stdin data
# Usage: disk_plan_add_stdin "description" "stdin_data" command [args...]
disk_plan_add_stdin() {
    local desc="$1" stdin="$2"
    shift 2
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("${stdin}")
}

# disk_plan_show — Display planned actions
disk_plan_show() {
    local i
    einfo "Planned disk operations:"
    for (( i = 0; i < ${#DISK_ACTIONS[@]}; i++ )); do
        local desc="${DISK_ACTIONS[$i]%%|||*}"
        einfo "  $((i + 1)). ${desc}"
        if [[ -n "${DISK_STDIN[$i]:-}" ]]; then
            elog "    stdin script: ${DISK_STDIN[$i]}"
        fi
    done
}

_plan_luks_setup() {
    local part="$1"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        disk_plan_add "Setup LUKS encryption on ${part}" \
            bash -c "echo '[DRY-RUN] Would setup LUKS on ${part}'"
        return 0
    fi
    local current_type
    current_type=$(blkid -s TYPE -o value "${part}" 2>/dev/null) || true
    # A header found on a partition created a moment ago belongs to whatever was
    # deleted from that space — there is nothing to open.
    if [[ "${2:-}" == "new" ]]; then current_type=""; fi
    if [[ "${current_type}" == "crypto_LUKS" ]]; then
        einfo "Partition ${part} already has LUKS — skipping luksFormat"
        disk_plan_add "Open existing LUKS partition ${part}" \
            bash -c "if [ -b /dev/mapper/cryptroot ]; then echo 'LUKS already open'; else cryptsetup open '${part}' cryptroot; fi"
    else
        disk_plan_add "Setup LUKS encryption on ${part}" \
            cryptsetup luksFormat --type luks2 "${part}"
        disk_plan_add "Open LUKS partition" \
            cryptsetup open "${part}" cryptroot
    fi
}

# disk_plan_auto — Generate auto-partitioning plan using sfdisk
disk_plan_auto() {
    local disk="${TARGET_DISK}"
    local fs="${FILESYSTEM:-ext4}"
    local swap_type="${SWAP_TYPE:-none}"
    local swap_size="${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}"

    disk_plan_reset

    # Leftovers from manual mode or an earlier config are not in this plan
    SWAP_PARTITION=""
    LUKS_PARTITION=""

    # Build sfdisk script — single atomic operation for all partitions
    local sfdisk_script="label: gpt"$'\n'
    sfdisk_script+="start=1MiB, size=${ESP_SIZE_MIB}MiB, type=${GPT_TYPE_EFI}, name=ESP"$'\n'

    if [[ "${swap_type}" == "partition" ]]; then
        sfdisk_script+="size=${swap_size}MiB, type=${GPT_TYPE_SWAP}, name=swap"$'\n'
    fi

    # Root partition — no size= means remaining space
    sfdisk_script+="type=${GPT_TYPE_LINUX}, name=NixOS"$'\n'

    disk_plan_add_stdin "Create GPT partition table and partitions on ${disk}" \
        "${sfdisk_script}" \
        sfdisk --force --no-reread "${disk}"

    # Determine partition device names
    local part_prefix="${disk}"
    # Handle NVMe and other numbered device names
    if [[ "${disk}" =~ [0-9]$ ]]; then
        part_prefix="${disk}p"
    fi

    local part_num=1
    ESP_PARTITION="${part_prefix}${part_num}"
    disk_plan_add "Format ESP as FAT32" \
        mkfs.vfat -F 32 -n EFI "${ESP_PARTITION}"
    (( part_num++ ))

    if [[ "${swap_type}" == "partition" ]]; then
        SWAP_PARTITION="${part_prefix}${part_num}"
        disk_plan_add "Format swap partition" \
            mkswap -L swap "${SWAP_PARTITION}"
        (( part_num++ ))
    fi

    ROOT_PARTITION="${part_prefix}${part_num}"

    if [[ "${ENCRYPTION:-none}" == "luks" ]]; then
        LUKS_PARTITION="${ROOT_PARTITION}"
        _plan_luks_setup "${ROOT_PARTITION}"
        ROOT_PARTITION="/dev/mapper/cryptroot"
    fi

    case "${fs}" in
        ext4)  disk_plan_add "Format root as ext4"  mkfs.ext4 -L nixos "${ROOT_PARTITION}" ;;
        btrfs) disk_plan_add "Format root as btrfs" mkfs.btrfs -f -L nixos "${ROOT_PARTITION}" ;;
        xfs)   disk_plan_add "Format root as XFS"   mkfs.xfs -f -L nixos "${ROOT_PARTITION}" ;;
    esac

    export ESP_PARTITION ROOT_PARTITION SWAP_PARTITION LUKS_PARTITION
    einfo "Auto-partition plan generated for ${disk}"
}

# --- Shrink helpers ---

# disk_get_free_space_mib — Size of the largest single free area, in MiB
# Returns 0 if there is none or on error.
#
# Not the total: sfdisk --append uses one area, so two 8 GiB holes are no place
# for a 10 GiB system.
disk_get_free_space_mib() {
    local disk="$1"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_FREE_SPACE_MIB:-0}"
        return 0
    fi

    local sectors sector_size largest=0
    sector_size=$(blockdev --getss "${disk}" 2>/dev/null) || sector_size=512

    while IFS= read -r line; do
        local s
        s=$(echo "${line}" | awk 'NF>=3 && $3 ~ /^[0-9]+$/ {print $3}') || true
        if [[ -n "${s}" ]] && (( s > largest )); then largest=${s}; fi
    done < <(sfdisk --list-free "${disk}" 2>/dev/null)

    echo $(( largest * sector_size / 1024 / 1024 ))
}

# disk_get_partition_size_mib — Get partition size in MiB
disk_get_partition_size_mib() {
    local part="$1"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_PART_SIZE_MIB:-0}"
        return 0
    fi

    local bytes
    bytes=$(lsblk -bno SIZE "${part}" 2>/dev/null | head -1) || bytes=0
    echo $(( bytes / 1024 / 1024 ))
}

# disk_get_partition_used_mib — Get used space on partition in MiB
# Supports ntfs, ext4, btrfs. Returns 0 on error or unsupported.
disk_get_partition_used_mib() {
    local part="$1" fstype="$2"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_PART_USED_MIB:-0}"
        return 0
    fi

    case "${fstype}" in
        ntfs)
            local info
            info=$(ntfsresize --info --force --no-action "${part}" 2>/dev/null) || { echo 0; return 0; }
            local bytes
            bytes=$(echo "${info}" | sed -n 's/.*resize at \([0-9]*\) bytes.*/\1/p' | head -1) || true
            if [[ -n "${bytes}" ]]; then
                echo $(( bytes / 1024 / 1024 ))
            else
                echo 0
            fi
            ;;
        ext4)
            local dump
            dump=$(dumpe2fs -h "${part}" 2>/dev/null) || { echo 0; return 0; }
            local block_count free_blocks block_size
            block_count=$(echo "${dump}" | sed -n 's/^Block count:[[:space:]]*//p' | head -1) || true
            free_blocks=$(echo "${dump}" | sed -n 's/^Free blocks:[[:space:]]*//p' | head -1) || true
            block_size=$(echo "${dump}" | sed -n 's/^Block size:[[:space:]]*//p' | head -1) || true
            if [[ -n "${block_count}" && -n "${free_blocks}" && -n "${block_size}" ]]; then
                echo $(( (block_count - free_blocks) * block_size / 1024 / 1024 ))
            else
                echo 0
            fi
            ;;
        btrfs)
            local tmpdir
            tmpdir=$(mktemp -d) || { echo 0; return 0; }
            if mount -o ro "${part}" "${tmpdir}" 2>/dev/null; then
                local used_bytes
                used_bytes=$(btrfs filesystem usage -b "${tmpdir}" 2>/dev/null \
                    | sed -n 's/^[[:space:]]*Used:[[:space:]]*//p' | head -1) || true
                umount "${tmpdir}" 2>/dev/null || true
                rmdir "${tmpdir}" 2>/dev/null || true
                if [[ -n "${used_bytes}" ]]; then
                    echo $(( used_bytes / 1024 / 1024 ))
                else
                    echo 0
                fi
            else
                rmdir "${tmpdir}" 2>/dev/null || true
                echo 0
            fi
            ;;
        *)
            echo 0
            ;;
    esac
}

# disk_can_shrink_fstype — Check if filesystem type can be shrunk
# Returns 0 (true) for ntfs/ext4/btrfs, 1 (false) otherwise
disk_can_shrink_fstype() {
    local fstype="$1"
    case "${fstype}" in
        ntfs|ext4|btrfs) return 0 ;;
        *) return 1 ;;
    esac
}

# disk_plan_shrink — Add shrink actions to DISK_ACTIONS[]
# Requires: SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
disk_plan_shrink() {
    local part="${SHRINK_PARTITION}"
    local fstype="${SHRINK_PARTITION_FSTYPE}"
    local new_size="${SHRINK_NEW_SIZE_MIB}"
    local disk="${TARGET_DISK}"

    # Determine partition number from device path
    local part_num
    part_num=$(echo "${part}" | sed 's/.*[^0-9]\([0-9]*\)$/\1/') || true

    if [[ -z "${part_num}" ]]; then
        eerror "Cannot determine partition number from ${part}"
        return 1
    fi

    einfo "Planning shrink: ${part} (${fstype}) -> ${new_size} MiB"

    case "${fstype}" in
        ntfs)
            disk_plan_add "Shrink NTFS filesystem on ${part}" \
                ntfsresize --force --size "${new_size}M" "${part}"
            ;;
        ext4)
            disk_plan_add "Check ext4 filesystem on ${part}" \
                e2fsck -f -y "${part}"
            disk_plan_add "Shrink ext4 filesystem on ${part}" \
                resize2fs "${part}" "${new_size}M"
            ;;
        btrfs)
            disk_plan_add "Shrink btrfs filesystem on ${part}" \
                bash -c "mkdir -p /mnt/nixos-shrink-tmp && mount ${part} /mnt/nixos-shrink-tmp && btrfs filesystem resize ${new_size}M /mnt/nixos-shrink-tmp && umount /mnt/nixos-shrink-tmp"
            ;;
    esac

    # Resize partition table entry via sfdisk
    disk_plan_add_stdin "Resize partition table entry ${part_num} on ${disk}" \
        ",${new_size}MiB"$'\n' \
        sfdisk --force --no-reread -N "${part_num}" "${disk}"

    # Re-read partition table
    disk_plan_add "Re-read partition table on ${disk}" \
        partprobe "${disk}"
}

# _disk_plan_dualboot_root — queue LUKS (if enabled) and mkfs for ROOT_PARTITION
# $1 = "new" when the partition was created a moment ago
_disk_plan_dualboot_root() {
    # LUKS goes between partitioning and mkfs: the filesystem is created inside
    # the container, not on the bare partition.
    if [[ "${ENCRYPTION:-none}" == "luks" ]]; then
        LUKS_PARTITION="${ROOT_PARTITION}"
        _plan_luks_setup "${LUKS_PARTITION}" "${1:-}"
        ROOT_PARTITION="/dev/mapper/cryptroot"
        export LUKS_PARTITION
    fi

    case "${FILESYSTEM:-ext4}" in
        ext4)  disk_plan_add "Format root as ext4"  mkfs.ext4 -L nixos "${ROOT_PARTITION}" ;;
        btrfs) disk_plan_add "Format root as btrfs" mkfs.btrfs -f -L nixos "${ROOT_PARTITION}" ;;
        xfs)   disk_plan_add "Format root as XFS"   mkfs.xfs -f -L nixos "${ROOT_PARTITION}" ;;
    esac
    export ROOT_PARTITION
}

# disk_plan_dualboot — Generate dual-boot partitioning plan
disk_plan_dualboot() {
    local disk="${TARGET_DISK}"

    disk_plan_reset

    # Checked before anything is planned: mkfs comes after the table has changed
    case "${FILESYSTEM:-ext4}" in
        ext4|btrfs|xfs) ;;
        *) die "Unsupported FILESYSTEM '${FILESYSTEM}' — nothing has been changed on ${disk}" ;;
    esac

    # Shrink existing partition first if requested
    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        disk_plan_shrink
    fi

    # ESP is reused, never formatted
    einfo "Reusing existing ESP: ${ESP_PARTITION}"

    if [[ -z "${ROOT_PARTITION:-}" ]]; then
        # The NUMBER of the new partition cannot be known yet and must not be
        # guessed: sfdisk --append takes the first free one. With partitions 1,
        # 2, 4 it creates 3, while "how many there are + 1" and "the last one on
        # the list" both say 4 — somebody else's data. So nothing that formats is
        # planned here; disk_execute_plan finds the partition once it exists.
        disk_plan_add_stdin "Create root partition in free space" \
            "type=${GPT_TYPE_LINUX}, name=NixOS"$'\n' \
            sfdisk --append --force --no-reread "${disk}"
        _DUALBOOT_RESOLVE_ROOT=1
        einfo "The new partition will be formatted as ${FILESYSTEM:-ext4} once sfdisk has created it"
    else
        _disk_plan_dualboot_root
    fi

    einfo "Dual-boot plan generated"
}

# --- Phase 2: Execution ---

# wait_for_block_device — wait until a device node actually exists
#
# udev creates nodes asynchronously after partprobe, so "the partition table is
# written" and "the device node is usable" are two different moments. Returns 0
# as soon as the node is there, non-zero if it never shows up within `timeout`
# seconds (default 10) — so the caller can abort instead of formatting a path
# that does not exist.
#
# udevadm is not on every live medium; the [[ -b ]] loop works without it, which
# is why the settle call is tolerant and doubles as the delay when present.
wait_for_block_device() {
    local dev="$1"
    local timeout="${2:-10}"
    local waited=0

    [[ -z "${dev}" ]] && return 0

    while (( waited < timeout )); do
        [[ -b "${dev}" ]] && return 0
        # settle first (it returns as soon as the queue drains), re-check, and
        # only then spend a second. Using settle AS the delay looked tidier but
        # made the timeout meaningless: with an empty udev queue it returns
        # instantly, so the whole loop burned through in microseconds and the
        # helper degenerated into the very race it exists to remove.
        udevadm settle --timeout=1 >/dev/null 2>&1 || true
        [[ -b "${dev}" ]] && return 0
        sleep 1
        (( waited++ )) || true
    done

    [[ -b "${dev}" ]]
}

# _reread_partition_table — make the kernel pick up a freshly written table
_reread_partition_table() {
    if command -v partprobe &>/dev/null; then
        partprobe "${TARGET_DISK}" 2>/dev/null || true
    else
        blockdev --rereadpt "${TARGET_DISK}" 2>/dev/null || true
    fi
}

# _disk_list_partitions — partitions in the table on disk $1, one node per line
#
# Read from the disk itself, not from the kernel (lsblk): udev re-reads the table
# whenever sfdisk closes the disk, and for a moment the kernel has no partitions
# at all. A list taken then would make somebody else's partition look new.
_disk_list_partitions() {
    sfdisk --dump "$1" 2>/dev/null | awk -v disk="$1" 'index($1, disk) == 1 { print $1 }'
}

# _disk_resolve_appended_root — find the partition `sfdisk --append` created
#
# Compares the disk with the list taken right before the append and demands
# exactly one new partition. A wrong answer here means mkfs on somebody else's
# data, so anything else aborts before the first formatting command.
_disk_resolve_appended_root() {
    local after part
    local -a created=()

    after="$(_disk_list_partitions "${TARGET_DISK}")" \
        || die "Cannot read the partition table of ${TARGET_DISK} — refusing to format anything"
    while IFS= read -r part; do
        [[ -z "${part}" ]] && continue
        [[ $'\n'"${_DUALBOOT_PARTS_BEFORE}"$'\n' == *$'\n'"${part}"$'\n'* ]] || created+=("${part}")
    done <<< "${after}"

    if [[ ${#created[@]} -ne 1 ]]; then
        eerror "Expected exactly one new partition on ${TARGET_DISK}, found ${#created[@]}"
        eerror "  before: ${_DUALBOOT_PARTS_BEFORE//$'\n'/ }"
        eerror "  after:  ${after//$'\n'/ }"
        die "Cannot tell which partition was just created on ${TARGET_DISK} — refusing to format anything"
    fi

    ROOT_PARTITION="${created[0]}"
    export ROOT_PARTITION
    # Let udev finish with the new table, or the node can vanish again under mkfs
    udevadm settle --timeout=10 >/dev/null 2>&1 || true
    wait_for_block_device "${ROOT_PARTITION}" \
        || die "New partition ${ROOT_PARTITION} did not appear — refusing to format anything"

    einfo "New root partition: ${ROOT_PARTITION}"
}

# _wait_for_planned_partitions — block until every partition in the plan exists
#
# A function of its own so tests can run it: inside disk_execute_plan it only
# runs under DRY_RUN=0, next to a real sfdisk and mkfs.
_wait_for_planned_partitions() {
    local _part
    for _part in "${ESP_PARTITION:-}" "${BOOT_PARTITION:-}" "${ROOT_PARTITION:-}" \
                 "${SWAP_PARTITION:-}" "${LUKS_PARTITION:-}"; do
        [[ -z "${_part}" ]] && continue
        # With LUKS, ROOT_PARTITION is /dev/mapper/<name>: cryptsetup creates it
        # later in this same plan, so right after sfdisk it cannot exist yet and
        # waiting for it killed every encrypted install. The partition behind
        # the container is LUKS_PARTITION, which is waited for like any other.
        [[ "${_part}" == /dev/mapper/* ]] && continue
        wait_for_block_device "${_part}" && continue
        die "Partition ${_part} did not appear after partprobe — the kernel has not picked up the new partition table. The next step would operate on a device that does not exist."
    done
}

# _sfdisk_ahead — does the plan write the partition table again from action $1 on?
_sfdisk_ahead() {
    local j
    for (( j = $1; j < ${#DISK_ACTIONS[@]}; j++ )); do
        if [[ "${DISK_ACTIONS[j]#*|||}" == *sfdisk* ]]; then return 0; fi
    done
    return 1
}

# disk_execute_plan — Execute all planned disk operations
disk_execute_plan() {
    if [[ ${#DISK_ACTIONS[@]} -eq 0 ]]; then
        # Generate plan based on scheme
        case "${PARTITION_SCHEME:-auto}" in
            auto)      disk_plan_auto ;;
            dual-boot) disk_plan_dualboot ;;
            manual)
                einfo "Manual partitioning — no automated plan"
                return 0
                ;;
        esac
    fi

    # Clean up any leftover mounts from previous installation attempts
    cleanup_target_disk

    disk_plan_show

    local i
    for (( i = 0; i < ${#DISK_ACTIONS[@]}; i++ )); do
        local entry="${DISK_ACTIONS[$i]}"
        local desc="${entry%%|||*}"
        local cmd="${entry#*|||}"
        local stdin_data="${DISK_STDIN[$i]:-}"

        einfo "[$((i + 1))/${#DISK_ACTIONS[@]}] ${desc}"

        # What is on the disk right before the append
        if [[ "${DRY_RUN}" != "1" && "${_DUALBOOT_RESOLVE_ROOT}" == "1" && "${cmd}" == *"sfdisk --append"* ]]; then
            _DUALBOOT_PARTS_BEFORE="$(_disk_list_partitions "${TARGET_DISK}")" \
                || die "Cannot read the partition table of ${TARGET_DISK} — refusing to change it"
            # 1 MiB of slack: aligning the start can cost that much of the space
            # the shrink wizard has just freed.
            local free_mib
            free_mib=$(disk_get_free_space_mib "${TARGET_DISK}")
            if (( free_mib + 1 < NIXOS_MIN_SIZE_MIB )); then
                die "The largest free area on ${TARGET_DISK} has ${free_mib} MiB, NixOS needs ${NIXOS_MIN_SIZE_MIB} MiB — no partition has been created"
            fi
        fi

        if [[ -n "${stdin_data}" ]]; then
            try "${desc}" bash -c "printf '%s' $(printf '%q' "${stdin_data}") | ${cmd}"
        else
            try "${desc}" bash -c "${cmd}"
        fi

        # The race is HERE, not after the loop: sfdisk writes the table and the
        # very next action (mkfs, luksFormat) opens a node udev may not have
        # created yet — both are entries in this same DISK_ACTIONS list.
        if [[ "${DRY_RUN}" != "1" && "${cmd}" == *sfdisk* ]]; then
            _reread_partition_table
            # Only after the LAST table write: when a partition is shrunk
            # first, the one appended next does not exist yet.
            if ! _sfdisk_ahead "$(( i + 1 ))"; then
                # The new root partition exists now: find it and queue what
                # formats it — this same loop runs those actions next.
                if [[ "${_DUALBOOT_RESOLVE_ROOT}" == "1" ]]; then
                    _disk_resolve_appended_root
                    _DUALBOOT_RESOLVE_ROOT=0
                    _disk_plan_dualboot_root new
                fi
                _wait_for_planned_partitions
            fi
        fi
    done

    # Ensure kernel recognizes new partitions
    if [[ "${DRY_RUN}" != "1" ]]; then
        _reread_partition_table
        _wait_for_planned_partitions
    fi

    einfo "All disk operations completed"
}

# --- Mount/unmount ---

# mount_filesystems — Mount root, ESP, and btrfs subvolumes
mount_filesystems() {
    einfo "Mounting filesystems..."
    [[ "${DRY_RUN}" == "1" ]] && { einfo "[DRY-RUN] Would mount"; return 0; }

    mkdir -p "${MOUNTPOINT}"

    # Never chosen (unset) means the default, the same as in config_load; only
    # an explicitly empty layout means no subvolumes.
    if [[ "${FILESYSTEM:-}" == "btrfs" ]]; then
        BTRFS_SUBVOLUMES="${BTRFS_SUBVOLUMES-${BTRFS_DEFAULT_SUBVOLUMES}}"
        export BTRFS_SUBVOLUMES
    fi
    local fs="${FILESYSTEM:-ext4}"

    if [[ "${fs}" == "btrfs" ]]; then
        try "Mounting btrfs root" mount "${ROOT_PARTITION}" "${MOUNTPOINT}"
        local IFS=':'
        local -a parts
        if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
            read -ra parts <<< "${BTRFS_SUBVOLUMES}"
            local idx
            for (( idx = 0; idx < ${#parts[@]}; idx += 2 )); do
                local subvol="${parts[$idx]}"
                btrfs subvolume list "${MOUNTPOINT}" 2>/dev/null | grep -q " ${subvol}$" || \
                    try "Creating subvolume ${subvol}" btrfs subvolume create "${MOUNTPOINT}/${subvol}"
            done
        fi
        # An explicitly empty layout means "create nothing", not "there is
        # no @": in manual mode the user may have made one. Record it, so
        # everything after this describes the same root.
        if [[ -z "${BTRFS_SUBVOLUMES:-}" ]] && \
           btrfs subvolume list "${MOUNTPOINT}" 2>/dev/null | grep ' @$' >/dev/null; then
            BTRFS_SUBVOLUMES="@:/"
            export BTRFS_SUBVOLUMES
            einfo "Found an existing @ subvolume — using it as root"
        fi

        umount "${MOUNTPOINT}"
        # Without subvolumes the root is the top level itself — asking for
        # subvol=@ there failed right after mkfs.
        local root_opts="compress=zstd,noatime"
        if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
            root_opts="subvol=@,${root_opts}"
        fi
        try "Mounting btrfs root (${root_opts})" \
            mount -o "${root_opts}" "${ROOT_PARTITION}" "${MOUNTPOINT}"
        if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
            read -ra parts <<< "${BTRFS_SUBVOLUMES}"
            local idx
            for (( idx = 0; idx < ${#parts[@]}; idx += 2 )); do
                local subvol="${parts[$idx]}" mpoint="${parts[$((idx + 1))]}"
                [[ "${subvol}" == "@" ]] && continue
                mkdir -p "${MOUNTPOINT}${mpoint}"
                try "Mounting ${subvol}" mount -o "subvol=${subvol},compress=zstd,noatime" "${ROOT_PARTITION}" "${MOUNTPOINT}${mpoint}"
            done
        fi
    else
        try "Mounting root" mount "${ROOT_PARTITION}" "${MOUNTPOINT}"
    fi

    mkdir -p "${MOUNTPOINT}/boot"
    try "Mounting ESP" mount "${ESP_PARTITION}" "${MOUNTPOINT}/boot"

    [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]] && try "Activating swap" swapon "${SWAP_PARTITION}"

    einfo "Filesystems mounted at ${MOUNTPOINT}"
}

unmount_filesystems() {
    einfo "Unmounting filesystems..."
    [[ "${DRY_RUN}" == "1" ]] && { einfo "[DRY-RUN] Would unmount"; return 0; }

    [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]] && swapoff "${SWAP_PARTITION}" 2>/dev/null || true

    local -a mounts
    readarray -t mounts < <(mount | grep "${MOUNTPOINT}" | awk '{print $3}' | sort -r)
    local mnt; for mnt in "${mounts[@]}"; do umount -l "${mnt}" 2>/dev/null || true; done

    [[ "${ENCRYPTION:-none}" == "luks" ]] && cryptsetup close cryptroot 2>/dev/null || true

    einfo "Filesystems unmounted"
}

get_uuid()     { blkid -s UUID -o value "$1" 2>/dev/null; }
get_partuuid() { blkid -s PARTUUID -o value "$1" 2>/dev/null; }
