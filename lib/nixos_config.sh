#!/usr/bin/env bash
# nixos_config.sh — Generate /etc/nixos/configuration.nix from installer config
source "${LIB_DIR}/protection.sh"

# _require_config_inside — /etc/nixos as a link to a directory with an absolute path
#
# In the running system that is fine (/home/jan/dotfiles/nixos), from here it leads into the
# live system: to nowhere, or to a directory that is lost with the next start.
_require_config_inside() {
    local dir="${MOUNTPOINT}/etc/nixos" real root
    real=$(realpath -m "${dir}") && root=$(realpath -m "${MOUNTPOINT}") || return 0
    if [[ "${real}" == "${root}"/* ]]; then return 0; fi
    die "/etc/nixos is a link to $(readlink "${dir}" || echo "${real}"), which leads out of the new system from here. Nothing was written. Make it a relative link (ln -sfn ../home/... ${dir}), or put a directory in its place, and run ./install.sh --resume."
}

# generate_nixos_config — Build the full configuration.nix
generate_nixos_config() {
    local config_dir="${MOUNTPOINT}/etc/nixos" release text kept
    # Before the file is opened: half of one would look like a configuration
    if ! release=$(nixpkgs_release); then
        if [[ "${DRY_RUN}" != "1" ]]; then
            die "Cannot tell which NixOS release nixos-install would install: there is no nixpkgs, or it does not say. Start from the NixOS installation medium and run --resume."
        fi
        ewarn "[DRY-RUN] Cannot tell which NixOS release it would be: no nixpkgs here"
        release="release of nixpkgs"
    fi
    if [[ "${DRY_RUN}" != "1" ]]; then _require_config_inside; fi
    mkdir -p "${config_dir}"

    einfo "Generating configuration.nix..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would generate configuration.nix"
        _write_configuration_nix "${release}"
        return 0
    fi

    text=$(_write_configuration_nix "${release}")
    if ! kept=$(_replace_configuration "${config_dir}/configuration.nix" "${text}" 2>&1); then
        eerror "${kept}"
        die "configuration.nix could not be written: ${kept##*: }. What was there before is as it was. Put that right (a full disk needs some room) and run ./install.sh --resume."
    fi
    einfo "configuration.nix generated"
    if [[ -n "${kept}" ]]; then einfo "The configuration.nix that was there is kept as ${kept}"; fi
}

# _replace_configuration <file> <text> — Write the file, and keep the one that is there
#
# Its owner can have changed it, and nobody else has a copy (nixos#10). So it is never written
# over: it gets a second name, and the new one, complete, is renamed to the first. A copy
# made this way takes no room and is never half of one. Of a link it is the link itself:
# what that leads to is in another place when seen from the live medium.
# Prints where the copy is when there is one, and the reason when it fails.
_replace_configuration() {
    local file="$1" new kept n=1
    new=$(mktemp "${file%/*}/.configuration.nix.XXXXXX") || return 1
    if ! { printf '%s\n' "$2" > "${new}" && chmod 644 "${new}"; }; then rm -f "${new}"; return 1; fi
    if [[ ! -L "${file}" ]] && cmp -s "${new}" "${file}"; then rm -f "${new}"; return 0; fi

    if [[ -L "${file}" || -s "${file}" ]]; then
        while [[ -e "${file}.backup-${n}" || -L "${file}.backup-${n}" ]]; do (( n++ )); done
        kept="/etc/nixos/${file##*/}.backup-${n}"
        # For the last window, which can be that of a later --resume. Written down first: that
        # one finds the new file in place, and would know of no copy.
        if ! { mkdir -p "${CHECKPOINT_DIR}" && echo "${kept}" >> "${CHECKPOINT_DIR}/${KEPT_CONFIGURATIONS}" &&
               checkpoint_settle && ln -PT "${file}" "${file}.backup-${n}"; }; then rm -f "${new}"; return 1; fi
        echo "${kept}"
    fi
    # Without this the new name can reach the disk before what is in the file
    if ! { sync -f "${new}" && mv -fT "${new}" "${file}"; }; then rm -f "${new}"; return 1; fi
}

# _generate_hardware_config — nixos-generate-config, without the configuration.nix it writes
#
# It writes one where there is none, and nobody needs a copy of that. Looked at anew with every
# try: after a failure the user can have put a file there from the shell.
_generate_hardware_config() {
    local template="${MOUNTPOINT}/etc/nixos/configuration.nix"
    if [[ -e "${template}" || -L "${template}" ]]; then template=""; fi
    nixos-generate-config --root "${MOUNTPOINT}" || return
    if [[ -n "${template}" ]]; then rm -f "${template}"; fi
}

# run_nixos_generate_config — Let NixOS detect hardware
run_nixos_generate_config() {
    einfo "Running nixos-generate-config..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would run nixos-generate-config"
        return 0
    fi

    _require_config_inside
    try "Generating hardware configuration" _generate_hardware_config

    # Back up the generated hardware-configuration.nix
    if [[ -f "${MOUNTPOINT}/etc/nixos/hardware-configuration.nix" ]]; then
        einfo "hardware-configuration.nix generated by NixOS"
    fi
}

# _repair_interrupted_store — Make good what a cut-off nixos-install has left behind
#
# A path counts as valid as soon as the database of the store says so, and nobody waits
# for its files to reach the disk. After a power cut they can be empty, the list of kernel
# modules among them. nixos-install does not look into a valid path: it ends with success,
# and the system does not start, or a program is missing in it.
#
# Emptied is only a store this installation has begun (NEW_STORE_ON_TARGET). A @nix that
# was kept from an earlier NixOS has generations in it that nobody can download again.
_repair_interrupted_store() {
    # Mounted, and with a name: without one this would be the store of the live system
    [[ "${DRY_RUN:-0}" != "1" ]] && mountpoint -q "${MOUNTPOINT:?}" || return 0
    local mark="${MOUNTPOINT}${NEW_STORE_ON_TARGET}"
    if [[ ! -e "${MOUNTPOINT}/nix/var/nix/db/db.sqlite" ]]; then
        if [[ -z "$(ls -A "${MOUNTPOINT}/nix/store" 2>/dev/null)" ]]; then
            mkdir -p "${mark%/*}"; touch "${mark}"; sync -f "${mark}" 2>/dev/null || sync
        fi
        return 0
    fi
    # A store that was here before, and nothing has been interrupted
    if [[ ! -e "${mark}" && "${_KEEP_DISK:-0}" != "1" ]]; then return 0; fi

    einfo "Checking what the interrupted nixos-install has left (this reads all of it)..."
    local rc=0
    nix-store --store "${MOUNTPOINT}" --verify --check-contents --repair >> "${LOG_FILE}" 2>&1 || rc=$?
    # What an earlier try has noted is settled now, or noted anew
    skipped_step_forget "Repairing the Nix store"
    if [[ ${rc} -eq 0 ]]; then return 0; fi

    if [[ ! -e "${mark}" ]]; then
        ewarn "Some paths in /nix are damaged and could not be repaired. They may be of the NixOS that was here before."
        printf '%s\t%s\tcmd: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "Repairing the Nix store" \
            "nix-store --verify --check-contents --repair" >> "${SKIPPED_LOG}" || true
        return 0
    fi
    has_network || die "The interrupted installation is damaged, and there is no network to repair it. Nothing was deleted. Connect to the network and run ./install.sh --resume again."
    # Something made here, which no server has. All of it was put there by nixos-install,
    # which does it again.
    _empty_new_store
}

# _empty_new_store — Everything out of /nix of the new system, and of nothing else
_empty_new_store() {
    local store="${MOUNTPOINT:?}/nix" source
    if [[ -n "$(findmnt -rn -o TARGET 2>/dev/null | grep -F "${store}/" || true)" ]]; then
        die "Something is mounted below ${store}, so it is not emptied. Nothing was deleted. Unmount it and run ./install.sh --resume again."
    fi
    if mountpoint -q "${store}"; then
        source=$(findmnt -rn -o SOURCE "${store}" 2>/dev/null | tail -1) || source=""
        same_device "${source%%\[*}" "${ROOT_PARTITION:-}" || \
            die "${store} is on ${source:-another disk}, not on ${ROOT_PARTITION:-the root partition}, so it is not emptied. Nothing was deleted."
    fi
    ewarn "Not everything could be repaired, so all of it is downloaded again"
    chmod -R u+w "${store}" 2>/dev/null || true
    find "${store}" -xdev -mindepth 1 -delete 2>/dev/null || true
    [[ -z "$(find "${store}" -xdev -mindepth 1 2>/dev/null | head -1 || true)" ]] || \
        die "${store} could be emptied only in part. The interrupted installation cannot be continued. To install again, run ./install.sh"
}

# _mend_kernels — Kernels on the ESP that are not what is in the store
#
# The script that installs GRUB copies a kernel only when there is no file by that name, and
# it does not wait for the disk either: an empty one from before the power cut stays. After
# nixos-install, when the store is whole. Not deleted before it: a file of that name can be
# the good kernel of another NixOS on the same ESP. One whose original is not in our store
# is certainly not ours.
_mend_kernels() {
    local file name dir rest
    for file in "${MOUNTPOINT}"/boot/kernels/*; do
        [[ -f "${file}" ]] || continue
        name="${file##*/}"
        for dir in "${MOUNTPOINT}/nix/store/${name%%-*}"-*; do
            rest="${name#"${dir##*/}"-}"
            if [[ -d "${dir}" && "${rest}" != "${name}" && -s "${dir}/${rest}" ]] && ! cmp -s "${file}" "${dir}/${rest}"; then
                ewarn "Damaged by the interruption: /boot/kernels/${name}"
                try "Copying ${name} to the ESP again" cp -f "${dir}/${rest}" "${file}"
                break
            fi
        done
    done
}

# _refuse_older_medium — No stateVersion newer than the NixOS that gets installed
#
# configuration.nix is from the medium the installation was started with, the packages are
# from this one. With an older one the services would set their data up the old way and
# later take it for data of the newer release.
_refuse_older_medium() {
    local written release
    written=$(sed -n 's/^[[:space:]]*system\.stateVersion = "\([0-9][0-9]\.[0-9][0-9]\)";.*/\1/p' "${MOUNTPOINT}/etc/nixos/configuration.nix" 2>/dev/null | tail -1) || true
    if [[ -z "${written}" ]]; then return 0; fi
    release=$(nixpkgs_release) || release=""
    if [[ "${release}" < "${written}" ]]; then
        die "The configuration on the disk is for NixOS ${written}, and this medium has ${release:-no release that it would say}. Start the installation medium of ${written} or a newer one and run --resume."
    fi
}

# run_nixos_install — Execute nixos-install
run_nixos_install() {
    einfo "Running nixos-install..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would run nixos-install"
        return 0
    fi

    _refuse_older_medium
    _repair_interrupted_store
    # nixos-install puts it back at the end. From an earlier time it would call this one done,
    # also when it fails and is skipped.
    rm -f "${MOUNTPOINT}/etc/NIXOS"
    try "Installing NixOS" nixos-install --root "${MOUNTPOINT}" --no-root-passwd
    _mend_kernels

    einfo "nixos-install completed"
}

# _drop_account_leftovers — What a power cut leaves behind passwd and the activation
#
# They write a new /etc/shadow next to the old one and rename it: shadow.cioXXXXXX (passwd)
# and .tempXXXXX (NixOS). Cut in between, the finished system would keep a copy with
# password hashes for good. With a lock passwd refuses to work.
_drop_account_leftovers() {
    local file left
    for file in passwd shadow group gshadow subuid subgid; do
        for left in "${MOUNTPOINT}/etc/${file}".cio?????? "${MOUNTPOINT}/etc/${file}+" "${MOUNTPOINT}/etc/${file}".[0-9]* "${MOUNTPOINT}/etc/${file}.lock"; do
            # A lock has the number of a process: passwd.4711. passwd.20261230 or shadow.1.bak
            # is a copy somebody has made.
            if [[ "${left##*/}" =~ \.[0-9] && ! "${left##*/}" =~ \.[0-9]{1,7}$ ]]; then continue; fi
            if [[ -f "${left}" || -L "${left}" ]]; then rm -f "${left}"; fi
        done
    done
    rm -f "${MOUNTPOINT:?}"/etc/.temp?????
}

# set_nixos_passwords — Set passwords after install
set_nixos_passwords() {
    einfo "Setting user passwords..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would set passwords"
        return 0
    fi

    _drop_account_leftovers

    # nixos-enter modifies PATH (chroot environment). Save and restore
    # to prevent host commands (date, ls) from disappearing after exit.
    local saved_path="${PATH}"

    # Root password
    if [[ "${ROOT_PASSWORD_SET:-}" == "yes" ]]; then
        einfo "You will be prompted to set the root password."
        nixos-enter --root "${MOUNTPOINT}" -- passwd root </dev/tty
        export PATH="${saved_path}"
    fi

    # User password
    if [[ -n "${USERNAME:-}" && "${USER_PASSWORD_SET:-}" == "yes" ]]; then
        einfo "You will be prompted to set the password for ${USERNAME}."
        nixos-enter --root "${MOUNTPOINT}" -- passwd "${USERNAME}" </dev/tty
        export PATH="${saved_path}"
    fi
}

# _write_configuration_nix <release> — Output the full configuration.nix
_write_configuration_nix() {
    local release="$1"
    cat << 'NIXHEAD'
# /etc/nixos/configuration.nix
# Generated by NixOS TUI Installer
# Edit this file to define your system configuration.
# Run `sudo nixos-rebuild switch` after changes.

{ config, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
  ];

NIXHEAD

    # --- Bootloader ---
    _nix_bootloader

    # --- Kernel ---
    _nix_kernel

    # --- CPU microcode ---
    _nix_microcode

    # --- UMPC quirks (GPD/Chuwi portrait panels, ALC287, GPD fan) ---
    _nix_umpc

    # --- Swap ---
    _nix_swap

    # --- Networking ---
    _nix_networking

    # --- Locale / Timezone ---
    _nix_locale

    # --- Users ---
    _nix_users

    # --- Desktop ---
    _nix_desktop

    # --- Hyprland ecosystem ---
    _nix_hyprland

    # --- GPU ---
    _nix_gpu

    # --- Audio ---
    _nix_audio

    # --- System packages ---
    _nix_packages

    # --- Peripherals ---
    _nix_peripherals

    # --- Services ---
    _nix_services

    # --- Nix settings ---
    _nix_settings

    # --- State version ---
    cat << NIXFOOT

  # DO NOT CHANGE — tracks the NixOS release at install time
  system.stateVersion = "${release}";
}
NIXFOOT
}

