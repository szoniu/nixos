#!/usr/bin/env bash
# preset.sh — Export/import presets with hardware overlay
source "${LIB_DIR}/protection.sh"

readonly -a PRESET_HW_VARS=(
    CPU_VENDOR CPU_MODEL CPU_CORES
    GPU_VENDOR GPU_DEVICE_ID GPU_DEVICE_NAME GPU_DRIVER GPU_NVIDIA_OPEN
    HYBRID_GPU IGPU_VENDOR IGPU_DEVICE_NAME IGPU_BUS_ID
    DGPU_VENDOR DGPU_DEVICE_NAME DGPU_BUS_ID
    ASUS_ROG_DETECTED
    TARGET_DISK ESP_PARTITION ROOT_PARTITION SWAP_PARTITION ESP_REUSE LUKS_PARTITION
    ROOT_UUID ESP_UUID SWAP_UUID
    # How the panel is mounted: taken along, the picture lay on its side on another computer
    UMPC_DETECTED UMPC_VENDOR UMPC_MODEL UMPC_PANEL_ORIENTATION UMPC_VIDEO_CONNECTOR
    UMPC_FBCON_ROTATE UMPC_ALC287_QUIRK UMPC_GPD_FAN
)

preset_export() {
    local file="$1"
    mkdir -p "$(dirname "${file}")" || return 1
    if [[ -d "${file}" ]]; then eerror "${file} is a directory"; return 1; fi
    # A new file first: when it cannot be written whole, the old one stays as it was
    # Readable for everybody (mktemp makes it 0600): there are no hashes in it, and on the
    # live system it is copied off by the user nixos, root cannot log in over SSH
    local new
    new=$(mktemp "${file}.XXXXXX") || return 1
    {
        echo "#!/usr/bin/env bash"
        echo "# NixOS TUI Installer Preset"
        echo "# Exported: $(date -Iseconds)"
        echo "# Version: ${INSTALLER_VERSION}"
        echo "#"
        echo "# Hardware-specific (re-detected on import):"
        local hw; for hw in "${PRESET_HW_VARS[@]}"; do
            [[ -n "${!hw+x}" ]] && echo "# ${hw}=${!hw@Q}"
        done
        echo ""
        echo "# --- Portable configuration ---"
        local var; for var in "${CONFIG_VARS[@]}"; do
            local is_hw=0
            local hw2; for hw2 in "${PRESET_HW_VARS[@]}"; do [[ "${var}" == "${hw2}" ]] && { is_hw=1; break; }; done
            [[ ${is_hw} -eq 1 ]] && continue
            if [[ -n "${!var+x}" ]]; then echo "${var}=${!var@Q}"; fi
        done
        # Written last: on a full disk this line fails, and with it the whole block. The
        # loop alone ends well when the last variable of the list is not set.
        echo "# --- End ---"
    } > "${new}" && chmod 644 "${new}" && mv -f "${new}" "${file}" || { rm -f "${new}"; return 1; }
    einfo "Preset exported to ${file}"
}

preset_import() {
    local file="$1"
    [[ -f "${file}" ]] || { eerror "Preset not found: ${file}"; return 1; }

    local -A saved_hw=()
    local hw; for hw in "${PRESET_HW_VARS[@]}"; do
        [[ -n "${!hw+x}" ]] && saved_hw["${hw}"]="${!hw}"
    done

    config_load "${file}" || return 1

    for hw in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${saved_hw[${hw}]+x}" ]]; then
            printf -v "${hw}" '%s' "${saved_hw[${hw}]}"
            export "${hw?}"
        fi
    done
    einfo "Preset imported from ${file}"
}
