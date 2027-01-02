#!/usr/bin/env bash
# utils.sh — Utility functions: try (interactive recovery), countdown, dependency checks
source "${LIB_DIR}/protection.sh"

# try — Execute a command with interactive recovery on failure
# LIVE_OUTPUT=1 → show output on terminal via tee (for long-running phases)
try() {
    local desc="$1"
    shift

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would execute: $*"
        return 0
    fi

    while true; do
        einfo "Running: ${desc}"
        elog "Command: $*"

        local exit_code=0
        if [[ "${LIVE_OUTPUT:-0}" == "1" ]]; then
            "$@" 2>&1 | tee -a "${LOG_FILE}" || exit_code=$?
        else
            "$@" >> "${LOG_FILE}" 2>&1 || exit_code=$?
        fi

        if [[ ${exit_code} -eq 0 ]]; then
            einfo "Success: ${desc}"
            return 0
        fi
        eerror "Failed (exit ${exit_code}): ${desc}"

        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            die "Non-interactive mode — aborting on failure: ${desc}"
        fi

        # Restore stderr for dialog UI if redirected (fd 4 saved by screen_progress)
        local _stderr_redirected=0
        if { true >&4; } 2>/dev/null; then
            exec 2>&4
            _stderr_redirected=1
        fi

        local choice

        # TRY_NO_CONTINUE=1: what comes next would do harm without this step, so it cannot be
        # skipped. After a filesystem that did not shrink its entry in the table would be cut.
        local -a skip=("continue" "Skip this step and continue")
        local hint="  | (c)ontinue" letters="r/s/c/a"
        if [[ "${TRY_NO_CONTINUE:-0}" == "1" ]]; then skip=() hint="" letters="r/s/a"; fi

        if command -v "${DIALOG_CMD:-dialog}" &>/dev/null; then
            choice=$(dialog_menu "Command Failed: ${desc}" \
                "retry"    "Retry the command" \
                "shell"    "Drop to a shell (type 'exit' to return)" \
                ${skip[@]+"${skip[@]}"} \
                "log"      "View last 50 lines of log" \
                "abort"    "Abort installation") || choice="abort"
        else
            echo "" >&2
            echo "=== FAILED: ${desc} ===" >&2
            echo "  (r)etry  | (s)hell${hint}  | (a)bort" >&2
            local _reply=""
            read -r -p "Choice [${letters}]: " _reply < /dev/tty || _reply="a"
            case "${_reply}" in
                r*) choice="retry" ;;
                s*) choice="shell" ;;
                c*) choice="continue" ;;
                *)  choice="abort" ;;
            esac
        fi

        case "${choice}" in
            retry)
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            shell)
                PS1="(nixos-installer rescue) \w \$ " bash --norc --noprofile || true
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            continue)
                if [[ "${TRY_NO_CONTINUE:-0}" == "1" ]]; then
                    ewarn "This step cannot be skipped: ${desc}"
                    [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                    continue
                fi
                ewarn "Skipping: ${desc}"
                # Rejestr, żeby pominięcie nie zniknęło razem z logiem.
                # Faza i tak ustawi checkpoint, więc bez tego niekompletna
                # instalacja wygląda na kompletną.
                skipped_step_record "${desc}"
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                return 0
                ;;
            log)
                local _tmplog
                _tmplog=$(mktemp) && tail -50 "${LOG_FILE}" > "${_tmplog}" 2>/dev/null
                dialog_textbox "Log (last 50 lines)" "${_tmplog}" || true
                rm -f "${_tmplog}" 2>/dev/null
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            abort)
                die "Aborted by user after failure: ${desc}"
                ;;
        esac
    done
}

countdown() {
    local seconds="${1:-${COUNTDOWN_DEFAULT}}"
    local msg="${2:-Continuing in}"
    [[ "${NON_INTERACTIVE:-0}" == "1" ]] && return 0
    local i
    for ((i = seconds; i > 0; i--)); do
        printf "\r%s %d seconds... " "${msg}" "${i}" >&2
        sleep 1
    done
    printf "\r%s\n" "$(printf '%-60s' '')" >&2
}

check_dependencies() {
    local -a missing=()
    local -a required_deps=(bash sfdisk mount umount blkid lsblk nixos-install nixos-generate-config)

    local dep
    for dep in "${required_deps[@]}"; do
        command -v "${dep}" &>/dev/null || missing+=("${dep}")
    done

    if ! command -v gum &>/dev/null && ! [[ -f "${DATA_DIR:-}/gum.tar.gz" ]] \
       && ! command -v dialog &>/dev/null && ! command -v whiptail &>/dev/null; then
        missing+=("dialog|whiptail|gum")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        eerror "Missing required dependencies:"
        local m; for m in "${missing[@]}"; do eerror "  - ${m}"; done
        return 1
    fi

    einfo "All dependencies satisfied"
    return 0
}