_nix_kernel() {
    case "${KERNEL_PACKAGE:-default}" in
        latest)
            echo "  boot.kernelPackages = pkgs.linuxPackages_latest;"
            echo "" ;;
        lts)
            echo "  boot.kernelPackages = pkgs.linuxPackages;"
            echo "" ;;
        zen)
            echo "  boot.kernelPackages = pkgs.linuxPackages_zen;"
            echo "" ;;
    esac
}

# _nix_microcode — CPU microcode updates (security/stability fixes from the CPU
# vendor). Pulled from redistributable firmware; enabling it is recommended on
# all real hardware. Vendor inferred from CPU_MARCH (set by detect_cpu).
_nix_microcode() {
    case "${CPU_MARCH:-generic}" in
        intel)
            echo "  hardware.enableRedistributableFirmware = true;"
            echo "  hardware.cpu.intel.updateMicrocode = true;"
            echo "" ;;
        amd)
            echo "  hardware.enableRedistributableFirmware = true;"
            echo "  hardware.cpu.amd.updateMicrocode = true;"
            echo "" ;;
    esac
}

# _nix_umpc — Declarative UMPC quirks for GPD Pocket/Win and Chuwi MiniBook X.
# NixOS is declarative: instead of writing scripts into the target system (as
# the Gentoo installer does in lib/umpc.sh), everything is expressed as Nix
# attributes that nixos-install materializes.
#   - Panel rotation: boot.kernelParams (fbcon=rotate + video=...:panel_orientation)
#   - ALC287 Auto-Mute disable: systemd.services.alc287-unmute (oneshot)
#   - SDDM X11 greeter rotation: services.xserver.displayManager.setupCommands (xrandr)
#   - GPD fan: a comment pointing at gpd-fan-daemon (no auto-install, declarative)
_nix_umpc() {
    [[ "${UMPC_DETECTED:-0}" == "1" ]] || return 0

    echo "  # --- UMPC quirks: ${UMPC_VENDOR} ${UMPC_MODEL} ---"

    # Panel rotation (MOST IMPORTANT): fbcon for early console + panel_orientation
    # for KMS-aware compositors (KWin, Mutter). Without this the first boot shows
    # the image rotated because the panel is mounted physically rotated relative
    # to the casing. Only emit when a panel orientation was determined.
    if [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
        echo "  boot.kernelParams = ["
        echo "    \"fbcon=rotate:${UMPC_FBCON_ROTATE}\""
        echo "    \"video=${UMPC_VIDEO_CONNECTOR}:panel_orientation=${UMPC_PANEL_ORIENTATION}\""
        echo "  ];"
    fi

    # ALC287 Auto-Mute disable. ALC287 on Pocket 4 (and many AMD Phoenix
    # laptops) ships with Auto-Mute enabled, which routes audio nowhere unless
    # a headphone jack is sensed correctly — jack detection on this codec is
    # unreliable, so speakers stay silent. Fix: disable Auto-Mute via amixer at
    # boot. Declared as a oneshot systemd unit so it runs every boot after the
    # sound stack is up. amixer comes from pkgs.alsa-utils referenced directly.
    if [[ "${UMPC_ALC287_QUIRK:-0}" == "1" ]]; then
        cat << 'NIX'

  # ALC287 Auto-Mute disable (UMPC speakers are silent without this).
  systemd.services.alc287-unmute = {
    description = "Disable ALC287 Auto-Mute and unmute outputs";
    after = [ "sound.target" ];
    wants = [ "sound.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.alsa-utils}/bin/amixer -c 0 sset 'Auto-Mute Mode' Disabled || true
      for ctl in 'Master' 'Speaker' 'Headphone' 'PCM'; do
        ${pkgs.alsa-utils}/bin/amixer -c 0 sset "$ctl" unmute || true
        ${pkgs.alsa-utils}/bin/amixer -c 0 sset "$ctl" '100%' || true
      done
    '';
  };
NIX
    fi

    # SDDM X11 greeter rotation. The kernel panel_orientation quirk rotates the
    # fbcon console and is honored by Wayland sessions, but SDDM's greeter runs
    # on Xorg which ignores panel_orientation — so the login screen alone stays
    # portrait. Rotate it with xrandr via setupCommands. Xorg names the panel
    # without the DRM suffix (e.g. "eDP" not "eDP-1"), so auto-detect the
    # connected output. fbcon rotate -> xrandr: 1=right, 2=inverted, 3=left.
    if [[ -n "${UMPC_FBCON_ROTATE:-}" && "${UMPC_FBCON_ROTATE}" != "0" ]]; then
        local rot=""
        case "${UMPC_FBCON_ROTATE}" in
            1) rot="right" ;;
            2) rot="inverted" ;;
            3) rot="left" ;;
        esac
        if [[ -n "${rot}" ]]; then
            cat << NIX

  # Rotate the SDDM X11 greeter to match the UMPC panel (Xorg ignores the
  # kernel panel_orientation quirk; the Wayland session honors it on its own).
  services.xserver.displayManager.setupCommands = ''
    _out=\$(\${pkgs.xorg.xrandr}/bin/xrandr | \${pkgs.gawk}/bin/awk '/ connected/{print \$1; exit}')
    [ -n "\$_out" ] && \${pkgs.xorg.xrandr}/bin/xrandr --output "\$_out" --rotate ${rot}
  '';
