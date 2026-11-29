#!/bin/bash
# =========================================
# KOMPLEKSOWY SKRYPT KONFIGURACYJNY Fedora
# =========================================

set -Eeuo pipefail
export PATH="/usr/sbin:/sbin:$PATH"

detect_system_lang() {
    local sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    if [[ "$sys_lang" == pl* ]]; then
        echo "pl"
    else
        echo "en"
    fi
}
SCRIPT_LANG="$(detect_system_lang)"

INFO='\033[0;34m'
SUCCESS='\033[0;32m'
WARN='\033[0;33m'
ERR='\033[0;31m'
NC='\033[0m'

TMP_LOG="$(mktemp /tmp/fedora-install-log.XXXXXX)"
LOG_FILE="$HOME/install_error_$(date +%Y%m%d_%H%M%S).log"
RPM_DIR="$(mktemp -d /tmp/rpms.XXXXXX)"

FAILED_PACKAGES=()
SUDOERS_TMP=""
LIBVIRT_NET_XML=""
LIBVIRT_NET_BAK=""
LIBVIRT_NET_RESTORE=0
LSFG_TMP=""
BRAVE_GNUPGHOME=""
SUDO_READY=0
USE_RUN0=0
SUDO_KEEPALIVE_PID=""
QUIET_WARNS=0
PACKAGEKIT_MASKED_UNITS=()
RUN0_NOPASSWD_FILE="/etc/polkit-1/rules.d/51-run0-nopasswd.rules"
TEMP_SUDOERS="/etc/sudoers.d/99-temp-installer"
PROTECTED_CONF="/etc/dnf/protected.d/99-installer-core.conf"

exec 3>&1
exec >>"$TMP_LOG" 2>&1

_sudo_n() {
    if [ "${USE_RUN0:-0}" -eq 1 ]; then
        sudo "$@"
    else
        sudo -n "$@"
    fi
}

