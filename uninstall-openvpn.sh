#!/usr/bin/env bash
#
# uninstall-openvpn.sh - remove the OpenVPN setup made by install-openvpn.sh.
#
# PasarGuard is not touched. See howto-openvpn.md, Part 1.5.
# Run "bash uninstall-openvpn.sh --help" for the options.

set -Eeuo pipefail

LOG_FILE=/var/log/install-openvpn.log

CONF_DIR=/etc/openvpn
ENV_DST=$CONF_DIR/ovpn.env
ER=$CONF_DIR/easy-rsa
SRV=$CONF_DIR/server
FW=$CONF_DIR/ovpn-firewall.sh
FW_UNIT=/etc/systemd/system/ovpn-firewall.service
SYSCTL_FILE=/etc/sysctl.d/99-openvpn.conf
HELPER_DST=/usr/local/bin/ovpn-user

PURGE=0
ASSUME_YES=0
BACKUP=1

UDP_PORT="" TCP_PORT="" CLIENT_DIR=""

step() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

trap 'printf "\033[1;31mERROR: stopped at line %s (command: %s).\033[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

usage() {
    cat <<EOF
Usage: bash uninstall-openvpn.sh [options]

Without options: stops OpenVPN and removes its services, firewall rules, kernel
settings and the ovpn-user command. Certificates, settings and client profiles
are KEPT, so running install-openvpn.sh again brings everything back with the
same users.

  --purge        also delete certificates, settings, client profiles, the log
                 and the openvpn/easy-rsa packages. All profiles stop working
                 for good. A backup archive is written to /root first.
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
    UDP_PORT=$(env_value UDP_PORT 1194)
    TCP_PORT=$(env_value TCP_PORT 8080)
    CLIENT_DIR=$(env_value CLIENT_DIR /root/ovpn-clients)
    if [ ! -r "$ENV_DST" ]; then
        warn "$ENV_DST not found, using the default ports ($UDP_PORT/udp, $TCP_PORT/tcp)."
    fi
}

something_installed() {
    [ -e "$ENV_DST" ] || [ -e "$SRV/udp.conf" ] || [ -e "$SRV/tcp.conf" ] || [ -e "$FW_UNIT" ] \
        || [ -e "$HELPER_DST" ] || [ -d "$ER" ] || [ -e "$SYSCTL_FILE" ]
}

confirm() {
    local answer=""
    echo
    echo "This will stop OpenVPN on this server and disconnect everyone using it."
    if [ "$PURGE" = 1 ]; then
        echo "With --purge, certificates and client profiles are DELETED:"
        echo "  $ER"
        echo "  $SRV"
        echo "  $CLIENT_DIR"
        echo "Every .ovpn file you handed out stops working for good."
        if [ "$BACKUP" = 1 ]; then echo "A backup archive is written to /root first."; fi
    else
        echo "Certificates, settings and client profiles are kept."
    fi
    echo "PasarGuard is not touched."
    [ "$ASSUME_YES" = 1 ] && return 0
    [ -t 0 ] || die "No terminal to ask for confirmation. Add --yes to run without asking."
    read -r -p "Continue? Type yes: " answer
    [ "$answer" = "yes" ] || die "Cancelled, nothing was changed."
}

ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; }

stop_services() {
    local s
    for s in openvpn-server@udp openvpn-server@tcp; do
        systemctl disable -q --now "$s" 2>/dev/null || true
        info "$s: $(systemctl is-active "$s" 2>/dev/null || true)"
    done
}

remove_firewall() {
    if [ -x "$FW" ] && [ -r "$ENV_DST" ]; then
        "$FW" stop || warn "Could not remove some NAT rules. They disappear at the next reboot."
        info "NAT and forwarding rules removed."
    else
        warn "Firewall script or settings missing. Leftover NAT rules disappear at the next reboot."
    fi
    systemctl disable -q --now ovpn-firewall 2>/dev/null || true
    rm -f "$FW_UNIT" "$FW"
    systemctl daemon-reload
    if ufw_active; then
        ufw delete allow "$UDP_PORT/udp" >/dev/null 2>&1 || true
        ufw delete allow "$TCP_PORT/tcp" >/dev/null 2>&1 || true
        info "ufw: closed $UDP_PORT/udp and $TCP_PORT/tcp."
    fi
}