NIX
        fi
    fi

    # GPD fan: NixOS is declarative and there is no in-tree gpd-fan-daemon
    # module, so emit guidance rather than a POST-INSTALL script. Fans run on
    # ACPI defaults until the daemon is set up (usable, just louder).
    if [[ "${UMPC_GPD_FAN:-0}" == "1" ]]; then
        cat << 'NIX'

  # GPD fan control: fans currently run on ACPI defaults (louder than Windows).
  # For smarter fan curves, package gpd-fan-driver (kernel module) +
  # gpd-fan-daemon (https://github.com/Cryolitia/gpd-fan-daemon) as a Nix
  # overlay/derivation and run it via a systemd service, or check whether a
  # `hardware.gpd`-style option exists in your nixpkgs revision.
NIX
    fi

    echo ""
}

_nix_swap() {
    case "${SWAP_TYPE:-none}" in
        zram)
            cat << 'NIX'
  # Swap: zram
  zramSwap.enable = true;

NIX
            ;;
    esac
}

_nix_bootloader() {
    if [[ "${BOOTLOADER_TYPE:-systemd-boot}" == "grub" ]]; then
        cat << 'NIX'
  # --- Bootloader (GRUB — multi-boot support) ---
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "nodev";
  boot.loader.grub.efiSupport = true;
  boot.loader.grub.useOSProber = true;
  boot.loader.efi.canTouchEfiVariables = true;
NIX
    else
        cat << 'NIX'
  # --- Bootloader ---
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
NIX
    fi

    if [[ "${ENCRYPTION:-none}" == "luks" ]]; then
        local luks_uuid
        luks_uuid=$(get_uuid "${LUKS_PARTITION:-}") || \
            die "The UUID of the encrypted partition ${LUKS_PARTITION:-(none is set)} cannot be read, and without it the new system would not find its root. configuration.nix is as it was. Check that the disk is connected and run ./install.sh --resume."
        cat << NIX

  # LUKS encryption
  boot.initrd.luks.devices."cryptroot" = {
    device = "/dev/disk/by-uuid/${luks_uuid}";
  };
NIX
    fi

    echo ""
}