cleanup_on_exit() {
    local exit_code=$?
    trap '' INT TERM HUP
    trap - ERR
    set +e

    [ -n "${SUDO_KEEPALIVE_PID:-}" ] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null
    declare -F restore_packagekit >/dev/null && restore_packagekit

    if [ "${SUDO_READY:-0}" = "1" ] && [ "${LIBVIRT_NET_RESTORE:-0}" = "1" ] && [ -s "${LIBVIRT_NET_BAK:-}" ]; then
        _sudo_n virsh net-define "$LIBVIRT_NET_BAK" &>/dev/null
        _sudo_n virsh net-start default &>/dev/null
        _sudo_n virsh net-autostart default &>/dev/null
    fi

    rm -f "$SUDOERS_TMP" "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK" /tmp/discord.rpm
    rm -rf "$RPM_DIR" "$LSFG_TMP" "$BRAVE_GNUPGHOME"

    if [ "$exit_code" -ne 0 ] || [ "${#FAILED_PACKAGES[@]}" -gt 0 ] || [ "${QUIET_WARNS:-0}" -gt 0 ]; then
        cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null
    else
        rm -f "$LOG_FILE"
    fi

    {
        printf '\033[?7h'
        if [ "$exit_code" -ne 0 ] || [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
            echo -e "\n"
        fi
        if [ "$exit_code" -ne 0 ]; then
            if [[ "$SCRIPT_LANG" == "pl" ]]; then
                echo -e "${ERR}[X] Wystąpił błąd (kod: $exit_code). Szczegółowy log zapisano w: $LOG_FILE${NC}"
            else
                echo -e "${ERR}[X] An error occurred (code: $exit_code). Detailed log saved to: $LOG_FILE${NC}"
            fi
        fi
    } >&3 2>/dev/null
    rm -f "$TMP_LOG"

    local do_reboot=0
    [ "$exit_code" -eq 0 ] && [ "${DO_REBOOT:-0}" = "1" ] && do_reboot=1
    if [ "${SUDO_READY:-0}" = "1" ]; then
        _sudo_n sh -c 'rm -f "$1" "$2" "$3"; systemctl try-restart polkit 2>/dev/null; if [ "$4" = 1 ]; then systemctl reboot; fi' _ \
            "$RUN0_NOPASSWD_FILE" "$TEMP_SUDOERS" "$PROTECTED_CONF" "$do_reboot"
    fi
}
trap cleanup_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

_pick_msg() { [[ "$SCRIPT_LANG" == "pl" ]] && echo "$1" || echo "$2"; }
_log_write() { printf "\r\033[K" >&3 2>/dev/null || true; echo -e "$1" >&3 2>/dev/null || true; echo -e "$1"; cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null || true; }
log_info()  { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${INFO}==> $m${NC}"; }
log_ok()    { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${SUCCESS}[OK] $m${NC}"; }
log_err()   { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${ERR}[X] ERROR: $m${NC}"; }
log_warn()  { local m; m="$(_pick_msg "$1" "$2")"; _log_write "${WARN}[!] WARN: $m${NC}"; }
log_quiet() { local m; m="$(_pick_msg "$1" "$2")"; QUIET_WARNS=$((QUIET_WARNS + 1)); echo "[!] WARN: $m"; cp -f "$TMP_LOG" "$LOG_FILE" 2>/dev/null || true; }

trap 'log_err "Błąd w linii $LINENO. Polecenie: $BASH_COMMAND" "Error at line $LINENO. Command: $BASH_COMMAND"' ERR

# ==========================================================
# PACKAGEKIT + BLOKADA DNF/RPM
# ==========================================================
PACKAGEKIT_MASKED=0
PACKAGEKIT_UNITS=(
    packagekit.service packagekit-offline-update.service
    dnf-makecache.timer dnf-makecache.service
    dnf5-makecache.timer dnf5-makecache.service
)

disable_packagekit() {
    [[ "${PACKAGEKIT_MASKED:-0}" -eq 1 ]] && return 0
    PACKAGEKIT_MASKED=1
    sudo systemctl stop "${PACKAGEKIT_UNITS[@]}" 2>/dev/null || true
    if command -v killall >/dev/null 2>&1; then
        sudo killall -q packagekitd 2>/dev/null || true
    else
        sudo pkill -x packagekitd 2>/dev/null || true
    fi
    local u state
    for u in "${PACKAGEKIT_UNITS[@]}"; do
        state="$(systemctl is-enabled "$u" 2>/dev/null || true)"
        [[ "$state" == masked* ]] && continue
        PACKAGEKIT_MASKED_UNITS+=("$u")
        sudo systemctl mask "$u" 2>/dev/null || true
    done
}

restore_packagekit() {
    [[ "${PACKAGEKIT_MASKED:-0}" -eq 1 ]] || return 0
    if [ "${#PACKAGEKIT_MASKED_UNITS[@]}" -gt 0 ]; then
        _sudo_n systemctl unmask "${PACKAGEKIT_MASKED_UNITS[@]}" 2>/dev/null || true
    fi
    PACKAGEKIT_MASKED=0
}

_rpm_lock_busy() {
    local f
    for f in /var/lib/rpm/.rpm.lock /usr/lib/sysimage/rpm/.rpm.lock \
             /var/cache/dnf/metadata_lock.pid; do
        [[ -e "$f" ]] || continue
        sudo fuser "$f" >/dev/null 2>&1 && return 0
    done
    pgrep -x 'dnf|dnf5|dnf-automatic|rpm|packagekitd' >/dev/null 2>&1 && return 0
    return 1
}

wait_for_rpm_lock() {
    local timeout="${1:-300}" waited=0
    disable_packagekit
    while _rpm_lock_busy; do
        if (( waited >= timeout )); then
            log_warn "Blokada dnf/rpm trwa ponad ${timeout}s - próbuję ją zwolnić." \
                     "dnf/rpm lock held for over ${timeout}s - trying to release it."
            sudo killall -q packagekitd 2>/dev/null || sudo pkill -x packagekitd 2>/dev/null || true
            if pgrep -x 'dnf|dnf5|rpm' >/dev/null 2>&1; then
                log_warn "Transakcja dnf/rpm wciąż trwa - nie ruszam plików blokady, kontynuuję." \
                         "A dnf/rpm transaction is still running - leaving the lock files alone, continuing."
            else
                sudo rm -f /var/cache/dnf/metadata_lock.pid /var/cache/libdnf5/*.lock 2>/dev/null || true
            fi
            break
        fi
        sleep 3
        waited=$(( waited + 3 ))
    done
}

show_progress() {
    local step=$1
    local total=$2
    local msg=$3
    local percent=$(( step * 100 / total ))

    local cols
    cols=$(stty size </dev/tty 2>/dev/null || true)
    cols="${cols##* }"
    [[ "$cols" =~ ^[0-9]+$ ]] && (( cols > 0 )) || cols=80

    local bar_width=50
    local reserved=14
    if (( cols - reserved < bar_width )); then
        bar_width=$(( cols - reserved ))
        (( bar_width < 10 )) && bar_width=10
    fi

    local overhead=$(( bar_width + reserved ))
    local avail=$(( cols - overhead ))
    if (( avail < 5 )); then avail=5; fi
    if (( ${#msg} > avail )); then
        msg="${msg:0:$((avail - 3))}..."
    fi

    local filled=$(( percent * bar_width / 100 ))
    local empty=$(( bar_width - filled ))

    local bar_filled=""
    local bar_empty=""
    if [ $filled -gt 0 ]; then printf -v bar_filled '%*s' "$filled" ''; bar_filled="${bar_filled// /#}"; fi
    if [ $empty -gt 0 ]; then printf -v bar_empty '%*s' "$empty" ''; bar_empty="${bar_empty// /-}"; fi

    printf "\r\033[K[\033[1;32m%s\033[0;90m%s\033[0m] %3d%% | \033[1;36m%s\033[0m" "$bar_filled" "$bar_empty" "$percent" "$msg" >&3 2>/dev/null || true
}

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    MSG_PHASE_1="[1/4] Przygotowywanie..."
    MSG_PHASE_2="[2/4] Instalacja..."
    MSG_PHASE_3="[3/4] Optymalizacja..."
    MSG_PHASE_4="[4/4] Finalizowanie..."
else
    MSG_PHASE_1="[1/4] Preparing..."
    MSG_PHASE_2="[2/4] Installing..."
    MSG_PHASE_3="[3/4] Optimizing..."
    MSG_PHASE_4="[4/4] Finalizing..."
fi

TOTAL_STEPS=12

if [[ "$EUID" -eq 0 ]]; then
    if [[ "$SCRIPT_LANG" == "pl" ]]; then
        echo -e "${ERR}[X] Nie uruchamiaj skryptu jako root. Użyj zwykłego użytkownika z sudo.${NC}" >&3 2>/dev/null || true
    else
        echo -e "${ERR}[X] Do not run this script as root. Run as a normal user with sudo.${NC}" >&3 2>/dev/null || true
    fi
    exit 1
fi

CURRENT_USER=$(whoami)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"

printf '\033[?7h\n' >&3 2>/dev/null || true

USE_RUN0=0
SUDO_VERSION_OUT="$(sudo --version 2>/dev/null || true)"
if ! command -v visudo >/dev/null 2>&1 || grep -qi "run0" <<< "$SUDO_VERSION_OUT"; then
    USE_RUN0=1
fi

if [[ "$USE_RUN0" -eq 1 ]]; then
    if printf 'polkit.addRule(function(action, subject) {\n    if (subject.user == "%s") {\n        return polkit.Result.YES;\n    }\n});\n' "$CURRENT_USER" | sudo tee "$RUN0_NOPASSWD_FILE" > /dev/null; then
        SUDO_READY=1
        sudo systemctl try-restart polkit 2>/dev/null || true
    else
        log_err "Nie udało się uzyskać uprawnień administratora." "Failed to obtain administrator privileges."
        exit 1
    fi
else
    sudo -v
    SUDO_READY=1

    (
        set +e
        trap - ERR
        while true; do
            sudo -n true
            sleep 60
            kill -0 "$$" 2>/dev/null || exit
        done
    ) &
    SUDO_KEEPALIVE_PID=$!

    SUDOERS_TMP="$(mktemp)"
    echo "$CURRENT_USER ALL=(ALL) NOPASSWD: ALL" > "$SUDOERS_TMP"
    if sudo visudo -cf "$SUDOERS_TMP" &>/dev/null; then
        sudo install -m 0440 -o root -g root "$SUDOERS_TMP" "$TEMP_SUDOERS"
    else
        rm -f "$SUDOERS_TMP"
        if [[ "$SCRIPT_LANG" == "pl" ]]; then
            echo -e "${ERR}[X] Nieprawidłowa składnia pliku sudoers – przerywam.${NC}" >&3 2>/dev/null || true
        else
            echo -e "${ERR}[X] Invalid sudoers rule syntax - aborting.${NC}" >&3 2>/dev/null || true
        fi
        exit 1
    fi
    rm -f "$SUDOERS_TMP"
    SUDOERS_TMP=""
fi

printf '\033[?7l' >&3 2>/dev/null || true

# ==========================================================
#  ETAP 1/4: PRZYGOTOWYWANIE
# ==========================================================
show_progress 0 $TOTAL_STEPS "$MSG_PHASE_1"

disable_packagekit

pkg_installed() {
    rpm -q "$1" &>/dev/null
}

install_dnf_pkgs() {
    wait_for_rpm_lock
    local -a opts=() valid_pkgs=()
    local arg pkg
    for arg in "$@"; do
        if [[ "$arg" == -* ]]; then
            opts+=("$arg")
        elif [[ "$arg" == @* ]]; then
            valid_pkgs+=("$arg")
        elif pkg_installed "$arg"; then
            continue
        elif [[ -n "$(dnf5 repoquery -q "$arg" 2>/dev/null || true)" ]]; then
            valid_pkgs+=("$arg")
        else
            FAILED_PACKAGES+=("$arg")
        fi
    done
    for pkg in "${valid_pkgs[@]}"; do
        sudo dnf5 install -y "${opts[@]}" "$pkg" || FAILED_PACKAGES+=("$pkg")
    done
}

for DNF_CONF in /etc/dnf/dnf.conf /etc/dnf/dnf5.conf; do
    if [[ -f "$DNF_CONF" ]]; then
        sudo sed -i '/^fastestmirror=/d; /^retries=/d; /^timeout=/d; /^max_parallel_downloads=/d; /^ip_resolve=/d' "$DNF_CONF" || true
        echo -e "fastestmirror=False\nmax_parallel_downloads=10\nretries=10\ntimeout=120\nip_resolve=4" | sudo tee -a "$DNF_CONF" > /dev/null
    fi
done

wait_for_rpm_lock
sudo dnf5 makecache --refresh || log_quiet "dnf5 makecache zakończył się błędem." "dnf5 makecache failed."
sudo dnf5 upgrade -y --refresh || log_quiet "dnf5 upgrade zakończył się błędem." "dnf5 upgrade failed."

install_dnf_pkgs wget2-wget curl pciutils dconf dnf-plugins-core gnupg2 xz

GPU_TYPE="unknown"
HYBRID_GPU=false
GPU_VENDORS=()
GPU_UNKNOWN_PKGS=(
    mesa-dri-drivers.x86_64 mesa-dri-drivers.i686 mesa-vulkan-drivers.x86_64 mesa-vulkan-drivers.i686
    mesa-libGL.x86_64 mesa-libGL.i686 vulkan-headers vulkan-loader-devel vulkan-tools
    mesa-libOpenCL.x86_64
)
if command -v lspci &>/dev/null; then
    GPU_INFO=$(lspci | grep -i -E "vga|3d|display" || true)

    grep -qi "nvidia" <<< "$GPU_INFO" && GPU_VENDORS+=("nvidia")
    grep -qi -E "\b(amd|ati)\b|advanced micro devices|radeon" <<< "$GPU_INFO" && GPU_VENDORS+=("amd")
    grep -qi "intel" <<< "$GPU_INFO" && GPU_VENDORS+=("intel")

    TOTAL_KNOWN=${#GPU_VENDORS[@]}

    if [ -z "$GPU_INFO" ] || [ "$TOTAL_KNOWN" -eq 0 ]; then
        HYBRID_GPU=false
        install_dnf_pkgs --skip-unavailable "${GPU_UNKNOWN_PKGS[@]}"
    elif [ "$TOTAL_KNOWN" -ge 2 ]; then
        HYBRID_GPU=true
        GPU_TYPE="$(IFS=+; echo "${GPU_VENDORS[*]}")"
        _pick_msg "Wykryto hybrydowy układ graficzny (HYBRID_GPU=$HYBRID_GPU): $GPU_TYPE" "Detected a hybrid GPU setup (HYBRID_GPU=$HYBRID_GPU): $GPU_TYPE"
    else
        HYBRID_GPU=false
        GPU_TYPE="${GPU_VENDORS[0]}"
    fi
else
    install_dnf_pkgs --skip-unavailable "${GPU_UNKNOWN_PKGS[@]}"
fi

if [ -f "$SCRIPT_DIR/.update.sh" ]; then
    cp -af "$SCRIPT_DIR/.update.sh" ~/.update.sh
    chmod +x ~/.update.sh
fi

if [ -d "$SCRIPT_DIR/.local" ]; then
    mkdir -p ~/.local
    cp -afT "$SCRIPT_DIR/.local" ~/.local
fi

if [ -d "$SCRIPT_DIR/.config" ]; then
    mkdir -p ~/.config
    cp -afT "$SCRIPT_DIR/.config" ~/.config
fi

show_progress 1 $TOTAL_STEPS "$MSG_PHASE_1"

TO_REMOVE=(
    konqueror plasma-browser-integration plasma-vault cosmic-player pragha
    plasma-thunderbolt kontact kmail kontrast plasma-welcome showtime elisa-player
    rhythmbox dragon exaile mpv kwalletmanager5 gnome-music totem juk yelp
    evolution-bogofilter evolution-spamassassin evolution evolution-ews evolution-data-server
    kaddressbook kdepim-runtime akonadi-server akregator korganizer parole
    epiphany decibels gnome-calendar gnome-clocks gnome-user-docs transmission-qt
    gnome-contacts gnome-maps gnome-weather transmission-gtk
)
wait_for_rpm_lock

CORE_PKGS=(plasma-desktop plasma-workspace gnome-shell gnome-session gdm plasma-login-manager NetworkManager sudo cosmic-session systemd)
sudo mkdir -p /etc/dnf/protected.d
printf '%s\n' "${CORE_PKGS[@]}" | sudo tee "$PROTECTED_CONF" > /dev/null
for core in "${CORE_PKGS[@]}"; do
    pkg_installed "$core" && sudo dnf5 mark install "$core" || true
done

INSTALLED_PACKAGES=()
for pkg in "${TO_REMOVE[@]}"; do
    pkg_installed "$pkg" && INSTALLED_PACKAGES+=("$pkg")
done
if [ "${#INSTALLED_PACKAGES[@]}" -gt 0 ]; then
    if ! sudo dnf5 remove -y "${INSTALLED_PACKAGES[@]}"; then
        removed_any=1
        while [ "$removed_any" -eq 1 ]; do
            removed_any=0
            for pkg in "${INSTALLED_PACKAGES[@]}"; do
                pkg_installed "$pkg" || continue
                sudo dnf5 remove -y "$pkg" 2>/dev/null && removed_any=1
            done
        done
        STILL_INSTALLED=()
        for pkg in "${INSTALLED_PACKAGES[@]}"; do
            pkg_installed "$pkg" && STILL_INSTALLED+=("$pkg")
        done
        if [ "${#STILL_INSTALLED[@]}" -gt 0 ]; then
            log_quiet "Nie udało się usunąć: ${STILL_INSTALLED[*]}" "Could not remove: ${STILL_INSTALLED[*]}"
        fi
    fi
fi
sudo dnf5 autoremove -y || log_quiet "dnf5 autoremove pominięty/nieudany (ochrona pakietów pulpitu)." "dnf5 autoremove skipped/failed (desktop package protection)."
sudo rm -f "$PROTECTED_CONF"

if pkg_installed plasma-desktop || pkg_installed plasma-workspace; then
    mkdir -p ~/.config
    cat > ~/.config/kwalletrc << 'EOF'
[Wallet]
Close When Idle=false
Close on Screensaver=false
Default Wallet=kdewallet
Enabled=false
First Use=false
Idle Timeout=10
Launch Manager=false
Leave Manager Open=false
Leave Open=true
Prompt on Open=false
Use One Wallet=true

[org.freedesktop.secrets]
apiEnabled=false
EOF
fi
rm -rf ~/.local/share/akonadi ~/.local/share/kmail2 ~/.local/share/local-mail ~/.local/share/contacts ~/.local/share/korganizer ~/.local/share/akregator ~/.local/share/kontact ~/.local/share/konqueror
rm -rf ~/.config/akonadi* ~/.config/kmail* ~/.config/kontact* ~/.config/korganizer* ~/.config/kaddressbook* ~/.config/akregator* ~/.config/emailidentities ~/.config/mailtransports
rm -rf ~/.cache/akonadi* ~/.cache/kmail* ~/.cache/kontact* ~/.cache/korganizer* ~/.cache/kaddressbook* ~/.cache/akregator* ~/.cache/konqueror*
rm -rf ~/.local/share/{epiphany,decibels,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,evolution,gnome-calendar,gnome-clocks,gnome-music,parole,rhythmbox,showtime,dragonplayer,elisa,cosmic-player,transmission,pragha,totem,exaile,mpv,juk}
rm -rf ~/.config/{epiphany,decibels,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,evolution,gnome-calendar,gnome-clocks,gnome-music,parole,rhythmbox,showtime,dragonplayer,elisa,cosmic-player,transmission,pragha,totem,exaile,mpv,juk}
rm -rf ~/.cache/{epiphany,decibels,gnome-user-docs,gnome-contacts,gnome-maps,gnome-weather,evolution,gnome-calendar,gnome-clocks,gnome-music,parole,rhythmbox,showtime,dragonplayer,elisa,cosmic-player,transmission,pragha,totem,exaile,mpv,juk}
command -v dconf &>/dev/null && dconf reset -f /org/gnome/evolution/ || true

show_progress 2 $TOTAL_STEPS "$MSG_PHASE_1"

FEDORA_VER=$(rpm -E %fedora)
wait_for_rpm_lock
RPMFUSION_URLS=()
pkg_installed rpmfusion-free-release || RPMFUSION_URLS+=("https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${FEDORA_VER}.noarch.rpm")
pkg_installed rpmfusion-nonfree-release || RPMFUSION_URLS+=("https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${FEDORA_VER}.noarch.rpm")
if (( ${#RPMFUSION_URLS[@]} > 0 )); then
    sudo dnf5 install -y --no-gpgchecks "${RPMFUSION_URLS[@]}" || true
fi

mapfile -t OLD_GOOGLE_KEYS < <(rpm -qa 'gpg-pubkey*' --qf '%{NAME}-%{VERSION}-%{RELEASE} %{PACKAGER}\n' 2>/dev/null \
    | grep -i 'linux-packages-keymaster@google.com\|Google, Inc' \
    | cut -d' ' -f1 || true)
if (( ${#OLD_GOOGLE_KEYS[@]} > 0 )); then
    sudo rpm -e "${OLD_GOOGLE_KEYS[@]}" 2>/dev/null || true
fi
sudo rpm --import https://dl.google.com/linux/linux_signing_key.pub || true

sudo tee /etc/yum.repos.d/google-chrome.repo > /dev/null <<'EOF'
[google-chrome]
name=Google Chrome
baseurl=http://dl.google.com/linux/chrome/rpm/stable/x86_64
enabled=1
gpgcheck=1
gpgkey=https://dl.google.com/linux/linux_signing_key.pub
EOF

BRAVE_KEY_ID="0686B78420038257"
if ! sudo rpm --import https://brave-browser-rpm-release.s3.brave.com/brave-core.asc 2>/dev/null; then
    BRAVE_GNUPGHOME="$(mktemp -d)"
    if ! gpg --homedir "$BRAVE_GNUPGHOME" --keyserver hkps://keyserver.ubuntu.com --recv-keys "$BRAVE_KEY_ID" 2>/dev/null; then
        gpg --homedir "$BRAVE_GNUPGHOME" --keyserver hkps://keys.openpgp.org --recv-keys "$BRAVE_KEY_ID" || true
    fi
    gpg --homedir "$BRAVE_GNUPGHOME" --armor --export "$BRAVE_KEY_ID" > "$BRAVE_GNUPGHOME/brave-core.asc" 2>/dev/null || true
    sudo rpm --import "$BRAVE_GNUPGHOME/brave-core.asc" 2>/dev/null || true
    rm -rf "$BRAVE_GNUPGHOME"
fi

wait_for_rpm_lock
sudo dnf5 config-manager addrepo --overwrite --from-repofile=https://brave-browser-rpm-release.s3.brave.com/brave-browser.repo 2>/dev/null || \
    sudo dnf5 config-manager addrepo --from-repofile=https://brave-browser-rpm-release.s3.brave.com/brave-browser.repo 2>/dev/null || true
sudo dnf5 -y copr enable rok/cdemu || true
sudo dnf5 -y copr enable faugus/faugus-launcher || true

sudo mkdir -p /etc/NetworkManager/conf.d
echo -e "[main]\ndns=default\nrc-manager=symlink" | sudo tee /etc/NetworkManager/conf.d/dns.conf > /dev/null
echo -e "[global-dns]\n\n[global-dns-domain-*]\nservers=1.1.1.2,1.0.0.2,2606:4700:4700::1112,2606:4700:4700::1002" | sudo tee /etc/NetworkManager/conf.d/global-dns.conf > /dev/null

sudo nmcli general reload 2>/dev/null || sudo systemctl reload NetworkManager 2>/dev/null || true
ACTIVE_CONN="$(nmcli -t -f UUID,DEVICE connection show --active 2>/dev/null \
    | awk -F: '$2 != "" && $2 != "lo" && $2 !~ /^(virbr|docker|br-|veth|tun|tap)/ {print $1; exit}' || true)"
if [[ -n "$ACTIVE_CONN" ]]; then
    sudo nmcli connection modify uuid "$ACTIVE_CONN" ipv4.dns "1.1.1.2,1.0.0.2" ipv6.dns "2606:4700:4700::1112,2606:4700:4700::1002" || true
    sudo nmcli connection up uuid "$ACTIVE_CONN" || true
fi

show_progress 3 $TOTAL_STEPS "$MSG_PHASE_1"

# ==========================================================
#  ETAP 2/4: INSTALACJA
# ==========================================================
show_progress 4 $TOTAL_STEPS "$MSG_PHASE_2"

show_progress 5 $TOTAL_STEPS "$MSG_PHASE_2"

SYSTEM_PKGS=(
    google-chrome-stable brave-origin
    dconf-editor hunspell-pl fastfetch unrar git mc exfatprogs ntfs-3g vim-enhanced
    os-prober android-tools fsarchiver inxi pv rsync python3-defusedxml ghostwriter
    python3-packaging python3-pip pipx 7zip zenity innoextract makeself
    bleachbit timeshift vlc vlc-plugins-extra
    audacity gimp gmic gmic-gimp mixxx kdenlive soundconverter HandBrake-gui
    telegram-desktop qbittorrent audacious pkgconf-pkg-config gnome-disk-utility
    wine winetricks gamemode gamescope mangohud
    cmake meson ninja-build python3-tqdm just gcc-c++ clang llvm mesa-libGL-devel
    bluez-tools zsh zsh-syntax-highlighting zsh-autosuggestions
    @development-tools @c-development gcc make flatpak
    kernel-devel kernel-devel-matched kernel-headers elfutils-libelf-devel
    cdemu-daemon cdemu-client gcdemu
    virt-manager qemu-kvm qemu-img libvirt libvirt-daemon-kvm
    qt6-qtbase qt6-qtdeclarative
)

PKGS_32BIT=(
    glibc.i686 libstdc++.i686 libgcc.i686 vulkan-loader.i686
    alsa-lib.i686 alsa-plugins-pulseaudio.i686 pipewire-alsa.i686 pipewire-libs.i686
    pulseaudio-libs.i686 openal-soft.i686 mangohud.i686 gamemode.i686
    openssl-libs.i686 nss.i686 nspr.i686 libXcomposite.i686 libXcursor.i686
    libXdamage.i686 libXext.i686 libXfixes.i686 libXi.i686 libXrandr.i686
    libXrender.i686 libXtst.i686 libxkbcommon.i686
)

PKGS_CODECS=(
    ffmpeg x264 gstreamer1-plugin-libav gstreamer1-plugins-bad-freeworld gstreamer1-plugins-good
    gstreamer1-plugins-bad-free gstreamer1-plugins-ugly
)

for vendor in "${GPU_VENDORS[@]}"; do
    case "$vendor" in
        "nvidia") SYSTEM_PKGS+=(akmod-nvidia-open xorg-x11-drv-nvidia-libs.x86_64 xorg-x11-drv-nvidia-libs.i686 libva-nvidia-driver.x86_64 libva-nvidia-driver.i686 xorg-x11-drv-nvidia-cuda-libs.x86_64 xorg-x11-drv-nvidia-cuda-libs.i686) ;;
        "amd")    SYSTEM_PKGS+=(mesa-dri-drivers.x86_64 mesa-dri-drivers.i686 mesa-vulkan-drivers.x86_64 mesa-vulkan-drivers.i686 mesa-libGL.x86_64 mesa-libGL.i686 vulkan-headers vulkan-loader-devel vulkan-tools mesa-va-drivers-freeworld.x86_64 mesa-va-drivers-freeworld.i686 mesa-libOpenCL.x86_64) ;;
        "intel")  SYSTEM_PKGS+=(mesa-dri-drivers.x86_64 mesa-dri-drivers.i686 mesa-vulkan-drivers.x86_64 mesa-vulkan-drivers.i686 mesa-libGL.x86_64 mesa-libGL.i686 vulkan-headers vulkan-loader-devel vulkan-tools intel-media-driver intel-compute-runtime) ;;
    esac
done

wait_for_rpm_lock
if ! pkg_installed "kernel-devel-$(uname -r)" && [[ -n "$(dnf5 repoquery -q "kernel-devel-$(uname -r)" 2>/dev/null || true)" ]]; then
    SYSTEM_PKGS+=("kernel-devel-$(uname -r)")
fi

if [ "${#SYSTEM_PKGS[@]}" -gt 0 ]; then
    readarray -t SYSTEM_PKGS < <(printf '%s\n' "${SYSTEM_PKGS[@]}" | awk '!seen[$0]++')
fi

install_dnf_pkgs --skip-unavailable "${SYSTEM_PKGS[@]}"
install_dnf_pkgs --skip-unavailable "${PKGS_32BIT[@]}"
install_dnf_pkgs --allowerasing --skip-unavailable "${PKGS_CODECS[@]}"

if [[ $GPU_TYPE == *"amd"* ]]; then
    install_dnf_pkgs --allowerasing --skip-unavailable mesa-vulkan-drivers-freeworld.x86_64 mesa-vulkan-drivers-freeworld.i686
fi

sudo depmod -a &>/dev/null || true

sudo systemctl disable --now cdemu-daemon 2>/dev/null || true
sudo systemctl mask cdemu-daemon 2>/dev/null || true
mkdir -p "$HOME/.config/autostart"
for f in /etc/xdg/autostart/gcdemu.desktop /etc/xdg/autostart/cdemu.desktop /usr/share/applications/gcdemu.desktop; do
    if [[ -f "$f" ]]; then
        cp -f "$f" "$HOME/.config/autostart/$(basename "$f")"
        if grep -q '^Hidden=' "$HOME/.config/autostart/$(basename "$f")"; then
            sed -i 's/^Hidden=.*/Hidden=true/' "$HOME/.config/autostart/$(basename "$f")" || true
        else
            echo "Hidden=true" >> "$HOME/.config/autostart/$(basename "$f")"
        fi
    fi
done
pkill -f gcdemu 2>/dev/null || true

setup_cdemu_context_menu() {
    local bin_dir="$HOME/.local/bin"
    local helper="$bin_dir/cdemu-helper.sh"
    local mime_type="application/x-cdemu-image"
    local ext_list_noiso="bin cue nrg mds mdf ccd cdi b6t b5t isz img"
    local mime_type_iso="application/x-cd-image"
    local ext_list_iso="iso"
    local ext_list="${ext_list_iso} ${ext_list_noiso}"
    local ext_glob_semi=""
    local e
    for e in $ext_list; do ext_glob_semi="${ext_glob_semi}*.${e};"; done

    mkdir -p "$bin_dir" "$HOME/.local/share/mime/packages"

    cat > "$HOME/.local/share/mime/packages/cdemu-images.xml" << XMLEOF
<?xml version="1.0" encoding="UTF-8"?>
<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
  <mime-type type="${mime_type}">
    <comment>CD/DVD disc image (CDEmu)</comment>
    <comment xml:lang="pl">Obraz płyty CD/DVD (CDEmu)</comment>
$(for e in $ext_list_noiso; do echo "    <glob pattern=\"*.${e}\" weight=\"100\"/>"; done)
  </mime-type>
</mime-info>
XMLEOF

    if command -v update-mime-database >/dev/null 2>&1; then
        update-mime-database "$HOME/.local/share/mime" >/dev/null 2>&1 || true
    fi

    cat > "$helper" << 'HELPEREOF'
#!/bin/bash

set -uo pipefail

sys_lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
if [[ "$sys_lang" == pl* ]]; then
    HELPER_LANG="pl"
else
    HELPER_LANG="en"
fi

msg() { [[ "$HELPER_LANG" == "pl" ]] && echo "$1" || echo "$2"; }

ACTION="${1:-}"
shift || true

notify() {
    if have_notify=$(command -v notify-send 2>/dev/null); then
        "$have_notify" -i media-optical "CDEmu" "$1"
    else
        echo "$1"
    fi
}

if ! command -v cdemu >/dev/null 2>&1; then
    notify "$(msg "Nie znaleziono polecenia 'cdemu'. Zainstaluj cdemu-daemon i cdemu-client." "Command 'cdemu' not found. Please install cdemu-daemon and cdemu-client.")"
    exit 1
fi

if [ "$#" -eq 0 ]; then
    msg "Nie podano pliku obrazu." "No image file specified." >&2
    exit 1
fi

case "$ACTION" in
    mount)
        for IMAGE in "$@"; do
            DEV=$(cdemu status 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2=="False" {print $1; exit}')
            if [ -z "$DEV" ]; then
                notify "$(msg "Brak wolnych napędów CDEmu. Dodaj napęd: cdemu add-device" "No free CDEmu devices available. Add a device: cdemu add-device")"
                exit 1
            fi
            if cdemu load "$DEV" "$IMAGE"; then
                notify "$(msg "Zamontowano: $(basename "$IMAGE") (napęd $DEV)" "Mounted: $(basename "$IMAGE") (device $DEV)")"
            else
                notify "$(msg "Błąd montowania: $(basename "$IMAGE")" "Failed to mount: $(basename "$IMAGE")")"
            fi
        done
        ;;
    unmount)
        for IMAGE in "$@"; do
            BASE=$(basename "$IMAGE")
            DEV=$(cdemu status 2>/dev/null | awk -v b="$BASE" '$1 ~ /^[0-9]+$/ && $2=="True" && index($0,b) {print $1; exit}')
            if [ -z "$DEV" ]; then
                DEV=$(cdemu status 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && $2=="True" {print $1}')
                DEV=$(echo "$DEV" | head -n1)
            fi
            if [ -z "$DEV" ]; then
                notify "$(msg "Nie znaleziono zamontowanego obrazu: $BASE" "No mounted image found: $BASE")"
                continue
            fi
            if cdemu unload "$DEV"; then
                notify "$(msg "Odmontowano: $BASE (napęd $DEV)" "Unmounted: $BASE (device $DEV)")"
            else
                notify "$(msg "Błąd odmontowania: $BASE" "Failed to unmount: $BASE")"
            fi
        done
        ;;
    *)
        msg "Użycie: $0 {mount|unmount} plik_obrazu [plik_obrazu ...]" "Usage: $0 {mount|unmount} image_file [image_file ...]" >&2
        exit 1
        ;;
esac
HELPEREOF
    chmod +x "$helper"

    local native_integration=false

    if command -v dolphin >/dev/null 2>&1; then
        local kde_dir="$HOME/.local/share/kio/servicemenus"
        mkdir -p "$kde_dir"
        cat > "$kde_dir/cdemu.desktop" << KDEEOF
[Desktop Entry]
Type=Service
X-KDE-ServiceTypes=KonqPopupMenu/Plugin,FileManager/ServiceMenu
MimeType=${mime_type};
Actions=cdemuMount;cdemuUnmount;
X-KDE-Priority=TopLevel
X-KDE-Submenu=CDEmu

[Desktop Action cdemuMount]
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Icon=media-optical
Exec=${helper} mount %F

[Desktop Action cdemuUnmount]
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Icon=media-eject
Exec=${helper} unmount %F
KDEEOF
        chmod +x "$kde_dir/cdemu.desktop"
        native_integration=true
    fi

    if command -v thunar >/dev/null 2>&1; then
        local uca="$HOME/.config/Thunar/uca.xml"
        local thunar_mount_name
        local thunar_unmount_name
        thunar_mount_name="$(_pick_msg "Zamontuj obraz w CDEmu" "Mount image in CDEmu")"
        thunar_unmount_name="$(_pick_msg "Odmontuj obraz z CDEmu" "Unmount image from CDEmu")"
        mkdir -p "$HOME/.config/Thunar"
        if [ ! -f "$uca" ]; then
            cat > "$uca" << 'UCABASEEOF'
<?xml version="1.0" encoding="UTF-8"?>
<actions>
</actions>
UCABASEEOF
        fi
        if ! grep -q "cdemu-helper.sh" "$uca" 2>/dev/null && command -v python3 >/dev/null 2>&1; then
            python3 - "$uca" "$helper" "$ext_glob_semi" "$thunar_mount_name" "$thunar_unmount_name" << 'PYEOF' || true
import sys
uca_path, helper, patterns, mount_name, unmount_name = sys.argv[1:6]
with open(uca_path, "r", encoding="utf-8") as f:
    content = f.read()

new_actions = f"""
  <action>
    <icon>media-optical</icon>
    <name>{mount_name}</name>
    <unique-id>cdemu-mount-1</unique-id>
    <command>{helper} mount %F</command>
    <patterns>{patterns}</patterns>
    <startup-notify/>
    <directories/>
    <audio-files/>
    <image-files/>
    <other-files/>
    <text-files/>
    <video-files/>
  </action>
  <action>
    <icon>media-eject</icon>
    <name>{unmount_name}</name>
    <unique-id>cdemu-unmount-1</unique-id>
    <command>{helper} unmount %F</command>
    <patterns>{patterns}</patterns>
    <startup-notify/>
    <directories/>
    <audio-files/>
    <image-files/>
    <other-files/>
    <text-files/>
    <video-files/>
  </action>
"""
content = content.replace("</actions>", new_actions + "</actions>")
with open(uca_path, "w", encoding="utf-8") as f:
    f.write(content)
PYEOF
        fi
        native_integration=true
    fi

    if command -v nemo >/dev/null 2>&1; then
        local nemo_dir="$HOME/.local/share/nemo/actions"
        local nemo_ext="${ext_list// /;};"
        mkdir -p "$nemo_dir"
        cat > "$nemo_dir/cdemu-mount.nemo_action" << NEMOEOF
[Nemo Action]
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Comment=Mount selected disc image in a CDEmu virtual drive
Comment[pl]=Montuje wybrany obraz płyty w wirtualnym napędzie CDEmu
Exec=${helper} mount %F
Icon-Name=media-optical
Selection=NotNone
Extensions=${nemo_ext}
NEMOEOF
        cat > "$nemo_dir/cdemu-unmount.nemo_action" << NEMOEOF2
[Nemo Action]
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Comment=Unmount selected disc image from CDEmu
Comment[pl]=Odmontowuje wybrany obraz płyty z CDEmu
Exec=${helper} unmount %F
Icon-Name=media-eject
Selection=NotNone
Extensions=${nemo_ext}
NEMOEOF2
        chmod +x "$nemo_dir/cdemu-mount.nemo_action" "$nemo_dir/cdemu-unmount.nemo_action"
        native_integration=true
    fi

    if command -v pcmanfm-qt >/dev/null 2>&1; then
        local lxqt_dir="$HOME/.local/share/file-manager/actions"
        mkdir -p "$lxqt_dir"
        cat > "$lxqt_dir/cdemu-mount.desktop" << LXQTEOF
[Desktop Entry]
Type=Action
Name=Mount image in CDEmu
Name[pl]=Zamontuj obraz w CDEmu
Icon=media-optical
Profiles=cdemuMountProfile;

[X-Action-Profile cdemuMountProfile]
MimeTypes=${mime_type};${mime_type_iso};
Exec=${helper} mount %F
LXQTEOF
        cat > "$lxqt_dir/cdemu-unmount.desktop" << LXQTEOF2
[Desktop Entry]
Type=Action
Name=Unmount image from CDEmu
Name[pl]=Odmontuj obraz z CDEmu
Icon=media-eject
Profiles=cdemuUnmountProfile;

[X-Action-Profile cdemuUnmountProfile]
MimeTypes=${mime_type};${mime_type_iso};
Exec=${helper} unmount %F
LXQTEOF2
        chmod +x "$lxqt_dir/cdemu-mount.desktop" "$lxqt_dir/cdemu-unmount.desktop"
        native_integration=true
    fi

    local app_dir="$HOME/.local/share/applications"
    if [ "$native_integration" = false ]; then
        mkdir -p "$app_dir"
        cat > "$app_dir/cdemu-mount.desktop" << APPEOF
[Desktop Entry]
Type=Application
Name=CDEmu — Mount image
Name[pl]=CDEmu — zamontuj obraz
Comment=Mount disc image in a CDEmu virtual drive
Comment[pl]=Montuje obraz płyty w wirtualnym napędzie CDEmu
Icon=media-optical
Exec=${helper} mount %F
Terminal=false
NoDisplay=true
MimeType=${mime_type};${mime_type_iso};
Categories=Utility;
APPEOF
        cat > "$app_dir/cdemu-unmount.desktop" << APPEOF2
[Desktop Entry]
Type=Application
Name=CDEmu — Unmount image
Name[pl]=CDEmu — odmontuj obraz
Comment=Unmount disc image from CDEmu
Comment[pl]=Odmontowuje obraz płyty z CDEmu
Icon=media-eject
Exec=${helper} unmount %F
Terminal=false
NoDisplay=true
MimeType=${mime_type};${mime_type_iso};
Categories=Utility;
APPEOF2
        chmod +x "$app_dir/cdemu-mount.desktop" "$app_dir/cdemu-unmount.desktop"
        if command -v update-desktop-database >/dev/null 2>&1; then
            update-desktop-database "$app_dir" >/dev/null 2>&1 || true
        fi
    else
        if [ -f "$app_dir/cdemu-mount.desktop" ] || [ -f "$app_dir/cdemu-unmount.desktop" ]; then
            rm -f "$app_dir/cdemu-mount.desktop" "$app_dir/cdemu-unmount.desktop"
            if command -v update-desktop-database >/dev/null 2>&1; then
                update-desktop-database "$app_dir" >/dev/null 2>&1 || true
            fi
        fi
    fi
}
setup_cdemu_context_menu

show_progress 6 $TOTAL_STEPS "$MSG_PHASE_2"

if command -v flatpak &>/dev/null; then
    sudo flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo || true
    sudo flatpak update --appstream || true
    for fp_app in com.github.tchx84.Flatseal it.mijorus.gearlever; do
        flatpak info "$fp_app" &>/dev/null || sudo flatpak install -y flathub "$fp_app" || FAILED_PACKAGES+=("flatpak:$fp_app")
    done
fi

show_progress 7 $TOTAL_STEPS "$MSG_PHASE_2"

install_dnf_pkgs faugus-launcher

mkdir -p "$RPM_DIR"
download_rpm() { wget -q --timeout=30 -O "$3" "$2" || { rm -f "$3"; FAILED_PACKAGES+=("$1"); }; }

wait_for_rpm_lock
if pkg_installed discord; then
    :
elif [[ -n "$(dnf5 repoquery -q discord 2>/dev/null || true)" ]]; then
    install_dnf_pkgs discord
else
    dest="$RPM_DIR/discord.rpm"
    if wget -q --timeout=30 --user-agent="Mozilla/5.0" "https://discord.com/api/download?platform=linux&format=rpm" -O "$dest"; then
        if ! grep -q "RPM" <<< "$(file "$dest" 2>/dev/null)"; then
            rm -f "$dest"
            FAILED_PACKAGES+=("discord")
        fi
    else
        rm -f "$dest"
        FAILED_PACKAGES+=("discord")
    fi
fi

OPENCODE_URL=""
if ! pkg_installed opencode-desktop; then
    OPENCODE_JSON="$(curl -sfL https://api.github.com/repos/anomalyco/opencode/releases/latest 2>/dev/null || true)"
    OPENCODE_URL="$(grep -m1 '"browser_download_url".*opencode-desktop-linux-x86_64\.rpm"' <<< "$OPENCODE_JSON" | cut -d '"' -f 4 || true)"
fi
if ! pkg_installed opencode-desktop; then
    if [[ -n "$OPENCODE_URL" ]]; then
        download_rpm "opencode-desktop" "$OPENCODE_URL" "$RPM_DIR/opencode-desktop.rpm"
    else
        FAILED_PACKAGES+=("opencode-desktop")
    fi
fi

shopt -s nullglob
RPM_FILES=("$RPM_DIR"/*.rpm)
shopt -u nullglob
if [[ ${#RPM_FILES[@]} -gt 0 ]]; then
    wait_for_rpm_lock
    for rpm_file in "${RPM_FILES[@]}"; do
        sudo dnf5 install -y --no-gpgchecks "$rpm_file" || FAILED_PACKAGES+=("$(basename "$rpm_file" .rpm)")
    done
fi
rm -rf "$RPM_DIR"

APPLICATIONS_DIR="$HOME/.local/share/applications"
for shortcut in \
    "io.github.eugeniosegala.mako.desktop" \
    "io.github.eugeniosegala.mako.uninstaller.desktop"; do
    rm -f "$APPLICATIONS_DIR/$shortcut"
done

LSFG_TMP="$(mktemp -d)"
LSFG_UA="Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0"
LSFG_BASE="https://builds.lsfg-vk.dev"
LSFG_INSTALLED=0
LSFG_URLS=()

if LSFG_HTML="$(curl -fsSL --retry 3 --retry-delay 2 -A "$LSFG_UA" -e "$LSFG_BASE/" "$LSFG_BASE/" 2>/dev/null)"; then
    mapfile -t LSFG_CANDIDATES < <(
        {
            printf '%s' "$LSFG_HTML" | grep -oiE '(href|src)=["'\''][^"'\'']*lsfg-vk-[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?\.tar\.xz["'\'']' | sed -E 's/^(href|src)=["'\'']//I; s/["'\'']$//' || true
            printf '%s' "$LSFG_HTML" | grep -oiE '(https?://[^"'\'' <>[:space:]]+/)?lsfg-vk-[0-9]+(\.[0-9]+)*(-[A-Za-z0-9._-]+)?\.tar\.xz' || true
        } | awk 'NF && !seen[$0]++' | sort -rV || true
    )
    for c in "${LSFG_CANDIDATES[@]}"; do
        [[ -z "$c" ]] && continue
        case "$c" in
            http*://*) u="$c" ;;
            //*)       u="https:$c" ;;
            /*)        u="$LSFG_BASE$c" ;;
            *)         u="$LSFG_BASE/${c#./}" ;;
        esac
        LSFG_URLS+=("$u")
    done
fi

for LSFG_URL in "${LSFG_URLS[@]}"; do
    rm -f "$LSFG_TMP/lsfg-vk.tar.xz"
    if curl -fsSL --retry 3 --retry-delay 2 -A "$LSFG_UA" -e "$LSFG_BASE/" -o "$LSFG_TMP/lsfg-vk.tar.xz" "$LSFG_URL" 2>/dev/null; then
        if LSFG_TAR_LIST="$(tar -tf "$LSFG_TMP/lsfg-vk.tar.xz" 2>/dev/null)"; then
            if grep -qE '(^|/)bin/lsfg-vk-(ui|cli)$' <<< "$LSFG_TAR_LIST"; then
                BIN_LINE="$(grep -m1 -E '(^|/)bin/lsfg-vk-(ui|cli)$' <<< "$LSFG_TAR_LIST")"
                PREFIX="${BIN_LINE%bin/lsfg-vk-*}"
                PREFIX="${PREFIX#./}"
                STRIP=0
                if [[ -n "$PREFIX" ]]; then
                    STRIP="$(awk -F'/' '{print NF-1}' <<< "$PREFIX")"
                fi
                mkdir -p "$HOME/.local"
                if tar -xf "$LSFG_TMP/lsfg-vk.tar.xz" --strip-components="$STRIP" -C "$HOME/.local" 2>/dev/null; then
                    if [[ -x "$HOME/.local/bin/lsfg-vk-ui" || -x "$HOME/.local/bin/lsfg-vk-cli" ]]; then
                        LSFG_INSTALLED=1
                        break
                    fi
                fi
            fi
        fi
    fi
done

if [[ "$LSFG_INSTALLED" -eq 0 ]]; then
    FAILED_PACKAGES+=("lsfg-vk")
else
    for LSFG_BIN in lsfg-vk-ui lsfg-vk-cli; do
        if [[ -x "$HOME/.local/bin/$LSFG_BIN" ]]; then
            sudo ln -sf "$HOME/.local/bin/$LSFG_BIN" "/usr/local/bin/$LSFG_BIN" || true
        fi
    done
    mkdir -p "$HOME/.local/share/applications"
    for LSFG_DESKTOP in "$HOME"/.local/share/applications/*lsfg*.desktop; do
        [[ -f "$LSFG_DESKTOP" ]] || continue
        sed -i -E "s|^Exec=\"?lsfg-vk-ui|Exec=$HOME/.local/bin/lsfg-vk-ui|; /^TryExec=/d" "$LSFG_DESKTOP" || true
    done
    update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
    kbuildsycoca6 2>/dev/null || true
fi
rm -rf "$LSFG_TMP"

show_progress 8 $TOTAL_STEPS "$MSG_PHASE_2"

# ==========================================================
#  ETAP 3/4: OPTYMALIZACJA
# ==========================================================
show_progress 9 $TOTAL_STEPS "$MSG_PHASE_3"

restore_packagekit

KERNEL_ARGS="mitigations=off split_lock_detect=off"
[[ $GPU_TYPE == *"nvidia"* ]] && KERNEL_ARGS="$KERNEL_ARGS nvidia_drm.modeset=1"

if [ -f /etc/default/grub ]; then
    if grep -q '^#\?GRUB_TIMEOUT=' /etc/default/grub; then
        sudo sed -i 's/^#\?GRUB_TIMEOUT=.*/GRUB_TIMEOUT=0/' /etc/default/grub || true
    else
        echo 'GRUB_TIMEOUT=0' | sudo tee -a /etc/default/grub > /dev/null || true
    fi
    GRUB_KEY="GRUB_CMDLINE_LINUX"
    grep -q '^GRUB_CMDLINE_LINUX=' /etc/default/grub || GRUB_KEY="GRUB_CMDLINE_LINUX_DEFAULT"
    GRUB_CMDLINE_CURRENT="$(awk -F= -v k="$GRUB_KEY" '$1 == k {v=substr($0, index($0,"=")+1); gsub(/^["\047]|["\047]$/, "", v); last=v} END{print last}' /etc/default/grub 2>/dev/null || true)"
    GRUB_CMDLINE_NEW="$GRUB_CMDLINE_CURRENT"
    for arg in $KERNEL_ARGS; do
        if [[ " $GRUB_CMDLINE_NEW " != *" $arg "* ]]; then
            GRUB_CMDLINE_NEW="${GRUB_CMDLINE_NEW:+$GRUB_CMDLINE_NEW }${arg}"
        fi
    done
    if grep -q "^${GRUB_KEY}=" /etc/default/grub; then
        if [[ "$GRUB_CMDLINE_NEW" != "$GRUB_CMDLINE_CURRENT" ]]; then
            sudo sed -i "s|^${GRUB_KEY}=.*|${GRUB_KEY}=\"${GRUB_CMDLINE_NEW}\"|" /etc/default/grub || true
        fi
    else
        echo "${GRUB_KEY}=\"${GRUB_CMDLINE_NEW}\"" | sudo tee -a /etc/default/grub > /dev/null || true
    fi
    sudo grub2-mkconfig -o /boot/grub2/grub.cfg 2>/dev/null || true
fi
sudo grubby --update-kernel=ALL --args="$KERNEL_ARGS" 2>/dev/null || true

show_progress 10 $TOTAL_STEPS "$MSG_PHASE_3"

DRACUT_CONF="/etc/dracut.conf.d/90-gpu.conf"
FORCE_DRIVERS=""
if [[ $GPU_TYPE == *"nvidia"* ]]; then
    FORCE_DRIVERS+=" nvidia nvidia_modeset nvidia_uvm nvidia_drm"
fi
if [[ $GPU_TYPE == *"amd"* ]]; then
    FORCE_DRIVERS+=" amdgpu"
fi
if [[ $GPU_TYPE == *"intel"* ]]; then
    FORCE_DRIVERS+=" i915"
fi

if [ -n "$FORCE_DRIVERS" ]; then
    echo "force_drivers+=\"${FORCE_DRIVERS} \"" | sudo tee "$DRACUT_CONF" > /dev/null
    sudo dracut --force || true
else
    sudo rm -f "$DRACUT_CONF"
fi

show_progress 11 $TOTAL_STEPS "$MSG_PHASE_3"

sudo systemctl enable --now fstrim.timer || true
sudo systemctl enable --now bluetooth || true
echo "options btusb enable_autosuspend=0" | sudo tee /etc/modprobe.d/btusb.conf > /dev/null

for svc in libvirtd virtqemud; do
    if grep -q "$svc" <<< "$(systemctl list-unit-files "${svc}.service" 2>/dev/null)"; then
        sudo systemctl enable --now "${svc}.service" || true
        break
    fi
done

LIBVIRT_NET="192.168.122.0/24"
if ip -4 -o addr show 2>/dev/null | awk '$2 != "virbr0" && $4 ~ /^192\.168\.122\./ {found=1} END {exit !found}'; then
    LIBVIRT_NET="192.168.150.0/24"
fi

if ! sudo virsh net-info default &>/dev/null; then
    sudo virsh net-define /usr/share/libvirt/networks/default.xml || true
fi

if [[ "$LIBVIRT_NET" == "192.168.150.0/24" ]]; then
    LIBVIRT_NET_XML="$(mktemp)"
    LIBVIRT_NET_BAK="$(mktemp)"
    if sudo virsh net-dumpxml default --inactive 2>/dev/null > "$LIBVIRT_NET_XML" && grep -q '192\.168\.122\.' "$LIBVIRT_NET_XML"; then
        cp -f "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
        sed -i 's/192\.168\.122\./192.168.150./g' "$LIBVIRT_NET_XML" || true
        LIBVIRT_NET_RESTORE=1
        sudo virsh net-destroy default 2>/dev/null || true
        sudo virsh net-undefine default 2>/dev/null || true
        if ! sudo virsh net-define "$LIBVIRT_NET_XML"; then
            sudo virsh net-define "$LIBVIRT_NET_BAK" || true
        fi
        LIBVIRT_NET_RESTORE=0
    fi
    rm -f "$LIBVIRT_NET_XML" "$LIBVIRT_NET_BAK"
fi

sudo virsh net-start default 2>/dev/null || true
sudo virsh net-autostart default 2>/dev/null || true

if command -v firewall-cmd &>/dev/null; then
    sudo systemctl enable --now firewalld || true
    sudo firewall-cmd --permanent --zone=libvirt --add-interface=virbr0 2>/dev/null || true
    sudo firewall-cmd --permanent --zone=trusted --add-source="$LIBVIRT_NET" 2>/dev/null || true
    if pkg_installed openssh-server || systemctl is-active --quiet sshd 2>/dev/null; then
        sudo firewall-cmd --permanent --add-service=ssh 2>/dev/null || true
    fi
    sudo firewall-cmd --reload 2>/dev/null || true
fi

if command -v dconf &>/dev/null; then
    dconf load /org/virt-manager/virt-manager/ <<'DCONFEOF' || true
[/]
manager-window-height=297
manager-window-width=478
xmleditor-enabled=true

[confirm]
delete-storage=false
forcepoweroff=false

[connections]
autoconnect=['qemu:///system']
uris=['qemu:///system']

[conns/qemu:system]
window-size=(800, 600)

[details]
show-toolbar=true

[new-vm]
cpu-default='host-passthrough'
firmware='uefi'
graphics-type='spice'
storage-format='raw'

[stats]
enable-disk-poll=true
enable-memory-poll=true
enable-net-poll=true

[vmlist-fields]
disk-usage=false
network-traffic=false
DCONFEOF
fi

sudo mkdir -p /etc/systemd/system.conf.d
printf '[Manager]\nDefaultTimeoutStopSec=3s\n' | sudo tee /etc/systemd/system.conf.d/10-timeouts.conf >/dev/null
sudo systemctl disable NetworkManager-wait-online.service 2>/dev/null || true
sudo journalctl --vacuum-time=2d || true

for grp in libvirt kvm; do
    getent group "$grp" &>/dev/null && sudo usermod -aG "$grp" "$CURRENT_USER" || true
done

if command -v zsh &>/dev/null; then
    sudo chsh -s "$(command -v zsh)" "$CURRENT_USER" || true

    if [[ ! -d "$HOME/.oh-my-zsh" ]]; then
        sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended || true
        [[ -d "$HOME/.oh-my-zsh" ]] || FAILED_PACKAGES+=("oh-my-zsh")
    fi

    P10K_DIR="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}/themes/powerlevel10k"
    if [[ ! -d "$P10K_DIR" ]]; then
        git clone --depth=1 https://github.com/romkatv/powerlevel10k.git "$P10K_DIR" || FAILED_PACKAGES+=("powerlevel10k")
    fi

    if [[ -f ~/.zshrc ]]; then
        sed -i 's|^ZSH_THEME=.*|ZSH_THEME="powerlevel10k/powerlevel10k"|' ~/.zshrc || true
        sed -i 's/^plugins=(.*/plugins=(git sudo systemd fedora dnf)/' ~/.zshrc || true

        SHELL_LOCALE="${LC_ALL:-${LC_MESSAGES:-${LANG:-en_US.UTF-8}}}"
        if command -v locale &>/dev/null; then
            AVAILABLE_LOCALES="$(locale -a 2>/dev/null || true)"
            if ! grep -qiF "$SHELL_LOCALE" <<< "$AVAILABLE_LOCALES" && ! grep -qiF "${SHELL_LOCALE//UTF-8/utf8}" <<< "$AVAILABLE_LOCALES"; then
                SHELL_LOCALE="en_US.UTF-8"
            fi
        fi
        if ! grep -q "^export LC_ALL=" ~/.zshrc; then
            {
                echo ""
                echo "export LC_ALL=${SHELL_LOCALE}"
                echo "export LC_MESSAGES=${SHELL_LOCALE}"
            } >> ~/.zshrc
        fi

        if ! grep -q "zsh-syntax-highlighting.zsh" ~/.zshrc; then
            {
                echo ""
                echo "source /usr/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"
                echo "source /usr/share/zsh-autosuggestions/zsh-autosuggestions.zsh"
            } >> ~/.zshrc
        fi
    fi
fi


# =============================================================
#  ETAP 4/4: CZYSZCZENIE
# =============================================================
show_progress 12 $TOTAL_STEPS "$MSG_PHASE_4"
printf '\n\n' >&3 2>/dev/null || true

if [ "${#FAILED_PACKAGES[@]}" -gt 0 ]; then
    log_warn "Nie udało się zainstalować: ${FAILED_PACKAGES[*]}" "Failed to install: ${FAILED_PACKAGES[*]}"
fi

if [[ "$SCRIPT_LANG" == "pl" ]]; then
    echo -e "${SUCCESS}[OK] KONFIGURACJA ZAKOŃCZONA SUKCESEM!${NC}" >&3 2>/dev/null || true
else
    echo -e "${SUCCESS}[OK] CONFIGURATION COMPLETED SUCCESSFULLY!${NC}" >&3 2>/dev/null || true
fi

# ==========================================================
#  RESTART SYSTEMU
# ==========================================================
if [[ "$SCRIPT_LANG" == "pl" ]]; then
    RESTART_PROMPT="Czy chcesz teraz zrestartować system? [T/N]: "
else
    RESTART_PROMPT="Do you want to restart the system now? [Y/N]: "
fi
echo -en "${INFO}==> ${RESTART_PROMPT}${NC}" >&3 2>/dev/null || true
RESTART_CHOICE=""
read -r RESTART_CHOICE < /dev/tty || RESTART_CHOICE=""
case "$RESTART_CHOICE" in
    [YyTt]*)
        DO_REBOOT=1
        ;;
esac
exit 0