remove_files() {
    rm -f "$SYSCTL_FILE" "$HELPER_DST" "$SRV/udp.conf" "$SRV/tcp.conf"
    info "Removed: server configs, kernel settings file, ovpn-user command."
    info "IPv4 forwarding stays on, because Docker (PasarGuard) needs it."
    info "IPv6 forwarding goes back to the default at the next reboot."
}

safe_client_dir() {
    case "$CLIENT_DIR" in
        /*) ;;
        *) return 1 ;;
    esac
    case "${CLIENT_DIR%/}" in
        ""|/root|/home|/etc|/var|/usr|/opt|/tmp|/etc/openvpn|/var/lib|/var/lib/pasarguard|/opt/pasarguard) return 1 ;;
    esac
    return 0
}

backup_data() {
    local archive paths=() d
    archive="/root/openvpn-backup-$(date -u +%Y%m%d-%H%M%S).tar.gz"
    for d in "$ER" "$SRV" "$ENV_DST" "$CLIENT_DIR"; do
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
    rm -rf "$ER" "$SRV" "$ENV_DST"
    if safe_client_dir; then
        rm -rf "$CLIENT_DIR"
        info "Deleted: certificates, settings and $CLIENT_DIR"
    else
        warn "Not deleting the profile folder '$CLIENT_DIR' (unexpected path). Remove it by hand."
        info "Deleted: certificates and settings."
    fi
    DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq openvpn easy-rsa >/dev/null 2>&1 \
        || warn "Could not remove the packages. Run: apt purge openvpn easy-rsa"
    info "Packages openvpn and easy-rsa removed."
}

report() {
    local left
    left=$( { ss -H -lunp "sport = :$UDP_PORT"; ss -H -ltnp "sport = :$TCP_PORT"; } 2>/dev/null | grep '"openvpn"' || true )
    if [ -n "$left" ]; then
        warn "OpenVPN still seems to listen:"
        echo "$left"
    else
        info "OpenVPN no longer listens on $UDP_PORT/udp or $TCP_PORT/tcp."
    fi
    echo
    echo "PasarGuard ports still listening:"
    ss -H -ltn | awk '{print $4}' | grep -E ':(443|2053|2083|8443|8000)$' | sort -u | sed 's/^/  /' || true
    echo
    if [ "$PURGE" = 1 ]; then
        echo "OpenVPN is removed completely."
        rm -f "$LOG_FILE"
    else
        echo "OpenVPN is removed. Kept for a later reinstall:"
        echo "  $ER   (certificates and users)"
        echo "  $ENV_DST"
        echo "  $CLIENT_DIR"
        echo "Run install-openvpn.sh again to bring it back with the same users."
    fi
    echo "If a Hetzner Cloud Firewall is attached, remove the OpenVPN rules there too."
}

main() {
    parse_args "$@"
    [ "$(id -u)" -eq 0 ] || die "Run as root (sudo -i)."
    command -v systemctl >/dev/null || die "systemd is required."
    load_settings
    if ! something_installed; then
        info "Nothing to remove: no OpenVPN setup from install-openvpn.sh found."
        exit 0
    fi
    confirm

    if [ "$PURGE" = 0 ]; then
        exec > >(tee -a "$LOG_FILE") 2>&1
        echo "=== uninstall-openvpn.sh, $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="
    fi

    step "Stopping OpenVPN"
    stop_services

    step "Removing firewall rules"
    remove_firewall

    step "Removing files"
    remove_files

    if [ "$PURGE" = 1 ]; then
        step "Deleting certificates, profiles and packages"
        purge_data
    fi

    step "Done"
    report
}

main "$@"
