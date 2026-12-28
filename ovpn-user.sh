#!/usr/bin/env bash
#
# ovpn-user - create and manage OpenVPN client profiles.
#
# Installed as /usr/local/bin/ovpn-user by install-openvpn.sh.
# Settings come from /etc/openvpn/ovpn.env. See howto-openvpn.md, Part 5.

set -euo pipefail

ENV_FILE=/etc/openvpn/ovpn.env
ER=/etc/openvpn/easy-rsa
SRV=/etc/openvpn/server

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "$*"; }

usage() {
    cat <<EOF
Usage: ovpn-user <command> [arguments]

  add <name> [<name> ...]   create one profile per name
  export <name> | --all     write the .ovpn file again (after changing the settings)
  revoke <name>             remove a user and delete the profile file
  list                      list active and revoked profiles
  status                    show who is connected
  help                      show this text

Profiles are written to the folder set as CLIENT_DIR in $ENV_FILE.
Names may contain letters, digits, "-" and "_". Make one profile per device.
EOF
}

# --- setup -------------------------------------------------------------------

load_env() {
    [ "$(id -u)" -eq 0 ] || die "Run as root (sudo -i)."
    [ -r "$ENV_FILE" ] || die "$ENV_FILE not found. Run install-openvpn.sh first."
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    [ -f "$ER/pki/ca.crt" ] || die "No certificate authority in $ER. Run install-openvpn.sh first."
    : "${CLIENT_DIR:=/root/ovpn-clients}" "${CERT_DAYS:=3650}" "${POLL_TIMEOUT:=5}"
    : "${MSSFIX:=1300}" "${DATA_CIPHERS:=AES-128-GCM:CHACHA20-POLY1305:AES-256-GCM}"
}

er() {
    ( cd "$ER" && \
      EASYRSA_BATCH=1 EASYRSA_ALGO=ec EASYRSA_CURVE=prime256v1 \
      EASYRSA_CA_EXPIRE="$CERT_DAYS" EASYRSA_CERT_EXPIRE="$CERT_DAYS" EASYRSA_CRL_DAYS="$CERT_DAYS" \
      ./easyrsa "$@" )
}