_nix_networking() {
    cat << NIX
  # --- Networking ---
  networking.hostName = "${HOSTNAME:-nixos}";
  networking.networkmanager.enable = true;
NIX

    if [[ "${ENABLE_SSH:-no}" == "yes" ]]; then
        cat << 'NIX'
  services.openssh.enable = true;
  services.openssh.settings.PermitRootLogin = "prohibit-password";
NIX
    fi

    echo ""
}

_nix_locale() {
    local tz="${TIMEZONE:-Europe/Warsaw}"
    local loc="${LOCALE:-en_US.UTF-8}"
    local km="${KEYMAP:-us}"

    cat << NIX
  # --- Locale & Timezone ---
  time.timeZone = "${tz}";
  i18n.defaultLocale = "${loc}";
  i18n.extraLocaleSettings = {
    LC_MESSAGES = "${loc}";
    LC_TIME = "${loc}";
  };
  console.keyMap = "${km}";
NIX

    # The desktop and its login screen do not read the console keymap
    local xkb
    xkb=$(_xkb_layout "${km}")
    if [[ -n "${xkb}" ]]; then echo "  services.xserver.xkb.layout = \"${xkb}\";"; fi

    echo ""
}

# _xkb_layout — Layout of the desktop for console keymap $1, nothing when not known
#
# The names differ (uk is gb), so only the ones the wizard offers. ru is left out:
# a password in Latin letters could not be typed on the login screen.
_xkb_layout() {
    case "$1" in
        us|de|fr|es|pl|br) echo "$1" ;;
        uk) echo "gb" ;;
        jp106) echo "jp" ;;
    esac
}

