#!/bin/bash

set -Eeuo pipefail

if [ "${EUID}" -ne 0 ]; then
    echo "You need to run this script as root" >&2
    exit 1
fi

if [ ! -r /etc/os-release ]; then
    echo "Error: Cannot identify this distribution (/etc/os-release is missing)." >&2
    exit 1
fi

. /etc/os-release

KERNEL_RELEASE="$(uname -r)"
KERNEL_BUILD_DIR="/lib/modules/$KERNEL_RELEASE/build"

install_dependencies() {
    case "$ID ${ID_LIKE:-}" in
        *debian*|*ubuntu*)
            apt-get update
            local resolver_package=""
            if ! command -v resolvectl >/dev/null 2>&1; then
                resolver_package="openresolv"
            fi
            apt-get install -y \
                build-essential "linux-headers-$KERNEL_RELEASE" libelf-dev \
                pkg-config wget git wireguard-tools mokutil openssl kmod
            if [ -n "${resolver_package}" ]; then
                apt-get install -y --no-install-recommends "${resolver_package}"
            fi
            ;;
        *fedora*)
            dnf install -y \
                gcc make "kernel-devel-$KERNEL_RELEASE" elfutils-libelf-devel \
                pkgconf-pkg-config wget git wireguard-tools mokutil openssl kmod
            ;;
        centos*|rhel*|rocky*|almalinux*|*rhel*|*centos*)
            local package_manager
            if command -v dnf >/dev/null 2>&1; then
                package_manager=dnf
            elif command -v yum >/dev/null 2>&1; then
                package_manager=yum
            else
                echo "Error: Neither dnf nor yum was found." >&2
                return 1
            fi
            "$package_manager" install -y \
                gcc make "kernel-devel-$KERNEL_RELEASE" elfutils-libelf-devel \
                pkgconfig wget git wireguard-tools mokutil openssl kmod
            ;;
        *arch*)
            local kernel_base_file="/usr/lib/modules/$KERNEL_RELEASE/pkgbase"
            local kernel_headers
            if [ -r "$kernel_base_file" ]; then
                kernel_headers="$(<"$kernel_base_file")-headers"
            else
                kernel_headers=linux-headers
                echo "Warning: Could not identify the running Arch kernel package." >&2
                echo "For a custom kernel, install its matching headers package." >&2
            fi
            pacman -S --needed --noconfirm \
                base-devel "$kernel_headers" pkgconf wget git wireguard-tools mokutil openssl kmod
            ;;
        *alpine*)
            local kernel_flavor=linux-lts-dev
            case "$KERNEL_RELEASE" in
                *-virt) kernel_flavor=linux-virt-dev ;;
                *-edge) kernel_flavor=linux-edge-dev ;;
                *-hardened) kernel_flavor=linux-hardened-dev ;;
                *-lts) kernel_flavor=linux-lts-dev ;;
                *)
                    echo "Error: Cannot determine the Alpine kernel flavor for '$KERNEL_RELEASE'." >&2
                    echo "Install the matching linux-*-dev package manually." >&2
                    return 1
                    ;;
            esac
            apk update
            apk add build-base "$kernel_flavor" elfutils-dev pkgconf wget git \
                wireguard-tools openssl kmod
            apk add mokutil 2>/dev/null || echo "Warning: mokutil is unavailable on this Alpine release; automatic MOK enrollment cannot be performed." >&2
            ;;
        *)
            echo "Error: Unsupported distribution '$ID'." >&2
            return 1
            ;;
    esac
}

install_dependencies

if [ ! -f "$KERNEL_BUILD_DIR/Makefile" ]; then
    echo "Error: Complete kernel build files for '$KERNEL_RELEASE' were not found at '$KERNEL_BUILD_DIR'." >&2
    echo "Install the matching kernel headers/devel package and reboot into that kernel." >&2
    exit 1
fi

