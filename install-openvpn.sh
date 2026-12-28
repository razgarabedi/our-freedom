#!/usr/bin/env bash
#
# install-openvpn.sh - OpenVPN next to PasarGuard (Ubuntu 22.04 / 24.04).
#
# Reads its settings from openvpn.env and needs ovpn-user.sh in the same folder.
# To remove the setup again, use uninstall-openvpn.sh.
# See howto-openvpn.md. Run "bash install-openvpn.sh --help" for the options.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE=/var/log/install-openvpn.log

CONF_DIR=/etc/openvpn
ENV_DST=$CONF_DIR/ovpn.env
ER=$CONF_DIR/easy-rsa
SRV=$CONF_DIR/server
FW=$CONF_DIR/ovpn-firewall.sh
FW_UNIT=/etc/systemd/system/ovpn-firewall.service
SYSCTL_FILE=/etc/sysctl.d/99-openvpn.conf
HELPER_SRC=$SCRIPT_DIR/ovpn-user.sh
HELPER_DST=/usr/local/bin/ovpn-user
RESOLVED_MARK="# --- resolved by install-openvpn.sh"

ENV_SRC=""
FIRST_CLIENTS=()
NIC=""

# --- output --------------------------------------------------------------------

step() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

on_error() {
    printf '\033[1;31mERROR: the installer stopped at line %s (command: %s).\033[0m\n' "$1" "$2" >&2
    printf 'Full log: %s\n' "$LOG_FILE" >&2
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

usage() {
    cat <<EOF
Usage: bash install-openvpn.sh [options]

  -e, --env FILE      settings file (default: openvpn.env next to this script,
                      otherwise the installed $ENV_DST)
  -c, --client NAME   create a client profile after the install (can be repeated)
  -h, --help          show this text

Examples:
  bash install-openvpn.sh -c u01 -c u02
  bash install-openvpn.sh --env /root/openvpn/openvpn.env

Safe to run again: certificates and users are kept, configs are rewritten.
To remove OpenVPN, use uninstall-openvpn.sh.
EOF
}

# --- arguments and settings ----------------------------------------------------

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -e|--env)     [ $# -ge 2 ] || die "$1 needs a file name."; ENV_SRC=$2; shift 2 ;;
            -c|--client)  [ $# -ge 2 ] || die "$1 needs a name."; FIRST_CLIENTS+=("$2"); shift 2 ;;
            --uninstall|--purge) die "Removing OpenVPN is done by uninstall-openvpn.sh." ;;
            -h|--help)    usage; exit 0 ;;
            *)            die "Unknown option '$1'. See --help." ;;
        esac
    done
}

find_env() {
    if [ -n "$ENV_SRC" ]; then
        [ -r "$ENV_SRC" ] || die "Settings file '$ENV_SRC' not found."
    elif [ -r "$SCRIPT_DIR/openvpn.env" ]; then
        ENV_SRC=$SCRIPT_DIR/openvpn.env
    elif [ -r "$ENV_DST" ]; then
        ENV_SRC=$ENV_DST
    else
        die "No settings file. Put openvpn.env next to this script or use --env FILE."
    fi
}

# Reads the settings. Windows line endings and an earlier "resolved" block are ignored.
load_env() {
    # shellcheck disable=SC1090
    source <(tr -d '\r' < "$ENV_SRC" | sed "/^$RESOLVED_MARK/,\$d")
}

is_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_ip4()  { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }
is_ip6()  { [[ "$1" =~ ^[0-9A-Fa-f:]+$ ]] && [[ "$1" == *:* ]]; }

