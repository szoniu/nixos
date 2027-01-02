# CLAUDE.md — Kontekst projektu dla Claude Code

## Co to jest

Interaktywny TUI installer NixOS w Bashu. Cel: boot z NixOS Live ISO, sklonować repo, `./install.sh` — i dostać działający desktop KDE Plasma 6.

Kluczowa różnica vs Gentoo installer: NixOS to deklaratywna konfiguracja (`configuration.nix`), binarne paczki, `nixos-install` zamiast stage3+chroot+emerge.

## Architektura

### Jednoprocesowy model

W przeciwieństwie do Gentoo (outer + chroot), NixOS installer jest prostszy:
1. Wizard TUI → konfiguracja
2. Partycjonowanie dysku
3. `nixos-generate-config` → hardware-configuration.nix
4. Generowanie `configuration.nix` z wyborów użytkownika
5. `nixos-install` (robi cały chroot/emerge automatycznie)
6. Ustawienie haseł

### Struktura plików

```
install.sh              — Entry point, parsowanie argumentów, orchestracja
configure.sh            — Wrapper: exec install.sh --configure

lib/
├── protection.sh       — Guard: sprawdza $_NIXOS_INSTALLER
├── constants.sh        — Stałe, ścieżki, CONFIG_VARS[]
├── logging.sh          — elog/einfo/ewarn/eerror/die/die_trace
├── utils.sh            — try (interactive recovery, text fallback, LIVE_OUTPUT via tee), checkpoint_set/reached/validate/migrate_to_target, cleanup_target_disk, infer_config_from_partition, is_root/is_efi/has_network
├── resume.sh           — Wznowienie: skan dysków, przeliczenie nazw partycji, wybór dysku w kreatorze --resume
├── dialog.sh           — Wrapper gum/dialog/whiptail, primitives, wizard runner, bundled gum extraction
├── config.sh           — config_save/load/set/get/dump (${VAR@Q}), validate_config()
├── hardware.sh         — detect_cpu/gpu(multi-GPU/hybrid)/disks/esp/installed_oses, detect_asus_rog, detect_bluetooth/fingerprint/thunderbolt/sensors/webcam/wwan, serialize/deserialize_detected_oses
├── disk.sh             — Dwufazowe: disk_plan_add/add_stdin/show/auto/dualboot → cleanup_target_disk + disk_execute_plan (sfdisk), mount/unmount_filesystems, get_uuid/get_partuuid, shrink helpers (disk_plan_shrink)
├── nixos_config.sh     — KLUCZOWY: generate_nixos_config(), _write_configuration_nix(), _nix_peripherals()
├── hooks.sh            — maybe_exec 'before_X' / 'after_X'
└── preset.sh           — preset_export/import (hardware overlay)

tui/
├── welcome.sh          — Prerequisites (root, UEFI, sieć, nixos-install)
├── preset_load.sh      — skip/file/browse
├── hw_detect.sh        — detect_all_hardware + summary
├── flakes_select.sh    — flakes toggle
├── disk_select.sh      — dysk + scheme (auto/dual-boot/manual) + _shrink_wizard()
├── filesystem_select.sh — ext4/btrfs/xfs + LUKS encryption
├── swap_config.sh      — zram/partition/none
├── network_config.sh   — hostname
├── locale_config.sh    — timezone + locale + keymap
├── kernel_select.sh    — default/latest/lts/zen
├── gpu_config.sh       — nvidia(+open)/amd/intel/none + hybrid GPU display
├── desktop_config.sh   — KDE apps + flatpak/printing/bluetooth toggles
├── user_config.sh      — root pwd, user, grupy, SSH
├── extra_packages.sh   — checklist (extras + conditional hw items) + wolne pole nix packages
├── preset_save.sh      — eksport
├── summary.sh          — validate_config + podsumowanie + YES + countdown
└── progress.sh         — resume detection + infobox (krótkie fazy) + live terminal (nixos-install)

data/                   — Static databases + bundled assets
├── gpu_database.sh     — nvidia_generation(), get_gpu_recommendation(), get_hybrid_gpu_recommendation()
├── dialogrc            — Dark TUI theme (loaded by DIALOGRC in init_dialog)
└── gum.tar.gz          — Bundled gum v0.17.0 binary (static ELF x86-64, ~4.5 MB)

presets/                — desktop-nvidia.conf, desktop-amd.conf, desktop-intel-encrypted.conf
hooks/                  — *.sh.example
tests/                  — shellcheck, test_checkpoint, test_config, test_config_values, test_kept_configuration, test_disk, test_dualboot_partition, test_hybrid_gpu, test_infer_config, test_multiboot, test_nixos_config, test_peripherals, test_preset_wizard, test_resume, test_progress, test_resume_flow, test_luks_container, test_gum_keys, test_bundled_gum, test_preflight, test_shrink, test_validate
```

### lib/nixos_config.sh — najważniejszy moduł

