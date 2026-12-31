#!/usr/bin/env bash
# tests/test_infer_config.sh — Test config inference from installed system
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _NIXOS_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/nixos-test-infer.log"
export DRY_RUN=1
export NON_INTERACTIVE=1

TEST_TMPDIR="$(mktemp -d)"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export CHECKPOINT_DIR_SUFFIX="/tmp/nixos-installer-checkpoints"
export CONFIG_FILE="${TEST_TMPDIR}/nixos-installer.conf"
export MOUNTPOINT="${TEST_TMPDIR}/mnt"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/config.sh"

# The installed systems are directories: ${ROOTS}/mnt/<partition>. Commands are
# replaced, not installer functions, so the way to them is the real one.
findmnt() { local d="${ROOTS}/mnt/${*: -1:1}"; d="${ROOTS}/mnt/${d##*/}"; if [[ -d "${d}" ]]; then echo "${d} /"; fi; }
cryptsetup() { return 4; }
blkid() { sed -n "s/^$2 //p" "${UUID_MAP:-/dev/null}"; }

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

# Helper: clear all config vars
clear_config_vars() {
    local var
    for var in "${CONFIG_VARS[@]}"; do
        unset "${var}" 2>/dev/null || true
    done
}

# ================================================================
echo "=== Test 1: Full ext4 + systemd-boot installation ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222-cccc-3333 /dev/sda2
dddd-4444-eeee-5555 /dev/sda3
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
# /etc/fstab
UUID=bbbb-2222-cccc-3333  /      ext4  defaults  0 1
UUID=aaaa-1111            /boot  vfat  defaults  0 2
UUID=dddd-4444-eeee-5555  none   swap  sw        0 0
FSTAB

echo "nixos-test" > "${local_root}/etc/hostname"
ln -sf /usr/share/zoneinfo/Europe/Warsaw "${local_root}/etc/localtime"
echo 'KEYMAP=pl' > "${local_root}/etc/vconsole.conf"
mkdir -p "${local_root}/etc/nixos"
printf '%s\n' '{' '  # users.users.nobody = {' '  users.users.${x} = {' '  users.users.jan_k-1 = {' '    isNormalUser = true;' '  };' '  users.users.second = {' '}' > "${local_root}/etc/nixos/configuration.nix"

rc=0
infer_config_from_partition "/dev/sda2" "ext4" || rc=$?

assert_eq "Return code 0 (sufficient)" "0" "${rc}"
assert_eq "ROOT_PARTITION" "/dev/sda2" "${ROOT_PARTITION:-}"
assert_eq "TARGET_DISK" "/dev/sda" "${TARGET_DISK:-}"
assert_eq "FILESYSTEM" "ext4" "${FILESYSTEM:-}"
assert_eq "ESP_PARTITION" "/dev/sda1" "${ESP_PARTITION:-}"
assert_eq "SWAP_PARTITION" "/dev/sda3" "${SWAP_PARTITION:-}"
assert_eq "SWAP_TYPE" "partition" "${SWAP_TYPE:-}"
assert_eq "HOSTNAME" "nixos-test" "${HOSTNAME:-}"
assert_eq "TIMEZONE" "Europe/Warsaw" "${TIMEZONE:-}"
assert_eq "KEYMAP" "pl" "${KEYMAP:-}"
assert_eq "USERNAME, for the wizard to start from" "jan_k-1" "${USERNAME:-}"
assert_eq "PARTITION_SCHEME" "auto" "${PARTITION_SCHEME:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 2: Btrfs with subvolumes ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222 /dev/sda2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /      btrfs  defaults,subvol=@        0 0
UUID=aaaa-1111  /boot  vfat   defaults                 0 2
UUID=bbbb-2222  /home  btrfs  defaults,subvol=@home    0 0
FSTAB

rc=0
infer_config_from_partition "/dev/sda2" "btrfs" || rc=$?

