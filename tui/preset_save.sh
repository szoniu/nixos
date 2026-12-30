#!/usr/bin/env bash
source "${LIB_DIR}/protection.sh"

screen_preset_save() {
    # "No" skips the export, ESC goes back. Treating both as "next" left no way
    # out of a summary that reported configuration errors.
    local yn_rc=0
    dialog_yesno "Save Preset" \
        "Export configuration as a reusable preset?\n\nNo = continue without saving, ESC = go back." || yn_rc=$?
    case "${yn_rc}" in
        0) ;;
        1) return "${TUI_NEXT}" ;;
        *) return "${TUI_BACK}" ;;  # 128 from gum, 255 from dialog
    esac
    local file
    file="/root/nixos-preset-$(date +%Y%m%d).conf"
    while true; do
        file=$(dialog_inputbox "Preset File" "Save preset to:" "${file}") || return "${TUI_BACK}"
        if [[ -z "${file}" ]]; then
            dialog_msgbox "Save Preset" "No path given — preset not saved."
            return "${TUI_NEXT}"
        fi
        if preset_export "${file}"; then break; fi
        dialog_msgbox "Not Saved" \
            "The preset could not be saved to:\n${file}\n\nGive the path of a file, in a directory that can be written to." \
            || return "${TUI_BACK}"
    done
    dialog_msgbox "Saved" "Preset saved to: ${file}"
    return "${TUI_NEXT}"
}