validate_env() {
    local v p item items host port proto seen=" "
    for v in UDP_PORT TCP_PORT NET4_UDP NET6_UDP NET4_TCP NET6_TCP MSSFIX KEEPALIVE \
             DATA_CIPHERS DNS1 DNS2 MAX_CLIENTS CERT_DAYS CLIENT_DIR POLL_TIMEOUT; do
        [ -n "${!v:-}" ] || die "$v is missing or empty in $ENV_SRC."
    done
    : "${PUBLIC_IP4:=}" "${PUBLIC_IP6:=}" "${UDP_EXTRA_PORTS:=}" "${RESERVED_TCP_PORTS:=}" "${CLIENT_REMOTES:=}"

    is_port "$UDP_PORT" || die "UDP_PORT '$UDP_PORT' is not a port number."
    is_port "$TCP_PORT" || die "TCP_PORT '$TCP_PORT' is not a port number."
    for p in $UDP_PORT $UDP_EXTRA_PORTS; do
        is_port "$p" || die "UDP_EXTRA_PORTS: '$p' is not a port number."
        [[ "$seen" != *" $p "* ]] || die "UDP port $p is listed twice (UDP_PORT / UDP_EXTRA_PORTS)."
        seen+="$p "
    done
    for p in $RESERVED_TCP_PORTS; do
        [ "$TCP_PORT" != "$p" ] || die "TCP_PORT $TCP_PORT belongs to SSH/PasarGuard (RESERVED_TCP_PORTS)."
    done

    is_ip4 "$NET4_UDP" || die "NET4_UDP '$NET4_UDP' is not an IPv4 network address."
    is_ip4 "$NET4_TCP" || die "NET4_TCP '$NET4_TCP' is not an IPv4 network address."
    [ "$NET4_UDP" != "$NET4_TCP" ] || die "NET4_UDP and NET4_TCP must differ."
    [ "$NET6_UDP" != "$NET6_TCP" ] || die "NET6_UDP and NET6_TCP must differ."
    is_ip4 "$DNS1" || die "DNS1 '$DNS1' is not an IPv4 address."
    is_ip4 "$DNS2" || die "DNS2 '$DNS2' is not an IPv4 address."
    [[ "$MSSFIX" =~ ^[0-9]+$ ]] && [ "$MSSFIX" -ge 576 ] && [ "$MSSFIX" -le 1450 ] \
        || die "MSSFIX must be between 576 and 1450."
    [[ "$KEEPALIVE" =~ ^[0-9]+\ [0-9]+$ ]] || die "KEEPALIVE must be two numbers, e.g. \"10 60\"."
    [[ "$MAX_CLIENTS" =~ ^[0-9]+$ ]]  || die "MAX_CLIENTS must be a number."
    [[ "$CERT_DAYS" =~ ^[0-9]+$ ]]    || die "CERT_DAYS must be a number."
    [[ "$POLL_TIMEOUT" =~ ^[0-9]+$ ]] || die "POLL_TIMEOUT must be a number."
    [[ "$CLIENT_DIR" == /* ]]         || die "CLIENT_DIR must be an absolute path."
    if [ -n "$PUBLIC_IP4" ]; then is_ip4 "$PUBLIC_IP4" || die "PUBLIC_IP4 '$PUBLIC_IP4' is not an IPv4 address."; fi
    if [ -n "$PUBLIC_IP6" ] && [ "$PUBLIC_IP6" != none ]; then
        is_ip6 "$PUBLIC_IP6" || die "PUBLIC_IP6 '$PUBLIC_IP6' is not an IPv6 address."
    fi

    if [ -n "$CLIENT_REMOTES" ]; then
        IFS=';' read -ra items <<<"$CLIENT_REMOTES"
        for item in "${items[@]}"; do
            host="" port="" proto=""
            read -r host port proto _ <<<"$item" || true
            [ -n "$host" ] || continue
            is_port "${port:-x}" || die "CLIENT_REMOTES: bad port in '$item'."
            [[ "$proto" == udp || "$proto" == tcp ]] || die "CLIENT_REMOTES: '$item' must end with udp or tcp."
        done
    fi

    for v in "${FIRST_CLIENTS[@]+"${FIRST_CLIENTS[@]}"}"; do
        [[ "$v" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "Client name '$v': use letters, digits, - and _."
    done
}

# --- checks --------------------------------------------------------------------

check_system() {
    [ -e /dev/net/tun ] || die "/dev/net/tun is missing. This server type can't run OpenVPN."
    command -v apt-get >/dev/null   || die "This script is for Ubuntu/Debian."
    command -v systemctl >/dev/null || die "systemd is required."
    [ -f "$HELPER_SRC" ] || die "ovpn-user.sh must be in the same folder as this script ($SCRIPT_DIR)."
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        info "System: $(. /etc/os-release && echo "$PRETTY_NAME")"
    fi
}

detect_network() {
    NIC=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [ -n "$NIC" ] || die "Could not find the default network interface."
    if [ -z "$PUBLIC_IP4" ]; then
        PUBLIC_IP4=$(ip -4 -o addr show dev "$NIC" scope global | awk 'NR==1{sub(/\/.*/,"",$4); print $4}')
    fi
    [ -n "$PUBLIC_IP4" ] || die "Could not detect the public IPv4. Set PUBLIC_IP4 in $ENV_SRC."
    if [ "$PUBLIC_IP6" = none ]; then
        PUBLIC_IP6=""
    elif [ -z "$PUBLIC_IP6" ]; then
        PUBLIC_IP6=$(ip -6 -o addr show dev "$NIC" scope global \
            | awk '!/temporary|deprecated/ {sub(/\/.*/,"",$4); print $4; exit}')
    fi
    info "Interface : $NIC"
    info "IPv4      : $PUBLIC_IP4"
    info "IPv6      : ${PUBLIC_IP6:-none (no IPv6 entry in the profiles)}"
    info "UDP ports : $UDP_PORT listening${UDP_EXTRA_PORTS:+, $UDP_EXTRA_PORTS redirected to it}"
    info "TCP port  : $TCP_PORT"
}