assert_eq "Return code 0 (sufficient)" "0" "${rc}"
assert_eq "FILESYSTEM btrfs" "btrfs" "${FILESYSTEM:-}"
assert_eq "BTRFS_SUBVOLUMES" "@:/:@home:/home" "${BTRFS_SUBVOLUMES:-}"
assert_eq "ESP at /boot" "/dev/sda1" "${ESP_PARTITION:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 3: Dual-boot (ESP on different disk) ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sdb2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222 /dev/sdb2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /      ext4  defaults  0 1
UUID=aaaa-1111  /boot  vfat  defaults  0 2
FSTAB

rc=0
infer_config_from_partition "/dev/sdb2" "ext4" || rc=$?

assert_eq "Return code 0 (sufficient)" "0" "${rc}"
assert_eq "TARGET_DISK sdb" "/dev/sdb" "${TARGET_DISK:-}"
assert_eq "ESP_PARTITION different disk" "/dev/sda1" "${ESP_PARTITION:-}"
assert_eq "PARTITION_SCHEME dual-boot" "dual-boot" "${PARTITION_SCHEME:-}"
assert_eq "ESP_REUSE" "yes" "${ESP_REUSE:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 4: Missing fstab -> insufficient (no ESP) ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
unset UUID_MAP

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

rc=0
infer_config_from_partition "/dev/sda2" "ext4" || rc=$?

assert_eq "Return code 1 (insufficient — no fstab)" "1" "${rc}"
assert_eq "ROOT_PARTITION still set from args" "/dev/sda2" "${ROOT_PARTITION:-}"
assert_eq "ESP_PARTITION empty" "" "${ESP_PARTITION:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 5: NVMe partition -> correct TARGET_DISK ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/nvme0n1p2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/nvme0n1p1
bbbb-2222 /dev/nvme0n1p2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /      ext4  defaults  0 1
UUID=aaaa-1111  /boot  vfat  defaults  0 2
FSTAB

rc=0
infer_config_from_partition "/dev/nvme0n1p2" "ext4" || rc=$?

assert_eq "Return code 0" "0" "${rc}"
assert_eq "TARGET_DISK nvme" "/dev/nvme0n1" "${TARGET_DISK:-}"
assert_eq "ROOT_PARTITION nvme" "/dev/nvme0n1p2" "${ROOT_PARTITION:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 6: LUKS detection from crypttab ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222 /dev/sda2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /      ext4  defaults  0 1
UUID=aaaa-1111  /boot  vfat  defaults  0 2
FSTAB

cat > "${local_root}/etc/crypttab" <<'CRYPT'
cryptroot UUID=cccc-3333 none luks
CRYPT

rc=0
infer_config_from_partition "/dev/sda2" "ext4" || rc=$?

assert_eq "Return code 0" "0" "${rc}"
assert_eq "ENCRYPTION luks" "luks" "${ENCRYPTION:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 7: XFS filesystem ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222 /dev/sda2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /      xfs   defaults  0 1
UUID=aaaa-1111  /boot  vfat  defaults  0 2
FSTAB

rc=0
infer_config_from_partition "/dev/sda2" "xfs" || rc=$?

assert_eq "Return code 0" "0" "${rc}"
assert_eq "FILESYSTEM xfs" "xfs" "${FILESYSTEM:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 8: ESP at /boot/efi (alternative mount) ==="

clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222 /dev/sda2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /          ext4  defaults  0 1
UUID=aaaa-1111  /boot/efi  vfat  defaults  0 2
FSTAB

rc=0
infer_config_from_partition "/dev/sda2" "ext4" || rc=$?

assert_eq "Return code 0" "0" "${rc}"
assert_eq "ESP_PARTITION from /boot/efi" "/dev/sda1" "${ESP_PARTITION:-}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 8b: no swap in fstab ==="

# Nothing about swap in the system
clear_config_vars
export ROOTS="$(mktemp -d)"
export UUID_MAP="${ROOTS}/uuid_map"

local_root="${ROOTS}/mnt/sda2"
mkdir -p "${local_root}/etc"

cat > "${ROOTS}/uuid_map" <<'MAP'
aaaa-1111 /dev/sda1
bbbb-2222 /dev/sda2
MAP

