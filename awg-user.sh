#!/usr/bin/env bash
#
# awg-user - create and manage AmneziaWG client configs.
#
# Installed as /usr/local/bin/awg-user by install-amneziawg.sh.
# Settings come from /etc/amnezia/amneziawg/awg.env. See howto-amneziawg.md, Part 4.

set -euo pipefail

BASE=/etc/amnezia/amneziawg
ENV_FILE=$BASE/awg.env
PARAMS_FILE=$BASE/params.env
CLIENTS=$BASE/clients
IFACE=awg0
CONF=$BASE/$IFACE.conf

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "$*"; }

usage() {
    cat <<EOF
Usage: awg-user <command> [arguments]

  add <name> [<name> ...]   create a user; writes <name>-v4.conf and <name>-v6.conf
  export <name> | --all     write the config files again (after changing the settings)
  qr <name> [v4|v6]         show the config as a QR code in the terminal (default: v4)
  revoke <name>             remove a user and delete the config files
  list                      list users
  status                    show who is connected
  sync                      rebuild the server config from the user list and apply it
  help                      show this text

Config files are written to the folder set as CLIENT_DIR in $ENV_FILE.
Names: letters, digits, "-" and "_", at most 12 characters. Make one user per device.
EOF
}

# --- setup -------------------------------------------------------------------

load_env() {
    [ "$(id -u)" -eq 0 ] || die "Run as root (sudo -i)."
    [ -r "$ENV_FILE" ]    || die "$ENV_FILE not found. Run install-amneziawg.sh first."
    [ -r "$PARAMS_FILE" ] || die "$PARAMS_FILE not found. Run install-amneziawg.sh first."
    [ -r "$BASE/server.key" ] || die "No server key in $BASE. Run install-amneziawg.sh first."
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    # shellcheck disable=SC1090
    . "$PARAMS_FILE"
    command -v awg >/dev/null || die "The awg command is missing. Run install-amneziawg.sh first."
    : "${CLIENT_DIR:=/root/awg-clients}" "${MTU:=1280}" "${KEEPALIVE:=25}"
    : "${CLIENT_DNS:=1.1.1.1, 2606:4700:4700::1111}" "${PUBLIC_IP6:=}"
    mkdir -p "$CLIENTS"
    chmod 700 "$CLIENTS"
}

check_name() {
    [ -n "${1:-}" ] || die "Name missing. See: awg-user help"
    [[ "$1" =~ ^[A-Za-z0-9_-]{1,12}$ ]] || die "Invalid name '$1': letters, digits, - and _ (at most 12)."
}

user_exists() { [ -f "$CLIENTS/$1/private.key" ]; }
user_names()  { find "$CLIENTS" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort; }

# First free host number (2..254) in the tunnel networks.
next_id() {
    local used=" " n i
    for n in $(user_names); do
        if [ -f "$CLIENTS/$n/id" ]; then used+="$(cat "$CLIENTS/$n/id") "; fi
    done
    for i in $(seq 2 254); do
        if [[ "$used" != *" $i "* ]]; then echo "$i"; return 0; fi
    done
    die "No free address left (253 users is the limit)."
}

# --- config files --------------------------------------------------------------

# The obfuscation lines. They are the same in the server config and in every client config.
param_lines() {
    echo "Jc = $AWG_JC"
    echo "Jmin = $AWG_JMIN"
    echo "Jmax = $AWG_JMAX"
    echo "S1 = $AWG_S1"
    echo "S2 = $AWG_S2"
    if [ -n "${AWG_S3:-}" ]; then echo "S3 = $AWG_S3"; fi
    if [ -n "${AWG_S4:-}" ]; then echo "S4 = $AWG_S4"; fi
    echo "H1 = $AWG_H1"
    echo "H2 = $AWG_H2"
    echo "H3 = $AWG_H3"
    echo "H4 = $AWG_H4"
}