if ! MODULE_FILE="$(modinfo -n wireguard 2>/dev/null)"; then
    echo "Error: Could not locate a loadable WireGuard module for kernel '$KERNEL_RELEASE'." >&2
    exit 1
fi
if [ -z "$MODULE_FILE" ] || [ "$MODULE_FILE" = "(builtin)" ] || [ ! -f "$MODULE_FILE" ]; then
    echo "Error: No loadable WireGuard module was found for kernel '$KERNEL_RELEASE'." >&2
    exit 1
fi
MOD_DIR="$(dirname -- "$MODULE_FILE")"
MOD_BAK="$MOD_DIR/_uninstall.hwg"
MOD_BAK_NAME="$MOD_BAK.original-name"

MOK_DIR="/var/lib/shim-signed/mok"
MOK_KEY="$MOK_DIR/MOK.priv"
MOK_DER="$MOK_DIR/MOK.der"

secure_boot_enabled() {
    if command -v mokutil >/dev/null 2>&1; then
        mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"
        return
    fi

    local secure_boot_file value
    for secure_boot_file in /sys/firmware/efi/efivars/SecureBoot-*; do
        [ -r "$secure_boot_file" ] || continue
        value="$(od -An -tu1 -j4 -N1 "$secure_boot_file" 2>/dev/null | tr -d ' ')"
        [ "$value" = "1" ] && return 0
    done
    return 1
}

report_module_load_error() {
    local output="$1"
    echo "Module loading error: $output" >&2

    if secure_boot_enabled; then
        echo "Secure Boot is enabled (UEFI). The locally built HiddenWG module must be signed with an enrolled MOK key." >&2
        echo "'Required key not available' means the kernel rejected the unsigned or mismatched module." >&2
        echo "Options: enroll a MOK key, disable Secure Boot, or use a signed module package." >&2
    elif echo "$output" | grep -qi "Required key not available\|Operation not permitted"; then
        echo "The kernel rejected module loading. Check 'mokutil --sb-state' and module-signing configuration." >&2
    fi
}



get_module_signature_hash() {
    local config_file=""
    local algorithm=""

    if [ -r "/boot/config-$KERNEL_RELEASE" ]; then
        config_file="/boot/config-$KERNEL_RELEASE"
    elif [ -r "/proc/config.gz" ] && command -v zgrep >/dev/null 2>&1; then
        algorithm="$(zgrep -E '^CONFIG_MODULE_SIG_SHA(256|384|512)=y$' /proc/config.gz 2>/dev/null | tail -n1)"
    fi

    if [ -n "$config_file" ]; then
        algorithm="$(grep -E '^CONFIG_MODULE_SIG_SHA(256|384|512)=y$' "$config_file" 2>/dev/null | tail -n1)"
    fi

    case "$algorithm" in
        *CONFIG_MODULE_SIG_SHA512=*) echo sha512 ;;
        *CONFIG_MODULE_SIG_SHA384=*) echo sha384 ;;
        *CONFIG_MODULE_SIG_SHA256=*) echo sha256 ;;
        *)
            if [ -r "$KERNEL_BUILD_DIR/.config" ]; then
                algorithm="$(grep -E '^CONFIG_MODULE_SIG_SHA(256|384|512)=y$' "$KERNEL_BUILD_DIR/.config" 2>/dev/null | tail -n1)"
                case "$algorithm" in
                    *CONFIG_MODULE_SIG_SHA512=*) echo sha512 ;;
                    *CONFIG_MODULE_SIG_SHA384=*) echo sha384 ;;
                    *CONFIG_MODULE_SIG_SHA256=*) echo sha256 ;;
                    *) echo sha512 ;;
                esac
            else
                echo sha512
            fi
            ;;
    esac
}