cat > "${local_root}/etc/fstab" <<'FSTAB'
UUID=bbbb-2222  /          ext4  defaults  0 1
UUID=aaaa-1111  /boot/efi  vfat  defaults  0 2
FSTAB

rc=0
infer_config_from_partition "/dev/sda2" "ext4" || rc=$?
assert_eq "SWAP_TYPE unknown: only configuration.nix would say" "unknown" "${SWAP_TYPE:-unknown}"

rm -rf "${ROOTS}"

# ================================================================
echo ""
echo "=== Test 9: _partition_to_disk helper ==="

assert_eq "sda2 -> sda" "/dev/sda" "$(_partition_to_disk /dev/sda2)"
assert_eq "nvme0n1p3 -> nvme0n1" "/dev/nvme0n1" "$(_partition_to_disk /dev/nvme0n1p3)"
assert_eq "mmcblk0p1 -> mmcblk0" "/dev/mmcblk0" "$(_partition_to_disk /dev/mmcblk0p1)"
assert_eq "vda1 -> vda" "/dev/vda" "$(_partition_to_disk /dev/vda1)"

echo "=== What NixOS itself writes ==="
ROOTS="$(mktemp -d)"; UUID_MAP="${ROOTS}/uuid_map"; local_root="${ROOTS}/mnt/sda3"
printf '%s\n' "E1 /dev/sda1" "S1 /dev/sda2" "R1 /dev/sda3" > "${UUID_MAP}"
mkdir -p "${local_root}/etc/nixos" "${ROOTS}/live"
# The links as they are on an installed system; here they lead to files of the "live" one
printf 'UUID=LIVE / ext4 defaults 0 1\n' > "${ROOTS}/live/fstab"; echo livehost > "${ROOTS}/live/hostname"
ln -s "${ROOTS}/live/fstab" "${local_root}/etc/fstab"; ln -s "${ROOTS}/live/hostname" "${local_root}/etc/hostname"
clear_config_vars
assert_eq "links into the live system are not followed" "" "$(_installed_fstab "${local_root}")"
cat > "${local_root}/etc/nixos/hardware-configuration.nix" <<'NIX'
{ config, lib, pkgs, modulesPath, ... }:
{
  boot.initrd.availableKernelModules = [ "nvme" "xhci_pci" ];
  fileSystems."/" =
    { device = "/dev/disk/by-uuid/R1";
      fsType = "btrfs";
      options = [ "subvol=@" "compress=zstd" ];
    };

  fileSystems."/home" =
    { device = "/dev/disk/by-uuid/R1";
      fsType = "btrfs";
      options = [ "subvol=@home" ];
    };

  fileSystems."/boot" =
    { device = "/dev/disk/by-uuid/E1";
      fsType = "vfat";
      options = [ "fmask=0022" "dmask=0022" ];
    };

  swapDevices =
    [ { device = "/dev/disk/by-uuid/S1"; }
    ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
NIX
echo '  networking.hostName = "from-nix";' > "${local_root}/etc/nixos/configuration.nix"
assert_eq "hardware-configuration.nix read as an fstab" \
    "UUID=R1 / btrfs subvol=@,compress=zstd 0 0|UUID=R1 /home btrfs subvol=@home 0 0|UUID=E1 /boot vfat fmask=0022,dmask=0022 0 0|UUID=S1 none swap sw 0 0" \
    "$(_installed_fstab "${local_root}" | paste -sd'|' -)"
rc=0; infer_config_from_partition /dev/sda3 btrfs >/dev/null 2>&1 || rc=$?
assert_eq "enough to go on without the saved config" "0 /dev/sda1 /dev/sda2 @:/:@home:/home from-nix" \
    "${rc} ${ESP_PARTITION:-} ${SWAP_PARTITION:-} ${BTRFS_SUBVOLUMES:-} ${HOSTNAME:-}"
rm -rf "${ROOTS}"

unset ROOTS UUID_MAP

# Cleanup
rm -rf "${TEST_TMPDIR}"
rm -f "${LOG_FILE}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
