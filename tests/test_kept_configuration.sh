#!/usr/bin/env bash
# tests/test_kept_configuration.sh — configuration.nix is written again, the one that was
# there is kept (nixos#10)
#
# The real generate_nixos_config on real files. Only the commands around it are stubbed.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _NIXOS_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=1
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk hooks nixos_config; do
    source "${LIB_DIR}/${_m}.sh"
done
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '${2:0:200}', got '${3:0:200}'"; (( FAIL++ )) || true
    fi
}
assert_contains() {
    if [[ "$3" == *"$2"* ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — '$2' not in: ${3:0:300}"; (( FAIL++ )) || true
    fi
}

ENCRYPTION=none USERNAME=jan
nix-instantiate() { echo '"27.05"'; }
D="${MOUNTPOINT}/etc/nixos" F="${MOUNTPOINT}/etc/nixos/configuration.nix"
_fresh() { rm -rf "${MOUNTPOINT}"; mkdir -p "${D}"; }
# _write [HOSTNAME] [stubs] — one run of the phase, as install.sh does it: under errexit.
# In a process of its own, so that a stub can end it like a power cut.
_write() {
    set +e
    ( set -e; HOSTNAME="${1:-box}"; eval "${2:-}"; generate_nixos_config ) > "${T}/out" 2>&1
    RC=$?
    set -e
}
_names() { command ls -A "${D}" | paste -sd' ' -; }
_host() { sed -n 's/.*hostName = "\(.*\)";.*/\1/p' "$1"; }

echo "=== What the user has changed is kept ==="
_fresh; _write old; echo '# my change' >> "${F}"; chmod 600 "${F}"; cp -p "${F}" "${T}/mine"
_write new
assert_eq "the new one is written" "0 new" "${RC} $(_host "${F}")"
assert_eq "…the old one lies next to it, to the byte" "same" "$(cmp "${F}.backup-1" "${T}/mine" && echo same)"
assert_eq "…readable for as many as before, the new one for everybody" "600 644" "$(stat -c %a "${F}.backup-1" "${F}" | paste -sd' ')"
assert_eq "…and nothing else is left there" "configuration.nix configuration.nix.backup-1" "$(_names)"
assert_contains "…it says where, by the path in the new system" "kept as /etc/nixos/configuration.nix.backup-1" "$(cat "${T}/out")"

_fresh; printf '{ services.nginx.enable = true; }' > "${F}"
_write new
assert_eq "a file that is not from the installer: kept too" '{ services.nginx.enable = true; }' "$(cat "${F}.backup-1")"

echo "=== The next --resume ==="
echo '# second change' >> "${F}"; _write third
assert_eq "the first copy stays" '{ services.nginx.enable = true; }' "$(cat "${F}.backup-1")"
assert_eq "…the second has a name of its own" "new # second change" "$(_host "${F}.backup-2") $(tail -1 "${F}.backup-2")"
assert_eq "…and the new one is in place" "third" "$(_host "${F}")"

echo "=== Nothing to keep ==="
_fresh; _write box; before=$(stat -c %i "${F}")
_write box
assert_eq "exactly what would be written: no copy, the file is left alone" "0 configuration.nix ${before}" "${RC} $(_names) $(stat -c %i "${F}")"
assert_eq "…and no talk of one" "0" "$(grep -c backup "${T}/out" || true)"
_fresh; : > "${F}"; _write box
assert_eq "an empty one from a power cut" "0 configuration.nix box" "${RC} $(_names) $(_host "${F}")"
_fresh; _write box
assert_eq "none at all" "0 configuration.nix box" "${RC} $(_names) $(_host "${F}")"

# nixos-generate-config writes a configuration.nix when there is none, and leaves one alone
nixos-generate-config() { echo "hw" > "${D}/hardware-configuration.nix"; [[ -e "${F}" || -L "${F}" ]] || echo "# template" > "${F}"; }
_fresh; run_nixos_generate_config 2>/dev/null; _write box
assert_eq "a new installation: its template is not a copy worth keeping" "configuration.nix hardware-configuration.nix" "$(_names)"
_fresh; echo "# mine" > "${F}"; run_nixos_generate_config 2>/dev/null; _write box
assert_eq "…but a file that was there before it is" "# mine" "$(cat "${F}.backup-1")"
_fresh; ln -s /gone/configuration.nix "${F}"; run_nixos_generate_config 2>/dev/null; _write box
assert_eq "…also a link that leads nowhere on the live medium" "/gone/configuration.nix" "$(readlink "${F}.backup-1")"

echo "=== A link instead of a file ==="
# To the installed system this is its own /home, here it is that of the live medium
_fresh; mkdir -p "${T}/live"; echo "of the live medium" > "${T}/live/c.nix"; ln -s "${T}/live/c.nix" "${F}"
_write box
assert_eq "what the link leads to is not written over" "of the live medium" "$(cat "${T}/live/c.nix")"
assert_eq "…the link itself is kept" "${T}/live/c.nix" "$(readlink "${F}.backup-1")"
assert_eq "…and the new one is a file" "file box" "$([[ -L "${F}" ]] && echo link || echo file) $(_host "${F}")"
_fresh; mkdir -p "${MOUNTPOINT}/home/jan"; echo "in my home" > "${MOUNTPOINT}/home/jan/c.nix"; ln -s ../../home/jan/c.nix "${F}"
_write box
assert_eq "a relative one: the same" "in my home|in my home" "$(cat "${MOUNTPOINT}/home/jan/c.nix")|$(cat "${F}.backup-1")"
# Followed from the live medium, a link can lead to a file that only looks like ours
_fresh; _write box; mv "${F}" "${T}/live/c.nix"; ln -s "${T}/live/c.nix" "${F}"
_write box
assert_eq "…also when it leads to just what would be written" "file ${T}/live/c.nix" "$([[ -L "${F}" ]] && echo link || echo file) $(readlink "${F}.backup-1")"

echo "=== The name is taken ==="
_fresh; echo "mine" > "${F}"; echo "one" > "${F}.backup-1"; mkdir "${F}.backup-2"; ln -s /gone "${F}.backup-3"
_write box
assert_eq "by a file, a directory and a dead link: the next free one" "mine" "$(cat "${F}.backup-4")"
assert_eq "…and they stay as they are" "one||/gone" "$(cat "${F}.backup-1")|$(command ls -A "${F}.backup-2")|$(readlink "${F}.backup-3")"
_fresh; echo "mine" > "${F}"; for n in .new .tmp .bak '~' .backup .backup-1.new; do echo "user" > "${F}${n}"; done
_write box
assert_eq "names a program could use on the way: left alone" "6" "$(grep -lx user "${F}".new "${F}".tmp "${F}".bak "${F}~" "${F}".backup "${F}".backup-1.new | wc -l | tr -d ' ')"

echo "=== The power goes in the middle ==="
# Cut off at every command that touches the directory, just before and just after it
for cut in mktemp chmod cmp ln sync mv; do
    for when in before after; do
        _fresh; seq 1 3000 > "${F}"; cp "${F}" "${T}/mine"
        stub="${cut}() { kill -9 \$BASHPID; }"
        if [[ "${when}" == after ]]; then stub="${cut}() { command ${cut} \"\$@\"; kill -9 \$BASHPID; }"; fi
        # A kill inside $(…) ends that shell only; the installer has to stop there as well
        { _write box "${stub}"; } 2>/dev/null
        whole="" half=""
        for f in "${F}" "${F}".backup-*; do
            if [[ ! -e "${f}" ]]; then continue; fi
            if cmp -s "${f}" "${T}/mine"; then whole="whole"; elif [[ "${f}" == *.backup-* || "$(tail -1 "${f}")" != "}" ]]; then half="${f##*/}"; fi
        done
        assert_eq "${when} ${cut}: the user's file is there, no file is half written" "whole " "${whole} ${half}"
        _write box
        assert_eq "…and the next --resume ends well" "0 box yes" "${RC} $(_host "${F}") $(for f in "${F}".backup-*; do if cmp -s "${f}" "${T}/mine"; then echo yes; break; fi; done)"
    done
done

# A process that is killed loses nothing it has written, a disk without power does
_fresh; echo "mine" > "${F}"; : > "${T}/order"
_write box 'for c in ln sync mv; do eval "$c() { echo $c >> \"${T}/order\"; command $c \"\$@\"; }"; done'
assert_eq "both files are on the disk before the new one takes the name" "ln sync mv" "$(paste -sd' ' "${T}/order")"

echo "=== No copy, no new file ==="
# _stopped <stubs> — the user's file, what lies in the directory, and the code
_stopped() { _fresh; echo "mine" > "${F}"; local inode; inode=$(stat -c %i "${F}"); _write box "$1"
    echo "${RC} $(cat "${F}") $([[ "$(stat -c %i "${F}")" == "${inode}" ]] && echo untouched) $(_names)"; }
# /dev/full is a disk without a free byte
full='export LC_ALL=C; mktemp() { ln -s /dev/full "${1%XXXXXX}full"; echo "${1%XXXXXX}full"; }; chmod() { :; }'
assert_eq "the disk is full" "1 mine untouched configuration.nix" "$(_stopped "${full}")"
_stopped "${full}" > /dev/null
assert_contains "…it says why" "could not be written: No space left on device." "$(cat "${T}/out")"
assert_contains "…that nothing was lost" "is as it was" "$(cat "${T}/out")"
assert_contains "…and how to go on" "install.sh --resume" "$(cat "${T}/out")"
no_ln='ln() { echo "ln: failed to create hard link: No space left on device" >&2; return 1; }'
assert_eq "no room for another name" "1 mine untouched configuration.nix" "$(_stopped "${no_ln}")"
_stopped "${no_ln}" > /dev/null
assert_contains "…it says why" "could not be written: No space left on device." "$(cat "${T}/out")"
assert_eq "the new one cannot be put in place" "1 mine untouched" "$(_stopped 'mv() { echo "mv: no" >&2; return 1; }' | cut -d' ' -f1-3)"
_fresh; mkdir "${F}"; echo "x" > "${F}/default.nix"; _write box
assert_eq "a directory by that name: stop, and it stays" "1 default.nix" "${RC} $(command ls -A "${F}")"

echo "=== The last window says where it is ==="
# _to_the_end — the real screen_progress of a --resume that writes configuration.nix again
_to_the_end() {
    (
        MODE=resume ROOT_PARTITION=/dev/x2 TARGET_DISK=/dev/x HOSTNAME=box
        rm -rf "${CHECKPOINT_DIR}"; mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/nixos_generate"
        echo hw > "${D}/hardware-configuration.nix"
        mount_filesystems() { :; }; _require_kept_disk() { :; }; mountpoint() { return 0; }; get_uuid() { echo x; }
        preflight_checks() { :; }; run_nixos_install() { :; }; set_nixos_passwords() { :; }
        log_relocate_to_target() { :; }; sleep() { :; }; clear() { :; }; dialog_infobox() { :; }
        dialog_msgbox() { echo "BOX $1: $2"; }
        screen_progress
    ) 2>/dev/null | grep '^BOX Complete' || true
}
_fresh; echo "mine" > "${F}"
assert_contains "with a copy: its path" "/etc/nixos/configuration.nix.backup-1" "$(_to_the_end)"
_fresh; HOSTNAME=box; _write_configuration_nix 27.05 > "${F}"
assert_eq "without one: not a word" "1 0" "$(_to_the_end | grep -c Complete) $(_to_the_end | grep -c backup || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
