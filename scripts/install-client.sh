#!/bin/bash

set -Eeuo pipefail

RED='\033[0;31m'
ORANGE='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m'

usage() {
    cat <<'EOF'
Usage:
  sudo bash install-client.sh /path/to/client.conf
  sudo bash install-client.sh wg0
  sudo bash install-client.sh '[Interface]
PrivateKey = ...
Address = ...

[Peer]
...'
EOF
}

if [ "${EUID}" -ne 0 ]; then
    echo -e "${RED}Run this script as root or with sudo.${NC}" >&2
    usage >&2
    exit 1
fi

if [ "$#" -lt 1 ]; then
    echo -e "${RED}A config file or config text is required.${NC}" >&2
    usage >&2
    exit 1
fi

OS="unknown"

if [ -r /etc/os-release ]; then
    . /etc/os-release
    OS="${ID:-unknown}"
elif [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
    OS="macos"
elif [ "$(uname -s 2>/dev/null)" = "FreeBSD" ]; then
    OS="freebsd"
fi

install_wg_tools() {
    if command -v wg-quick >/dev/null 2>&1 && command -v wg >/dev/null 2>&1; then
        return 0
    fi

    case "$OS" in
        ubuntu|debian|raspbian)
            apt-get update
            apt-get install -y wireguard-tools iptables
            if ! command -v resolvectl >/dev/null 2>&1; then
                apt-get install -y --no-install-recommends openresolv
            fi
            ;;
        fedora)
            dnf install -y wireguard-tools
            ;;
        centos|rhel|rocky|almalinux)
            if command -v dnf >/dev/null 2>&1; then dnf install -y wireguard-tools iptables
            else yum install -y wireguard-tools iptables
            fi
            ;;
        arch|manjaro|endeavouros)
            pacman -S --needed --noconfirm wireguard-tools
            ;;
        alpine)
            apk add wireguard-tools wireguard-tools-openrc
            ;;
        freebsd)
            pkg install -y wireguard-tools
            ;;
        macos)
            if command -v brew >/dev/null 2>&1; then
                if [ "${EUID}" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && command -v sudo >/dev/null 2>&1; then
                    sudo -u "$SUDO_USER" brew install wireguard-tools
                else
                    brew install wireguard-tools
                fi
            else
                echo -e "${RED}Install WireGuard Tools with Homebrew: brew install wireguard-tools${NC}" >&2
                return 1
            fi
            ;;
        *)
            echo -e "${RED}Unsupported system or missing wg-quick/wg tools.${NC}" >&2
            echo "Install WireGuard Tools for your operating system, then rerun this script." >&2
            return 1
            ;;
    esac

    command -v wg-quick >/dev/null 2>&1 && command -v wg >/dev/null 2>&1
}

if ! install_wg_tools; then
    exit 1
fi

CONFIG_DIR="/etc/wireguard"
case "$OS" in
    macos)
        if [ -d /opt/homebrew/etc/wireguard ]; then
            CONFIG_DIR="/opt/homebrew/etc/wireguard"
        elif [ -d /usr/local/etc/wireguard ]; then
            CONFIG_DIR="/usr/local/etc/wireguard"
        else
            CONFIG_DIR="/usr/local/etc/wireguard"
        fi
        ;;
    freebsd)
        CONFIG_DIR="/usr/local/etc/wireguard"
        ;;
esac

mkdir -p -- "$CONFIG_DIR"
chmod 700 -- "$CONFIG_DIR" 2>/dev/null || true

disable_interface_autostart() {
    local interface="$1"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now "wg-quick@$interface" >/dev/null 2>&1 || true
    elif command -v rc-update >/dev/null 2>&1; then
        rc-update del "wg-quick.$interface" >/dev/null 2>&1 || true
        rm -f -- "/etc/init.d/wg-quick.$interface" 2>/dev/null || true
    elif command -v freebsd-version >/dev/null 2>&1 && command -v sysrc >/dev/null 2>&1; then
        sysrc -x "wireguard_interfaces+=${interface}" >/dev/null 2>&1 || true
    elif [ "$(uname -s 2>/dev/null)" = "Darwin" ] && command -v launchctl >/dev/null 2>&1; then
        launchctl disable "system/com.hiddenwg.$interface" >/dev/null 2>&1 || true
    fi
}