ensure_mok_key() {
    mkdir -p -- "$MOK_DIR"

    if [ -s "$MOK_KEY" ] && [ -s "$MOK_DER" ]; then
        return 0
    fi

    if [ -e "$MOK_DER" ] && [ ! -e "$MOK_KEY" ]; then
        echo "Error: MOK certificate '$MOK_DER' exists, but its private key '$MOK_KEY' is missing." >&2
        echo "Restore the matching private key or remove both MOK files and create a new pair." >&2
        return 1
    fi

    local temp_key temp_der
    temp_key="$(mktemp "$MOK_DIR/.MOK.priv.XXXXXX")" || return 1
    temp_der="$(mktemp "$MOK_DIR/.MOK.der.XXXXXX")" || {
        rm -f -- "$temp_key"
        return 1
    }

    if [ -s "$MOK_KEY" ] && { [ ! -e "$MOK_DER" ] || [ ! -s "$MOK_DER" ]; }; then
        echo "A private MOK key exists; recreating only its DER certificate."
        if ! openssl req -new -x509 -key "$MOK_KEY" \
            -out "$temp_der" -outform DER -sha256 -days 36500 \
            -subj "/CN=HiddenWG Module Signing Key/" >/dev/null 2>&1; then
            rm -f -- "$temp_key" "$temp_der"
            return 1
        fi
        chmod 0644 "$temp_der"
        mv -f -- "$temp_der" "$MOK_DER" || {
            rm -f -- "$temp_key"
            return 1
        }
        rm -f -- "$temp_key"
        return 0
    fi

    echo "Generating a local MOK module-signing key pair..."
    if ! openssl req -new -x509 -newkey rsa:2048 -nodes \
        -keyout "$temp_key" -out "$temp_der" -outform DER \
        -sha256 -days 36500 \
        -subj "/CN=HiddenWG Module Signing Key/" >/dev/null 2>&1; then
        rm -f -- "$temp_key" "$temp_der"
        return 1
    fi

    chmod 0600 "$temp_key"
    chmod 0644 "$temp_der"
    mv -f -- "$temp_key" "$MOK_KEY" || {
        rm -f -- "$temp_key" "$temp_der"
        return 1
    }
    mv -f -- "$temp_der" "$MOK_DER" || {
        rm -f -- "$temp_der"
        return 1
    }
}

prepare_mok_signing() {
    secure_boot_enabled || return 0

    ensure_mok_key || {
        echo "Error: Could not create or validate the MOK module-signing key." >&2
        return 1
    }

    if ! command -v mokutil >/dev/null 2>&1; then
        echo "Error: Secure Boot is enabled, but mokutil is not installed." >&2
        echo "Install mokutil and run this script again." >&2
        return 1
    fi

    if mokutil --test-key "$MOK_DER" >/dev/null 2>&1; then
        echo "The HiddenWG MOK key is already enrolled."
        return 0
    fi

    if [ ! -t 0 ]; then
        echo "Error: Secure Boot is enabled and the MOK key is not enrolled." >&2
        echo "Run this script in an interactive terminal to import '$MOK_DER', then reboot." >&2
        return 1
    fi

    echo "The MOK key is not enrolled. MOK Manager will require confirmation after reboot."
    if ! mokutil --import "$MOK_DER"; then
        echo "Error: Could not schedule MOK key enrollment." >&2
        return 1
    fi

    echo "MOK key import scheduled. Reboot now, select 'Enroll MOK' in MOK Manager, and confirm enrollment."
    echo "After reboot, run this script again."
    exit 0
}

prepare_mok_signing || exit 1

STOPPED_SYSTEMD_UNITS=()
STOPPED_RC_SERVICES=()
STOPPED_WG_INTERFACES=()