is_efi()      { [[ -d /sys/firmware/efi ]]; }
is_root()     { [[ "$(id -u)" -eq 0 ]]; }

# has_terminal — Is there anybody to ask? The terminal and not stdin: the dialogs read from it
has_terminal() { { : < /dev/tty; } 2>/dev/null; }

# has_network — Check basic network connectivity
#
# Ping is dropped in many networks. So port 443 of the server the installation needs: without
# curl, which a live medium may not have, and without TLS, which fails when the clock is wrong.
# The clock is set after this.
has_network() {
    ping -c 1 -W 3 nixos.org &>/dev/null && return 0
    ping -c 1 -W 3 cache.nixos.org &>/dev/null && return 0
    timeout 8 bash -c 'exec 3<>/dev/tcp/cache.nixos.org/443' &>/dev/null && return 0
    # Through a proxy only what downloads gets out, and that has settings of its own for it
    curl -fsSL --max-time 5 -o /dev/null https://cache.nixos.org/nix-cache-info &>/dev/null
}
# nixpkgs_release — Release of the NixOS that nixos-install would install: 27.05
#
# Out of <nixpkgs>, where nixos-install takes it from. nixos-version is about the running
# system: not on every live system, and wrong after a change of the channel. Returns 1 when
# there is none. No version is guessed then: nixos-install would not get anywhere either,
# and with an old one the services would set their data up the old way (nixos#7).
nixpkgs_release() {
    local version
    version=$(nix-instantiate --eval --expr '(import <nixpkgs/lib>).trivial.release' 2>/dev/null) || return 1
    [[ "${version}" =~ ^\"([0-9]{2}\.[0-9]{2})\"$ ]] || return 1
    echo "${BASH_REMATCH[1]}"
}

# is_supported_arch — hardwired for x86_64. The nixos-install path, x86_64 channel
# and bundled x86_64 gum binary are x86_64-only. On aarch64/ARM (Surface Laptop 7 /
# Snapdragon X, ARM laptops/SBCs) it would WIPE THE DISK then fail. NOT bypassable.
is_supported_arch() { case "$(uname -m 2>/dev/null)" in x86_64|amd64) return 0 ;; *) return 1 ;; esac; }

# mount_untouched <partition> <fstype> <dir> [option] — Look at a filesystem of
# somebody else without writing to it (void#56). The option is a subvolume, as in
# "subvol=@". Always followed by release_untouched <dir>.
#
# "ro" alone does write: after an unclean shutdown ext4, xfs and btrfs replay their
# journal first, read-only mount or not. Under a system that is only hibernated that
# destroys the filesystem. ext4 also finishes deleting files that were still open, with
# "noload" as well, and notes errors it meets while reading; only a device that is
# read-only itself keeps it from doing so. So the device stays read-only until the
# filesystem is unmounted.
#
# Without a filesystem type the journal is not skipped, see journal_is_empty.
#
# What is seen can be older than what the journal knows. Never take "nothing there" for
# an answer that allows formatting.
mount_untouched() {
    local opts="ro" rc=0 was
    # In use: whoever mounted it has replayed the journal, and their writes must not fail
    if _device_in_use "$1"; then
        mount -o "ro${4:+,$4}" "$1" "$3" 2>/dev/null || return
        return 0
    fi
    case "$2" in
        ext3|ext4) opts+=",noload" ;;
        xfs)       opts+=",norecovery" ;;
        btrfs)     opts+=",rescue=nologreplay" ;;
    esac
    was=$(blockdev --getro "$1" 2>/dev/null) || was=""
    case "${was}" in
        0) # Noted first, so that cleanup can give it back after Ctrl+C. In a file,
           # because many looks are taken in a subshell.
           if [[ -z "${UNTOUCHED_LIST:-}" ]]; then UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/nixos-untouched.XXXXXX") || return 1; fi
           echo "$1 $3" >> "${UNTOUCHED_LIST}" || return 1
           blockdev --setro "$1" 2>/dev/null || rc=1 ;;
        1) ;;
        *) return 1 ;;    # no way to protect it
    esac
    if [[ ${rc} -eq 0 ]]; then
        mount -o "${opts}${4:+,$4}" "$1" "$3" 2>/dev/null || rc=$?
        # Before Linux 5.9 it was called so
        if [[ ${rc} -ne 0 && "$2" == "btrfs" ]]; then rc=0; mount -o "ro,nologreplay${4:+,$4}" "$1" "$3" 2>/dev/null || rc=$?; fi
    fi
    if [[ ${rc} -ne 0 ]]; then _unlock_untouched "$3"; fi
    return "${rc}"
}

