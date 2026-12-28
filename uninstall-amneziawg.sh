#!/usr/bin/env bash
#
# uninstall-amneziawg.sh - remove the AmneziaWG setup made by install-amneziawg.sh.
#
# PasarGuard and OpenVPN are not touched. See howto-amneziawg.md, Part 1.4.
# Run "bash uninstall-amneziawg.sh --help" for the options.

set -Eeuo pipefail

LOG_FILE=/var/log/install-amneziawg.log

BASE=/etc/amnezia/amneziawg
ENV_DST=$BASE/awg.env
IFACE=awg0
CONF=$BASE/$IFACE.conf
FW=$BASE/awg-firewall.sh
SYSCTL_FILE=/etc/sysctl.d/99-amneziawg.conf
HELPER_DST=/usr/local/bin/awg-user

PURGE=0
ASSUME_YES=0
BACKUP=1

LISTEN_PORT="" CLIENT_DIR=""

step() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

trap 'printf "\033[1;31mERROR: stopped at line %s (command: %s).\033[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

usage() {
    cat <<EOF
Usage: bash uninstall-amneziawg.sh [options]

Without options: stops AmneziaWG and removes its service, firewall rules, kernel
settings file and the awg-user command. Keys, obfuscation values, users and
client configs are KEPT, so running install-amneziawg.sh again brings everything
back and the configs people already have work again.

  --purge        also delete keys, users, client configs, the log, the packages
                 and the package source. All client configs stop working for
                 good. A backup archive is written to /root first.
  --no-backup    with --purge: don't write the backup archive
  -y, --yes      don't ask for confirmation
  -h, --help     show this text
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --purge)     PURGE=1; shift ;;
            --no-backup) BACKUP=0; shift ;;
            -y|--yes)    ASSUME_YES=1; shift ;;
            -h|--help)   usage; exit 0 ;;
            *)           die "Unknown option '$1'. See --help." ;;
        esac
    done
    if [ "$BACKUP" = 0 ] && [ "$PURGE" = 0 ]; then die "--no-backup only works with --purge."; fi
}

# Reads one value from the installed settings file without loading the rest.
env_value() {   # name default
    local v=""
    if [ -r "$ENV_DST" ]; then
        # shellcheck disable=SC1090
        v=$( . "$ENV_DST" 2>/dev/null; eval "echo \"\${$1:-}\"" ) || v=""
    fi
    echo "${v:-$2}"
}

load_settings() {
    LISTEN_PORT=$(env_value LISTEN_PORT 8443)
    CLIENT_DIR=$(env_value CLIENT_DIR /root/awg-clients)
    if [ ! -r "$ENV_DST" ]; then
        warn "$ENV_DST not found, using the default port ($LISTEN_PORT/udp)."
    fi
}

something_installed() {
    [ -d "$BASE" ] || [ -e "$HELPER_DST" ] || [ -e "$SYSCTL_FILE" ] \
        || systemctl is-enabled -q "awg-quick@$IFACE" 2>/dev/null
}

confirm() {
    local answer=""
    echo
    echo "This will stop AmneziaWG on this server and disconnect everyone using it."
    if [ "$PURGE" = 1 ]; then
        echo "With --purge, keys, users and client configs are DELETED:"
        echo "  $BASE"
        echo "  $CLIENT_DIR"
        echo "Every config file you handed out stops working for good."
        if [ "$BACKUP" = 1 ]; then echo "A backup archive is written to /root first."; fi
    else
        echo "Keys, users and client configs are kept."
    fi
    echo "PasarGuard and OpenVPN are not touched."
    if [ "$ASSUME_YES" = 1 ]; then return 0; fi
    [ -t 0 ] || die "No terminal to ask for confirmation. Add --yes to run without asking."
    read -r -p "Continue? Type yes: " answer
    [ "$answer" = "yes" ] || die "Cancelled, nothing was changed."
}

ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; }

stop_service() {
    # Stopping the service runs PostDown, which removes the NAT rules.
    systemctl disable -q --now "awg-quick@$IFACE" 2>/dev/null || true
    if ip link show "$IFACE" >/dev/null 2>&1; then
        awg-quick down "$IFACE" >/dev/null 2>&1 || ip link delete "$IFACE" 2>/dev/null || true
    fi
    if [ -x "$FW" ] && [ -r "$ENV_DST" ]; then "$FW" stop || true; fi
    info "awg-quick@$IFACE: $(systemctl is-active "awg-quick@$IFACE" 2>/dev/null || true)"
    info "NAT and forwarding rules removed."
    if ufw_active; then
        ufw delete allow "$LISTEN_PORT/udp" >/dev/null 2>&1 || true
        info "ufw: closed $LISTEN_PORT/udp."
    fi
}