stop_wg() {
    local unit service iface
    local stopped_any=false

    if command -v systemctl >/dev/null 2>&1; then
        local -a active_units
        mapfile -t active_units < <(
            systemctl list-units --type=service --state=active --no-legend 'wg-quick@*.service' 2>/dev/null |
                awk '{print $1}'
        )
        for unit in "${active_units[@]}"; do
            [ -n "$unit" ] || continue
            if systemctl stop "$unit"; then
                STOPPED_SYSTEMD_UNITS+=("$unit")
                stopped_any=true
            else
                echo "Error: Could not stop '$unit'." >&2
                return 1
            fi
        done
    elif command -v rc-service >/dev/null 2>&1; then
        for service in /etc/init.d/wg-quick*; do
            [ -x "$service" ] || continue
            service="$(basename -- "$service")"
            if rc-service --quiet "$service" status >/dev/null 2>&1; then
                if rc-service "$service" stop; then
                    STOPPED_RC_SERVICES+=("$service")
                    stopped_any=true
                else
                    echo "Error: Could not stop '$service'." >&2
                    return 1
                fi
            fi
        done
    fi

    local wg_interfaces
    if WG_INTERFACES="$(wg show interfaces 2>/dev/null)"; then
        for iface in $WG_INTERFACES; do
            if wg-quick down "$iface"; then
                STOPPED_WG_INTERFACES+=("$iface")
                stopped_any=true
            else
                echo "Error: Could not stop WireGuard interface '$iface'." >&2
                return 1
            fi
        done
    fi

    if [ "$stopped_any" = true ]; then
        echo "WireGuard interfaces and services stopped before module replacement."
    fi
}

restart_wg() {
    local unit service iface

    for unit in "${STOPPED_SYSTEMD_UNITS[@]}"; do
        systemctl start "$unit" || echo "Error: Could not restart '$unit'." >&2
    done

    for service in "${STOPPED_RC_SERVICES[@]}"; do
        rc-service "$service" start || echo "Error: Could not restart '$service'." >&2
    done

    for iface in "${STOPPED_WG_INTERFACES[@]}"; do
        if [ -r "/etc/wireguard/$iface.conf" ] && command -v wg-quick >/dev/null 2>&1; then
            wg-quick up "$iface" || echo "Error: Could not restart WireGuard interface '$iface'." >&2
        else
            echo "Warning: Cannot restart interface '$iface' without '/etc/wireguard/$iface.conf'." >&2
        fi
    done
}

remove_installed_module_files() {
    rm -f -- \
        "$MOD_DIR/wireguard.ko" \
        "$MOD_DIR/wireguard.ko.xz" \
        "$MOD_DIR/wireguard.ko.gz" \
        "$MOD_DIR/wireguard.ko.zst"
}

restore_original_module() {
    local original_name=wireguard.ko
    local restore_tmp

    if [ -r "$MOD_BAK_NAME" ]; then
        IFS= read -r original_name < "$MOD_BAK_NAME" || {
            echo "Error: Could not read original module filename from '$MOD_BAK_NAME'." >&2
            return 1
        }
    fi
    case "$original_name" in
        wireguard.ko|wireguard.ko.xz|wireguard.ko.gz|wireguard.ko.zst) ;;
        *)
            echo "Error: Invalid original module filename in '$MOD_BAK_NAME'." >&2
            return 1
            ;;
    esac

    restore_tmp="$(mktemp "$MOD_DIR/.wireguard-restore.XXXXXX")" || return 1
    if ! cp -- "$MOD_BAK" "$restore_tmp" || ! chmod 0644 "$restore_tmp"; then
        rm -f -- "$restore_tmp"
        return 1
    fi
    if ! remove_installed_module_files || ! mv -f -- "$restore_tmp" "$MOD_DIR/$original_name"; then
        rm -f -- "$restore_tmp"
        return 1
    fi
    depmod -a "$KERNEL_RELEASE" || return 1

    local load_output
    if ! load_output="$(modprobe wireguard 2>&1)"; then
        report_module_load_error "$load_output"
        return 1
    fi
}

