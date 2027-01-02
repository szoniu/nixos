#!/usr/bin/env bash
# constants.sh — Global constants for the NixOS installer
source "${LIB_DIR}/protection.sh"

readonly INSTALLER_VERSION="1.2.0"
readonly INSTALLER_NAME="NixOS TUI Installer"

# Paths (allow override from environment)
: "${MOUNTPOINT:=/mnt}"
: "${LOG_FILE:=/tmp/nixos-installer.log}"
: "${CHECKPOINT_DIR:=/tmp/nixos-installer-checkpoints}"
: "${CHECKPOINT_DIR_SUFFIX:=/tmp/nixos-installer-checkpoints}"
# Lies next to the checkpoints: where the earlier configuration.nix is kept, one path per line
readonly KEPT_CONFIGURATIONS="kept-configurations"
: "${CONFIG_FILE:=/tmp/nixos-installer.conf}"
# The copy on the disk being installed, for --resume. A fixed name: with
# `--config my.conf` it was saved as my.conf and --resume never found it.
: "${CONFIG_ON_TARGET:=/tmp/nixos-installer.conf}"
# …and a mark: /nix was empty when this installation began to fill it
: "${NEW_STORE_ON_TARGET:=/tmp/nixos-installer.new-store}"
# Name of the encrypted root. Fixed: the installed system is configured with it.
LUKS_NAME="cryptroot"
# Where to look whether a name is taken. Tests use a directory of their own: the
# machine they run on may have a cryptroot, and it must neither be seen nor touched.
MAPPER_DIR="/dev/mapper"
: "${NIXOS_CONFIG_DIR:=/mnt/etc/nixos}"

# Gum backend
: "${GUM_VERSION:=0.17.0}"

# Partition sizes (MiB)
readonly ESP_SIZE_MIB=512
readonly SWAP_DEFAULT_SIZE_MIB=4096

# GPT partition type GUIDs (for sfdisk)
readonly GPT_TYPE_EFI="C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
readonly GPT_TYPE_LINUX="0FC63DAF-8483-4772-8E79-3D69D8477DE4"
readonly GPT_TYPE_SWAP="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"

# Minimum size for NixOS installation (10 GiB)
: "${NIXOS_MIN_SIZE_MIB:=10240}"

# GPU vendor PCI ID prefixes
readonly GPU_VENDOR_NVIDIA="10de"
readonly GPU_VENDOR_AMD="1002"
readonly GPU_VENDOR_INTEL="8086"

# Timeouts
readonly COUNTDOWN_DEFAULT=10

# Exit codes for TUI screens
readonly TUI_NEXT=0
readonly TUI_BACK=1
readonly TUI_ABORT=2

# Checkpoint names
readonly -a CHECKPOINTS=(
    "preflight"
    "disks"
    "nixos_generate"
    "nixos_config"
    "nixos_install"
    "finalize"
)

# Default btrfs layout. Offered by the filesystem screen and filled in by
# config_load when a btrfs config never set one.
readonly BTRFS_DEFAULT_SUBVOLUMES="@:/:@home:/home:@nix:/nix:@var-log:/var/log:@snapshots:/.snapshots"

# What screen_user_config collects and a preset may lack. The preset skip in
# run_wizard stops at that screen when any of these is empty: without
# USER_PASSWORD_SET=yes the installer never asks for the user's password.
readonly -a ACCOUNT_VARS=(USERNAME ROOT_PASSWORD_SET USER_PASSWORD_SET)

# Items on the list of extra packages that are no packages, and what each of them turns on
declare -gA EXTRA_FEATURES=(
    [hyprland-ecosystem]=ENABLE_HYPRLAND
    [flatpak]=ENABLE_FLATPAK
    [printing]=ENABLE_PRINTING
    [bluetooth]=ENABLE_BLUETOOTH
    [fprintd]=ENABLE_FINGERPRINT
    [bolt]=ENABLE_THUNDERBOLT
    [iio-sensor-proxy]=ENABLE_SENSORS
    [modemmanager]=ENABLE_WWAN
    [asusctl]=ENABLE_ASUSCTL
)

# Configuration variable names (for save/load)
readonly -a CONFIG_VARS=(
    USE_FLAKES
    TARGET_DISK
    TARGET_DISK_ID
    PARTITION_SCHEME
    FILESYSTEM
    BTRFS_SUBVOLUMES
    ENCRYPTION
    LUKS_PARTITION
    SWAP_TYPE
    SWAP_SIZE_MIB
    HOSTNAME
    TIMEZONE
    LOCALE
    KEYMAP
    KERNEL_PACKAGE
    DESKTOP_TYPE
    GPU_VENDOR
    GPU_DRIVER
    GPU_NVIDIA_OPEN
    DESKTOP_EXTRAS
    ROOT_PASSWORD_SET
    USERNAME
    USER_PASSWORD_SET
    USER_GROUPS
    ENABLE_SSH
    ENABLE_FLATPAK
    ENABLE_PRINTING
    ENABLE_BLUETOOTH
    ENABLE_HYPRLAND
    EXTRA_PACKAGES
    GPU_DEVICE_NAME
    GPU_DEVICE_ID
    ESP_PARTITION
    ESP_REUSE
    ROOT_PARTITION
    SWAP_PARTITION
    ROOT_UUID       # recorded after partitioning: whose configuration this is,
    ESP_UUID        # and how --resume knows an ESP or swap on another disk
    SWAP_UUID       # after the device names changed
    # Hybrid GPU
    HYBRID_GPU
    IGPU_VENDOR
    IGPU_DEVICE_NAME
    DGPU_VENDOR
    DGPU_DEVICE_NAME
    IGPU_BUS_ID
    DGPU_BUS_ID
    # ASUS ROG
    ASUS_ROG_DETECTED
    ENABLE_ASUSCTL
    # Peripheral detection
    BLUETOOTH_DETECTED
    FINGERPRINT_DETECTED
    ENABLE_FINGERPRINT
    THUNDERBOLT_DETECTED
    ENABLE_THUNDERBOLT
    SENSORS_DETECTED
    ENABLE_SENSORS
    WEBCAM_DETECTED
    WWAN_DETECTED
    ENABLE_WWAN
    # Multi-OS detection
    WINDOWS_DETECTED
    LINUX_DETECTED
    DETECTED_OSES_SERIALIZED
    # Partition shrink
    SHRINK_PARTITION
    SHRINK_PARTITION_FSTYPE
    SHRINK_NEW_SIZE_MIB
    # Bootloader
    BOOTLOADER_TYPE
    # UMPC (GPD Pocket/Win, Chuwi MiniBook X)
    UMPC_DETECTED
    UMPC_VENDOR
    UMPC_MODEL
    UMPC_PANEL_ORIENTATION
    UMPC_VIDEO_CONNECTOR
    UMPC_FBCON_ROTATE
    UMPC_ALC287_QUIRK
    UMPC_GPD_FAN
)
