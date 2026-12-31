#!/usr/bin/env bash
# tests/test_timezone.sh — the timezone typed in the wizard is the one that is installed
#
# NixOS has no /usr/share/zoneinfo, its database is in /etc/zoneinfo. The wizard looked only
# in the first place, so on the live ISO it knew no timezone at all and everybody got UTC.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _NIXOS_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log"
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${TUI_DIR}/locale_config.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
# Names that no real database has: the one of this computer must not answer for the test
mkdir -p "${T}/etc/zoneinfo/Testland" "${T}/usr/zoneinfo/Testland"
: > "${T}/etc/zoneinfo/Testland/Warsaw"; : > "${T}/usr/zoneinfo/Testland/Tokyo"

# _typed <timezone> <databases...> — what is saved, and the titles of the windows
_typed() {
    (
        local typed="$1"; shift; ZONEINFO_DIRS=("$@")
        dialog_inputbox() { echo "${typed}"; }; dialog_msgbox() { echo "$1" >> "${T}/windows"; }
        dialog_menu() { echo pl; }; : > "${T}/windows"; unset TIMEZONE
        screen_locale_config > /dev/null 2>&1; echo "${TIMEZONE} [$(cat "${T}/windows")]"
    )
}
assert_eq "the first place is the one of NixOS" "/etc/zoneinfo" "${ZONEINFO_DIRS[0]:-}"
assert_eq "NixOS: only /etc/zoneinfo" "Testland/Warsaw []" "$(_typed Testland/Warsaw "${T}/etc/zoneinfo" "${T}/none")"
assert_eq "another live system: only /usr/share/zoneinfo" "Testland/Tokyo []" "$(_typed Testland/Tokyo "${T}/none" "${T}/usr/zoneinfo")"
assert_eq "a typing error: a message and UTC" "UTC [Warning]" "$(_typed Testland/Warsw "${T}/etc/zoneinfo" "${T}/usr/zoneinfo")"
assert_eq "a directory is no timezone" "UTC [Warning]" "$(_typed Testland "${T}/etc/zoneinfo" "${T}/none")"
assert_eq "no database at all: nobody can tell, so what was typed counts" "Testland/Warsaw []" "$(_typed Testland/Warsaw "${T}/none" "${T}/none2")"
for _bad in "" "two words" 'x"; y' "../zoneinfo/Testland/Warsaw"; do
    assert_eq "no name of a timezone: '${_bad}'" "UTC [Warning] UTC [Warning]" "$(_typed "${_bad}" "${T}/etc/zoneinfo") $(_typed "${_bad}" "${T}/none")"
done

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
