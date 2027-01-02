#!/usr/bin/env bash
# tests/e2e/options.sh — Does the NixOS of this medium take what the generator writes?
#
# ONLY on a booted NixOS medium (nix-instantiate and its nixpkgs). Evaluates configuration.nix for
# every choice of the wizard, builds nothing and touches no disk. An option or a package that is gone
# from NixOS stops nixos-install, and the disk is erased by then. Takes about half a minute and 4 GB.
set -euo pipefail

command -v nix-instantiate >/dev/null || { echo "No nix here. Run it on the NixOS medium." >&2; exit 2; }
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
W=$(mktemp -d); trap 'rm -rf "${W:?}"' EXIT
RELEASE=$(nix-instantiate --eval -E '(import <nixpkgs/lib>).trivial.release' | tr -d '"')
export REPO W RELEASE

cat > "${W}/hardware-configuration.nix" <<'N'
{ ... }: {
  fileSystems."/" = { device = "/dev/vda2"; fsType = "ext4"; };
  fileSystems."/boot" = { device = "/dev/vda1"; fsType = "vfat"; };
  nixpkgs.hostPlatform = "x86_64-linux";
}
N

# evaluate <name> <VAR=value>... — one line: the name, and OK or the reason
evaluate() {
    local name="$1" dir="${W}/$1" pair; shift
    mkdir -p "${dir}"; cp "${W}/hardware-configuration.nix" "${dir}/"
    (
        set +eu
        export _NIXOS_INSTALLER=1 DRY_RUN=0 LIB_DIR="${REPO}/lib" LOG_FILE="${dir}/log" MOUNTPOINT="${dir}/mnt"
        source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"
        source "${LIB_DIR}/disk.sh"; source "${LIB_DIR}/nixos_config.sh"
        USERNAME=jan HOSTNAME=test TIMEZONE=Europe/Warsaw LOCALE=pl_PL.UTF-8 KEYMAP=pl GPU_VENDOR=none
        for pair in "$@"; do printf -v "${pair%%=*}" '%s' "${pair#*=}"; done
        _write_configuration_nix "${RELEASE}" > "${dir}/configuration.nix"
    ) 2> "${dir}/written.err"
    if nix-instantiate '<nixpkgs/nixos>' -A system --arg configuration "${dir}/configuration.nix" > /dev/null 2> "${dir}/err"; then
        echo "OK    ${name}"
    else
        echo "FAIL  ${name}: $(grep -E 'error:|Failed assertions|^ *- |removed|does not exist' "${dir}/err" | tail -3 | tr -s ' \n' ' ' | cut -c1-400)"
    fi
}
export -f evaluate

KDE="firefox thunderbird kdePackages.kate kdePackages.kcalc kdePackages.gwenview kdePackages.okular kdePackages.ark kdePackages.spectacle vlc libreoffice gimp vscode"
GNOME="gnome-tweaks gnome-calendar gnome-weather gnome-maps gnome-boxes firefox"
EXTRA="fastfetch btop kitty neovim tmux ripgrep fd bat v4l-utils"
sed "s|@KDE@|'${KDE}'|; s|@GNOME@|'${GNOME}'|; s|@EXTRA@|'${EXTRA}'|" > "${W}/list" <<'L'
kde DESKTOP_TYPE=kde DESKTOP_EXTRAS=@KDE@ EXTRA_PACKAGES=@EXTRA@
gnome DESKTOP_TYPE=gnome DESKTOP_EXTRAS=@GNOME@
grub BOOTLOADER_TYPE=grub
amd GPU_VENDOR=amd
intel GPU_VENDOR=intel
nvidia GPU_VENDOR=nvidia GPU_NVIDIA_OPEN=no
nvidia-open-latest GPU_VENDOR=nvidia GPU_NVIDIA_OPEN=yes KERNEL_PACKAGE=latest
nvidia-open-zen GPU_VENDOR=nvidia GPU_NVIDIA_OPEN=yes KERNEL_PACKAGE=zen
hybrid-intel GPU_VENDOR=nvidia GPU_NVIDIA_OPEN=yes HYBRID_GPU=yes IGPU_VENDOR=intel IGPU_BUS_ID=PCI:0:2:0 DGPU_BUS_ID=PCI:1:0:0
hybrid-amd GPU_VENDOR=nvidia GPU_NVIDIA_OPEN=yes HYBRID_GPU=yes IGPU_VENDOR=amd IGPU_BUS_ID=PCI:5:0:0 DGPU_BUS_ID=PCI:1:0:0
lts KERNEL_PACKAGE=lts
asus ENABLE_ASUSCTL=yes
hyprland ENABLE_HYPRLAND=yes
devices ENABLE_FINGERPRINT=yes ENABLE_THUNDERBOLT=yes ENABLE_SENSORS=yes ENABLE_WWAN=yes ENABLE_BLUETOOTH=yes ENABLE_PRINTING=yes ENABLE_FLATPAK=yes
umpc UMPC_DETECTED=1 UMPC_VENDOR=GPD UMPC_MODEL=P4 UMPC_PANEL_ORIENTATION=right_side_up UMPC_FBCON_ROTATE=1 UMPC_VIDEO_CONNECTOR=eDP-1 UMPC_ALC287_QUIRK=1 UMPC_GPD_FAN=1
ssh-zram ENABLE_SSH=yes SWAP_TYPE=zram
L
xargs -P 3 -d '\n' -I{} bash -c 'eval "evaluate {}"' < "${W}/list" | sort | tee "${W}/result"
echo "NixOS ${RELEASE}: $(grep -c '^OK' "${W}/result" || true) of $(wc -l < "${W}/list") accepted"
[[ "$(grep -c '^OK' "${W}/result" || true)" == "$(wc -l < "${W}/list")" ]]