enable_interface_autostart() {
    local interface="$1"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable "wg-quick@$interface" >/dev/null 2>&1
    elif command -v rc-update >/dev/null 2>&1 && [ -f /etc/init.d/wg-quick ]; then
        ln -sf /etc/init.d/wg-quick "/etc/init.d/wg-quick.$interface" 2>/dev/null || true
        rc-update add "wg-quick.$interface" >/dev/null 2>&1
    elif command -v freebsd-version >/dev/null 2>&1 && command -v sysrc >/dev/null 2>&1; then
        sysrc "wireguard_interfaces+=${interface}" >/dev/null 2>&1
    else
        return 1
    fi
}

interface_autostart_enabled() {
    local interface="$1"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-enabled --quiet "wg-quick@$interface"
    elif command -v rc-update >/dev/null 2>&1; then
        rc-update show 2>/dev/null | grep -Eq "(^|[[:space:]])wg-quick\\.$interface([[:space:]]|$)"
    elif command -v freebsd-version >/dev/null 2>&1 && command -v sysrc >/dev/null 2>&1; then
        sysrc -n wireguard_interfaces 2>/dev/null | tr ' ' '\n' | grep -Fxq "$interface"
    else
        return 1
    fi
}

remove_interface() {
    local interface="$1"
    local target="$CONFIG_DIR/$interface.conf"

    if command -v wg >/dev/null 2>&1 && wg show "$interface" >/dev/null 2>&1; then
        wg-quick down "$interface" >/dev/null 2>&1 || wg-quick down "$target" >/dev/null 2>&1 || true
    fi

    if [ -f "$target" ] && is_gateway_peer_config "$(cat -- "$target")" && [ "$(uname -s 2>/dev/null)" = "Linux" ]; then
        rm -f -- /etc/sysctl.d/99-wg-gw.conf
        if [ -L /etc/apparmor.d/force-complain/wg-quick ]; then
            rm -f -- /etc/apparmor.d/force-complain/wg-quick
            if command -v apparmor_parser >/dev/null 2>&1 && [ -f /etc/apparmor.d/wg-quick ]; then
                apparmor_parser -r /etc/apparmor.d/wg-quick 2>/dev/null || true
            fi
        fi
        if command -v sysctl >/dev/null 2>&1; then
            sysctl --system >/dev/null 2>&1 || true
        fi
    fi

    disable_interface_autostart "$interface"
    rm -f -- "$target"

    echo -e "${GREEN}Interface '$interface' removed.${NC}"
}

is_gateway_peer_config() {
    local config_text="$1"

    grep -qi 'gateway peer\|gateway-peer\|99-wg-gw.conf' <<<"$config_text"
}

configure_gateway_forwarding() {
    local ipv4_forward=""
    local ipv6_forward=""

    if [ "$(uname -s 2>/dev/null)" != "Linux" ]; then
        echo -e "${ORANGE}Gateway forwarding settings are automatic only on Linux; configure IPv4/IPv6 forwarding in the OS manually.${NC}" >&2
        return 0
    fi

    if [ -r /etc/os-release ]; then
        . /etc/os-release
        if [[ ${ID:-} == ubuntu || ${ID:-} == debian ]] && [ -f /etc/apparmor.d/wg-quick ]; then
            mkdir -p /etc/apparmor.d/force-complain
            ln -sf /etc/apparmor.d/wg-quick /etc/apparmor.d/force-complain/wg-quick
            if command -v apparmor_parser >/dev/null 2>&1; then
                apparmor_parser -r -C /etc/apparmor.d/wg-quick 2>/dev/null || true
            fi
        fi
    fi

    mkdir -p /etc/sysctl.d
    printf 'net.ipv4.ip_forward=1\nnet.ipv6.conf.all.forwarding=1\n' > /etc/sysctl.d/99-wg-gw.conf

    if command -v sysctl >/dev/null 2>&1; then
        sysctl --system >/dev/null 2>&1 || {
            sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
            sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
        }
    else
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null 2>&1 || true
    fi

    [ -r /proc/sys/net/ipv4/ip_forward ] && IFS= read -r ipv4_forward < /proc/sys/net/ipv4/ip_forward || true
    [ -r /proc/sys/net/ipv6/conf/all/forwarding ] && IFS= read -r ipv6_forward < /proc/sys/net/ipv6/conf/all/forwarding || true

    if [ "$ipv4_forward" = "1" ] && [ "$ipv6_forward" = "1" ]; then
        echo -e "${GREEN}Gateway forwarding enabled in /etc/sysctl.d/99-wg-gw.conf.${NC}"
    else
        echo -e "${ORANGE}Gateway forwarding file was created, but runtime verification did not confirm both values.${NC}" >&2
    fi
}