_nix_users() {
    cat << 'NIX'
  # --- Users ---
  users.mutableUsers = true;
NIX

    if [[ -n "${USERNAME:-}" ]]; then
        local groups="${USER_GROUPS:-wheel,networkmanager,audio,video}"
        # Convert comma-separated to nix list
        local nix_groups
        nix_groups=$(echo "${groups}" | tr ',' '\n' | sed 's/^/    "/' | sed 's/$/"/')

        cat << NIX

  users.users.${USERNAME} = {
    isNormalUser = true;
    description = "${USERNAME}";
    extraGroups = [
${nix_groups}
    ];
    # Password set interactively via set_nixos_passwords() after install
  };
NIX
    fi

    echo ""
}

_nix_hyprland() {
    if [[ "${ENABLE_HYPRLAND:-no}" != "yes" ]]; then
        return 0
    fi
    cat << 'NIX'
  # --- Hyprland ecosystem ---
  programs.hyprland = {
    enable = true;
    xwayland.enable = true;
  };
NIX

    echo ""
}

_nix_desktop() {
    local desktop="${DESKTOP_TYPE:-kde}"

    if [[ "${desktop}" == "gnome" ]]; then
        cat << 'NIX'
  # --- Desktop: GNOME ---
  services.displayManager.gdm.enable = true;
  services.displayManager.gdm.wayland = true;
  services.desktopManager.gnome.enable = true;

  # XDG portal for Wayland
  xdg.portal.enable = true;
NIX
    else
        cat << 'NIX'
  # --- Desktop: KDE Plasma ---
  services.displayManager.sddm.enable = true;
  services.displayManager.sddm.wayland.enable = true;
  services.desktopManager.plasma6.enable = true;

  # XDG portal for Wayland
  xdg.portal.enable = true;
NIX
    fi

    if [[ "${ENABLE_PRINTING:-no}" == "yes" ]]; then
        cat << 'NIX'

  # Printing
  services.printing.enable = true;
NIX
    fi

    if [[ "${ENABLE_BLUETOOTH:-no}" == "yes" ]]; then
        cat << 'NIX'

  # Bluetooth
  hardware.bluetooth.enable = true;
  hardware.bluetooth.powerOnBoot = true;
NIX
    fi

    echo ""
}

