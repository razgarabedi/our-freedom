#!/usr/bin/env bash
#
# install-amneziawg.sh - AmneziaWG next to PasarGuard (Ubuntu 24.04).
#
# Reads its settings from amneziawg.env and needs awg-user.sh in the same folder.
# To remove the setup again, use uninstall-amneziawg.sh.
# See howto-amneziawg.md. Run "bash install-amneziawg.sh --help" for the options.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE=/var/log/install-amneziawg.log

BASE=/etc/amnezia/amneziawg
ENV_DST=$BASE/awg.env
PARAMS_FILE=$BASE/params.env
IFACE=awg0
CONF=$BASE/$IFACE.conf
FW=$BASE/awg-firewall.sh
SYSCTL_FILE=/etc/sysctl.d/99-amneziawg.conf
HELPER_SRC=$SCRIPT_DIR/awg-user.sh
HELPER_DST=/usr/local/bin/awg-user
OVPN_ENV=/etc/openvpn/ovpn.env
RESOLVED_MARK="# --- resolved by install-amneziawg.sh"

ENV_SRC=""
FIRST_CLIENTS=()
NEW_PARAMS=0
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
Usage: bash install-amneziawg.sh [options]

  -e, --env FILE      settings file (default: amneziawg.env next to this script,
                      otherwise the installed $ENV_DST)
  -c, --client NAME   create a user after the install (can be repeated)
      --new-params    generate new obfuscation values. Every existing client config
                      stops working until you send out the new files
                      (awg-user export --all).
  -h, --help          show this text

Examples:
  bash install-amneziawg.sh -c pc1 -c phone1
  bash install-amneziawg.sh --env /root/amneziawg/amneziawg.env

Safe to run again: keys, users and obfuscation values are kept.
To remove AmneziaWG, use uninstall-amneziawg.sh.
EOF
}

# --- arguments and settings ----------------------------------------------------

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -e|--env)      [ $# -ge 2 ] || die "$1 needs a file name."; ENV_SRC=$2; shift 2 ;;
            -c|--client)   [ $# -ge 2 ] || die "$1 needs a name."; FIRST_CLIENTS+=("$2"); shift 2 ;;
            --new-params)  NEW_PARAMS=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "Unknown option '$1'. See --help." ;;
        esac
    done
}