lowercase() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

start_interface() {
    local interface="$1"
    local target="$CONFIG_DIR/$interface.conf"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl start "wg-quick@$interface" >/dev/null 2>&1
    elif command -v rc-service >/dev/null 2>&1 && [ -f "/etc/init.d/wg-quick.$interface" ]; then
        rc-service "wg-quick.$interface" start >/dev/null 2>&1
    else
        wg-quick up "$target" >/dev/null 2>&1
    fi
}

interface_running() {
    local interface="$1"

    if command -v wg >/dev/null 2>&1 && wg show "$interface" >/dev/null 2>&1; then
        return 0
    fi

    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet "wg-quick@$interface"
    elif command -v rc-service >/dev/null 2>&1; then
        rc-service "wg-quick.$interface" status >/dev/null 2>&1
    else
        return 1
    fi
}

if [ "$#" -eq 1 ] && [[ "$1" =~ ^[a-zA-Z0-9_-]+$ ]] && [[ "$1" != *'[Interface]'* ]] && [ ! -f "$1" ] && [ ! -e "$1" ]; then
    INTERFACE_NAME="$1"
    INTERFACE_NAME="${INTERFACE_NAME%.conf}"
    if [[ ${#INTERFACE_NAME} -gt 15 ]]; then
        echo -e "${RED}Interface name is too long (maximum 15 characters).${NC}" >&2
        exit 1
    fi

    TARGET="$CONFIG_DIR/$INTERFACE_NAME.conf"
    if [ ! -f "$TARGET" ]; then
        echo -e "${RED}Interface config was not found: $TARGET${NC}" >&2
        exit 1
    fi

    if is_gateway_peer_config "$(cat -- "$TARGET")"; then
        echo -e "${ORANGE}Gateway peer configuration detected.${NC}"
    fi

    echo -e "${ORANGE}Interface '$INTERFACE_NAME' already exists: $TARGET${NC}"
    echo "Choose an action:"
    echo "  1) $(interface_running "$INTERFACE_NAME" && echo "Stop" || echo "Start") existing interface"
    echo "  2) Remove existing interface"
    echo "  3) $(interface_autostart_enabled "$INTERFACE_NAME" && echo "Disable" || echo "Enable") automatic startup"
    echo "  4) Cancel"

    ACTION=""
    until [[ ${ACTION} =~ ^[1-4]$ ]]; do
        read -rp "Select an action [1-4]: " ACTION
    done

    case "$ACTION" in
        1)
            if interface_running "$INTERFACE_NAME"; then
                if command -v systemctl >/dev/null 2>&1; then
                    systemctl stop "wg-quick@$INTERFACE_NAME" >/dev/null 2>&1
                elif command -v rc-service >/dev/null 2>&1 && [ -f "/etc/init.d/wg-quick.$INTERFACE_NAME" ]; then
                    rc-service "wg-quick.$INTERFACE_NAME" stop >/dev/null 2>&1
                else
                    wg-quick down "$TARGET" >/dev/null 2>&1
                fi

                if interface_running "$INTERFACE_NAME"; then
                    wg-quick down "$TARGET" >/dev/null 2>&1 || true
                fi

                if interface_running "$INTERFACE_NAME"; then
                    echo -e "${RED}Could not stop interface '$INTERFACE_NAME'.${NC}" >&2
                    exit 1
                fi
                echo -e "${GREEN}Interface '$INTERFACE_NAME' stopped.${NC}"
            else
                if is_gateway_peer_config "$(cat -- "$TARGET")"; then
                    configure_gateway_forwarding
                fi
                if start_interface "$INTERFACE_NAME"; then
                    echo -e "${GREEN}Interface '$INTERFACE_NAME' is running.${NC}"
                else
                    echo -e "${RED}Could not start interface '$INTERFACE_NAME'.${NC}" >&2
                    exit 1
                fi
            fi
            exit 0
            ;;
        2)
            remove_interface "$INTERFACE_NAME"
            exit 0
            ;;
        3)
            if interface_autostart_enabled "$INTERFACE_NAME"; then
                disable_interface_autostart "$INTERFACE_NAME"
                echo -e "${GREEN}Automatic startup disabled for '$INTERFACE_NAME'.${NC}"
            elif enable_interface_autostart "$INTERFACE_NAME"; then
                echo -e "${GREEN}Automatic startup enabled for '$INTERFACE_NAME'.${NC}"
            else
                echo -e "${RED}Could not configure automatic startup for '$INTERFACE_NAME'.${NC}" >&2
                exit 1
            fi
            exit 0
            ;;
        4)
            echo "Action cancelled."
            exit 0
            ;;
    esac