Ten moduł generuje `configuration.nix` z wyborów TUI. Składa się z:
- `_write_configuration_nix()` — główna funkcja, woła pod-generatory
- `_nix_bootloader()` — systemd-boot lub GRUB (multi-boot), LUKS
- `_nix_kernel()` — kernel package selection (latest/lts/zen)
- `_nix_swap()` — zram swap configuration
- `_nix_networking()` — hostname, NetworkManager, SSH
- `_nix_locale()` — timezone, locale, keymap
- `_nix_users()` — user z grupami
- `_nix_desktop()` — Plasma 6, SDDM, printing, bluetooth
- `_nix_gpu()` — NVIDIA (proprietary/open + PRIME offload), AMD (amdvlk), Intel
- `_nix_audio()` — PipeWire
- `_nix_packages()` — systemPackages z extras + extra_packages
- `_nix_hyprland()` — Hyprland ecosystem (`programs.hyprland.enable`, xwayland)
- `_nix_services()` — fwupd, asusd (ASUS ROG)
- `_nix_peripherals()` — fprintd, bolt, iio-sensor-proxy, ModemManager
- `_nix_settings()` — flakes, gc, allowUnfree

### Konwencje (identyczne jak w Gentoo)

- Ekrany TUI: `screen_*()` zwracają 0=next, 1=back, 2=abort
- `try` — interaktywne recovery na błędach, text fallback gdy brak dialog
- Checkpointy — wznowienie po awarii, `checkpoint_validate()` weryfikuje artefakty
- `${VAR@Q}` — bezpieczny quoting w configach
- `(( var++ )) || true` — pod set -e
- `_NIXOS_INSTALLER` — guard w protection.sh
- `--resume` — `try_resume_from_disk` (`lib/resume.sh`): 0 = config + checkpointy, 1 = tylko checkpointy (odczyt z systemu), 2 = nic, 3 = bez odpowiedzi (`RESUME_PROBLEM`); zasady w „Wznowienie”
- Config inference — `infer_config_from_partition()` odczytuje fstab, hostname, timezone, keymap, crypttab

### Hyprland Ecosystem (lib/nixos_config.sh)

`_nix_hyprland()` — generuje sekcję Hyprland w configuration.nix gdy `ENABLE_HYPRLAND=yes`:
- `programs.hyprland = { enable = true; xwayland.enable = true; };`
- Pakiety ekosystemu dodawane warunkowo w `_nix_packages()`: hyprpaper, hypridle, hyprlock, waybar, wofi, mako, grim, slurp, wl-clipboard, brightnessctl
- Opcja w `tui/extra_packages.sh` (tylko gdy desktop)

### GRUB Bootloader (multi-boot)

`BOOTLOADER_TYPE` — `systemd-boot` (domyślny) lub `grub`:
- `_nix_bootloader()` generuje odpowiednią konfigurację
- GRUB: `boot.loader.grub.enable = true; boot.loader.grub.useOSProber = true;` — automatycznie wykrywa Windows i inne Linuxy
- Przydatne dla dual-boot/multi-boot (systemd-boot nie widzi innych OS-ów)
- Ekran TUI "Bootloader" w wizardzie (między locale a kernel)

### Różnice vs Gentoo installer

