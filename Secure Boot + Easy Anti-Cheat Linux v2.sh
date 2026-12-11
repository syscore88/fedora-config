#!/usr/bin/env bash

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    sys_lang="${sys_lang//\"/}"
    sys_lang="${sys_lang//\'/}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
info() { local m; m="$(_pick_msg "$1" "$2")"; echo "${GRN}[+]${RST} $m"; }
warn() { local m; m="$(_pick_msg "$1" "$2")"; echo "${YLW}[!]${RST} $m"; }
die()  { local m; m="$(_pick_msg "$1" "$2")"; echo "${RED}[x]${RST} $m" >&2; exit 1; }

SUDO_KEEPALIVE_PID=""
DO_REBOOT=0
REBOOT_TO_FIRMWARE=0

cleanup_on_exit() {
    local exit_code=$?
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi
    if [[ "$exit_code" -eq 0 && "${DO_REBOOT:-0}" == "1" ]]; then
        if [[ "${REBOOT_TO_FIRMWARE:-0}" == "1" ]]; then
            sudo systemctl reboot --firmware-setup || sudo systemctl reboot
        else
            sudo systemctl reboot
        fi
    else
        sudo -k 2>/dev/null || true
    fi
}
trap cleanup_on_exit EXIT

WITH_EAC=""
REMOVE_EAC=0
ENROLL_MOK="auto"
REINSTALL_BOOT=0
NO_FIRMWARE_SETUP=0
MOK_IMPORTED=0
MOK_REMOVAL_QUEUED=0
IS_OSTREE=0

AKMODS_KEY="/etc/pki/akmods/private/private_key.priv"
AKMODS_CERT="/etc/pki/akmods/certs/public_key.der"
DKMS_MOK_PUB="/var/lib/dkms/mok.pub"

EAC_ARGS=(
    "lockdown=integrity"
    "iommu.passthrough=0"
    "intel_iommu=on"
    "sysctl.kernel.kexec_load_disabled=1"
)
EAC_ARGS_STR="${EAC_ARGS[*]}"

usage() {
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        cat <<EOF
Użycie: $0 [opcje]
  --eac                    konfiguruj Secure Boot + Easy Anti-Cheat Linux v2 (bez pytania)
  --no-eac                 konfiguruj tylko Secure Boot (bez pytania)
  --remove-eac             usuń parametry jądra EAC z konfiguracji rozruchu
  --enroll-mok             wymuś podpisanie akmods i import klucza MOK (tylko bez EAC)
  --no-mok                 pomiń podpisywanie akmods i import klucza MOK
  --reinstall-boot         przeinstaluj podpisane pakiety shim-x64 i grub2-efi-x64 (tylko dnf)
  --no-firmware-setup      zamiast restartu do UEFI wykonaj zwykły restart
  -h, --help               pomoc
EOF
    else
        cat <<EOF
Usage: $0 [options]
  --eac                    configure Secure Boot + Easy Anti-Cheat Linux v2 (skip prompt)
  --no-eac                 configure Secure Boot only (skip prompt)
  --remove-eac             remove EAC kernel parameters from boot configuration
  --enroll-mok             force akmods signing and MOK key import (Secure Boot only)
  --no-mok                 skip akmods signing and MOK key import
  --reinstall-boot         reinstall signed shim-x64 and grub2-efi-x64 packages (dnf only)
  --no-firmware-setup      perform a regular reboot instead of rebooting into UEFI
  -h, --help               help
EOF
    fi
}

for arg in "$@"; do
    case "$arg" in
        --eac) WITH_EAC=1 ;;
        --no-eac) WITH_EAC=0 ;;
        --remove-eac) REMOVE_EAC=1 ;;
        --enroll-mok) ENROLL_MOK="yes" ;;
        --no-mok) ENROLL_MOK="no" ;;
        --reinstall-boot) REINSTALL_BOOT=1 ;;
        --no-firmware-setup) NO_FIRMWARE_SETUP=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "Nieznana opcja: $arg" "Unknown option: $arg" ;;
    esac
done

[[ $EUID -ne 0 ]] || die "Nie uruchamiaj skryptu jako root. Uruchom jako zwykły użytkownik z sudo." \
                         "Do not run this script as root. Run it as a regular user with sudo."
