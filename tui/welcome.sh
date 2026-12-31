#!/usr/bin/env bash
source "${LIB_DIR}/protection.sh"

screen_welcome() {
    dialog_msgbox "Welcome" "Welcome to the ${INSTALLER_NAME} v${INSTALLER_VERSION}

This wizard will guide you through the complete installation
of NixOS with KDE Plasma 6 desktop.

What this installer will do:
  * Detect your hardware (CPU, GPU, disks)
  * Partition and format your disk
  * Generate configuration.nix
  * Run nixos-install
  * Set up KDE Plasma desktop with SDDM

Requirements:
  * Root access
  * UEFI boot mode
  * Working internet connection
  * At least 30 GiB free disk space

Press OK to check prerequisites and continue." || return "${TUI_ABORT}"

    # Architecture gate — checked FIRST, before anything touches the disk. This
    # installer is x86_64 only; on aarch64/ARM (Surface Laptop 7 / Snapdragon X,
    # ARM laptops & SBCs) it would wipe the disk then fail. NOT bypassable.
    if ! is_supported_arch; then
        dialog_msgbox "Unsupported architecture" \
"Detected CPU architecture: $(uname -m 2>/dev/null || echo unknown)

This installer supports ONLY amd64 / x86-64.

ARM/aarch64 machines — including the Microsoft Surface Laptop 7 and other
Qualcomm Snapdragon X laptops, ARM laptops and SBCs — are NOT supported:
the nixos-install path, x86_64 channel and bundled tools are all x86-64.
Proceeding would wipe the disk and then fail.

Installation aborted. No changes were made to any disk."
        return "${TUI_ABORT}"
    fi

    local -a errors=() warnings=()

    is_root || errors+=("Not running as root.")
    is_efi  || errors+=("Not booted in UEFI mode.")
    has_network || warnings+=("No network connectivity detected.")
    command -v nixos-install &>/dev/null || errors+=("nixos-install not found. Are you on a NixOS live ISO?")
    local release; release=$(nixpkgs_release) || errors+=("No nixpkgs here to install NixOS from.")

    # Low-RAM warning
    local ram_mb
    ram_mb=$(awk '/^MemTotal:/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null) || ram_mb=4096
    if (( ram_mb <= 4096 )); then
        warnings+=("Low RAM detected (${ram_mb} MiB). zram swap is strongly recommended.")
        # Auto-select zram for low-RAM systems
        SWAP_TYPE="zram"
        export SWAP_TYPE
    fi

    local status_text="Prerequisite Check Results:\n\n"
    is_root 2>/dev/null && status_text+="  [OK] Running as root\n"
    is_efi 2>/dev/null && status_text+="  [OK] UEFI boot mode\n"
    has_network 2>/dev/null && status_text+="  [OK] Network connectivity\n"
    command -v nixos-install &>/dev/null && status_text+="  [OK] nixos-install available\n"
    [[ -n "${release}" ]] && status_text+="  [OK] NixOS ${release}: what will be installed\n"
    status_text+="  [OK] Dialog backend: ${DIALOG_CMD:-unknown}\n"

    local w; for w in "${warnings[@]}"; do status_text+="\n  [!!] ${w}\n"; done
    local has_errors=0
    local e; for e in "${errors[@]}"; do status_text+="\n  [FAIL] ${e}\n"; has_errors=1; done

    if [[ ${has_errors} -eq 1 ]]; then
        status_text+="\nCritical errors found."
        dialog_msgbox "Prerequisites — FAILED" "${status_text}"
        [[ "${FORCE:-0}" != "1" ]] && return "${TUI_ABORT}"
        dialog_yesno "Force Mode" "Prerequisites failed but --force is set.\nContinue anyway?" || return "${TUI_ABORT}"
    else
        [[ ${#warnings[@]} -gt 0 ]] && status_text+="\nWarnings found but can proceed."
        dialog_msgbox "Prerequisites — OK" "${status_text}"
    fi

    return "${TUI_NEXT}"
}