# True if something other than OpenVPN listens on the port.
port_taken() {   # udp|tcp port
    local flag=t
    [ "$1" = udp ] && flag=u
    ss -H -l${flag}np "sport = :$2" 2>/dev/null | grep -v '"openvpn"' | grep -q .
}

check_ports() {
    local p
    for p in $UDP_PORT $UDP_EXTRA_PORTS; do
        if port_taken udp "$p"; then die "UDP port $p is used by another program. Change it in $ENV_SRC."; fi
    done
    if port_taken tcp "$TCP_PORT"; then die "TCP port $TCP_PORT is used by another program. Change it in $ENV_SRC."; fi
    info "All OpenVPN ports are free."
}

# --- install steps ---------------------------------------------------------------

install_packages() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq openvpn easy-rsa iptables openssl >/dev/null
    info "$(openvpn --version | head -n1)"
    [ -x /usr/share/easy-rsa/easyrsa ] || die "easy-rsa not found in /usr/share/easy-rsa."
}

er() {
    ( cd "$ER" && \
      EASYRSA_BATCH=1 EASYRSA_ALGO=ec EASYRSA_CURVE=prime256v1 \
      EASYRSA_CA_EXPIRE="$CERT_DAYS" EASYRSA_CERT_EXPIRE="$CERT_DAYS" EASYRSA_CRL_DAYS="$CERT_DAYS" \
      ./easyrsa "$@" )
}

setup_pki() {
    mkdir -p "$SRV"
    if [ ! -f "$ER/pki/ca.crt" ]; then
        mkdir -p "$ER"
        cp -a /usr/share/easy-rsa/. "$ER/"
        er init-pki >/dev/null
        EASYRSA_REQ_CN="ovpn-ca" er build-ca nopass >/dev/null
        info "Certificate authority created."
    else
        info "Certificate authority exists, kept."
    fi
    if [ ! -f "$ER/pki/issued/server.crt" ]; then
        er build-server-full server nopass >/dev/null
        info "Server certificate created."
    else
        info "Server certificate exists, kept."
    fi
    er gen-crl >/dev/null
    install -m 644 "$ER/pki/ca.crt"             "$SRV/ca.crt"
    install -m 644 "$ER/pki/issued/server.crt"  "$SRV/server.crt"
    install -m 600 "$ER/pki/private/server.key" "$SRV/server.key"
    install -m 644 "$ER/pki/crl.pem"            "$SRV/crl.pem"
    if [ ! -f "$SRV/tls-crypt.key" ]; then
        openvpn --genkey secret "$SRV/tls-crypt.key"
        info "tls-crypt key created."
    else
        info "tls-crypt key exists, kept."
    fi
    chmod 600 "$SRV/tls-crypt.key"
}

write_conf() {   # name proto port dev net4 net6
    local name=$1 proto=$2 port=$3 dev=$4 net4=$5 net6=$6
    cat > "$SRV/$name.conf" <<EOF
# Written by install-openvpn.sh from $ENV_DST.
# Don't edit here: change the settings file and run the installer again.
port $port
proto $proto
dev $dev
topology subnet
server $net4 255.255.255.0
server-ipv6 $net6

ca ca.crt
cert server.crt
key server.key
dh none
tls-crypt tls-crypt.key
crl-verify crl.pem
remote-cert-tls client
tls-version-min 1.2
data-ciphers $DATA_CIPHERS
allow-compression no

keepalive $KEEPALIVE
float
persist-key
persist-tun
user nobody
group nogroup
max-clients $MAX_CLIENTS

mssfix $MSSFIX

push "redirect-gateway def1 ipv6 bypass-dhcp"
push "route-ipv6 2000::/3"
push "dhcp-option DNS $DNS1"
push "dhcp-option DNS $DNS2"
push "block-outside-dns"

verb 3
EOF
    if [ "$proto" = udp6 ]; then
        cat >> "$SRV/$name.conf" <<EOF

sndbuf 524288
rcvbuf 524288
explicit-exit-notify 1
EOF
    else
        cat >> "$SRV/$name.conf" <<EOF

tcp-nodelay
sndbuf 0
rcvbuf 0
push "sndbuf 0"
push "rcvbuf 0"
EOF
    fi
    info "$SRV/$name.conf"
}