command -v sudo >/dev/null 2>&1 || die "Brak polecenia sudo." "sudo command not found."
[[ -d /sys/firmware/efi ]] || die "System nie jest uruchomiony w trybie UEFI." "The system is not booted in UEFI mode."

if [[ "$(uname -m)" != "x86_64" ]]; then
    die "Ten skrypt obsługuje wyłącznie architekturę x86_64." \
        "This script supports x86_64 architecture only."
fi

if [[ -e /run/ostree-booted ]]; then
    IS_OSTREE=1
    command -v rpm-ostree >/dev/null 2>&1 || die "Wykryto system ostree, ale brak polecenia rpm-ostree." "ostree system detected, but rpm-ostree not found."
else
    command -v dnf >/dev/null 2>&1 || die "To nie jest Fedora (brak dnf ani rpm-ostree)." "This is not Fedora (neither dnf nor rpm-ostree found)."
fi

if [[ -r /etc/os-release ]] && ! grep -qiE '^ID=fedora|^ID_LIKE=.*fedora' /etc/os-release; then
    warn "Nie wykryto Fedory w /etc/os-release - kontynuuję na własną odpowiedzialność." \
         "Fedora was not detected in /etc/os-release - continuing at your own risk."
fi

detect_board_vendor() {
    local v=""
    if [[ -r /sys/devices/virtual/dmi/id/board_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/board_vendor 2>/dev/null || true)"
    fi
    if [[ -z "$v" && -r /sys/devices/virtual/dmi/id/sys_vendor ]]; then
        v="$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || true)"
    fi
    echo "$v"
}

is_steam_deck() {
    local p=""
    if [[ -r /sys/devices/virtual/dmi/id/product_name ]]; then
        p="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || true)"
    fi
    grep -qiE '^(Jupiter|Galileo|Steam Deck)$' <<< "$p"
}

if is_steam_deck; then
    die "Steam Deck nie ma standardowego przełącznika Secure Boot w UEFI - przerywam ze względów bezpieczeństwa." \
        "Steam Deck has no standard Secure Boot toggle in UEFI - aborting for safety."
fi

BOARD_VENDOR="$(detect_board_vendor)"
IS_ASUS=0
IS_GIGABYTE=0
IS_MSI=0
if grep -qiE 'asus|asustek' <<< "$BOARD_VENDOR"; then
    IS_ASUS=1
elif grep -qi 'gigabyte' <<< "$BOARD_VENDOR"; then
    IS_GIGABYTE=1
elif grep -qiE 'msi|micro-star' <<< "$BOARD_VENDOR"; then
    IS_MSI=1
fi

ask_yes_no() {
    local prompt_pl="$1" prompt_en="$2" choice=""
    echo -en "${BLU}==> $(_pick_msg "$prompt_pl" "$prompt_en")${RST}"
    if [[ -r /dev/tty ]]; then
        read -r choice < /dev/tty || return 1
    else
        read -r choice || return 1
    fi
    case "$choice" in
        [YyTt]*) return 0 ;;
        *) return 1 ;;
    esac
}

ask_eac_mode() {
    local choice=""
    while true; do
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo "${BLU}==> Wybierz tryb konfiguracji dla Fedory:${RST}"
            echo "  1) Tylko Secure Boot (Fedora shim-x64 + podpisane jądro + akmods MOK)"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2 - bez lokalnych kluczy MOK)"
            echo -en "${BLU}==> Wybór [1/2]: ${RST}"
        else
            echo "${BLU}==> Choose Fedora setup mode:${RST}"
            echo "  1) Secure Boot only (Fedora shim-x64 + signed kernel + akmods MOK)"
            echo "  2) Secure Boot + Easy Anti-Cheat (Linux v2 - no local MOK keys)"
            echo -en "${BLU}==> Choice [1/2]: ${RST}"
        fi
        if [[ -r /dev/tty ]]; then
            read -r choice < /dev/tty || die "Przerwano wybór trybu." "Mode selection aborted."
        else
            read -r choice || die "Przerwano wybór trybu." "Mode selection aborted."
        fi
        case "$choice" in
            1)
                WITH_EAC=0
                info "Wybrano: tylko Secure Boot." "Selected: Secure Boot only."
                return 0
                ;;
            2)
                WITH_EAC=1
                info "Wybrano: Secure Boot + Easy Anti-Cheat (Linux v2)." \
                     "Selected: Secure Boot + Easy Anti-Cheat (Linux v2)."
                return 0
                ;;
            *)
                warn "Wpisz 1 lub 2." "Enter 1 or 2."
                ;;
        esac
    done
}

