#!/usr/bin/env bash
source "${LIB_DIR}/protection.sh"

screen_flakes_select() {
    local on_yes="on" on_no="off" choice
    if [[ "${USE_FLAKES:-yes}" == "no" ]]; then on_yes="off"; on_no="on"; fi

    # Not dialog_yesno: whiptail has no Esc, and without Cancel there is no way back
    choice=$(dialog_radiolist "Nix Flakes" \
        "yes" "Enable — reproducible builds, recommended for most users" "${on_yes}" \
        "no"  "Do not enable (they are still called experimental)" "${on_no}") || return "${TUI_BACK}"
    [[ -z "${choice}" ]] && return "${TUI_BACK}"

    USE_FLAKES="${choice}"
    export USE_FLAKES

    einfo "Flakes: ${USE_FLAKES}"
    return "${TUI_NEXT}"
}