_nix_gpu() {
    local vendor="${GPU_VENDOR:-unknown}"

    case "${vendor}" in
        nvidia)
            cat << 'NIX'
  # --- GPU: NVIDIA ---
  hardware.graphics.enable = true;
  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia = {
    modesetting.enable = true;
    powerManagement.enable = false;
    nvidiaSettings = true;
NIX
            if [[ "${GPU_NVIDIA_OPEN:-no}" == "yes" ]]; then
                cat << 'NIX'
    open = true;
NIX
            else
                cat << 'NIX'
    open = false;
NIX
            fi
            cat << 'NIX'
    package = config.boot.kernelPackages.nvidiaPackages.stable;
  };
NIX

            # Hybrid GPU: NVIDIA PRIME offload
            if [[ "${HYBRID_GPU:-no}" == "yes" ]]; then
                local igpu_bus="${IGPU_BUS_ID:-}"
                local dgpu_bus="${DGPU_BUS_ID:-}"
                cat << 'NIX'

  # Hybrid GPU: NVIDIA PRIME render offload
  hardware.nvidia.prime = {
NIX
                if [[ "${IGPU_VENDOR:-}" == "intel" && -n "${igpu_bus}" ]]; then
                    echo "    intelBusId = \"${igpu_bus}\";"
                elif [[ "${IGPU_VENDOR:-}" == "amd" && -n "${igpu_bus}" ]]; then
                    echo "    amdgpuBusId = \"${igpu_bus}\";"
                fi
                [[ -n "${dgpu_bus}" ]] && echo "    nvidiaBusId = \"${dgpu_bus}\";"
                cat << 'NIX'
    offload = {
      enable = true;
      enableOffloadCmd = true;
    };
  };