get_wireguard_modname() {
    local modver
    modver="$(modinfo -F version wireguard 2>/dev/null)"

    if [[ -z "$modver" ]]; then
        echo "WireGuard (unknown)"
    elif [[ "$modver" == "101."* ]]; then
        echo "HiddenWG $modver"
    else
        echo "WireGuard $modver"
    fi
}

uninstall_module() {
    if [ ! -f "$MOD_BAK" ]; then
        echo "Error: Backup '$MOD_BAK' was not found." >&2
        return 1
    fi

    if ! stop_wg; then
        echo "Error: Could not stop running WireGuard interfaces." >&2
        return 1
    fi
    if [ -d /sys/module/wireguard ]; then
        if ! modprobe -r wireguard; then
            echo "Error: Could not unload the WireGuard module. The original module was not removed." >&2
            restart_wg
            return 1
        fi
    fi
    if ! restore_original_module; then
        echo "Error: Could not restore the original WireGuard module." >&2
        restart_wg
        return 1
    fi
    rm -f -- "$MOD_BAK" "$MOD_BAK_NAME"
    restart_wg
    echo "Original module restored: $(get_wireguard_modname)"
}

if [ -f "$MOD_BAK" ]; then
    echo "The patch is already installed. What do you want to do?"
    echo "   1) Reinstall"
    echo "   2) Uninstall"
    echo "   3) Exit"
    until [[ "${MENU_OPTION:-}" =~ ^[1-3]$ ]]; do
        if ! read -r -p "Select an option [1-3]: " MENU_OPTION; then
            echo "Error: No menu selection was provided." >&2
            exit 1
        fi
    done
    case "$MENU_OPTION" in
        2)
            uninstall_module
            exit 0
            ;;
        3)
            exit 0
            ;;
    esac
fi

BRANCH="${1:-master}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

if [ -f "$REPO_DIR/src/Makefile" ] && [ -f "$REPO_DIR/src/Kbuild" ]; then
    echo "Using local source tree at '$REPO_DIR'."
else
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/hiddenwg-install.XXXXXX")"
    trap 'rm -rf -- "$TMP_DIR"' EXIT

    git clone --branch "$BRANCH" --single-branch --depth 1 https://github.com/mustaddon/hiddenwg-linux-compat "$TMP_DIR"
    REPO_DIR="$TMP_DIR"
fi

CODE_DIR="$REPO_DIR/src"

if [ ! -d "$CODE_DIR" ]; then
    echo "Error: Directory '$CODE_DIR' does not exist." >&2
    exit 1
fi

make -C "$CODE_DIR" KERNELDIR="$KERNEL_BUILD_DIR" -j"$(nproc)"

NEW_MODULE="$CODE_DIR/wireguard.ko"
if [ ! -s "$NEW_MODULE" ]; then
    echo "Error: A non-empty 'wireguard.ko' was not built." >&2
    exit 1
fi

if secure_boot_enabled; then
    SIGN_FILE="$(command -v sign-file 2>/dev/null || true)"
    if [ -z "$SIGN_FILE" ] && [ -x "$KERNEL_BUILD_DIR/scripts/sign-file" ]; then
        SIGN_FILE="$KERNEL_BUILD_DIR/scripts/sign-file"
    fi
    if [ -z "$SIGN_FILE" ] || [ ! -x "$SIGN_FILE" ]; then
        echo "Error: The kernel sign-file utility was not found." >&2
        exit 1
    fi
    ensure_mok_key || {
        echo "Error: Could not prepare the MOK signing key." >&2
        exit 1
    }
    SIGN_HASH="$(get_module_signature_hash)"
    echo "Using $SIGN_HASH for module signature."
    if ! "$SIGN_FILE" "$SIGN_HASH" "$MOK_KEY" "$MOK_DER" "$NEW_MODULE"; then
        echo "Error: Could not sign '$NEW_MODULE' with the enrolled MOK key." >&2
        exit 1
    fi
    echo "Signed wireguard.ko with the enrolled HiddenWG MOK key."