# Installs the settings file, with the detected interface and addresses appended.
install_env() {
    local tmp
    tmp=$(mktemp)
    {
        tr -d '\r' < "$ENV_SRC" | sed "/^$RESOLVED_MARK/,\$d"
        printf '%s on %s ---\n' "$RESOLVED_MARK" "$(date -u +%Y-%m-%dT%H:%MZ)"
        printf 'NIC="%s"\nPUBLIC_IP4="%s"\nPUBLIC_IP6="%s"\n' "$NIC" "$PUBLIC_IP4" "$PUBLIC_IP6"
    } > "$tmp"
    install -m 600 "$tmp" "$ENV_DST"
    rm -f "$tmp"
    info "$ENV_DST"
}

setup_sysctl() {
    cat > "$SYSCTL_FILE" <<EOF
# Written by install-openvpn.sh
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.$NIC.accept_ra=2
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
    sysctl -q --system
    info "ip_forward = $(sysctl -n net.ipv4.ip_forward), congestion control = $(sysctl -n net.ipv4.tcp_congestion_control)"
    if [ "$(sysctl -n net.ipv4.tcp_congestion_control)" != bbr ]; then
        warn "BBR is not active. See step A3 in howto.md."
    fi
}

write_firewall_script() {
    cat > "$FW" <<'EOF'
#!/usr/bin/env bash
# NAT and forwarding rules for OpenVPN. Written by install-openvpn.sh.
# Reads /etc/openvpn/ovpn.env. Usage: ovpn-firewall.sh start|stop
set -u
. /etc/openvpn/ovpn.env

EXTRA_UDP=$(echo ${UDP_EXTRA_PORTS:-} | tr ' ' ',')
NET4="$NET4_UDP/24 $NET4_TCP/24"
NET6="$NET6_UDP $NET6_TCP"

rule() {
    local act=$1 bin=$2 table=$3 chain=$4
    shift 4
    if [ "$act" = add ]; then
        $bin -w -t "$table" -C "$chain" "$@" 2>/dev/null || $bin -w -t "$table" -I "$chain" "$@"
    else
        $bin -w -t "$table" -D "$chain" "$@" 2>/dev/null || true
    fi
}

apply() {
    local n
    for n in $NET4; do
        rule "$1" iptables nat POSTROUTING -s "$n" -o "$NIC" -j MASQUERADE
        rule "$1" iptables filter FORWARD -s "$n" -o "$NIC" -j ACCEPT
        rule "$1" iptables filter FORWARD -d "$n" -i "$NIC" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    done
    for n in $NET6; do
        rule "$1" ip6tables nat POSTROUTING -s "$n" -o "$NIC" -j MASQUERADE
        rule "$1" ip6tables filter FORWARD -s "$n" -o "$NIC" -j ACCEPT
        rule "$1" ip6tables filter FORWARD -d "$n" -i "$NIC" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    done
    if [ -n "$EXTRA_UDP" ]; then
        rule "$1" iptables  nat PREROUTING -i "$NIC" -p udp -m multiport --dports "$EXTRA_UDP" -j REDIRECT --to-ports "$UDP_PORT"
        rule "$1" ip6tables nat PREROUTING -i "$NIC" -p udp -m multiport --dports "$EXTRA_UDP" -j REDIRECT --to-ports "$UDP_PORT"
    fi
}

case "${1:-}" in
    start) apply add ;;
    stop)  apply del ;;
    *) echo "usage: $0 start|stop"; exit 1 ;;
esac
EOF
    chmod 755 "$FW"
}

# Removes the rules of the previous settings. Must run before install_env.
firewall_down() {
    if [ -x "$FW" ] && [ -r "$ENV_DST" ]; then "$FW" stop || true; fi
}

ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; }