fi

CONFIG_TEXT=""
ARG="$*"
if [ "$#" -eq 1 ] && [ -f "$1" ]; then
    CONFIG_TEXT="$(cat -- "$1")"
elif [ "$#" -eq 1 ] && [ "$1" = "-" ]; then
    CONFIG_TEXT="$(cat)"
elif [ "$#" -eq 1 ] && [[ "$1" == *'[Interface]'* ]]; then
    CONFIG_TEXT="$1"
else
    CONFIG_TEXT="$ARG"
fi

CONFIG_TEXT="${CONFIG_TEXT//\\n/$'\n'}"

if [[ ! "$CONFIG_TEXT" =~ ^[[:space:]]*\[Interface\] ]]; then
    echo -e "${RED}Invalid config: it must contain an [Interface] section.${NC}" >&2
    exit 1
fi
if ! grep -Eq '^PrivateKey[[:space:]]*=' <<<"$CONFIG_TEXT"; then
    echo -e "${RED}Invalid config: PrivateKey is missing.${NC}" >&2
    exit 1
fi
if ! grep -Eq '^Address[[:space:]]*=' <<<"$CONFIG_TEXT"; then
    echo -e "${ORANGE}Warning: Address is missing from [Interface].${NC}" >&2
fi
if ! grep -Eq '^\[Peer\]' <<<"$CONFIG_TEXT"; then
    echo -e "${ORANGE}Warning: [Peer] section is missing.${NC}" >&2
fi

DEFAULT_NAME="wg0"
if [ "$#" -eq 1 ] && [ -f "$1" ]; then
    DEFAULT_NAME="$(basename -- "$1")"
    DEFAULT_NAME="${DEFAULT_NAME%.conf}"
fi
DEFAULT_NAME="${DEFAULT_NAME:0:15}"