# journal_is_empty <partition> <fstype> <dir> — Is what one sees without the journal all
# there is? Nothing may be mounted from it. Fails also when that cannot be told.
#
# The kernel refuses to mount a read-only device with something in the journal, so the
# mount is the answer. Not for btrfs: it can have a second disk, which is not locked, and
# the log would be replayed through that one. There the superblock says it: log_root, 8
# bytes at 96, is 0 without a log.
journal_is_empty() {
    if [[ "$2" == "btrfs" ]]; then
        [[ "$(od -An -tu8 -j $(( 65536 + 96 )) -N 8 "$1" 2>/dev/null | tr -d ' ')" == "0" ]]
        return
    fi
    mount_untouched "$1" "" "$3" || return 1
    # Still open from the look before, it was not asked anything
    release_untouched "$3"
}

# fstype_on <partition> [what it is said to be] — The filesystem it has now
# blkid of busybox knows no options and prints a whole line: that is no answer.
fstype_on() {
    local real
    real=$(blkid -p -s TYPE -o value "$1" 2>/dev/null) || real=""
    if [[ "${real}" =~ ^[A-Za-z0-9_]+$ ]]; then echo "${real}"; else echo "${2:-}"; fi
}

# journal_knows_more <partition> <fstype> — Can there be files a look without the journal
# does not show? Then "nothing is there" is not true yet.
journal_knows_more() {
    local dir rc=0
    # Whoever has mounted it has replayed the journal
    if _device_in_use "$1"; then return 1; fi
    dir=$(mktemp -d "${TMPDIR:-/tmp}/journal.XXXXXX") || return 0
    journal_is_empty "$1" "$2" "${dir}" || rc=$?
    rmdir "${dir}" 2>/dev/null || true
    [[ ${rc} -ne 0 ]]
}

# release_untouched <dir> — Unmount it and let the device be written to again
# Fails when it was busy and could only be detached: the filesystem is then still open
# in the kernel, and mounting it once more would show the same view of it.
release_untouched() {
    local rc=0
    umount "$1" 2>/dev/null || { rc=1; umount -l "$1" 2>/dev/null || true; }
    _unlock_untouched "$1"
    return "${rc}"
}

# release_all_untouched — For cleanup: what a look has left behind when it was stopped
release_all_untouched() {
    [[ -n "${UNTOUCHED_LIST:-}" && -f "${UNTOUCHED_LIST}" ]] || return 0
    local dir
    while read -r _ dir; do
        if [[ -z "${dir}" ]]; then continue; fi
        umount "${dir}" 2>/dev/null || umount -l "${dir}" 2>/dev/null || true
        _unlock_untouched "${dir}"
        rmdir "${dir}" 2>/dev/null || true
    done <<< "$(cat "${UNTOUCHED_LIST}")"
    rm -f "${UNTOUCHED_LIST}"
}

# _unlock_untouched <dir> — The devices mount_untouched has locked for this directory
_unlock_untouched() {
    local dev dir rest=""
    [[ -n "${UNTOUCHED_LIST:-}" && -f "${UNTOUCHED_LIST}" ]] || return 0
    while read -r dev dir; do
        if [[ -z "${dev}" ]]; then continue; fi
        if [[ "${dir}" != "$1" ]]; then rest+="${dev} ${dir}"$'\n'; continue; fi
        blockdev --setrw "${dev}" 2>/dev/null || ewarn "${dev} stays read-only until a restart (blockdev --setrw ${dev})"
    done <<< "$(cat "${UNTOUCHED_LIST}")"
    printf '%s' "${rest}" > "${UNTOUCHED_LIST}"
}

