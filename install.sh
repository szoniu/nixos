#!/usr/bin/env bash
# install.sh — Main entry point for the NixOS TUI Installer
set -euo pipefail
shopt -s inherit_errexit

export _NIXOS_INSTALLER=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"

# --- Source library modules ---
source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/hardware.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/nixos_config.sh"
source "${LIB_DIR}/hooks.sh"
source "${LIB_DIR}/preset.sh"

# --- Source TUI screens ---
source "${TUI_DIR}/welcome.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/hw_detect.sh"
source "${TUI_DIR}/flakes_select.sh"
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/filesystem_select.sh"
source "${TUI_DIR}/swap_config.sh"
source "${TUI_DIR}/network_config.sh"
source "${TUI_DIR}/locale_config.sh"
source "${TUI_DIR}/kernel_select.sh"
source "${TUI_DIR}/gpu_config.sh"
source "${TUI_DIR}/desktop_select.sh"
source "${TUI_DIR}/desktop_config.sh"
source "${TUI_DIR}/user_config.sh"
source "${TUI_DIR}/extra_packages.sh"
source "${TUI_DIR}/bootloader_select.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/summary.sh"
source "${TUI_DIR}/progress.sh"

# --- One instance at a time ---
# Two installers share the log, the config, the checkpoints and the mount point (gentoo#28)
_LOCK_HELD=0
if [[ ${EUID} -eq 0 ]]; then
    : "${LOCK_FILE:=/run/nixos-installer.pid}"
else
    : "${LOCK_FILE:=${TMPDIR:-/tmp}/nixos-installer-${UID}.pid}"
fi
# Until main knows that there is no other one, the log may be that of the other one
_LOG_FILE="${LOG_FILE}"
LOG_FILE=/dev/null

# take_lock — Stop here when another installer is at work
take_lock() {
    local other="" fd=""
    local -a words=()
    if { : >> "${LOCK_FILE}"; } 2>/dev/null; then
        # Of two started in the same moment, the second has to read the number of the first
        exec {fd}>>"${LOCK_FILE}"
        flock "${fd}" 2>/dev/null || true
        read -r other < "${LOCK_FILE}" || true
    else
        echo "Cannot write ${LOCK_FILE}: a second installer would not be noticed." >&2
    fi
    # A number left by one that was killed stops nobody
    if [[ "${other}" =~ ^[0-9]+$ && "${other}" != "$$" ]]; then
        mapfile -d '' -t words 2>/dev/null < "/proc/${other}/cmdline" || true
    fi
    if [[ "${words[*]}" == *install.sh* ]]; then
        echo "The installer is already running (process ${other}). Nothing was changed. Go back to its window, or end it there with Ctrl-C." >&2
        exit 1
    fi
    if [[ -n "${fd}" ]]; then
        echo "$$" > "${LOCK_FILE}"
        _LOCK_HELD=1
        exec {fd}>&-
    fi
}

release_lock() {
    # Emptied, not removed: somebody may be waiting for this very file
    if [[ ${_LOCK_HELD} -eq 1 ]]; then : > "${LOCK_FILE}" || true; _LOCK_HELD=0; fi
}

# --- Cleanup trap ---
cleanup() {
    local rc=$?
    if { true >&4; } 2>/dev/null; then
        exec 2>&4; exec 4>&-
    fi
    restore_terminal
    remove_bundled_gum || true
    dd if=/dev/tty of=/dev/null bs=4096 count=100 iflag=nonblock 2>/dev/null || true
    if [[ ${rc} -ne 0 ]]; then
        eerror "Installer exited with code ${rc}"
        if [[ "${LOG_FILE}" != /dev/null ]]; then eerror "Log file: ${LOG_FILE}"; fi
    fi
    # Unmount target disk if mounted
    # — but only by this process: `./install.sh --help` used to take the target away
    # from an installation running next to it, or whatever else was at /mnt.
    if [[ "${_TARGET_MOUNTED:-0}" == "1" ]] && mountpoint -q "${MOUNTPOINT:-/mnt}" 2>/dev/null; then
        unmount_filesystems 2>/dev/null || true
    elif [[ "${_LUKS_OPENED:-0}" == "1" ]]; then
        luks_close    # opened, but never mounted
    fi
    release_all_untouched || true
    if [[ -n "${_DRY_DIR:-}" ]]; then rm -rf "${_DRY_DIR}"; fi
    if [[ -n "${_RESUME_DIR:-}" ]]; then rm -rf "${_RESUME_DIR}"; fi
    release_lock
    return ${rc}
}
trap cleanup EXIT
trap 'trap - EXIT; cleanup; exit 130' INT
trap 'trap - EXIT; cleanup; exit 143' TERM