fi

MODULE_VERMAGIC="$(modinfo -F vermagic "$NEW_MODULE")"
if [ "${MODULE_VERMAGIC%% *}" != "$KERNEL_RELEASE" ]; then
    echo "Error: Built module vermagic does not match '$KERNEL_RELEASE': $MODULE_VERMAGIC" >&2
    exit 1
fi

old_name="$(get_wireguard_modname)"
new_module_tmp=""
backup_tmp=""
backup_name_tmp=""
backup_created=false
module_unloaded=false
module_files_changed=false

cleanup_module_temps() {
    [ -z "$new_module_tmp" ] || rm -f -- "$new_module_tmp"
    [ -z "$backup_tmp" ] || rm -f -- "$backup_tmp"
    [ -z "$backup_name_tmp" ] || rm -f -- "$backup_name_tmp"
}

install_module() {
    if ! stop_wg; then
        echo "Error: Could not stop running WireGuard interfaces." >&2
        return 1
    fi

    if [ ! -f "$MOD_BAK" ]; then
        backup_tmp="$(mktemp "$MOD_DIR/.wireguard-backup.XXXXXX")" || return 1
        backup_name_tmp="$(mktemp "$MOD_DIR/.wireguard-backup-name.XXXXXX")" || return 1
        cp -p -- "$MODULE_FILE" "$backup_tmp" || return 1
        printf '%s\n' "$(basename -- "$MODULE_FILE")" > "$backup_name_tmp" || return 1
        mv -f -- "$backup_name_tmp" "$MOD_BAK_NAME" || return 1
        backup_name_tmp=""
        mv -f -- "$backup_tmp" "$MOD_BAK" || return 1
        backup_tmp=""
        backup_created=true
    fi

    new_module_tmp="$(mktemp "$MOD_DIR/.wireguard-module.XXXXXX")" || return 1
    cp -- "$NEW_MODULE" "$new_module_tmp" || return 1
    chmod 0644 "$new_module_tmp" || return 1

    if [ -d /sys/module/wireguard ]; then
        if ! modprobe -r wireguard; then
            echo "Error: Could not unload the running WireGuard module." >&2
            return 1
        fi
        module_unloaded=true
    fi

    mv -f -- "$new_module_tmp" "$MOD_DIR/wireguard.ko" || return 1
    new_module_tmp=""
    module_files_changed=true
    rm -f -- \
        "$MOD_DIR/wireguard.ko.xz" \
        "$MOD_DIR/wireguard.ko.gz" \
        "$MOD_DIR/wireguard.ko.zst" || return 1
    depmod -a "$KERNEL_RELEASE" || return 1
    local load_output
    if ! load_output="$(modprobe wireguard 2>&1)"; then
        report_module_load_error "$load_output"
        return 1
    fi
}

if ! install_module; then
    echo "Error: Module installation failed; attempting to restore the previous module." >&2
    cleanup_module_temps || true
    if { [ "$module_files_changed" = true ] || [ "$module_unloaded" = true ]; } &&
        [ -f "$MOD_BAK" ] && restore_original_module; then
        rm -f -- "$MOD_BAK" "$MOD_BAK_NAME"
        restart_wg
        echo "Previous WireGuard module restored." >&2
    elif [ "$module_files_changed" = false ] && [ "$module_unloaded" = false ]; then
        restart_wg
        if [ "$backup_created" = true ]; then
            rm -f -- "$MOD_BAK" "$MOD_BAK_NAME"
        fi
        echo "The existing WireGuard module was not changed." >&2
    else
        echo "Error: Automatic rollback failed. The backup, if created, remains at '$MOD_BAK'." >&2
    fi
    exit 1
fi

restart_wg
modinfo -F version wireguard

echo "Installation complete. Changes:"
echo "  Before: $old_name"
echo "  After:  $(get_wireguard_modname)"