print_uefi_enable_hints() {
    if [[ $IS_ASUS -eq 1 ]]; then
        warn "ASUS: Boot -> Secure Boot -> OS Type: Windows UEFI Mode oraz Secure Boot Mode: Standard (przywróć fabryczne klucze Microsoft, jeśli były czyszczone)." \
             "ASUS: Boot -> Secure Boot -> OS Type: Windows UEFI Mode and Secure Boot Mode: Standard (restore factory Microsoft keys if cleared)."
    elif [[ $IS_MSI -eq 1 ]]; then
        warn "MSI: Secure Boot Mode: Standard (fabryczne klucze Microsoft) i włącz Secure Boot." \
             "MSI: Secure Boot Mode: Standard (factory Microsoft keys) and enable Secure Boot."
    elif [[ $IS_GIGABYTE -eq 1 ]]; then
        warn "Gigabyte: ustaw Secure Boot Mode: Standard (Restore Factory Keys, jeśli był Setup Mode) i włącz Secure Boot." \
             "Gigabyte: set Secure Boot Mode: Standard (Restore Factory Keys if in Setup Mode) and enable Secure Boot."
    else
        warn "W UEFI ustaw Secure Boot na Enabled w trybie Standard (z fabrycznymi kluczami Microsoft - Fedora korzysta z shim-x64 i NIE wymaga Setup Mode)." \
             "In UEFI set Secure Boot to Enabled in Standard mode (with factory Microsoft keys - Fedora uses shim-x64 and does NOT require Setup Mode)."
    fi
}

if [[ $REMOVE_EAC -eq 0 && -z "$WITH_EAC" ]]; then
    ask_eac_mode
fi

sudo -v

(
    set +e
    trap - ERR
    while kill -0 "$$" 2>/dev/null; do
        sleep 50
        kill -0 "$$" 2>/dev/null || exit 0
        sudo -n -v 2>/dev/null || exit 0
    done
) </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