remove_files() {
    rm -f "$SYSCTL_FILE" "$HELPER_DST" "$CONF" "$FW"
    info "Removed: server config, firewall script, kernel settings file, awg-user command."
    info "IPv4 forwarding stays on, because Docker (PasarGuard) needs it."
    if [ -e /etc/sysctl.d/99-openvpn.conf ]; then
        info "IPv6 forwarding stays on, because OpenVPN is still installed."
    else
        info "IPv6 forwarding goes back to the default at the next reboot."
    fi
}

safe_client_dir() {
    case "$CLIENT_DIR" in
        /*) ;;
        *) return 1 ;;
    esac
    case "${CLIENT_DIR%/}" in
        ""|/root|/home|/etc|/var|/usr|/opt|/tmp|/etc/amnezia|/etc/openvpn|/var/lib|/var/lib/pasarguard|/opt/pasarguard|/root/ovpn-clients) return 1 ;;
    esac
    return 0
}

backup_data() {
    local archive paths=() d
    archive="/root/amneziawg-backup-$(date -u +%Y%m%d-%H%M%S).tar.gz"
    for d in "$BASE" "$CLIENT_DIR"; do
        if [ -e "$d" ]; then paths+=("$d"); fi
    done
    if [ "${#paths[@]}" -eq 0 ]; then
        info "Nothing to back up."
        return 0
    fi
    ( umask 077; tar -czf "$archive" "${paths[@]}" 2>/dev/null )
    info "Backup: $archive"
    info "It holds the private keys. Copy it off the server, then delete it there."
}

purge_data() {
    if [ "$BACKUP" = 1 ]; then backup_data; fi
    rm -rf "$BASE"
    rmdir /etc/amnezia 2>/dev/null || true
    if safe_client_dir; then
        rm -rf "$CLIENT_DIR"
        info "Deleted: keys, users and $CLIENT_DIR"
    else
        warn "Not deleting the config folder '$CLIENT_DIR' (unexpected path). Remove it by hand."
        info "Deleted: keys and users."
    fi
    DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq amneziawg amneziawg-dkms amneziawg-tools >/dev/null 2>&1 \
        || warn "Could not remove all packages. Run: apt purge amneziawg amneziawg-dkms amneziawg-tools"
    if command -v add-apt-repository >/dev/null; then
        add-apt-repository -r -y ppa:amnezia/ppa >/dev/null 2>&1 || true
    fi
    info "Packages and the package source ppa:amnezia/ppa removed."
    info "The source-repository setting from the install is left as it is (harmless)."
}

report() {
    echo
    if ip link show "$IFACE" >/dev/null 2>&1; then
        warn "Interface $IFACE still exists. A reboot removes it."
    else
        info "Interface $IFACE is gone, UDP $LISTEN_PORT is closed."
    fi
    echo
    echo "PasarGuard ports still listening:"
    ss -H -ltn | awk '{print $4}' | grep -E ':(443|2053|2083|8443|8000)$' | sort -u | sed 's/^/  /' || true
    echo
    if [ "$PURGE" = 1 ]; then
        echo "AmneziaWG is removed completely."
        rm -f "$LOG_FILE"
    else
        echo "AmneziaWG is removed. Kept for a later reinstall:"
        echo "  $BASE   (keys, obfuscation values, users, settings)"
        echo "  $CLIENT_DIR"
        echo "Run install-amneziawg.sh again to bring it back with the same users."
    fi
    echo "If a Hetzner Cloud Firewall is attached, remove the AmneziaWG rule there too."
}

main() {
    parse_args "$@"
    [ "$(id -u)" -eq 0 ] || die "Run as root (sudo -i)."
    command -v systemctl >/dev/null || die "systemd is required."
    load_settings
    if ! something_installed; then
        info "Nothing to remove: no AmneziaWG setup from install-amneziawg.sh found."
        exit 0
    fi
    confirm

    if [ "$PURGE" = 0 ]; then
        exec > >(tee -a "$LOG_FILE") 2>&1
        echo "=== uninstall-amneziawg.sh, $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="
    fi

    step "Stopping AmneziaWG"
    stop_service

    step "Removing files"
    remove_files

    if [ "$PURGE" = 1 ]; then
        step "Deleting keys, users and packages"
        purge_data
    fi

    step "Done"
    report
}

main "$@"