INTERFACE=""
until [[ ${INTERFACE} =~ ^[a-zA-Z0-9_-]+$ && ${#INTERFACE} -le 15 ]]; do
    if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
        read -e -i "$DEFAULT_NAME" -rp "Interface name: " INTERFACE
    else
        read -rp "Interface name [$DEFAULT_NAME]: " INTERFACE
    fi
    INTERFACE="${INTERFACE:-$DEFAULT_NAME}"
    if [[ ! ${INTERFACE} =~ ^[a-zA-Z0-9_-]+$ || ${#INTERFACE} -gt 15 ]]; then
        echo -e "${ORANGE}Use 1–15 letters, digits, underscores or dashes.${NC}"
    fi
done

TARGET="$CONFIG_DIR/$INTERFACE.conf"
BACKUP=""

if [ -e "$TARGET" ]; then
    echo -e "${ORANGE}Interface '$INTERFACE' already exists: $TARGET${NC}"
    echo "Choose an action:"
    echo "  1) Replace existing config"
    echo "  2) Remove existing interface"
    echo "  3) $(interface_autostart_enabled "$INTERFACE" && echo "Disable" || echo "Enable") automatic startup"
    echo "  4) Cancel"

    ACTION=""
    until [[ ${ACTION} =~ ^[1-4]$ ]]; do
        read -rp "Select an action [1-4]: " ACTION
    done

    case "$ACTION" in
        2)
            remove_interface "$INTERFACE"
            exit 0
            ;;
        3)
            if interface_autostart_enabled "$INTERFACE"; then
                disable_interface_autostart "$INTERFACE"
                echo -e "${GREEN}Automatic startup disabled for '$INTERFACE'.${NC}"
            elif enable_interface_autostart "$INTERFACE"; then
                echo -e "${GREEN}Automatic startup enabled for '$INTERFACE'.${NC}"
            else
                echo -e "${RED}Could not configure automatic startup for '$INTERFACE'.${NC}" >&2
                exit 1
            fi
            exit 0
            ;;
        4)
            echo "Action cancelled."
            exit 0
            ;;
    esac

    BACKUP="${TARGET}.bak.$(date +%Y%m%d%H%M%S)"
    cp -p -- "$TARGET" "$BACKUP" || exit 1

    if command -v wg >/dev/null 2>&1 && wg show "$INTERFACE" >/dev/null 2>&1; then
        wg-quick down "$INTERFACE" >/dev/null 2>&1 || true
    fi
fi

TMP_CONFIG="$(mktemp "${CONFIG_DIR}/.${INTERFACE}.conf.XXXXXX")" || exit 1
printf '%s\n' "$CONFIG_TEXT" > "$TMP_CONFIG"
chmod 600 -- "$TMP_CONFIG"

if ! mv -f -- "$TMP_CONFIG" "$TARGET"; then
    rm -f -- "$TMP_CONFIG"
    if [ -n "$BACKUP" ] && [ -f "$BACKUP" ]; then
        cp -p -- "$BACKUP" "$TARGET" || true
    fi
    echo -e "${RED}Could not install $TARGET.${NC}" >&2
    exit 1
fi

if is_gateway_peer_config "$CONFIG_TEXT"; then
    echo -e "${ORANGE}Gateway peer configuration detected.${NC}"
    configure_gateway_forwarding
fi

read -rp "Enable automatic startup for this interface? [Y/n]: " AUTOSTART
AUTOSTART="${AUTOSTART:-y}"

STARTED=false
if [ "$(lowercase "${AUTOSTART:-y}")" = y ]; then
    if enable_interface_autostart "$INTERFACE"; then
        echo -e "${GREEN}Automatic startup enabled for '$INTERFACE'.${NC}"
    else
        echo -e "${ORANGE}Could not enable automatic startup for '$INTERFACE' (unsupported init system).${NC}" >&2
    fi
    if start_interface "$INTERFACE"; then
        STARTED=true
    fi
elif wg-quick up "$TARGET" >/dev/null 2>&1; then
    STARTED=true
fi

if [ "$STARTED" = true ]; then
    echo -e "${GREEN}Interface '$INTERFACE' is running.${NC}"
else
    wg-quick down "$TARGET" >/dev/null 2>&1 || true
    if [ -n "$BACKUP" ] && [ -f "$BACKUP" ]; then
        cp -p -- "$BACKUP" "$TARGET" || true
        echo -e "${ORANGE}Restored the previous config at $TARGET.${NC}" >&2
    else
        rm -f -- "$TARGET"
    fi
    echo -e "${RED}Could not start '$INTERFACE'.${NC}" >&2
    exit 1
fi

if [ -n "$BACKUP" ]; then
    echo -e "${GREEN}Previous config backed up to: $BACKUP${NC}"
fi
echo -e "${GREEN}Installed: $TARGET${NC}"