- Brak `lib/stage3.sh`, `lib/portage.sh`, `lib/kernel.sh`, `lib/bootloader.sh`, `lib/desktop.sh`, `lib/system.sh`, `lib/swap.sh`, `lib/chroot.sh` — NixOS to wszystko robi przez `configuration.nix` + `nixos-install`
- Dodany `lib/nixos_config.sh` — generuje cały Nix config
- Dodany `tui/flakes_select.sh` — pytanie o flakes. Kanału się nie wybiera: `nixos-install` bierze pakiety z `<nixpkgs>` nośnika i stamtąd jest też `system.stateVersion` (`nixpkgs_release`, nie `nixos-version`). Bez tego instalacja się zatrzymuje, a `--resume` nie rusza z nośnika starszego niż wersja na dysku (nixos#7)
- Ekran filesystem ma LUKS encryption toggle
- ESP montowany na `/boot` (nie `/efi`) — konwencja NixOS/systemd-boot
- Brak init system choice — NixOS = systemd always

### gum TUI backend

Third TUI backend alongside `dialog` and `whiptail`. Static binary bundled as `data/gum.tar.gz` (gum v0.17.0, ~4.5 MB). Zero network dependencies.

- `_extract_bundled_gum()` extracts to a new `mktemp -d` directory of this run, `remove_bundled_gum` deletes it on exit. Never a fixed path under `/tmp`: root would run what another user put there (void#47)
- It is called by the shell function `gum()`, `PATH` stays as it was: anybody can read the name of the directory, and in the chroot or once it is deleted that name is free, so a directory made under it would come first for every command
- Detection priority: gum > dialog > whiptail. Opt-out: `GUM_BACKEND=0`
- Desc→tag mapping via parallel arrays (gum 0.17.0 `--label-delimiter` is broken)
- Phantom ESC detection: `EPOCHREALTIME` with 150ms threshold, 3 retries then text fallback
- Terminal response handling: `COLORFGBG="15;0"`, `stty -echo`, `_gum_drain_tty()`

### Hybrid GPU detection

`detect_gpu()` scans ALL GPUs from `lspci -nn` (not just `head -1`). Classification:
- NVIDIA = always dGPU; Intel = always iGPU; AMD — if NVIDIA also present then iGPU, otherwise single
- PCI slot heuristic: bus `00` = iGPU, `01+` = dGPU
- When 2 GPUs: `HYBRID_GPU=yes`, `IGPU_*`, `DGPU_*` set, `GPU_VENDOR`=dGPU vendor
- NixOS config: `hardware.nvidia.prime.offload` for hybrid NVIDIA

ASUS ROG detection: `detect_asus_rog()` — DMI sysfs. Sets `ASUS_ROG_DETECTED=0/1`.

### Peripheral detection

6 detection functions in `lib/hardware.sh`, called from `detect_all_hardware()`:
- `detect_bluetooth()` — `/sys/class/bluetooth/hci*`
- `detect_fingerprint()` — USB vendor IDs (06cb, 27c6, 147e, 138a, 04f3)
- `detect_thunderbolt()` — sysfs + lspci
- `detect_sensors()` — IIO sysfs
- `detect_webcam()` — `/sys/class/video4linux/video*/name`
- `detect_wwan()` — `lspci -nnd 8086:7360`

Configured via nix attributes in `_nix_peripherals()`:
- `services.fprintd.enable = true` — fingerprint
- `services.hardware.bolt.enable = true` — thunderbolt
- `hardware.sensor.iio.enable = true` — IIO sensors
- `networking.modemmanager.enable = true` — WWAN
- `services.asusd.enable = true` — ASUS ROG/TUF (via `_nix_services()`)

Opt-in via checklist in `tui/extra_packages.sh` (visible only when hardware detected).

### Multi-OS detection

`detect_installed_oses()` scans partitions for Windows (NTFS bootmgfw.efi) and Linux (/etc/os-release). Results in `DETECTED_OSES[]` assoc array, serialized to `DETECTED_OSES_SERIALIZED` for config save/load.

### Partition shrink wizard

When dual-boot selected and not enough free space, `_shrink_wizard()` in `tui/disk_select.sh` offers to shrink an existing partition:
- Supported: NTFS, ext4, btrfs (XFS cannot be shrunk)
- Safety: 1 GiB margin, minimum NIXOS_MIN_SIZE_MIB (10 GiB)
- Helpers in `lib/disk.sh`: `disk_get_free_space_mib()` (uses `sfdisk --list-free`), `disk_plan_shrink()` (uses `sfdisk -N` for partition resize)

- **`mount` asks udev what is on a partition** (util-linux 2.42): right after `mkfs` on one that udev knew as empty it ended with "wrong fs type",
  12 times out of 12 on the medium of NixOS (02.01.2027, ext4 and xfs). So `disk_execute_plan` ends with `udevadm settle`.
- **The entry in the partition table is cut only after the filesystem has really become smaller** (void#47): `disk_plan_shrink` reads its size back after every resize, a failed action of the shrinking cannot be skipped (`DISK_CRITICAL`, `TRY_NO_CONTINUE=1` in `try`), and btrfs is told which device (`<devid>:<size>`), because a size alone is for its first one, which can be on another disk.
- **Co nie zostało obejrzane, wymaga `ERASE`** (`_opaque_contents`): lista wymienia typy, do których zagląda `detect_installed_oses`, i te bez systemu, a każdy inny się liczy. Odwrotnie (lista groźnych) część RAID, puli ZFS i bcache wyglądała jak zwykła partycja. Nowy typ w `detect_installed_oses` dopisz też tutaj.
- **Dysk sformatowany w całości nie ma wolnego miejsca:** `sfdisk` bierze pierwszy sektor FAT za pustą tablicę MS-DOS i nowa partycja leżała na plikach. `disk_plan_dualboot` i kreator pytają o to `_filesystem_without_table`. Tylko bez partycji: podpis ISO wgranego kiedyś na dysk zostaje po jego podzieleniu.
- **Zanim cokolwiek zostanie sformatowane, jądro musi widzieć tablicę zapisaną przez `sfdisk`** (`_reread_partition_table`, void#49): gdy coś na dysku jest w użyciu, zostaje przy starej, `/dev/sda2` to wtedy DAWNA druga partycja i `mkfs` szedł po starych granicach, po samym ostrzeżeniu. Teraz próbuje pięć razy i staje.
- **Na dysku MBR `sfdisk --append` bierze pierwsze wolne miejsce, nie największe, a typ z GPT zamienia na 0**, czyli „puste”: Windows pokazałby tam nieprzydzielone miejsce. Dlatego podawany jest początek (`_largest_free_area`) i `type=83`. Przy czterech zajętych miejscach zostaje wnętrze partycji rozszerzonej (`_mbr_room`).
- **Only a partition of the chosen disk is shrunk** (`_partition_number`): `/dev/md2` and `vg-root2` end in a digit too, and partition 2 would be cut.
### Config validation

`validate_config()` in `lib/config.sh` — validates config BEFORE install. Called at entry to `screen_summary()`.
Checks: required variables, enum values (ENCRYPTION ∈ {none, luks}, FILESYSTEM ∈ {ext4, btrfs, xfs}), hostname RFC 1123, block device existence, cross-field consistency.

### Core CONFIG_VARS

```
USE_FLAKES, BOOTLOADER_TYPE
TARGET_DISK, PARTITION_SCHEME, FILESYSTEM, BTRFS_SUBVOLUMES
ENCRYPTION, LUKS_PARTITION
SWAP_TYPE, SWAP_SIZE_MIB
HOSTNAME, TIMEZONE, LOCALE, KEYMAP
KERNEL_PACKAGE
GPU_VENDOR, GPU_DRIVER, GPU_NVIDIA_OPEN, GPU_DEVICE_NAME, GPU_DEVICE_ID
DESKTOP_EXTRAS
ROOT_PASSWORD_SET, USERNAME, USER_PASSWORD_SET, USER_GROUPS
ENABLE_SSH, ENABLE_FLATPAK, ENABLE_PRINTING, ENABLE_BLUETOOTH
ENABLE_HYPRLAND
EXTRA_PACKAGES
ESP_PARTITION, ESP_REUSE, ROOT_PARTITION, SWAP_PARTITION
```

### Extended CONFIG_VARS (hardware detection)

```
HYBRID_GPU, IGPU_VENDOR, IGPU_DEVICE_NAME, DGPU_VENDOR, DGPU_DEVICE_NAME
IGPU_BUS_ID, DGPU_BUS_ID
ASUS_ROG_DETECTED, ENABLE_ASUSCTL
BLUETOOTH_DETECTED, FINGERPRINT_DETECTED, ENABLE_FINGERPRINT
THUNDERBOLT_DETECTED, ENABLE_THUNDERBOLT, SENSORS_DETECTED, ENABLE_SENSORS
WEBCAM_DETECTED, WWAN_DETECTED, ENABLE_WWAN
WINDOWS_DETECTED, LINUX_DETECTED, DETECTED_OSES_SERIALIZED
SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
```

### Wznowienie (`lib/resume.sh`)

- **Jeden instalator naraz** (`take_lock` w `install.sh`, gentoo#28): `/run/nixos-installer.pid` z numerem procesu, brany przed logiem i czymkolwiek innym. Numer po zabitym (`kill -9`) nie blokuje, bo liczy się tylko żywy proces `install.sh`. Plik zostaje pusty, nie znika: na nim `flock` rozstrzyga dwa jednoczesne starty. Bez blokady idą `--help` i `--dry-run`, który ma własny log `…-dry-run.log`. Pułapka wyjścia zdejmuje tylko montowania tego procesu (`_TARGET_MOUNTED`).
- **`--resume` nigdy nie partycjonuje ani nie formatuje** (`_KEEP_DISK` w `tui/progress.sh`): montuje albo kończy komunikatem. Brak punktu `disks`, nieudane montowanie i „nic nie znaleziono” to powody do zatrzymania, nie do nowej instalacji.
- **Gotowego systemu nie wolno nadpisać po cichu.** `--install` zagląda na to, co ma skasować (`_finished_systems`, także gdy nic nie jest zamontowane: na końcu instalacji dysk jest odmontowany przed ostatnim oknem), i wymaga wpisania ERASE; z `--non-interactive` się zatrzymuje. Zamknięta partycja szyfrowana, nieaktywny LVM, root nie do zamontowania i dysk, którego nie da się obejrzeć, liczą się jako „nie da się wykluczyć”. Dual-boot w wolne miejsce pyta tylko o ukończony system. Kreator pyta o ERASE sam. Schemat ręczny niczego nie formatuje, więc nie rusza roota, na którym jest jakikolwiek plik (`_refuse_used_root`, drugi raz po zamontowaniu). Znakiem ukończonego systemu jest punkt kontrolny w /tmp: system używany od dawna mógł go już stracić.
- **Nazwy partycji z zapisanej konfiguracji są nieaktualne po restarcie.** `rebase_on_found_partition` przelicza je od partycji, na której leżą dane. Na tym samym dysku tożsamością jest numer partycji; ESP albo swap na innym dysku tylko po UUID (fstab albo `ESP_UUID`/`SWAP_UUID`), inaczej stop. `ROOT_UUID` mówi, czyja jest konfiguracja.
- **Punkty kontrolne w `/tmp` na dysku to jeszcze nie przerwana instalacja:** ukończony system też je ma (`finalize` = pomijany), tak samo system, z którego uruchomiono instalator. Czytane jest tylko to, co należy do roota i nie jest dowiązaniem.
- **`dialog_text`, nigdy `echo -e`**: `lsblk` pisze znaki sterujące etykiety jako `\x1b`, a `echo -e` robił z nich prawdziwe: obcy dysk mógł wyczyścić ekran nad pytaniem o ERASE.
- **Nieudany `read` z `/dev/tty` to nie odpowiedź**: zniknął terminal. Bez tego lista pytała w kółko, a pole brało swoją podpowiedź.
- **`has_network` to ping albo port 443 serwera**, bez curl i TLS: zegar jest ustawiany później.
- **Błąd zapisu ESP zatrzymuje instalację** (`_sync_esp`). Dalej szła do końca i zapisywała `finalize`, po którym `--resume` odmawia, a system nie startował. musl mówi "I/O error", glibc "Input/output error".
- **`before_disks` rusza po pytaniach o gotowy system, tuż przed `disk_execute_plan`**, nigdy przy `--resume` i na sucho. Wcześniej hak czyszczący dysk kasował system, zanim padło `ERASE`.
- **Root zamontowany przed startem:** najpierw odmontowane ESP, potem `--make-rprivate`. Odcięcie z zamontowanym ESP zostawia jego kopię w usługach nośnika na zawsze (zmierzone w dwóch przestrzeniach nazw).
- **Konfiguracja i preset to dane, nie kod.** `--install` bez `--config` czyta plik o stałej nazwie z `/tmp`, który może podłożyć każdy, a `config_load` go wczytuje jako powłokę. Dlatego przechodzą tylko linie, których wartość jest zwykłym tekstem (`_config_plain_lines`), a jedna zła odrzuca cały plik.
- **Zwykły tekst też potrafi się wykonać później** (`_config_values_fit`): bash liczy `a[$(…)]` w `[[ x -le 0 ]]`. Reszta wartości trafia do `configuration.nix`, więc nie może mieć cudzysłowów, nawiasów ani średników (wyrażenie Nix zamiast nazwy pakietu nie przejdzie). Nowa zmienna liczbowa idzie na listę liczb, a z wolnym tekstem na listę wyjątków. Test: `tests/test_config_values.sh`.
- **Plik o stałej nazwie z `/tmp` musi należeć do roota albo do osoby, która uruchomiła `sudo` lub `doas`** (`config_is_ours`, decyzja z 30.12.2026), i nikt inny nie może do niego pisać. Podany przez `--config` przechodzi zawsze. Po `su` nie wiadomo, kto pytał, więc trzeba podać `--config`.
- **Konfiguracja z dysku przy `--resume`:** `_is_plain_config` wpuszcza tylko linie `NAZWA='wartość'`, a plik, którego nie wziąłby `config_load` (`config_is_safe`), liczy się jako uszkodzony: partycje są odczytywane z systemu, o resztę pyta kreator.
- **Bez konfiguracji, która zna konto, `--resume` zawsze otwiera kreator** (nixos#9): z dysku da się odczytać partycje, ale nie konto, hasła, pulpit ani pakiety, a bez pytania nikt nie mógł się zalogować. `configuration.nix` jest wtedy pisany od nowa z odpowiedzi, a `nixos-install` idzie jeszcze raz (`RESUME_ANSWERED`), bo konto musi się z nimi zgadzać. `--non-interactive` się zatrzymuje.
- **`configuration.nix`, który już jest, nigdy nie jest nadpisywany** (`_replace_configuration` w `lib/nixos_config.sh`, nixos#10): dostaje drugą nazwę `configuration.nix.backup-N` (`ln`, pierwszy wolny numer), a nowy plik, już cały na dysku, wchodzi na jego miejsce przez `mv`. Dlatego kopia nie zajmuje miejsca i nie bywa urwana. Nie zamieniać na `cp`: przy dowiązaniu skopiowałby plik z live ISO. Bez kopii zostaje tylko plik identyczny z nowym, pusty i szablon, który `nixos-generate-config` napisał przed chwilą (kasowany od razu). Ścieżki kopii leżą w `kept-configurations` obok punktów kontrolnych, bo okno końcowe bywa dopiero w następnym `--resume`. Dowiązanie pod zainstalowanym systemem zostaje (`checkpoint_validate`), choć z live ISO prowadzi donikąd.
- **`/etc/nixos` jako dowiązanie z bezwzględną ścieżką prowadzi z live ISO poza nowy system** (`_require_config_inside`, nixos#10): instalator staje z powodem, zanim `nixos-generate-config` cokolwiek zapisze. Względne, które zostaje w nowym systemie, jest w porządku.
- **Rejestr pominiętych kroków**: udana naprawa `/nix` skreśla swój wpis (`skipped_step_forget`), a nowa instalacja zaczyna od pustego.
- **Wybór innego dysku w kreatorze `--resume` = nowa instalacja na nim** (`resume_abandon`): stary dysk zostaje nietknięty, razem z punktami kontrolnymi. Ten sam dysk = wznowienie bez pytania o schemat (`_keep_resumed_disk`).
- **Kopia danych z dysku leży we własnym katalogu** (`_RESUME_DIR`), nie w `CHECKPOINT_DIR` z `/tmp`; zwykłe uruchomienie punkty z `/tmp` kasuje, bo nie mówią nic o wybranym dysku.
- `mount_filesystems` przerywa, gdy w `MOUNTPOINT` jest root innego dysku. `checkpoint_set` najpierw zrzuca dane na dysk (`sync -f`).
- **LUKS:** plan zawsze zakłada nowy kontener, a partycja LUKS albo LVM w dual-boocie wymaga `ERASE`. Otwarte `/dev/mapper/cryptroot` jest nasze tylko wtedy, gdy leży na zastępowanej partycji (`_mapping_is_ours`); zajęta nazwa zatrzymuje instalację przed pierwszym zapisem. Zamknięte kontenery `--resume` przeszukuje po podaniu hasła.
- **„Nic nie znaleziono” wolno powiedzieć tylko wtedy, gdy naprawdę zajrzano wszędzie:** brak roota, `lsblk` albo `blkid`, partycja nie do zamontowania i zamknięty kontener mają własny komunikat (`RESUME_PROBLEM`, kod 3), bo tamten odsyła do nowej instalacji.
- **Pliki w `/etc` zainstalowanego NixOS to dowiązania bezwzględne do `/etc/static`:** czytane z zewnątrz pokazują live ISO. Punkty montowania bierz z `hardware-configuration.nix` (`_installed_fstab`), a zwykłe pliki przez `_installed_file`.
- **`--resume` montuje wszystko, z czym instalacja się zaczęła** (`_mount_rest_of_installation`), nie tylko root i ESP: w schemacie ręcznym ktoś mógł zamontować osobne `/nix`, a `nixos-generate-config` to zapisał. Bez tego system trafiał na root, a przy starcie zakrywała go tamta partycja, pusta. Czego nie da się zamontować, zatrzymuje instalację. Subwoluminy roota są pomijane, bo montuje je `BTRFS_SUBVOLUMES` albo ktoś je świadomie zostawił.
- **`[[ warunek ]] && polecenie` nigdy jako ostatnia linia funkcji:** jej wynikiem staje się 1 i `set -e` kończy instalator bez komunikatu. Tak padał `configuration.nix` na komputerze bez Bluetooth i podobnych urządzeń. Pisz pełne `if`.
- **Polecenie z planu dysku nie może o nic pytać na wyjściu:** idzie ono do logu, więc pytania nikt nie zobaczy (`luksFormat` bez `--batch-mode`).
- **O zajętą nazwę kontenera pytaj przez `MAPPER_DIR`**, a test, który ładuje `lib/disk.sh`, ustawia własny katalog: komputer, na którym biegną testy, może mieć prawdziwy `/dev/mapper/cryptroot`.
- **Na cudzą partycję zagląda się przez `mount_untouched` … `release_untouched`, nigdy przez `mount -o ro`** (void#56): montowanie do odczytu odtwarza dziennik ext4, xfs i btrfs, czyli zapisuje, a pod zahibernowanym systemem niszczy to jego pliki. Partycja jest tylko do odczytu aż do odmontowania, po Ctrl+C zwalnia ją `cleanup` (`UNTOUCHED_LIST`). Z dziennikiem montowana jest tylko nasza niedokończona instalacja (`_is_resumable`); punkty kontrolne stawia na miejsce `checkpoint_settle`, bo xfs trzyma je do pół minuty w dzienniku. `fsfreeze` zatrzymuje dysk, na którym leży podany katalog, więc nigdy na sucho i tylko na punkcie montowania.
- **Bez dziennika widać mniej, niż jest,** więc „nic tu nie ma” wymaga pustego dziennika (`journal_knows_more`): `--resume` pyta o niezamkniętą partycję, zanim powie, że nic nie znalazł, a tryb ręczny odmawia, zanim ją zamontuje.
- **xfs bez dziennika bywa nie do odczytania** (void#57): katalog z punktami kontrolnymi w połowie zmiany daje błąd, a nie „nie ma”. Dlatego `checkpoint_set` za każdym razem woła `checkpoint_settle`, a gdy mimo to katalogu nie da się otworzyć (`_is_half_written`), `--resume` pyta, czyja to partycja, i dopiero po „tak” odtwarza dziennik.
- **Odpowiedź `dialog_yesno` ma trzy wartości:** 0 tak, 1 nie, wyżej Esc, czyli „wstecz”. `&& x || y` i `if … else` robią z Esc „nie”: tak wyłączało się szyfrowanie. Nigdy w `$(…)`, okno rysuje na stdout. Funkcja, która pokazuje okno, oddaje wynik zmienną, nie przez stdout.
- **Czego dysk nie mówi, o to się pyta:** partycja swap dopiero po „tak”, chyba że na dysku nie ma niczego poza naszym rootem, ESP i swapem (`_disk_is_ours`; zaszyfrowany sąsiad nie ma nazwy, a swap ma), subwolumin spoza układu z pytaniem o punkt montowania (puste = zostaw), a brak swapu przed jego fazą to „nie wiadomo”, nie `none`. Inny system na tym samym dysku znaczy dual-boot (`scheme_from_neighbours`).
- **Wspólna partycja EFI nie jest bezpieczna dla drugiego NixOS** (`esp_system_lost`): jest tu montowana jako `/boot`, a skrypty rozruchowe NixOS kasują z niej wszystkie jądra, których nie ma w nowym systemie (GRUB w `kernels/`, systemd-boot w `EFI/nixos` razem z wpisami). Zmierzone 02.01.2027: pierwszy NixOS znikał z menu, a podsumowanie obiecywało, że zostanie. Każdy kasuje tylko swoje, więc drugi program ładujący jest wyjściem. Kreator mówi o tym przed `YES`, `--install` wymaga `ERASE`. Reguła z voida (ESP w `/boot/efi`, jądra na roocie) tu nie pasuje.
- **Po odcięciu prądu magazyn Nix może mieć puste pliki pod ważnymi ścieżkami** (void#57), a `nixos-install` do ważnych nie zagląda. `_repair_interrupted_store` przed wznowionym `nixos-install` sprawdza i naprawia cały magazyn. Gdy czegoś nie da się naprawić, opróżnia `/nix` systemu docelowego, ale WYŁĄCZNIE gdy magazyn założyła ta instalacja (znacznik `NEW_STORE_ON_TARGET`): w `@nix` zachowanym po wcześniejszym NixOS są generacje, których nikt już nie pobierze. Skrypt GRUB-a pomija jądro, gdy plik o tej nazwie leży już w `/boot/kernels`: uszkodzone podmienia PO instalacji `_mend_kernels`. Nie kasować ich wcześniej: plik o tej nazwie może być dobrym jądrem innego NixOS na tej samej partycji EFI.
- **Kopie hashy haseł po przerwanym `passwd` albo aktywacji** (`shadow.cioXXXXXX`, `.tempXXXXX`) sprząta `_drop_account_leftovers`.
- **„Nic nie znaleziono” znaczy, że naprawdę niczego nie ma.** Systemu szuka się w każdym subwolumenie btrfs (`_os_releases`), nie według listy nazw. Czego nie da się przeczytać, jest w `UNREADABLE_PARTITIONS` i wymaga `ERASE`, jak LUKS.
- **Testy zaślepiają polecenia** (`lsblk`, `mount`, `findmnt`, `blkid`), nie funkcje instalatora, i w kodzie nie ma gałęzi „tylko dla testów”: osobna droga ukrywała błędy samego montowania.

- **O wszystko pyta `_gum_ask`** (`lib/dialog.sh`): na czas okna wyłącza zamianę Entera na znak nowej linii (`stty -icrnl`), bo Enter wciśnięty przed narysowaniem okna przesuwał wybór w dół (void#54). Stan terminala wraca po każdym wyjściu, przy Ctrl-C przez `restore_terminal` w pułapce wyjścia. Klawisz w głównej powłoce czyta tylko `_gum_read_key` w podpowłoce: `read -s` przerwane przez Ctrl-C przywraca stan bez echa już po tej pułapce.

## Testy

```bash
bash tests/test_config.sh          # Config round-trip
bash tests/test_config_values.sh   # Konfiguracja i preset są czytane, nigdy wykonywane
bash tests/test_kept_configuration.sh # Kopia configuration.nix: ręczne zmiany, dowiązanie, zajęta nazwa, odcięty prąd, pełny dysk
bash tests/test_disk.sh            # Disk planning
bash tests/test_nixos_config.sh    # configuration.nix generation
bash tests/test_infer_config.sh    # Config inference from installed system
bash tests/test_hybrid_gpu.sh      # Hybrid GPU + recommendation
bash tests/test_validate.sh        # Config validation before install
bash tests/test_peripherals.sh     # Peripheral detection + config vars
bash tests/test_checkpoint.sh      # Checkpoint set/reached/validate/migrate
bash tests/test_resume.sh          # Wznowienie: skan, LUKS, cudze i ukończone systemy, nazwy partycji po zmianie dysków
bash tests/test_progress.sh        # Kiedy dysk wolno partycjonować, a kiedy nigdy
bash tests/test_resume_flow.sh     # --resume od wiersza poleceń po kreator, dane wznowienia na dysku
bash tests/test_second_run.sh      # Drugi instalator obok trwającego: odmowa, --help i --dry-run bez skutków, blokada po kill -9
bash tests/test_luks_container.sh  # Czyj jest kontener: stary nagłówek, zajęta nazwa cryptroot
bash tests/test_interrupted_store.sh # Magazyn Nix, jądra na EFI i kopie hashy po odcięciu prądu
bash tests/test_unknown_contents.sh # Co nie zostało obejrzane, wymaga ERASE; dysk bez tablicy partycji
bash tests/test_shared_esp.sh      # Drugi NixOS na tej samej partycji EFI: co traci i kiedy o tym słychać
bash tests/test_other_mounts.sh    # --resume: osobne /nix i /home z instalacji zaczętej w schemacie ręcznym
bash tests/test_untouched.sh       # Zaglądanie na cudze partycje niczego nie zapisuje
bash tests/test_void47.sh        # Z listy void#47: etykieta dysku, utrata terminala, sieć bez pinga, błąd zapisu ESP, root zamontowany wcześniej
bash tests/e2e/look.sh             # TYLKO w maszynie testowej, jako root: sumy ext4, xfs, btrfs i ntfs po zaglądaniu
bash tests/test_gum_keys.sh        # Enter przed narysowaniem okna gum, stan terminala po wyjściu
bash tests/test_bundled_gum.sh     # Skąd jest uruchamiany gum: nowy katalog w każdym przebiegu, PATH bez zmian, sprzątanie
bash tests/test_preflight.sh       # Czego instalator wymaga od nośnika, sieć bez pinga
bash tests/test_multiboot.sh       # Multi-OS serialize/deserialize
bash tests/test_shrink.sh          # Partition shrink helpers
bash tests/test_timezone.sh        # Strefa z kreatora: baza w /etc/zoneinfo, nie w /usr/share
bash tests/test_dualboot_partition.sh # Dual-boot: formatowana tylko partycja utworzona przez sfdisk
bash tests/test_preset_wizard.sh   # Kreator po presecie: przeskok, droga wstecz, pakiety, btrfs, czekanie po sfdisk
```

## Znane wzorce i pułapki

- **Przeskok presetu staje na `screen_user_config`**, gdy brakuje czegoś z `ACCOUNT_VARS` (`lib/constants.sh`), a potem idzie na podsumowanie. Wstecz z tego ekranu kończy przeskok.
- **Droga wstecz omija `screen_preset_save`** (`run_wizard`): „No” wracało tam na podsumowanie z błędami. Samo Esc nie wystarcza, bo whiptail 0.52.24 go nie obsługuje. Kody `dialog_yesno`: „No” 1, Esc 128 (gum) albo 255 (dialog).
- **Ekran nie może zgubić wartości z presetu:** zaznaczenia i podpowiedzi bierz ze zmiennej, nie ze stałej.
- **gum dzieli `--selected` po przecinkach** — w opisach poprzedza je `\,`.
- **`ACCOUNT_VARS` ma tu `ROOT_PASSWORD_SET` i `USER_PASSWORD_SET` zamiast hashy:** bez `USER_PASSWORD_SET=yes` instalator nie zapyta o hasło użytkownika.
- **`BTRFS_SUBVOLUMES`: brak zmiennej = układ domyślny (uzupełnia `config_load`), jawnie pusta = bez subwolumenów.** `mount_filesystems` rozpoznaje istniejące `@` i zapisuje je jako `@:/`.
- **Czekanie na węzły jest w pętli `disk_execute_plan`, zaraz po `sfdisk`**, nie po niej: `mkfs` to następna pozycja tej samej listy. `/dev/mapper/*` jest pomijane, bo kontener otwiera się później; czekana jest `LUKS_PARTITION`.
- **Dual-boot: numeru nowej partycji nigdy nie wyliczaj.** `sfdisk --append` bierze pierwszy wolny, więc przy partycjach 1, 2, 4 tworzy 3, a „liczba + 1” i „ostatnia z listy” wskazują 4, czyli cudze dane. `_disk_resolve_appended_root` porównuje tablicę partycji sprzed i po podziale (`sfdisk --dump`, nie `lsblk`: udev czyta tablicę ponownie i jądro na chwilę gubi partycje) i przerywa, gdy nowa nie jest dokładnie jedna; LUKS i `mkfs` trafiają do planu dopiero potem. Pilnuje tego `tests/test_dualboot_partition.sh` (prawdziwy `sfdisk` na obrazie w pliku).
- **`screen_disk_select` po wyborze schematu robi `unset` partycji roota i zmniejszania:** partycja, której skasowania użytkownik nie potwierdził słowem `ERASE`, zostawała w `ROOT_PARTITION` i po wyborze „new” była formatowana.
- **stderr redirect a dialog UI**: Gdy stderr jest przekierowany do log file (`exec 2>>LOG`), `dialog` jest niewidoczny. `try()` musi tymczasowo przywrócić stderr (fd 4). Wzorzec: `if { true >&4; } 2>/dev/null; then exec 2>&4; fi`.
- **`try_resume_from_disk()` zwraca 0/1/2/3, nie boolean**: nie używać `if try_resume_from_disk` — zawsze `rc=0; try_resume_from_disk || rc=$?; case ${rc}`.
- **Checkpointy na dysku docelowym**: Po zamontowaniu dysku checkpointy migrują z `/tmp` na `${MOUNTPOINT}/tmp/nixos-installer-checkpoints/`. Reformatowanie dysku kasuje checkpointy. `checkpoint_validate()` weryfikuje artefakty.
- **`cleanup_target_disk()`**: Odmontowuje partycje i swap przed `sfdisk`. Bez tego `sfdisk` odmawia zapisu na dysk w użyciu.
- **POSIX grep (no PCRE)**: NixOS Live may not have `grep -P`. All `grep -oP` replaced with `sed` POSIX equivalents (e.g. `sed -n 's/.*\[\([0-9a-fA-F]\{4\}:[0-9a-fA-F]\{4\}\)\].*/\1/p'`).
- **gum TUI backend**: `data/gum.tar.gz` extracted by `_extract_bundled_gum()` to a new directory of every run. Opt-out: `GUM_BACKEND=0`. Priority: gum > dialog > whiptail.

## Powiązane projekty

### Dotfiles (`~/dotfiles` — [szoniu/dotfiles](https://github.com/szoniu/dotfiles))

Post-install: `bash wizard.sh --install-all` doinstalowuje tooling (zsh, nvim, yazi, starship, lazygit, 40+ appek) i tworzy symlinki konfiguracyjne. Wizard wspiera NixOS (detekcja nix-env, APP_PM_NIX w registry).

TODO: Przenieść `configuration.nix` do `~/dotfiles/nixos/` i zarządzać deklaratywnie z dotfiles repo (symlink `/etc/nixos/configuration.nix → ~/dotfiles/nixos/configuration.nix`).

### Siostrzane installery TUI

Współdzielą architekturę (gum/dialog, checkpointy, resume, presety, hybrid GPU, shrink wizard):
- [szoniu/gentoo](https://github.com/szoniu/gentoo) — Gentoo (stage3+chroot+Portage, ~3-8h)
- [szoniu/void](https://github.com/szoniu/void) — Void Linux (XBPS, runit)
- [szoniu/chimeraos](https://github.com/szoniu/chimeraos) — Chimera Linux (APK, dinit)

### Znane problemy z NixOS Minimal ISO

- `dialog`/`whiptail` niedostępne — installer używa bundlowanego `gum` z `data/gum.tar.gz`
- `git` niedostępny — `nix-shell -p git --run "git clone ..."` (NIE uruchamiać installera wewnątrz nix-shell)
- `nixos-enter` psuje PATH — `set_nixos_passwords()` zapisuje/przywraca PATH wokół każdego wywołania
- `vaapiIntel` → `intel-vaapi-driver` w NixOS 25.11 (renamed)
- `services.modemManager` → `networking.modemmanager.enable` (lowercase, inny moduł)
- Root login przez SSH zablokowany — łączyć jako `nixos`, potem `sudo su`
- `/tmp` sticky bit + `fs.protected_regular=2` — pliki tworzone jako `nixos` nie nadpisywalne przez root

## Jak dodawać opcje do configuration.nix

1. Dodaj zmienną do `CONFIG_VARS[]` w `lib/constants.sh`
2. Dodaj ekran TUI lub rozszerz istniejący
3. Dodaj logikę w odpowiedniej `_nix_*()` funkcji w `lib/nixos_config.sh`
4. Dodaj test w `tests/test_nixos_config.sh`