detect_esp() {
    local p
    if command -v bootctl >/dev/null 2>&1; then
        p=$(sudo bootctl --print-esp-path 2>/dev/null || true)
        if [[ -n "$p" && -d "$p" ]]; then
            sudo ls "$p" >/dev/null 2>&1 || true
            if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
                echo "$p"
                return 0
            fi
        fi
    fi
    for p in /boot/efi /efi /boot; do
        [[ -d "$p" ]] || continue
        sudo ls "$p" >/dev/null 2>&1 || true
        if findmnt -M "$p" -t vfat,msdos -no FSTYPE 2>/dev/null | grep -qxE 'vfat|msdos'; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

ESP=$(detect_esp) || die "Nie można wykryć partycji ESP." "Unable to detect the ESP partition."
info "ESP: $ESP" "ESP: $ESP"
if [[ $IS_OSTREE -eq 1 ]]; then
    info "Typ systemu: Fedora Atomic / ostree" "System type: Fedora Atomic / ostree"
else
    info "Typ systemu: Fedora (dnf + grubby)" "System type: Fedora (dnf + grubby)"
fi
if [[ -n "$BOARD_VENDOR" ]]; then
    info "Producent płyty głównej: $BOARD_VENDOR" "Motherboard vendor: $BOARD_VENDOR"
fi

remove_eac_config() {
    if [[ $IS_OSTREE -eq 1 ]]; then
        local -a del_args=()
        local a
        for a in "${EAC_ARGS[@]}"; do
            del_args+=(--delete-if-present="$a")
        done
        info "Usuwanie parametrów jądra EAC przez rpm-ostree kargs..." \
             "Removing EAC kernel parameters via rpm-ostree kargs..."
        sudo rpm-ostree kargs "${del_args[@]}"
    else
        command -v grubby >/dev/null 2>&1 || die "Brak polecenia grubby." "grubby command not found."
        info "Usuwanie parametrów jądra EAC przez grubby..." \
             "Removing EAC kernel parameters via grubby..."
        sudo grubby --update-kernel=ALL --remove-args="$EAC_ARGS_STR"
    fi
    info "Usunięto parametry jądra EAC." "Removed EAC kernel parameters."
    if ask_yes_no "Czy chcesz teraz zrestartować system? [T/N]: " "Do you want to restart the system now? [Y/N]: "; then
        DO_REBOOT=1
    fi
    exit 0
}

if [[ $REMOVE_EAC -eq 1 ]]; then
    remove_eac_config
fi

has_akmods_installed() {
    rpm -qa 'akmod-*' 2>/dev/null | grep -q .
}

has_nvidia_akmod() {
    rpm -qa 'akmod-nvidia*' 2>/dev/null | grep -q .
}

check_eac_prerequisites() {
    local tpm_ver="" kcfg=""
    if [[ -r /sys/class/tpm/tpm0/tpm_version_major ]]; then
        tpm_ver=$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || true)
    fi
    if [[ "$tpm_ver" != "2" && ! -e /dev/tpmrm0 ]]; then
        die "Brak TPM 2.0 - Easy Anti-Cheat Linux v2 wymaga włączonego TPM 2.0 (AMD fTPM / Intel PTT) w UEFI." \
            "TPM 2.0 not found - Easy Anti-Cheat Linux v2 requires TPM 2.0 (AMD fTPM / Intel PTT) enabled in UEFI."
    fi

    if [[ ! -e /sys/firmware/acpi/tables/DMAR && ! -e /sys/firmware/acpi/tables/IVRS ]] \
        && ! compgen -G "/sys/kernel/iommu_groups/*" >/dev/null 2>&1; then
        die "Brak aktywnego IOMMU - Easy Anti-Cheat Linux v2 wymaga włączonego IOMMU (AMD-Vi / Intel VT-d) w UEFI." \
            "Active IOMMU not found - Easy Anti-Cheat Linux v2 requires IOMMU (AMD-Vi / Intel VT-d) enabled in UEFI."
    fi

    kcfg="/boot/config-$(uname -r)"
    if [[ -r "$kcfg" ]]; then
        if ! grep -qx 'CONFIG_BPF_LSM=y' "$kcfg"; then
            warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_BPF_LSM=y - EAC Linux v2 może nie uruchomić się na tym jądrze." \
                 "Current kernel ($(uname -r)) lacks CONFIG_BPF_LSM=y - EAC Linux v2 may fail on this kernel."
        fi
        if ! grep -qx 'CONFIG_SECURITY_LOCKDOWN_LSM=y' "$kcfg"; then
            warn "Bieżące jądro ($(uname -r)) nie ma CONFIG_SECURITY_LOCKDOWN_LSM=y." \
                 "Current kernel ($(uname -r)) lacks CONFIG_SECURITY_LOCKDOWN_LSM=y."
        fi
    fi

    if [[ -r /sys/kernel/security/lsm ]] && ! grep -qw 'bpf' /sys/kernel/security/lsm; then
        warn "BPF LSM nie jest aktywny w bieżącym /sys/kernel/security/lsm ($(cat /sys/kernel/security/lsm))." \
             "BPF LSM is not active in current /sys/kernel/security/lsm ($(cat /sys/kernel/security/lsm))."
    fi

    if has_nvidia_akmod; then
        warn "Wykryto sterownik NVIDIA z RPM Fusion (akmod-nvidia) - lokalnie podpisane moduły akmods i lokalny klucz MOK są odrzucane przez EAC Linux v2." \
             "RPM Fusion NVIDIA driver (akmod-nvidia) detected - locally signed akmods and local MOK keys are rejected by EAC Linux v2."
        warn "Dla NVIDIA z EAC Linux v2 na Fedorze potrzebny jest gotowy moduł podpisany kluczem zaufanym przez Epic (np. Universal Blue / Bazzite)." \
             "For NVIDIA with EAC Linux v2 on Fedora you need a pre-signed module trusted by Epic (e.g. Universal Blue / Bazzite)."
    elif has_akmods_installed; then
        warn "Wykryto pakiety akmod-* - moduły budowane lokalnie nie przejdą ścisłej walidacji EAC Linux v2." \
             "akmod-* packages detected - locally built modules will not pass strict EAC Linux v2 attestation."
    fi

    if [[ "$ENROLL_MOK" == "yes" ]]; then
        warn "Ignoruję --enroll-mok w trybie EAC Linux v2 (własny klucz MOK blokuje uruchamianie gier z EAC)." \
             "Ignoring --enroll-mok in EAC Linux v2 mode (custom MOK keys prevent EAC games from launching)."
    fi
}

