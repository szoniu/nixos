#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export _NIXOS_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" LOG_FILE="/tmp/nixos-test-nix.log"
export DRY_RUN=1 MOUNTPOINT="/tmp/nixos-test-mount-$$"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/nixos_config.sh"

PASS=0 FAIL=0
assert_contains() {
    if [[ "$3" == *"$2"* ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — '$2' not found"; (( FAIL++ )) || true; fi
}
assert_not_contains() {
    if [[ "$3" != *"$2"* ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — '$2' should not be present"; (( FAIL++ )) || true; fi
}

echo "=== Test: configuration.nix (NVIDIA + Plasma) ==="
HOSTNAME="testbox"; TIMEZONE="Europe/Warsaw"; LOCALE="en_US.UTF-8"; KEYMAP="us"
GPU_VENDOR="nvidia"; GPU_DRIVER="nvidia"; GPU_NVIDIA_OPEN="yes"
USERNAME="alice"; USER_GROUPS="wheel,networkmanager"
ENABLE_SSH="yes"; ENABLE_BLUETOOTH="yes"; ENABLE_PRINTING="yes"; ENABLE_FLATPAK="yes"
ENCRYPTION="none"; WINDOWS_DETECTED=0; ESP_REUSE="no"; KERNEL_PACKAGE="default"
DESKTOP_EXTRAS="firefox kdePackages.kate"; EXTRA_PACKAGES="neovim tmux"

output=$(_write_configuration_nix 27.05)
assert_contains "Has hostname" 'hostName = "testbox"' "${output}"
assert_contains "Has timezone" 'timeZone = "Europe/Warsaw"' "${output}"
assert_contains "Has locale" 'defaultLocale = "en_US.UTF-8"' "${output}"
assert_contains "Has SDDM" "sddm.enable = true" "${output}"
assert_contains "Keyboard of the desktop" 'xkb.layout = "us"' "${output}"
assert_contains "…with the name it has there" 'xkb.layout = "gb"' "$(KEYMAP=uk; _nix_locale)"
assert_contains "…also for Polish" 'xkb.layout = "pl"' "$(KEYMAP=pl; _nix_locale)"
assert_not_contains "Unknown keymap: the desktop keeps its default" 'xkb.layout' "$(KEYMAP=la-latin1; _nix_locale)"
assert_contains "Has Plasma 6" "plasma6.enable = true" "${output}"
assert_contains "Has PipeWire" "pipewire" "${output}"
assert_contains "Has NVIDIA" 'videoDrivers = [ "nvidia" ]' "${output}"
assert_contains "Has nvidia open" "open = true" "${output}"
assert_contains "Has SSH" "openssh.enable = true" "${output}"
assert_contains "Has user" "users.users.alice" "${output}"
assert_contains "Has bluetooth" "bluetooth.enable = true" "${output}"
assert_contains "Has printing" "printing.enable = true" "${output}"
assert_contains "Has flatpak" "flatpak.enable = true" "${output}"
assert_contains "Has firefox" "firefox" "${output}"
assert_contains "Has neovim" "neovim" "${output}"
assert_contains "Has flakes" "flakes" "${output}"
assert_contains "Has stateVersion" 'system.stateVersion = "27.05";' "${output}"

echo ""
echo "=== Test: a panel mounted sideways (GPD Pocket, Chuwi MiniBook X) ==="
GPD=$(UMPC_DETECTED=1 UMPC_VENDOR=GPD UMPC_MODEL="Pocket 4" UMPC_PANEL_ORIENTATION=right_side_up UMPC_VIDEO_CONNECTOR=eDP-1 UMPC_FBCON_ROTATE=1
      UMPC_ALC287_QUIRK=0 UMPC_GPD_FAN=0; _write_configuration_nix 27.05)
assert_contains "The kernel turns the picture" '"video=eDP-1:panel_orientation=right_side_up"' "${GPD}"
assert_contains "The login screen is on Wayland, KWin asks the kernel" "sddm.wayland.enable = true" "${GPD}"
assert_not_contains "…so there is nothing of X11 for it, nobody would run that" "xrandr" "${GPD}"

echo ""
echo "=== Test: a machine with none of the optional devices ==="
# The way install.sh runs it. Not `|| rc=$?`: that would switch errexit off inside
# (and so would a check in `if`), and the test would pass with the fault in place.
set +e
output=$(
    set -e; shopt -s inherit_errexit
    unset ENABLE_FLATPAK ENABLE_HYPRLAND DESKTOP_EXTRAS EXTRA_PACKAGES
    ENABLE_SSH="no"; ENABLE_BLUETOOTH="no"; ENABLE_PRINTING="no"
    GPU_VENDOR="none"; GPU_DRIVER="none"; GPU_NVIDIA_OPEN="no"
    _write_configuration_nix 27.05
)
rc=$?
set -e
assert_contains "The generator does not stop halfway" "rc=0" "rc=${rc}"
assert_contains "Written to the end" "system.stateVersion" "${output}"

echo ""
echo "=== Test: configuration.nix (AMD, no NVIDIA) ==="
GPU_VENDOR="amd"; GPU_DRIVER="amdgpu"; GPU_NVIDIA_OPEN="no"
ENABLE_SSH="no"; ENABLE_FLATPAK="no"
output=$(_write_configuration_nix 27.05)
assert_contains "Has amdvlk" "amdvlk" "${output}"
# Asercja celuje w REALNĄ konfigurację NVIDIA, nie w dowolne wystąpienie słowa.
# Poprzednia wersja szukała gołego "nvidia" w całym wyjściu i łapała
# bezwarunkowy komentarz przy allowUnfree ("needed for NVIDIA drivers..."),
# więc test był czerwony dla poprawnie wygenerowanej konfiguracji AMD.
assert_not_contains "No NVIDIA hardware block" "hardware.nvidia" "${output}"
assert_not_contains "No NVIDIA videoDriver" 'videoDrivers = [ "nvidia" ]' "${output}"
assert_not_contains "No flatpak" "flatpak" "${output}"

echo ""
echo "=== Test: LUKS config ==="
ENCRYPTION="luks"; LUKS_PARTITION="/dev/sda2"
# Mock get_uuid
get_uuid() { echo "test-uuid-1234"; }
output=$(_write_configuration_nix 27.05)
assert_contains "Has LUKS" 'luks.devices' "${output}"
assert_contains "Has LUKS UUID" "test-uuid-1234" "${output}"
# A dry run has no container to read it from. In a real one the system would not find its root.
_no_uuid() { ( DRY_RUN="$1"; get_uuid() { return 1; }; rc=0; out=$(_write_configuration_nix 27.05 2>&1) || rc=$?; echo "${rc} $(grep -c "uuid-of-the-encrypted-partition" <<< "${out}") $(grep -c "cannot be read" <<< "${out}")" ); }
if [[ "$(_no_uuid 0)" == "1 0 1" ]]; then echo "  PASS: No UUID: stop, and no other one in its place"; (( PASS++ )) || true; else echo "  FAIL: No UUID: stop — got '$(_no_uuid 0)'"; (( FAIL++ )) || true; fi
if [[ "$(_no_uuid 1)" == "0 1 0" ]]; then echo "  PASS: …a dry run goes on"; (( PASS++ )) || true; else echo "  FAIL: …a dry run goes on — got '$(_no_uuid 1)'"; (( FAIL++ )) || true; fi

echo ""
echo "=== Test: the release is that of the medium (nixos#7) ==="
_same() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true; else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi; }
# _release <what nix-instantiate says about nixpkgs> — code and answer of nixpkgs_release
_release() { ( V="$1"; nix-instantiate() { [[ -n "${V}" ]] && echo "${V}"; }; nixos-version() { echo "24.05.1.abc"; }; rc=0; out=$(nixpkgs_release) || rc=$?; echo "${rc}:${out}" ); }
_same "the release" "0:27.05" "$(_release '"27.05"')"
# The channel can have been changed on the medium, and nixos-install takes that one
_same "…of the packages, not of the running system" "0:26.11" "$(_release '"26.11"')"
_same "nothing, or something else" "1: 1: 1:" "$(_release "") $(_release '"27.051"') $(_release "error: file 'nixpkgs/lib' was not found")"
# _generate <release of nixpkgs> <DRY_RUN> — the file, with a config of an older version
_generate() {
    ( MOUNTPOINT="$(mktemp -d)"; NIXOS_CHANNEL="nixos-24.11"; DRY_RUN="$2"; ENCRYPTION=none; nix-instantiate() { [[ -n "${V}" ]] && echo "\"${V}\""; }; V="$1"
      ( generate_nixos_config ) > "${MOUNTPOINT}/out" 2>&1 && echo -n "went on " || echo -n "stopped "
      if [[ -e "${MOUNTPOINT}/etc/nixos/configuration.nix" ]]; then grep -o 'stateVersion = .*' "${MOUNTPOINT}/etc/nixos/configuration.nix" || echo "a file without it"; else echo "no file, $(grep -c 'which NixOS release' "${MOUNTPOINT}/out" || true)"; fi
      rm -rf "${MOUNTPOINT}" )
}
_same "written into the new system, whatever channel an older config names" 'went on stateVersion = "27.05";' "$(_generate 27.05 0)"
_same "the medium does not say: stop with a reason, and write nothing" "stopped no file, 1" "$(_generate "" 0)"
_same "a dry run on another system goes on" "went on no file, 1" "$(_generate "" 1)"

echo ""
echo "=== Test: what was written now is not written again by --resume (nixos#8) ==="
# The groups of the user are in quotes, one on a line, just like the packages of an older version
_again() {
    ( MOUNTPOINT="$(mktemp -d)"; CHECKPOINT_DIR="${MOUNTPOINT}/cp"; mkdir -p "${MOUNTPOINT}/etc/nixos" "${CHECKPOINT_DIR}"; ENCRYPTION=none; ENABLE_HYPRLAND=yes; EXTRA_PACKAGES="$1"
      _write_configuration_nix 27.05 > "${MOUNTPOINT}/etc/nixos/configuration.nix"
      if checkpoint_validate nixos_config; then echo "stays, $(grep -c '^ *"wheel"$' "${MOUNTPOINT}/etc/nixos/configuration.nix") group"; else echo "again"; fi; rm -rf "${MOUNTPOINT}" )
}
_same "a good one stays" "stays, 1 group" "$(_again "btop htop")"
_same "…one with a package in quotes does not" "again" "$(_again '"btop" htop')"

rm -f "${LOG_FILE}"
echo ""
echo "=== Results: Passed: ${PASS}, Failed: ${FAIL} ==="
[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