build_server_conf() {
    local n id tmp
    tmp=$(mktemp)
    {
        echo "# Written by awg-user from $ENV_FILE and the user list."
        echo "# Don't edit here: the next awg-user or installer run overwrites it."
        echo "[Interface]"
        echo "PrivateKey = $(cat "$BASE/server.key")"
        echo "Address = $TUNNEL_NET4.1/24, ${TUNNEL_NET6}1/64"
        echo "ListenPort = $LISTEN_PORT"
        echo "MTU = $MTU"
        param_lines
        echo "PostUp = $BASE/awg-firewall.sh start"
        echo "PostDown = $BASE/awg-firewall.sh stop"
        for n in $(user_names); do
            user_exists "$n" || continue
            id=$(cat "$CLIENTS/$n/id")
            echo
            echo "[Peer]"
            echo "# $n"
            echo "PublicKey = $(cat "$CLIENTS/$n/public.key")"
            echo "PresharedKey = $(cat "$CLIENTS/$n/psk.key")"
            echo "AllowedIPs = $TUNNEL_NET4.$id/32, ${TUNNEL_NET6}$id/128"
        done
    } > "$tmp"
    install -m 600 "$tmp" "$CONF"
    rm -f "$tmp"
}

# Applies the server config without disconnecting the users who stay.
apply_conf() {
    if ! ip link show "$IFACE" >/dev/null 2>&1; then
        return 0    # not running, the config is used at the next start
    fi
    if ! awg syncconf "$IFACE" <(awg-quick strip "$IFACE") 2>/dev/null; then
        systemctl restart "awg-quick@$IFACE"
    fi
}

write_client_conf() {   # name family(v4|v6) endpoint
    local n=$1 fam=$2 endpoint=$3 id f
    id=$(cat "$CLIENTS/$n/id")
    f="$CLIENT_DIR/$n-$fam.conf"
    ( umask 077
      {
        echo "[Interface]"
        echo "PrivateKey = $(cat "$CLIENTS/$n/private.key")"
        echo "Address = $TUNNEL_NET4.$id/32, ${TUNNEL_NET6}$id/128"
        echo "DNS = $CLIENT_DNS"
        echo "MTU = $MTU"
        param_lines
        echo
        echo "[Peer]"
        echo "PublicKey = $(cat "$BASE/server.pub")"
        echo "PresharedKey = $(cat "$CLIENTS/$n/psk.key")"
        echo "AllowedIPs = 0.0.0.0/0, ::/0"
        echo "Endpoint = $endpoint"
        echo "PersistentKeepalive = $KEEPALIVE"
      } > "$f"
      if command -v qrencode >/dev/null; then
          qrencode -o "$CLIENT_DIR/$n-$fam.png" -t png < "$f" || true
      fi
    )
    info "  $f"
}

export_user() {
    local n=$1
    user_exists "$n" || die "User '$n' does not exist."
    mkdir -p "$CLIENT_DIR"
    chmod 700 "$CLIENT_DIR"
    info "Configs for '$n':"
    write_client_conf "$n" v4 "$PUBLIC_IP4:$LISTEN_PORT"
    if [ -n "$PUBLIC_IP6" ]; then
        write_client_conf "$n" v6 "[$PUBLIC_IP6]:$LISTEN_PORT"
    else
        rm -f "$CLIENT_DIR/$n-v6.conf" "$CLIENT_DIR/$n-v6.png"
    fi
}

# --- commands ----------------------------------------------------------------