if [[ $WITH_EAC -eq 1 ]]; then
    check_eac_prerequisites
fi

if [[ $IS_OSTREE -eq 0 ]]; then
    PKGS=(mokutil efibootmgr grubby shim-x64 grub2-efi-x64)
    if [[ $WITH_EAC -eq 1 ]]; then
        PKGS+=(tpm2-tools)
    elif has_akmods_installed; then
        PKGS+=(kmodtool akmods openssl)
    fi

    MISSING_PKGS=()
    for p in "${PKGS[@]}"; do
        rpm -q "$p" >/dev/null 2>&1 || MISSING_PKGS+=("$p")
    done

    if (( ${#MISSING_PKGS[@]} > 0 )); then
        info "Instalacja brakujących pakietów (${MISSING_PKGS[*]})..." \
             "Installing missing packages (${MISSING_PKGS[*]})..."
        sudo dnf install -y "${MISSING_PKGS[@]}"
    fi

    if [[ $REINSTALL_BOOT -eq 1 ]] || ! sudo test -f "$ESP/EFI/fedora/shimx64.efi" || ! sudo test -f "$ESP/EFI/fedora/grubx64.efi"; then
        info "Przywracanie podpisanych plików shim-x64 i grub2-efi-x64 na ESP..." \
             "Restoring signed shim-x64 and grub2-efi-x64 binaries on ESP..."
        sudo dnf reinstall -y shim-x64 grub2-efi-x64
    fi
else
    command -v mokutil >/dev/null 2>&1 || die "Brak polecenia mokutil w obrazie ostree." "mokutil command not found in ostree image."
fi

get_sb_state() {
    local st=""
    SB_ENABLED=0
    SETUP_MODE=0
    st="$(mokutil --sb-state 2>/dev/null || true)"
    if grep -qi 'SecureBoot enabled' <<< "$st"; then
        SB_ENABLED=1
    fi
    if [[ -r /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c ]]; then
        local byte
        byte=$(tail -c +5 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c 2>/dev/null | od -An -tu1 | tr -d ' \n' || true)
        [[ "$byte" == "1" ]] && SETUP_MODE=1
    fi
}

get_sb_state
if [[ $SETUP_MODE -eq 1 ]]; then
    warn "Firmware znajduje się w Setup Mode! Fedora używa oficjalnego shim-x64 podpisanego przez Microsoft - w UEFI przywróć fabryczne klucze (Restore Factory Keys) i włącz Secure Boot w trybie Standard." \
         "Firmware is in Setup Mode! Fedora uses official Microsoft-signed shim-x64 - restore factory keys in UEFI and enable Secure Boot in Standard mode."
fi

configure_eac_kernel_args() {
    if [[ $IS_OSTREE -eq 1 ]]; then
        local -a append_args=()
        local a
        for a in "${EAC_ARGS[@]}"; do
            append_args+=(--append-if-missing="$a")
        done
        info "Dodawanie parametrów jądra Easy Anti-Cheat przez rpm-ostree kargs..." \
             "Adding Easy Anti-Cheat kernel parameters via rpm-ostree kargs..."
        sudo rpm-ostree kargs "${append_args[@]}"
    else
        info "Dodawanie parametrów jądra Easy Anti-Cheat przez grubby ($EAC_ARGS_STR)..." \
             "Adding Easy Anti-Cheat kernel parameters via grubby ($EAC_ARGS_STR)..."
        sudo grubby --update-kernel=ALL --args="$EAC_ARGS_STR"
    fi
}

has_unsigned_extra_modules() {
    local kver="$1"
    local dir ko signer
    local -a kos=()

    for dir in "/lib/modules/$kver/extra" "/usr/lib/modules/$kver/extra" "/lib/modules/$kver/updates"; do
        [[ -d "$dir" ]] || continue
        mapfile -t kos < <(sudo find "$dir" -type f \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' -o -name '*.ko.gz' \) 2>/dev/null || true)
        for ko in "${kos[@]}"; do
            [[ -n "$ko" ]] || continue
            signer=$(modinfo -F signer "$ko" 2>/dev/null || true)
            if [[ -z "$signer" ]]; then
                return 0
            fi
        done
    done
    return 1
}

configure_akmods_mok_secureboot() {
    local new_key=0 kver need_rebuild=0

    [[ "$ENROLL_MOK" != "no" ]] || return 0

    if [[ $IS_OSTREE -eq 1 ]]; then
        info "System ostree używa gotowych obrazów jądra i kmod - pomijam lokalne akmods." \
             "ostree system uses prebuilt kernel and kmod images - skipping local akmods."
        return 0
    fi

    if ! has_akmods_installed && ! sudo test -f "$AKMODS_CERT"; then
        return 0
    fi

    if has_akmods_installed && { ! sudo test -f "$AKMODS_KEY" || ! sudo test -f "$AKMODS_CERT"; }; then
        command -v kmodgenca >/dev/null 2>&1 || die "Brak narzędzia kmodgenca (pakiet kmodtool)." "kmodgenca tool not found (kmodtool package)."
        info "Generowanie pary kluczy MOK dla akmods (kmodgenca -a)..." \
             "Generating MOK key pair for akmods (kmodgenca -a)..."
        sudo kmodgenca -a
        new_key=1
    fi

    if has_akmods_installed; then
        kver="$(uname -r)"
        if [[ $new_key -eq 1 ]] || has_unsigned_extra_modules "$kver"; then
            need_rebuild=1
        fi
        if [[ $need_rebuild -eq 1 ]]; then
            info "Przebudowywanie i podpisywanie modułów akmods (akmods --force)..." \
                 "Rebuilding and signing akmods modules (akmods --force)..."
            sudo akmods --force
            if command -v dracut >/dev/null 2>&1; then
                info "Regenerowanie initramfs (dracut --force)..." "Regenerating initramfs (dracut --force)..."
                sudo dracut --force
            fi
        else
            info "Zainstalowane moduły akmods dla jądra $kver są już podpisane." \
                 "Installed akmods modules for kernel $kver are already signed."
        fi
    fi

    if sudo test -f "$AKMODS_CERT"; then
        if mokutil --test-key "$AKMODS_CERT" 2>/dev/null | grep -qi 'is already enrolled'; then
            info "Klucz akmods MOK ($AKMODS_CERT) jest już zarejestrowany w UEFI." \
                 "akmods MOK key ($AKMODS_CERT) is already enrolled in UEFI."
        else
            info "Importowanie klucza akmods MOK ($AKMODS_CERT) przez mokutil..." \
                 "Importing akmods MOK key ($AKMODS_CERT) via mokutil..."
            info "Ustaw jednorazowe hasło MOK i potwierdź je po restarcie (Enroll MOK -> Continue -> Yes):" \
                 "Set a one-time MOK password and confirm it after reboot (Enroll MOK -> Continue -> Yes):"
            sudo mokutil --import "$AKMODS_CERT"
            MOK_IMPORTED=1
        fi
    fi

    if sudo test -f "$DKMS_MOK_PUB"; then
        if ! mokutil --test-key "$DKMS_MOK_PUB" 2>/dev/null | grep -qi 'is already enrolled'; then
            warn "Wykryto dodatkowy niezarejestrowany klucz DKMS MOK ($DKMS_MOK_PUB)." \
                 "Additional unenrolled DKMS MOK key detected ($DKMS_MOK_PUB)."
            if [[ "$ENROLL_MOK" == "yes" ]] || ask_yes_no "Zaimportować także klucz DKMS MOK ($DKMS_MOK_PUB)? [T/N]: " \
                                                         "Also import DKMS MOK key ($DKMS_MOK_PUB)? [Y/N]: "; then
                sudo mokutil --import "$DKMS_MOK_PUB"
                MOK_IMPORTED=1
            fi
        fi
    fi
}

is_known_trusted_mok_subject() {
    grep -qiE 'fedoraca|Fedora Secure Boot|Red Hat|ublue kernel|ublue akmods|Universal Blue|Nobara' <<< "$1"
}

check_eac_mok_conflicts() {
    local enrolled_out pending_out s cert
    local -a all_subjects=() untrusted_subjects=() deletable_certs=()

    pending_out="$(mokutil --list-new 2>&1 || true)"
    if grep -qiE '^[[:space:]]*Subject:' <<< "$pending_out"; then
        warn "Wykryto oczekujący import nowego klucza MOK (mokutil --list-new) - lokalny klucz MOK zablokuje Easy Anti-Cheat Linux v2!" \
             "Pending MOK key import detected (mokutil --list-new) - a local MOK key will block Easy Anti-Cheat Linux v2!"
        if ask_yes_no "Anulować oczekujący import klucza MOK (mokutil --revoke-import)? [T/N]: " \
                      "Cancel pending MOK key import (mokutil --revoke-import)? [Y/N]: "; then
            sudo mokutil --revoke-import
            info "Anulowano oczekujący import klucza MOK." "Pending MOK key import revoked."
        fi
    fi

    enrolled_out="$(mokutil --list-enrolled 2>&1 || true)"
    mapfile -t all_subjects < <(grep -iE '^[[:space:]]*Subject:' <<< "$enrolled_out" | sed -E 's/^[[:space:]]+//' || true)

    for s in "${all_subjects[@]}"; do
        [[ -n "$s" ]] || continue
        if ! is_known_trusted_mok_subject "$s"; then
            untrusted_subjects+=("$s")
        fi
    done

    if (( ${#untrusted_subjects[@]} == 0 )); then
        info "Nie wykryto lokalnych (niezaufanych) kluczy MOK w MokListRT." \
             "No local (untrusted) MOK keys detected in MokListRT."
        return 0
    fi

    warn "Wykryto niezaufane / lokalne klucze MOK w UEFI (MokListRT) - Easy Anti-Cheat Linux v2 odrzuca systemy z własnymi kluczami MOK!" \
         "Untrusted / local MOK key(s) detected in UEFI (MokListRT) - Easy Anti-Cheat Linux v2 rejects systems with custom MOK keys!"
    for s in "${untrusted_subjects[@]}"; do
        warn "  $s" "  $s"
    done

    for cert in "$AKMODS_CERT" "$DKMS_MOK_PUB"; do
        if sudo test -f "$cert" && mokutil --test-key "$cert" 2>/dev/null | grep -qi 'is already enrolled'; then
            deletable_certs+=("$cert")
        fi
    done

    if (( ${#deletable_certs[@]} > 0 && ${#deletable_certs[@]} == ${#untrusted_subjects[@]} )); then
        if ask_yes_no "Usunąć lokalny klucz MOK (${deletable_certs[*]}) przez mokutil --delete (wymaga potwierdzenia w MOK Manager po restarcie)? [T/N]: " \
                      "Delete local MOK key (${deletable_certs[*]}) via mokutil --delete (requires confirmation in MOK Manager on reboot)? [Y/N]: "; then
            info "Ustaw jednorazowe hasło i potwierdź usunięcie po restarcie (Delete MOK -> Continue -> Yes):" \
                 "Set a one-time password and confirm deletion after reboot (Delete MOK -> Continue -> Yes):"
            for cert in "${deletable_certs[@]}"; do
                sudo mokutil --delete "$cert"
            done
            MOK_REMOVAL_QUEUED=1
        fi
    else
        if ask_yes_no "Wyczyścić wszystkie lokalne klucze MOK przez mokutil --reset (nie usuwa wbudowanego klucza shim Fedory; wymaga potwierdzenia w MOK Manager)? [T/N]: " \
                      "Clear all local MOK keys via mokutil --reset (does not remove Fedora shim's built-in key; requires confirmation in MOK Manager)? [Y/N]: "; then
            info "Ustaw jednorazowe hasło i potwierdź reset po restarcie (Reset MOK -> Continue -> Yes):" \
                 "Set a one-time password and confirm reset after reboot (Reset MOK -> Continue -> Yes):"
            sudo mokutil --reset
            MOK_REMOVAL_QUEUED=1
        fi
    fi
}

if [[ $WITH_EAC -eq 1 ]]; then
    configure_eac_kernel_args
    check_eac_mok_conflicts
else
    configure_akmods_mok_secureboot
fi

echo
info "Stan Secure Boot i wpisów UEFI:" "Secure Boot and UEFI entries status:"
mokutil --sb-state 2>/dev/null || true
if command -v efibootmgr >/dev/null 2>&1; then
    efibootmgr 2>/dev/null | head -n 15 || true
fi

if [[ $WITH_EAC -eq 1 ]]; then
    echo
    info "Podsumowanie wymagań Easy Anti-Cheat (Linux v2):" "Easy Anti-Cheat (Linux v2) requirements summary:"
    echo "  TPM 2.0: $(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || echo 'ok (/dev/tpmrm0)')"
    if [[ -r /sys/kernel/security/lockdown ]]; then
        echo "  Lockdown (teraz): $(cat /sys/kernel/security/lockdown)"
    fi
    if [[ -r /sys/kernel/security/lsm ]]; then
        echo "  LSM (teraz): $(cat /sys/kernel/security/lsm)"
    fi
    if [[ -r /proc/sys/kernel/kexec_load_disabled ]]; then
        echo "  kexec_load_disabled (teraz): $(cat /proc/sys/kernel/kexec_load_disabled)"
    fi
    if [[ $IS_OSTREE -eq 0 ]] && command -v grubby >/dev/null 2>&1; then
        info "Parametry domyślnego jądra (grubby):" "Default kernel arguments (grubby):"
        sudo grubby --info=DEFAULT | grep -E '^(kernel|args)=' || true
    fi
    info "Parametry jądra EAC zaczną obowiązywać po restarcie systemu." \
         "EAC kernel parameters will take effect after reboot."
fi

echo
get_sb_state
if [[ $SB_ENABLED -eq 0 ]]; then
    info "Gotowe. Zrestartuj komputer do UEFI i włącz Secure Boot (tryb Standard / fabryczne klucze Microsoft)." \
         "Done. Reboot into UEFI and enable Secure Boot (Standard mode / factory Microsoft keys)."
    print_uefi_enable_hints
else
    info "Gotowe. Secure Boot jest włączony." "Done. Secure Boot is enabled."
fi

if [[ $MOK_IMPORTED -eq 1 ]]; then
    warn "Po restarcie wybierz w niebieskim menu MOK Manager: Enroll MOK -> Continue -> Yes -> wpisz ustawione hasło -> Reboot." \
         "After reboot select in the blue MOK Manager menu: Enroll MOK -> Continue -> Yes -> enter your password -> Reboot."
elif [[ $MOK_REMOVAL_QUEUED -eq 1 ]]; then
    warn "Po restarcie wybierz w niebieskim menu MOK Manager: Delete/Reset MOK -> Continue -> Yes -> wpisz ustawione hasło -> Reboot." \
         "After reboot select in the blue MOK Manager menu: Delete/Reset MOK -> Continue -> Yes -> enter your password -> Reboot."
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo "  Sprawdzenie po starcie: mokutil --sb-state && mokutil --list-enrolled --short"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Sprawdzenie parametrów jądra: cat /sys/kernel/security/lockdown /sys/kernel/security/lsm"
        echo "  Cofnięcie parametrów EAC: $0 --remove-eac"
        echo "  Pamiętaj o zainstalowaniu usługi Epic EAC oficjalnym instalatorem."
    fi
    echo "  Odzyskiwanie: wyłącz Secure Boot w UEFI."
else
    echo "  Check after boot: mokutil --sb-state && mokutil --list-enrolled --short"
    if [[ $WITH_EAC -eq 1 ]]; then
        echo "  Check kernel parameters: cat /sys/kernel/security/lockdown /sys/kernel/security/lsm"
        echo "  Revert EAC parameters: $0 --remove-eac"
        echo "  Remember to install Epic's EAC service with its official installer."
    fi
    echo "  Recovery: disable Secure Boot in UEFI."
fi
echo

if [[ $SB_ENABLED -eq 0 && $MOK_IMPORTED -eq 0 && $MOK_REMOVAL_QUEUED -eq 0 && $NO_FIRMWARE_SETUP -eq 0 ]]; then
    REBOOT_TO_FIRMWARE=1
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system do ustawień UEFI? [T/N]: "
    else
        RESTART_PROMPT="Do you want to reboot into UEFI firmware settings now? [Y/N]: "
    fi
else
    REBOOT_TO_FIRMWARE=0
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
    else
        RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
    fi
fi

echo -en "${BLU}==> ${RESTART_PROMPT}${RST}"
RESTART_CHOICE=""
if [[ -r /dev/tty ]]; then
    read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
else
    read -r RESTART_CHOICE || RESTART_CHOICE=""
fi
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0