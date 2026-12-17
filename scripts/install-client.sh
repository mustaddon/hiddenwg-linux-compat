#!/bin/bash

set -Eeuo pipefail

RED='\033[0;31m'
ORANGE='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m'

usage() {
    cat <<'EOF'
Usage:
  sudo bash install-client.sh [OPTIONS] <config-file | interface-name | - | config-text>

Options:
  -n, --name <iface>      Interface name (1-15 chars: a-z, A-Z, 0-9, _, -)
  -a, --autostart <y|n>   Enable or disable automatic startup without prompt
  -f, --force             Replace existing config without prompt
  -h, --help              Show this help message

Examples:
  sudo bash install-client.sh /path/to/client.conf
  sudo bash install-client.sh wg0
  sudo bash install-client.sh - < /path/to/client.conf
  curl -fsSL <URL> | sudo bash -s -- /path/to/client.conf
  sudo bash install-client.sh -n wg-home -a y -f /path/to/client.conf
EOF
}

OPT_NAME=""
OPT_AUTOSTART=""
OPT_FORCE=false
POSITIONAL_ARGS=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -n|--name)
            if [ "$#" -lt 2 ]; then
                echo -e "${RED}Option $1 requires an argument.${NC}" >&2
                exit 1
            fi
            OPT_NAME="$2"
            shift 2
            ;;
        --name=*)
            OPT_NAME="${1#*=}"
            shift
            ;;
        -a|--autostart)
            if [ "$#" -lt 2 ]; then
                echo -e "${RED}Option $1 requires an argument.${NC}" >&2
                exit 1
            fi
            OPT_AUTOSTART="$2"
            shift 2
            ;;
        --autostart=*)
            OPT_AUTOSTART="${1#*=}"
            shift
            ;;
        -f|--force)
            OPT_FORCE=true
            shift
            ;;
        --)
            shift
            while [ "$#" -gt 0 ]; do
                POSITIONAL_ARGS+=("$1")
                shift
            done
            ;;
        -*)
            if [ "$1" = "-" ]; then
                POSITIONAL_ARGS+=("$1")
                shift
            else
                echo -e "${RED}Unknown option: $1${NC}" >&2
                usage >&2
                exit 1
            fi
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            shift
            ;;
    esac
done

set -- "${POSITIONAL_ARGS[@]}"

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