# A dry run keeps everything it would write here
_DRY_DIR=""
# …and --resume what it has copied off the disk. Under the usual names in /tmp such
# a copy outlived a refused resume, and the next run took it for its own progress.
_RESUME_DIR=""
# Partitions that are read-only while they are looked at: cleanup gives them back
UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/nixos-untouched.XXXXXX") || UNTOUCHED_LIST=""

# --- Parse arguments ---
MODE="full"
CONFIG_GIVEN=0
DRY_RUN=0
FORCE=0
NON_INTERACTIVE=0
export DRY_RUN FORCE NON_INTERACTIVE

usage() {
    cat <<'EOF'
NixOS TUI Installer

Usage:
  install.sh [OPTIONS] [COMMAND]

Commands:
  (default)       Full installation (wizard + install)
  --configure     Run only the TUI wizard (generate config)
  --install       Run only installation (requires existing config)
  --resume        Resume interrupted installation (scan disks for checkpoints)

Options:
  --config FILE   Use specified config file
  --dry-run       Simulate without destructive operations
  --force         Continue past failed prerequisites
  --non-interactive  Abort on any error
  --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --configure)     MODE="configure"; shift ;;
        --install)       MODE="install"; shift ;;
        --resume)        MODE="resume"; shift ;;
        --config)        CONFIG_FILE="$2"; CONFIG_GIVEN=1; shift 2 ;;
        --dry-run)       DRY_RUN=1; shift ;;
        --force)         FORCE=1; shift ;;
        --non-interactive) NON_INTERACTIVE=1; shift ;;
        --help|-h)       usage; exit 0 ;;
        *) eerror "Unknown: $1"; usage; exit 1 ;;
    esac
done

if [[ "${MODE}" == "resume" && ${CONFIG_GIVEN} -eq 1 ]]; then
    # It would overwrite that file with the config it finds on the disk
    die "--resume reads the configuration from the disk; it cannot be combined with --config"
fi

# --- Main functions ---

run_configuration_wizard() {
    init_dialog
    if [[ "${MODE}" == "resume" ]]; then resume_remember; fi
    register_wizard_screens \
        screen_welcome \
        screen_preset_load \
        screen_hw_detect \
        screen_flakes_select \
        screen_disk_select \
        screen_filesystem_select \
        screen_swap_config \
        screen_network_config \
        screen_locale_config \
        screen_kernel_select \
        screen_gpu_config \
        screen_desktop_select \
        screen_desktop_config \
        screen_user_config \
        screen_extra_packages \
        screen_bootloader_select \
        screen_preset_save \
        screen_summary
    run_wizard

    # --resume may have opened this wizard to fill in what it could not read. It
    # goes on with the installation it found only when that partition was kept;
    # any other choice is a new installation.
    if [[ "${MODE}" == "resume" ]]; then
        if resuming_in_wizard; then RESUME_ANSWERED=1; else resume_abandon; fi
    fi

    config_save "${CONFIG_FILE}"
    einfo "Configuration saved to ${CONFIG_FILE}"
}

preflight_checks() {
    einfo "Running preflight checks..."
    if [[ "${DRY_RUN}" != "1" ]]; then
        is_root || die "Must run as root"
        is_efi || die "UEFI boot required"
        has_network || die "Network required"
        check_dependencies || die "Missing required dependencies"
        nixpkgs_release >/dev/null || die "Cannot tell which NixOS release nixos-install would install: there is no nixpkgs, or it does not say. Nothing was changed. Start from the NixOS installation medium."
    fi
    einfo "Preflight OK"
}

