#!/usr/bin/env bash
# tests/test_shared_esp.sh — The boot loader of the new system deletes the kernels of another
# NixOS on the same ESP: said before YES, and with --install it takes ERASE
#
# No disk is touched: the ESP is a directory, the list of partitions is made up.
set -euo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _NIXOS_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/log" DRY_RUN=0 CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" TMPDIR="${T}"
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/summary.sh"; source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

ESP="${T}/esp"
# _esp <file>... — what lies on the ESP
_esp() { rm -rf "${ESP}"; local f; for f in "$@"; do mkdir -p "${ESP}/$(dirname "${f}")"; echo "${OPTIONS:-}" > "${ESP}/${f}"; done; }
mount_untouched() { [[ "$1" == /dev/zz1 && "$2" == vfat ]] || return 32; rmdir "$3"; ln -s "${ESP}" "$3"; }
release_untouched() { rm "$1"; mkdir "$1"; }
LIST=$'/dev/zz1 vfat\n/dev/zz2 ext4\n/dev/zz3 ext4'
lsblk() { case "$*" in *PATH,FSTYPE*) printf '%s\n' "${LIST}" ;; *) printf '%s\n' "${*: -1}" ;; esac; }
detect_installed_oses() { declare -gA DETECTED_OSES=(); [[ -z "${FOUND:-}" ]] || DETECTED_OSES[/dev/zz2]="${FOUND}"; }

# _lost <boot loader> [root] — what the new system would take from the one on /dev/zz2
_lost() { ( BOOTLOADER_TYPE="$1" PARTITION_SCHEME="${SCHEME:-dual-boot}" ESP_PARTITION=/dev/zz1 ROOT_PARTITION="${2:-}"; detect_installed_oses; esp_system_lost ); }
# _wizard — the summary up to the last question
_wizard() { ( BOOTLOADER_TYPE="$1" PARTITION_SCHEME="${SCHEME:-dual-boot}" ESP_PARTITION=/dev/zz1 ROOT_PARTITION="" TARGET_DISK=/dev/zz RESUME_FOUND_PARTITION="" FILESYSTEM=ext4; detect_installed_oses
    validate_config() { :; }; resuming_in_wizard() { return 1; }; nixpkgs_release() { echo 27.05; }
    dialog_msgbox() { grep -o 'WILL NOT START ANY MORE' <<< "$2" >&3 || true; }; dialog_yesno() { grep -o 'WILL NOT START ANY MORE' <<< "$2" >&3 || true; return 1; }; dialog_inputbox() { echo no; }
    screen_summary 3>&1 >/dev/null 2>&1 || true ) | sort -u; }
# _install <answer> — --install with a file
_install() { ( MODE=install BOOTLOADER_TYPE="systemd-boot" PARTITION_SCHEME=dual-boot ESP_PARTITION=/dev/zz1 ROOT_PARTITION="" TARGET_DISK=/dev/zz NON_INTERACTIVE="${ALONE:-0}"; declare -gA DETECTED_OSES=(); ANSWER="$1"
    _finished_systems() { :; }; dialog_inputbox() { echo "${ANSWER}"; }; _confirm_over_finished >/dev/null 2>"${T}/why" && echo "goes on" ) || grep -o 'Nothing was changed' "${T}/why" | head -1; }

_sdboot=(EFI/nixos/abc-linux-6.18.71-bzImage.efi loader/entries/nixos-0a1b.conf)
_grub=(kernels/abc-linux-6.18.71-bzImage grub/grub.cfg)
_says() { echo "/dev/zz1: another NixOS starts from it, its kernels would be deleted ($1)"; }

echo "=== What the other NixOS loses ==="
FOUND="NixOS 27.05"
_esp "${_sdboot[@]}"
assert_eq "systemd-boot next to systemd-boot" "$(_says "choose GRUB, or use another ESP")" "$(_lost systemd-boot)"
assert_eq "…GRUB leaves it alone" "" "$(_lost grub)"
_esp "${_grub[@]}"
assert_eq "GRUB next to GRUB" "$(_says "choose systemd-boot, or use another ESP")" "$(_lost grub)"
assert_eq "…systemd-boot leaves it alone" "" "$(_lost systemd-boot)"
_esp "${_sdboot[@]}" "${_grub[@]}"
assert_eq "both are there: only another ESP is left" "$(_says "use another ESP")" "$(_lost grub)"
assert_eq "manual uses the same ESP" "$(_says "use another ESP")" "$(SCHEME=manual _lost systemd-boot)"
assert_eq "auto makes a new one" "" "$(SCHEME=auto _lost systemd-boot)"
assert_eq "an installation that is continued: these are its own" "" "$(_KEEP_DISK=1; _lost systemd-boot)"
assert_eq "the other NixOS is the partition that is formatted: no loss" "" "$(_lost systemd-boot /dev/zz2)"
assert_eq "left by one that is gone" "" "$(FOUND=""; _lost systemd-boot)"
assert_eq "…or is it in the container nobody has opened?" "$(_says "use another ESP")" "$(FOUND=""; LIST=$'/dev/zz1 vfat\n/dev/zz3 crypto_LUKS'; _lost systemd-boot)"
assert_eq "…not in the one that is replaced" "" "$(FOUND=""; LIST=$'/dev/zz1 vfat\n/dev/zz3 crypto_LUKS'; _lost systemd-boot /dev/zz3)"
_esp EFI/Microsoft/Boot/bootmgfw.efi EFI/fedora/grubx64.efi loader/entries/arch.conf
FOUND="Arch Linux"
assert_eq "Windows, Fedora, Arch: nothing of theirs is deleted" "" "$(_lost systemd-boot)$(_lost grub)"

FOUND="NixOS 27.05"; _esp "${_sdboot[@]}"

echo "=== It is said before anything is done ==="
assert_eq "the wizard, before YES" "WILL NOT START ANY MORE" "$(_wizard systemd-boot)"
assert_eq "…with the other boot loader nothing is lost" "" "$(_wizard grub)"
assert_eq "…in the manual scheme too" "WILL NOT START ANY MORE" "$(SCHEME=manual _wizard systemd-boot)"
assert_eq "--install: an empty answer stops" "Nothing was changed" "$(_install "")"
assert_eq "…ERASE goes on" "goes on" "$(_install ERASE)"
assert_eq "…nobody to ask: stops" "Nothing was changed" "$(ALONE=1 _install ERASE)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
