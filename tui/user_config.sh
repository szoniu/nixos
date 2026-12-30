#!/usr/bin/env bash
source "${LIB_DIR}/protection.sh"

screen_user_config() {
    # Root password
    local answer=0
    dialog_yesno "Root Password" \
        "Set a root password?\n\n(You will be prompted during installation.\nThe default NixOS root has no password.)" || answer=$?
    if [[ ${answer} -gt 1 ]]; then return "${TUI_BACK}"; fi
    if [[ ${answer} -eq 0 ]]; then ROOT_PASSWORD_SET="yes"; else ROOT_PASSWORD_SET="no"; fi
    export ROOT_PASSWORD_SET

    # Regular user
    local username
    username=$(dialog_inputbox "Username" "Enter username:" "${USERNAME:-user}") || return "${TUI_BACK}"
    USERNAME="${username}"; export USERNAME

    USER_PASSWORD_SET="yes"; export USER_PASSWORD_SET

    # Groups
    USER_GROUPS="${USER_GROUPS:-wheel,networkmanager,audio,video}"
    local groups
    groups=$(dialog_inputbox "User Groups" "Groups for ${USERNAME}:" "${USER_GROUPS}") || return "${TUI_BACK}"
    USER_GROUPS="${groups}"; export USER_GROUPS

    # SSH
    answer=0
    dialog_yesno "SSH Server" "Enable SSH server?" || answer=$?
    if [[ ${answer} -gt 1 ]]; then return "${TUI_BACK}"; fi
    if [[ ${answer} -eq 0 ]]; then ENABLE_SSH="yes"; else ENABLE_SSH="no"; fi
    export ENABLE_SSH

    einfo "User: ${USERNAME}, SSH: ${ENABLE_SSH}"
    return "${TUI_NEXT}"
}