# _device_in_use — Is the device part of something that is mounted or open?
#
# findmnt names one device of a btrfs, although others can belong to it: those are in
# sysfs, for as long as it is mounted. Holders are LUKS, LVM and RAID on top of it.
_device_in_use() {
    local name sys="${SYSFS_ROOT:-/sys}"
    findmnt -rn -S "$1" >/dev/null 2>&1 && return 0
    name=$(readlink -f "$1") || return 1
    # A small live system may not have findmnt, and that is not "not mounted": a device
    # made read-only under its user loses what they write
    if ! command -v findmnt >/dev/null 2>&1; then
        local dev rest
        while read -r dev rest; do
            if [[ "${dev}" == /dev/* && "$(readlink -f "${dev}")" == "${name}" ]]; then return 0; fi
        done < "${PROC_MOUNTS:-/proc/mounts}"
    fi
    name="${name##*/}"
    compgen -G "${sys}/fs/btrfs/*/devices/${name}" >/dev/null || compgen -G "${sys}/class/block/${name}/holders/*" >/dev/null
}

# _sync_esp <directory> <phase> — To the disk with what the phase has written to the ESP
#
# Stops when the device refuses: the boot loader may be incomplete. Going on ended with a system
# that does not start and with the checkpoint `finalize`, after which --resume does nothing.
# "I/O error" is what musl calls it. A sync that knows no -f is no error.
_sync_esp() {
    local why
    if why=$(LC_ALL=C sync -f "$1" 2>&1); then return 0; fi
    sync
    if [[ "${why}" != *"nput/output error"* && "${why}" != *"I/O error"* && "${why}" != *"o space left"* && "${why}" != *"ead-only file system"* ]]; then return 0; fi
    die "The EFI partition could not be written in the phase \"$2\" (${why##*: }), so the boot loader on it may be incomplete. What is installed so far is kept. Check the disk, then run ./install.sh --resume: it repeats this phase."
}

# checkpoint_set — Mark a phase as completed
#
# What the checkpoint stands for goes to the disk first. After a power cut the
# checkpoint could be there while files of its phase were still empty, and --resume
# would skip that phase. The ESP is a filesystem of its own.
checkpoint_set() {
    local name="$1"
    mkdir -p "${CHECKPOINT_DIR}"
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        sync -f "${CHECKPOINT_DIR}" 2>/dev/null || sync
        if [[ -d "${MOUNTPOINT}/boot" ]]; then _sync_esp "${MOUNTPOINT}/boot" "${name}"; fi
    fi
    touch "${CHECKPOINT_DIR}/${name}"
    checkpoint_settle
    einfo "Checkpoint set: ${name}"
}

# checkpoint_settle — Put the checkpoints in their place on the disk, not only in the journal
#
# --resume looks for an interrupted installation without replaying a journal
# (mount_untouched). xfs keeps what sync has written in the journal for up to half a
# minute; freezing it puts everything in its place. After every checkpoint: the directory
# with them has just changed, and half a change cannot be read at all (void#57).
checkpoint_settle() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    sync -f "${CHECKPOINT_DIR}" 2>/dev/null || sync
    # Only the target with the checkpoints on it, not what an earlier run has left there:
    # fsfreeze takes any directory and freezes what it lies on.
    # Ctrl+C must not come in between, everything would hang.
    # By the filesystem that is there: in the manual scheme the config can be wrong.
    local fstype
    fstype=$(findmnt -nro FSTYPE "${MOUNTPOINT}" 2>/dev/null | tail -1) || fstype=""
    if [[ "${CHECKPOINT_DIR}" == "${MOUNTPOINT%/}"/* ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null && [[ "${fstype:-${FILESYSTEM:-}}" == "xfs" ]]; then
        ( trap '' INT TERM HUP; if fsfreeze -f "${MOUNTPOINT}" 2>/dev/null; then fsfreeze -u "${MOUNTPOINT}"; fi ) || \
            die "Cannot thaw ${MOUNTPOINT}: fsfreeze -u ${MOUNTPOINT}"
    fi
}
checkpoint_reached() { [[ -f "${CHECKPOINT_DIR}/$1" ]]; }
checkpoint_clear()   { rm -rf "${CHECKPOINT_DIR}"; einfo "All checkpoints cleared"; }

# remove_config_copies — Delete the configs with password hashes from the system in root $1
#
# The one for --resume, what an interrupted config_save has left next to it, and those
# copied along with the installer, whatever their names.
remove_config_copies() {
    local file
    rm -f "$1${CONFIG_ON_TARGET}" "$1${CONFIG_ON_TARGET}".?????? "$1${NEW_STORE_ON_TARGET}"
    [[ -n "${CHROOT_INSTALLER_DIR:-}" && -d "$1${CHROOT_INSTALLER_DIR:-}" ]] || return 0
    while IFS= read -r file; do
        rm -f "${file}"
    done < <(grep -rlE '^(ROOT|USER)_PASSWORD_HASH=' "$1${CHROOT_INSTALLER_DIR}" 2>/dev/null || true)
}

# checkpoint_validate — Check if a checkpoint's artifact actually exists
checkpoint_validate() {
    local name="$1"
    case "${name}" in
        preflight)
            return 1 ;;  # always re-run
        disks)
            [[ -b "${ROOT_PARTITION:-}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null ;;
        nixos_generate)
            [[ -f "${MOUNTPOINT}/etc/nixos/hardware-configuration.nix" ]] ;;
        nixos_config)
            local conf="${MOUNTPOINT}/etc/nixos/configuration.nix"
            # A link that leads nowhere from here stays only when nixos-install is through:
            # it would not find the file either
            [[ -f "${conf}" ]] || { [[ -L "${conf}" ]] && checkpoint_reached nixos_install; } || return 1
            # --resume without a config: what the summary of the wizard has shown gets written
            if [[ "${RESUME_ANSWERED:-0}" == "1" ]]; then return 1; fi
            # Under an installed system it stays; the checkpoint alone can be a skipped step
            if checkpoint_validate nixos_install; then return 0; fi
            [[ -f "${conf}" ]] || return 1
            # An older version under whiptail wrote the packages with quotes. To Nix that is
            # text, and nixos-install would stop on it with every --resume. Without the user in
            # the settings it stays: written again, the system would have no account.
            if [[ -z "${USERNAME:-}" && "${ROOT_PASSWORD_SET:-}" != "yes" ]]; then return 0; fi
            ! sed -n '/environment\.systemPackages/,/\];/p' "${conf}" | \
                grep -E '^ *"[^" ]+"$' >/dev/null ;;
        nixos_install)
            # Installed again after those answers: without it the account in them would be missing
            [[ "${RESUME_ANSWERED:-0}" != "1" && -f "${MOUNTPOINT}/etc/NIXOS" ]] ;;
        *)
            return 0 ;;
    esac
}

# checkpoint_migrate_to_target — Move checkpoints from /tmp to target disk
# Called after mounting filesystems so checkpoints survive reformat
#
# The set in CHECKPOINT_DIR is the one that counts. With --resume it is a copy of
# what the target has, without those that failed validation: left on the target, they
# came back here and their phases were skipped after all.
checkpoint_migrate_to_target() {
    local target_dir="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" f
    [[ "${CHECKPOINT_DIR}" == "${target_dir}" ]] && return 0
    mkdir -p "${target_dir}" "${CHECKPOINT_DIR}"
    if cp -a "${CHECKPOINT_DIR}/." "${target_dir}/" 2>/dev/null; then
        for f in "${target_dir}"/*; do
            if [[ -f "${f}" && ! -e "${CHECKPOINT_DIR}/${f##*/}" ]]; then rm -f "${f}"; fi
        done
        rm -rf "${CHECKPOINT_DIR}"
    else
        ewarn "Failed to copy checkpoints to target — keeping originals in ${CHECKPOINT_DIR}"
        return 0
    fi
    CHECKPOINT_DIR="${target_dir}"
    export CHECKPOINT_DIR
}

# cleanup_target_disk — Unmount partitions and deactivate swap before partitioning
cleanup_target_disk() {
    local disk="${TARGET_DISK:-}"
    [[ -z "${disk}" ]] && return 0
    [[ "${DRY_RUN:-0}" == "1" ]] && { einfo "[DRY-RUN] Would cleanup ${disk}"; return 0; }

    einfo "Cleaning up ${disk} before partitioning..."

    local swap_dev
    while IFS=' ' read -r swap_dev _; do
        [[ "${swap_dev}" =~ ^"${disk}"p?[0-9]+$ ]] || continue
        ewarn "Deactivating swap on ${swap_dev}"
        swapoff "${swap_dev}" 2>/dev/null || true
    done < <(awk 'NR>1 {print $1}' "${PROC_SWAPS:-/proc/swaps}" 2>/dev/null || true)

    local mnt_dev mnt_point
    while IFS=' ' read -r mnt_dev mnt_point _; do
        # Partitions by name, and our own container. Whatever else is stacked on this
        # disk (another system, LVM) can be in use right now and is not ours.
        [[ "${mnt_dev}" =~ ^"${disk}"p?[0-9]+$ ]] || \
            { [[ "${mnt_dev}" == "/dev/mapper/${LUKS_NAME}" ]] && _mapping_is_ours; } || continue
        ewarn "Unmounting ${mnt_point} (${mnt_dev})"
        umount -l "${mnt_point}" 2>/dev/null || true
    done < <(awk '{print $1, $2}' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null | sort -k2 -r || true)

    # Only a container the plan is about to replace. One of the same name on another
    # disk, or beside us in dual-boot, belongs to somebody else (void#46).
    if [[ -b "${MAPPER_DIR}/cryptroot" ]]; then
        if _mapping_is_ours; then
            ewarn "Closing LUKS on cryptroot"
            # First unmount anything under MOUNTPOINT that may hold the device open
            local _mp
            while IFS=' ' read -r _ _mp _; do
                [[ "${_mp}" == "${MOUNTPOINT}"* ]] || continue
                umount -l "${_mp}" 2>/dev/null || true
            done < <(awk '{print $1, $2}' /proc/mounts 2>/dev/null | sort -k2 -r || true)
            # Try closing; if busy, kill processes and retry
            if ! cryptsetup close cryptroot 2>/dev/null; then
                ewarn "LUKS close failed — killing processes using /dev/mapper/cryptroot"
                fuser -km /dev/mapper/cryptroot 2>/dev/null || true
                sleep 1
                if ! cryptsetup close cryptroot 2>/dev/null; then
                    ewarn "LUKS close still failed — forcing dmsetup remove"
                    dmsetup remove --force cryptroot 2>/dev/null || true
                fi
            fi
        fi
    fi
}

# --- Config inference ---

# _partition_to_disk — Strip partition suffix to get disk device
# /dev/sda2 -> /dev/sda, /dev/nvme0n1p3 -> /dev/nvme0n1, /dev/mmcblk0p1 -> /dev/mmcblk0
# By name only: the device may not exist (a config written on another boot).
_partition_to_disk() {
    local part="$1"
    if [[ "${part}" =~ ^(/dev/[a-z]+[0-9]([a-z0-9]*[0-9])?)p[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "${part}" =~ ^/dev/(mmcblk|loop|nbd|pmem|md)[0-9]+$ ]]; then
        echo "${part}"
    elif [[ "${part}" =~ ^(/dev/[a-z]+)[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "${part}"
    fi
}

# _partition_path — Device path of partition number $2 on disk $1
_partition_path() {
    if [[ "$1" =~ [0-9]$ ]]; then echo "$1p$2"; else echo "$1$2"; fi
}

# whole_disk_of — The disk an existing device is on, through LUKS and LVM too
whole_disk_of() {
    local disk
    disk=$(lsblk -nsrpo NAME,TYPE "$1" 2>/dev/null | awk '$2 == "disk" { print $1; exit }') || true
    if [[ -n "${disk}" ]]; then echo "${disk}"; else _partition_to_disk "$1"; fi
}

# is_on_partition — is device $1 the partition $2, or built on it (LUKS, LVM)?
is_on_partition() {
    [[ -n "$1" && -n "$2" ]] || return 1
    same_device "$1" "$2" || \
        lsblk -nsrpo NAME "$1" 2>/dev/null | grep -xF -- "$2" >/dev/null
}

# disk_identity <disk> — What a disk is, whatever its name is today: size, model, serial number
#
# From sysfs, where everybody may read it and every live medium has it. Nothing when the disk is
# not there.
disk_identity() {
    local sys="${SYSFS_BLOCK:-/sys/class/block}" name file value id=""
    name=$(readlink -f "$1" 2>/dev/null) || name="$1"
    name="${name##*/}"
    for file in size serial wwid device/model device/name device/serial device/wwid device/cid; do
        value=""
        { read -r value < "${sys}/${name:-none}/${file}"; } 2>/dev/null || true
        if [[ -n "${value}" ]]; then id+="${id:+_}${value}"; fi
    done
    printf '%s' "${id}" | LC_ALL=C tr -cs 'A-Za-z0-9.-' '_'
}

# same_device — do two paths name the same device?
same_device() {
    local first
    # A path that leads nowhere is not the same device as another such path
    first=$(readlink -f "$1" 2>/dev/null) || return 1
    [[ -n "${first}" && "${first}" == "$(readlink -f "$2" 2>/dev/null)" ]]
}

# luks_backing_device — The partition under an open mapping (empty if not open)
luks_backing_device() {
    # status exits non-zero for a closed mapping; "not open" is an answer here
    { cryptsetup status "$1" 2>/dev/null || true; } | \
        sed -n 's/^[[:space:]]*device:[[:space:]]*//p' | head -1
}

# _resolve_uuid — Resolve UUID to device path
_resolve_uuid() {
    blkid -U "$1" 2>/dev/null || true
}

# _installed_file — A file of the installed system, or nothing
#
# On NixOS most of /etc are absolute links to /etc/static. Followed from outside, they
# lead to the files of the LIVE system, with its hostname and its disks.
_installed_file() {
    if [[ -f "$1" && ! -L "$1" ]]; then cat "$1"; fi
}

# _installed_fstab — Mounts of the installed system, in the form of an fstab
# hardware-configuration.nix is a plain file, there from the first phase after the
# disks; /etc/fstab comes much later and is a link.
_installed_fstab() {
    local nix="$1/etc/nixos/hardware-configuration.nix"
    if [[ ! -f "${nix}" ]] || ! grep 'fileSystems\."' "${nix}" >/dev/null 2>&1; then
        _installed_file "$1/etc/fstab"
        return 0
    fi
    awk '
        function dev(s) { sub(/^[^"]*"/, "", s); sub(/".*/, "", s); sub(/^\/dev\/disk\/by-uuid\//, "UUID=", s); return s }
        /fileSystems\."/ { mp = $0; sub(/^[^"]*"/, "", mp); sub(/".*/, "", mp); d = fs = o = "" }
        /swapDevices/    { swap = 1 }
        /device = "/     { if (swap) print dev($0), "none", "swap", "sw", "0 0"; else d = dev(substr($0, index($0, "device = "))) }
        /fsType = "/     { fs = dev(substr($0, index($0, "fsType = "))) }
        /options = \[/   { o = substr($0, index($0, "[") + 1); sub(/\].*/, "", o); gsub(/"/, "", o); gsub(/^ +| +$/, "", o); gsub(/ +/, ",", o) }
        /};/ && mp != "" { print d, mp, fs, (o == "" ? "defaults" : o), "0 0"; mp = "" }
        swap && /\]/     { swap = 0 }
    ' "${nix}"
}

_infer_from_fstab() {
    SUBVOLUMES_LEFT_ALONE=""     # where they were mounted; said before the installation goes on
    local mp="$1"
    local line dev mpoint fstype opts rest
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue
        read -r dev mpoint fstype opts rest <<< "${line}" || true
        [[ -z "${dev}" || -z "${mpoint}" ]] && continue
        if [[ "${dev}" =~ ^UUID=(.+)$ ]]; then
            local resolved; resolved=$(_resolve_uuid "${BASH_REMATCH[1]}")
            [[ -n "${resolved}" ]] && dev="${resolved}"
        fi
        case "${mpoint}" in
            /)
                [[ -n "${dev}" && ! "${dev}" =~ ^UUID= ]] && { ROOT_PARTITION="${dev}"; export ROOT_PARTITION; }
                case "${fstype}" in
                    ext4|xfs) FILESYSTEM="${fstype}"; export FILESYSTEM ;;
                    btrfs) FILESYSTEM="btrfs"; export FILESYSTEM
                        # No subvol= means installed without subvolumes; left
                        # unset, config_load would fill in the default layout.
                        BTRFS_SUBVOLUMES=""
                        # The layout itself: a bare "yes" was read by
                        # mount_filesystems as a subvolume of that name.
                        [[ "${opts}" =~ subvol=/?([^,:]+) ]] && BTRFS_SUBVOLUMES="${BASH_REMATCH[1]}:/"
                        export BTRFS_SUBVOLUMES ;;
                esac ;;
            /boot/efi|/boot|/efi)
                [[ "${fstype}" == "vfat" && -n "${dev}" && ! "${dev}" =~ ^UUID= ]] && { ESP_PARTITION="${dev}"; export ESP_PARTITION; } ;;
        esac
        # The other btrfs subvolumes
        if [[ "${fstype}" == "btrfs" && "${mpoint}" != "/" && -n "${BTRFS_SUBVOLUMES:-}" && \
              "${opts}" =~ subvol=/?([^,:]+) && "${mpoint}" == /* && "/${mpoint}/" != */../* && "${mpoint}" != *:* ]]; then
            local subvol="${BASH_REMATCH[1]//\\040/ }"
            if subvolume_fits "${subvol}:${mpoint}"; then
                BTRFS_SUBVOLUMES+=":${subvol}:${mpoint}"
            else
                SUBVOLUMES_LEFT_ALONE+=" ${mpoint//\\040/ }"
                ewarn "Subvolume '${subvol}' (${mpoint}) is left alone: with a name or a place like this it cannot be put into the new system"
            fi
        fi

        if [[ "${fstype}" == "swap" && -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
            SWAP_PARTITION="${dev}"; SWAP_TYPE="partition"; export SWAP_PARTITION SWAP_TYPE
        fi
    done < <(_installed_fstab "${mp}")
}

_infer_from_hostname() {
    local mp="$1"
    local conf="${mp}/etc/nixos/configuration.nix" name=""
    if [[ -f "${conf}" ]]; then name=$(sed -n 's/^[[:space:]]*networking\.hostName = "\([^"]*\)";.*/\1/p' "${conf}" | head -1) || name=""; fi
    if [[ -n "${name}" ]]; then
        HOSTNAME="${name}"; export HOSTNAME
    elif [[ -f "${mp}/etc/hostname" && ! -L "${mp}/etc/hostname" ]]; then
        local h; h=$(sed -n '/^[[:space:]]*$/d; /^[[:space:]]*#/d; p; q' "${mp}/etc/hostname") || true
        h="${h%%[[:space:]]*}"
        [[ -n "${h}" ]] && { HOSTNAME="${h}"; export HOSTNAME; }
    fi
}

_infer_from_timezone() {
    local mp="$1"
    if [[ -L "${mp}/etc/localtime" ]]; then
        local target; target=$(readlink "${mp}/etc/localtime" 2>/dev/null) || true
        [[ "${target}" == *zoneinfo/* ]] && { TIMEZONE="${target#*zoneinfo/}"; export TIMEZONE; return 0; }
    fi
}

_infer_from_keymap() {
    local mp="$1"
    if [[ -f "${mp}/etc/vconsole.conf" && ! -L "${mp}/etc/vconsole.conf" ]]; then
        local km; km=$(sed -n "s/^KEYMAP=[\"']*\([^\"']*\).*/\1/p; T; q" "${mp}/etc/vconsole.conf") || true
        km="${km%%[[:space:]]*}"
        [[ -n "${km}" ]] && { KEYMAP="${km}"; export KEYMAP; }
    fi
}

_infer_encryption() {
    local mp="$1"
    if [[ -f "${mp}/etc/crypttab" && ! -L "${mp}/etc/crypttab" ]]; then
        local line
        while IFS= read -r line; do
            [[ "${line}" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue
            ENCRYPTION="luks"; export ENCRYPTION; return 0
        done < "${mp}/etc/crypttab"
    fi
}

# _infer_partition_scheme — Determine if auto or dual-boot
# By the disk of the ESP. Another system on the same disk: scheme_from_neighbours.
_infer_partition_scheme() {
    local esp_disk="" root_disk=""
    [[ -n "${ESP_PARTITION:-}" ]] && esp_disk=$(_partition_to_disk "${ESP_PARTITION}")
    [[ -n "${TARGET_DISK:-}" ]] && root_disk="${TARGET_DISK}"
    if [[ -n "${esp_disk}" && -n "${root_disk}" && "${esp_disk}" != "${root_disk}" ]]; then
        PARTITION_SCHEME="dual-boot"; ESP_REUSE="yes"; export PARTITION_SCHEME ESP_REUSE
    else
        PARTITION_SCHEME="auto"; export PARTITION_SCHEME
    fi
}

_infer_sufficient_config() {
    [[ -n "${ROOT_PARTITION:-}" ]] || return 1
    [[ -n "${ESP_PARTITION:-}" ]] || return 1
    [[ -n "${FILESYSTEM:-}" ]] || return 1
    [[ -n "${TARGET_DISK:-}" ]] || return 1
    return 0
}

# _infer_from_users — The user in configuration.nix, for the wizard to start from
_infer_from_users() {
    local name
    name=$(sed -n 's/^  users\.users\.\([A-Za-z0-9_][A-Za-z0-9_-]*\) = {.*/\1/p' "$1/etc/nixos/configuration.nix" 2>/dev/null | head -1) || true
    if [[ -n "${name}" ]]; then USERNAME="${name}"; export USERNAME; fi
}

# _infer_all — Run every reader against one root directory
_infer_all() {
    local mp="$1"
    # Each one is defensive: a missing file means "nothing learned"
    _infer_from_fstab "${mp}"
    _infer_from_hostname "${mp}"
    _infer_from_timezone "${mp}"
    _infer_from_keymap "${mp}"
    _infer_encryption "${mp}"
    _infer_from_users "${mp}"
    return 0
}

# _drop_unfit_values — Forget what was read off the disk and no config could hold
#
# Whoever had the disk can have written these files, and the values go into
# configuration.nix, just like those from a config. So they pass the same check.
# Only what has a default: without the layout or a partition the installation would go on
# somewhere else. Those stay, and whoever uses them stops.
_drop_unfit_values() {
    local var plain full="Cannot write to ${TMPDIR:-/tmp}, is it full? ${RESUME_CHANGED:-Nothing was changed.}"
    plain=$(mktemp "${TMPDIR:-/tmp}/config-check.XXXXXX") || die "${full}"
    for var in HOSTNAME LOCALE TIMEZONE KEYMAP; do
        if [[ -z "${!var+x}" ]]; then continue; fi
        # An empty file would pass
        if ! printf '%s=%s\n' "${var}" "${!var@Q}" > "${plain}"; then rm -f "${plain}"; die "${full}"; fi
        if ! _config_values_fit "${plain}" >/dev/null 2>&1; then
            ewarn "${var}: what the installed system says is not a plain value, so it is not used"
            unset "${var}"
        fi
    done
    rm -f "${plain}"
}

# infer_config_from_partition — Read config from an installed system's files
# Usage: infer_config_from_partition /dev/sdX2 ext4
# Returns: 0 = sufficient config inferred, 1 = insufficient
infer_config_from_partition() {
    local part="$1" fstype="$2"

    # Set direct values from arguments
    ROOT_PARTITION="${part}"
    FILESYSTEM="${fstype}"

    with_installed_root "${part}" "${fstype}" _infer_all || true
    _drop_unfit_values

    # crypttab may not be there yet, or may not name the partition. An open
    # container under the root does.
    luks_from_mapping "${part}" || true

    # With LUKS the root is /dev/mapper/<name>; the disk is under the container
    TARGET_DISK=$(whole_disk_of "${LUKS_PARTITION:-${ROOT_PARTITION}}")
    export ROOT_PARTITION FILESYSTEM TARGET_DISK
    _infer_partition_scheme

    if _infer_sufficient_config; then
        einfo "Config inference: sufficient configuration inferred from ${part}"
        return 0
    else
        ewarn "Config inference: insufficient data from ${part}"
        return 1
    fi
}

get_cpu_count() { nproc 2>/dev/null || echo 4; }