find_env() {
    if [ -n "$ENV_SRC" ]; then
        [ -r "$ENV_SRC" ] || die "Settings file '$ENV_SRC' not found."
    elif [ -r "$SCRIPT_DIR/amneziawg.env" ]; then
        ENV_SRC=$SCRIPT_DIR/amneziawg.env
    elif [ -r "$ENV_DST" ]; then
        ENV_SRC=$ENV_DST
    else
        die "No settings file. Put amneziawg.env next to this script or use --env FILE."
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
    local v p seen=" "
    for v in LISTEN_PORT AWG_PROFILE TUNNEL_NET4 TUNNEL_NET6 MTU CLIENT_DNS KEEPALIVE CLIENT_DIR; do
        [ -n "${!v:-}" ] || die "$v is missing or empty in $ENV_SRC."
    done
    : "${PUBLIC_IP4:=}" "${PUBLIC_IP6:=}" "${EXTRA_PORTS:=}"

    is_port "$LISTEN_PORT" || die "LISTEN_PORT '$LISTEN_PORT' is not a port number."
    for p in $LISTEN_PORT $EXTRA_PORTS; do
        is_port "$p" || die "EXTRA_PORTS: '$p' is not a port number."
        [[ "$seen" != *" $p "* ]] || die "UDP port $p is listed twice (LISTEN_PORT / EXTRA_PORTS)."
        seen+="$p "
    done
    [[ "$AWG_PROFILE" == 1 || "$AWG_PROFILE" == 2 ]] || die "AWG_PROFILE must be \"1\" or \"2\"."
    [[ "$TUNNEL_NET4" =~ ^([0-9]{1,3}\.){2}[0-9]{1,3}$ ]] \
        || die "TUNNEL_NET4 must be the first three numbers of the network, e.g. \"10.66.66\"."
    [[ "$TUNNEL_NET6" =~ ^[0-9A-Fa-f:]+::$ ]] \
        || die "TUNNEL_NET6 must be an IPv6 prefix ending in \"::\", e.g. \"fd42:66:66::\"."
    [[ "$MTU" =~ ^[0-9]+$ ]] && [ "$MTU" -ge 1280 ] && [ "$MTU" -le 1420 ] \
        || die "MTU must be between 1280 and 1420."
    [[ "$KEEPALIVE" =~ ^[0-9]+$ ]] && [ "$KEEPALIVE" -le 65535 ] || die "KEEPALIVE must be a number of seconds."
    [[ "$CLIENT_DIR" == /* ]] || die "CLIENT_DIR must be an absolute path."
    if [ -n "$PUBLIC_IP4" ]; then is_ip4 "$PUBLIC_IP4" || die "PUBLIC_IP4 '$PUBLIC_IP4' is not an IPv4 address."; fi
    if [ -n "$PUBLIC_IP6" ] && [ "$PUBLIC_IP6" != none ]; then
        is_ip6 "$PUBLIC_IP6" || die "PUBLIC_IP6 '$PUBLIC_IP6' is not an IPv6 address."
    fi
    for v in "${FIRST_CLIENTS[@]+"${FIRST_CLIENTS[@]}"}"; do
        [[ "$v" =~ ^[A-Za-z0-9_-]{1,12}$ ]] || die "User name '$v': letters, digits, - and _ (at most 12)."
    done
}

# --- checks --------------------------------------------------------------------

check_system() {
    command -v apt-get >/dev/null   || die "This script is for Ubuntu."
    command -v systemctl >/dev/null || die "systemd is required."
    [ -f "$HELPER_SRC" ] || die "awg-user.sh must be in the same folder as this script ($SCRIPT_DIR)."
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        info "System: $(. /etc/os-release && echo "$PRETTY_NAME"), kernel $(uname -r)"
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
    info "IPv6      : ${PUBLIC_IP6:-none (no IPv6 configs)}"
    info "UDP port  : $LISTEN_PORT${EXTRA_PORTS:+, also $EXTRA_PORTS (redirected to it)}"
}

# The port our own running interface listens on, or empty.
own_port() {
    if command -v awg >/dev/null && ip link show "$IFACE" >/dev/null 2>&1; then
        awg show "$IFACE" listen-port 2>/dev/null || true
    fi
}

check_ports() {
    local p ours ovpn_ports="" op
    ours=$(own_port)
    for p in $LISTEN_PORT $EXTRA_PORTS; do
        if [ "$p" != "$ours" ] && ss -H -lun "sport = :$p" 2>/dev/null | grep -q .; then
            die "UDP port $p is used by another program. Change it in $ENV_SRC."
        fi
    done
    # OpenVPN's redirected ports are not "listening", so check its settings file too.
    if [ -r "$OVPN_ENV" ] && systemctl is-active -q openvpn-server@udp 2>/dev/null; then
        ovpn_ports=$( . "$OVPN_ENV" 2>/dev/null; echo "${UDP_PORT:-} ${UDP_EXTRA_PORTS:-}" )
        for p in $LISTEN_PORT $EXTRA_PORTS; do
            for op in $ovpn_ports; do
                [ "$p" != "$op" ] || die "UDP port $p is used by OpenVPN (see $OVPN_ENV). Change it in $ENV_SRC or remove OpenVPN first."
            done
        done
    fi
    info "UDP ports are free."
}

# --- install steps ---------------------------------------------------------------

# The module is built on this server (DKMS). Its package asks for source repositories.
enable_deb_src() {
    local f changed=0
    for f in /etc/apt/sources.list.d/*.sources; do
        [ -f "$f" ] || continue
        if grep -q '^Types: deb$' "$f"; then
            cp -n "$f" "$f.bak-amneziawg" 2>/dev/null || true
            sed -i 's/^Types: deb$/Types: deb deb-src/' "$f"
            changed=1
        fi
    done
    if [ -f /etc/apt/sources.list ] && grep -q '^# *deb-src ' /etc/apt/sources.list; then
        cp -n /etc/apt/sources.list /etc/apt/sources.list.bak-amneziawg 2>/dev/null || true
        sed -i 's/^# *deb-src /deb-src /' /etc/apt/sources.list
        changed=1
    fi
    if [ "$changed" = 1 ]; then info "Source repositories enabled (backup: *.bak-amneziawg)."; fi
}

install_packages() {
    local flavor
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq iptables qrencode >/dev/null

    if command -v awg >/dev/null && command -v awg-quick >/dev/null && modinfo amneziawg >/dev/null 2>&1; then
        info "AmneziaWG is already installed."
    else
        info "Installing the kernel module. It is compiled on this server, which takes a few minutes."
        apt-get install -y -qq software-properties-common python3-launchpadlib gnupg2 >/dev/null
        if ! apt-get install -y -qq "linux-headers-$(uname -r)" >/dev/null; then
            die "No kernel headers for the running kernel $(uname -r). Run 'apt -y full-upgrade', reboot, and start the installer again."
        fi
        # Keeps the headers in step with kernel updates, so the module is rebuilt after each one.
        flavor=$(uname -r); flavor=${flavor##*-}
        apt-get install -y -qq "linux-headers-$flavor" >/dev/null 2>&1 \
            || warn "Could not install linux-headers-$flavor. After a kernel update, install the new headers by hand."
        enable_deb_src
        add-apt-repository -y ppa:amnezia/ppa >/dev/null
        apt-get update -qq
        apt-get install -y -qq amneziawg >/dev/null
        if ! command -v awg >/dev/null; then apt-get install -y -qq amneziawg-tools >/dev/null; fi
    fi

    command -v awg >/dev/null       || die "The awg command is missing after the install."
    command -v awg-quick >/dev/null || die "The awg-quick command is missing after the install."
    if ! modprobe amneziawg 2>/dev/null; then
        dkms status 2>/dev/null || true
        die "The amneziawg kernel module does not load. If a kernel update is pending, reboot and run the installer again."
    fi
    info "$(awg --version 2>/dev/null | head -n1), module $(cat /sys/module/amneziawg/version 2>/dev/null || echo loaded)"
}

setup_keys() {
    mkdir -p "$BASE/clients"
    chmod 700 "$BASE" "$BASE/clients"
    if [ ! -f "$BASE/server.key" ]; then
        ( umask 077; awg genkey > "$BASE/server.key" )
        info "Server key created."
    else
        info "Server key exists, kept."
    fi
    awg pubkey < "$BASE/server.key" > "$BASE/server.pub"
    chmod 600 "$BASE/server.key"
}

rnd() { shuf -i "$1-$2" -n 1; }

# Random obfuscation values inside the ranges the AmneziaWG documentation gives.
setup_params() {
    local stored="" jc jmin jmax s1 s2 s3="" s4="" h
    if [ -f "$PARAMS_FILE" ]; then
        stored=$( . "$PARAMS_FILE" 2>/dev/null; echo "${AWG_PARAMS_PROFILE:-}" )
    fi
    if [ -f "$PARAMS_FILE" ] && [ "$NEW_PARAMS" = 0 ]; then
        [ "$stored" = "$AWG_PROFILE" ] || die "AWG_PROFILE is \"$AWG_PROFILE\" but the installed values are profile \"$stored\". Run again with --new-params (all client configs must then be sent out again)."
        info "Obfuscation values exist (profile $stored), kept."
        return 0
    fi

    jc=$(rnd 4 10)
    jmin=$(rnd 40 89)
    jmax=$(( jmin + $(rnd 50 250) ))
    s1=$(rnd 15 150)
    while :; do s2=$(rnd 15 150); if [ $(( s1 + 56 )) -ne "$s2" ]; then break; fi; done
    if [ "$AWG_PROFILE" = 2 ]; then
        while :; do s3=$(rnd 8 55); if [ "$s3" -ne $(( s2 + 28 )) ]; then break; fi; done
        while :; do s4=$(rnd 4 27); if [ "$s4" -ne 16 ]; then break; fi; done
    fi
    mapfile -t h < <(shuf -i 5-2147483647 -n 4)

    ( umask 077
      cat > "$PARAMS_FILE" <<EOF
# Obfuscation values, generated by install-amneziawg.sh on $(date -u +%Y-%m-%dT%H:%MZ).
# Server and every client config must use the same values. Don't edit by hand:
# use "bash install-amneziawg.sh --new-params" and then "awg-user export --all".
AWG_PARAMS_PROFILE="$AWG_PROFILE"
AWG_JC="$jc"
AWG_JMIN="$jmin"
AWG_JMAX="$jmax"
AWG_S1="$s1"
AWG_S2="$s2"
AWG_S3="$s3"
AWG_S4="$s4"
AWG_H1="${h[0]}"
AWG_H2="${h[1]}"
AWG_H3="${h[2]}"
AWG_H4="${h[3]}"
EOF
    )
    if [ "$NEW_PARAMS" = 1 ]; then
        warn "New obfuscation values. Existing client configs no longer work: run 'awg-user export --all' and send out the new files."
    else
        info "Obfuscation values created (profile $AWG_PROFILE)."
    fi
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
# Written by install-amneziawg.sh
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.$NIC.accept_ra=2
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
    sysctl -q --system
    info "IPv4 forwarding = $(sysctl -n net.ipv4.ip_forward), IPv6 forwarding = $(sysctl -n net.ipv6.conf.all.forwarding)"
}

write_firewall_script() {
    cat > "$FW" <<'EOF'
#!/usr/bin/env bash
# NAT and forwarding rules for AmneziaWG. Written by install-amneziawg.sh.
# Called by awg-quick (PostUp / PostDown). Usage: awg-firewall.sh start|stop
set -u
. /etc/amnezia/amneziawg/awg.env

EXTRA_UDP=$(echo ${EXTRA_PORTS:-} | tr ' ' ',')
NET4="$TUNNEL_NET4.0/24"
NET6="${TUNNEL_NET6}/64"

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
    rule "$1" iptables  nat POSTROUTING -s "$NET4" -o "$NIC" -j MASQUERADE
    rule "$1" iptables  filter FORWARD -s "$NET4" -o "$NIC" -j ACCEPT
    rule "$1" iptables  filter FORWARD -d "$NET4" -i "$NIC" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    rule "$1" ip6tables nat POSTROUTING -s "$NET6" -o "$NIC" -j MASQUERADE
    rule "$1" ip6tables filter FORWARD -s "$NET6" -o "$NIC" -j ACCEPT
    rule "$1" ip6tables filter FORWARD -d "$NET6" -i "$NIC" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    if [ -n "$EXTRA_UDP" ]; then
        rule "$1" iptables  nat PREROUTING -i "$NIC" -p udp -m multiport --dports "$EXTRA_UDP" -j REDIRECT --to-ports "$LISTEN_PORT"
        rule "$1" ip6tables nat PREROUTING -i "$NIC" -p udp -m multiport --dports "$EXTRA_UDP" -j REDIRECT --to-ports "$LISTEN_PORT"
    fi
}

case "${1:-}" in
    start) apply add ;;
    stop)  apply del ;;
    *) echo "usage: $0 start|stop"; exit 1 ;;
esac
exit 0
EOF
    chmod 755 "$FW"
}

ufw_active() { command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; }

# Stops the interface with the OLD settings, so its firewall rules are removed
# before the settings file changes.
stop_old() {
    local old_port
    if systemctl is-active -q "awg-quick@$IFACE" 2>/dev/null; then
        systemctl stop "awg-quick@$IFACE" || true
    fi
    if [ -r "$ENV_DST" ] && ufw_active; then
        old_port=$( . "$ENV_DST" 2>/dev/null; echo "${LISTEN_PORT:-}" )
        if [ -n "$old_port" ] && [ "$old_port" != "$LISTEN_PORT" ]; then
            ufw delete allow "$old_port/udp" >/dev/null 2>&1 || true
        fi
    fi
}

install_helper() {
    tr -d '\r' < "$HELPER_SRC" > "$HELPER_DST"
    chmod 755 "$HELPER_DST"
    mkdir -p "$CLIENT_DIR"
    chmod 700 "$CLIENT_DIR"
    info "$HELPER_DST"
}

start_service() {
    "$HELPER_DST" sync >/dev/null
    info "$CONF"
    if ufw_active; then
        ufw allow "$LISTEN_PORT/udp" >/dev/null
        info "ufw: allowed $LISTEN_PORT/udp."
    else
        warn "ufw is not active. Make sure UDP $LISTEN_PORT is reachable."
    fi
    systemctl enable -q "awg-quick@$IFACE"
    if ! systemctl restart "awg-quick@$IFACE"; then
        journalctl -u "awg-quick@$IFACE" -n 25 --no-pager || true
        if [ "$AWG_PROFILE" = 2 ]; then
            die "AmneziaWG did not start. If the log above complains about S3 or S4, the installed module is older than 2.0: set AWG_PROFILE=\"1\" in $ENV_SRC and run again with --new-params."
        fi
        die "AmneziaWG did not start. See the log above."
    fi
    sleep 1
    ip link show "$IFACE" >/dev/null 2>&1 || die "Interface $IFACE is not up."
    info "awg-quick@$IFACE: active, listening on UDP $(awg show "$IFACE" listen-port)"
}

create_clients() {
    if [ "${#FIRST_CLIENTS[@]}" -gt 0 ]; then
        "$HELPER_DST" add "${FIRST_CLIENTS[@]}"
    fi
    # Keeps the files of existing users in step with changed settings.
    if [ -n "$(find "$BASE/clients" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)" ]; then
        "$HELPER_DST" export --all >/dev/null
        info "Config files of all users rewritten in $CLIENT_DIR."
    fi
}

summary() {
    cat <<EOF
AmneziaWG is running next to PasarGuard.

  UDP port   : $LISTEN_PORT${EXTRA_PORTS:+ (also reachable on UDP $EXTRA_PORTS)}
  Entry IPs  : $PUBLIC_IP4${PUBLIC_IP6:+ and $PUBLIC_IP6}
  Profile    : $AWG_PROFILE
  Settings   : $ENV_DST
  Log        : $LOG_FILE

If a Hetzner Cloud Firewall is attached to this server, open there
(sources 0.0.0.0/0 and ::/0):
  UDP: $LISTEN_PORT $EXTRA_PORTS

Next steps:
  awg-user add <name>      one user per device; writes <name>-v4.conf and <name>-v6.conf
  awg-user qr <name> v6    show a config as QR code for the phone app
  awg-user status          who is connected
  On your PC:  scp "root@$PUBLIC_IP4:$CLIENT_DIR/<name>-*.conf" .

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
    echo "=== install-amneziawg.sh, $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="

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

    step "Keys and obfuscation values"
    setup_keys
    setup_params

    step "Settings and firewall script"
    stop_old
    install_env
    write_firewall_script
    info "$FW"

    step "Kernel settings"
    setup_sysctl

    step "Starting AmneziaWG"
    install_helper
    start_service

    step "Users"
    create_clients

    step "Done"
    summary
}

main "$@"