if [ -n "$OPT_NAME" ]; then
    OPT_NAME="${OPT_NAME%.conf}"
    if [[ ! "$OPT_NAME" =~ ^[a-zA-Z0-9_-]+$ || ${#OPT_NAME} -gt 15 ]]; then
        echo -e "${RED}Invalid --name: use 1–15 letters, digits, underscores or dashes.${NC}" >&2
        exit 1
    fi
fi

if [ -n "$OPT_AUTOSTART" ]; then
    OPT_AUTOSTART="$(printf '%s' "$OPT_AUTOSTART" | tr '[:upper:]' '[:lower:]')"
    if [[ "$OPT_AUTOSTART" != "y" && "$OPT_AUTOSTART" != "yes" && "$OPT_AUTOSTART" != "n" && "$OPT_AUTOSTART" != "no" ]]; then
        echo -e "${RED}Invalid --autostart value: use y or n.${NC}" >&2
        exit 1
    fi
fi

OS="unknown"
KERNEL_NAME="$(uname -s 2>/dev/null || echo unknown)"

if [ -r /etc/os-release ]; then
    . /etc/os-release
    OS="${ID:-unknown}"
elif [ "$KERNEL_NAME" = "Darwin" ]; then
    OS="macos"
elif [ "$KERNEL_NAME" = "FreeBSD" ]; then
    OS="freebsd"
fi

prompt_read() {
    local __var_name="$1"
    shift
    local __val=""

    if [ ! -t 0 ]; then
        if [ -r /dev/tty ]; then
            read "$@" __val < /dev/tty || return 1
        else
            echo -e "${RED}Interactive input required, but no TTY is available. Use --name, --autostart, and --force.${NC}" >&2
            return 1
        fi
    else
        read "$@" __val || return 1
    fi

    printf -v "$__var_name" '%s' "$__val"
}

configure_apparmor_wg_quick() {
    if [ "$KERNEL_NAME" != "Linux" ]; then
        return 0
    fi

    if [ -f /etc/apparmor.d/wg-quick ]; then
        mkdir -p /etc/apparmor.d/force-complain
        ln -sf /etc/apparmor.d/wg-quick /etc/apparmor.d/force-complain/wg-quick
        if command -v apparmor_parser >/dev/null 2>&1; then
            apparmor_parser -r -C /etc/apparmor.d/wg-quick 2>/dev/null || true
        fi
    fi
}

cleanup_apparmor_wg_quick() {
    if [ "$KERNEL_NAME" != "Linux" ]; then
        return 0
    fi

    if [ -L /etc/apparmor.d/force-complain/wg-quick ]; then
        shopt -s nullglob
        local remaining_confs=("$CONFIG_DIR"/*.conf)
        shopt -u nullglob
        if [ "${#remaining_confs[@]}" -eq 0 ]; then
            rm -f -- /etc/apparmor.d/force-complain/wg-quick
            if command -v apparmor_parser >/dev/null 2>&1 && [ -f /etc/apparmor.d/wg-quick ]; then
                apparmor_parser -r /etc/apparmor.d/wg-quick 2>/dev/null || true
            fi
        fi
    fi
}

install_wg_tools() {
    if command -v wg-quick >/dev/null 2>&1 && command -v wg >/dev/null 2>&1; then
        return 0
    fi

    case "$OS" in
        ubuntu|debian|raspbian|linuxmint|pop)
            apt-get update
            apt-get install -y wireguard-tools iptables
            if ! command -v resolvectl >/dev/null 2>&1; then
                apt-get install -y --no-install-recommends openresolv
            fi
            ;;
        fedora)
            dnf install -y wireguard-tools
            if ! command -v resolvectl >/dev/null 2>&1 && ! command -v resolvconf >/dev/null 2>&1; then
                dnf install -y openresolv || true
            fi
            ;;
        centos|rhel|rocky|almalinux)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y wireguard-tools iptables
            else
                yum install -y wireguard-tools iptables
            fi
            ;;
        arch|manjaro|endeavouros)
            pacman -S --needed --noconfirm wireguard-tools
            if ! command -v resolvectl >/dev/null 2>&1 && ! command -v resolvconf >/dev/null 2>&1; then
                pacman -S --needed --noconfirm openresolv || true
            fi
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
    elif [ "$OS" = "macos" ] && command -v launchctl >/dev/null 2>&1; then
        launchctl bootout "system/com.wireguard.$interface" >/dev/null 2>&1 || true
        launchctl disable "system/com.wireguard.$interface" >/dev/null 2>&1 || true
        rm -f -- "/Library/LaunchDaemons/com.wireguard.$interface.plist" 2>/dev/null || true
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
    elif [ "$OS" = "macos" ]; then
        local wg_quick_bin
        local plist_path="/Library/LaunchDaemons/com.wireguard.$interface.plist"
        wg_quick_bin="$(command -v wg-quick)"
        cat > "$plist_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.wireguard.$interface</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key>
        <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    </dict>
    <key>ProgramArguments</key>
    <array>
        <string>$wg_quick_bin</string>
        <string>up</string>
        <string>$interface</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
</dict>
</plist>
EOF
        chmod 644 "$plist_path"
        chown root:wheel "$plist_path" 2>/dev/null || true
        if command -v launchctl >/dev/null 2>&1; then
            launchctl enable "system/com.wireguard.$interface" >/dev/null 2>&1 || true
            launchctl bootout "system/com.wireguard.$interface" >/dev/null 2>&1 || true
            launchctl bootstrap system "$plist_path" >/dev/null 2>&1 || true
        fi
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
    elif [ "$OS" = "macos" ]; then
        [ -f "/Library/LaunchDaemons/com.wireguard.$interface.plist" ]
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

    disable_interface_autostart "$interface"
    rm -f -- "$target"
    cleanup_apparmor_wg_quick

    echo -e "${GREEN}Interface '$interface' removed.${NC}"
}

lowercase() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

LAST_START_ERROR=""

start_interface() {
    local interface="$1"
    local target="$CONFIG_DIR/$interface.conf"
    LAST_START_ERROR=""

    if command -v systemctl >/dev/null 2>&1; then
        if ! LAST_START_ERROR=$(systemctl start "wg-quick@$interface" 2>&1); then
            local journal_err
            journal_err=$(journalctl -u "wg-quick@$interface" -n 10 --no-pager -o cat 2>/dev/null || true)
            [ -n "$journal_err" ] && LAST_START_ERROR="$journal_err"
            return 1
        fi
    elif command -v rc-service >/dev/null 2>&1 && [ -f "/etc/init.d/wg-quick.$interface" ]; then
        LAST_START_ERROR=$(rc-service "wg-quick.$interface" start 2>&1) || return 1
    else
        LAST_START_ERROR=$(wg-quick up "$target" 2>&1) || return 1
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

if [ "$#" -eq 1 ] && [ "$1" != "-" ] && [[ "$1" != *'[Interface]'* ]] && [ ! -e "$1" ] && [[ "${1%.conf}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    INTERFACE_NAME="${1%.conf}"
    if [[ ${#INTERFACE_NAME} -gt 15 ]]; then
        echo -e "${RED}Interface name is too long (maximum 15 characters).${NC}" >&2
        exit 1
    fi

    TARGET="$CONFIG_DIR/$INTERFACE_NAME.conf"
    if [ ! -f "$TARGET" ]; then
        echo -e "${RED}Interface config was not found: $TARGET${NC}" >&2
        exit 1
    fi

    echo -e "${ORANGE}Interface '$INTERFACE_NAME' already exists: $TARGET${NC}"
    echo "Choose an action:"
    echo "  1) $(interface_running "$INTERFACE_NAME" && echo "Stop" || echo "Start") existing interface"
    echo "  2) Remove existing interface"
    echo "  3) $(interface_autostart_enabled "$INTERFACE_NAME" && echo "Disable" || echo "Enable") automatic startup"
    echo "  4) Cancel"

    ACTION=""
    until [[ ${ACTION} =~ ^[1-4]$ ]]; do
        prompt_read ACTION -rp "Select an action [1-4]: "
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
                configure_apparmor_wg_quick
                if start_interface "$INTERFACE_NAME"; then
                    echo -e "${GREEN}Interface '$INTERFACE_NAME' is running.${NC}"
                else
                    echo -e "${RED}Could not start interface '$INTERFACE_NAME'.${NC}" >&2
                    [ -n "$LAST_START_ERROR" ] && echo -e "${ORANGE}Details:${NC}\n$LAST_START_ERROR" >&2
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

if [[ "$CONFIG_TEXT" != *$'\n'* ]]; then
    CONFIG_TEXT="${CONFIG_TEXT//\\n/$'\n'}"
fi

if ! grep -Eq '^[[:space:]]*\[Interface\][[:space:]]*$' <<<"$CONFIG_TEXT"; then
    echo -e "${RED}Invalid config: it must contain an [Interface] section.${NC}" >&2
    exit 1
fi
if ! grep -Eq '^[[:space:]]*PrivateKey[[:space:]]*=' <<<"$CONFIG_TEXT"; then
    echo -e "${RED}Invalid config: PrivateKey is missing.${NC}" >&2
    exit 1
fi
if ! grep -Eq '^[[:space:]]*Address[[:space:]]*=' <<<"$CONFIG_TEXT"; then
    echo -e "${ORANGE}Warning: Address is missing from [Interface] (tunnel may lack an IP address).${NC}" >&2
fi
if ! grep -Eq '^[[:space:]]*\[Peer\][[:space:]]*$' <<<"$CONFIG_TEXT"; then
    echo -e "${ORANGE}Warning: [Peer] section is missing.${NC}" >&2
fi

DEFAULT_NAME="wg0"
if [ "$#" -eq 1 ] && [ -f "$1" ]; then
    DEFAULT_NAME="$(basename -- "$1")"
    DEFAULT_NAME="${DEFAULT_NAME%.conf}"
fi
DEFAULT_NAME="${DEFAULT_NAME:0:15}"
[[ "$DEFAULT_NAME" =~ ^[a-zA-Z0-9_-]+$ ]] || DEFAULT_NAME="wg0"

INTERFACE=""
if [ -n "$OPT_NAME" ]; then
    INTERFACE="$OPT_NAME"
else
    until [[ ${INTERFACE} =~ ^[a-zA-Z0-9_-]+$ && ${#INTERFACE} -le 15 ]]; do
        if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
            prompt_read INTERFACE -e -i "$DEFAULT_NAME" -rp "Interface name: "
        else
            prompt_read INTERFACE -rp "Interface name [$DEFAULT_NAME]: "
        fi
        INTERFACE="${INTERFACE:-$DEFAULT_NAME}"
        if [[ ! ${INTERFACE} =~ ^[a-zA-Z0-9_-]+$ || ${#INTERFACE} -gt 15 ]]; then
            echo -e "${ORANGE}Use 1–15 letters, digits, underscores or dashes.${NC}"
        fi
    done
fi

TARGET="$CONFIG_DIR/$INTERFACE.conf"
BACKUP=""

if [ -e "$TARGET" ]; then
    if [ "$OPT_FORCE" = true ]; then
        echo -e "${ORANGE}Replacing existing config: $TARGET${NC}"
    else
        echo -e "${ORANGE}Interface '$INTERFACE' already exists: $TARGET${NC}"
        echo "Choose an action:"
        echo "  1) Replace existing config"
        echo "  2) Remove existing interface"
        echo "  3) $(interface_autostart_enabled "$INTERFACE" && echo "Disable" || echo "Enable") automatic startup"
        echo "  4) Cancel"

        ACTION=""
        until [[ ${ACTION} =~ ^[1-4]$ ]]; do
            prompt_read ACTION -rp "Select an action [1-4]: "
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
    fi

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

configure_apparmor_wg_quick

if [ -n "$OPT_AUTOSTART" ]; then
    AUTOSTART="$OPT_AUTOSTART"
else
    prompt_read AUTOSTART -rp "Enable automatic startup for this interface? [Y/n]: "
    AUTOSTART="${AUTOSTART:-y}"
fi

STARTED=false
AUTOSTART_CONFIGURED=false

if [[ "$(lowercase "${AUTOSTART:-y}")" == "y" || "$(lowercase "${AUTOSTART:-y}")" == "yes" ]]; then
    if enable_interface_autostart "$INTERFACE"; then
        AUTOSTART_CONFIGURED=true
        echo -e "${GREEN}Automatic startup enabled for '$INTERFACE'.${NC}"
    else
        echo -e "${ORANGE}Could not enable automatic startup for '$INTERFACE' (unsupported init system).${NC}" >&2
    fi
    if start_interface "$INTERFACE"; then
        STARTED=true
    fi
else
    if LAST_START_ERROR=$(wg-quick up "$TARGET" 2>&1); then
        STARTED=true
    fi
fi

if [ "$STARTED" = true ]; then
    echo -e "${GREEN}Interface '$INTERFACE' is running.${NC}"
else
    wg-quick down "$TARGET" >/dev/null 2>&1 || true
    if [ "$AUTOSTART_CONFIGURED" = true ]; then
        disable_interface_autostart "$INTERFACE"
    fi
    if [ -n "$BACKUP" ] && [ -f "$BACKUP" ]; then
        cp -p -- "$BACKUP" "$TARGET" || true
        echo -e "${ORANGE}Restored the previous config at $TARGET.${NC}" >&2
    else
        rm -f -- "$TARGET"
    fi
    cleanup_apparmor_wg_quick
    echo -e "${RED}Could not start '$INTERFACE'.${NC}" >&2
    if [ -n "$LAST_START_ERROR" ]; then
        echo -e "${ORANGE}Error details:${NC}\n$LAST_START_ERROR" >&2
    fi
    exit 1
fi

if [ -n "$BACKUP" ]; then
    echo -e "${GREEN}Previous config backed up to: $BACKUP${NC}"
fi
echo -e "${GREEN}Installed: $TARGET${NC}"