NIX
            fi
            ;;
        amd)
            cat << 'NIX'
  # --- GPU: AMD ---
  hardware.graphics.enable = true;
  hardware.graphics.extraPackages = with pkgs; [
    amdvlk
    rocmPackages.clr.icd
  ];
NIX
            ;;
        intel)
            cat << 'NIX'
  # --- GPU: Intel ---
  hardware.graphics.enable = true;
  hardware.graphics.extraPackages = with pkgs; [
    intel-media-driver
    intel-vaapi-driver
  ];
NIX
            ;;
    esac

    echo ""
}

_nix_peripherals() {
    local has_peripherals=0

    if [[ "${ENABLE_FINGERPRINT:-no}" == "yes" ]]; then
        has_peripherals=1
        cat << 'NIX'

  # Fingerprint reader
  services.fprintd.enable = true;
NIX
    fi

    if [[ "${ENABLE_THUNDERBOLT:-no}" == "yes" ]]; then
        has_peripherals=1
        cat << 'NIX'

  # Thunderbolt
  services.hardware.bolt.enable = true;
NIX
    fi

    if [[ "${ENABLE_SENSORS:-no}" == "yes" ]]; then
        has_peripherals=1
        cat << 'NIX'

  # IIO sensor proxy (2-in-1 tablets)
  hardware.sensor.iio.enable = true;
NIX
    fi

    if [[ "${ENABLE_WWAN:-no}" == "yes" ]]; then
        has_peripherals=1
        cat << 'NIX'

  # WWAN/LTE modem
  networking.modemmanager.enable = true;
NIX
    fi

    # Not "&& echo": as the last command it is the function's result, and a machine
    # without any of these devices ended the installer here without a word
    if [[ ${has_peripherals} -eq 1 ]]; then echo ""; fi
}