# Closes the ufw ports of the previous settings if they changed.
ufw_remove_old() {
    local old_udp old_tcp
    [ -r "$ENV_DST" ] || return 0
    ufw_active || return 0
    old_udp=$( . "$ENV_DST" 2>/dev/null; echo "${UDP_PORT:-}" )
    old_tcp=$( . "$ENV_DST" 2>/dev/null; echo "${TCP_PORT:-}" )
    if [ -n "$old_udp" ] && [ "$old_udp" != "$UDP_PORT" ]; then ufw delete allow "$old_udp/udp" >/dev/null || true; fi
    if [ -n "$old_tcp" ] && [ "$old_tcp" != "$TCP_PORT" ]; then ufw delete allow "$old_tcp/tcp" >/dev/null || true; fi
}

setup_firewall() {
    write_firewall_script
    cat > "$FW_UNIT" <<EOF
[Unit]
Description=NAT and forwarding rules for OpenVPN
After=network-online.target ufw.service docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$FW start
ExecStop=$FW stop

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable -q ovpn-firewall
    systemctl restart ovpn-firewall
    info "NAT and forwarding rules active (service: ovpn-firewall)."
    if ufw_active; then
        ufw allow "$UDP_PORT/udp" >/dev/null
        ufw allow "$TCP_PORT/tcp" >/dev/null
        info "ufw: allowed $UDP_PORT/udp and $TCP_PORT/tcp."
    else
        warn "ufw is not active. Make sure UDP $UDP_PORT and TCP $TCP_PORT are reachable."
    fi
}

start_services() {
    local s
    systemctl enable -q openvpn-server@udp openvpn-server@tcp
    systemctl restart openvpn-server@udp openvpn-server@tcp
    sleep 3
    for s in udp tcp; do
        if ! systemctl is-active -q "openvpn-server@$s"; then
            journalctl -u "openvpn-server@$s" -n 25 --no-pager || true
            die "openvpn-server@$s did not start. See the log above."
        fi
        info "openvpn-server@$s: active"
    done
}

install_helper() {
    tr -d '\r' < "$HELPER_SRC" > "$HELPER_DST"
    chmod 755 "$HELPER_DST"
    mkdir -p "$CLIENT_DIR"
    chmod 700 "$CLIENT_DIR"
    info "$HELPER_DST"
}

create_clients() {
    [ "${#FIRST_CLIENTS[@]}" -gt 0 ] || return 0
    "$HELPER_DST" add "${FIRST_CLIENTS[@]}"
}

summary() {
    cat <<EOF
OpenVPN is running next to PasarGuard.

  UDP server : port $UDP_PORT${UDP_EXTRA_PORTS:+ (also reachable on UDP $UDP_EXTRA_PORTS)}
  TCP server : port $TCP_PORT
  Entry IPs  : $PUBLIC_IP4${PUBLIC_IP6:+ and $PUBLIC_IP6}
  Settings   : $ENV_DST
  Log        : $LOG_FILE

If a Hetzner Cloud Firewall is attached to this server, open there
(sources 0.0.0.0/0 and ::/0):
  UDP: $UDP_PORT $UDP_EXTRA_PORTS
  TCP: $TCP_PORT

Next steps:
  ovpn-user add <name>     one profile per device, written to $CLIENT_DIR/
  ovpn-user status         who is connected
  ovpn-user help           all commands
  On your PC:  scp root@$PUBLIC_IP4:$CLIENT_DIR/<name>.ovpn .

PasarGuard ports still listening:
EOF
    ss -H -ltn | awk '{print $4}' | grep -E ':(443|2053|2083|8443|8000)$' | sort -u | sed 's/^/  /' || true
}

# --- main ------------------------------------------------------------------------

main() {
    parse_args "$@"
    [ "$(id -u)" -eq 0 ] || die "Run as root (sudo -i)."

    mkdir -p "$(dirname "$LOG_FILE")"
    exec > >(tee -a "$LOG_FILE") 2>&1
    echo "=== install-openvpn.sh, $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="

    step "Settings"
    find_env
    load_env
    validate_env
    info "Settings file: $ENV_SRC"

    step "Checks"
    check_system
    detect_network
    check_ports

    step "Installing packages"
    install_packages

    step "Certificates"
    setup_pki

    step "Server configs"
    mkdir -p "$CONF_DIR"
    firewall_down
    ufw_remove_old
    install_env
    write_conf udp udp6 "$UDP_PORT" tun0 "$NET4_UDP" "$NET6_UDP"
    write_conf tcp tcp6 "$TCP_PORT" tun1 "$NET4_TCP" "$NET6_TCP"

    step "Kernel settings"
    setup_sysctl

    step "Firewall and NAT"
    setup_firewall

    step "Starting OpenVPN"
    start_services

    step "Helper command"
    install_helper
    create_clients

    step "Done"
    summary
}

main "$@"