run_post_install() {
    einfo "=== Post-installation ==="

    # Głośno o tym, co user pominął w try(). Musi iść PRZED unmount, bo
    # rejestr leży na dysku docelowym.
    skipped_steps_report || true

    # Log jest przenoszony na target już w fazie `disks` (log_relocate_to_target),
    # więc kopiowanie go dopiero tutaj jest zbędne — i było bezużyteczne w
    # jedynym przypadku, który się liczy: gdy instalacja padnie, ta linia nigdy
    # nie zostanie osiągnięta, a log przepada razem z tmpfs. Zostawiamy fallback
    # na wypadek, gdyby relokacja się nie udała (np. read-only target).
    if [[ -f "${LOG_FILE}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null && \
       [[ "${LOG_FILE}" != "${MOUNTPOINT}/var/log/nixos-installer.log" ]]; then
        cp "${LOG_FILE}" "${MOUNTPOINT}/var/log/nixos-installer.log" 2>/dev/null || true
    fi

    unmount_filesystems

    dialog_msgbox "Installation Complete" \
        "NixOS has been successfully installed!\n\n\
Remove the installation media and reboot.\n\n\
After first boot, log in and run:\n\
  sudo nixos-rebuild switch\n\
to apply any configuration changes.\n\n\
Log: ${LOG_FILE}"

    if dialog_yesno "Reboot" "Reboot now?"; then
        [[ "${DRY_RUN}" != "1" ]] && reboot || einfo "[DRY-RUN] Would reboot"
    else
        einfo "Reboot manually when ready."
    fi
}

# _adopt_found_installation — Tie the recovered config to what was found, or stop
_adopt_found_installation() {
    if ! rebase_on_found_partition; then
        die "The recovered configuration does not match the disks, so it is not safe to continue. Nothing was changed. Connect the disks the installation was started with and run --resume again, or run ./install.sh to install from scratch."
    fi
    refresh_detected_oses || ewarn "Could not look for other operating systems again"
    config_save "${CONFIG_FILE}"
}

# _nobody_can_log_in — Is there neither a user with a password nor root with one?
#
# The passwords themselves are asked for at the end, by passwd. Here it is only whether they will be.
_nobody_can_log_in() {
    [[ ! ( -n "${USERNAME:-}" && "${USER_PASSWORD_SET:-}" == "yes" ) && "${ROOT_PASSWORD_SET:-}" != "yes" ]]
}

# require_account <file> — --install goes past the screen that asks for it
#
# The presets of this repository have no account. The disk was erased, no password was asked
# for, and nobody could log in to the finished system. What is answered here stays in memory
# and in the copy on the new system: the file is somebody's preset.
require_account() {
    if [[ "${DRY_RUN}" == "1" ]] || ! _nobody_can_log_in; then return 0; fi
    # Without a terminal every question would answer itself
    if [[ "${NON_INTERACTIVE:-0}" == "1" ]] || ! has_terminal; then
        die "$1 has no account in it (${ACCOUNT_VARS[*]}), so nobody could log in to the new system. Nothing was changed. On a terminal, without --non-interactive, the installer asks for it."
    fi
    dialog_msgbox "No Account in This File" \
        "$1\nnames nobody who will get a password.\n\nThe next questions are about that. Nothing is changed on the disk before they are answered." || true
    local tries
    for tries in 1 2 3; do
        screen_user_config || die "Without an account nobody could log in. Nothing was changed."
        # Enter in an empty field leaves it empty
        if ! _nobody_can_log_in; then return 0; fi
    done
    die "There is still nobody who could log in. Nothing was changed."
}

# require_valid_config <file> — Stop at a config that --install cannot use
#
# The wizard looks at the answers before its last question, a file goes straight to the disk.
# With PARTITION_SCHEME='Manual' nothing was formatted and nothing refused, and the system was
# installed over the one on ROOT_PARTITION.
require_valid_config() {
    local problems line
    if problems=$(validate_config file); then return 0; fi
    while IFS= read -r line; do eerror "${line}"; done <<< "${problems}"
    die "$1 cannot be installed as it is. Nothing was changed. Put that right in the file, or answer the questions of ./install.sh"
}

# --- Entry point ---
main() {
    # A dry run may go on next to a real installation: it has files of its own. Only
    # --configure writes the usual config in either case.
    if [[ "${DRY_RUN}" != "1" || "${MODE}" == "configure" ]]; then take_lock; fi
    LOG_FILE="${_LOG_FILE}"

    # A dry run must not touch the checkpoints, the config, the log or the mount point
    # of a real installation, not even of one that was interrupted.
    if [[ "${DRY_RUN}" == "1" ]]; then
        _DRY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/nixos-dry-run.XXXXXX")
        MOUNTPOINT="${_DRY_DIR}/target"
        CHECKPOINT_DIR="${_DRY_DIR}/checkpoints"
        SKIPPED_LOG="${_DRY_DIR}/skipped.log"
        # Stays, there may be something to read in it
        if [[ "${LOG_FILE}" != /dev/null ]]; then LOG_FILE="${LOG_FILE%.log}-dry-run.log"; fi
        # --install reads its config, --configure is run to get one
        if [[ "${MODE}" == "full" || "${MODE}" == "resume" ]]; then CONFIG_FILE="${_DRY_DIR}/config"; fi
    elif [[ "${MODE}" == "resume" ]]; then
        _RESUME_DIR=$(mktemp -d "${TMPDIR:-/tmp}/nixos-resume-data.XXXXXX")
        _PLAIN_CHECKPOINT_DIR="${CHECKPOINT_DIR}" _PLAIN_CONFIG_FILE="${CONFIG_FILE}"
        CHECKPOINT_DIR="${_RESUME_DIR}/checkpoints"
        CONFIG_FILE="${_RESUME_DIR}/nixos-installer.conf"
        export CHECKPOINT_DIR
    fi

    init_logging
    einfo "========================================="
    einfo "${INSTALLER_NAME} v${INSTALLER_VERSION}"
    einfo "========================================="
    einfo "Mode: ${MODE}"
    [[ "${DRY_RUN}" == "1" ]] && ewarn "DRY-RUN mode"

    case "${MODE}" in
        full)
            run_configuration_wizard
            screen_progress
            run_post_install
            ;;
        configure)
            run_configuration_wizard
            ;;
        install)
            if [[ ${CONFIG_GIVEN} -eq 0 ]]; then require_own_config; fi
            config_load "${CONFIG_FILE}"
            deserialize_detected_oses
            init_dialog
            require_valid_config "${CONFIG_FILE}"
            require_account "${CONFIG_FILE}"
            screen_progress
            run_post_install
            ;;
        resume)
            # As a user every mount fails, and the answer would be "nothing found"
            if [[ "${DRY_RUN}" != "1" ]]; then is_root || die "Must run as root"; fi
            local resume_rc=0
            # First, because an encrypted disk needs its passphrase
            init_dialog
            try_resume_from_disk || resume_rc=$?
            local not_looked_into=""
            if [[ -n "${RESUME_UNREADABLE}" ]]; then not_looked_into="\n\nNot looked into, cannot be mounted: ${RESUME_UNREADABLE}"; fi

            case ${resume_rc} in
                0)
                    config_load "${CONFIG_FILE}"
                    _adopt_found_installation
                    local completed_list="" cp_name
                    for cp_name in "${CHECKPOINTS[@]}"; do
                        if checkpoint_reached "${cp_name}"; then completed_list+="  - ${cp_name}\n"; fi
                    done
                    dialog_msgbox "Resume: Data Recovered" \
                        "Found previous installation on ${RESUME_FOUND_PARTITION}.\n\nDisk: ${TARGET_DISK}\nEFI:  ${ESP_PARTITION:-?}\nHost: ${HOSTNAME:-?}${not_looked_into}\n\nRecovered config and checkpoints:\n\n${completed_list}\nResuming installation..." || true
                    screen_progress
                    run_post_install
                    ;;
                1)
                    # Only checkpoints. The disk says where things are, but not who uses the system,
                    # which desktop and which packages. Going on without asking, no password was
                    # set, and nobody could log in to the finished system (nixos#9).
                    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
                        die "The installation on ${RESUME_FOUND_PARTITION} was found, but no configuration that knows its user. ${RESUME_CHANGED:-Nothing was changed.} Run --resume without --non-interactive, it asks for the account."
                    fi
                    # The names of the partitions from the one it was found on: a clone of the disk
                    # has the same UUIDs. The wizard starts from them.
                    if infer_config_from_partition "${RESUME_FOUND_PARTITION}" "${RESUME_FOUND_FSTYPE}"; then _adopt_found_installation; fi
                    if [[ -n "${SUBVOLUMES_LEFT_ALONE:-}" ]]; then
                        not_looked_into+="\n\nThe name or the place of a subvolume cannot be written down. Nothing happens to it,\nbut it will not be mounted:${SUBVOLUMES_LEFT_ALONE}"
                    fi
                    dialog_msgbox "Resume: Partial Recovery" \
                        "Found checkpoints on ${RESUME_FOUND_PARTITION}, but no configuration that knows the user.\n\nPlease complete the wizard and choose the same disk.\nNo partition will be created or formatted. configuration.nix is written again\nfrom your answers, and nixos-install goes on with what is on the disk.\nWhat you have changed in it stays next to it, in configuration.nix.backup-1\n(or the next free number).${not_looked_into}" || true
                    run_configuration_wizard
                    screen_progress
                    run_post_install
                    ;;
                2)
                    # Not a reason to offer a new installation: --resume never gets
                    # to partitioning, whatever it finds
                    die "No interrupted installation was found on any connected disk. ${RESUME_CHANGED:-Nothing was changed.} To install, run ./install.sh"
                    ;;
                3)
                    die "${RESUME_PROBLEM} ${RESUME_CHANGED:-Nothing was changed.} To install from scratch, run ./install.sh"
                    ;;
            esac
            ;;
    esac

    einfo "Done."
}

main "$@"