cmd_add() {
    [ $# -ge 1 ] || die "Name missing. Example: awg-user add pc1"
    local n d id psk
    for n in "$@"; do check_name "$n"; done
    for n in "$@"; do
        if user_exists "$n"; then
            info "'$n' already exists, writing the config files again."
        else
            id=$(next_id)
            d="$CLIENTS/$n"
            ( umask 077
              mkdir -p "$d"
              awg genkey > "$d/private.key"
              awg pubkey < "$d/private.key" > "$d/public.key"
              psk=$(awg genpsk 2>/dev/null || head -c 32 /dev/urandom | base64)
              echo "$psk" > "$d/psk.key"
              echo "$id" > "$d/id"
            )
        fi
    done
    build_server_conf
    apply_conf
    for n in "$@"; do export_user "$n"; done
}

cmd_export() {
    [ $# -ge 1 ] || die "Give a name or --all."
    local n
    if [ "$1" = "--all" ]; then
        for n in $(user_names); do export_user "$n"; done
    else
        check_name "$1"
        export_user "$1"
    fi
}

cmd_qr() {
    check_name "${1:-}"
    local fam=${2:-v4} f
    [[ "$fam" == v4 || "$fam" == v6 ]] || die "Second argument must be v4 or v6."
    f="$CLIENT_DIR/$1-$fam.conf"
    [ -f "$f" ] || die "$f not found. Run: awg-user export $1"
    command -v qrencode >/dev/null || die "qrencode is not installed: apt install qrencode"
    qrencode -t ansiutf8 < "$f"
    info "$f"
}

cmd_revoke() {
    check_name "${1:-}"
    user_exists "$1" || die "User '$1' does not exist."
    rm -rf "${CLIENTS:?}/$1"
    rm -f "$CLIENT_DIR/$1-v4.conf" "$CLIENT_DIR/$1-v6.conf" "$CLIENT_DIR/$1-v4.png" "$CLIENT_DIR/$1-v6.png"
    build_server_conf
    apply_conf
    info "'$1' removed. The other users stay connected."
}

cmd_list() {
    local n id
    echo "Users:"
    for n in $(user_names); do
        id=$(cat "$CLIENTS/$n/id" 2>/dev/null || echo "?")
        printf '  %-13s %s.%s  %s%s\n' "$n" "$TUNNEL_NET4" "$id" "$TUNNEL_NET6" "$id"
    done
    echo "Config files: $CLIENT_DIR/<name>-v4.conf and <name>-v6.conf"
}

cmd_status() {
    local n now line pub endpoint hs rx tx name ago
    declare -A names=()
    for n in $(user_names); do
        if [ -f "$CLIENTS/$n/public.key" ]; then names["$(cat "$CLIENTS/$n/public.key")"]=$n; fi
    done
    echo "Service: $(systemctl is-active "awg-quick@$IFACE" 2>/dev/null || true)"
    if ! ip link show "$IFACE" >/dev/null 2>&1; then
        echo "Interface $IFACE is down."
        return 0
    fi
    now=$(date +%s)
    # dump: one line for the interface, then per peer:
    # public-key  preshared-key  endpoint  allowed-ips  latest-handshake  rx  tx  keepalive
    awg show "$IFACE" dump | tail -n +2 | while IFS=$'\t' read -r pub _ endpoint _ hs rx tx _; do
        name=${names[$pub]:-unknown}
        if [ "${hs:-0}" -eq 0 ]; then
            ago="never connected"
        else
            ago="last seen $(( now - hs )) s ago"
        fi
        printf '  %-13s %-46s %-24s down %9.1f MB  up %9.1f MB\n' \
            "$name" "$endpoint" "$ago" \
            "$(awk "BEGIN{print $tx/1048576}")" "$(awk "BEGIN{print $rx/1048576}")"
    done
    echo "A user counts as connected if it was seen less than about 3 minutes ago."
}

cmd_sync() {
    build_server_conf
    apply_conf
    info "Server config rebuilt: $CONF"
}

# --- main --------------------------------------------------------------------

cmd="${1:-help}"
if [ $# -gt 0 ]; then shift; fi

case "$cmd" in
    help|-h|--help) usage ;;
    add)     load_env; cmd_add "$@" ;;
    export)  load_env; cmd_export "$@" ;;
    qr)      load_env; cmd_qr "$@" ;;
    revoke)  load_env; cmd_revoke "$@" ;;
    list)    load_env; cmd_list ;;
    status)  load_env; cmd_status ;;
    sync)    load_env; cmd_sync ;;
    *)       usage; exit 1 ;;
esac