_nix_audio() {
    cat << 'NIX'
  # --- Audio: PipeWire ---
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;
  };
NIX

    echo ""
}

_nix_packages() {
    cat << 'NIX'
  # --- System packages ---
  environment.systemPackages = with pkgs; [
    # Core tools
    vim
    wget
    curl
    git
    htop
    unzip
    file
    pciutils
    usbutils
NIX

    # Hyprland ecosystem packages
    if [[ "${ENABLE_HYPRLAND:-no}" == "yes" ]]; then
        cat << 'NIX'
    # Hyprland ecosystem
    hyprpaper
    hypridle
    hyprlock
    waybar
    wofi
    mako
    grim
    slurp
    wl-clipboard
    brightnessctl
NIX
    fi

    # Desktop extras
    local extras="${DESKTOP_EXTRAS:-}"
    if [[ -n "${extras}" ]]; then
        local pkg
        local cleaned
        cleaned=$(echo "${extras}" | tr -d '"')
        for pkg in ${cleaned}; do
            echo "    ${pkg}"
        done
    fi

    # Extra packages from user
    if [[ -n "${EXTRA_PACKAGES:-}" ]]; then
        local pkg
        for pkg in ${EXTRA_PACKAGES}; do
            echo "    ${pkg}"
        done
    fi

    cat << 'NIX'
  ];
NIX

    if [[ "${ENABLE_FLATPAK:-no}" == "yes" ]]; then
        cat << 'NIX'

  # Flatpak
  services.flatpak.enable = true;
NIX
    fi

    echo ""
}

_nix_services() {
    cat << 'NIX'
  # --- Misc services ---
  services.fwupd.enable = true;
NIX

    if [[ "${ENABLE_ASUSCTL:-no}" == "yes" ]]; then
        cat << 'NIX'

  # ASUS ROG/TUF support
  services.asusd.enable = true;
  services.asusd.enableUserService = true;
NIX
    fi

    echo ""
}

_nix_settings() {
    if [[ "${USE_FLAKES:-yes}" == "yes" ]]; then
        cat << 'NIX'
  # --- Nix settings ---
  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    auto-optimise-store = true;
  };
NIX
    else
        cat << 'NIX'
  # --- Nix settings ---
  nix.settings = {
    auto-optimise-store = true;
  };
NIX
    fi
    cat << 'NIX'

  # Garbage collection
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  # Allow unfree packages (needed for NVIDIA drivers, vscode, etc.)
  nixpkgs.config.allowUnfree = true;  # TODO: make conditional on GPU_VENDOR=nvidia or unfree packages
NIX

    echo ""
}
