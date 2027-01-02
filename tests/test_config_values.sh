#!/usr/bin/env bash
# tests/test_config_values.sh — A config is read, never run (nixos#6)
#
# --install without --config takes a file of a fixed name from /tmp, where anybody can put
# one, and a preset can come from somebody else. The installer runs as root.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _NIXOS_INSTALLER=1 SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${T}/no-data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/preset.sh"
source "${TUI_DIR}/preset_load.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

RAN="${T}/ran"
F="${T}/preset.conf"
# _loads <line> — loaded? ran something? what are HOSTNAME and KEYMAP now?
_loads() {
    (
        rm -f "${RAN}"; HOSTNAME=before KEYMAP=de
        printf '%s\n' "KEYMAP='pl'" "$1" > "${F}"
        rc=0; config_load "${F}" >/dev/null 2>&1 || rc=$?
        echo "${rc} $([[ -e "${RAN}" ]] && echo RAN || echo quiet) ${HOSTNAME} ${KEYMAP}"
    )
}
# _value <variable> — what it is after F has been loaded
_value() { ( unset "$1"; config_load "${F}" >/dev/null 2>&1 || echo "refused"; echo "${!1-unset}" ); }

echo "=== A line that is not plain text: nothing of the file is taken ==="
for _line in "HOSTNAME=\"\$(touch ${RAN})\"" "HOSTNAME=\`touch ${RAN}\`" "HOSTNAME=x\$(touch ${RAN})" "HOSTNAME=x; touch ${RAN}" \
             "HOSTNAME=x touch ${RAN}" "HOSTNAME=x#\$(touch ${RAN})" "HOSTNAME \$(touch ${RAN})='x'" "HOSTNAME='x'\$(touch ${RAN})" \
             "HOSTNAME=<(touch ${RAN})" "HOSTNAME=\$'x'\$(touch ${RAN})" "HOSTNAME=(\$(touch ${RAN}))" "HOSTNAME=x&touch ${RAN}" \
             "HOSTNAME=\"\${KEYMAP:=\$(touch ${RAN})}\"" "export HOSTNAME=\$(touch ${RAN})" "HOSTNAME='x" \
             $'export\tHOSTNAME='"\$(touch ${RAN})" "HOSTNAME[\$(touch ${RAN})]=x" "HOSTNAME+=\$(touch ${RAN})" \
             "HOSTNAME='x'"$'\r'"#\$(touch ${RAN})" "HOSTNAME='x'"$'\v'"#;touch ${RAN}" "HOSTNAME='x'"$'\f'"#\$(touch ${RAN})" $'\r'"HOSTNAME=x"; do
    assert_eq "refused: $(printf '%q' "${_line//${RAN}/F}")" "1 quiet before de" "$(_loads "${_line}")"
done
assert_eq "an unknown name is skipped, not run" "0 quiet before pl" "$(_loads "NOBODY=\$(touch ${RAN})")"

printf '%s\n' "HOSTNAME='two" "lines'" > "${F}"
assert_eq "a value over two lines: told to put it on one" "1" "$( ( config_load "${F}" 2>&1 || true ) | grep -c 'Line 1 .*HOSTNAME.* on one line' || true)"

echo "=== Text that would become a command later on ==="
for _line in "SWAP_SIZE_MIB='a[\$(touch ${RAN})]'" "SWAP_SIZE_MIB='08'" "KEYMAP='\$(touch ${RAN})'" "TIMEZONE='\`touch ${RAN}\`'" \
             "USERNAME='x;touch ${RAN}'" "USERNAME='x -o'" "USERNAME='-d'" "ROOT_PARTITION='/dev/sda1 -o bind /etc'" "ESP_PARTITION='-t'" "USER_GROUPS='wheel;touch ${RAN}'" "EXTRA_PACKAGES='vim & touch ${RAN}'" \
             "EXTRA_PACKAGES='vim | sh'" "EXTRA_PACKAGES='vim --repository http://x/'" "DESKTOP_EXTRAS='-X /tmp/x'" "DESKTOP_EXTRAS='\"vim\" \"-X\"'" "BTRFS_SUBVOLUMES='@:/:a\"b:/srv'" 'BTRFS_SUBVOLUMES='"'@:/:a\\b:/srv'" 'BTRFS_SUBVOLUMES='"'@:/:\${x}:/srv'" "LOCALE=\$'C\\ntouch ${RAN}'" "HOSTNAME='a b*'" "GPU_DEVICE_NAME=\$'two\\nlines'" \
             "UMPC_PANEL_ORIENTATION='right_side_up init=/bin/sh'" "SHRINK_NEW_SIZE_MIB='1+1'" \
             "EXTRA_PACKAGES='vim ]; x = [ y'" "EXTRA_PACKAGES='(import /tmp/x)'"; do
    assert_eq "refused: $(printf '%q' "${_line//${RAN}/F}")" "1 quiet before de" "$(_loads "${_line}")"
done

echo "=== What is loaded ==="
assert_eq "a file from Windows" "0 quiet box pl" "$(_loads "HOSTNAME='box'"$'\r')"
assert_eq "a plain word" "0 quiet box-1 pl" "$(_loads 'HOSTNAME=box-1')"
assert_eq "double quotes, spaces at the end, a comment" "0 quiet box pl" "$(_loads 'HOSTNAME="box"   # mine: $(no)')"
assert_eq "an empty value" "0 quiet  pl" "$(_loads 'HOSTNAME=')"
assert_eq "export in front" "0 quiet box pl" "$(_loads $'export \t HOSTNAME=\'box\'')"
assert_eq "the last line without its end" "last" "$(printf "KEYMAP='pl'\nHOSTNAME='last'" > "${F}"; _value HOSTNAME)"
while IFS='=' read -r _name _text; do
    [[ -n "${_name}" ]] || continue
    printf '%s=%s\n' "${_name}" "${_text@Q}" > "${F}"
    assert_eq "${_name}: ${_text}" "${_text}" "$(_value "${_name}")"
done <<'GOOD'
BTRFS_SUBVOLUMES=@:/:@home:/home:@backup (old) [1]:/backup
BTRFS_SUBVOLUMES=@:/:john's $1 `x`:/srv
TARGET_DISK=/dev/disk/by-id/nvme-X_1.2
LOCALE=ca_ES.UTF-8@valencia
TIMEZONE=America/New York
TIMEZONE=America/Port-au-Prince
DETECTED_OSES_SERIALIZED=/dev/sda1=Windows 11 (system)|/dev/sda2=Debian GNU/Linux 13
SWAP_SIZE_MIB=4096
USERNAME=jan_k-1
USER_GROUPS=wheel, audio
ROOT_PARTITION=/dev/mapper/cryptroot
DESKTOP_EXTRAS=firefox kdePackages.kate
IGPU_BUS_ID=PCI:0:2:0
GOOD
# An older version kept the quotes whiptail puts around every item. Refused, an interrupted
# installation would lose its settings, the hashes of the passwords among them.
printf '%s\n' "TARGET_DISK='/dev/sda'" "DESKTOP_EXTRAS='\"firefox\" \"kate\"'" "EXTRA_PACKAGES='btop htop'" > "${F}"
assert_eq "lists with the quotes of whiptail in them: loaded without" "firefox kate|btop htop" "$(_value DESKTOP_EXTRAS)|$(_value EXTRA_PACKAGES)"
assert_eq "…and --resume does not call them damaged" "yes" "$(config_is_safe "${F}" 2>/dev/null && echo yes || echo no)"
# Without these "htop" would be a command
assert_eq "quotes that hold the value together stay" "vim htop|vim htop" "$(echo 'EXTRA_PACKAGES="vim htop"' > "${F}"; _value EXTRA_PACKAGES)|$(echo "EXTRA_PACKAGES='vim'\" \"'htop'" > "${F}"; _value EXTRA_PACKAGES)"
# There the older version has "bluetooth" among the packages, and says "no" to it in its own
# setting (nixos#8). Nix knows no such package. A word somebody has typed has no quotes.
printf '%s\n' "EXTRA_PACKAGES='\"btop\" \"bluetooth\" printing \"hyprland-ecosystem\" htop'" "ENABLE_BLUETOOTH='no'" "ENABLE_HYPRLAND='no'" "ENABLE_PRINTING='no'" "USERNAME='jan'" > "${F}"
assert_eq "the same in EXTRA_PACKAGES: the packages stay there, what is none is turned on" "btop printing htop|yes yes no|jan" \
    "$(_value EXTRA_PACKAGES)|$(_value ENABLE_BLUETOOTH) $(_value ENABLE_HYPRLAND) $(_value ENABLE_PRINTING)|$(_value USERNAME)"
assert_eq "…and --resume does not lose the account with it" "yes" "$(config_is_safe "${F}" 2>/dev/null && echo yes || echo no)"
assert_eq "…only features: no package is left" "|yes" "$(echo "EXTRA_PACKAGES='\"bluetooth\"'" > "${F}"; _value EXTRA_PACKAGES)|$(_value ENABLE_BLUETOOTH)"
assert_eq "…an option or a command in quotes is still refused" "1 quiet before de|1 quiet before de|1 quiet before de" \
    "$(_loads "EXTRA_PACKAGES='\"vim\" \"-X\"'")|$(_loads "EXTRA_PACKAGES='\"\$(touch ${RAN})\"'")|$(_loads "EXTRA_PACKAGES='\"x]\$(touch ${RAN})\"'")"
# The wizard no longer asks for a channel (nixos#7): files that still name one are loaded
assert_eq "a file of an older version with NIXOS_CHANNEL: the rest is taken" "0 quiet before pl" "$(_loads "NIXOS_CHANNEL='nixos-24.11'")"
assert_eq "…and it is not a setting any more" "unset yes" "$(_value NIXOS_CHANNEL) $(config_is_safe "${F}" 2>/dev/null && echo yes || echo no)"
# An empty copy would load as a config without a single setting in it. ulimit -f stands in
# for the full disk.
echo "HOSTNAME='box'" > "${F}"
assert_eq "no room in /tmp: refused, not loaded as an empty one" "1 before" \
    "$( ( HOSTNAME=before LOG_FILE=/dev/null; trap '' XFSZ; ulimit -f 0; rc=0; config_load "${F}" >/dev/null 2>&1 || rc=$?; echo "${rc} ${HOSTNAME}" ) )"
assert_eq "…and --resume is told that it is not the file" "2" \
    "$( ( LOG_FILE=/dev/null; trap '' XFSZ; ulimit -f 0; rc=0; config_is_safe "${F}" >/dev/null 2>&1 || rc=$?; echo "${rc}" ) )"
for _f in "${SCRIPT_DIR}"/presets/*.conf; do
    [[ -f "${_f}" ]] || continue
    assert_eq "the example $(basename "${_f}")" "0" "$( ( rc=0; config_load "${_f}" >/dev/null 2>&1 || rc=$?; echo "${rc}" ) )"
done
# Whatever config_save writes about people, systems and devices has to come back
for _text in "it's" 'a"b' 'back\slash' $'a\ttab' $'\e[2J' 'żółć $HOME `x`' "'" "\\'" ' ' '; (x) #'; do
    ( GPU_DEVICE_NAME="${_text}"; config_save "${F}" ) >/dev/null 2>&1
    assert_eq "round trip: ${_text@Q}" "${_text@Q}" "$( ( GPU_DEVICE_NAME=""; config_load "${F}" >/dev/null 2>&1 || true; echo "${GPU_DEVICE_NAME@Q}" ) )"
    assert_eq "…also in the C locale" "${_text@Q}" "$( ( export LC_ALL=C; GPU_DEVICE_NAME=""; config_load "${F}" >/dev/null 2>&1 || true; unset LC_ALL; echo "${GPU_DEVICE_NAME@Q}" ) )"
done

echo "=== What the wizard cannot save so that it loads again is said on the summary ==="
# _summary <variable> <value> — what validate_config says about it
_summary() { ( printf -v "$1" '%s' "$2"; DRY_RUN=1 validate_config 2>/dev/null || true ) | grep -- "- $1 " || true; }
assert_eq "a value that would be refused later" "1" "$(_summary EXTRA_PACKAGES 'vim (x)' | grep -c 'must not contain' || true)"
assert_eq "quotes typed in" "1" "$(_summary EXTRA_PACKAGES '"vim"' | grep -c 'must not contain' || true)"
assert_eq "a size typed with a zero in front" "- SWAP_SIZE_MIB has to be a number" "$(_summary SWAP_SIZE_MIB 04096)"
assert_eq "a good one is not mentioned" "" "$(_summary EXTRA_PACKAGES 'vim htop')"

echo "=== The real way in: install.sh --install, the file waits at its fixed place ==="
printf '%s\n' "TARGET_DISK='/dev/null'" "HOSTNAME=x\$(touch ${RAN})" > "${CONFIG_FILE}"; rm -f "${RAN}"
rc=0; out=$(bash "${SCRIPT_DIR}/install.sh" --install --dry-run --non-interactive 2>&1 < /dev/null) || rc=$?
assert_eq "the installer stops, nothing is run" "stopped quiet" "$([[ ${rc} -ne 0 ]] && echo stopped || echo "went on") $([[ -e "${RAN}" ]] && echo RAN || echo quiet)"
assert_eq "…and says which line and why" "yes" "$([[ "${out}" == *"Line 2 of ${CONFIG_FILE}: the value of HOSTNAME is not plain text"* ]] && echo yes || echo "no: ${out}")"
assert_eq "…without leaving a copy" "0" "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name '*config-safe*' -newer "${CONFIG_FILE}" 2>/dev/null | wc -l | tr -d ' ')"

echo "=== Whose file it is: the one of a fixed name in /tmp can be anybody's ==="
# ls that gives the file to another user, as only root could
mkdir -p "${T}/owner"
printf '#!/bin/sh\nPATH="${PATH#*:}" ls "$@" | awk -v o="${OWNER}" -v m="${MODE:-}" '\''{ if (o != "") $3 = o; if (m != "") $1 = m; print }'\''\n' > "${T}/owner/ls"; chmod +x "${T}/owner/ls"
# _ours <owner> <who runs it> [who has asked for sudo] — yes or no
_ours() {
    ( export PATH="${T}/owner:${PATH}" OWNER="$1" MODE="${MODE:-}"; unset SUDO_UID DOAS_USER; if [[ -n "${3:-}" ]]; then SUDO_UID="$3"; fi; if [[ -n "${DOAS:-}" ]]; then DOAS_USER="${DOAS}"; fi
      id() { echo 1234; }; eval "$(declare -f config_is_ours | sed "s/\${EUID}/$2/g")"; if config_is_ours "${F}"; then echo yes; else echo no; fi )
}
echo "HOSTNAME='box'" > "${F}"; chmod 600 "${F}"
assert_eq "root's" "yes" "$(_ours 0 0)"
assert_eq "of the one who has asked for sudo" "yes" "$(_ours 1000 0 1000)"
assert_eq "…or for doas" "yes" "$(DOAS=jan _ours 1234 0)"
assert_eq "of somebody else" "no no" "$(_ours 1001 0 1000) $(DOAS=jan _ours 1001 0)"
assert_eq "root by su: nobody has said who asked" "no" "$(_ours 1000 0)"
assert_eq "without root: one's own, and no word of sudo counts" "yes no" "$(_ours 1000 1000) $(_ours 1001 1000 1001)"
assert_eq "others can write to it" "no no" "$(MODE=-rw-rw---- _ours 0 0) $(MODE=-rw-----w- _ours 0 0)"
assert_eq "a link leads anywhere" "no" "$(ln -s "${F}" "${T}/link"; F="${T}/link"; _ours 0 0)"
printf '%s\n' "TARGET_DISK='/dev/null'" "NOBODY='x'" > "${CONFIG_FILE}"; chmod 600 "${CONFIG_FILE}"
_install() { PATH="${T}/owner:${PATH}" OWNER="$1" bash "${SCRIPT_DIR}/install.sh" --install --dry-run --non-interactive "${@:2}" 2>&1 < /dev/null || true; }
assert_eq "--install stops at somebody else's, before it is read" "1 0" "$(_install 4321 > "${T}/out"; grep -c 'was not written by root or by you' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
assert_eq "…reads one's own" "0 1" "$(_install "" > "${T}/out"; grep -c 'was not written by' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
assert_eq "…and one that is named, whoever wrote it" "0 1" "$(_install 4321 --config "${CONFIG_FILE}" > "${T}/out"; grep -c 'was not written by' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
# Somebody could put it there between the check and the reading
assert_eq "one that is not there: stopped by the check, not by the reading" "stopped" \
    "$( ( CONFIG_FILE="${T}/none"; require_own_config; echo "went on" ) 2>/dev/null || echo stopped)"

echo "=== Features on the list of packages ==="
source "${TUI_DIR}/extra_packages.sh"
# _chosen <items> — the packages, and what has been turned on
_chosen() {
    ( unset EXTRA_PACKAGES; dialog_checklist() { echo "$C"; }; dialog_inputbox() { echo "$3"; }; C="$1"
      screen_extra_packages >/dev/null 2>&1 || true
      echo "${EXTRA_PACKAGES}|$(for v in HYPRLAND FLATPAK PRINTING BLUETOOTH FINGERPRINT THUNDERBOLT SENSORS WWAN ASUSCTL; do n="ENABLE_${v}"; if [[ "${!n}" == yes ]]; then echo "${v}"; fi; done | paste -sd' ')" )
}
assert_eq "a package is a package, a feature is turned on" "btop fd|BLUETOOTH" "$(_chosen "btop bluetooth fd")"
assert_eq "every one of them" "|HYPRLAND FLATPAK PRINTING BLUETOOTH FINGERPRINT THUNDERBOLT SENSORS WWAN ASUSCTL" \
    "$(_chosen "hyprland-ecosystem flatpak printing bluetooth fprintd bolt iio-sensor-proxy modemmanager asusctl")"

echo "=== The preset screen ==="
# _screen <line> — the screen with that preset: its answer, HOSTNAME, the title of the window
_screen() {
    (
        printf '%s\n' "KEYMAP='pl'" "$1" > "${F}"; : > "${T}/window"
        dialog_menu() { echo file; }; dialog_inputbox() { echo "${F}"; }
        dialog_yesno() { return 1; }; dialog_msgbox() { printf '%s\n' "$1" "$2" > "${T}/window"; }
        HOSTNAME=mine; rc=0; screen_preset_load >/dev/null 2>&1 || rc=$?
        echo "${rc} ${HOSTNAME} $(head -1 "${T}/window")"
    )
}
assert_eq "a preset with a command: a message and back, nothing is taken" "${TUI_BACK} mine Preset Not Loaded" "$(_screen "HOSTNAME=\$(touch ${RAN})")"
assert_eq "…naming the line and the variable" "1" "$(grep -c 'Line 2 .*HOSTNAME' "${T}/window" || true)"
assert_eq "a good one goes on" "${TUI_NEXT} box " "$(_screen "HOSTNAME='box'")"

echo "=== whiptail puts the chosen items in quotes ==="
# Kept, they would make the config of this very run unreadable
mkdir -p "${T}/bin"; printf '#!/bin/sh\nprintf %%s "\\"firefox\\" \\"kate\\"" >&2\n' > "${T}/bin/whiptail"; chmod +x "${T}/bin/whiptail"
assert_eq "the list comes without them" "firefox kate" "$(DIALOG_CMD="${T}/bin/whiptail"; dialog_checklist "Apps" firefox "Web" on kate "Text" on 2>/dev/null || true)"

echo "=== --resume: a config that would be refused counts as damaged ==="
source "${LIB_DIR}/resume.sh"
printf '%s\n' "#!/usr/bin/env bash" "# a comment" "" "TARGET_DISK='/dev/sda'" "OLD_NAME='x'" > "${F}"
assert_eq "one that config_save has written is fine" "yes" "$(config_is_safe "${F}" 2>/dev/null && echo yes || echo no)"
echo "USERNAME='x;y'" >> "${F}"
assert_eq "a value that does not fit" "text, not safe" "$(_is_plain_config "${F}" && echo text), $(config_is_safe "${F}" 2>/dev/null && echo safe || echo "not safe")"

echo "=== A preset that could not be written is not reported as saved ==="
source "${TUI_DIR}/preset_save.sh"
mkdir -p "${T}/a directory"
# _save <paths, as they are typed> — the answer of the screen and the titles of its windows
_save() {
    (
        printf '%s\n' "$@" > "${T}/typed"; : > "${T}/windows"
        dialog_yesno() { return 0; }; dialog_msgbox() { echo "$1" >> "${T}/windows"; }
        dialog_inputbox() {      # nothing left to type: Esc
            local typed; typed=$(head -1 "${T}/typed")
            tail -n +2 "${T}/typed" > "${T}/rest"; mv -f "${T}/rest" "${T}/typed"
            if [[ -z "${typed}" ]]; then return 1; fi
            echo "${typed}"
        }
        rc=0; screen_preset_save >/dev/null 2>&1 || rc=$?
        echo "${rc} $(tr '\n' '|' < "${T}/windows")"
    )
}
assert_eq "a directory: said so, and asked for the path again" "${TUI_NEXT} Not Saved|Saved|" "$(_save "${T}/a directory" "${T}/my \"preset\" it's żółć.conf")"
assert_eq "…and the second path is where it is" "yes" "$([[ -s "${T}/my \"preset\" it's żółć.conf" ]] && echo yes || echo no)"
assert_eq "a path under a file, then Esc" "${TUI_BACK} Not Saved|" "$(_save "${F}/x.conf")"
assert_eq "whoever is logged in over SSH can copy it: there are no hashes in it" "-rw-r--r--" "$(command ls -l "${T}/my \"preset\" it's żółć.conf" | cut -c1-10)"
# No room for the whole file: the last variable of the list is not set, so nothing after
# the failed write fails. ulimit -f stands in for the full disk.
echo "old" > "${T}/full.conf"
assert_eq "a disk that gets full in the middle" "${TUI_BACK} Not Saved|" \
    "$( trap '' XFSZ; EXTRA_PACKAGES=$(printf 'package-%s ' {1..400}); unset "${CONFIG_VARS[-1]}"; ulimit -f 1; _save "${T}/full.conf" )"
assert_eq "…and the preset that was there is still whole, with nothing left beside it" "old 1" "$(cat "${T}/full.conf") $(find "${T}" -maxdepth 1 -name 'full.conf*' | wc -l | tr -d ' ')"

echo "=== A preset goes to other computers (chimeraos#7) ==="
( UMPC_DETECTED=1 UMPC_VENDOR=GPD UMPC_MODEL="Pocket 4" UMPC_PANEL_ORIENTATION=right_side_up UMPC_VIDEO_CONNECTOR=eDP-1 UMPC_FBCON_ROTATE=1 UMPC_ALC287_QUIRK=1 UMPC_GPD_FAN=1
  preset_export "${T}/gpd.conf" ) >/dev/null 2>&1 || true
assert_eq "one made on a GPD does not take its panel along" "0 yes" "$(grep -c '^UMPC_' "${T}/gpd.conf" || true) $([[ -s "${T}/gpd.conf" ]] && echo yes)"
printf "%s\n" "UMPC_DETECTED='1'" "UMPC_PANEL_ORIENTATION='right_side_up'" > "${T}/old-gpd.conf"
assert_eq "one from an older version: what was found on this computer counts" "0 -" \
    "$( UMPC_DETECTED=0 UMPC_PANEL_ORIENTATION=""; preset_import "${T}/old-gpd.conf" >/dev/null 2>&1; echo "${UMPC_DETECTED} ${UMPC_PANEL_ORIENTATION:--}" )"

echo ""
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