check_name() {
    [ -n "${1:-}" ] || die "Name missing. See: ovpn-user help"
    [[ "$1" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "Invalid name '$1': use letters, digits, - and _ (at most 32)."
    [ "$1" != "server" ] || die "'server' is reserved."
}

is_active()  { grep -q "^V.*/CN=$1\$" "$ER/pki/index.txt"; }
is_revoked() { grep -q "^R.*/CN=$1\$" "$ER/pki/index.txt"; }
active_names() { awk -F'/CN=' '/^V/ && $2 != "server" {print $2}' "$ER/pki/index.txt"; }

# --- profile -----------------------------------------------------------------

# Prints the "remote" lines of a profile, in the order the app tries them.
build_remotes() {
    local items item host port proto first=1 p
    if [ -n "${CLIENT_REMOTES:-}" ]; then
        IFS=';' read -ra items <<<"$CLIENT_REMOTES"
        for item in "${items[@]}"; do
            read -r host port proto _ <<<"$item" || true
            if [ -n "${host:-}" ]; then echo "remote $host $port $proto"; fi
        done
        return 0
    fi
    for p in ${UDP_EXTRA_PORTS:-} $UDP_PORT; do
        echo "remote $PUBLIC_IP4 $p udp"
        if [ "$first" = 1 ] && [ -n "${PUBLIC_IP6:-}" ]; then
            echo "remote $PUBLIC_IP6 $p udp"
        fi
        first=0
    done
    echo "remote $PUBLIC_IP4 $TCP_PORT tcp"
    if [ -n "${PUBLIC_IP6:-}" ]; then
        echo "remote $PUBLIC_IP6 $TCP_PORT tcp"
    fi
}

export_profile() {
    local n=$1 f="$CLIENT_DIR/$1.ovpn"
    [ -f "$ER/pki/issued/$n.crt" ] && [ -f "$ER/pki/private/$n.key" ] || die "No certificate for '$n'."
    is_active "$n" || die "'$n' is revoked."
    mkdir -p "$CLIENT_DIR"
    chmod 700 "$CLIENT_DIR"
    ( umask 077
      {
        cat <<EOF
# OpenVPN profile "$n". This file is the login: keep it private, one device only.
client
dev tun
nobind
persist-tun
auth-nocache
resolv-retry infinite
remote-cert-tls server
verify-x509-name server name
data-ciphers $DATA_CIPHERS
mssfix $MSSFIX
server-poll-timeout $POLL_TIMEOUT
connect-retry 2 10
verb 3

# Entries are tried from top to bottom.
EOF
        build_remotes
        echo
        echo "<ca>";        cat "$SRV/ca.crt";                         echo "</ca>"
        echo "<cert>";      openssl x509 -in "$ER/pki/issued/$n.crt";  echo "</cert>"
        echo "<key>";       cat "$ER/pki/private/$n.key";              echo "</key>"
        echo "<tls-crypt>"; cat "$SRV/tls-crypt.key";                  echo "</tls-crypt>"
      } > "$f" )
    info "Profile written: $f"
}

# --- commands ----------------------------------------------------------------

cmd_add() {
    [ $# -ge 1 ] || die "Name missing. Example: ovpn-user add u02"
    local n
    for n in "$@"; do check_name "$n"; done
    for n in "$@"; do
        if is_revoked "$n"; then
            die "'$n' was revoked and can't be reused. Choose another name."
        elif [ -f "$ER/pki/issued/$n.crt" ]; then
            info "'$n' already exists, writing the profile file again."
        else
            er build-client-full "$n" nopass >/dev/null 2>&1 \
                || die "Could not create the certificate for '$n'. Run: cd $ER && ./easyrsa build-client-full $n nopass"
        fi
        export_profile "$n"
    done
}

cmd_export() {
    [ $# -ge 1 ] || die "Give a name or --all."
    local n
    if [ "$1" = "--all" ]; then
        for n in $(active_names); do export_profile "$n"; done
    else
        check_name "$1"
        export_profile "$1"
    fi
}

cmd_revoke() {
    check_name "${1:-}"
    is_active "$1" || die "'$1' does not exist or is already revoked."
    er revoke "$1" >/dev/null 2>&1 || die "Could not revoke '$1'."
    er gen-crl >/dev/null 2>&1    || die "Could not write the revocation list."
    install -m 644 "$ER/pki/crl.pem" "$SRV/crl.pem"
    rm -f "$CLIENT_DIR/$1.ovpn"
    systemctl restart openvpn-server@udp openvpn-server@tcp
    info "'$1' revoked. OpenVPN was restarted, the other users reconnect by themselves."
}

cmd_list() {
    local n
    echo "Active profiles:"
    for n in $(active_names); do
        if [ -f "$CLIENT_DIR/$n.ovpn" ]; then
            echo "  $n    $CLIENT_DIR/$n.ovpn"
        else
            echo "  $n    (no file, run: ovpn-user export $n)"
        fi
    done
    echo "Revoked:"
    awk -F'/CN=' '/^R/ {print "  " $2}' "$ER/pki/index.txt"
}

cmd_status() {
    local s f
    for s in udp tcp; do
        f="/run/openvpn-server/status-$s.log"
        echo "--- $s server: $(systemctl is-active "openvpn-server@$s" 2>/dev/null || true) ---"
        if [ -f "$f" ]; then
            awk -F',' '
                $1=="CLIENT_LIST" {
                    n++
                    printf "  %-16s from %-42s down %9.1f MB  up %9.1f MB  since %s\n", $2, $3, $7/1048576, $6/1048576, $8
                }
                END { if (!n) print "  nobody connected" }' "$f"
        else
            echo "  no status file"
        fi
    done
}

# --- main --------------------------------------------------------------------

cmd="${1:-help}"
if [ $# -gt 0 ]; then shift; fi

case "$cmd" in
    help|-h|--help) usage ;;
    add)     load_env; cmd_add "$@" ;;
    export)  load_env; cmd_export "$@" ;;
    revoke)  load_env; cmd_revoke "$@" ;;
    list)    load_env; cmd_list ;;
    status)  load_env; cmd_status ;;
    *)       usage; exit 1 ;;
esac
