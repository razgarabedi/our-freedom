#!/usr/bin/env bash
#
# setup-v2.sh - one script for all machines of the PasarGuard setup (Ubuntu 22.04 / 24.04).
#
#   Role 1  OUTSIDE server : panel, users and the exit to the internet. Phones reach it through
#                            CDNs (Cloudflare, optionally Fastly), so Iran does not see its IP.
#   Role 2  IRAN bridge    : a small VPS inside Iran that only relays connections to the outside
#                            server (HAProxy). Needed for full shutdowns. Holds no keys and no users.
#   Role 3  FRONT server   : a small VPS abroad that only relays Reality connections to the outside server.
#                            Iran sees only its address. If that gets blocked, you replace just this VPS.
#
# The script asks before every step, explains each option (what it is, when it helps, what it
# costs) and says which choice fits which situation. It does everything it can from the shell,
# including the dashboard steps through the panel's API. Where it cannot (browser-only steps, or
# when an API call fails) it prints a YOUR TURN box and waits for Enter.
#
# Safe to run again: answers are saved in /etc/pasarguard-v2.env and offered as defaults.
# An older /etc/pasarguard-mode.env (from setup-pasarguard-mode.sh) is read for defaults too.
#
#   bash setup-v2.sh              run everything, step by step. If an installation is already on the
#                                 machine, it first asks: keep and update it, or delete it and start fresh
#
# Failover: network calls are retried. If a step still fails, the script asks: try again, skip, or stop.
# A stopped run continues at the same step next time.
#
#   bash setup-v2.sh --guide      only print "which option for which situation" and "connected, but no data"
#   bash setup-v2.sh --reality    add Reality through a front server (or directly), change it, or switch it off
#   bash setup-v2.sh --chain      add an Iranian server as a second way in: Iran → small relay abroad → this server
#   bash setup-v2.sh --hide       switch off the roads that show the server IP (Reality, No-TLS), in one go
#   bash setup-v2.sh --new-ip     the server got a new IPv4 or IPv6 address: change it everywhere
#   bash setup-v2.sh --only ech   entries that hide your domain name from the filter (ECH), on or off
#   bash setup-v2.sh --selftest   test the script's JSON logic on dummy data (changes nothing)
#   bash setup-v2.sh --list       list the step names
#   bash setup-v2.sh --only NAME  run one step again (outside role), e.g. --only hosts
#   bash setup-v2.sh --reset      forget the saved answers
#
# See howto.md in this folder.

set -Eeuo pipefail

# --- fixed values (override with environment variables if you really need to) --------------------

VERSION="2026-12-28 (8)"                          # shown at the start, so an old copy on a server is easy to spot
XHTTP_PORT=${XHTTP_PORT:-443}                    # VLESS XHTTP+TLS, through Cloudflare/Fastly/bridge
WS_PORT=${WS_PORT:-2053}                         # VLESS WS+TLS, through Cloudflare (old apps)
PANEL_PORT=${PANEL_PORT:-2096}                   # panel + subscription, through Cloudflare
REALITY_PORT=${REALITY_PORT:-8443}               # optional direct Reality
ECH_PORT=${ECH_PORT:-2083}                       # hands out the ECH key, through Cloudflare
BRIDGE_REALITY_PORT=${BRIDGE_REALITY_PORT:-2087} # Reality inbound that only the Iranian bridge may reach
FRONT_REALITY_PORT=${FRONT_REALITY_PORT:-2088}   # Reality inbound that only the front server may reach
CLEAN_IP_CANDIDATES=${CLEAN_IP_CANDIDATES:-"216.24.57.1 216.24.57.9"}

# Data test: files to download through each road. The first one that this server can load itself is used.
PROBE_URLS=${PROBE_URLS:-"https://speed.cloudflare.com/__down?bytes=1000000 http://archive.ubuntu.com/ubuntu/dists/noble/Release"}

# Inbounds this script creates. One of them that is not in the new config belongs to a road that is switched off.
MANAGED_TAGS='["VLESS_XHTTP_TLS","VLESS_WS_TLS","VLESS_REALITY","VLESS_REALITY_IR","VLESS_REALITY_FRONT","VLESS_ENC_HTTP"]'

STATE=/etc/pasarguard-v2.env
OLD_STATE=/etc/pasarguard-mode.env
OUT_DIR=/root/pasarguard-v2
BACKUP_DIR=${BACKUP_DIR:-/root}                # where "delete and start fresh" saves its copy
PANEL_DIR=/opt/pasarguard
PANEL_DATA=/var/lib/pasarguard
NODE_DIR=/opt/pg-node
NODE_DATA=/var/lib/pg-node
PANEL_ENV=/opt/pasarguard/.env
NODE_ENV=/opt/pg-node/.env
NODE_CERT=/var/lib/pg-node/certs/ssl_cert.pem
CERT_DIR=/var/lib/pasarguard/certs/xray
ACME=/root/.acme.sh/acme.sh
CF_API=https://api.cloudflare.com/client/v4
FASTLY_API=${FASTLY_API:-https://api.fastly.com}
FASTLY_ALT_IP=${FASTLY_ALT_IP:-199.232.239.161}   # a second shared Fastly address (the working subscription uses it)
FASTLY_SHARED_IP=${FASTLY_SHARED_IP:-151.101.2.79} # shared Fastly address, the same everywhere (not only near this server)
FASTLY_FRONT=${FASTLY_FRONT:-deb.debian.org}      # visible name: hosted at Fastly, full speed from Iran (MCI, 2026-12-27)
FASTLY_WAIT=${FASTLY_WAIT:-15}                    # seconds between two tests of a new Fastly service
NET_WAIT=${NET_WAIT:-2}                          # seconds between two looks at the network after a change
NETPLAN_DIR=${NETPLAN_DIR:-/etc/netplan}
FW_HELPER=/usr/local/sbin/pg-edge-firewall
FW_CONF=/etc/pg-edge-firewall.conf
FW_CRON=/etc/cron.weekly/pg-edge-firewall
RESTART_HELPER=/usr/local/sbin/pg-panel-restart
ECH_HELPER=/usr/local/sbin/pg-ech-key
ECH_UNIT=/etc/systemd/system/pg-ech-key.service
HAPROXY_CFG=/etc/haproxy/haproxy.cfg
TTY=/dev/tty

OUTSIDE_STEPS=(packages questions panel cloudflare certificate panelenv firewall owner node keys
               core group hosts subscription cleanips ech fastly verify datatest dnscleanup summary)

# saved answers
SAVED_VARS=(ROLE SCENARIO CDN_FQDN SUB_FQDN IPV4 IPV6 OLD_IPS SSH_PORT DASH_PATH WS_PATH XHTTP_PATH GROUP_NAME
            ADMIN_USER OPT_REALITY OPT_NOTLS OPT_FASTLY OPT_JSON R_TARGET R_PRIV R_SID
            NOTLS_PORT NOTLS_HOST ENC_DEC ENC_ENC
            BRIDGE_IPS BR_TARGET IR_REALITY_PORT IR_TLS_FQDN IR_TLS_PORT IR_SUB_FQDN IR_SUB_PORT
            FASTLY_HOST FASTLY_SNI FASTLY_ADDRS FASTLY_PLAIN CLEAN_IPS OPT_ECH ECH_PATH
            FRONT_IPS FRONT_PORT FRONT_TARGET CHAIN_RELAY CHAIN_IPS VIA_RELAY OUTSIDE_IP RELAYS DONE_STEP SELF_SIGNED)
OLD_IPS=""              # earlier addresses of this server, space separated (written by --new-ip)
ROLE="" SCENARIO="" CDN_FQDN="" SUB_FQDN="" IPV4="" IPV6="" SSH_PORT="" DASH_PATH="" WS_PATH=""
XHTTP_PATH="" GROUP_NAME="" ADMIN_USER="" OPT_REALITY="" OPT_NOTLS="" OPT_FASTLY="" OPT_JSON=""
R_TARGET="" R_PRIV="" R_SID="" NOTLS_PORT="" NOTLS_HOST="" ENC_DEC="" ENC_ENC=""
BRIDGE_IPS="" BR_TARGET="" IR_REALITY_PORT="" IR_TLS_FQDN="" IR_TLS_PORT="" IR_SUB_FQDN=""
IR_SUB_PORT="" FASTLY_HOST="" FASTLY_SNI="" FASTLY_ADDRS="" FASTLY_PLAIN="" CLEAN_IPS=""
OPT_ECH="" ECH_PATH="" FRONT_IPS="" FRONT_PORT="" FRONT_TARGET=""
CHAIN_RELAY="" CHAIN_IPS="" VIA_RELAY=""     # --chain: relay server abroad, Iranian server(s); VIA_RELAY is for role 2
OUTSIDE_IP="" RELAYS="" DONE_STEP="" SELF_SIGNED=""

# names used by the old script's state file (only read for defaults)
MODE="" DOMAIN="" CDN_NAME="" SUB_NAME="" R1_TARGET=""

# runtime only
CF_TOKEN="" FRONT_AS="" NODE_CTR="" NEW_PANEL=0 NEW_NODE=0 CF_MANUAL=() HIDDEN=y
API_BASE="" API_TOKEN="" API_OFF=0 API_BODY="" API_CODE="" TMPD=""
FASTLY_TOKEN="" FST_BODY="" FST_CODE=""
PROBE_VALID="" PROBE_CHAIN="" PROBE_PIN="" PROBE_NAME="" PROBE_H2=""
PROBE_HTTP="" PROBE_BYTES="" PROBE_TIME="" PROBE_LOG=""
IN_STEP=0

# --- output ---------------------------------------------------------------------------------------

STEP_NO=0
step() { STEP_NO=$((STEP_NO + 1)); printf '\n\033[1;32m==> Step %s: %s\033[0m\n' "$STEP_NO" "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m    WARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

on_error() {
    [[ $- == *e* ]] || return 0     # inside a "set +e" block a failure is expected and handled there
    printf '\033[1;31mERROR: a command failed at line %s (command: %s).\033[0m\n' "$1" "$2" >&2
    if [[ $IN_STEP -eq 0 ]]; then
        printf 'Your answers so far are saved in %s. Fix the problem and run the script again,\n' "$STATE" >&2
        printf 'or repeat a single step with: bash %s --only <step>   (names: --list)\n' "$0" >&2
    fi
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
cleanup() {
    if [[ -n $TMPD && -d $TMPD ]]; then rm -rf "$TMPD"; fi
    if [[ -n ${CARRY-} && -f ${CARRY-} ]]; then rm -f "$CARRY"; fi
}
trap cleanup EXIT

# A box with things the user must do by hand. Each argument is one line.
todo() {
    printf '\n\033[1;36m    ┌─ YOUR TURN ────────────────────────────────────────────────────────────\033[0m\n'
    local l
    for l in "$@"; do printf '\033[1;36m    │\033[0m %s\n' "$l"; done
    printf '\033[1;36m    └────────────────────────────────────────────────────────────────────────\033[0m\n'
}

# A box that explains an option before the question. First argument is the title.
explain() {
    printf '\n\033[1;35m    ┌─ %s\033[0m\n' "$1"
    shift
    local l
    for l in "$@"; do printf '\033[1;35m    │\033[0m %s\n' "$l"; done
    printf '\033[1;35m    └─\033[0m\n'
}

wait_user() {
    local ans
    printf '\033[1;36m    >>> Press Enter when this is done (or type q to stop here): \033[0m'
    read -r ans <"$TTY" || true
    if [[ ${ans,,} == q ]]; then
        save_state
        info "Stopped. Run the script again to continue. Your answers are saved in $STATE."
        exit 0
    fi
}

# ask VAR "question" [default]     (typing a single - gives an empty answer)
ask() {
    local __var=$1 q=$2 def=${3-} ans
    if [[ -n $def ]]; then
        read -r -p "    $q [$def]: " ans <"$TTY" || true
    else
        read -r -p "    $q: " ans <"$TTY" || true
    fi
    ans=${ans:-$def}
    [[ $ans == - ]] && ans=""
    printf -v "$__var" '%s' "$ans"
}

# ask_yn "question" [y|n]  -> exit code 0 for yes
ask_yn() {
    local q=$1 def=${2:-y} ans hint
    [[ $def == y ]] && hint="Y/n" || hint="y/N"
    while true; do
        read -r -p "    $q [$hint]: " ans <"$TTY" || true
        ans=${ans:-$def}
        case ${ans,,} in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
        esac
    done
}

# ask_opt VAR "question" default(y|n)  -> VAR becomes y or n
ask_opt() {
    if ask_yn "$2" "$3"; then printf -v "$1" y; else printf -v "$1" n; fi
}

# ask_visible VAR "question"   for roads that show the server IP. The default is always no, and yes must
# be confirmed: two servers were lost this way.
ask_visible() {
    if [[ ${!1:-n} == y ]]; then warn "This road is switched ON at the moment. Press Enter to switch it off."; fi
    ask_opt "$1" "$2" n
    [[ ${!1} == y ]] || return 0
    warn "Every phone will contact this server's IP directly, and the IP is in every subscription."
    info "Both servers we ran like that were blocked from Iran: one after about two weeks (Reality),"
    info "one after about one week (No-TLS). Only say yes on a server you can afford to lose."
    ask_yn "Show this server's IP anyway?" n || printf -v "$1" n
}

ask_secret() {
    local __var=$1 q=$2 ans
    read -r -s -p "    $q: " ans <"$TTY" || true
    echo
    printf -v "$__var" '%s' "$ans"
}

save_state() {
    local v
    (
        umask 077
        for v in "${SAVED_VARS[@]}"; do
            printf '%s=%q\n' "$v" "${!v-}"
        done >"$STATE"
    )
}

load_state() {
    if [[ -f $STATE ]]; then
        # shellcheck disable=SC1090
        . "$STATE"
        return 0
    fi
    if [[ -f $OLD_STATE ]]; then
        # shellcheck disable=SC1090
        . "$OLD_STATE"
        if [[ -n $DOMAIN ]]; then
            CDN_FQDN="${CDN_NAME:-cdn}.$DOMAIN"
            SUB_FQDN="${SUB_NAME:-sub}.$DOMAIN"
        fi
        R_TARGET=$R1_TARGET
        if [[ $MODE == speed ]]; then OPT_REALITY=y; else OPT_REALITY=n; fi
        ROLE=outside
        info "Found answers from the old script ($OLD_STATE). They are offered as defaults."
    fi
    return 0
}

derive() {
    if [[ $OPT_REALITY == y || $OPT_NOTLS == y ]]; then HIDDEN=n; else HIDDEN=y; fi
}

usage() {
    cat <<EOF
Usage: bash setup-v2.sh [option]

Sets up the OUTSIDE server (panel + Xray behind CDNs), or a relay: the IRAN bridge or a FRONT server abroad.
Asks for everything it needs, explains every option, and waits at each step you must do by hand.

  (no option)   run all steps. If PasarGuard (or, on the bridge, a relay) is already installed,
                the script first asks: keep and update it, delete it and start fresh, or stop
  --guide       print which option helps in which situation, and what to do when phones connect
                but get no data, then exit
  --reality     add Reality: through a small front server (this server stays hidden) or directly.
                Also changes the front server's address after a block, or switches Reality off
  --chain       add, change or remove the way through an Iranian server and a small relay server
                abroad. Needs Reality through a front server (--reality) first
  --hide        switch off the roads that show the server IP (Reality, No-TLS): closes their ports
                and removes their inbounds and entries. Uses the saved answers
  --new-ip      use this after the server got a new IPv4 or IPv6 address (for example at Hetzner):
                asks for the new address and changes it in Cloudflare, the panel, Fastly and here
  --selftest    test the script's JSON logic on dummy data (needs jq; changes nothing)
  --list        list the step names of the outside role
  --only NAME   run one step of the outside role again (uses the saved answers)
  --reset       forget the saved answers in $STATE and ask everything again
  -h, --help    show this text

If a step fails, the script does not end: it asks whether to try the step again, skip it, or
stop. After a stop, run it again and it offers to continue at that step.

Outside ports: XHTTP $XHTTP_PORT, WS $WS_PORT, panel/subscription $PANEL_PORT, ECH key $ECH_PORT,
direct Reality $REALITY_PORT (optional), bridge-only Reality $BRIDGE_REALITY_PORT (setup B),
front-only Reality $FRONT_REALITY_PORT.
Files written: $STATE, $OUT_DIR/, $FW_HELPER, $FW_CONF, $FW_CRON, $RESTART_HELPER,
$ECH_HELPER, $ECH_UNIT
EOF
}

print_guide() {
    cat <<'EOF'

    Which option helps in which situation
    ──────────────────────────────────────────────────────────────────────────────────────────────
    Situation                                        What to use
    ──────────────────────────────────────────────────────────────────────────────────────────────
    Filtered internet, server must not get blocked   Cloudflare entries (always set up). Hides the IP.
    Cloudflare is slow or throttled on mobile data   Clean Cloudflare IPs first, then the Fastly entry.
    Phones connect, but no data flows                ECH entries first. See the list below.
    Your domain name gets blocked (SNI filter)       ECH entries, then the Fastly entry (your domain is
                                                     not visible in both). Or a new domain for the CDN
                                                     name, which can be blocked again.
    TLS itself is disturbed (handshakes fail)        No-TLS entry, only on a second, disposable server.
    Cloudflare is slowed down, or you want speed     Reality through a front server (--reality). Only the
                                                     front server's address can get blocked.
    Full shutdown (only Iranian sites still open)    Iranian bridge (setup B). Nothing else works then.
    ──────────────────────────────────────────────────────────────────────────────────────────────
    Rule of thumb: more different roads = fewer outages. Add roads one by one and test each in Iran.
    Never use a road that shows the server IP (direct Reality, No-TLS) on the server that must stay hidden.
    Both servers we ran like that were blocked: after about two weeks (Reality), one week (No-TLS).
    The CDN roads keep working after an IP block, because the CDN reaches the server from outside Iran.
    Hiding the IP does not hide the domain name. The filter can block that too, and then a new server
    does not help: only a road that does not show the name (ECH, Fastly, bridge) or a new domain does.
EOF
    print_nodata
}

# Shared by --guide and the data test
print_nodata() {
    local cdn=${CDN_FQDN:-<your CDN name>} sub=${SUB_FQDN:-<your subscription name>}
    cat <<EOF

    Phones connect (ping is fine, the app says "connected"), but nothing loads
    ──────────────────────────────────────────────────────────────────────────────────────────────
    "Connected" only means that the app runs. A ping only proves that a few bytes get through.
    Two usual causes. All entries that show your CDN name (CDN XHTTP, CDN WS, CDN alt) fail together:
      • The filter reads your CDN name in the connection (SNI) and then cuts it.
      • The filter slows down Cloudflare as a whole. MahsaNet reported for November 2026: on every
        Iranian network each stream through Cloudflare stalled after some data.

    1) Here:                   bash setup-v2.sh --only datatest
         A ☁️ entry fails here too → the fault is on this side. Fix that first.
         All ☁️ entries carry data → the fault is between the phone and the CDN. Go on with 2.
    2) In Iran, VPN off:       nslookup $cdn
         An address that starts with 10.10.34. → the name is blocked.
    3) In Iran, VPN off, open  https://$cdn/
         Error 404 or an empty page → the name is not blocked. Update the app and the subscription.
         It loads forever, or "connection reset" → the name is blocked, if other foreign sites load.
    4) In Iran, VPN off, open  https://$sub:$PANEL_PORT/
         No answer → the subscription name is blocked too. Apps cannot update, so send each person
         the new entries or a new link by messenger.
    5) In Iran, VPN off, open  https://speed.cloudflare.com/__down?bytes=10000
                        then   https://speed.cloudflare.com/__down?bytes=1000000
         The small file arrives, the big one stops → Cloudflare as a whole is slowed down there.
    6) In Iran, VPN off, open  https://cloudflare-ech.com/cdn-cgi/trace
         A few lines of text → the name that the ECH entries show is not blocked.

    A new server or another Cloudflare address does not help in both cases. In this order:
      a) ECH entries: the filter sees cloudflare-ech.com, not your name.  bash setup-v2.sh --only ech
      b) Fastly entry: another CDN, and a harmless name.               bash setup-v2.sh --only fastly
         On MCI a Fastly website ran at full speed while Cloudflare stopped after 20 KB (December 2026).
      c) New CDN name in a NEW domain, not only a new subdomain. Quick, but it can be blocked again:
         one user in Iran reported less than 24 hours. Run the script from the first step for this.
         It does not help when Cloudflare as a whole is slowed down.
      d) Reality through a small front server abroad: no CDN at all, and this server stays hidden.
         bash setup-v2.sh --reality
      e) Iranian bridge (setup B).
EOF
}

# --- small helpers ----------------------------------------------------------------------------------

get_env() {  # get_env FILE KEY  -> value without quotes
    [[ -f $1 ]] || return 0
    sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" "$1" | tail -n1
}

set_env() {  # set_env FILE KEY VALUE [raw]  (raw = no quotes, for numbers)
    local f=$1 k=$2 v=$3 raw=${4-}
    sed -i "/^[#[:space:]]*${k}[[:space:]]*=/d" "$f"
    if [[ $raw == raw ]]; then
        printf '%s = %s\n' "$k" "$v" >>"$f"
    else
        printf '%s = "%s"\n' "$k" "$v" >>"$f"
    fi
}

find_node_ctr() {
    NODE_CTR=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -m1 -i 'node' || true)
}

randhex() { openssl rand -hex "$1"; }

# http_why URL [extra curl args...]   one line: curl's own reason why there was no HTTP answer
http_why() {
    local url=$1 msg
    shift
    msg=$(curl -sS -o /dev/null --max-time 15 "$@" "$url" 2>&1 || true)
    msg=${msg%%$'\n'*}
    printf '%s' "${msg:-curl gave no reason}"
}
tmpd() { if [[ -z $TMPD ]]; then TMPD=$(mktemp -d); fi; }

valid_fqdn()  { [[ $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; }
valid_ipv4()  { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }
valid_ipv6()  {
    local a=$1 c=${1//[^:]/}
    [[ $a =~ ^[0-9a-f:]{3,39}$ && $a != *:::* && $a != *::*::* && ! $a =~ [0-9a-f]{5} ]] || return 1
    [[ $a != :[!:]* && $a != *[!:]: ]] || return 1
    if [[ $a == *::* ]]; then ((${#c} >= 2 && ${#c} <= 7)); else ((${#c} == 7)); fi
}
norm_ipv6()   {  # Hetzner shows a whole network, e.g. 2001:db8:1:2::/64. The server itself is ::1 in it.
    local a=${1,,}
    a=${a//[[:space:]]/}; a=${a%%/*}
    if [[ $a == *:: ]]; then a+=1; fi
    printf '%s' "$a"
}
own_ip4()     { ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1 || true; }
own_ip6()     { ip -6 route get 2606:4700:4700::1111 2>/dev/null | sed -n 's/.* src \([0-9a-fA-F:]*\).*/\1/p' | head -n1 || true; }
has_ip()      { ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$1"; }
valid_port()  { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
parent_domain() { printf '%s' "${1#*.}"; }

http_code() {  # http_code URL [extra curl args...] -> HTTP status (000 = no answer)
    local url=$1
    shift
    curl -s -o /dev/null --max-time 15 -w '%{http_code}' "$@" "$url" || true
}

# Path for testing the XHTTP inbound. Xray only accepts the path with a slash behind it. A plain request
# there gets 400 (the client padding is missing), any other path gets 404. So 400 proves the right path.
xhttp_test_path() { printf '%s/' "${XHTTP_PATH%/}"; }

tcp_open() {  # tcp_open HOST PORT -> 0 if a TCP connection opens within 6 s
    timeout 6 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

resolve4() {  # first IPv4 of a name (or the IP itself)
    if valid_ipv4 "$1"; then printf '%s' "$1"; return 0; fi
    getent ahostsv4 "$1" 2>/dev/null | awk '{print $1; exit}'
}

# --- Cloudflare API -----------------------------------------------------------------------------------

cf() {  # cf METHOD PATH [JSON]
    local args=(-sS --max-time 30 -X "$1" "$CF_API$2" -H "Authorization: Bearer $CF_TOKEN")
    if [[ $1 == GET ]]; then args+=(--retry 3 --retry-delay 2 --retry-connrefused); fi
    [[ -n ${3-} ]] && args+=(-H "Content-Type: application/json" --data "$3")
    curl "${args[@]}" || echo '{"success":false,"errors":[{"message":"network error"}]}'
}
cf_ok()  { jq -e '.success == true' >/dev/null 2>&1 <<<"$1"; }
cf_err() { jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null <<<"$1"; }

need_cf() {
    [[ -n $CF_TOKEN ]] && return 0
    if [[ -n ${CF_Token:-} ]]; then
        CF_TOKEN=$CF_Token
        info "Using the Cloudflare token from the CF_Token environment variable."
    else
        # acme.sh keeps the token for the certificate renewals, so it does not have to be pasted again
        local stored
        stored=$(sed -n "s/^SAVED_CF_Token='\([A-Za-z0-9_-]*\)'$/\1/p" "${ACME%/*}/account.conf" 2>/dev/null | tail -n1 || true)
        if [[ -n $stored ]] && cf_ok "$(CF_TOKEN=$stored cf GET "/user/tokens/verify")"; then
            info "The Cloudflare token you gave for the certificate is stored on this server (acme.sh needs it) and works."
            if ask_yn "Use it now?" y; then CF_TOKEN=$stored; return 0; fi
        fi
        todo "Create a Cloudflare API token (or reuse the one you already have):" \
             "  Cloudflare → My Profile → API Tokens → Create Token → template \"Edit zone DNS\"" \
             "  Zone Resources: Include → Specific zone → the zone(s) of your names → Create Token." \
             "  If the CDN name and the subscription name are in two different domains, the token" \
             "  must include both zones." \
             "  Optional, so the script can also set SSL mode and WebSockets for you:" \
             "  add the permission  Zone → Zone Settings → Edit." \
             "Copy the token. You paste it below (it is not shown and not saved by this script;" \
             "acme.sh stores it for certificate renewals)."
        while [[ -z $CF_TOKEN ]]; do ask_secret CF_TOKEN "Paste the Cloudflare API token"; done
    fi
    local res
    res=$(cf GET "/user/tokens/verify")
    cf_ok "$res" || die "Cloudflare rejected the token: $(cf_err "$res")"
    ok "Cloudflare token works"
}

zone_id_of() {  # zone_id_of FQDN -> zone id of the Cloudflare zone that holds this name
    local cand=$1 res id
    while [[ $cand == *.* ]]; do
        res=$(cf GET "/zones?name=$cand")
        id=$(jq -r '.result[0].id // empty' <<<"$res" 2>/dev/null || true)
        if [[ -n $id ]]; then
            printf '%s' "$id"
            return 0
        fi
        cand=${cand#*.}
    done
    return 1
}

cf_upsert() {  # cf_upsert TYPE FQDN CONTENT true|false
    local type=$1 name=$2 content=$3 proxied=$4 res id count body zid
    zid=$(zone_id_of "$name") || die "Cloudflare: no zone found for $name with this token (is the domain in this account?)"
    res=$(cf GET "/zones/$zid/dns_records?type=$type&name=$name")
    cf_ok "$res" || die "Cloudflare: cannot read DNS records: $(cf_err "$res")"
    count=$(jq '.result | length' <<<"$res")
    id=$(jq -r '.result[0].id // empty' <<<"$res")
    if [[ $count -gt 1 ]]; then
        warn "$name has $count $type records. Only the first is changed. Delete the others in Cloudflare."
    fi
    body=$(jq -nc --arg t "$type" --arg n "$name" --arg c "$content" --argjson p "$proxied" \
        '{type:$t, name:$n, content:$c, proxied:$p, ttl:1}')
    if [[ -n $id ]]; then
        res=$(cf PUT "/zones/$zid/dns_records/$id" "$body")
    else
        res=$(cf POST "/zones/$zid/dns_records" "$body")
    fi
    cf_ok "$res" || die "Cloudflare: cannot save $type $name: $(cf_err "$res")"
    if [[ $proxied == true ]]; then
        ok "DNS $type $name → $content (Proxied, orange cloud)"
    else
        ok "DNS $type $name → $content (DNS only, grey cloud)"
    fi
}

cf_setting() {  # cf_setting ZONE_ID ID VALUE "label for manual fallback"
    local res
    res=$(cf PATCH "/zones/$1/settings/$2" "{\"value\":\"$3\"}")
    if cf_ok "$res"; then
        ok "Cloudflare setting $2 = $3"
    else
        warn "Could not set $2 through the API (the DNS token may not allow it): $(cf_err "$res")"
        CF_MANUAL+=("$4")
    fi
}

# --- failover helpers ------------------------------------------------------------------------------

# retry TRIES SECONDS command...   runs the command again after a pause until it works
retry() {
    local n=$1 d=$2 i=1
    shift 2
    while true; do
        if "$@"; then return 0; fi
        if ((i >= n)); then return 1; fi
        warn "'$1 ${2-}' failed (try $i of $n). Trying again in $d seconds."
        sleep "$d"
        i=$((i + 1))
    done
}

# fetch URL   prints a shell script from the internet. Tries 4 times and refuses anything that is not
# a script (an error page, an empty answer), so a failed download can never be run by mistake.
fetch() {
    local t src=""
    for t in 1 2 3 4; do
        src=$(curl -fsSL --max-time 90 "$1" 2>/dev/null || true)
        if [[ ${src:0:2} == '#!' ]]; then
            printf '%s' "$src"
            return 0
        fi
        if ((t < 4)); then sleep $((t * 4)); fi
    done
    return 1
}

# cert_ok FILE NAME...   0 if the certificate is valid for 14+ days and covers every name
cert_ok() {
    local f=$1 h
    shift
    [[ -s $f ]] || return 1
    openssl x509 -in "$f" -noout -checkend 1209600 >/dev/null 2>&1 || return 1
    for h in "$@"; do
        openssl x509 -in "$f" -noout -checkhost "$h" 2>/dev/null | grep -q 'does match' || return 1
    done
    return 0
}

# cert_self_signed FILE   0 if issuer and subject are the same (our emergency certificate)
cert_self_signed() {
    local i s
    i=$(openssl x509 -in "$1" -noout -issuer 2>/dev/null | sed 's/^issuer= *//' || true)
    s=$(openssl x509 -in "$1" -noout -subject 2>/dev/null | sed 's/^subject= *//' || true)
    if [[ -n $i && $i == "$s" ]]; then return 0; fi
    return 1
}

# --- PasarGuard panel API -------------------------------------------------------------------------------
# Checked against the panel source (app/routers/*.py). Every caller has a manual fallback.

api() {  # api METHOD PATH [JSON | @file]  -> sets API_BODY and API_CODE; exit code 0 for 2xx
    local m=$1 p=$2 body=${3-} out
    local args=(-sk --max-time 90 -X "$m" "$API_BASE$p" -H "Authorization: Bearer $API_TOKEN" -w '\n%{http_code}')
    if [[ $m == GET ]]; then args+=(--retry 2 --retry-delay 2 --retry-connrefused); fi
    if [[ -n $body ]]; then     # curl reads "@file" from that file
        args+=(-H "Content-Type: application/json" --data-binary "$body")
    fi
    out=$(curl "${args[@]}" 2>/dev/null) || out=$'\n000'
    API_CODE=${out##*$'\n'}
    API_BODY=${out%$'\n'*}
    [[ $API_CODE == 2* ]]
}

api_err() {
    local d
    d=$(jq -r 'if type == "object" and has("detail") then (.detail | if type == "string" then . else tojson end) else empty end' \
        <<<"$API_BODY" 2>/dev/null || true)
    printf 'HTTP %s %s' "$API_CODE" "${d:-$(head -c 200 <<<"$API_BODY")}"
}

need_api() {  # 0 = logged in, 1 = the user does the dashboard steps by hand
    [[ -n $API_TOKEN ]] && return 0
    [[ $API_OFF -eq 1 ]] && return 1
    local b code="000" i
    for i in 1 2 3 4 5 6; do
        for b in "https://127.0.0.1:$PANEL_PORT" "http://127.0.0.1:$PANEL_PORT"; do
            code=$(curl -sk -o /dev/null --max-time 8 -w '%{http_code}' -X POST "$b/api/admin/token" || true)
            if [[ $code != 000 ]]; then API_BASE=$b; break 2; fi
        done
        sleep 5
    done
    if [[ -z $API_BASE ]]; then
        warn "The panel does not answer on port $PANEL_PORT (pasarguard logs). Dashboard steps will be manual."
        API_OFF=1
        return 1
    fi
    explain "Dashboard steps: automatic or by hand?" \
        "The script can do the dashboard work for you (node, core config, group, hosts, subscription" \
        "settings) by logging in to the panel's API on this machine with your admin login." \
        "The password is only used for this run. It is not saved and never leaves this server." \
        "Say no if you prefer to click everything yourself: you then get a YOUR TURN box per step."
    if ! ask_yn "Let the script do the dashboard steps through the panel API?" y; then
        API_OFF=1
        return 1
    fi
    local pass res tries=0
    while ((tries < 3)); do
        tries=$((tries + 1))
        ask ADMIN_USER "Dashboard admin (owner) username" "$ADMIN_USER"
        ask_secret pass "Password for $ADMIN_USER"
        res=$(curl -sk --max-time 30 -X POST "$API_BASE/api/admin/token" \
            --data-urlencode "grant_type=password" \
            --data-urlencode "username=$ADMIN_USER" --data-urlencode "password=$pass" || true)
        API_TOKEN=$(jq -r '.access_token // empty' <<<"$res" 2>/dev/null || true)
        if [[ -n $API_TOKEN ]]; then
            save_state
            ok "Logged in to the panel API as $ADMIN_USER"
            return 0
        fi
        warn "Login failed: $(jq -r '.detail // empty' <<<"$res" 2>/dev/null || head -c 120 <<<"$res")"
    done
    warn "No API login. The dashboard steps will be manual."
    API_OFF=1
    return 1
}

# =================================================================================================
# OUTSIDE server: steps
# =================================================================================================

step_packages() {
    step "Checks and packages"
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        [[ ${ID:-} == ubuntu ]] || warn "This was written for Ubuntu 22.04/24.04. You run ${PRETTY_NAME:-unknown}."
    fi
    export DEBIAN_FRONTEND=noninteractive
    local need=() p
    for p in curl jq openssl ufw socat cron python3; do
        command -v "$p" >/dev/null 2>&1 || need+=("$p")
    done
    if ((${#need[@]})); then
        info "Installing: ${need[*]}"
        retry 3 10 apt-get update -qq
        retry 2 10 apt-get install -y -qq "${need[@]}" >/dev/null
    fi
    ok "Tools present (curl, jq, openssl, ufw, socat, cron, python3)"
}

check_reality_target() {  # prints a short verdict, returns 0 if it looks usable from this server
    local t=$1 v hdr
    v=$(curl -s -o /dev/null --max-time 10 --tlsv1.3 --http2 -w '%{http_version}' "https://$t/" || true)
    hdr=$(curl -sI --max-time 10 "https://$t/" 2>/dev/null | tr -d '\r' || true)
    if [[ $v != 2 ]]; then
        warn "$t: no TLS 1.3 + HTTP/2 connection from this server (got '${v:-nothing}'). Not usable."
        return 1
    fi
    if grep -qi '^server: *cloudflare' <<<"$hdr"; then
        warn "$t is behind Cloudflare. Pick another one."
        return 1
    fi
    ok "$t: reachable from this server, TLS 1.3 + HTTP/2, not behind Cloudflare"
}

# --- front server: a small relay abroad, so that phones never see this server -------------------------

# net_as IP -> number of the provider's network (AS), from RIPE's public service. Empty = unknown
net_as() {
    curl -s --max-time 10 "https://stat.ripe.net/data/network-info/data.json?resource=$1" 2>/dev/null \
        | jq -r '.data.asns[0] // empty' 2>/dev/null || true
}

# front_sites AS -> websites in this network that fit as a Reality target. Checked on 2026-12-27: TLS 1.3,
# HTTP/2, and (almost) all Iranian test points of check-host.net could open them.
front_sites() {
    case $1 in
        24940) echo "www.libreoffice.org krita.org filezilla-project.org forum.manjaro.org help.nextcloud.com" ;;   # Hetzner
        20473) echo "lobste.rs forum.virtualmin.com calyxos.org" ;;                                                 # Vultr
        16276) echo "obsproject.com handbrake.fr" ;;                                                                # OVH
        14061) echo "forum.openwrt.org" ;;                                                                          # DigitalOcean
    esac
}

# front_target_fits NAME   0 if the website is in the same network as the front server (or nobody knows)
front_target_fits() {
    local as
    as=$(net_as "$(resolve4 "$1" || true)")
    if [[ -z $as || -z $FRONT_AS ]]; then
        info "Could not look up the networks. Make sure yourself that $1 is hosted at the front server's provider."
        return 0
    fi
    if [[ $as == "$FRONT_AS" ]]; then
        ok "$1 is hosted in the same network as the front server (AS$as)"
        return 0
    fi
    warn "$1 is hosted in another network (AS$as) than the front server (AS$FRONT_AS)."
    info "This name on that address looks wrong to the filter. Better take a website of the same provider."
    return 1
}

# ask_front   sets FRONT_IPS, FRONT_PORT, FRONT_TARGET. Exit code 1: there is no front server yet
ask_front() {
    local b good s def=""
    explain "The front server" \
        "A front server is a second, very small server OUTSIDE Iran. It only passes connections on to this" \
        "server and holds no users and no keys. The filter sees its address, never the one of this server." \
        "If Iran blocks it: delete it, make a new one, run  bash $0 --reality  again. That is all." \
        "What to rent: the smallest server with Ubuntu 24.04 and its own IPv4, billed by the hour." \
        "  Better not at Hetzner or OVH: MahsaNet reported that Iran blocked many of their addresses in" \
        "  November 2026 and slows down others. Vultr ran at full speed on MCI on 2026-12-27." \
        "  Use it for nothing else: no website, no domain name, no other VPN." \
        "Order: first this script here, then the same script on the front server (role 3)."
    while true; do
        ask FRONT_IPS "IPv4 of the front server (several: space separated; - = I have none)" "$FRONT_IPS"
        [[ -n $FRONT_IPS ]] || return 1
        good=1
        for b in $FRONT_IPS; do
            if ! valid_ipv4 "$b"; then
                warn "$b is not an IPv4 address."; good=0
            elif [[ $b == "$IPV4" || " $OLD_IPS " == *" $b "* ]]; then
                warn "$b is an address of THIS server. The front server must be another machine."; good=0
            fi
        done
        if [[ $good -eq 1 ]]; then break; fi
    done
    while true; do
        ask FRONT_PORT "Port on the front server that the phones use (443 looks like a normal website)" "${FRONT_PORT:-443}"
        valid_port "$FRONT_PORT" && break
        warn "Not a port number."
    done

    FRONT_AS=$(net_as "${FRONT_IPS%% *}")
    explain "Which website should it look like?" \
        "Whoever looks at the connection sees a visit to this website, and whoever opens the address gets" \
        "the real website. It must be hosted at the SAME provider as the front server and open in Iran." \
        "The names that everybody copies (www.microsoft.com, www.apple.com) are the worst choice: they" \
        "are never hosted at such a provider." \
        "To compare the providers, the script looks up both addresses in RIPE's public directory."
    if [[ -n $FRONT_TARGET ]] && front_target_fits "$FRONT_TARGET"; then def=$FRONT_TARGET; fi
    if [[ -z $def ]]; then
        for s in $(front_sites "$FRONT_AS"); do
            if check_reality_target "$s" >/dev/null; then def=$s; break; fi
        done
    fi
    if [[ -z $def ]]; then
        info "This script knows no website at this provider${FRONT_AS:+ (AS$FRONT_AS)}. howto.md, section 7b, shows how to find one."
    fi
    while true; do
        pick_target FRONT_TARGET "the front server" "$def"
        if front_target_fits "$FRONT_TARGET"; then break; fi
        if ask_yn "Use $FRONT_TARGET anyway?" n; then break; fi
    done
    return 0
}

# The chain: phone → Iranian server → relay server abroad → this server. It uses the inbound of the front server.
chain_on() { [[ -n $FRONT_IPS && -n $CHAIN_RELAY && -n $CHAIN_IPS ]]; }

# ask_chain   sets CHAIN_RELAY and CHAIN_IPS. Exit code 1: no relay server or no Iranian server
ask_chain() {
    local b good
    while true; do
        ask CHAIN_RELAY "IPv4 of the relay server abroad (- = none, removes the chain)" "$CHAIN_RELAY"
        [[ -n $CHAIN_RELAY ]] || return 1
        if ! valid_ipv4 "$CHAIN_RELAY"; then
            warn "Give one IPv4 address."
        elif [[ $CHAIN_RELAY == "$IPV4" || " $OLD_IPS " == *" $CHAIN_RELAY "* ]]; then
            warn "That is an address of THIS server. The relay must be another machine, or Iran sees this server."
        else
            break
        fi
    done
    while true; do
        ask CHAIN_IPS "IPv4 of the Iranian server (several: space separated; - = none)" "$CHAIN_IPS"
        [[ -n $CHAIN_IPS ]] || return 1
        good=1
        for b in $CHAIN_IPS; do
            if ! valid_ipv4 "$b"; then
                warn "$b is not an IPv4 address."; good=0
            elif [[ $b == "$IPV4" || $b == "$CHAIN_RELAY" || " $FRONT_IPS $OLD_IPS " == *" $b "* ]]; then
                warn "$b is one of your servers abroad, not the Iranian one."; good=0
            fi
        done
        if [[ $good -eq 1 ]]; then break; fi
    done
    return 0
}

need_reality() { [[ $OPT_REALITY == y || $SCENARIO == bridge || -n $FRONT_IPS ]]; }

pick_target() {  # pick_target VAR "label" default
    local __var=$1 label=$2 def=$3 t
    while true; do
        ask t "Reality target for $label" "$def"
        t=${t#https://}; t=${t%%/*}; t=${t%%:*}
        [[ -n $t ]] || continue
        if check_reality_target "$t"; then
            printf -v "$__var" '%s' "$t"
            return 0
        fi
        if ask_yn "Use $t anyway?" n; then
            printf -v "$__var" '%s' "$t"
            return 0
        fi
    done
}

step_questions() {
    step "Questions"
    info "Press Enter to keep a value shown in [brackets]. Type a single - to empty a value."
    print_guide

    # ---- setup A or B ------------------------------------------------------------------------------
    explain "Which setup do you have?" \
        "A) OUTSIDE ONLY: one server abroad and nothing in Iran. Phones reach it through CDNs" \
        "   (Cloudflare, optionally Fastly), so the filter never sees the server IP." \
        "   Good for: normal filtered internet, also when it is slow or heavily filtered." \
        "   Not enough for: a full shutdown where only Iranian IPs are reachable." \
        "B) OUTSIDE + IRAN BRIDGE: everything from A, plus a small VPS inside Iran that relays to" \
        "   this server. Phones connect to an Iranian IP. That is the only road that still works in" \
        "   a full shutdown, and it is usually the fastest on mobile data." \
        "   Costs: someone in Iran must rent the VPS under their own name (legal risk for them, see" \
        "   howto.md), and that datacenter must keep its international link." \
        "Not sure? Take A now. Run the script again later to add the bridge; nothing is lost."
    local m def=1
    [[ $SCENARIO == bridge ]] && def=2
    while true; do
        ask m "Setup: 1 = A (outside only), 2 = B (outside + Iran bridge)" "$def"
        case $m in
            1) SCENARIO=solo; break ;;
            2) SCENARIO=bridge; break ;;
        esac
    done

    # ---- names -------------------------------------------------------------------------------------
    explain "Names (both must be in your Cloudflare account)" \
        "CDN name: what the phones connect to through Cloudflare. It is visible to the filter (SNI)." \
        "  If it gets blocked by name, all Cloudflare entries stop: phones still connect, but no data" \
        "  flows. A cheap separate domain only for this is the safest: when it is burned you buy" \
        "  another one and run this script again." \
        "  Do not reuse a domain that belonged to a blocked server, not even with a new subdomain." \
        "Subscription name: where the apps fetch their server list, and where your dashboard is." \
        "  Best in a DIFFERENT domain than the CDN name. If both are blocked together, the apps cannot" \
        "  even fetch the new entries, and you must send them by messenger."
    while true; do
        ask CDN_FQDN "Full CDN name for the VPN entries (e.g. cdn.example.com)" "$CDN_FQDN"
        CDN_FQDN=${CDN_FQDN,,}
        valid_fqdn "$CDN_FQDN" && break
        warn "That is not a full name like cdn.example.com."
    done
    while true; do
        ask SUB_FQDN "Full name for panel + subscription links" "${SUB_FQDN:-sub.$(parent_domain "$CDN_FQDN")}"
        SUB_FQDN=${SUB_FQDN,,}
        valid_fqdn "$SUB_FQDN" && [[ $SUB_FQDN != "$CDN_FQDN" ]] && break
        warn "Give a full name that is different from the CDN name."
    done
    if [[ $(parent_domain "$CDN_FQDN") == "$(parent_domain "$SUB_FQDN")" ]]; then
        warn "Both names are in the domain $(parent_domain "$CDN_FQDN"). One block of it stops the VPN and the subscription."
        info "This works, but a second cheap domain for the CDN name is much safer."
    fi

    # ---- this server -------------------------------------------------------------------------------
    local det4 det6 detssh
    det4=$(own_ip4)
    det6=$(own_ip6)
    if [[ -n $IPV4 && -n $det4 && $det4 != "$IPV4" ]]; then
        warn "Saved is the address $IPV4, but this server now has $det4."
        info "If you changed the address, stop here (Ctrl+C, then 3) and run:  bash $0 --new-ip"
    fi
    while true; do
        ask IPV4 "This server's public IPv4" "${IPV4:-$det4}"
        valid_ipv4 "$IPV4" && break
        warn "That is not an IPv4 address."
    done
    ask IPV6 "This server's public IPv6 (- for none)" "${IPV6:-$det6}"
    case $IPV4 in 10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)
        warn "$IPV4 is a private address. Behind NAT, Cloudflare must reach the public IP instead." ;;
    esac
    detssh=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)
    ask SSH_PORT "SSH port (it stays open in the firewall)" "${SSH_PORT:-${detssh:-22}}"

    # ---- optional roads ----------------------------------------------------------------------------
    info ""
    info "Always set up: VLESS XHTTP on port $XHTTP_PORT and VLESS WS on port $WS_PORT through Cloudflare."
    info "Port 443 is the least suspicious and the least throttled port. WS stays for older apps."

    explain "Optional road 1: ECH, your domain name hidden behind Cloudflare" \
        "What: extra entries through Cloudflare that encrypt your domain name too. The filter only sees" \
        "  the name cloudflare-ech.com, which all websites with ECH share. Nothing new to rent or to buy." \
        "Good when: phones connect but load nothing, or your CDN name gets blocked." \
        "Costs: port $ECH_PORT, only open for Cloudflare. A small service there hands out Cloudflare's key," \
        "  because Iran blocks the normal lookup of it. Needs a current app with Xray (v2rayNG, v2rayN)." \
        "  If Iran blocks the name cloudflare-ech.com or all of Cloudflare, these entries fail too." \
        "  Not tested from Iran by us yet." \
        "Recommendation: yes. The other entries stay as they are."
    ask_opt OPT_ECH "Add the ECH entries?" "${OPT_ECH:-y}"

    explain "Optional road 2: Fastly, a second CDN" \
        "What: the same XHTTP entry, reached through Fastly instead of Cloudflare. The phone shows the" \
        "  name of a big harmless site (e.g. $FASTLY_FRONT) to the filter; your own domain is hidden" \
        "  inside the encryption (domain fronting). The working subscription we studied does this." \
        "Good when: your CDN name gets blocked (phones connect, but no data flows), or Cloudflare is" \
        "  throttled on a mobile network. It hides your name, like ECH, but does not need Cloudflare." \
        "Costs: a Fastly account, free up to 100 GB and 1 million requests a month. The script sets up the" \
        "  rest at Fastly for you, or guides every click. Fastly may close accounts used this way, so" \
        "  treat it as disposable. On MCI a file from a Fastly website came at full speed (December 2026)," \
        "  while Cloudflare stopped after 20 KB. Our own entries still have to prove it." \
        "Recommendation: yes. In the Fastly step you can still choose 'later'."
    ask_opt OPT_FASTLY "Add the Fastly road?" "${OPT_FASTLY:-y}"

    explain "Optional road 3: Reality through a front server (fast, this server stays hidden)" \
        "What: a second, very small server abroad passes the phones on to this one. No CDN is involved." \
        "Good when: Cloudflare or Fastly are slow in Iran, or you want lower delay (calls, video)." \
        "Costs: the smallest server you can rent, billed by the hour. Iran can block its address. Then you" \
        "  replace only that server." \
        "Recommendation: yes, if the CDN roads are not usable. You can add it later: bash $0 --reality"
    if ask_yn "Do you have a front server now?" "$([[ -n $FRONT_IPS ]] && echo y || echo n)"; then
        ask_front || info "No front server for now. Later: bash $0 --reality"
    else
        FRONT_IPS=""
    fi

    explain "Optional road 4: direct Reality (fast, but shows the server IP)" \
        "What: VLESS Reality + Vision on port $REALITY_PORT, phone → server IP directly, no CDN." \
        "Good when: you want the best speed and low delay (calls, video)." \
        "Costs: the server IP is in every subscription and every phone contacts it. Our first server" \
        "  was blocked after about two weeks like this. The CDN roads survive that, this road dies." \
        "Recommendation: NO on a server that must stay hidden. Take road 3 instead."
    ask_visible OPT_REALITY "Add direct Reality on this server?"

    explain "Optional road 5: No-TLS (VLESS Encryption + fake HTTP, shows the server IP)" \
        "What: no TLS at all. The data is encrypted by VLESS itself and wrapped so it looks like a" \
        "  plain HTTP download. The working subscription we studied has such an entry (on port 22)." \
        "Good when: the filter disturbs TLS handshakes or throttles TLS to foreign IPs, so that" \
        "  Reality and the CDN roads are slow or fail." \
        "Costs: shows the server IP like Reality. Our second server had this road on and was blocked" \
        "  after about one week. The data is encrypted; the IP is what gets it blocked." \
        "  Needs current apps (new Xray core)." \
        "Recommendation: NO on a server that must stay hidden. Only on a disposable second server."
    ask_visible OPT_NOTLS "Add the No-TLS road on this server?"
    if [[ $OPT_NOTLS == y ]]; then
        while true; do
            ask NOTLS_PORT "TCP port for the No-TLS road (80 and 8080 look like normal HTTP)" "${NOTLS_PORT:-8080}"
            valid_port "$NOTLS_PORT" || { warn "Not a port number."; continue; }
            case $NOTLS_PORT in
                "$XHTTP_PORT"|"$WS_PORT"|"$PANEL_PORT"|"$ECH_PORT"|"$REALITY_PORT"|"$BRIDGE_REALITY_PORT"|"$FRONT_REALITY_PORT"|"$SSH_PORT")
                    warn "Port $NOTLS_PORT is already used by this setup." ;;
                *) break ;;
            esac
        done
        info "The fake HTTP request names a website (Host header). Pick a foreign site that is NOT blocked"
        info "in Iran and that people really download from over plain HTTP."
        ask NOTLS_HOST "Host name to show in the fake HTTP request" "${NOTLS_HOST:-archive.ubuntu.com}"
    fi

    explain "Routing rules inside the subscription (Xray JSON for v2rayNG and v2rayN)" \
        "What: v2rayNG (Android) and v2rayN (Windows) get complete configs instead of plain links." \
        "  Those configs carry rules: Iranian sites go direct (not through the VPN), and QUIC (UDP 443)" \
        "  is blocked so apps fall back to TCP, which works better through a tunnel." \
        "Good when: always, really. Your server refuses Iranian destinations, so without this each" \
        "  person must set 'Iran direct' in the app themselves, or Iranian sites do not load." \
        "Costs: in those two apps the entries become 'custom configs'. The app's own routing, fragment" \
        "  and mux settings no longer apply to them. Other apps (Hiddify, Streisand) are not changed." \
        "Recommendation: yes. You can undo it in Settings → Subscriptions (remove the rule)."
    ask_opt OPT_JSON "Send routing rules with the subscription?" "${OPT_JSON:-y}"

    # ---- bridge ------------------------------------------------------------------------------------
    if [[ $SCENARIO == bridge ]]; then
        explain "Setup B: the Iranian bridge" \
            "The bridge VPS only forwards TCP connections to this server. Two roads go over it:" \
            "  1) Bridge Reality: phone → Iranian IP, showing the name of a big IRANIAN site (the working" \
            "     subscription uses www.aparat.com). Iranian IP + Iranian name = looks fully domestic." \
            "  2) Bridge TLS: phone → your own name that points to the Iranian IP, with a real" \
            "     certificate (the same idea as the darvaghe.com service in review.md)." \
            "The subscription can also be relayed, so apps can still update it during a shutdown." \
            "You run this same script on the Iranian VPS afterwards and choose the bridge role."
        while true; do
            ask BRIDGE_IPS "IPv4 of the Iranian bridge VPS (several: space separated)" "$BRIDGE_IPS"
            local good=1 b
            [[ -n $BRIDGE_IPS ]] || good=0
            for b in $BRIDGE_IPS; do valid_ipv4 "$b" || good=0; done
            [[ $good -eq 1 ]] && break
            warn "Give at least one IPv4 address. Not rented yet? Stop with Ctrl+C and choose setup A for now."
        done
        info ""
        info "Reality target for the bridge: the site the bridge road pretends to be."
        info "  An Iranian site looks most natural on a domestic connection. THIS server must be able to"
        info "  reach it at all times (Reality fetches the real handshake from it). The script tests that."
        info "  If no Iranian site is reachable from here, use a foreign site that opens in Iran."
        pick_target BR_TARGET "the bridge road" "${BR_TARGET:-www.aparat.com}"
        ask IR_REALITY_PORT "Port on the Iranian VPS for Bridge Reality (what phones connect to)" "${IR_REALITY_PORT:-443}"
        local z
        z=$(parent_domain "$CDN_FQDN")
        info ""
        info "Bridge TLS needs a name that points to the Iranian IP (grey record, created for you)."
        ask IR_TLS_FQDN "Name for Bridge TLS (- to skip this road)" "${IR_TLS_FQDN:-ir1.$z}"
        if [[ -n $IR_TLS_FQDN ]]; then
            ask IR_TLS_PORT "Port on the Iranian VPS for Bridge TLS" "${IR_TLS_PORT:-8443}"
        fi
        info ""
        info "Relaying the subscription lets apps update their list during a shutdown."
        ask IR_SUB_FQDN "Name for the subscription through the bridge (- to skip)" "${IR_SUB_FQDN:-irsub.$(parent_domain "$SUB_FQDN")}"
        if [[ -n $IR_SUB_FQDN ]]; then
            ask IR_SUB_PORT "Port on the Iranian VPS for the subscription" "${IR_SUB_PORT:-2096}"
        fi
    fi

    ask GROUP_NAME "Name of the user group in the panel (a-z, 0-9, 3+ characters)" "${GROUP_NAME:-family}"

    derive
    save_state

    echo
    info "Summary:"
    info "  Setup            : $([[ $SCENARIO == solo ]] && echo 'A - outside only' || echo 'B - outside + Iran bridge')"
    info "  Server           : $IPV4 ${IPV6:+/ $IPV6}   (SSH port $SSH_PORT)"
    info "  Cloudflare roads : $CDN_FQDN  XHTTP :$XHTTP_PORT and WS :$WS_PORT"
    info "  Panel + subs     : https://$SUB_FQDN:$PANEL_PORT"
    info "  ECH entries      : $OPT_ECH      Fastly road: $OPT_FASTLY"
    info "  Direct Reality   : $OPT_REALITY      No-TLS road: $OPT_NOTLS${NOTLS_PORT:+ (port $NOTLS_PORT)}"
    if [[ -n $FRONT_IPS ]]; then
        info "  Front server     : phones → $FRONT_IPS port $FRONT_PORT → this server:$FRONT_REALITY_PORT, looks like $FRONT_TARGET"
    fi
    info "  Routing in subs  : $OPT_JSON"
    if [[ $SCENARIO == bridge ]]; then
        info "  Bridge IPs       : $BRIDGE_IPS"
        info "  Bridge Reality   : phones → bridge:$IR_REALITY_PORT → this server:$BRIDGE_REALITY_PORT, pretending to be $BR_TARGET"
        [[ -n $IR_TLS_FQDN ]] && info "  Bridge TLS       : $IR_TLS_FQDN:$IR_TLS_PORT → this server:$XHTTP_PORT"
        [[ -n $IR_SUB_FQDN ]] && info "  Bridge subs      : https://$IR_SUB_FQDN:$IR_SUB_PORT → this server:$PANEL_PORT"
    fi
    if [[ $HIDDEN == y ]]; then
        info "  Server IP        : HIDDEN (no road shows it to phones in Iran)"
    else
        info "  Server IP        : VISIBLE to the filter through Reality / No-TLS. It can get blocked."
    fi
    ask_yn "Is this correct?" y || die "Run the script again and correct the answers."
}

step_panel() {
    step "PasarGuard panel"
    if [[ -f $PANEL_ENV ]] && command -v pasarguard >/dev/null 2>&1; then
        ok "Panel is installed ($PANEL_ENV)"
        return 0
    fi
    warn "The PasarGuard panel is not installed on this server."
    ask_yn "Install it now with the official PasarGuard script?" y || die "The panel is needed. See howto.md."
    info "The installer may ask questions. The defaults are fine (SQLite is right for a small server)."
    info "Don't give it a domain: this script adds the certificate and port itself afterwards."
    local src
    src=$(fetch https://github.com/PasarGuard/scripts/raw/main/pasarguard.sh) \
        || die "Could not download the PasarGuard installer from GitHub (4 tries). Check this server's internet connection."
    info "At its end the installer shows the panel's log. This script closes that view after a few"
    info "seconds. You do not need to press Ctrl+C (if you do, only the installer ends, not this script)."
    info "If it asks whether to install the node: both answers are fine, the node step checks it."
    run_installer "$src" install
    [[ -f $PANEL_ENV ]] || die "Install finished but $PANEL_ENV is missing. Check the installer output."
    NEW_PANEL=1
    ok "Panel installed"
}

step_cloudflare() {
    step "Cloudflare: DNS records and settings"
    need_cf
    cf_upsert A "$CDN_FQDN" "$IPV4" true
    cf_upsert A "$SUB_FQDN" "$IPV4" true
    if [[ $SCENARIO == bridge ]]; then
        local first=${BRIDGE_IPS%% *}
        if [[ -n $IR_TLS_FQDN ]]; then cf_upsert A "$IR_TLS_FQDN" "$first" false; fi
        if [[ -n $IR_SUB_FQDN ]]; then cf_upsert A "$IR_SUB_FQDN" "$first" false; fi
        info "The bridge names are grey on purpose: phones must reach the Iranian IP directly."
        info "They only show the Iranian IP, never this server's IP."
    fi

    local zc zs
    zc=$(zone_id_of "$CDN_FQDN") || die "No Cloudflare zone for $CDN_FQDN"
    zs=$(zone_id_of "$SUB_FQDN") || die "No Cloudflare zone for $SUB_FQDN"
    local sslmode=strict ssllabel="Full (strict)"
    if [[ $SELF_SIGNED == y ]]; then
        sslmode=full ssllabel="Full"
        info "An emergency certificate is in use: the SSL mode stays 'Full' until the real certificate is there."
    fi
    CF_MANUAL=()
    cf_setting "$zc" ssl "$sslmode" "SSL/TLS → Overview → encryption mode: $ssllabel  [zone of $CDN_FQDN]"
    cf_setting "$zc" websockets on "Network → WebSockets: On  [zone of $CDN_FQDN]"
    if [[ $zs != "$zc" ]]; then
        cf_setting "$zs" ssl "$sslmode" "SSL/TLS → Overview → encryption mode: $ssllabel  [zone of $SUB_FQDN]"
    fi
    if ((${#CF_MANUAL[@]})); then
        todo "In the Cloudflare dashboard, set by hand:" "${CF_MANUAL[@]/#/  • }"
        wait_user
    fi
    return 0
}

# --- nothing may wait forever -----------------------------------------------------------------------
# "pasarguard restart" and the panel installer end by showing the container logs until somebody
# presses Ctrl+C. Unattended (acme.sh renewals from cron) that never returns. So this script never
# calls "pasarguard restart": it uses its own small helper, and it ends the installer's log view itself.

write_restart_helper() {
    cat >"$RESTART_HELPER" <<'HELPER'
#!/usr/bin/env bash
# pg-panel-restart - written by setup-v2.sh.
# Restarts the PasarGuard panel and returns. (Plain "pasarguard restart" follows the logs and never
# returns.) Used by setup-v2.sh and by acme.sh after each certificate renewal.
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
systemctl try-restart pg-ech-key.service >/dev/null 2>&1      # it uses the same certificate (only if ECH is on)
F=/opt/pasarguard/docker-compose.yml
[ -f "$F" ] || { echo "pg-panel-restart: $F not found" >&2; exit 1; }
timeout 120 docker compose -f "$F" -p pasarguard down >/dev/null 2>&1
timeout 300 docker compose -f "$F" -p pasarguard up -d --remove-orphans >/dev/null 2>&1 && exit 0
sleep 5
timeout 300 docker compose -f "$F" -p pasarguard up -d --remove-orphans >/dev/null 2>&1 && exit 0
echo "pg-panel-restart: the panel did not start. Check: docker compose -f $F -p pasarguard logs --tail 50" >&2
exit 1
HELPER
    chmod 755 "$RESTART_HELPER"
}

panel_restart() {  # 0 if the panel containers were started again
    write_restart_helper
    "$RESTART_HELPER"
}

# log_watchdog   (run in the background) ends a "logs -f" view of the PasarGuard containers after it
# has been on screen for a few seconds. Stops by itself when the main script is gone.
log_watchdog() {
    local pids p
    while kill -0 $$ 2>/dev/null; do
        sleep 3
        pids=""
        # only real docker processes: the installer's own command line can contain the same words
        for p in $(pgrep -f -- '-p (pasarguard|pg-node) logs (-f|--follow)' || true); do
            case $(cat "/proc/$p/comm" 2>/dev/null || true) in
                docker*) pids+=" $p" ;;
            esac
        done
        if [[ -n $pids ]]; then
            sleep 8
            # shellcheck disable=SC2086
            kill $pids 2>/dev/null || true
            printf '\n    (The log view was closed by setup-v2.sh. The containers keep running.)\n'
        fi
    done
}

# run_installer SCRIPT_TEXT args...   runs an official PasarGuard installer the documented way
# (bash -c "<script>" @ args). The log view at its end is closed by the watchdog, and Ctrl+C only
# ends the installer, not this script. The caller checks afterwards what was really installed.
run_installer() {
    local src=$1 wd
    shift
    log_watchdog &
    wd=$!
    trap ':' INT
    set +e
    bash -c "$src" @ "$@"
    set -e
    if [[ $IN_STEP -eq 1 ]]; then trap 'exit 130' INT; else trap - INT; fi
    kill "$wd" 2>/dev/null || true
    wait "$wd" 2>/dev/null || true
    return 0
}

# acme_reload_ok DIR   0 if acme.sh will call our restart helper after a renewal of that certificate
# (acme.sh stores the command as text or base64, depending on its version)
acme_reload_ok() {
    local conf=$1/$CDN_FQDN.conf b64
    [[ -f $conf && -x $RESTART_HELPER ]] || return 1
    b64=$(printf '%s' "$RESTART_HELPER" | base64 -w0)
    if grep -qF -e "$RESTART_HELPER" -e "$b64" "$conf"; then return 0; fi
    return 1
}

# acme_install DIR   copies the certificate acme.sh holds in DIR to the panel and registers the copy
# and the panel restart for every renewal. Never fails: the caller checks the files.
acme_install() {
    local ecc=()
    if [[ $1 == *_ecc ]]; then ecc=(--ecc); fi
    write_restart_helper
    "$ACME" --install-cert -d "$CDN_FQDN" "${ecc[@]}" \
        --fullchain-file "$CERT_DIR/fullchain.pem" --key-file "$CERT_DIR/privkey.pem" \
        --reloadcmd "$RESTART_HELPER" \
        || warn "acme.sh --install-cert reported a problem (usually the panel restart). Checking the files."
    return 0
}

# fix_reload_hooks   older setups registered "pasarguard restart" as acme.sh's command after a renewal.
# Run from cron that never returns, and it blocks every later renewal. Point such entries to the helper.
# The folder given as argument is left out: that certificate is registered again by acme.sh itself.
fix_reload_hooks() {
    local base=${ACME%/*} conf old64 n=0 skip=${1-}
    [[ -d $base ]] || return 0
    old64=$(printf '%s' "pasarguard restart" | base64 -w0)
    for conf in "$base"/*/*.conf; do
        [[ -f $conf ]] || continue
        if [[ -n $skip && ${conf%/*} == "$skip" ]]; then continue; fi
        if grep '^Le_ReloadCmd=' "$conf" 2>/dev/null | grep -qF -e "pasarguard restart" -e "$old64"; then
            cp -a "$conf" "$conf.bak-pgv2"
            sed -i "s|^Le_ReloadCmd=.*|Le_ReloadCmd='$RESTART_HELPER'|" "$conf"
            n=$((n + 1))
        fi
    done
    if ((n > 0)); then
        write_restart_helper
        ok "Fixed $n certificate renewal hook(s) that would have waited forever (pasarguard restart → $RESTART_HELPER)"
    fi
    return 0
}

# acme_held NAME...   prints the folder of a certificate acme.sh already holds that covers the names
acme_held() {
    local base=${ACME%/*} d
    for d in "$base/${CDN_FQDN}_ecc" "$base/$CDN_FQDN"; do
        if cert_ok "$d/fullchain.cer" "$@" && [[ -s $d/$CDN_FQDN.key ]]; then
            printf '%s' "$d"
            return 0
        fi
    done
    return 1
}

# acme_issue -d NAME ...   0 when acme.sh issued a certificate.
# acme.sh versions disagree about key types (newer ones refuse ec-256 without extra flags), so this
# walks through several. A quick refusal of an option moves on to the next key type. A slow failure
# was a real attempt (DNS check, Let's Encrypt), where another key type cannot help: it stops there.
acme_issue() {
    local v kl rc t0 log=$OUT_DIR/acme-last.log
    mkdir -p "$OUT_DIR"
    for v in ec-384 ec-256 default 2048; do
        kl=()
        if [[ $v != default ]]; then kl=(--keylength "$v"); fi
        info "Certificate request, key type: $v"
        t0=$SECONDS
        set +e
        "$ACME" --issue --server letsencrypt --dns dns_cf "${kl[@]}" "$@" 2>&1 | tee "$log"
        rc=${PIPESTATUS[0]}
        if [[ $rc -eq 2 ]]; then
            info "acme.sh skipped (not due yet), forcing a new certificate with the new names"
            "$ACME" --issue --server letsencrypt --dns dns_cf "${kl[@]}" "$@" --force 2>&1 | tee "$log"
            rc=${PIPESTATUS[0]}
        fi
        set -e
        if [[ $rc -eq 0 ]]; then return 0; fi
        if ((SECONDS - t0 > 8)) && ! grep -qiE 'no longer recommended|not supported|unknown parameter|invalid (key ?length|parameter)' "$log"; then
            return 1
        fi
        warn "acme.sh did not accept key type $v (exit $rc). Trying the next key type."
    done
    return 1
}

# cf_ssl_mode MODE   sets the Cloudflare SSL mode (strict|full) for the zones of the CDN and the
# subscription name: through the API if the token allows it, otherwise as a YOUR TURN box.
cf_ssl_mode() {
    local mode=$1 label zc="" zs=""
    if [[ $mode == strict ]]; then label="Full (strict)"; else label="Full"; fi
    CF_MANUAL=()
    if [[ -n $CF_TOKEN ]]; then
        zc=$(zone_id_of "$CDN_FQDN" || true)
        zs=$(zone_id_of "$SUB_FQDN" || true)
    fi
    if [[ -n $zc ]]; then
        cf_setting "$zc" ssl "$mode" "SSL/TLS → Overview → encryption mode: $label  [zone of $CDN_FQDN]"
    else
        CF_MANUAL+=("SSL/TLS → Overview → encryption mode: $label  [zone of $CDN_FQDN]")
    fi
    if [[ -n $zs && $zs != "$zc" ]]; then
        cf_setting "$zs" ssl "$mode" "SSL/TLS → Overview → encryption mode: $label  [zone of $SUB_FQDN]"
    elif [[ -z $zs && ${SUB_FQDN#*.} != "${CDN_FQDN#*.}" ]]; then
        CF_MANUAL+=("SSL/TLS → Overview → encryption mode: $label  [zone of $SUB_FQDN]")
    fi
    if ((${#CF_MANUAL[@]})); then
        todo "In the Cloudflare dashboard, set by hand:" "${CF_MANUAL[@]/#/  • }"
        wait_user
    fi
    return 0
}

step_certificate() {
    step "TLS certificate"
    local cert=$CERT_DIR/fullchain.pem key=$CERT_DIR/privkey.pem
    local names=("$CDN_FQDN" "$SUB_FQDN") n had_emergency=n
    if [[ $SCENARIO == bridge ]]; then
        if [[ -n $IR_TLS_FQDN ]]; then names+=("$IR_TLS_FQDN"); fi
        if [[ -n $IR_SUB_FQDN ]]; then names+=("$IR_SUB_FQDN"); fi
    fi
    mkdir -p "$CERT_DIR"
    local held=""
    if [[ -x $ACME ]]; then
        held=$(acme_held "${names[@]}" || true)
        fix_reload_hooks "$held"
    fi

    if [[ -s $key ]] && cert_ok "$cert" "${names[@]}"; then
        if cert_self_signed "$cert"; then
            had_emergency=y
            info "The installed certificate is the self-signed emergency one. Trying to get a real one now."
        else
            ok "The existing certificate in $CERT_DIR covers ${names[*]} and is valid for 14+ days"
            SELF_SIGNED=n
            # make sure a renewal restarts the panel through the helper (and can never wait forever)
            if [[ -x $ACME ]]; then held=$(acme_held "${names[@]}" || true); fi
            if [[ -n $held ]] && ! acme_reload_ok "$held"; then
                info "Registering the renewal hook again (the panel restarts once, without a log view)"
                acme_install "$held"
                chmod 644 "$CERT_DIR"/*.pem
            fi
            return 0
        fi
    fi

    # 1) a certificate acme.sh still holds (for example after "delete and start fresh"): no new request
    if [[ -x $ACME ]]; then held=$(acme_held "${names[@]}" || true); fi
    if [[ -n $held ]]; then
        info "acme.sh still holds a valid certificate for ${names[*]}: installing it, no new request"
    else
        # 2) a new Let's Encrypt certificate
        need_cf
        info "Requesting a Let's Encrypt certificate for: ${names[*]}"
        info "(Cloudflare DNS check: no open port needed, and it works for names that point to Iran.)"

        if [[ ! -x $ACME ]]; then
            info "Installing acme.sh"
            local src
            src=$(fetch https://get.acme.sh) || die "Could not download acme.sh (https://get.acme.sh does not answer)."
            sh -c "$src" >/dev/null
        fi
        [[ -x $ACME ]] || die "acme.sh not found at $ACME"

        # one zone: pass its id (works with a single-zone token). Several zones: acme.sh looks them up.
        local zids=() z uniq
        for n in "${names[@]}"; do
            z=$(zone_id_of "$n") || die "No Cloudflare zone for $n with this token"
            zids+=("$z")
        done
        uniq=$(printf '%s\n' "${zids[@]}" | sort -u | wc -l)
        export CF_Token="$CF_TOKEN"
        if [[ $uniq -eq 1 ]]; then
            export CF_Zone_ID="${zids[0]}"
        else
            unset CF_Zone_ID || true
            # an earlier single-zone run saved its zone id; acme.sh would use it for every name
            if [[ -f ${ACME%/*}/account.conf ]]; then sed -i '/^SAVED_CF_Zone_ID=/d' "${ACME%/*}/account.conf"; fi
        fi

        local args=()
        for n in "${names[@]}"; do args+=(-d "$n"); done
        if acme_issue "${args[@]}"; then
            held=$(acme_held "${names[@]}" || true)
            if [[ -z $held ]]; then warn "acme.sh reported success, but its certificate does not cover all names."; fi
        fi
    fi

    if [[ -n $held ]]; then
        if [[ -s $cert ]]; then
            cp -a "$cert" "$cert.bak-$(date +%Y%m%d%H%M%S)"
            cp -a "$key"  "$key.bak-$(date +%Y%m%d%H%M%S)"
            info "Old certificate backed up next to it (*.bak-...)"
        fi
        # registers the copy + panel restart for every renewal. If that call fails, copy by hand.
        info "Installing the certificate (the panel restarts once; no log view, nothing to press)"
        acme_install "$held"
        if ! cert_ok "$cert" "${names[@]}" || cert_self_signed "$cert"; then
            cp -f "$held/fullchain.cer" "$cert"
            cp -f "$held/$CDN_FQDN.key" "$key"
            warn "Copied the certificate by hand. Renewals may not be copied automatically: run"
            info "bash $0 --only certificate   if the dashboard ever shows an expired certificate."
        fi
        chmod 644 "$CERT_DIR"/*.pem
        cert_ok "$cert" "${names[@]}" || die "The installed certificate does not cover all names."
        SELF_SIGNED=n
        save_state
        ok "Certificate installed in $CERT_DIR (renews automatically)"
        info "acme.sh restarts the panel after each renewal ($RESTART_HELPER), so the new certificate reaches Xray."
        info "If an entry ever shows an expired certificate, push it by hand:  bash $0 --only core"
        if [[ $had_emergency == y ]]; then
            info "The emergency certificate is replaced: Cloudflare can check the certificate again."
            cf_ssl_mode strict
            if [[ -n $ONLY ]]; then panel_restart || true; fi
        fi
        return 0
    fi

    # 3) failover: no Let's Encrypt certificate could be had
    warn "No Let's Encrypt certificate. The last acme.sh output is in $OUT_DIR/acme-last.log"
    info "Usual reasons: the token does not include the zone of every name (it needs Zone → DNS → Edit"
    info "for each zone), Let's Encrypt's rate limit (wait an hour), or no connection to Let's Encrypt."
    if [[ $had_emergency == y ]]; then
        warn "The emergency certificate stays in place for now. Try again later: bash $0 --only certificate"
        return 0
    fi
    explain "Failover: emergency certificate" \
        "The script can make a self-signed certificate now, so the setup can go on." \
        "  Works:    the Cloudflare roads and the panel, if Cloudflare's SSL mode is 'Full' instead of" \
        "            'Full (strict)'. The script sets that (or shows you where)." \
        "  Fails:    Fastly entries and the Bridge TLS entry. They need a real certificate." \
        "  Weaker:   Cloudflare no longer checks that it talks to your server. The traffic between" \
        "            Cloudflare and the server is still encrypted." \
        "  Later:    bash $0 --only certificate  gets the real certificate and sets 'Full (strict)' again." \
        "Say no to stop here, fix the cause and try the step again."
    if ! ask_yn "Use an emergency certificate for now?" n; then
        die "No certificate. Fix the cause shown above, then try this step again."
    fi
    local san=""
    for n in "${names[@]}"; do san+="${san:+,}DNS:$n"; done
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
        -subj "/CN=$CDN_FQDN" -addext "subjectAltName=$san" -keyout "$key" -out "$cert" 2>/dev/null \
        || die "openssl could not create the emergency certificate."
    chmod 644 "$CERT_DIR"/*.pem
    SELF_SIGNED=y
    save_state
    ok "Emergency certificate created (self-signed, 365 days)"
    cf_ssl_mode full
    if [[ -n $ONLY ]]; then panel_restart || true; fi
    warn "Remember: run  bash $0 --only certificate  once the cause is fixed."
    return 0
}

step_panelenv() {
    step "Panel on port $PANEL_PORT behind Cloudflare"
    local cur_port cur_cert cur_path ca_type
    cur_port=$(get_env "$PANEL_ENV" UVICORN_PORT)
    cur_cert=$(get_env "$PANEL_ENV" UVICORN_SSL_CERTFILE)
    cur_path=$(get_env "$PANEL_ENV" DASHBOARD_PATH)
    info "Now: port ${cur_port:-8000}, certificate ${cur_cert:-none}, dashboard path ${cur_path:-/dashboard/}"

    if [[ ${cur_port:-8000} != "$PANEL_PORT" ]]; then
        warn "Moving the panel changes every subscription link (new address https://$SUB_FQDN:$PANEL_PORT/...)."
        info "Old links stop working at that moment. Plan to send everyone their new link today."
        ask_yn "Move the panel to https://$SUB_FQDN:$PANEL_PORT now?" y || die "Stopped before changing the panel."
    fi

    while true; do
        ask DASH_PATH "Dashboard path (leading and trailing /, hard to guess)" "${DASH_PATH:-${cur_path:-/p-$(randhex 4)/}}"
        [[ $DASH_PATH == /*/ ]] && break
        warn "It must start and end with / (example: /p-3fa9/)."
    done
    save_state

    if openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -issuer 2>/dev/null | grep -qi cloudflare \
        || cert_self_signed "$CERT_DIR/fullchain.pem"; then
        ca_type=private     # Cloudflare Origin Certificate or the emergency certificate: the panel refuses
                            # a self-signed certificate unless the type is "private"
    else
        ca_type=public
    fi

    cp -a "$PANEL_ENV" "$PANEL_ENV.bak-$(date +%Y%m%d%H%M%S)"
    set_env "$PANEL_ENV" UVICORN_PORT "$PANEL_PORT" raw
    set_env "$PANEL_ENV" UVICORN_SSL_CERTFILE "$CERT_DIR/fullchain.pem"
    set_env "$PANEL_ENV" UVICORN_SSL_KEYFILE "$CERT_DIR/privkey.pem"
    set_env "$PANEL_ENV" UVICORN_SSL_CA_TYPE "$ca_type"
    set_env "$PANEL_ENV" DASHBOARD_PATH "$DASH_PATH"
    ok "Updated $PANEL_ENV (backup next to it)"

    info "Restarting the panel (up to a minute; no log view, nothing to press)"
    panel_restart || warn "The restart reported a problem. Waiting for the panel anyway."
    local i
    for i in $(seq 1 30); do
        ss -ltn "sport = :$PANEL_PORT" 2>/dev/null | grep -q LISTEN && break
        sleep 2
    done
    if ss -ltn "sport = :$PANEL_PORT" | grep -q LISTEN; then
        ok "Panel listens on port $PANEL_PORT"
    else
        warn "Nothing listens on $PANEL_PORT after 60 s. Check: pasarguard logs"
        ask_yn "Continue anyway?" n || die "Fix the panel first (see howto.md, Troubleshooting)."
    fi
}

write_fw_helper() {
    cat >"$FW_HELPER" <<'HELPER'
#!/usr/bin/env bash
# pg-edge-firewall - written by setup-v2.sh.
# Allows the origin ports only from the CDNs' IP ranges (Cloudflare, optionally Fastly) and from
# the bridge IPs, in ufw. Runs weekly from cron and only changes ufw when a list or a setting
# changed. Use --force to rewrite the rules anyway.
set -euo pipefail
CONF=/etc/pg-edge-firewall.conf
APPLIED=/var/lib/pg-edge-firewall.applied
TAG=pg-edge
# shellcheck disable=SC1090
. "$CONF"      # CF_PORTS  FASTLY_PORTS  EXTRA_SOURCES  EXTRA_PORTS  FRONT_SOURCES  FRONT_PORTS

v4=$(curl -fsS --retry 3 --retry-delay 2 --max-time 20 https://www.cloudflare.com/ips-v4)
v6=$(curl -fsS --retry 3 --retry-delay 2 --max-time 20 https://www.cloudflare.com/ips-v6)
n4=$(grep -cE '^[0-9.]+/[0-9]+$' <<<"$v4" || true)
n6=$(grep -cE '^[0-9a-f:]+/[0-9]+$' <<<"$v6" || true)
if [[ $n4 -lt 10 || $n6 -lt 3 ]]; then
    echo "pg-edge-firewall: the Cloudflare IP list looks wrong ($n4 v4, $n6 v6). Firewall not changed." >&2
    exit 1
fi

fastly="" nf=0
if [[ -n ${FASTLY_PORTS:-} ]]; then
    fastly=$(curl -fsS --retry 3 --retry-delay 2 --max-time 20 https://api.fastly.com/public-ip-list | jq -r '(.addresses + .ipv6_addresses)[]')
    nf=$(grep -c '/' <<<"$fastly" || true)
    if [[ $nf -lt 5 ]]; then
        echo "pg-edge-firewall: the Fastly IP list looks wrong ($nf ranges). Firewall not changed." >&2
        exit 1
    fi
fi

want=$(printf '%s\n%s\n%s\ncf=%s\nfastly=%s\nextra=%s/%s\nfront=%s/%s\n' "$(sort <<<"$v4")" "$(sort <<<"$v6")" \
    "$(sort <<<"$fastly")" "$CF_PORTS" "${FASTLY_PORTS:-}" "${EXTRA_SOURCES:-}" "${EXTRA_PORTS:-}" "${FRONT_SOURCES:-}" "${FRONT_PORTS:-}")
if [[ ${1:-} != --force && -f $APPLIED ]] && [[ $(cat "$APPLIED") == "$want" ]]; then
    exit 0
fi

# remove the old tagged rules, also those of the older script (highest number first)
while read -r n; do
    ufw --force delete "$n" >/dev/null
done < <(ufw status numbered | sed -n "s/^\[ *\([0-9]\+\)\].*# \(pg-edge\|pg-cf\)\$/\1/p" | sort -rn)

for src in $v4 $v6; do
    ufw allow proto tcp from "$src" to any port "$CF_PORTS" comment "$TAG" >/dev/null
done
if [[ -n ${FASTLY_PORTS:-} ]]; then
    for src in $fastly; do
        ufw allow proto tcp from "$src" to any port "$FASTLY_PORTS" comment "$TAG" >/dev/null
    done
fi
for src in ${EXTRA_SOURCES:-}; do
    ufw allow proto tcp from "$src" to any port "$EXTRA_PORTS" comment "$TAG" >/dev/null
done
for src in ${FRONT_SOURCES:-}; do
    ufw allow proto tcp from "$src" to any port "$FRONT_PORTS" comment "$TAG" >/dev/null
done
printf '%s\n' "$want" >"$APPLIED"
echo "pg-edge-firewall: $CF_PORTS from $n4+$n6 Cloudflare ranges${FASTLY_PORTS:+, $FASTLY_PORTS from $nf Fastly ranges}${EXTRA_SOURCES:+, $EXTRA_PORTS from $EXTRA_SOURCES}${FRONT_SOURCES:+, $FRONT_PORTS from $FRONT_SOURCES}"
HELPER
    chmod 755 "$FW_HELPER"
    printf '#!/bin/sh\n%s >/dev/null 2>>/var/log/pg-edge-firewall.log\n' "$FW_HELPER" >"$FW_CRON"
    chmod 755 "$FW_CRON"
    # the older script's helper would fight with this one
    rm -f /usr/local/sbin/pg-cf-firewall /etc/cron.weekly/pg-cf-firewall
}

step_firewall() {
    step "Firewall (ufw): the server only answers the CDNs"
    info "If these ports were open to everyone, internet scanners would find your certificate on the IP"
    info "and link your domain to this server. So: ports $XHTTP_PORT, $WS_PORT, $PANEL_PORT only from Cloudflare"
    info "$([[ $OPT_FASTLY == y ]] && echo "and Fastly ")$([[ -n $BRIDGE_IPS ]] && echo "and your bridge ")(UDP rules, e.g. AmneziaWG/OpenVPN, are not touched)."
    ufw allow "$SSH_PORT/tcp" >/dev/null
    ok "SSH port $SSH_PORT/tcp allowed"

    local extra_src="" extra_ports="" fastly_ports="" cf_ports="$XHTTP_PORT,$WS_PORT,$PANEL_PORT"
    if [[ $OPT_ECH == y ]]; then
        cf_ports+=",$ECH_PORT"
        info "Port $ECH_PORT hands out the ECH key. It is open for Cloudflare only, too."
    fi
    if [[ $SCENARIO == bridge ]]; then
        extra_src=$BRIDGE_IPS
        extra_ports="$BRIDGE_REALITY_PORT,$XHTTP_PORT,$PANEL_PORT"
    fi
    [[ $OPT_FASTLY == y ]] && fastly_ports=$XHTTP_PORT
    local front_src=$FRONT_IPS
    if chain_on && [[ " $FRONT_IPS " != *" $CHAIN_RELAY "* ]]; then front_src+=" $CHAIN_RELAY"; fi
    cat >"$FW_CONF" <<EOF
# written by setup-v2.sh
CF_PORTS="$cf_ports"
FASTLY_PORTS="$fastly_ports"
EXTRA_SOURCES="$extra_src"
EXTRA_PORTS="$extra_ports"
FRONT_SOURCES="$front_src"
FRONT_PORTS="${FRONT_IPS:+$FRONT_REALITY_PORT}"
EOF
    write_fw_helper
    "$FW_HELPER" --force
    ok "CDN-only rules added; refreshed weekly by $FW_CRON"

    # remove rules that open the CDN ports (and the old ones: 2083 XHTTP, 8000 panel) to everybody
    local p
    if [[ -n $FRONT_IPS ]]; then ok "Port $FRONT_REALITY_PORT/tcp open only for: $front_src"; fi
    for p in "$XHTTP_PORT" "$WS_PORT" "$PANEL_PORT" "$BRIDGE_REALITY_PORT" "$FRONT_REALITY_PORT" "$ECH_PORT" 2083 8000; do
        ufw delete allow "$p/tcp" >/dev/null 2>&1 || true
        if [[ $p != 443 && $p != 8443 ]]; then ufw delete allow "$p" >/dev/null 2>&1 || true; fi
    done
    if ufw status | grep -qE "^$XHTTP_PORT +ALLOW +Anywhere"; then
        warn "ufw has a rule '$XHTTP_PORT' for TCP and UDP together, open to everyone. It is left alone because"
        info "a UDP VPN may use it. If nothing uses UDP $XHTTP_PORT:  ufw delete allow $XHTTP_PORT"
    fi
    ok "Removed 'open to everyone' TCP rules for $XHTTP_PORT, $WS_PORT, $PANEL_PORT, 2083 and 8000 (if there were any)"

    if [[ $OPT_REALITY == y ]]; then
        ufw allow "$REALITY_PORT/tcp" >/dev/null
        ok "Direct Reality port $REALITY_PORT/tcp open to everyone"
    else
        ufw delete allow "$REALITY_PORT/tcp" >/dev/null 2>&1 || true
    fi
    if [[ $OPT_NOTLS == y ]]; then
        ufw allow "$NOTLS_PORT/tcp" >/dev/null
        ok "No-TLS port $NOTLS_PORT/tcp open to everyone"
    elif [[ -n $NOTLS_PORT && $NOTLS_PORT != 80 ]]; then
        # the road was switched off again: close its port (port 80 is asked about below)
        ufw delete allow "$NOTLS_PORT/tcp" >/dev/null 2>&1 || true
    fi

    if ufw status | grep -qE '^80(/tcp)? +ALLOW'; then
        info "Port 80 is open. It was only needed for the old certificate method (HTTP check)."
        if [[ $OPT_NOTLS == y && $NOTLS_PORT == 80 ]]; then
            info "It is your No-TLS port, so it stays open."
        elif ask_yn "Close port 80? (the certificate renews over DNS)" y; then
            ufw delete allow 80/tcp >/dev/null 2>&1 || true
            ufw delete allow 80 >/dev/null 2>&1 || true
            ok "Port 80 closed"
        fi
    fi

    if ! ufw status | grep -q 'Status: active'; then
        if ask_yn "ufw is not active. Turn it on now? (SSH $SSH_PORT is allowed)" y; then
            ufw --force enable >/dev/null
        fi
    fi
    echo
    ufw status | sed 's/^/    /'

    local hz="$XHTTP_PORT, $WS_PORT, $PANEL_PORT"
    local hz_old="8000, 2083"
    if [[ $OPT_ECH == y ]]; then
        hz="$hz, $ECH_PORT"
        if [[ $ECH_PORT == 2083 ]]; then hz_old=8000; fi
    fi
    [[ $OPT_REALITY == y ]] && hz="$hz, $REALITY_PORT"
    [[ $OPT_NOTLS == y ]] && hz="$hz, $NOTLS_PORT"
    [[ $SCENARIO == bridge ]] && hz="$hz, $BRIDGE_REALITY_PORT"
    [[ -n $FRONT_IPS ]] && hz="$hz, $FRONT_REALITY_PORT"
    todo "Hetzner Cloud Console → Firewalls (only if a firewall is attached to this server):" \
         "  • Inbound TCP $SSH_PORT and $hz must be allowed (source: any)." \
         "    ufw on the server does the CDN-only filtering, so 'any' is fine here." \
         "  • Remove inbound TCP rules you no longer need: $hz_old, and 80 if you closed it." \
         "  • Keep the UDP ports of AmneziaWG/OpenVPN if you use them." \
         "No Hetzner firewall attached? Then there is nothing to do."
    wait_user
}

step_owner() {
    step "Owner (admin) account"
    local url="https://$SUB_FQDN:$PANEL_PORT$DASH_PATH"
    if [[ $NEW_PANEL -eq 0 ]] && ask_yn "Do you already have an owner/admin login for this panel?" y; then
        info "Dashboard address from now on: $url"
        return 0
    fi
    info "Creating a one-time key (valid 5 minutes):"
    pasarguard cli generate-temp-key || warn "Could not create the key. Run: pasarguard cli generate-temp-key"
    todo "Open  $url" \
         "Choose Owner access → Create owner → paste the key above →" \
         "pick a username and a strong password." \
         "Key expired? Run: pasarguard cli generate-temp-key"
    wait_user
}

step_node() {
    step "PasarGuard node (runs the Xray core)"
    find_node_ctr
    if [[ -z $NODE_CTR && ! -f $NODE_ENV ]]; then
        warn "The PasarGuard node is not installed."
        ask_yn "Install it now with the official PasarGuard script? (accept the defaults)" y \
            || die "The node is needed. See howto.md."
        local src
        src=$(fetch https://github.com/PasarGuard/scripts/raw/main/pg-node.sh) \
            || die "Could not download the node installer from GitHub (4 tries). Check this server's internet connection."
        run_installer "$src" install
        NEW_NODE=1
        sleep 5
        find_node_ctr
    fi
    if [[ -n $NODE_CTR ]]; then ok "Node container: $NODE_CTR"; else warn "No running node container found (docker ps)."; fi

    local apikey port proto apiport count=""
    apikey=$(get_env "$NODE_ENV" API_KEY)
    port=$(get_env "$NODE_ENV" SERVICE_PORT)
    proto=$(get_env "$NODE_ENV" SERVICE_PROTOCOL)
    apiport=$(get_env "$NODE_ENV" API_PORT)

    if need_api && api GET "/api/nodes"; then
        count=$(jq '(.nodes // .) | length' <<<"$API_BODY" 2>/dev/null || true)
        if [[ ${count:-0} -gt 0 ]]; then
            ok "The panel already has $count node(s): $(jq -r '[(.nodes // .)[] | "\(.name) (\(.status // "?"))"] | join(", ")' <<<"$API_BODY" 2>/dev/null || true)"
            return 0
        fi
        if api GET "/api/cores"; then
            local core_id body
            core_id=$(jq -r '.cores[0].id // empty' <<<"$API_BODY")
            tmpd
            if [[ -n $core_id && -s $NODE_CERT ]]; then
                jq -n --arg name main --arg key "$apikey" --arg proto "${proto:-grpc}" \
                    --argjson port "${port:-62050}" --argjson core "$core_id" --rawfile ca "$NODE_CERT" \
                    --arg apiport "$apiport" \
                    '{name:$name, address:"127.0.0.1", port:$port, connection_type:$proto, server_ca:$ca,
                      keep_alive:60, core_config_id:$core, api_key:$key, usage_coefficient:1}
                     + (if $apiport != "" then {api_port: ($apiport | tonumber)} else {} end)' >"$TMPD/node.json"
                if api POST "/api/node" "@$TMPD/node.json"; then
                    ok "Node 'main' added to the panel (127.0.0.1:${port:-62050}, ${proto:-grpc})"
                    return 0
                fi
                warn "Could not add the node through the API: $(api_err)"
            fi
        fi
    fi

    if [[ $NEW_NODE -eq 1 || ${count:-0} -eq 0 ]]; then
        if [[ $NEW_NODE -eq 0 ]] && ask_yn "Is the node already added in the dashboard and green (connected)?" y; then
            return 0
        fi
        echo
        info "Node certificate (copy everything from BEGIN to END):"
        if [[ -s $NODE_CERT ]]; then sed 's/^/    /' "$NODE_CERT"; else warn "Not found: $NODE_CERT"; fi
        todo "Dashboard → Nodes → Create Node:" \
             "  Name: main   Address: 127.0.0.1   Port: ${port:-62050}" \
             "  Connection type: ${proto:-grpc} (must match SERVICE_PROTOCOL in $NODE_ENV)" \
             "  Certificate (server CA): the block printed above" \
             "  API key: ${apikey:-<see API_KEY in $NODE_ENV>}" \
             "  Core config: the default one" \
             "Save and wait until the node is green. Red? See howto.md, Troubleshooting."
        wait_user
    fi
    return 0
}

step_keys() {
    step "Keys and targets"
    [[ -n $WS_PATH ]]    || WS_PATH="/ws-$(randhex 6)"
    [[ -n $XHTTP_PATH ]] || XHTTP_PATH="/xh-$(randhex 6)"
    info "Paths are like passwords for the CDN roads. Keep the current ones so existing entries still match."
    ask WS_PATH    "WS path" "$WS_PATH"
    ask XHTTP_PATH "XHTTP path" "$XHTTP_PATH"
    save_state
    find_node_ctr

    reality_keys

    if [[ $OPT_NOTLS == y ]]; then
        if [[ -n $ENC_DEC && -n $ENC_ENC ]]; then
            ok "Keeping the saved VLESS Encryption keys (existing No-TLS entries keep working)"
        else
            [[ -n $NODE_CTR ]] || die "No node container to run 'xray vlessenc'. Install the node first."
            local out
            out=$(docker exec "$NODE_CTR" xray vlessenc 2>/dev/null || true)
            # two pairs are printed; the first uses X25519 authentication (short keys, short links)
            ENC_DEC=$(sed -n 's/^"decryption": "\(.*\)"$/\1/p' <<<"$out" | head -n1)
            ENC_ENC=$(sed -n 's/^"encryption": "\(.*\)"$/\1/p' <<<"$out" | head -n1)
            if [[ -z $ENC_DEC || -z $ENC_ENC ]]; then
                warn "This node's Xray has no 'xray vlessenc' (too old?). Update it: pg-node core-update --version latest"
                warn "The No-TLS road is left out for now. Run the script again after the update."
                OPT_NOTLS=n
                derive
            else
                ok "VLESS Encryption keys created (X25519 authentication, post-quantum key exchange)"
            fi
        fi
    fi
    save_state
    reality_check_iran
    return 0
}

# step_realitykeys   only the Reality part of step_keys, for --reality
step_realitykeys() {
    step "Reality: target and keys"
    find_node_ctr
    reality_keys
    save_state
    reality_check_iran
    return 0
}

# reality_keys   target of direct Reality, private key and short ID (needs NODE_CTR)
reality_keys() {
    if [[ $OPT_REALITY == y ]]; then
        info ""
        info "Direct Reality pretends to be another website (the target). Best: a boring site at the same"
        info "provider as this server, NOT blocked in Iran, TLS 1.3 + HTTP/2, not behind Cloudflare."
        info "www.libreoffice.org is hosted at Hetzner. Another provider? howto.md, section 7b, shows how to find one."
        info "Avoid the targets everyone copies (www.microsoft.com, www.apple.com)."
        pick_target R_TARGET "direct Reality (port $REALITY_PORT)" "${R_TARGET:-www.libreoffice.org}"
    fi

    if need_reality; then
        if [[ -n $R_PRIV ]] && ask_yn "Keep the saved Reality private key and short ID (existing entries keep working)?" y; then
            :
        else
            local pasted
            ask pasted "Paste an existing Reality private key to keep old entries working (empty = make a new one)" ""
            if [[ -n $pasted ]]; then
                R_PRIV=$pasted
                ask R_SID "Its short ID" "$R_SID"
            else
                [[ -n $NODE_CTR ]] || die "No node container to run 'xray x25519'. Install the node first."
                R_PRIV=$(docker exec "$NODE_CTR" xray x25519 | awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}')
                [[ -n $R_PRIV ]] || die "Could not read the private key from 'xray x25519'."
                R_SID=$(randhex 8)
                ok "New Reality key pair and short ID created (the panel works out the public key itself)"
            fi
        fi
        [[ -n $R_SID ]] || R_SID=$(randhex 8)
    fi
    return 0
}

# reality_check_iran   asks to open the target websites from Iran
reality_check_iran() {
    if need_reality; then
        local lines=("Ask someone in Iran to open these WITHOUT VPN, on mobile data and home internet:")
        [[ $OPT_REALITY == y ]] && lines+=("  https://$R_TARGET   (direct Reality target)")
        [[ $SCENARIO == bridge ]] && lines+=("  https://$BR_TARGET   (bridge Reality target)")
        [[ -n $FRONT_IPS ]] && lines+=("  https://$FRONT_TARGET   (Reality target of the front server)")
        lines+=("They must load. (Or: check-host.net → HTTP check → look at the Iran nodes.)"
                "If one is blocked, run the script again and pick another target.")
        todo "${lines[@]}"
        wait_user
    fi
    return 0
}

build_core_config() {  # writes $OUT_DIR/core-config.json
    mkdir -p "$OUT_DIR"
    jq -n --arg cdn "$CDN_FQDN" --arg ws "$WS_PATH" --arg xh "$XHTTP_PATH" \
        --arg crt "$CERT_DIR/fullchain.pem" --arg key "$CERT_DIR/privkey.pem" \
        --argjson wsp "$WS_PORT" --argjson xhp "$XHTTP_PORT" \
        --arg reality "$OPT_REALITY" --arg rt "$R_TARGET" --argjson rp "$REALITY_PORT" \
        --arg rk "$R_PRIV" --arg rs "$R_SID" \
        --arg scenario "$SCENARIO" --arg bt "$BR_TARGET" --argjson bp "$BRIDGE_REALITY_PORT" \
        --arg notls "$OPT_NOTLS" --argjson np "${NOTLS_PORT:-8080}" --arg nh "$NOTLS_HOST" \
        --arg fips "$FRONT_IPS" --arg ft "$FRONT_TARGET" --argjson fp "$FRONT_REALITY_PORT" \
        --arg dec "$ENC_DEC" --arg enc "$ENC_ENC" '
      def sniff: { enabled: true, destOverride: ["http", "tls", "quic"] };
      def tls($alpn): { serverName: $cdn, minVersion: "1.2", alpn: $alpn,
                        certificates: [ { certificateFile: $crt, keyFile: $key } ] };
      def reality($tag; $port; $t): {
        tag: $tag, listen: "::", port: $port, protocol: "vless",
        settings: { clients: [], decryption: "none", flow: "xtls-rprx-vision" },
        streamSettings: { network: "tcp", security: "reality",
          realitySettings: { show: false, target: ($t + ":443"), serverNames: [$t],
                             privateKey: $rk, shortIds: [$rs] } },
        sniffing: sniff };
      {
        log: { loglevel: "warning" },
        inbounds: (
          [ { tag: "VLESS_XHTTP_TLS", listen: "::", port: $xhp, protocol: "vless",
              settings: { clients: [], decryption: "none" },
              streamSettings: { network: "xhttp", xhttpSettings: { path: $xh, mode: "auto" },
                                security: "tls", tlsSettings: tls(["h2", "http/1.1"]) },
              sniffing: sniff },
            { tag: "VLESS_WS_TLS", listen: "::", port: $wsp, protocol: "vless",
              settings: { clients: [], decryption: "none" },
              streamSettings: { network: "ws", wsSettings: { path: $ws, host: $cdn },
                                security: "tls", tlsSettings: tls(["http/1.1"]) },
              sniffing: sniff } ]
          + (if $reality == "y" then [ reality("VLESS_REALITY"; $rp; $rt) ] else [] end)
          + (if $scenario == "bridge" then [ reality("VLESS_REALITY_IR"; $bp; $bt) ] else [] end)
          + (if $fips != "" then [ reality("VLESS_REALITY_FRONT"; $fp; $ft) ] else [] end)
          + (if $notls == "y" then [
              { tag: "VLESS_ENC_HTTP", listen: "::", port: $np, protocol: "vless",
                settings: { clients: [], decryption: $dec, encryption: $enc },
                streamSettings: { network: "tcp", security: "none",
                  tcpSettings: { header: { type: "http",
                    request:  { version: "1.1", method: "GET", path: ["/"], headers: { Host: [$nh] } },
                    response: { version: "1.1", status: "200", reason: "OK" } } } },
                sniffing: sniff } ] else [] end)
        ),
        outbounds: [ { tag: "DIRECT", protocol: "freedom" }, { tag: "BLOCK", protocol: "blackhole" } ],
        routing: { domainStrategy: "IPIfNonMatch", rules: [
          { type: "field", ip: ["geoip:private"], outboundTag: "BLOCK" },
          { type: "field", protocol: ["bittorrent"], outboundTag: "BLOCK" },
          { type: "field", ip: ["geoip:ir"], outboundTag: "BLOCK" },
          { type: "field", domain: ["regexp:.*\\.ir$"], outboundTag: "BLOCK" } ] }
      }' >"$OUT_DIR/core-config.json"
    chmod 600 "$OUT_DIR/core-config.json"
}

# --- JSON transforms (also run by --selftest) -----------------------------------------------------------

# tf_core_merge NEW OLD_CORE_RESPONSE -> NEW plus the old inbounds whose tag and port are both unused.
# Inbounds of this script that are missing in NEW belong to a switched-off road and are never kept.
tf_core_merge() {
    jq --slurpfile old "$2" --argjson managed "$MANAGED_TAGS" '
        (.inbounds | map(.tag)) as $tags | (.inbounds | map(.port)) as $ports
        | .inbounds += [ ($old[0].config.inbounds // [])[]
              | select(((.tag as $t | ($tags + $managed) | index($t)) | not)
                       and ((.port as $p | $ports | index($p)) | not)) ]' "$1"
}

# tf_off NEW OLD_CORE_RESPONSE -> names of this script's inbounds that run now but are missing in NEW
tf_off() {
    jq -r --slurpfile new "$1" --argjson managed "$MANAGED_TAGS" '
        ($new[0].inbounds | map(.tag)) as $tags
        | [ (.config.inbounds // [])[].tag
            | select(. as $t | ($managed | index($t)) and (($tags | index($t)) | not)) ] | join(", ")' "$2"
}

# tf_probe SUBSCRIPTION INDEX PORT -> client config (one line) with only this entry, offered as local SOCKS port
tf_probe() {
    jq -c --argjson i "$2" --argjson port "$3" '
        .[$i] | { log: { loglevel: "warning" },
                  inbounds: [ { tag: "probe", listen: "127.0.0.1", port: $port, protocol: "socks",
                                settings: { auth: "noauth", udp: false } } ],
                  outbounds: .outbounds }' "$1"
}

# tf_settings SETTINGS_RESPONSE PREFIX JSON(y|n) PATTERN -> body for PUT /api/settings
tf_settings() {
    jq --arg p "$2" --arg json "$3" --arg pat "$4" '
        .subscription
        | .url_prefix = $p
        | if $json == "y" and ((.rules // []) | any(.target == "xray" and (.pattern | test("2rayNG"))) | not) then
            .rules = ( ((.rules // []) | map(select(.pattern != "^.*")))
                       + [ { pattern: $pat, target: "xray" } ]
                       + ((.rules // []) | map(select(.pattern == "^.*"))) )
          else . end
        | { subscription: . }' "$1"
}

# tf_template XRAY_TEMPLATE -> the template with our four routing rules first (safe to apply twice)
tf_template() {
    jq '
        (.outbounds | map(select(.protocol == "freedom"))[0].tag) as $d
        | (.outbounds | map(select(.protocol == "blackhole"))[0].tag) as $b
        | if ($d == null or $b == null) then error("no freedom/blackhole outbound in the template") else . end
        | .routing = ((.routing // {}) | .rules = (
            [ { type: "field", ruleTag: "pgv2-quic",      network: "udp", port: "443", outboundTag: $b },
              { type: "field", ruleTag: "pgv2-private",   ip: ["geoip:private"], outboundTag: $d },
              { type: "field", ruleTag: "pgv2-ir-domain", domain: ["geosite:category-ir", "regexp:.*\\.ir$"], outboundTag: $d },
              { type: "field", ruleTag: "pgv2-ir-ip",     ip: ["geoip:ir"], outboundTag: $d } ]
            + ((.rules // []) | map(select(((.ruleTag // "") | startswith("pgv2-")) | not)))))' "$1"
}

# tf_stale HOSTS CORE_CONFIG -> active hosts whose inbound is gone, that use an old address of this server or of
# a front server, or that show the server IP in hidden mode
tf_stale() {
    jq -c --slurpfile core "$2" --arg hidden "$HIDDEN" --arg ip4 "$IPV4" --arg ip6 "${IPV6:-none}" --arg old "$OLD_IPS" \
        --arg fips "$FRONT_IPS$(if chain_on; then printf ' %s' "$CHAIN_IPS"; fi)" '
        ($core[0].inbounds | map(.tag)) as $tags
        | ($old | split(" ")) as $gone
        | ($fips | split(" ")) as $fronts
        | .[] | select(.is_disabled | not)
        | select(((.inbound_tag as $t | $tags | index($t)) | not)
                 or ((.address // []) | any(. as $a | ($gone | index($a)) != null))
                 or (.inbound_tag == "VLESS_REALITY_FRONT" and ((.address // []) | any(. as $a | ($fronts | index($a)) == null)))
                 or ($hidden == "y" and ((.address // []) | any(. == $ip4 or . == $ip6))))' "$1"
}

step_core() {
    step "Xray core config"
    build_core_config
    ok "Written: $OUT_DIR/core-config.json"
    info "Inbounds: $(jq -r '[.inbounds[] | "\(.tag):\(.port)"] | join("  ")' "$OUT_DIR/core-config.json")"

    local other
    other=$(ss -ltnp "sport = :$XHTTP_PORT" 2>/dev/null | grep LISTEN | grep -v -i xray || true)
    if [[ -n $other ]]; then
        warn "Another program already listens on TCP $XHTTP_PORT. Xray needs that port:"
        sed 's/^/    /' <<<"$other"
        ask_yn "Continue anyway?" n || die "Free TCP port $XHTTP_PORT first."
    fi

    local pushed=0
    if need_api && api GET "/api/cores"; then
        tmpd
        printf '%s' "$API_BODY" >"$TMPD/cores.json"
        local n core_id
        n=$(jq '.cores | length' "$TMPD/cores.json")
        core_id=$(jq -r '.cores[0].id // empty' "$TMPD/cores.json")
        if [[ $n -gt 1 ]]; then
            info "The panel has several core configs:"
            jq -r '.cores[] | "      id \(.id): \(.name)"' "$TMPD/cores.json"
            ask core_id "Which id runs on this server's node?" "$core_id"
        fi
        if [[ -n $core_id ]] && jq -e --argjson id "$core_id" '.cores[] | select(.id == $id)' "$TMPD/cores.json" >"$TMPD/core-old.json"; then
            local bak
            bak="$OUT_DIR/core-config.before-$(date +%Y%m%d%H%M%S).json"
            jq '.config' "$TMPD/core-old.json" >"$bak"
            chmod 600 "$bak"
            info "Current core config saved as $bak"

            # inbounds of the current config that this script does not create
            local extras off
            off=$(tf_off "$OUT_DIR/core-config.json" "$TMPD/core-old.json")
            if [[ -n $off ]]; then ok "Switched off and removed from the config: $off"; fi
            extras=$(jq -r --slurpfile new "$OUT_DIR/core-config.json" --argjson managed "$MANAGED_TAGS" '
                (($new[0].inbounds | map(.tag)) + $managed) as $tags | ($new[0].inbounds | map(.port)) as $ports
                | [ (.config.inbounds // [])[] | select((.tag as $t | $tags | index($t)) | not) ]
                | map("\(.tag) (port \(.port))" + (if (.port as $p | $ports | index($p)) then " PORT CLASH" else "" end))
                | join(", ")' "$TMPD/core-old.json")
            cp "$OUT_DIR/core-config.json" "$TMPD/core-new.json"
            if [[ -n $extras ]]; then
                info "Your current config has inbounds this script does not manage: $extras"
                info "(The old Reality on 443 and XHTTP on 2083 are replaced by the new layout; do not keep those.)"
                if ask_yn "Keep the ones without a port clash in the new config?" n; then
                    tf_core_merge "$OUT_DIR/core-config.json" "$TMPD/core-old.json" >"$TMPD/core-new.json"
                    cp "$TMPD/core-new.json" "$OUT_DIR/core-config.json"
                    chmod 600 "$OUT_DIR/core-config.json"
                    ok "Kept. Remember: ufw only opens the ports this script knows about."
                fi
            fi
            jq --slurpfile c "$TMPD/core-new.json" \
                '{name: .name, config: $c[0],
                  exclude_inbound_tags: (.exclude_inbound_tags // []),
                  fallbacks_inbound_tags: (.fallbacks_inbound_tags // [])}' "$TMPD/core-old.json" >"$TMPD/core-body.json"
            if api PUT "/api/core/$core_id?restart_nodes=true" "@$TMPD/core-body.json"; then
                ok "Core config saved in the panel and sent to the node"
                pushed=1
            else
                warn "The panel refused the core config: $(api_err)"
            fi
        fi
    fi

    if [[ $pushed -eq 0 ]]; then
        echo
        sed 's/^/    /' "$OUT_DIR/core-config.json"
        todo "Dashboard → Nodes → Core Configs → edit the default config →" \
             "replace EVERYTHING with the JSON printed above → Save." \
             "  (Same file on the server: $OUT_DIR/core-config.json." \
             "   On your PC you can fetch it with: scp root@$IPV4:$OUT_DIR/core-config.json .)" \
             "  If your current config has other inbounds you still need, add them back."
        wait_user
    fi

    local i
    for i in $(seq 1 20); do
        ss -ltn "sport = :$XHTTP_PORT" 2>/dev/null | grep -q LISTEN && break
        sleep 2
    done
    if ss -ltn "sport = :$XHTTP_PORT" | grep -q LISTEN; then
        ok "Xray listens on port $XHTTP_PORT"
    else
        warn "Nothing listens on TCP $XHTTP_PORT yet. Check that Xray started cleanly:  pg-node logs"
        warn "(Common reasons: node not connected, certificate path wrong, port already in use.)"
        ask_yn "Continue anyway?" n || die "Fix the core first, then run: bash $0 --only core"
    fi
}

step_group() {
    step "Group: which inbounds the users get"
    [[ -s $OUT_DIR/core-config.json ]] || build_core_config
    local tags_json
    tags_json=$(jq -c '[.inbounds[].tag]' "$OUT_DIR/core-config.json")
    if need_api && api GET "/api/groups"; then
        local gid
        gid=$(jq -r --arg n "$GROUP_NAME" '[.groups[] | select(.name == $n)][0].id // empty' <<<"$API_BODY")
        if [[ -n $gid ]]; then
            if api PUT "/api/group/$gid" "$(jq -nc --arg n "$GROUP_NAME" --argjson t "$tags_json" '{name:$n, inbound_tags:$t, is_disabled:false}')"; then
                ok "Group '$GROUP_NAME' now has: $(jq -r 'join(", ")' <<<"$tags_json")"
                return 0
            fi
        else
            if api POST "/api/group" "$(jq -nc --arg n "$GROUP_NAME" --argjson t "$tags_json" '{name:$n, inbound_tags:$t, is_disabled:false}')"; then
                ok "Group '$GROUP_NAME' created with: $(jq -r 'join(", ")' <<<"$tags_json")"
                info "New users must be put in this group (Users → Create User → Group)."
                return 0
            fi
        fi
        warn "Could not save the group through the API: $(api_err)"
    fi
    todo "Dashboard → Groups → '$GROUP_NAME' (create it if missing) → tick exactly these inbounds:" \
         "  $(jq -r 'join(", ")' <<<"$tags_json")" \
         "Untick inbounds that no longer exist."
    wait_user
}

# All hosts this setup wants, as a JSON array, in the order the apps should show them.
desired_hosts() {
    jq -n --arg cdn "$CDN_FQDN" --arg ws "$WS_PATH" --argjson xhp "$XHTTP_PORT" --argjson wsp "$WS_PORT" \
        --arg reality "$OPT_REALITY" --argjson rp "$REALITY_PORT" --arg ip4 "$IPV4" \
        --arg notls "$OPT_NOTLS" --argjson np "${NOTLS_PORT:-8080}" \
        --arg scenario "$SCENARIO" --arg bips "$BRIDGE_IPS" --argjson irp "${IR_REALITY_PORT:-443}" \
        --arg irtls "$IR_TLS_FQDN" --argjson irtp "${IR_TLS_PORT:-8443}" \
        --arg fips "$FRONT_IPS" --argjson fport "${FRONT_PORT:-443}" \
        --arg cips "$(if chain_on; then printf '%s' "$CHAIN_IPS"; fi)" '
      def h($remark; $tag; $addr; $port):
        { remark: $remark, inbound_tag: $tag, address: [$addr], port: $port, sni: [], host: [], path: null,
          security: "inbound_default", alpn: [], fingerprint: "chrome", is_disabled: false };
      (
        (if $scenario == "bridge" then
           ( $bips | split(" ") | map(select(length > 0)) | to_entries
             | map(h("🇮🇷 Bridge Reality" + (if .key > 0 then " \(.key + 1)" else "" end); "VLESS_REALITY_IR"; .value; $irp)) )
           + (if $irtls != "" then
                [ h("🇮🇷 Bridge TLS"; "VLESS_XHTTP_TLS"; $irtls; $irtp)
                  + { sni: [$irtls], host: [$irtls], security: "tls", alpn: ["h2"] } ]
              else [] end)
         else [] end)
        + ( $fips | split(" ") | map(select(length > 0)) | to_entries
            | map(h("🛡️ Reality" + (if .key > 0 then " \(.key + 1)" else "" end); "VLESS_REALITY_FRONT"; .value; $fport)) )
        + ( $cips | split(" ") | map(select(length > 0)) | to_entries
            | map(h("🇮🇷 Bridge" + (if .key > 0 then " \(.key + 1)" else "" end); "VLESS_REALITY_FRONT"; .value; 443)) )
        + [ h("☁️ CDN XHTTP"; "VLESS_XHTTP_TLS"; $cdn; $xhp) + { sni: [$cdn], host: [$cdn], security: "tls", alpn: ["h2"] },
            h("☁️ CDN WS"; "VLESS_WS_TLS"; $cdn; $wsp)
              + { sni: [$cdn], host: [$cdn], security: "tls", path: ($ws + "?ed=2560") } ]
        + (if $reality == "y" then [ h("🚀 Reality"; "VLESS_REALITY"; $ip4; $rp) ] else [] end)
        + (if $notls == "y" then [ h("🧱 No-TLS"; "VLESS_ENC_HTTP"; $ip4; $np) + { security: "none", fingerprint: "" } ] else [] end)
      ) | to_entries
        # order in the apps: bridge, front server, CDN (1..), extra Cloudflare addresses (21..), Fastly (41..), then the
        # roads that show the server IP
        | map(.value + { priority: (if .value.inbound_tag == "VLESS_REALITY" then 60
                                    elif .value.inbound_tag == "VLESS_ENC_HTTP" then 61
                                    else (.key + 1) end) })'
}

print_hosts_table() {  # print_hosts_table FILE(json array)
    printf '    %-22s %-18s %-26s %-6s %-26s %-10s %-9s %s\n' Remark Inbound Address Port "SNI = Host" ALPN Security Path
    printf '    %s\n' "$(printf '%.0s─' $(seq 1 132))"
    local r t a p s al sec path
    while IFS=$'\t' read -r r t a p s al sec path; do
        printf '    %-22s %-18s %-26s %-6s %-26s %-10s %-9s %s\n' "$r" "$t" "$a" "$p" "$s" "$al" "$sec" "$path"
    done < <(jq -r '.[] | [ .remark, .inbound_tag, (.address | join(",")), (.port | tostring),
                           ((.sni | join(",")) | if . == "" then "(inbound)" else . end),
                           ((.alpn | join(",")) | if . == "" then "-" else . end),
                           (if .security == "inbound_default" then "default" else .security end),
                           (.path // "-") ] | @tsv' "$1")
}

# upsert_host JSON  -> creates the host, or updates the one with the same remark (other settings are kept)
upsert_host() {
    local d=$1 remark id
    remark=$(jq -r '.remark' <<<"$d")
    id=$(jq -r --arg r "$remark" '[.[] | select(.remark == $r)][0].id // empty' "$TMPD/hosts.json")
    if [[ -n $id ]]; then
        jq --arg r "$remark" --argjson d "$d" '[.[] | select(.remark == $r)][0] + $d' "$TMPD/hosts.json" >"$TMPD/host-body.json"
        if api PUT "/api/host/$id" "@$TMPD/host-body.json"; then ok "Host updated: $remark"; return 0; fi
    else
        printf '%s' "$d" >"$TMPD/host-body.json"
        if api POST "/api/host/" "@$TMPD/host-body.json"; then ok "Host created: $remark"; return 0; fi
    fi
    warn "Could not save host '$remark': $(api_err)"
    return 1
}

# disable_host HOST_JSON   The bulk call only needs the id. A normal update is refused ("... not found") when the
# inbound of the entry no longer exists, which is exactly the case after a road was switched off.
disable_host() {
    local id
    id=$(jq -r '.id' <<<"$1")
    api POST "/api/hosts/bulk/disable" "{\"ids\": [$id]}" && return 0
    api PUT "/api/host/$id" "$(jq -c '.is_disabled = true' <<<"$1")"
}

load_hosts() {  # fills $TMPD/hosts.json from the panel
    tmpd
    api GET "/api/hosts" || return 1
    printf '%s' "$API_BODY" >"$TMPD/hosts.json"
    jq -e 'type == "array"' "$TMPD/hosts.json" >/dev/null 2>&1
}

step_hosts() {
    step "Hosts: the entries the apps show"
    tmpd
    desired_hosts >"$TMPD/desired.json"
    info "What each entry is for:"
    [[ $SCENARIO == bridge ]] && info "  🇮🇷 Bridge …   through the Iranian VPS. Fastest in Iran and the only road in a full shutdown."
    [[ -n $FRONT_IPS ]] && info "  🛡️ Reality    through the front server abroad. Fast, no CDN, this server stays hidden."
    if chain_on; then info "  🇮🇷 Bridge     through the Iranian server and the relay abroad. This server stays hidden."; fi
    info "  ☁️ CDN XHTTP  through Cloudflare on port 443. The main road for setup A."
    info "  ☁️ CDN WS     through Cloudflare on port $WS_PORT. For old apps without XHTTP."
    [[ $OPT_REALITY == y ]] && info "  🚀 Reality    straight to the server IP. Fast, shows the IP."
    [[ $OPT_NOTLS == y ]]   && info "  🧱 No-TLS     straight to the server IP without TLS. For when TLS is disturbed."
    echo
    print_hosts_table "$TMPD/desired.json"
    echo

    local done_api=0
    if need_api && load_hosts; then
        local n i fail=0
        n=$(jq 'length' "$TMPD/desired.json")
        for ((i = 0; i < n; i++)); do
            upsert_host "$(jq -c ".[$i]" "$TMPD/desired.json")" || fail=1
        done
        if [[ $fail -eq 0 ]]; then done_api=1; fi

        # entries that point to inbounds that no longer exist, or that show the server IP in hidden mode
        if load_hosts; then
            [[ -s $OUT_DIR/core-config.json ]] || build_core_config
            local stale
            stale=$(tf_stale "$TMPD/hosts.json" "$OUT_DIR/core-config.json")
            if [[ -n $stale ]]; then
                warn "These entries are still active but no longer fit (inbound gone, an old address, or they show the server IP):"
                jq -r '"      \(.remark)  →  \((.address // []) | join(","))  (\(.inbound_tag))"' <<<"$stale"
                if ask_yn "Disable them? (they stay in the dashboard, switched off)" y; then
                    local h
                    while read -r h; do
                        [[ -n $h ]] || continue
                        if disable_host "$h"; then
                            ok "Disabled: $(jq -r '.remark' <<<"$h")"
                        else
                            warn "Could not disable $(jq -r '.remark' <<<"$h"): $(api_err)"
                            info "Delete it by hand: Dashboard → Hosts. If its inbound is gone, the panel no longer"
                            info "gives this entry to any app, so it does no harm until then."
                        fi
                    done <<<"$stale"
                fi
            fi
        fi
    fi

    if [[ $done_api -eq 0 ]]; then
        local lines=(
            "Dashboard → Hosts: edit or add the hosts so they look like the table above."
            "  • SNI and Host are the same value. Fingerprint: chrome. '(inbound)' = leave SNI empty."
            "  • Order them as in the table (apps use the first entry by default)."
        )
        if [[ $HIDDEN == y ]]; then
            lines+=("  • DELETE or disable every host whose address is the server IP ($IPV4${IPV6:+ / $IPV6})."
                    "    In hidden mode no host may contain the server IP.")
        fi
        todo "${lines[@]}"
        wait_user
    fi
    return 0
}

step_subscription() {
    step "Subscription settings"
    local prefix="https://$SUB_FQDN:$PANEL_PORT" did=0
    local pat='^([Vv]2rayNG|[Vv]2rayN)'
    if need_api && api GET "/api/settings"; then
        tmpd
        printf '%s' "$API_BODY" >"$TMPD/settings.json"
        tf_settings "$TMPD/settings.json" "$prefix" "$OPT_JSON" "$pat" >"$TMPD/settings-body.json"
        if api PUT "/api/settings" "@$TMPD/settings-body.json"; then
            ok "Subscription URL prefix: $prefix"
            [[ $OPT_JSON == y ]] && ok "v2rayNG and v2rayN now get the Xray JSON format"
            did=1
        else
            warn "Could not save the subscription settings: $(api_err)"
        fi
    fi
    if [[ $did -eq 0 ]]; then
        local lines=("Dashboard → Settings → Subscriptions:"
                     "  • URL prefix:  $prefix"
                     "  • Use a neutral profile title (no real names).")
        if [[ $OPT_JSON == y ]]; then
            lines+=("  • Rules: add a rule ABOVE the last catch-all rule:"
                    "      pattern  $pat     target  xray")
        fi
        todo "${lines[@]}"
        wait_user
    fi

    [[ $OPT_JSON == y ]] || return 0

    # routing rules inside the Xray JSON template
    local tdone=0
    if need_api && api GET "/api/client_templates?template_type=xray_subscription"; then
        tmpd
        printf '%s' "$API_BODY" >"$TMPD/templates.json"
        local tid
        tid=$(jq -r '([.templates[] | select(.is_default)] + .templates)[0].id // empty' "$TMPD/templates.json")
        if [[ -n $tid ]] && jq -r --argjson id "$tid" '.templates[] | select(.id == $id) | .content' "$TMPD/templates.json" >"$TMPD/tpl.json" \
            && jq -e . "$TMPD/tpl.json" >/dev/null 2>&1; then
            mkdir -p "$OUT_DIR"
            cp "$TMPD/tpl.json" "$OUT_DIR/xray-template.before-$(date +%Y%m%d%H%M%S).json"
            if tf_template "$TMPD/tpl.json" >"$TMPD/tpl-new.json" 2>/dev/null; then
                cp "$TMPD/tpl-new.json" "$OUT_DIR/xray-template.json"
                jq -n --rawfile c "$TMPD/tpl-new.json" '{content: $c}' >"$TMPD/tpl-body.json"
                if api PUT "/api/client_template/$tid" "@$TMPD/tpl-body.json"; then
                    ok "Xray JSON template updated: Iranian sites direct, private addresses direct, QUIC blocked"
                    tdone=1
                else
                    warn "Could not save the template: $(api_err)"
                fi
            fi
        fi
    fi
    if [[ $tdone -eq 0 ]]; then
        todo "Dashboard → Settings → Client templates → the default Xray template → in \"routing\" → \"rules\"" \
             "put these four rules first (use the tags of the template's freedom and blackhole outbounds," \
             "normally DIRECT and BLOCK):" \
             '  { "type": "field", "network": "udp", "port": "443", "outboundTag": "BLOCK" },' \
             '  { "type": "field", "ip": ["geoip:private"], "outboundTag": "DIRECT" },' \
             '  { "type": "field", "domain": ["geosite:category-ir", "regexp:.*\\.ir$"], "outboundTag": "DIRECT" },' \
             '  { "type": "field", "ip": ["geoip:ir"], "outboundTag": "DIRECT" }' \
             "(The same text is in howto.md.)"
        wait_user
    fi
    return 0
}

step_cleanips() {
    step "Extra Cloudflare addresses (clean IPs)"
    explain "Why extra addresses?" \
        "$CDN_FQDN resolves to ordinary Cloudflare IPs. Some Iranian mobile networks throttle those." \
        "Cloudflare also answers on addresses outside its well-known ranges, and those are often not" \
        "throttled. The working subscription we studied uses 216.24.57.1 and 216.24.57.9." \
        "The script tests from here whether an address serves YOUR domain. Whether it is fast in Iran" \
        "can only be tested in Iran: the entry is added, your family tries it, you remove it if bad." \
        "You can also type IPs that a Cloudflare scanner found in Iran (howto.md)." \
        "They help against slow Cloudflare addresses, not against a blocked name: they show the same" \
        "CDN name. For that, use Fastly or a new domain (bash $0 --guide)."
    local cand
    ask cand "Addresses to test (space separated, - for none)" "${CLEAN_IPS:-$CLEAN_IP_CANDIDATES}"
    [[ -n $cand ]] || { CLEAN_IPS=""; save_state; return 0; }

    local url base ip code good=()
    url="https://$CDN_FQDN:$XHTTP_PORT$(xhttp_test_path)"
    base=$(http_code "$url")
    if [[ $base == 000 || $base == 52? ]]; then
        warn "The normal Cloudflare road does not answer yet ($url → $base). Run this step later:"
        info "bash $0 --only cleanips"
        return 0
    fi
    for ip in $cand; do
        valid_ipv4 "$ip" || { warn "$ip is not an IPv4 address, skipped"; continue; }
        code=$(http_code "$url" --resolve "$CDN_FQDN:$XHTTP_PORT:$ip")
        if [[ $code == "$base" ]]; then
            ok "$ip serves $CDN_FQDN (answer $code, same as the normal road)"
            good+=("$ip")
        else
            warn "$ip does not serve $CDN_FQDN the same way (answer $code, normal road $base). Skipped."
        fi
    done
    CLEAN_IPS="${good[*]-}"
    save_state
    ((${#good[@]})) || return 0

    tmpd
    local i=0 hosts="[]"
    for ip in "${good[@]}"; do
        i=$((i + 1))
        hosts=$(jq -c --arg ip "$ip" --arg cdn "$CDN_FQDN" --argjson port "$XHTTP_PORT" --argjson i "$i" \
            '. + [ { remark: "☁️ CDN alt \($i)", inbound_tag: "VLESS_XHTTP_TLS", address: [$ip], port: $port,
                     sni: [$cdn], host: [$cdn], path: null, security: "tls", alpn: ["h2"],
                     fingerprint: "chrome", is_disabled: false, priority: (20 + $i) } ]' <<<"$hosts")
    done
    printf '%s' "$hosts" >"$TMPD/clean.json"
    local done_api=0
    if need_api && load_hosts; then
        local n fail=0
        n=$(jq 'length' "$TMPD/clean.json")
        for ((i = 0; i < n; i++)); do
            upsert_host "$(jq -c ".[$i]" "$TMPD/clean.json")" || fail=1
        done
        [[ $fail -eq 0 ]] && done_api=1
    fi
    if [[ $done_api -eq 0 ]]; then
        print_hosts_table "$TMPD/clean.json"
        todo "Dashboard → Hosts: add the hosts above (copy '☁️ CDN XHTTP' and only change Remark and Address)."
        wait_user
    fi
    return 0
}

# --- ECH: Cloudflare entries that hide the domain name ---------------------------------------------------
#
# With ECH the filter sees "cloudflare-ech.com" instead of the CDN name. The phone needs Cloudflare's public
# key for that. The key changes every 1 to 2 hours, so it cannot be written into the subscription (apps update
# it every 12 hours), and Iran blocks the normal DNS lookup of it. So this server hands it out: a small service
# fetches the DNS answer that holds the key and gives it to the phones under a secret path of the CDN name.
# That request is tiny. It is the only one that still shows the CDN name.

ech_url() { printf 'https://%s:%s%s' "$CDN_FQDN" "$ECH_PORT" "$ECH_PATH"; }

write_ech_helper() {
    cat >"$ECH_HELPER" <<'HELPER'
#!/usr/bin/env python3
"""pg-ech-key - written by setup-v2.sh.

Hands out the DNS answer that holds Cloudflare's current ECH key (DNS over HTTPS, one fixed answer).
  pg-ech-key check NAME        exit code 0 if Cloudflare offers ECH for this name
  pg-ech-key serve PORT PATH   used by the service pg-ech-key; reads the certificate from systemd
It answers only this one question, so nobody can use it as an open DNS server.
"""
import http.server
import os
import ssl
import struct
import sys
import threading
import time
import urllib.request

NAME = "cloudflare-ech.com"
RESOLVERS = ("https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query")
TYPE = "application/dns-message"
MAX_AGE = 3 * 3600      # an older key is useless: Cloudflare changes it every 1 to 2 hours

latest = (b"", 0.0)     # the DNS answer, and when it was fetched


def question(name):
    q = struct.pack(">6H", 0, 0x0100, 1, 0, 0, 0)
    for label in name.split("."):
        q += bytes([len(label)]) + label.encode("ascii")
    return q + b"\0" + struct.pack(">2H", 65, 1)        # type HTTPS, class IN


def after_name(msg, p):
    while msg[p]:
        if msg[p] >= 192:
            return p + 2
        p += msg[p] + 1
    return p + 1


def key_ttl(msg):
    """Seconds the answer is valid, or None if there is no ECH key in it."""
    questions, answers = struct.unpack(">2H", msg[4:8])
    p = 12
    for _ in range(questions):
        p = after_name(msg, p) + 4
    for _ in range(answers):
        p = after_name(msg, p)
        kind, _, ttl, size = struct.unpack(">2HIH", msg[p:p + 10])
        p += 10
        end = p + size
        if kind == 65:
            q = after_name(msg, p + 2)
            while q + 4 <= end:
                key, length = struct.unpack(">2H", msg[q:q + 4])
                if key == 5 and length:
                    return ttl
                q += 4 + length
        p = end
    return None


def fetch(name):
    problem = "no ECH key in the DNS answer"
    for url in RESOLVERS:
        try:
            req = urllib.request.Request(url, question(name), {"Content-Type": TYPE, "Accept": TYPE})
            with urllib.request.urlopen(req, timeout=10) as answer:
                msg = answer.read(4096)
            ttl = key_ttl(msg)
            if ttl is not None:
                return msg, ttl
        except (OSError, ValueError, IndexError, struct.error) as err:
            problem = "%s: %s" % (url, err)
    raise RuntimeError(problem)


def refresh():
    global latest
    while True:
        try:
            msg, ttl = fetch(NAME)
            latest = (msg, time.time())
            pause = min(max(ttl, 30), 300)
        except RuntimeError as err:
            print("pg-ech-key:", err, file=sys.stderr, flush=True)
            pause = 30
        time.sleep(pause)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 20
    path_wanted = "/"

    def reply(self, code, body=b""):
        self.close_connection = True
        self.send_response_only(code)
        if body:
            self.send_header("Content-Type", TYPE)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?")[0] != self.path_wanted:
            return self.reply(404)
        msg, since = latest
        if time.time() - since > MAX_AGE:
            return self.reply(503)
        return self.reply(200, msg)

    do_HEAD = do_GET

    def do_POST(self):
        size = self.headers.get("Content-Length", "0")
        if not size.isdigit() or int(size) > 4096:
            return self.reply(413)
        self.rfile.read(int(size))      # always the same question, so it does not have to be read
        return self.do_GET()

    def log_message(self, *args):
        pass                            # no notes about who asked


class Server(http.server.ThreadingHTTPServer):
    request_queue_size = 64

    def handle_error(self, request, client_address):
        pass                            # broken connections are normal


def serve(port, path):
    Handler.path_wanted = path
    folder = os.environ["CREDENTIALS_DIRECTORY"]
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(os.path.join(folder, "cert.pem"), os.path.join(folder, "key.pem"))
    server = Server(("0.0.0.0", port), Handler)
    # The handshake runs in the thread of the connection, so a slow visitor does not block the others.
    server.socket = tls.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    threading.Thread(target=refresh, daemon=True).start()
    server.serve_forever()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "check":
        try:
            print("ECH key found, valid for %d s" % fetch(sys.argv[2])[1])
        except RuntimeError as err:
            sys.exit("pg-ech-key: %s" % err)
    elif len(sys.argv) == 4 and sys.argv[1] == "serve":
        serve(int(sys.argv[2]), sys.argv[3])
    else:
        sys.exit(__doc__)
HELPER
    chmod 755 "$ECH_HELPER"
}

write_ech_unit() {
    cat >"$ECH_UNIT" <<EOF
# written by setup-v2.sh
[Unit]
Description=Hands out Cloudflare's current ECH key to the phones (setup-v2.sh)
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=$(command -v python3) $ECH_HELPER serve $ECH_PORT $ECH_PATH
LoadCredential=cert.pem:$CERT_DIR/fullchain.pem
LoadCredential=key.pem:$CERT_DIR/privkey.pem
DynamicUser=yes
NoNewPrivileges=yes
ProtectHome=yes
PrivateDevices=yes
MemoryMax=128M
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

ech_remove() {  # the service only; entries and firewall are separate
    systemctl disable --now pg-ech-key >/dev/null 2>&1 || true
    rm -f "$ECH_UNIT" "$ECH_HELPER"
    systemctl daemon-reload >/dev/null 2>&1 || true
}

ech_firewall() {  # runs the firewall step only if the port of the key service is not as it should be
    local open=n
    if grep -qE "^CF_PORTS=.*[\",]$ECH_PORT[\",]" "$FW_CONF" 2>/dev/null; then open=y; fi
    if [[ $OPT_ECH == y && $open == n ]] || [[ $OPT_ECH != y && $open == y ]]; then step_firewall; fi
    return 0
}

# The ECH entries as a JSON array: XHTTP, WS, and XHTTP through up to two extra Cloudflare addresses.
# query_strategy "full": an app that cannot get the key must fail, not connect with the visible name.
tf_ech_hosts() {
    jq -n --arg cdn "$CDN_FQDN" --arg ws "$WS_PATH" --argjson xhp "$XHTTP_PORT" --argjson wsp "$WS_PORT" \
        --arg ips "$CLEAN_IPS" --arg key "cloudflare-ech.com+$(ech_url)" '
      def h($remark; $tag; $addr; $port; $prio):
        { remark: $remark, inbound_tag: $tag, address: [$addr], port: $port, sni: [$cdn], host: [$cdn], path: null,
          security: "tls", alpn: ["h2"], fingerprint: "chrome", is_disabled: false, priority: $prio,
          ech: { xray: { config_list: $key, query_strategy: "full" } } };
      [ h("🔒 ECH XHTTP"; "VLESS_XHTTP_TLS"; $cdn; $xhp; 11),
        h("🔒 ECH WS"; "VLESS_WS_TLS"; $cdn; $wsp; 12) + { alpn: [], path: ($ws + "?ed=2560") } ]
      + ( $ips | split(" ") | map(select(length > 0)) | .[0:2] | to_entries
          | map(h("🔒 ECH alt \(.key + 1)"; "VLESS_XHTTP_TLS"; .value; $xhp; 13 + .key)) )'
}

# tf_ech_old HOSTS NEW -> active ECH entries that are not in NEW
tf_ech_old() {
    jq -c --slurpfile new "$2" '($new[0] | map(.remark)) as $r
        | .[] | select((.is_disabled | not) and (.remark | startswith("🔒 ECH")) and ((.remark as $x | $r | index($x)) | not))' "$1"
}

ech_disable_old() {  # ech_disable_old NEW   switches off ECH entries that are not in the file NEW
    local old h
    old=$(tf_ech_old "$TMPD/hosts.json" "$1")
    while read -r h; do
        [[ -n $h ]] || continue
        if disable_host "$h"; then
            ok "Entry switched off: $(jq -r '.remark' <<<"$h")"
        else
            warn "Could not switch off $(jq -r '.remark' <<<"$h"): $(api_err)"
        fi
    done <<<"$old"
    return 0
}

ech_off() {  # the user does not want ECH: remove what an earlier run set up
    if [[ ! -e $ECH_UNIT && ! -e $ECH_HELPER ]]; then
        if [[ $ONLY == ech ]]; then ok "ECH is off. There is nothing to remove."; fi
        return 0
    fi
    step "ECH is switched off: removing it"
    tmpd
    echo '[]' >"$TMPD/ech.json"
    if need_api && load_hosts; then
        ech_disable_old "$TMPD/ech.json"
    else
        todo "Dashboard → Hosts: switch off or delete every entry that starts with 🔒 ECH."
        wait_user
    fi
    ech_remove
    ech_firewall
    ok "The key service is removed. The other entries are not changed."
    info "Everyone must update the subscription, so the 🔒 ECH entries disappear from the apps."
}

step_ech() {
    if [[ $ONLY == ech ]]; then
        ask_opt OPT_ECH "Use the ECH entries? (no = switch them off and remove the key service)" y
        save_state
    fi
    if [[ $OPT_ECH != y ]]; then ech_off; return 0; fi

    step "ECH: hide your domain name from the filter"
    explain "What ECH does" \
        "Normally the filter can read your CDN name at the start of every connection. With ECH that name" \
        "is encrypted too. The filter only sees  cloudflare-ech.com , a name of Cloudflare that all" \
        "websites with ECH share." \
        "The phone needs Cloudflare's current key for this. It changes every 1 to 2 hours, and Iran blocks" \
        "the normal lookup. So this server fetches the key and hands it out under your CDN name:" \
        "  $CDN_FQDN, port $ECH_PORT, a secret path. The request is very small." \
        "You get extra entries that start with 🔒 ECH. All other entries stay as they are." \
        "It helps only if Iran lets the name cloudflare-ech.com through. That can only be tested there."

    [[ -s $CERT_DIR/fullchain.pem && -s $CERT_DIR/privkey.pem ]] \
        || die "There is no certificate yet. First run: bash $0 --only certificate"
    if ! command -v python3 >/dev/null 2>&1; then
        info "Installing: python3"
        retry 3 10 apt-get update -qq
        retry 2 10 apt-get install -y -qq python3 >/dev/null
    fi
    write_ech_helper

    # 1) does Cloudflare offer ECH for this name?
    if ! retry 3 5 "$ECH_HELPER" check "$CDN_FQDN" >/dev/null 2>&1; then
        warn "Cloudflare does not offer ECH for $CDN_FQDN (no key in its DNS record)."
        todo "Cloudflare dashboard → your domain → SSL/TLS → Edge Certificates:" \
             "  • Encrypted ClientHello (ECH): Enabled.   On the Free plan it is on by default." \
             "  • The DNS record of $CDN_FQDN must be Proxied (orange cloud)." \
             "Then wait a few minutes."
        wait_user
        "$ECH_HELPER" check "$CDN_FQDN" >/dev/null 2>&1 \
            || die "There is still no ECH key for $CDN_FQDN. Wait a few minutes and try again, or skip this step."
    fi
    ok "Cloudflare offers ECH for $CDN_FQDN"

    # 2) the service that hands out the key
    if [[ -z $ECH_PATH ]]; then ECH_PATH="/$(randhex 8)"; fi
    save_state
    systemctl stop pg-ech-key >/dev/null 2>&1 || true
    if ss -Hltn "sport = :$ECH_PORT" 2>/dev/null | grep -q .; then
        ss -Hltnp "sport = :$ECH_PORT" | sed 's/^/      /'
        die "Port $ECH_PORT is used by the program above. Stop it, then try again."
    fi
    write_ech_unit
    write_restart_helper        # restarts the service too when the certificate is renewed
    systemctl daemon-reload
    systemctl enable pg-ech-key >/dev/null 2>&1 || true
    systemctl start pg-ech-key || true
    local url code="" i
    url=$(ech_url)
    for i in $(seq 1 10); do
        code=$(http_code "$url" -k --resolve "$CDN_FQDN:$ECH_PORT:127.0.0.1")
        if [[ $code == 200 ]]; then break; fi
        sleep 2
    done
    if [[ $code != 200 ]]; then
        journalctl -u pg-ech-key -n 8 --no-pager -o cat 2>/dev/null | sed 's/^/      /' || true
        die "The key service does not work on this server (answer $code). See the lines above."
    fi
    ok "The key service runs (pg-ech-key)"

    # 3) the port, and the way through Cloudflare
    ech_firewall
    for i in $(seq 1 6); do
        code=$(http_code "$url")
        if [[ $code == 200 ]]; then break; fi
        sleep 5
    done
    if [[ $code != 200 ]]; then
        warn "Through Cloudflare the key does not arrive: $url → $code: $(explain_code "$code")"
        info "Most likely: Hetzner Cloud Console → Firewalls → allow inbound TCP $ECH_PORT (source: any),"
        info "if a firewall is attached to this server. Then choose 1 to try again."
        die "Phones cannot get the ECH key yet, so no entries were made."
    fi
    ok "Phones can get the key through Cloudflare"

    # 4) the entries
    tmpd
    tf_ech_hosts >"$TMPD/ech.json"
    local done_api=0
    if need_api && load_hosts; then
        local n fail=0
        n=$(jq 'length' "$TMPD/ech.json")
        for ((i = 0; i < n; i++)); do
            upsert_host "$(jq -c ".[$i]" "$TMPD/ech.json")" || fail=1
        done
        if [[ $fail -eq 0 ]]; then done_api=1; fi
        ech_disable_old "$TMPD/ech.json"
    fi
    if [[ $done_api -eq 0 ]]; then
        print_hosts_table "$TMPD/ech.json"
        todo "Dashboard → Hosts: add the hosts above. Copy '☁️ CDN XHTTP' or '☁️ CDN WS', change Remark, Address" \
             "and Port, and set in every one of them  ECH → Xray → config list  to:" \
             "  cloudflare-ech.com+$url"
        wait_user
    fi

    info "Now every person must update the APP and then the SUBSCRIPTION."
    info "Test in Iran, VPN off, in a browser:  https://cloudflare-ech.com/cdn-cgi/trace"
    info "  A few lines of text → the visible name is not blocked. Then try every 🔒 ECH entry."
    if [[ $ONLY == ech ]]; then
        if ask_yn "Test all entries from this server now, with a real download?" y; then step_datatest; fi
    fi
    return 0
}

# tls_probe IP SNI -> PROBE_VALID (cert valid for SNI), PROBE_CHAIN (trusted chain), PROBE_PIN, PROBE_NAME (a name
# the certificate is valid for), PROBE_H2 (HTTP/2 offered)
tls_probe() {
    local out
    PROBE_VALID=n PROBE_CHAIN=n PROBE_PIN="" PROBE_NAME="" PROBE_H2=n
    out=$(echo | timeout 20 openssl s_client -connect "$1:443" -servername "$2" -alpn h2,http/1.1 -verify_hostname "$2" 2>/dev/null || true)
    grep -q 'BEGIN CERTIFICATE' <<<"$out" || return 1
    grep -q 'Verify return code: 0 (ok)' <<<"$out" && PROBE_VALID=y
    PROBE_PIN=$(openssl x509 -outform der <<<"$out" 2>/dev/null | openssl dgst -sha256 | awk '{print $NF}')
    PROBE_NAME=$(openssl x509 -noout -ext subjectAltName <<<"$out" 2>/dev/null | tr ',' '\n' \
        | sed -n 's/.*DNS:\([^*].*\)$/\1/p' | head -n1)
    if [[ -z $PROBE_NAME ]]; then     # only wildcard names: *.example.com is valid for www.example.com
        PROBE_NAME=$(openssl x509 -noout -ext subjectAltName <<<"$out" 2>/dev/null | tr ',' '\n' \
            | sed -n 's/.*DNS:\*\(\..*\)$/www\1/p' | head -n1)
    fi
    if grep -q '^ALPN protocol: h2' <<<"$out"; then PROBE_H2=y; fi
    if [[ $PROBE_VALID == y ]]; then
        PROBE_CHAIN=y
    else
        out=$(echo | timeout 20 openssl s_client -connect "$1:443" -servername "$2" 2>/dev/null || true)
        grep -q 'Verify return code: 0 (ok)' <<<"$out" && PROBE_CHAIN=y
    fi
    return 0
}

# --- Fastly API -----------------------------------------------------------------------------------------

# fst METHOD PATH [key=value ...]   -> sets FST_BODY and FST_CODE; exit code 0 for 2xx
fst() {
    local m=$1 p=$2 kv out
    shift 2
    local args=(-sS --max-time 40 -X "$m" "$FASTLY_API$p" -H "Fastly-Key: $FASTLY_TOKEN" -H "Accept: application/json" -w '\n%{http_code}')
    if [[ $m == GET ]]; then
        args+=(--retry 2 --retry-delay 2)
    elif [[ $# -eq 0 ]]; then
        args+=(--data '')
    fi
    for kv in "$@"; do args+=(--data-urlencode "$kv"); done
    out=$(curl "${args[@]}" 2>/dev/null) || out=$'\n000'
    FST_CODE=${out##*$'\n'}
    FST_BODY=${out%$'\n'*}
    [[ $FST_CODE == 2* ]]
}

fst_err() {
    local d
    d=$(jq -r '[.msg, .detail, (.errors[]? | .title, .detail)] | map(select(. != null and . != "")) | unique | join(" - ")' \
        <<<"$FST_BODY" 2>/dev/null || true)
    printf 'HTTP %s %s' "$FST_CODE" "${d:-$(head -c 200 <<<"$FST_BODY")}"
}

# tf_fst_services SERVICE_LIST -> one line per CDN service: id, version (the active one, or the newest), y|n active, name
tf_fst_services() {
    jq -r '.[] | select(.type == "vcl")
        | ([.versions[]? | select(.active == true) | .number] | max) as $a
        | [ .id, ($a // ([.versions[]?.number] | max) // 1), (if $a then "y" else "n" end), .name ] | @tsv' "$1"
}

# tf_fst_ok BACKENDS SNIPPETS -> true if the service already sends everything to this server the right way
tf_fst_ok() {
    jq -n --slurpfile b "$1" --slurpfile s "$2" --arg ip "$IPV4" --arg port "$XHTTP_PORT" --arg cdn "$CDN_FQDN" '
        ($b[0] | length == 1) and ($b[0][0] | (.address == $ip) and ((.port | tostring) == $port) and (.use_ssl == true)
            and (.ssl_cert_hostname == $cdn) and (.ssl_sni_hostname == $cdn) and ((.between_bytes_timeout // 0) >= 60000))
        and ($s[0] | any(.type == "recv" and ((.content // "") | test("return *\\( *pass *\\)"))))'
}

fst_login() {  # 0 = a working token, 1 = no token
    if [[ -n $FASTLY_TOKEN ]]; then return 0; fi
    todo "Create a Fastly API token (once, takes two minutes):" \
         "  1) No account yet? Open  https://www.fastly.com/signup  and confirm the e-mail." \
         "     Use an account that is only for this. A free account is enough to start." \
         "  2) Log in and open  https://manage.fastly.com/account/personal/tokens" \
         "     (or by hand: Account, then 'API tokens')." \
         "  3) Click 'Create token'. Fastly asks for your password again." \
         "     If you can choose between two kinds, take 'User token', not 'Automation token'." \
         "  4) Fill in:" \
         "       Name            anything, for example  setup" \
         "       Scope           tick 'global' (not 'global:read', that one can only look)" \
         "       Service access  all services" \
         "       Expiration      a date a few days from now. The entries keep working after that." \
         "  5) Click 'Create user token' and copy the token. Fastly shows it only once." \
         "Paste it below. It is not shown, not saved, and only sent to api.fastly.com."
    local tries scope
    for tries in 1 2 3; do
        ask_secret FASTLY_TOKEN "Paste the Fastly API token (only Enter = back)"
        FASTLY_TOKEN=${FASTLY_TOKEN//[[:space:]]/}
        [[ -n $FASTLY_TOKEN ]] || return 1
        if fst GET /tokens/self; then
            scope=$(jq -r '.scope // ""' <<<"$FST_BODY" 2>/dev/null || true)
            if [[ -z $scope || " $scope " == *" global "* ]]; then
                ok "Fastly accepts the token"
                return 0
            fi
            warn "This token may only: $scope. It needs the scope 'global'. Please create a new one."
        else
            warn "Fastly does not accept this token: $(fst_err)"
        fi
        FASTLY_TOKEN=""
    done
    return 1
}

# fst_list   fills FD_NAME FD_SID FD_VER FD_ACT FD_SVC FD_TO: every domain of every CDN service in the account,
# FD_LOOSE: domains without a service, FD_COMPUTE: names of Compute services
fst_list() {
    FD_NAME=() FD_SID=() FD_VER=() FD_ACT=() FD_SVC=() FD_TO=() FD_LOOSE="" FD_COMPUTE=""
    tmpd
    if ! fst GET "/service?per_page=100"; then
        warn "Could not read your Fastly services: $(fst_err)"
        return 1
    fi
    printf '%s' "$FST_BODY" >"$TMPD/fst-services.json"
    FD_COMPUTE=$(jq -r '[.[] | select(.type != "vcl") | .name] | join(", ")' "$TMPD/fst-services.json" 2>/dev/null || true)
    # domains made on the newer "Domains" page are kept outside the services
    local sid ver act svc to names d all='{"data":[]}'
    if fst GET "/domain-management/v1/domains?limit=100"; then all=$FST_BODY; fi
    FD_LOOSE=$(jq -r '[.data[]? | select(.service_id == null) | .fqdn] | join(", ")' <<<"$all" 2>/dev/null || true)
    while IFS=$'\t' read -r sid ver act svc; do
        [[ -n $sid ]] || continue
        names=""
        if fst GET "/service/$sid/version/$ver/domain"; then
            names=$(jq -r '.[].name' <<<"$FST_BODY" 2>/dev/null || true)
        fi
        names+=$'\n'$(jq -r --arg s "$sid" '.data[]? | select(.service_id == $s) | .fqdn' <<<"$all" 2>/dev/null || true)
        to=""
        if fst GET "/service/$sid/version/$ver/backend"; then
            to=$(jq -r '[.[] | "\(.address):\(.port)"] | join(", ")' <<<"$FST_BODY" 2>/dev/null || true)
        fi
        names=$(sort -u <<<"$names" | sed '/^$/d')
        while read -r d; do
            FD_NAME+=("$d") FD_SID+=("$sid") FD_VER+=("$ver") FD_ACT+=("$act") FD_SVC+=("$svc") FD_TO+=("$to")
        done <<<"${names:--}"       # "-" = a service without a domain
    done < <(tf_fst_services "$TMPD/fst-services.json" 2>/dev/null || true)
    return 0
}

# fst_setup SERVICE_ID VERSION NEW_SERVICE(y|n) DOMAIN ADD_DOMAIN(y|n)   makes the service forward to this server
# Returns 0 = active, 1 = failed, 2 = Fastly did not take the domain name.
fst_setup() {
    local sid=$1 ver=$2 new=$3 dom=$4 add=$5 p b
    if [[ $new == n ]]; then
        if ! fst PUT "/service/$sid/version/$ver/clone"; then warn "Could not copy version $ver: $(fst_err)"; return 1; fi
        ver=$(jq -r '.number // empty' <<<"$FST_BODY" 2>/dev/null || true)
        if [[ -z $ver ]]; then warn "Fastly gave no number for the new version."; return 1; fi
        info "Working on a copy (version $ver). The old version stays in Fastly, and you can activate it again there."
    fi
    p="/service/$sid/version/$ver"
    if [[ $add == y ]]; then
        if ! fst POST "$p/domain" "name=$dom"; then
            warn "Fastly did not accept the domain $dom: $(fst_err)"
            return 2
        fi
        ok "Domain added: $dom"
    fi
    if [[ $new == n ]]; then
        if ! fst GET "$p/backend"; then warn "Could not read the origins: $(fst_err)"; return 1; fi
        while read -r b; do
            [[ -n $b ]] || continue
            if ! fst DELETE "$p/backend/$b"; then warn "Could not remove an old origin: $(fst_err)"; return 1; fi
        done < <(jq -r '.[].name | @uri' <<<"$FST_BODY" 2>/dev/null || true)
        fst DELETE "$p/snippet/pgv2_recv" || true       # from an earlier run, if there was one
        fst DELETE "$p/snippet/pgv2_fetch" || true
    fi
    # Without data Fastly ends a download after 10 seconds. A VPN connection is often quiet for longer.
    if ! fst POST "$p/backend" "name=pgv2_origin" "address=$IPV4" "port=$XHTTP_PORT" "use_ssl=1" "ssl_check_cert=1" \
        "ssl_cert_hostname=$CDN_FQDN" "ssl_sni_hostname=$CDN_FQDN" \
        "connect_timeout=5000" "first_byte_timeout=60000" "between_bytes_timeout=300000"; then
        warn "Could not add this server as origin: $(fst_err)"
        return 1
    fi
    ok "Origin added: $IPV4 port $XHTTP_PORT with TLS, certificate name $CDN_FQDN"
    if ! fst POST "$p/snippet" "name=pgv2_recv" "type=recv" "dynamic=0" "priority=10" "content=return(pass);" \
        || ! fst POST "$p/snippet" "name=pgv2_fetch" "type=fetch" "dynamic=0" "priority=10" "content=set beresp.do_stream = true;"; then
        warn "Could not switch off caching: $(fst_err)"
        return 1
    fi
    ok "Caching switched off, streaming switched on"
    if ! fst GET "$p/validate" || [[ $(jq -r '.status // ""' <<<"$FST_BODY" 2>/dev/null) != ok ]]; then
        warn "Fastly says the configuration is not valid: $(fst_err)"
        return 1
    fi
    if ! fst PUT "$p/activate"; then warn "Could not activate the service: $(fst_err)"; return 1; fi
    ok "Service activated (version $ver)"
    return 0
}

# --- Fastly: names ----------------------------------------------------------------------------------------

# fastly_free NAME -> prints the free Fastly name in normal form; exit code 1 if it is not one
fastly_free() {
    local h=${1,,}
    h=${h#*://}; h=${h%%/*}; h=${h%.}
    h=${h/%.freetls.fastly.net/.global.ssl.fastly.net}      # the same service under its second name
    [[ $h =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?\.global\.ssl\.fastly\.net$ ]] || return 1
    printf '%s' "$h"
}

fastly_new_name() {  # asks for a new name, sets FASTLY_HOST
    local n def h
    def=$(randhex 6)
    info "A new domain is free and needs no registration. It always ends in .global.ssl.fastly.net."
    while true; do
        ask n "First part of the new domain (Enter = this random one; nothing that names you)" "$def"
        n=${n%.global.ssl.fastly.net}
        if h=$(fastly_free "$n.global.ssl.fastly.net"); then FASTLY_HOST=$h; return 0; fi
        warn "Use only a-z, 0-9 and - (no dots, no spaces)."
    done
}

was_here() {  # was_here IP:PORT -> true if this is an earlier address of this server
    [[ -n $1 && " $OLD_IPS " == *" ${1%:*} "* ]]
}

# way 1: everything through Fastly's API. 0 = service active, 1 = back to the menu
fastly_auto() {
    fst_login || return 1
    local i pick def mark here="$IPV4:$XHTTP_PORT" rc sid add dom
    while true; do
        info "Reading your Fastly account ..."
        fst_list || return 1
        def=n
        echo
        info "Domains in your Fastly account:"
        if ((${#FD_NAME[@]} == 0)); then info "  (none yet)"; fi
        for i in "${!FD_NAME[@]}"; do
            mark=""
            if [[ ${FD_TO[$i]} == "$here" ]] || was_here "${FD_TO[$i]}"; then
                mark="  ← this server"
                if [[ ${FD_TO[$i]} != "$here" ]]; then mark+=" (its old address)"; fi
                if [[ $def == n ]] && fastly_free "${FD_NAME[$i]}" >/dev/null; then def=$((i + 1)); fi
            fi
            info "  $((i + 1))) $([[ ${FD_NAME[$i]} == - ]] && echo '(no domain yet)' || echo "${FD_NAME[$i]}")"
            info "       service '${FD_SVC[$i]}', $([[ ${FD_ACT[$i]} == y ]] && echo active || echo 'not active'), sends to ${FD_TO[$i]:-nothing yet}$mark"
        done
        info "  n) create a new domain (makes its own new service; the ones above are not touched)"
        if [[ -n $FD_LOOSE ]]; then
            info "Also in your account, but not connected to a service, so not usable yet: $FD_LOOSE"
            info "  (To use one: 'Link service' at https://manage.fastly.com/domains , then run this step again. Or take n.)"
        fi
        if [[ -n $FD_COMPUTE ]]; then
            info "Not listed, because this road needs a CDN service and these are Compute services: $FD_COMPUTE"
        fi
        ask pick "Which one? A number, n = new, b = back" "$def"
        case ${pick,,} in
            b) return 1 ;;
            n)
                fastly_new_name
                if ! fst POST /service "name=site-${FASTLY_HOST%%.*}" "type=vcl"; then
                    warn "Fastly did not create a service: $(fst_err)"
                    info "A new account must first be confirmed by e-mail. Some accounts have a limit for services."
                    continue
                fi
                sid=$(jq -r '.id // empty' <<<"$FST_BODY" 2>/dev/null || true)
                if [[ -z $sid ]]; then warn "Fastly gave no service id."; continue; fi
                ok "Service created"
                rc=0; fst_setup "$sid" 1 y "$FASTLY_HOST" y || rc=$?
                while [[ $rc -eq 2 ]]; do       # name taken: ask for another one, same service
                    info "Most likely somebody else already has this name. Take another one."
                    fastly_new_name
                    rc=0; fst_setup "$sid" 1 y "$FASTLY_HOST" y || rc=$?
                done
                [[ $rc -eq 0 ]] && return 0
                info "The unfinished service stays in the list, so you can choose it and try again." ;;
            *)
                if ! [[ $pick =~ ^[0-9]{1,3}$ ]] || ((10#$pick < 1 || 10#$pick > ${#FD_NAME[@]})); then
                    warn "Type a number from the list, n or b."
                    continue
                fi
                i=$((10#$pick - 1))
                if [[ -n ${FD_TO[$i]} && ${FD_TO[$i]} != "$here" ]] && ! was_here "${FD_TO[$i]}"; then
                    warn "The service '${FD_SVC[$i]}' now sends its visitors to ${FD_TO[$i]}."
                    info "If you continue, ALL its domains are sent to this server. A website on it would stop working."
                    info "If you are not sure, answer no and create a new domain."
                    ask_yn "Change this service to this server?" n || continue
                fi
                add=n
                if dom=$(fastly_free "${FD_NAME[$i]}"); then
                    FASTLY_HOST=$dom
                else
                    if [[ ${FD_NAME[$i]} != - ]]; then
                        info "${FD_NAME[$i]} is not a free Fastly name (…global.ssl.fastly.net). Fastly's shared addresses"
                        info "refuse other names (error 421). So the service gets a free name in addition; yours stays."
                    fi
                    fastly_new_name
                    add=y
                fi
                if [[ $add == n && ${FD_ACT[$i]} == y ]] && fst GET "/service/${FD_SID[$i]}/version/${FD_VER[$i]}/backend"; then
                    printf '%s' "$FST_BODY" >"$TMPD/fst-backends.json"
                    if fst GET "/service/${FD_SID[$i]}/version/${FD_VER[$i]}/snippet"; then
                        printf '%s' "$FST_BODY" >"$TMPD/fst-snippets.json"
                        if [[ $(tf_fst_ok "$TMPD/fst-backends.json" "$TMPD/fst-snippets.json" 2>/dev/null) == true ]]; then
                            ok "This service is already set up correctly. Nothing to change."
                            return 0
                        fi
                    fi
                fi
                rc=0; fst_setup "${FD_SID[$i]}" "${FD_VER[$i]}" n "$FASTLY_HOST" "$add" || rc=$?
                [[ $rc -eq 0 ]] && return 0 ;;
        esac
    done
}

# way 2: by hand on the Fastly website, one small box at a time
fastly_manual() {
    explain "By hand on the Fastly website" \
        "Six small parts. Each box says where to click and what to type. Press Enter for the next one." \
        "The menu names are from Fastly's documentation, read in December 2026. If a name is a little" \
        "different on your screen, look for something similar. Changes only count after 'Activate' (part 6)."
    local ex=n
    if ask_yn "Do you already have a service on the Fastly website that you want to use?" n; then ex=y; fi
    if [[ $ex == n ]]; then
        fastly_new_name
        todo "Part 1 of 6: account and service" \
             "  • No account yet:  https://www.fastly.com/signup  (confirm the e-mail, then log in)." \
             "  • Open  https://manage.fastly.com/home  and click 'Create service' (top right)." \
             "    If it asks for a type: 'CDN'. Not 'Compute'." \
             "  • Service name:  anything" \
             "  • Domain:        $FASTLY_HOST" \
             "  • Host:          $IPV4" \
             "  • 'Recommended defaults': switch everything OFF (TLS certificate, Force TLS, HTTP/3 ...)." \
             "  • Click 'Save draft'. Do not activate yet." \
             "Does the page not accept the domain? Leave it empty if possible, save, and do part 2."
        wait_user
        todo "Part 2 of 6: check the domain" \
             "  • Your service → tab 'Service configuration' → 'Domains'." \
             "  • This name must be there:  $FASTLY_HOST" \
             "    Missing? 'Add domain' (or 'Create domain'), type exactly this name, save." \
             "  • You do not need a certificate for it and no DNS record. Ignore hints about that."
        wait_user
    else
        todo "Part 1 of 6: find your service and its domain" \
             "  • Open  https://manage.fastly.com/home  : the list of your services. Click the one you want." \
             "    (All domains of the account:  https://manage.fastly.com/domains )" \
             "  • WARNING: parts 3 to 6 send everything on this service to this server. Do not take a service" \
             "    with a website that you still need." \
             "  • Tab 'Service configuration'. If you cannot edit, click 'Clone' or 'Clone to edit' first."
        wait_user
        todo "Part 2 of 6: the free Fastly name" \
             "  • 'Service configuration' → 'Domains'. Is there a name that ends in .global.ssl.fastly.net ?" \
             "    Yes: copy it. You type it below." \
             "    No:  'Add domain' (or 'Create domain') and invent one:  $(randhex 6).global.ssl.fastly.net" \
             "  • Your own domain (example.com) does not work here. It may stay in the service."
        wait_user
        fastly_type_name
    fi
    todo "Part 3 of 6: the origin (that is this server)" \
         "  • 'Service configuration' → 'Origins'. Click the pencil next to $IPV4." \
         "    Not there? 'Create a host', type $IPV4, 'Add', then the pencil. Delete all other hosts." \
         "  • Fill in exactly:" \
         "      Address               $IPV4      Port  $XHTTP_PORT" \
         "      Enable TLS?           Yes" \
         "      Verify certificate?   Yes" \
         "      Certificate hostname  $CDN_FQDN" \
         "      SNI hostname          $CDN_FQDN" \
         "      Override host         leave EMPTY" \
         "    (With an IP address Fastly switches TLS off and takes port 80. So check these two again.)"
    wait_user
    todo "Part 4 of 6: longer timeouts (same page as part 3)" \
         "  • Open 'Advanced options' of the host:" \
         "      Connection timeout        5000" \
         "      First byte timeout       60000" \
         "      Between bytes timeout   300000" \
         "  • Click 'Update'." \
         "  Why: with the default, Fastly cuts a connection after 10 seconds without data."
    wait_user
    todo "Part 5 of 6: switch off caching (two VCL snippets)" \
         "  • 'Service configuration' → 'VCL' → tab 'VCL snippets' → 'Add snippet':" \
         "      Type       Regular" \
         "      Name       pass" \
         "      Placement  'within subroutine', and in the menu:  recv (vcl_recv)" \
         "      VCL        return(pass);" \
         "    Click 'Add'." \
         "  • 'Add snippet' again:" \
         "      Type       Regular" \
         "      Name       stream" \
         "      Placement  'within subroutine', and in the menu:  fetch (vcl_fetch)" \
         "      VCL        set beresp.do_stream = true;" \
         "    Click 'Add'."
    wait_user
    todo "Part 6 of 6: activate" \
         "  • Menu 'Activate' (top right) → 'Activate on Production'." \
         "  • Wait one minute. Then press Enter here: the script tests it."
    wait_user
    return 0
}

fastly_type_name() {  # asks for an existing name, sets FASTLY_HOST
    local h n
    while true; do
        ask n "Your Fastly domain (ends in .global.ssl.fastly.net)" "$FASTLY_HOST"
        if h=$(fastly_free "$n"); then
            [[ $h == "${n,,}" ]] || info "Using it as: $h"
            FASTLY_HOST=$h
            return 0
        fi
        warn "'$n' is not a free Fastly name. It must be one word in front of .global.ssl.fastly.net."
        info "Other names that end in fastly.net (atlas, sni.global, ...) are addresses for DNS, not your domain."
        info "You find it on the website:  https://manage.fastly.com/home  → your service → 'Service configuration'"
        info "→ 'Domains'. Only your own domain there? Add a free name to the same service, or let the script do it."
    done
}

# fastly_check   tests that the service reaches this server and explains what is wrong if not
# Returns 0 = works (or "create anyway"), 1 = back to the menu, 2 = later
fastly_check() {
    local tpath url code why c i base
    tpath=$(xhttp_test_path)
    url="https://$FASTLY_HOST$tpath"
    while true; do
        info "Testing $FASTLY_HOST (a new service needs up to two minutes) ..."
        for i in 1 2 3 4 5 6 7 8; do
            code=$(http_code "$url")
            [[ $code == 400 ]] && break
            if ((i < 8)); then sleep "$FASTLY_WAIT"; fi
        done
        if [[ $code == 400 ]]; then
            ok "Fastly reaches the VPN on this server (answer 400, that is the right one)"
            return 0
        fi
        warn "Through Fastly the answer is $code. It should be 400."
        case $code in
            000)
                why=$(http_why "$url")
                info "000 = no answer at all. curl says: $why"
                info "Check this server's internet connection and DNS." ;;
            500)
                info "500 = Fastly knows no ACTIVE service with this name. Usual reasons:"
                info "  • not activated yet ('Activate' → 'Activate on Production'), or activated less than two minutes ago"
                info "  • a typing mistake: the name in 'Domains' must be exactly  $FASTLY_HOST" ;;
            503)
                info "503 = Fastly cannot connect to this server. Usual reasons:"
                info "  • 'Origins': address $IPV4, port $XHTTP_PORT, TLS on, certificate and SNI hostname $CDN_FQDN"
                info "  • firewall:  bash $0 --only firewall   (it must let Fastly's addresses in)" ;;
            404)
                base=$(http_code "https://$CDN_FQDN:$XHTTP_PORT$tpath")
                if [[ $base == 404 ]]; then
                    info "Fastly reaches this server, but Xray uses another path: bash $0 --only core"
                else
                    info "Something else answers, not this server. Check 'Origins': address $IPV4, port $XHTTP_PORT."
                fi ;;
            421)
                info "421 = the name is not covered by Fastly's free certificate. It must end in .global.ssl.fastly.net" ;;
            *)
                info "Fastly answers, but not with the VPN's answer. Usual reasons: the snippet 'return(pass);' is"
                info "missing, 'Override host' is not empty, or 'Force TLS' and other extras are switched on." ;;
        esac
        explain "What now?" \
            "1) Test again (after a change on the website, or one more minute)." \
            "2) Back: choose another domain or another way (the automatic way repairs most mistakes)." \
            "3) Create the entries anyway. They only work once the test above is right." \
            "4) Leave Fastly for later. Everything else keeps working. Later: bash $0 --only fastly"
        ask c "Your choice: 1 = test again, 2 = back, 3 = create anyway, 4 = later" 1
        case $c in
            2) return 1 ;;
            3) return 0 ;;
            4) return 2 ;;
        esac
    done
}

# name_host NAME -> which CDN serves this website: fastly, cloudflare, other, or none (no answer)
name_host() {
    local h
    h=$(curl -sI --max-time 10 "https://$1/" 2>/dev/null | tr -d '\r' || true)
    if [[ -z $h ]]; then echo none
    elif grep -qi '^x-served-by: *cache-' <<<"$h"; then echo fastly
    elif grep -qi '^server: *cloudflare' <<<"$h"; then echo cloudflare
    else echo other
    fi
}

# fastly_front_ok NAME   0 if the name fits as the visible name. Otherwise it says why not.
fastly_front_ok() {
    if [[ $1 == www.python.org ]]; then
        warn "$1 does not open in Iran (reported 2026-12-27), so it is a bad visible name."
        return 1
    fi
    case $(name_host "$1") in
        fastly) return 0 ;;
        cloudflare)
            warn "$1 is a website at Cloudflare, not at Fastly. Together with a Fastly address that looks"
            info "wrong, and Cloudflare is exactly what Iran slows down." ;;
        none) warn "$1 does not answer, so nobody would believe a connection to it." ;;
        *)    warn "$1 is not hosted at Fastly. Together with a Fastly address that looks wrong." ;;
    esac
    return 1
}

# fastly_entries   makes the entries for the apps
fastly_entries() {
    local tpath free shared a rec good=1
    tpath=$(xhttp_test_path)
    free="${FASTLY_HOST%%.*}.freetls.fastly.net"
    shared=$FASTLY_SHARED_IP
    if [[ $(http_code "https://$free$tpath" --resolve "$free:443:$shared") != 400 ]]; then
        shared=$(resolve4 "$free" || true)      # the address DNS gives here; may be a different one in Iran
    fi
    rec="${shared:+$shared }$FASTLY_ALT_IP"
    # Earlier versions of this script used the address of the front name itself. Fastly refuses that (421).
    [[ -n $FASTLY_ADDRS ]] || good=0
    for a in $FASTLY_ADDRS; do valid_ipv4 "$a" || good=0; done
    if [[ $good -eq 0 ]]; then FASTLY_ADDRS=$rec; fi
    FASTLY_SNI=${FASTLY_SNI:-$FASTLY_FRONT}
    if [[ $FASTLY_SNI != "$FASTLY_FRONT" ]] && ! fastly_front_ok "$FASTLY_SNI"; then
        info "The script now suggests $FASTLY_FRONT instead."
        FASTLY_SNI=$FASTLY_FRONT
    fi

    explain "What the filter in Iran sees" \
        "The phone connects to an address of Fastly and shows the name of a big harmless website." \
        "Your own names are only inside the encryption." \
        "  Visible name:  $FASTLY_SNI" \
        "  Addresses:     $FASTLY_ADDRS" \
        "The visible name should be a website that is hosted at Fastly and opens in Iran without VPN." \
        "$FASTLY_FRONT ran at full speed there (MCI, 2026-12-27). The addresses must be Fastly's" \
        "SHARED ones: the address of the website itself does not work (Fastly answers 421)."
    if ! ask_yn "Use these settings? (recommended)" y; then
        while true; do
            ask FASTLY_SNI "Visible name" "$FASTLY_SNI"
            FASTLY_SNI=${FASTLY_SNI,,}
            valid_fqdn "$FASTLY_SNI" || { warn "That is not a website name."; continue; }
            if fastly_front_ok "$FASTLY_SNI"; then break; fi
            if ask_yn "Use $FASTLY_SNI anyway?" n; then break; fi
            FASTLY_SNI=$FASTLY_FRONT
        done
        ask FASTLY_ADDRS "Fastly addresses (IPv4, space separated; recommended: $rec)" "$FASTLY_ADDRS"
    fi
    if [[ -z $FASTLY_PLAIN ]]; then FASTLY_PLAIN="$(randhex 5).freetls.fastly.net"; fi
    save_state

    tmpd
    local i=0 hosts="[]" code extra sni plain used=""
    # every address with the visible name, then one entry for apps with an older core
    for plain in n y; do
        sni=$FASTLY_SNI
        if [[ $plain == y ]]; then sni=$FASTLY_PLAIN; fi
        for a in $([[ $plain == y ]] && echo "$shared" || echo "$FASTLY_ADDRS"); do
            if ! valid_ipv4 "$a"; then warn "$a is not an IPv4 address, skipped"; continue; fi
            if ! tls_probe "$a" "$sni"; then warn "$a: no TLS answer, skipped"; continue; fi
            if [[ $PROBE_H2 != y ]]; then warn "$a: no HTTP/2 there, the entry would not work. Skipped."; continue; fi
            code=$(http_code "https://$sni$tpath" -k --resolve "$sni:443:$a" -H "Host: $FASTLY_HOST")
            if [[ $code == 421 ]]; then
                warn "$a refuses the visible name (421): not one of Fastly's shared addresses. Skipped."
                continue
            elif [[ $code == 400 ]]; then
                ok "$a with the visible name $sni: works"
            else
                warn "$a with the visible name $sni: answer $code, expected 400"
                ask_yn "Add it anyway?" n || continue
            fi
            if [[ $PROBE_VALID == y ]]; then
                extra='{"pinned_peer_cert_sha256": null, "verify_peer_cert_by_name": []}'
            elif [[ $PROBE_CHAIN == y && -n $PROBE_NAME ]]; then
                # the certificate is Fastly's own: accept it by its real name (still works after a renewal)
                extra=$(jq -nc --arg n "$PROBE_NAME" '{verify_peer_cert_by_name: [$n], pinned_peer_cert_sha256: null}')
            else
                extra=$(jq -nc --arg p "$PROBE_PIN" '{pinned_peer_cert_sha256: $p, verify_peer_cert_by_name: []}')
            fi
            i=$((i + 1))
            if [[ $plain == n ]]; then used+="${used:+ }$a"; fi
            hosts=$(jq -c --arg a "$a" --arg sni "$sni" --arg host "$FASTLY_HOST" --argjson i "$i" --argjson extra "$extra" \
                '. + [ ({ remark: "🌐 Fastly \($i)", inbound_tag: "VLESS_XHTTP_TLS", address: [$a], port: 443,
                          sni: [$sni], host: [$host], path: null, security: "tls", alpn: ["h2"],
                          fingerprint: "chrome", is_disabled: false, priority: (40 + $i) } + $extra) ]' <<<"$hosts")
        done
    done
    [[ $i -gt 0 ]] || { warn "No Fastly entry was created."; return 0; }
    if [[ -n $used ]]; then FASTLY_ADDRS=$used; save_state; fi      # forget addresses that do not work
    printf '%s' "$hosts" >"$TMPD/fastly.json"

    local done_api=0 n fail=0 old h
    if need_api && load_hosts; then
        n=$(jq 'length' "$TMPD/fastly.json")
        for ((i = 0; i < n; i++)); do
            upsert_host "$(jq -c ".[$i]" "$TMPD/fastly.json")" || fail=1
        done
        [[ $fail -eq 0 ]] && done_api=1
        # Fastly entries of an earlier run that are not in the new list
        old=$(tf_fst_old "$TMPD/hosts.json" "$TMPD/fastly.json")
        while read -r h; do
            [[ -n $h ]] || continue
            if disable_host "$h"; then
                ok "Old entry switched off: $(jq -r '.remark' <<<"$h")"
            fi
        done <<<"$old"
    fi
    if [[ $done_api -eq 0 ]]; then
        print_hosts_table "$TMPD/fastly.json"
        todo "Dashboard → Hosts: add the hosts above by hand." \
             "  Here SNI and Host are DIFFERENT:  SNI = the value in the table   Host = $FASTLY_HOST" \
             "$(jq -r '.[] | select((.verify_peer_cert_by_name // []) | length > 0) | "  \(.remark): Verify peer certificate by name = \(.verify_peer_cert_by_name[0])"' "$TMPD/fastly.json")" \
             "$(jq -r '.[] | select(.pinned_peer_cert_sha256 != null) | "  \(.remark): Pinned peer certificate SHA-256 = \(.pinned_peer_cert_sha256)"' "$TMPD/fastly.json")"
        wait_user
    fi
    if jq -e --arg p "$FASTLY_PLAIN" 'any(.sni[0] == $p)' "$TMPD/fastly.json" >/dev/null 2>&1; then
        info "The last Fastly entry shows $FASTLY_PLAIN instead of the website. It is for apps"
        info "with an older core that cannot check the certificate by name."
    fi
    info "Test all entries with real data:  bash $0 --only datatest      Then everyone updates the subscription."
    return 0
}

# tf_fst_old HOSTS NEW -> active Fastly entries of an earlier run that are not in NEW
tf_fst_old() {
    jq -c --slurpfile new "$2" '($new[0] | map(.remark)) as $r
        | .[] | select((.is_disabled | not) and (.remark | startswith("🌐 Fastly")) and ((.remark as $x | $r | index($x)) | not))' "$1"
}

step_fastly() {
    if [[ $OPT_FASTLY != y ]]; then
        [[ $ONLY == fastly ]] || return 0
        info "The Fastly road is switched off in your answers."
        ask_yn "Switch it on now? (this also opens port $XHTTP_PORT for Fastly's addresses)" y || return 0
        OPT_FASTLY=y
        save_state
        step_firewall
    fi
    step "Fastly: the second CDN"
    if [[ $SELF_SIGNED == y ]]; then
        warn "An emergency certificate is in use. Fastly checks the certificate of your server, so this road"
        info "cannot work yet. First get the real one: bash $0 --only certificate   then: bash $0 --only fastly"
        return 0
    fi
    explain "What Fastly does, in short" \
        "Phone → Fastly → this server. Fastly is a CDN like Cloudflare, but the phone does not show your" \
        "domain name. So this road still works when Iran has blocked your name or your server's IP." \
        "You need two things at Fastly:" \
        "  a domain    a free name like  ab12cd.global.ssl.fastly.net  (not your own domain)" \
        "  a service   the setting that says: send this name to $IPV4" \
        "The script can create both for you, or use what you already have." \
        "Costs: 100 GB and 1 million requests a month are free (Fastly's price page, December 2026). After" \
        "that Fastly charges the card in the account. Every upload of an app counts as a request, so use" \
        "this road as a reserve when Cloudflare does not work, and look at the usage in your account."
    local way def=1 rc
    if [[ -n $FASTLY_HOST ]] && ! fastly_free "$FASTLY_HOST" >/dev/null; then
        info "Saved from an earlier run: '$FASTLY_HOST'. That is not a domain this road can use."
        case $FASTLY_HOST in
            *.fastly.net) info "It looks like an address for DNS records. The name you need ends in .global.ssl.fastly.net." ;;
            *)            info "The name you need ends in .global.ssl.fastly.net." ;;
        esac
        info "You do not have to look for it: with way 1 the script finds or creates it."
        FASTLY_HOST="" FASTLY_ADDRS=""
    fi
    if [[ -n $FASTLY_HOST ]] && [[ $(http_code "https://$FASTLY_HOST$(xhttp_test_path)") == 400 ]]; then
        ok "Your Fastly domain $FASTLY_HOST already works."
        if ask_yn "Keep it and (re)create the entries?" y; then
            fastly_entries
            return 0
        fi
    fi
    while true; do
        explain "How do you want to set it up?" \
            "1) Automatic (recommended). You only create a Fastly account and paste a key (API token)." \
            "   The script then shows your existing domains, and you choose one or create a new one." \
            "   It fills in everything else at Fastly itself." \
            "2) By hand on the Fastly website, with a guide for every click. New or existing service." \
            "3) I already have a finished Fastly domain: only type its name, and the script tests it." \
            "4) Later. Everything else keeps working. Come back with: bash $0 --only fastly"
        ask way "Your choice: 1 = automatic, 2 = by hand, 3 = finished domain, 4 = later" "$def"
        case $way in
            1) fastly_auto || continue ;;
            2) fastly_manual ;;
            3) fastly_type_name ;;
            4) info "Fastly is left for later: bash $0 --only fastly"; return 0 ;;
            *) continue ;;
        esac
        save_state
        rc=0; fastly_check || rc=$?
        case $rc in
            0) break ;;
            2) info "Fastly is left for later: bash $0 --only fastly"; return 0 ;;
        esac
    done
    fastly_entries
    if [[ -n $FASTLY_TOKEN ]]; then
        info "The Fastly token is no longer needed. Delete it: https://manage.fastly.com/account/personal/tokens"
    fi
    return 0
}

explain_code() {
    case $1 in
        000) echo "no answer (DNS not ready yet, or Cloudflare can't be reached)" ;;
        521) echo "Cloudflare: origin refused the connection (nothing listening on that port?)" ;;
        522) echo "Cloudflare: origin timed out (firewall: ufw or Hetzner blocks Cloudflare)" ;;
        525) echo "Cloudflare: TLS handshake with the origin failed (certificate / inbound TLS)" ;;
        526) echo "Cloudflare: invalid origin certificate (Full strict needs a valid cert for the name)" ;;
        5*)  echo "server or Cloudflare error" ;;
        403) echo "refused before it reached Xray (Cloudflare: Security → Bots, or 'Under Attack' mode?)" ;;
        404) echo "your server answers, but this path is not the one in the Xray config" ;;
        *)   echo "answer from your server through Cloudflare" ;;
    esac
}

# check_front   does the front server pass connections on? A normal visitor must get the real website.
check_front() {
    local b code bad=0
    for b in $FRONT_IPS; do
        code=$(http_code "https://$FRONT_TARGET:$FRONT_PORT/" --resolve "$FRONT_TARGET:$FRONT_PORT:$b")
        if [[ $code == 000 ]]; then
            warn "Front server $b: no answer on port $FRONT_PORT ($(http_why "https://$FRONT_TARGET:$FRONT_PORT/" --resolve "$FRONT_TARGET:$FRONT_PORT:$b"))"
            info "Run this script on the front server (role 3), and allow TCP $FRONT_PORT in the firewall of its provider."
            bad=1
        else
            ok "Front server $b: shows the real website $FRONT_TARGET → $code, as it should"
        fi
    done
    return $bad
}

step_verify() {
    step "Checks"
    local name want url code i c all_ok=1
    # name | expected answer (empty = anything from the server) | URL
    # Both Xray inbounds answer 400 to a plain request on the right path and 404 on a wrong one.
    local checks=(
        "Panel/subscription||https://$SUB_FQDN:$PANEL_PORT/"
        "CDN XHTTP inbound|400|https://$CDN_FQDN:$XHTTP_PORT$(xhttp_test_path)"
        "CDN WS inbound|400|https://$CDN_FQDN:$WS_PORT$WS_PATH"
    )
    if [[ $OPT_ECH == y && -n $ECH_PATH ]]; then checks+=("ECH key|200|$(ech_url)"); fi
    for c in "${checks[@]}"; do
        name=${c%%|*}; c=${c#*|}; want=${c%%|*}; url=${c#*|}
        for i in 1 2 3 4 5 6; do
            code=$(http_code "$url")
            [[ $code != 000 && $code != 52? ]] && break
            sleep 10
        done
        if [[ $code == 000 || $code == 5* ]]; then
            warn "$name: $url → $code: $(explain_code "$code")"
            if [[ $name == ECH* ]]; then info "Allow TCP $ECH_PORT in the Hetzner firewall (if you use one), then: bash $0 --only ech"; fi
            all_ok=0
        elif [[ -n $want && $code != "$want" ]]; then
            warn "$name: $url → $code, expected $want: $(explain_code "$code")"
            if [[ $name == ECH* ]]; then
                info "Set it up again: bash $0 --only ech"
            elif [[ $code == 404 ]]; then
                info "Send the config again: bash $0 --only core   then: bash $0 --only hosts"
            fi
            all_ok=0
        else
            ok "$name: $url → $code ($(explain_code "$code"))"
        fi
    done
    check_front || all_ok=0
    [[ $all_ok -eq 1 ]] || warn "Fix the failed checks (howto.md, Troubleshooting), then run: bash $0 --only verify"

    local lines=(
        "Test from your PC (outside Iran):"
        "  1) Import YOUR user's subscription link into v2rayN or Hiddify, update it, and connect with"
        "     each entry in turn. https://ifconfig.me should show $IPV4 every time."
        "  2) The server must NOT answer directly on the CDN ports. In PowerShell, both must time out:"
        "       curl.exe -k -m 8 https://$IPV4:$XHTTP_PORT"
        "       curl.exe -k -m 8 https://$IPV4:$PANEL_PORT"
        "  3) Then someone in Iran tests every entry on mobile data (MCI, Irancell) and home internet."
        "     Write down which entries work on which network. That tells you which roads to keep."
        "     A test only counts if a web page loads. 'Connected' or a ping proves nothing: it only"
        "     shows that Cloudflare answers. Connected but no data? bash $0 --guide"
        "The next step checks from here that every entry really carries data."
    )
    [[ $SCENARIO == bridge ]] && lines+=("  The 🇮🇷 Bridge entries only work after you ran this script on the Iranian VPS.")
    todo "${lines[@]}"
    wait_user
}

# probe_road CONFIG PORT URL   runs an Xray client in the node container with this config and downloads URL
# through it. Sets PROBE_HTTP, PROBE_BYTES, PROBE_TIME; exit code 0 if at least 100 KB arrived.
probe_road() {
    local cfg=$1 port=$2 url=$3 hold pid i out
    PROBE_LOG="$TMPD/probe.log" PROBE_HTTP=000 PROBE_BYTES=0 PROBE_TIME=0
    # The shell in the container takes the config from the first line, and stops Xray when its input ends.
    # So nothing keeps running there, even if this script is interrupted.
    exec {hold}> >(docker exec -i "$NODE_CTR" sh -c \
        'read -r c; printf "%s" "$c" | xray run -c stdin: & p=$!; cat >/dev/null; kill $p; wait $p' >"$PROBE_LOG" 2>&1 || true)
    pid=$!
    { cat "$cfg"; echo; } >&"$hold" || true
    for i in $(seq 1 20); do
        if ss -ltn "sport = :$port" 2>/dev/null | grep -q LISTEN; then break; fi
        sleep 0.5
    done
    out=$(curl -s -o /dev/null --max-time 30 --socks5-hostname "127.0.0.1:$port" \
        -w '%{http_code} %{size_download} %{time_total}' "$url" 2>/dev/null || true)
    read -r PROBE_HTTP PROBE_BYTES PROBE_TIME <<<"${out:-000 0 0}" || true
    PROBE_BYTES=${PROBE_BYTES%%.*}
    exec {hold}>&-
    wait "$pid" 2>/dev/null || true
    [[ $PROBE_HTTP == 2* && $PROBE_BYTES -ge 100000 ]]
}

# tf_uses_ip SUB INDEX "IP IP ..." -> exit code 0 if this entry connects to one of the addresses
tf_uses_ip() {
    jq -e --argjson i "$2" --arg ips "$3" '
        ($ips | split(" ") | map(select(length > 0))) as $l
        | [.[$i].outbounds[]? | .settings? | .. | strings] | any(. as $a | ($l | index($a)) != null)' "$1" >/dev/null 2>&1
}

step_datatest() {
    step "Does every road really carry data?"
    explain "What this test does" \
        "An app says 'connected' as soon as it runs, and a ping only reaches Cloudflare. Neither shows" \
        "that data gets through. This step takes the subscription of one of your users, starts an Xray" \
        "client on this server for each entry, and downloads up to 1 MB through it, like a phone does." \
        "It runs outside Iran. So it finds faults in the server, the config, Cloudflare or the user." \
        "It cannot see what the filter in Iran does." \
        "Nothing is changed. The downloads count as traffic of that user (about 1 MB per entry)."
    find_node_ctr
    if [[ -z $NODE_CTR ]]; then
        warn "No running node container (docker ps), so there is no Xray to test with."
        return 0
    fi
    if ! need_api; then
        info "This test needs the panel API. Without it: import your own link into v2rayN on a PC outside"
        info "Iran and open a web page with each entry."
        return 0
    fi
    tmpd
    if ! api GET "/api/users?status=active&limit=200"; then
        warn "Could not read the users: $(api_err)"
        return 0
    fi
    printf '%s' "$API_BODY" >"$TMPD/users.json"
    if [[ $(jq '.users | length' "$TMPD/users.json") -eq 0 ]]; then
        warn "There is no active user yet. Create one in the group '$GROUP_NAME', then: bash $0 --only datatest"
        return 0
    fi
    info "Active users: $(jq -r '[.users[].username] | (.[0:15] | join(", ")) + (if length > 15 then ", ..." else "" end)' "$TMPD/users.json")"
    info "Best take a person whose phone has the problem: a limit or a wrong group shows up here too."
    local uname uid
    while true; do
        ask uname "Test with the subscription of which user?" "$(jq -r '.users[0].username' "$TMPD/users.json")"
        uid=$(jq -r --arg u "$uname" '[.users[] | select(.username == $u)][0].id // empty' "$TMPD/users.json")
        [[ -n $uid ]] && break
        warn "'$uname' is not an active user. If this person exists in the dashboard, the account is"
        info "limited, expired or disabled: that alone means 'connected, but no data'."
    done
    if ! api GET "/api/user/$uid/subscription/xray"; then
        warn "Could not read the subscription of $uname: $(api_err)"
        return 0
    fi
    printf '%s' "$API_BODY" >"$TMPD/sub.json"
    if ! jq -e 'type == "array" and length > 0' "$TMPD/sub.json" >/dev/null 2>&1; then
        warn "The subscription of $uname is empty. Is the user in the group '$GROUP_NAME'? (--only group, --only hosts)"
        return 0
    fi

    # a file this server can load without any tunnel
    local u url="" direct
    for u in $PROBE_URLS; do
        direct=$(curl -s -o /dev/null --max-time 20 -w '%{http_code} %{size_download}' "$u" 2>/dev/null || true)
        if [[ $direct == 2* && ${direct#* } -ge 100000 ]]; then url=$u; break; fi
    done
    if [[ -z $url ]]; then
        warn "This server cannot load the test files even without a tunnel. Check its internet connection and DNS."
        return 0
    fi

    local port=20808 n i remark good=0 cdn=0 cdn_good=0 ech_bad=0 skipped=0
    while ss -ltn "sport = :$port" 2>/dev/null | grep -q LISTEN; do port=$((port + 1)); done
    n=$(jq 'length' "$TMPD/sub.json")
    echo
    for ((i = 0; i < n; i++)); do
        remark=$(jq -r --argjson i "$i" '.[$i].remarks // "entry \($i + 1)"' "$TMPD/sub.json")
        if chain_on && tf_uses_ip "$TMPD/sub.json" "$i" "$CHAIN_IPS"; then
            info "- $remark: not tested from here. This server must never contact the Iranian server directly."
            info "  The script tests that way on the Iranian server (role 2)."
            skipped=$((skipped + 1))
            continue
        fi
        (umask 077; tf_probe "$TMPD/sub.json" "$i" "$port" >"$TMPD/probe.json")
        if [[ $remark == *CDN* ]]; then cdn=$((cdn + 1)); fi
        if probe_road "$TMPD/probe.json" "$port" "$url"; then
            ok "$remark: data flows ($((PROBE_BYTES / 1000)) KB in ${PROBE_TIME} s)"
            good=$((good + 1))
            if [[ $remark == *CDN* ]]; then cdn_good=$((cdn_good + 1)); fi
        else
            if [[ $remark == *ECH* ]]; then ech_bad=$((ech_bad + 1)); fi
            warn "$remark: no data (HTTP $PROBE_HTTP, $PROBE_BYTES bytes)"
            { grep -iE 'warning|error|fail' "$PROBE_LOG" || true; } | tail -n 2 | cut -c1-220 | sed 's/^/      /'
        fi
    done
    echo
    info "$good of $((n - skipped)) tested entries carry data from here."
    if [[ $ech_bad -gt 0 && $cdn_good -gt 0 ]]; then
        warn "ECH entries fail here although normal Cloudflare entries work. So the fault is on this side."
        info "First: bash $0 --only ech    Still failing: the Xray core of the node may be too old for ECH"
        info "(update it in the dashboard: Nodes)."
    fi
    if [[ $cdn -gt 0 && $cdn_good -eq $cdn ]]; then
        ok "The server, the config, Cloudflare and the user '$uname' are fine: all Cloudflare entries carry data."
        info "If phones in Iran connect with these entries and get no data, the connection is cut on the way"
        info "from the phone to Cloudflare. What to do then:"
        print_nodata
    elif [[ $cdn -gt 0 ]]; then
        warn "Cloudflare entries fail already from outside Iran. So this is not (only) the filter."
        info "Check in this order:  bash $0 --only verify   then  pg-node logs   then the node in the"
        info "dashboard (green?). If all entries fail, look at the user and the node first."
    fi
    info "Run this test again at any time: bash $0 --only datatest"
    return 0
}

# tf_dns_ours grey|orange "IP IP ..."   (record list on stdin) -> "id type name content" of each A/AAAA record
# with this cloud colour that points to one of the addresses
tf_dns_ours() {
    jq -r --arg want "$1" --arg ips "$2" '($ips | split(" ")) as $l
        | .result[] | select((.type == "A" or .type == "AAAA") and (.proxied == ($want == "orange"))
                             and (.content as $c | ($l | index($c)) != null))
        | "\(.id) \(.type) \(.name) \(.content)"'
}

step_dnscleanup() {
    step "Cloudflare: grey records that reveal the server IP"
    need_cf
    local z zid res recs seen=" " id type name content
    for z in "$CDN_FQDN" "$SUB_FQDN"; do
        zid=$(zone_id_of "$z") || continue
        [[ $seen == *" $zid "* ]] && continue
        seen+="$zid "
        res=$(cf GET "/zones/$zid/dns_records?per_page=500")
        cf_ok "$res" || { warn "Could not list DNS records: $(cf_err "$res")"; continue; }
        recs=$(tf_dns_ours grey "$IPV4 $IPV6 $OLD_IPS" <<<"$res")
        if [[ -z $recs ]]; then
            ok "Zone of $z: no grey (DNS only) record points to this server."
            continue
        fi
        warn "These grey records show the server IP to anyone who looks them up:"
        while read -r id type name content; do info "  $type $name → $content"; done <<<"$recs"
        if [[ $HIDDEN == n ]]; then
            info "You chose a road that shows the IP anyway (Reality / No-TLS), so this matters less."
        fi
        info "The old panel name (e.g. arc1) is not needed anymore once everyone has the new link."
        while read -r id type name content; do
            if ask_yn "Delete $type $name → $content?" "$HIDDEN"; then
                res=$(cf DELETE "/zones/$zid/dns_records/$id")
                if cf_ok "$res"; then ok "Deleted $name"; else warn "Could not delete $name: $(cf_err "$res")"; fi
            fi
        done <<<"$recs"
    done
    return 0
}

step_summary() {
    step "Done"
    save_state
    mkdir -p "$OUT_DIR"
    {
        echo "PasarGuard V2 setup - $(date -u +%Y-%m-%dT%H:%MZ)"
        echo "Setup:         $([[ $SCENARIO == solo ]] && echo 'A - outside only' || echo 'B - outside + Iran bridge')"
        echo "Dashboard:     https://$SUB_FQDN:$PANEL_PORT$DASH_PATH"
        echo "Subscriptions: https://$SUB_FQDN:$PANEL_PORT/... (copy each user's link in Users)"
        echo "CDN roads:     $CDN_FQDN  XHTTP :$XHTTP_PORT$XHTTP_PATH   WS :$WS_PORT$WS_PATH"
        [[ -n $CLEAN_IPS ]] && echo "Clean IPs:     $CLEAN_IPS"
        if [[ $OPT_ECH == y && -n $ECH_PATH ]]; then
            echo "ECH:           on, the filter sees cloudflare-ech.com. Key service: systemctl status pg-ech-key, $(ech_url)"
        elif [[ $OPT_ECH == y ]]; then
            echo "ECH:           not finished yet, there are no entries. Do it with: bash setup-v2.sh --only ech"
        fi
        if [[ $OPT_FASTLY == y && -n $FASTLY_ADDRS ]]; then
            echo "Fastly:        $FASTLY_HOST  visible name $FASTLY_SNI  addresses $FASTLY_ADDRS"
        elif [[ $OPT_FASTLY == y ]]; then
            echo "Fastly:        not finished yet, there are no entries. Do it with: bash setup-v2.sh --only fastly"
        fi
        [[ -n $FRONT_IPS ]] && echo "Front server:  $FRONT_IPS port $FRONT_PORT → this server port $FRONT_REALITY_PORT  looks like $FRONT_TARGET"
        [[ $OPT_REALITY == y ]] && echo "Reality:       $IPV4:$REALITY_PORT  target $R_TARGET"
        [[ $OPT_NOTLS == y ]] && echo "No-TLS:        $IPV4:$NOTLS_PORT  fake host $NOTLS_HOST"
        echo "Server IP:     $([[ $HIDDEN == y ]] && echo hidden || echo 'visible (Reality / No-TLS)')"
        if [[ $SELF_SIGNED == y ]]; then
            echo "Certificate:   EMERGENCY (self-signed). Cloudflare SSL mode must be Full. Real one: bash setup-v2.sh --only certificate"
        fi
        if ((${#SKIPPED[@]})); then echo "Skipped steps: ${SKIPPED[*]}   (repeat each: bash setup-v2.sh --only <name>)"; fi
        echo "Core config:   $OUT_DIR/core-config.json"
        echo "Firewall:      $FW_HELPER (weekly via $FW_CRON), settings in $FW_CONF"
        echo "Answers:       $STATE"
        if [[ -n $FRONT_IPS ]]; then
            echo
            echo "For the front server (role 3 of this script):"
            echo "  Outside server IP : $IPV4"
            echo "  Relay line        : $FRONT_PORT:$FRONT_REALITY_PORT"
        fi
        if chain_on; then
            echo
            echo "Chain: phone → Iranian server ($CHAIN_IPS) → relay ($CHAIN_RELAY) → this server"
            echo "  On the relay abroad (role 3)   : outside server IP $IPV4, relay line 443:$FRONT_REALITY_PORT"
            echo "  On the Iranian server (role 2) : choice 1, relay server $CHAIN_RELAY, website $FRONT_TARGET"
            echo "  Never type the address of this server on the Iranian server."
        fi
        if [[ $SCENARIO == bridge ]]; then
            echo
            echo "For the Iranian VPS (role 2 of this script):"
            echo "  Outside server IP : $IPV4"
            echo "  Relays (bridge port → outside port):"
            echo "    $IR_REALITY_PORT → $BRIDGE_REALITY_PORT   Bridge Reality"
            [[ -n $IR_TLS_FQDN ]] && echo "    $IR_TLS_PORT → $XHTTP_PORT   Bridge TLS ($IR_TLS_FQDN)"
            [[ -n $IR_SUB_FQDN ]] && echo "    $IR_SUB_PORT → $PANEL_PORT   subscription (https://$IR_SUB_FQDN:$IR_SUB_PORT)"
            echo "  Relay line to paste there:  $IR_REALITY_PORT:$BRIDGE_REALITY_PORT${IR_TLS_FQDN:+ $IR_TLS_PORT:$XHTTP_PORT}${IR_SUB_FQDN:+ $IR_SUB_PORT:$PANEL_PORT}"
        fi
    } >"$OUT_DIR/SUMMARY.txt"
    chmod 600 "$OUT_DIR/SUMMARY.txt"
    sed 's/^/    /' "$OUT_DIR/SUMMARY.txt"
    info "(saved as $OUT_DIR/SUMMARY.txt)"

    local lines=(
        "Last things, by you:"
        "  • Every user must be in the group '$GROUP_NAME'. Send each person their own subscription link,"
        "    privately. In the app: add it (or press Update if they already have it)."
        "  • Tell them to switch on automatic selection: Hiddify does it by itself; in v2rayNG use"
        "    'Test all' and pick the fastest, and do it again when it stops working."
        "  • Don't share links in groups or channels. A leaked link is how servers get found."
    )
    if [[ $SCENARIO == bridge ]]; then
        lines+=("  • NOW: copy this script to the Iranian VPS, run it there, choose role 2, and enter the"
                "    values from 'For the Iranian VPS' above.")
        if [[ -n $IR_SUB_FQDN ]]; then
            lines+=("  • The subscription for shutdowns is  https://$IR_SUB_FQDN:$IR_SUB_PORT/...  (same path as the"
                    "    normal link). Give it to everyone as a SECOND subscription before the next shutdown.")
        fi
    fi
    if [[ $HIDDEN == n ]]; then
        lines+=("  • This server shows its IP (Reality / No-TLS). Expect Iran to block $IPV4 within weeks."
                "    The CDN entries keep working then. Switch these roads off:  bash $0 --hide")
    fi
    lines+=("  • Phones connect but nothing loads?  bash $0 --only datatest   and   bash $0 --guide")
    todo "${lines[@]}"
}

# =================================================================================================
# Existing installation: detect it at the start and offer to delete it before anything else
# =================================================================================================

FOUND=() FOUND_PATHS=() FOUND_APP=0 FOUND_PG=0

found() {  # found "description" [path...]   remembers the line for the list and the paths for the backup
    FOUND+=("$1")
    shift
    local p
    for p in "$@"; do
        if [[ -e $p ]]; then FOUND_PATHS+=("$p"); fi
    done
    return 0
}

project_ctrs() {  # project_ctrs COMPOSE_PROJECT -> "name (status), ..." of its containers, also stopped ones
    command -v docker >/dev/null 2>&1 || return 0
    docker ps -a --filter "label=com.docker.compose.project=$1" --format '{{.Names}} ({{.Status}})' 2>/dev/null \
        | paste -sd, - | sed 's/,/, /g' || true
}

stop_project() {  # stop_project COMPOSE_PROJECT DIR   stops and removes the containers of one compose project
    command -v docker >/dev/null 2>&1 || return 0
    if [[ -f $2/docker-compose.yml ]]; then
        docker compose -f "$2/docker-compose.yml" -p "$1" down >/dev/null 2>&1 || true
    fi
    local ids
    ids=$(docker ps -aq --filter "label=com.docker.compose.project=$1" 2>/dev/null || true)
    if [[ -n $ids ]]; then
        # shellcheck disable=SC2086
        docker rm -f $ids >/dev/null 2>&1 || true
    fi
    return 0
}

start_project() {  # start_project COMPOSE_PROJECT DIR   (used when a removal is cancelled half way)
    if [[ -f $2/docker-compose.yml ]]; then
        docker compose -f "$2/docker-compose.yml" -p "$1" up -d >/dev/null 2>&1 || true
    fi
    return 0
}

ufw_tagged_count() {  # ufw_tagged_count 'tag1\|tag2' -> number of ufw rules with one of these comments
    command -v ufw >/dev/null 2>&1 || { echo 0; return 0; }
    ufw status 2>/dev/null | grep -c "# \($1\)\$" || true
}

ufw_delete_tagged() {  # ufw_delete_tagged 'tag1\|tag2'   deletes these rules, highest number first
    command -v ufw >/dev/null 2>&1 || return 0
    local n
    while read -r n; do
        ufw --force delete "$n" >/dev/null 2>&1 || true
    done < <(ufw status numbered 2>/dev/null | sed -n "s/^\[ *\([0-9]\+\)\].*# \($1\)\$/\1/p" | sort -rn)
    return 0
}

# Fills FOUND (lines to show), FOUND_PATHS (for the backup) and FOUND_APP (1 = a real installation,
# 0 = at most leftovers such as saved answers).
detect_existing() {  # detect_existing outside|iran
    FOUND=() FOUND_PATHS=() FOUND_APP=0 FOUND_PG=0
    local c n u

    # --- PasarGuard panel and node (on the bridge only if someone installed a node there) ---
    c=$(project_ctrs pasarguard)
    if [[ -d $PANEL_DIR || -x /usr/local/bin/pasarguard || -n $c ]]; then
        found "PasarGuard panel in $PANEL_DIR${c:+   containers: $c}" "$PANEL_DIR"
        FOUND_APP=1
    fi
    if [[ -d $PANEL_DATA ]]; then
        found "Panel data in $PANEL_DATA: ALL USERS, their subscription links, settings, certificates" "$PANEL_DATA"
        FOUND_APP=1
    fi
    for u in /var/lib/mysql/pasarguard /var/lib/postgresql/pasarguard; do
        if [[ -d $u ]]; then
            found "Panel database files in $u" "$u"
            FOUND_APP=1
        fi
    done
    c=$(project_ctrs pg-node)
    if [[ -d $NODE_DIR || -x /usr/local/bin/pg-node || -n $c ]]; then
        found "PasarGuard node (Xray core) in $NODE_DIR${c:+   containers: $c}" "$NODE_DIR"
        FOUND_APP=1
    fi
    if [[ -d $NODE_DATA ]]; then
        found "Node data in $NODE_DATA (node certificate, Xray binary)" "$NODE_DATA"
        FOUND_APP=1
    fi
    if [[ -f /etc/systemd/system/pg-node-service.service ]]; then
        found "Node service unit pg-node-service" /etc/systemd/system/pg-node-service.service
        FOUND_APP=1
    fi
    FOUND_PG=$FOUND_APP      # 1 = panel or node parts are present (the bridge normally has none)

    if [[ $1 == outside ]]; then
        # --- what this script and the old script leave behind ---
        n=$(ufw_tagged_count 'pg-edge\|pg-cf')
        if [[ $n -gt 0 || -e $FW_HELPER || -e /usr/local/sbin/pg-cf-firewall ]]; then
            found "CDN firewall rules: $n ufw rule(s), with the weekly refresh job" \
                "$FW_CONF" /etc/pg-cf-firewall.conf
        fi
        if [[ -e $ECH_UNIT || -e $ECH_HELPER ]]; then
            found "ECH key service pg-ech-key ($(systemctl is-active pg-ech-key 2>/dev/null || true))" "$ECH_UNIT"
        fi
        if [[ -e $OLD_STATE || -d /root/pasarguard-mode ]]; then
            found "Answers and files of the old script ($OLD_STATE, /root/pasarguard-mode)" "$OLD_STATE" /root/pasarguard-mode
        fi
        if [[ -e $STATE || -d $OUT_DIR ]]; then
            found "Answers and files of this script ($STATE, $OUT_DIR)" "$STATE" "$OUT_DIR"
        fi
    else
        # --- relays on the bridge ---
        if [[ -f $HAPROXY_CFG ]] && grep -q 'written by setup-v2.sh' "$HAPROXY_CFG"; then
            n=$(grep -c '^listen pg_relay_' "$HAPROXY_CFG" || true)
            found "HAProxy relay of this script: $n relay(s) in $HAPROXY_CFG ($(systemctl is-active haproxy 2>/dev/null || true))" "$HAPROXY_CFG"
            FOUND_APP=1
        fi
        for u in gost-bridge backhaul; do
            if [[ -f /etc/systemd/system/$u.service ]]; then
                found "Relay service of the old howto: $u ($(systemctl is-active "$u" 2>/dev/null || true))" "/etc/systemd/system/$u.service"
                FOUND_APP=1
            fi
        done
        if [[ -d /root/backhaul ]]; then
            found "Backhaul folder /root/backhaul" /root/backhaul
        fi
        n=$(ufw_tagged_count 'pg-bridge')
        if [[ $n -gt 0 ]]; then
            found "Relay firewall rules: $n ufw rule(s)"
        fi
        if [[ -e $STATE ]]; then
            found "Answers of this script ($STATE)" "$STATE"
        fi
    fi
    return 0
}

remove_pasarguard() {  # panel + node: containers, program folders, data, commands, images
    local f img
    info "Removing the panel and the node"
    systemctl disable --now pg-node-service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/pg-node-service.service /usr/local/bin/pg-node-service
    systemctl daemon-reload >/dev/null 2>&1 || true
    for f in "$PANEL_DIR" "$PANEL_DATA" "$NODE_DIR" "$NODE_DATA" /var/lib/mysql/pasarguard /var/lib/postgresql/pasarguard; do
        if [[ -e $f ]]; then rm -rf --one-file-system -- "$f"; fi
    done
    rm -f /usr/local/bin/pasarguard /usr/local/bin/pg-node \
          /etc/bash_completion.d/pasarguard /etc/bash_completion.d/pg-node
    if command -v docker >/dev/null 2>&1; then
        while read -r img; do
            if [[ -n $img ]]; then docker rmi "$img" >/dev/null 2>&1 || true; fi
        done < <(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -E '^pasarguard/(panel|node):' || true)
    fi
    return 0
}

# The first thing the script does after the role question. Returns normally to go on with the setup.
check_existing() {  # check_existing outside|iran
    local role=$1 l c confirm keep bak rc=0 v busy had_pg
    detect_existing "$role"
    had_pg=$FOUND_PG
    [[ $FOUND_APP -eq 1 ]] || return 0

    step "Existing installation found"
    info "This is already on this machine:"
    for l in "${FOUND[@]}"; do info "  • $l"; done

    if [[ $role == outside ]]; then
        explain "Keep it or delete it?" \
            "1) KEEP and update (recommended when it works). The script changes the existing panel in" \
            "   place. Users and their subscription links stay. Take this to move from the old setup" \
            "   to V2, to add a road, or to add the bridge." \
            "2) DELETE everything listed above, then install fresh. Take this when the install is broken," \
            "   half finished, or you want a clean start." \
            "   COST: every user and every subscription link is gone. Each person needs a new link." \
            "   A copy of all files is saved in $BACKUP_DIR first, so nothing is lost for good." \
            "   Not touched: Docker, acme.sh and its certificates (reused, no new request needed)," \
            "   Cloudflare DNS records, OpenVPN, AmneziaWG, SSH and other ufw rules." \
            "3) STOP here and change nothing."
    else
        explain "Keep it or delete it?" \
            "1) KEEP and update (recommended). The script rewrites the relay config with your answers." \
            "   Old relay services (GOST, Backhaul) keep running; if they use the same ports as the new" \
            "   relays, HAProxy cannot start and the script will tell you." \
            "2) DELETE everything listed above, then set up fresh. Take this to replace an old GOST or" \
            "   Backhaul relay with this script's relay, or after a failed attempt." \
            "   Phones lose the bridge roads until the new relay runs. Users are not affected: they" \
            "   live on the outside server. A copy of the removed files is saved in $BACKUP_DIR first." \
            "   Not touched: the haproxy package, SSH and other ufw rules." \
            "3) STOP here and change nothing."
    fi
    while true; do
        ask c "Your choice: 1 = keep and update, 2 = delete and start fresh, 3 = stop" 1
        case $c in
            1) ok "Keeping the existing installation; it will be updated in place"; return 0 ;;
            2) break ;;
            3) info "Stopped. Nothing was changed."; exit 0 ;;
        esac
    done

    warn "This deletes the installation on THIS machine ($(hostname)). It cannot be undone from the script."
    ask confirm "Type DELETE (capital letters) to confirm, anything else to go back to keeping it" ""
    if [[ $confirm != DELETE ]]; then
        ok "Not deleted. Keeping the existing installation; it will be updated in place"
        return 0
    fi
    if ask_yn "Offer your earlier answers (names, IPs, chosen roads) as defaults in the new setup?" y; then keep=y; else keep=n; fi

    # 1) stop, so the copy of the database is consistent
    info "Stopping the services"
    stop_project pasarguard "$PANEL_DIR"
    stop_project pg-node "$NODE_DIR"
    if [[ $role == iran ]]; then
        systemctl stop haproxy gost-bridge backhaul >/dev/null 2>&1 || true
    fi

    # 2) backup
    if ((${#FOUND_PATHS[@]})); then
        bak=$BACKUP_DIR/pasarguard-removed-$(date +%Y%m%d%H%M%S).tar.gz
        info "Saving a copy first: $bak"
        (umask 077; tar -czf "$bak" "${FOUND_PATHS[@]}" 2>/dev/null) || rc=$?
        if [[ $rc -le 1 && -s $bak ]]; then
            ok "Copy saved: $bak ($(du -h "$bak" | cut -f1)). It holds keys and user data: keep it private."
        else
            rm -f "$bak"
            warn "The copy could not be written (disk full?)."
            if ! ask_yn "Delete WITHOUT a copy?" n; then
                start_project pasarguard "$PANEL_DIR"
                start_project pg-node "$NODE_DIR"
                if [[ $role == iran ]]; then systemctl start haproxy gost-bridge backhaul >/dev/null 2>&1 || true; fi
                die "Nothing was deleted. The services were started again; check with: docker ps"
            fi
        fi
    fi

    # 3) remove
    if [[ $had_pg -eq 1 ]]; then remove_pasarguard; fi
    if [[ $role == outside ]]; then
        ech_remove
        info "Removing the CDN firewall rules (this can take a minute)"
        rm -f "$FW_CRON" /etc/cron.weekly/pg-cf-firewall
        ufw_delete_tagged 'pg-edge\|pg-cf'
        rm -f "$RESTART_HELPER" "$FW_HELPER" "$FW_CONF" /var/lib/pg-edge-firewall.applied /var/log/pg-edge-firewall.log \
              /usr/local/sbin/pg-cf-firewall /etc/pg-cf-firewall.conf /var/lib/pg-cf-firewall.applied \
              /var/log/pg-cf-firewall.log
        rm -rf -- /root/pasarguard-mode "$OUT_DIR"
        rm -f "$OLD_STATE"
    else
        info "Removing the relays"
        systemctl disable gost-bridge backhaul >/dev/null 2>&1 || true
        if [[ -f /etc/systemd/system/gost-bridge.service ]]; then rm -f /usr/local/bin/gost; fi
        rm -f /etc/systemd/system/gost-bridge.service /etc/systemd/system/backhaul.service
        rm -rf -- /root/backhaul
        systemctl daemon-reload >/dev/null 2>&1 || true
        if [[ -f $HAPROXY_CFG ]] && grep -q 'written by setup-v2.sh' "$HAPROXY_CFG"; then
            systemctl disable haproxy >/dev/null 2>&1 || true
            l=$(ls -1t "$HAPROXY_CFG".orig-* 2>/dev/null | head -n1 || true)
            if [[ -n $l ]]; then
                cp -a "$l" "$HAPROXY_CFG"
                info "HAProxy stopped; its original config was put back ($l)"
            else
                rm -f "$HAPROXY_CFG"
            fi
        fi
        ufw_delete_tagged 'pg-bridge'
        rm -f /etc/sysctl.d/99-pg-bridge.conf
    fi

    # 4) answers: the names can be reused; keys and secret paths of the deleted install are not
    if [[ $keep == y ]]; then
        DASH_PATH="" WS_PATH="" XHTTP_PATH="" R_PRIV="" R_SID="" ENC_DEC="" ENC_ENC="" ADMIN_USER=""
        FASTLY_HOST="" FASTLY_ADDRS="" FASTLY_PLAIN="" CLEAN_IPS="" DONE_STEP="" SELF_SIGNED="" OLD_IPS="" ECH_PATH=""
        ROLE=$role
        save_state
    else
        for v in "${SAVED_VARS[@]}"; do printf -v "$v" '%s' ""; done
        ROLE=$role
        rm -f "$STATE"
    fi

    # 5) report
    detect_existing "$role"
    if [[ $FOUND_APP -eq 1 ]]; then
        warn "Some parts could not be removed:"
        for l in "${FOUND[@]}"; do info "  • $l"; done
    else
        ok "The old installation is removed"
    fi
    if [[ $role == outside ]]; then
        busy=$(ss -Hltn 2>/dev/null | awk -v re=":($XHTTP_PORT|$WS_PORT|$PANEL_PORT)\$" '$4 ~ re {print $4}' | sort -u | paste -sd' ' - || true)
        if [[ -n $busy ]]; then
            warn "Something still listens on a port this setup needs: $busy"
            info "Find it with:  ss -ltnp | grep -E ':($XHTTP_PORT|$WS_PORT|$PANEL_PORT) '   and stop it before the core step."
        fi
        info "ufw rules that open a single port to everyone (for example 8443/tcp for Reality) were left"
        info "alone. The firewall step of the new setup closes the ones that would show the server."
    fi
    ask_yn "Continue now with the fresh setup?" y || { info "Stopped. Run the script again when you want to install."; exit 0; }
    return 0
}

# =================================================================================================
# Failover: every step runs guarded. If a step fails, the script does not end: you can try the step
# again, skip it, or stop. A stopped run continues at the same step the next time.
# =================================================================================================

CARRY=""          # brings a step's variables back to the main script (root only, in memory, removed at exit)
CARRY_VARS=(CF_TOKEN FASTLY_TOKEN NODE_CTR NEW_PANEL NEW_NODE HIDDEN API_BASE API_TOKEN API_OFF STEP_NO TMPD)
STEP_DONE=0 GUARD_RESULT="" SKIPPED=()

carry_out() {  # runs when a guarded step ends, however it ends
    local v
    {
        for v in "${SAVED_VARS[@]}" "${CARRY_VARS[@]}"; do printf '%s=%q\n' "$v" "${!v-}"; done
        printf 'STEP_DONE=%q\n' "$STEP_DONE"
    } >"$CARRY" 2>/dev/null || true
}

skip_note() {  # what skipping a step means. Nothing printed = the step cannot be skipped.
    case $1 in
        cloudflare)  echo "You must then create the DNS records yourself: proxied A records for the CDN and the subscription name." ;;
        certificate) echo "Without a certificate the panel and the CDN roads do not work (Cloudflare error 526). Later: --only certificate" ;;
        panelenv)    echo "The panel keeps its current port and path. The dashboard steps after this may not reach it." ;;
        firewall)    echo "The firewall stays as it is: the server may answer everyone on the CDN ports. Later: --only firewall" ;;
        owner)       echo "Create the owner yourself: pasarguard cli generate-temp-key, then open the dashboard." ;;
        node)        echo "Without a connected node no road works. Add it in the dashboard, or later: --only node" ;;
        core)        echo "The Xray config in the panel is not changed. Later: --only core, or paste $OUT_DIR/core-config.json by hand." ;;
        group|hosts|subscription) echo "Do this part in the dashboard by hand (howto.md section 8), or later: --only $1" ;;
        cleanips|ech|fastly|verify|datatest|dnscleanup|summary) echo "Nothing else depends on this step. Later: --only $1" ;;
        newip_dns)    echo "Without it Cloudflare keeps sending to the old address and nothing works. Later: --new-ip again" ;;
        newip_ipv6)   echo "The server then has no working IPv6. The VPN works without it. Later: --new-ip again" ;;
        newip_node)   echo "If the panel reaches the node through the old address, no road works. Later: --new-ip again" ;;
        newip_fastly) echo "The Fastly entries do not work until this is done. Later: --only fastly" ;;
    esac
    return 0
}

# guarded FUNCTION "name shown" ["what skipping means"]
# Sets GUARD_RESULT to done or skipped. Never call it behind "if", "||" or "&&": bash would then
# switch off the stop-on-error rule inside the step.
guarded() {
    local fn=$1 name=$2 note=${3-} rc c no0=$STEP_NO
    if [[ -z $CARRY ]]; then
        CARRY=$(umask 077; mktemp -p /run pgv2.XXXXXX 2>/dev/null || mktemp)
    fi
    while true; do
        : >"$CARRY"
        STEP_DONE=0
        trap ':' INT            # Ctrl+C ends the running step only; the menu below follows
        set +e
        (
            set -e
            IN_STEP=1
            trap carry_out EXIT
            trap 'exit 130' INT
            "$fn"
            STEP_DONE=1
        )
        rc=$?
        set -e
        trap - INT
        if [[ -s $CARRY ]]; then
            # shellcheck disable=SC1090
            . "$CARRY"
        fi
        if [[ $STEP_DONE == 1 ]]; then
            GUARD_RESULT=done
            return 0
        fi
        if [[ $rc -eq 0 ]]; then    # the step ended the run on purpose (you typed q or answered "no")
            save_state
            exit 0
        fi

        STEP_NO=$no0
        if [[ $rc -eq 130 ]]; then
            printf '\n\033[1;31m    "%s" was interrupted (Ctrl+C).\033[0m\n' "$name"
        else
            printf '\n\033[1;31m    "%s" did not finish (see the message above).\033[0m\n' "$name"
        fi
        if [[ -n $note ]]; then
            explain "What now?" \
                "1) Try it again. Do this after a network problem, or after you fixed the cause" \
                "   (you can fix it in a second SSH window and then choose 1 here)." \
                "2) Skip it and go on with the next step." \
                "   $note" \
                "3) Stop. Your answers are saved. Run the script again later: it offers to continue here."
        else
            explain "What now?" \
                "1) Try it again. Do this after a network problem, or after you fixed the cause" \
                "   (you can fix it in a second SSH window and then choose 1 here)." \
                "3) Stop. Your answers are saved. Run the script again later: it offers to continue here." \
                "This part cannot be skipped: what comes after it needs it."
        fi
        while true; do
            if [[ -n $note ]]; then
                ask c "Your choice: 1 = try again, 2 = skip, 3 = stop" 1
            else
                ask c "Your choice: 1 = try again, 3 = stop" 1
            fi
            case $c in
                1)  break ;;
                2)  if [[ -n $note ]]; then
                        warn "Skipped: $name"
                        SKIPPED+=("$name")
                        GUARD_RESULT=skipped
                        return 0
                    fi ;;
                3)  save_state
                    info "Stopped at \"$name\". Run the script again to continue."
                    exit 1 ;;
            esac
        done
    done
}

run_outside() {
    local s i c start=0 next
    if [[ -n $ONLY ]]; then
        [[ " ${OUTSIDE_STEPS[*]} " == *" $ONLY "* ]] || die "Unknown step '$ONLY'. Names: ${OUTSIDE_STEPS[*]}"
        [[ -n $CDN_FQDN && -n $SCENARIO ]] || die "No saved answers yet. Run the script once without --only."
        derive
        guarded "step_$ONLY" "$ONLY"
        save_state
        return 0
    fi

    # continue where the last run stopped?
    if [[ -n $DONE_STEP && -n $CDN_FQDN && -n $SCENARIO ]]; then
        for i in "${!OUTSIDE_STEPS[@]}"; do
            if [[ ${OUTSIDE_STEPS[$i]} == "$DONE_STEP" ]]; then start=$((i + 1)); fi
        done
        if ((start > 0 && start < ${#OUTSIDE_STEPS[@]})); then
            next=${OUTSIDE_STEPS[$start]}
            explain "Continue the last run?" \
                "The last run finished the step '$DONE_STEP' and then stopped." \
                "1) Continue with the next step, '$next'. Take this after a stop or an error." \
                "2) Start at the first step again, for example to change your answers. Finished steps" \
                "   notice what is already done, so this is safe. It only takes longer."
            ask c "Your choice: 1 = continue at '$next', 2 = start at the first step" 1
            if [[ $c == 1 ]]; then derive; else start=0; fi
        else
            start=0
        fi
    fi

    for i in "${!OUTSIDE_STEPS[@]}"; do
        if ((i < start)); then continue; fi
        s=${OUTSIDE_STEPS[$i]}
        guarded "step_$s" "$s" "$(skip_note "$s")"
        if [[ $GUARD_RESULT == done ]]; then DONE_STEP=$s; fi
        save_state
    done
    if ((${#SKIPPED[@]})); then
        warn "Skipped in this run: ${SKIPPED[*]}. Repeat each with:  bash $0 --only <name>"
    fi
    return 0
}

# --hide: switch off the roads that show the server IP, everywhere they live
run_hide() {
    [[ -n $CDN_FQDN && -n $SCENARIO ]] || die "No saved answers yet. Run the script once without --hide."
    local s on=()
    if [[ $OPT_REALITY == y ]]; then on+=("direct Reality (port $REALITY_PORT)"); fi
    if [[ $OPT_NOTLS == y ]]; then on+=("No-TLS (port ${NOTLS_PORT:-8080})"); fi
    explain "Hide the server IP" \
        "Roads that show the IP now: $(if ((${#on[@]})); then printf '%s  ' "${on[@]}"; else echo 'none (leftovers are still cleaned up)'; fi)" \
        "This switches them off and runs these steps again:" \
        "  firewall  closes their ports" \
        "  core      removes their inbounds from Xray" \
        "  group     takes them away from the users" \
        "  hosts     offers to disable every entry that shows the server IP (answer yes)" \
        "  summary   writes SUMMARY.txt again" \
        "Users, links and the Cloudflare entries stay as they are." \
        "An IP that is already blocked stays blocked. The CDN entries do not need it."
    ask_yn "Do this now?" y || exit 0
    OPT_REALITY=n OPT_NOTLS=n
    derive
    save_state
    for s in firewall core group hosts summary; do
        guarded "step_$s" "$s" "$(skip_note "$s")"
        save_state
    done
    if ((${#SKIPPED[@]})); then
        warn "Skipped: ${SKIPPED[*]}. The IP may still be visible. Repeat each with:  bash $0 --only <name>"
    fi
    todo "Now:" \
         "  • Every person must update the subscription. Until then their app keeps the old entry with" \
         "    the server IP. If an app cannot update any more, send the link or the entries by messenger." \
         "  • Grey DNS records show the IP too:   bash $0 --only dnscleanup" \
         "  • Check that the other entries work:  bash $0 --only datatest"
}

# --reality: add Reality through a front server or directly, change it, or switch it off
run_reality() {
    [[ -n $CDN_FQDN && -n $SCENARIO ]] || die "No saved answers yet. Run the script once without --reality."
    local c s now="off" steps=(realitykeys core group hosts firewall summary)
    if [[ -n $FRONT_IPS ]]; then now="through the front server $FRONT_IPS"; fi
    if [[ $OPT_REALITY == y ]]; then now="directly on this server (its address is visible)"; fi
    explain "Reality" \
        "Reality needs no CDN. The phone opens one address abroad, and that looks like a visit to a normal" \
        "website. The weak point is the address: Iran can block it, sooner or later. So the safest way is" \
        "an address that you can throw away." \
        "Now: $now" \
        "1) Through a front server (safest). A second, very small server abroad passes the phones on to" \
        "   this one. If its address gets blocked, you replace only that small server." \
        "2) Directly on this server. Nothing to rent. But the filter sees this server's address. Our first" \
        "   server was blocked after about two weeks like this." \
        "3) Switch Reality off. Closes the ports and removes the entries." \
        "4) Change nothing."
    while true; do
        ask c "Your choice: 1 = front server, 2 = direct, 3 = off, 4 = change nothing" 1
        case $c in
            1)  if ! ask_front; then
                    todo "Rent the front server first:" \
                         "  • The smallest server, Ubuntu 24.04, own IPv4, billed by the hour, outside Iran." \
                         "  • Then run this again:  bash $0 --reality"
                    info "Nothing was changed."
                    exit 0
                fi
                if [[ $OPT_REALITY == y ]]; then info "Direct Reality is switched off, so that this server's address is no longer shown."; fi
                OPT_REALITY=n
                break ;;
            2)  warn "Every phone will contact this server's IP directly, and the IP is in every subscription."
                ask_yn "Show this server's IP ($IPV4) to the filter?" n || continue
                OPT_REALITY=y FRONT_IPS=""
                break ;;
            3)  OPT_REALITY=n FRONT_IPS="" steps=(firewall core group hosts summary); break ;;
            4)  info "Nothing was changed."; exit 0 ;;
        esac
    done
    derive
    save_state
    for s in "${steps[@]}"; do
        guarded "step_$s" "$s" "$(skip_note "$s")"
        save_state
    done
    if ((${#SKIPPED[@]})); then warn "Skipped: ${SKIPPED[*]}. Run again:  bash $0 --reality"; fi
    if [[ -n $FRONT_IPS ]]; then
        todo "Now set up the front server ($FRONT_IPS):" \
             "  1) Copy this script there (from your PC):  scp setup-v2.sh root@${FRONT_IPS%% *}:/root/" \
             "  2) Run it there:  bash /root/setup-v2.sh   and choose role 3." \
             "       Outside server:  $IPV4        Relay line:  $FRONT_PORT:$FRONT_REALITY_PORT" \
             "  3) Then here:  bash $0 --only verify     and     bash $0 --only datatest" \
             "  4) Everybody updates the subscription and uses the entry 🛡️ Reality."
    elif [[ $OPT_REALITY == y ]]; then
        todo "Now:" \
             "  • Hetzner firewall (if you use one): allow TCP $REALITY_PORT." \
             "  • Test:  bash $0 --only datatest" \
             "  • Everybody updates the subscription and uses the entry 🚀 Reality." \
             "  • Blocked later? Get a new address at Hetzner, then:  bash $0 --new-ip"
    else
        todo "Now: everybody updates the subscription." \
             "A front server that you do not need any more costs money until you delete it at its provider."
    fi
}

# --chain: phone → Iranian server → relay server abroad → this server
run_chain() {
    [[ -n $CDN_FQDN && -n $SCENARIO ]] || die "No saved answers yet. Run the script once without --chain."
    [[ -n $FRONT_IPS ]] || die "The chain needs Reality through a front server. First: bash $0 --reality"
    local s had=n
    if [[ -n $CHAIN_IPS ]]; then had=y; fi
    explain "The way through an Iranian server" \
        "phone → Iranian server → small relay server abroad → this server" \
        "Now: $(if chain_on; then echo "$CHAIN_IPS → $CHAIN_RELAY"; else echo off; fi)" \
        "The relay abroad is there so that the Iranian server never contacts this server: the filter" \
        "would see its address. The relay can be a small, cheap server. If it gets blocked, replace it." \
        "Take a provider that is FAST from the Iranian server. On 2026-12-28 Hetzner had 7 MB/s there," \
        "Vultr less than 0.2 MB/s. Test your relay before you go on. On the relay:" \
        "  head -c 10000000 /dev/urandom > /tmp/test.bin && scp /tmp/test.bin root@IRANIAN_IP:/tmp/" \
        "  1 MB/s or more is good. Slow? Delete it and take another one." \
        "The entry of the front server (🛡️ Reality) stays as it is."
    if ! ask_chain; then
        CHAIN_RELAY="" CHAIN_IPS=""
        if [[ $had == n ]]; then info "Nothing was changed."; exit 0; fi
        ask_yn "Remove the way through the Iranian server?" n || { info "Nothing was changed."; exit 0; }
    fi
    derive
    save_state
    for s in firewall hosts summary; do
        guarded "step_$s" "$s" "$(skip_note "$s")"
        save_state
    done
    if ((${#SKIPPED[@]})); then warn "Skipped: ${SKIPPED[*]}. Run again:  bash $0 --chain"; fi
    if chain_on; then
        todo "Now the two other machines, in this order (copy this script to both):" \
             "  1) Relay abroad ($CHAIN_RELAY):  bash setup-v2.sh   role 3" \
             "       Outside server:  $IPV4        Relay line:  443:$FRONT_REALITY_PORT" \
             "  2) Iranian server ($CHAIN_IPS):  bash setup-v2.sh   role 2, choice 1" \
             "       Relay server:  $CHAIN_RELAY        Website:  $FRONT_TARGET" \
             "       It tests the whole way at the end." \
             "  3) Everybody updates the subscription. The new entry is 🇮🇷 Bridge."
    else
        todo "Now: everybody updates the subscription." \
             "Servers that you do not need any more cost money until you delete them at the provider."
    fi
}

# =================================================================================================
# --new-ip: the server got a new address
# =================================================================================================

step_newip() {
    step "New IP address of this server"
    local det4 det6 new4 new6 o olds="" changed=n
    det4=$(own_ip4)
    det6=$(own_ip6)
    case $det4 in 10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) det4="" ;; esac     # behind NAT
    explain "What this does" \
        "You type the new address. The script then changes it everywhere this setup uses it: Cloudflare," \
        "the server's IPv6 setting, the panel, Fastly, and its own saved answers. Users, links, names" \
        "and certificates stay as they are, because the phones use names and not the address." \
        "Do the change at Hetzner BEFORE this. Short version (details: howto.md, section A5):" \
        "  1) Console → IPs → Primary IPs → 'Create Primary IP', same location as the server" \
        "  2) switch the server off, take the old address away, assign the new one, switch it on" \
        "  3) log in with the new address and run this" \
        "Between 2 and the end of this script the VPN does not work." \
        "Good to know: a new address does not help when Iran blocks your domain NAME (bash $0 --guide)."
    info "Saved until now:       IPv4 ${IPV4:-none}   IPv6 ${IPV6:-none}"
    info "The server has now:    IPv4 ${det4:-?}   IPv6 ${det6:-none}"
    info "Press Enter to take the value in brackets. If one of the two did not change, keep it."

    while true; do
        ask new4 "IPv4 address" "${det4:-$IPV4}"
        new4=${new4//[[:space:]]/}; new4=${new4%/32}
        if ! valid_ipv4 "$new4"; then warn "That is not an IPv4 address. Cloudflare and Fastly need one."; continue; fi
        if [[ -n $det4 && $new4 != "$det4" ]] && ! has_ip "$new4"; then
            warn "This server does not have $new4 (it has $det4). Then nobody would reach it any more."
            info "First assign the address at Hetzner, and start the server again."
            ask_yn "Take $new4 anyway?" n || continue
        fi
        break
    done
    while true; do
        ask new6 "IPv6 address (paste it as Hetzner shows it, with ::/64 is fine; - = none)" "${IPV6:-$det6}"
        new6=$(norm_ipv6 "$new6")
        [[ -z $new6 ]] && break
        valid_ipv6 "$new6" && break
        warn "That is not an IPv6 address."
    done

    # remember every earlier address, so a repeated run still finds what points to it
    for o in $OLD_IPS $IPV4 $IPV6; do
        if [[ $o != "$new4" && $o != "$new6" && " $olds " != *" $o "* ]]; then olds+="${olds:+ }$o"; fi
    done
    if [[ $new4 != "$IPV4" || $new6 != "$IPV6" ]]; then changed=y; fi
    if [[ $changed == n && -z $olds ]]; then
        ok "These are the addresses that are already saved. Nothing to change."
        exit 0
    fi
    echo
    if [[ $changed == n ]]; then
        info "These addresses are already saved. The script checks every place again (old: $olds)."
    else
        info "IPv4   ${IPV4:-none}  →  $new4"
        info "IPv6   ${IPV6:-none}  →  ${new6:-none}"
    fi
    ask_yn "Change it everywhere now?" y || exit 0

    if [[ $HIDDEN == n ]]; then
        explain "The new address would be blocked too" \
            "A road that shows the server IP is on:$([[ $OPT_REALITY == y ]] && echo " Reality")$([[ $OPT_NOTLS == y ]] && echo " No-TLS")." \
            "Every phone would contact the new address directly, and it is in every subscription. Both" \
            "servers we ran like that were blocked, after two weeks and after one week."
        if ask_yn "Switch these roads off now? (recommended)" y; then OPT_REALITY=n OPT_NOTLS=n; derive; fi
    fi
    OLD_IPS=$olds IPV4=$new4 IPV6=$new6
    save_state
    ok "Saved"
}

step_newip_dns() {
    step "Cloudflare: DNS records to the new address"
    need_cf
    cf_upsert A "$CDN_FQDN" "$IPV4" true
    cf_upsert A "$SUB_FQDN" "$IPV4" true
    [[ -n $OLD_IPS ]] || return 0
    local z zid res recs seen=" " id type name content new
    for z in "$CDN_FQDN" "$SUB_FQDN"; do
        zid=$(zone_id_of "$z") || die "Cloudflare: no zone found for $z with this token"
        [[ $seen == *" $zid "* ]] && continue
        seen+="$zid "
        res=$(cf GET "/zones/$zid/dns_records?per_page=500")
        cf_ok "$res" || die "Could not list the DNS records: $(cf_err "$res")"
        recs=$(tf_dns_ours orange "$OLD_IPS" <<<"$res")
        # A grey record shows its address to everyone. In hidden mode it must never get the new one: the
        # cleanup step offers to delete it.
        if [[ $HIDDEN == n ]]; then recs+=$'\n'$(tf_dns_ours grey "$OLD_IPS" <<<"$res"); fi
        while read -r id type name content; do
            [[ -n $id ]] || continue
            new=$IPV4
            if [[ $type == AAAA ]]; then new=$IPV6; fi
            if [[ -n $new ]]; then
                ask_yn "$type $name still points to the old address $content. Change it to $new?" y || continue
                res=$(cf PATCH "/zones/$zid/dns_records/$id" "{\"content\":\"$new\"}")
            else
                ask_yn "$type $name points to the old address $content, and there is no new IPv6. Delete it?" y || continue
                res=$(cf DELETE "/zones/$zid/dns_records/$id")
            fi
            if cf_ok "$res"; then ok "Done: $name"; else warn "Could not change $name: $(cf_err "$res")"; fi
        done <<<"$recs"
    done
    return 0
}

# IPv4 comes by DHCP. IPv6 is written in a netplan file at Hetzner and must be changed there.
step_newip_ipv6() {
    local o f old="" file="" bak i
    [[ -n $IPV6 ]] || return 0
    step "IPv6 address on the server"
    if has_ip "$IPV6"; then ok "The server already uses $IPV6"; return 0; fi
    for o in $OLD_IPS; do
        [[ $o == *:* ]] || continue
        for f in "$NETPLAN_DIR"/*.yaml; do
            if [[ -f $f ]] && grep -qF "$o/" "$f"; then old=$o file=$f; break 2; fi
        done
    done
    if [[ -z $file ]]; then
        todo "The server does not use $IPV6 yet, and the script found no netplan file with the old one." \
             "  • nano $NETPLAN_DIR/50-cloud-init.yaml   → under 'addresses' write:  $IPV6/64" \
             "    (the gateway stays  fe80::1 )" \
             "  • netplan generate && netplan apply" \
             "The VPN also works without IPv6, so you can do this later."
        wait_user
        return 0
    fi
    info "Ubuntu still has the old IPv6 in $file:  $old"
    info "The script replaces it, checks the file, and puts the old one back if the network does not come up."
    ask_yn "Do this now?" y || return 0
    mkdir -p "$OUT_DIR"
    bak="$OUT_DIR/$(basename "$file").before-$(date -u +%Y%m%d%H%M%S)"
    cp -p "$file" "$bak"
    sed -i "s#\(^\|[^0-9a-fA-F:]\)$old/#\1$IPV6/#g" "$file"
    if ! netplan generate; then
        cat "$bak" >"$file"
        warn "Netplan does not accept the changed file. The old one is back. Nothing was changed."
        return 0
    fi
    netplan apply || true
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if has_ip "$IPV4" && has_ip "$IPV6"; then break; fi
        sleep "$NET_WAIT"
    done
    if ! has_ip "$IPV4" && [[ -z $(own_ip4) ]]; then
        cat "$bak" >"$file"
        netplan apply || true
        warn "The server lost its IPv4 after the change, so the old file is back: $file"
        return 0
    fi
    if has_ip "$IPV6"; then
        ok "The server uses $IPV6 now (old file: $bak)"
        if ! ping -6 -c 1 -W 4 2606:4700:4700::1111 >/dev/null 2>&1; then
            warn "But IPv6 to the internet gives no answer. Is exactly this network assigned at Hetzner?"
        fi
    else
        warn "The file is changed, but the server does not show $IPV6 yet. Restart the server later:  reboot"
    fi
}

# tf_nodes_old < NODES -> "id api_port name" of each node that the panel reaches through an old address
tf_nodes_old() {
    jq -r --arg old "$OLD_IPS" '($old | split(" ")) as $l | (.nodes // .)[]
        | select(.address as $a | ($l | index($a)) != null) | "\(.id) \(.api_port // 62051) \(.name)"'
}

step_newip_node() {
    step "Panel: the connection to the node"
    if ! need_api || ! api GET "/api/nodes"; then
        todo "Dashboard → Nodes: if the node's address is an old address of this server ($OLD_IPS)," \
             "change it to  127.0.0.1  and save. (Panel and node run on the same machine.)"
        wait_user
        return 0
    fi
    local id ap name rows
    rows=$(tf_nodes_old <<<"$API_BODY")
    if [[ -z $rows ]]; then ok "No node uses the old address. Nothing to change."; return 0; fi
    while read -r id ap name; do
        if api PUT "/api/node/$id" "{\"address\": \"127.0.0.1\", \"api_port\": $ap}"; then
            ok "Node '$name' now uses 127.0.0.1, so the next change of the address does not matter to it"
        else
            warn "Could not change the node '$name': $(api_err)"
        fi
    done <<<"$rows"
}

step_newip_fastly() {
    if [[ $OPT_FASTLY != y || -z $FASTLY_HOST || -z $FASTLY_ADDRS ]]; then return 0; fi     # not set up
    step "Fastly: send the requests to the new address"
    if [[ $(http_code "https://$FASTLY_HOST$(xhttp_test_path)") == 400 ]]; then
        ok "Fastly already reaches this server"
        return 0
    fi
    info "Fastly still sends to the old address. The entries in the apps stay the same."
    local i h rc
    if fst_login && fst_list; then
        for i in "${!FD_NAME[@]}"; do
            h=$(fastly_free "${FD_NAME[$i]}") || continue
            [[ $h == "$FASTLY_HOST" ]] || continue
            if fst_setup "${FD_SID[$i]}" "${FD_VER[$i]}" n "$FASTLY_HOST" n; then
                rc=0; fastly_check || rc=$?
                if [[ $rc -ne 0 ]]; then info "Later: bash $0 --only fastly"; fi
                return 0
            fi
            break
        done
        warn "The script could not change the service of $FASTLY_HOST in this account."
    fi
    todo "By hand on the Fastly website:" \
         "  • https://manage.fastly.com/home  → the service of  $FASTLY_HOST" \
         "  • 'Service configuration' → 'Clone' or 'Clone to edit' → 'Origins' → pencil" \
         "  • Address: $IPV4     Port: $XHTTP_PORT     Enable TLS: Yes     (check all three)" \
         "  • 'Update', then 'Activate' → 'Activate on Production'"
    wait_user
}

run_newip() {
    [[ -n $CDN_FQDN && -n $SCENARIO ]] || die "No saved answers yet. Run the script once without --new-ip."
    derive
    local s was=$HIDDEN steps=(newip_dns newip_ipv6 newip_node) o f left=""
    guarded step_newip "new address"
    save_state
    if [[ $was == n && $HIDDEN == y ]]; then steps+=(firewall core group); fi
    steps+=(hosts newip_fastly dnscleanup verify summary)
    for s in "${steps[@]}"; do
        guarded "step_$s" "$s" "$(skip_note "$s")"
        save_state
    done
    if ((${#SKIPPED[@]})); then warn "Skipped: ${SKIPPED[*]}. Repeat with:  bash $0 --new-ip"; fi

    # other programs on this server that this script does not manage
    for o in $OLD_IPS; do
        for f in $(grep -rlIF -- "$o" /etc/amnezia /etc/wireguard /etc/openvpn /etc/hosts "$PANEL_ENV" "$NODE_ENV" 2>/dev/null || true); do
            [[ " $left " == *" $f "* ]] || left+="${left:+ }$f"
        done
    done
    if [[ -n $left ]]; then
        warn "These files still contain an old address. This script does not change them:"
        for f in $left; do info "  $f"; done
    fi
    local lines=(
        "  • Log in to the server with the new address from now on:  ssh root@$IPV4"
        "  • When everything works: delete the OLD address at Hetzner (IPs → Primary IPs). An IPv4 costs"
        "    money as long as it exists, also without a server."
    )
    if [[ $HIDDEN == y ]]; then
        lines+=("  • Nobody has to change anything in the app: the entries use names, not the address."
                "  • Keep the new address secret: no Reality, no No-TLS, no grey DNS record, and no other VPN"
                "    (OpenVPN, AmneziaWG) that phones in Iran reach directly at this server.")
    else
        lines+=("  • Everyone must update the subscription: it contains the server IP.")
    fi
    if [[ $SCENARIO == bridge ]]; then
        lines+=("  • Iranian VPS: run this script there again and type  $IPV4  as the outside server.")
    fi
    if [[ -n $FRONT_IPS ]]; then
        lines+=("  • Front server ($FRONT_IPS): run this script there again and type  $IPV4  as the outside server.")
        if chain_on; then lines+=("  • Relay of the Iranian chain ($CHAIN_RELAY): the same. The Iranian server needs no change."); fi
    fi
    todo "Last things:" "${lines[@]}" \
         "  • Check that data flows:  bash $0 --only datatest"
}

# =================================================================================================
# IRAN bridge and FRONT server: a plain TCP relay (HAProxy from Ubuntu's own packages, nothing from GitHub)
# =================================================================================================

run_relay() {  # uses ROLE: iran = bridge inside Iran, front = front server abroad
    local def_relays target="outside server"
    if [[ $ROLE == front ]]; then
        def_relays="443:$FRONT_REALITY_PORT"
        step "Front server: what this does"
        explain "Read this first" \
            "This machine will only forward TCP connections to your outside server. It holds no users," \
            "no keys and no panel. Everything stays encrypted between the phone and the outside server." \
            "The filter in Iran sees the address of THIS machine. If Iran blocks it: delete the machine," \
            "make a new one, run the script there, and run  bash setup-v2.sh --reality  on the outside server." \
            "Use it for nothing else: no website, no domain name, no other VPN."
    else
        def_relays="443:$BRIDGE_REALITY_PORT 8443:$XHTTP_PORT $PANEL_PORT:$PANEL_PORT"
        step "Iranian bridge: what this does"
        explain "Read this first" \
            "This machine will only forward TCP connections to your outside server. It holds no users," \
            "no keys and no panel. Everything stays encrypted between the phone and the outside server." \
            "Still: the VPS is registered to a real person in Iran, and its provider answers to the" \
            "authorities. Running a relay is a legal risk for that person. Decide this together." \
            "It only works while this datacenter can reach the outside server (international link)." \
            "Rent with hourly or daily billing, so a VPS without that link can be deleted again."
        explain "Where does this machine send the phones?" \
            "1) To a small RELAY server abroad, which passes them on (recommended). The filter never sees" \
            "   the outside server. Set it up there first with:  bash setup-v2.sh --chain" \
            "2) Directly to the OUTSIDE server (setup B). The filter can see its address."
        local w wdef=1
        [[ $VIA_RELAY == n || ( -z $VIA_RELAY && -n $RELAYS ) ]] && wdef=2
        while true; do
            ask w "Your choice: 1 = relay server abroad, 2 = directly to the outside server" "$wdef"
            case $w in
                1) VIA_RELAY=y; break ;;
                2) VIA_RELAY=n; break ;;
            esac
        done
        # the saved address and ports belong to the other way
        if [[ $w != "$wdef" ]]; then OUTSIDE_IP="" RELAYS=""; fi
        if [[ $VIA_RELAY == y ]]; then def_relays="443:443"; fi
    fi
    ask_yn "Continue and set up the relay on this machine?" y || exit 0

    step "Packages"
    export DEBIAN_FRONTEND=noninteractive
    local need=() p
    for p in haproxy curl ufw; do
        command -v "$p" >/dev/null 2>&1 || need+=("$p")
    done
    if ((${#need[@]})); then
        info "Installing: ${need[*]}  (from Ubuntu's package mirrors)"
        if [[ $ROLE == iran ]]; then
            info "If this hangs, set an Iranian mirror in /etc/apt/sources.list.d/ubuntu.sources, see howto.md"
        fi
        retry 3 10 apt-get update -qq
        retry 2 10 apt-get install -y -qq "${need[@]}" >/dev/null
    fi
    ok "Tools present (haproxy, curl, ufw)"

    step "Questions"
    info "Take the values from the end of the outside script (/root/pasarguard-v2/SUMMARY.txt there)."
    if [[ $ROLE == iran && $VIA_RELAY == y ]]; then target="relay server abroad (NOT the outside server)"; fi
    while true; do
        ask OUTSIDE_IP "IPv4 of the $target" "$OUTSIDE_IP"
        valid_ipv4 "$OUTSIDE_IP" && break
        warn "That is not an IPv4 address."
    done
    if [[ $ROLE == front ]]; then
        explain "Relay" \
            "A relay = a port on this machine that forwards to a port on the outside server." \
            "Phones connect to this machine on 443, and it passes them on to port $FRONT_REALITY_PORT there." \
            "The default matches the outside script. One relay is enough."
    elif [[ $VIA_RELAY == y ]]; then
        while true; do
            ask FRONT_TARGET "Website of the front server (in SUMMARY.txt, needed for the test at the end)" "$FRONT_TARGET"
            valid_fqdn "$FRONT_TARGET" && break
            warn "Give a name like www.example.com."
        done
        info "One relay is enough: port 443 here → port 443 on the relay server."
    else
        explain "Relays" \
            "One relay = a port on this VPS that forwards to a port on the outside server." \
            "Write them as  bridgeport:outsideport  separated by spaces. The defaults match the outside script:" \
            "  443:$BRIDGE_REALITY_PORT    Bridge Reality (phones connect to this VPS on 443)" \
            "  8443:$XHTTP_PORT    Bridge TLS (your own name pointing to this VPS)" \
            "  $PANEL_PORT:$PANEL_PORT  the subscription, so apps can update during a shutdown"
    fi
    while true; do
        ask RELAYS "Relays" "${RELAYS:-$def_relays}"
        local good=1 r
        [[ -n $RELAYS ]] || good=0
        for r in $RELAYS; do
            [[ $r =~ ^[0-9]{1,5}:[0-9]{1,5}$ ]] && valid_port "${r%%:*}" && valid_port "${r##*:}" || good=0
        done
        [[ $good -eq 1 ]] && break
        warn "Use the form $def_relays (numbers only)."
    done
    local detssh myip
    detssh=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)
    ask SSH_PORT "SSH port of this VPS (it stays open)" "${SSH_PORT:-${detssh:-22}}"
    save_state
    myip=$(ip -4 route get "$OUTSIDE_IP" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1 || true)

    step "Can this VPS reach the $target?"
    local r lp tp fail=0
    for r in $RELAYS; do
        tp=${r##*:}
        if tcp_open "$OUTSIDE_IP" "$tp"; then
            ok "$OUTSIDE_IP:$tp answers"
        else
            warn "$OUTSIDE_IP:$tp does not answer"
            fail=1
        fi
    done
    if [[ $fail -eq 1 ]]; then
        if [[ $ROLE == front ]]; then
            info "Usually the outside server does not know this machine yet. Run there:  bash setup-v2.sh --reality"
            info "and give it this machine's IPv4${myip:+ ($myip)}. If it has a firewall at its provider (Hetzner"
            info "Console), allow the port there too."
            info "Is this machine the relay for an Iranian server? Then run  bash setup-v2.sh --chain  there instead."
        elif [[ $VIA_RELAY == y ]]; then
            info "Set up the relay server first (this script, role 3), and allow TCP 443 in the firewall of its"
            info "provider. If it runs and still does not answer, this datacenter cannot reach it: try a relay"
            info "at another provider."
        else
            info "Two possible reasons:"
            info "  1) The outside firewall does not know this VPS yet. On the OUTSIDE server run the script"
            info "     again (setup B) and give it this VPS's public IP${myip:+ (this machine uses $myip)}."
            info "  2) This datacenter has no route abroad right now. Then no relay can work from here:"
            info "     try another provider, or the reverse tunnel in howto.md (Backhaul)."
        fi
        ask_yn "Set up the relay anyway?" y || exit 0
    fi

    step "Network tuning (BBR)"
    cat >/etc/sysctl.d/99-pg-bridge.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_slow_start_after_idle=0
EOF
    sysctl --system >/dev/null 2>&1 || true
    ok "BBR and MTU probing: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"

    step "HAProxy relay"
    for r in $RELAYS; do
        lp=${r%%:*}
        if ss -ltnp "sport = :$lp" 2>/dev/null | grep LISTEN | grep -qv haproxy; then
            warn "Something else already listens on port $lp:"
            ss -ltnp "sport = :$lp" | sed 's/^/    /'
            ask_yn "Continue anyway? (HAProxy will fail to start if the port is taken)" n || exit 1
        fi
    done
    if [[ -f $HAPROXY_CFG ]] && ! grep -q 'written by setup-v2.sh' "$HAPROXY_CFG"; then
        cp -a "$HAPROXY_CFG" "$HAPROXY_CFG.orig-$(date +%Y%m%d%H%M%S)"
        info "The existing $HAPROXY_CFG was saved next to it (*.orig-...)"
    fi
    {
        cat <<'EOF'
# written by setup-v2.sh (relay role). Plain TCP relays to the outside server.
global
    log /dev/log local0 notice
    maxconn 20000
    user haproxy
    group haproxy
    daemon

defaults
    mode tcp
    log global
    option dontlognull
    option tcpka
    maxconn 10000
    retries 2
    timeout connect 8s
    timeout client 30m
    timeout server 30m
    timeout tunnel 2h
EOF
        for r in $RELAYS; do
            lp=${r%%:*}; tp=${r##*:}
            printf '\nlisten pg_relay_%s\n    bind *:%s\n    server outside %s:%s\n' "$lp" "$lp" "$OUTSIDE_IP" "$tp"
        done
    } >"$HAPROXY_CFG"
    haproxy -c -f "$HAPROXY_CFG" >/dev/null || die "HAProxy rejects the config. Run: haproxy -c -f $HAPROXY_CFG"
    systemctl enable haproxy >/dev/null 2>&1 || true
    systemctl restart haproxy
    sleep 2
    systemctl is-active --quiet haproxy || die "HAProxy did not start. Run: journalctl -u haproxy -n 30"
    ok "HAProxy runs with $(wc -w <<<"$RELAYS") relay(s)"

    step "Firewall"
    ufw allow "$SSH_PORT/tcp" >/dev/null
    for r in $RELAYS; do
        ufw allow "${r%%:*}/tcp" comment pg-bridge >/dev/null
    done
    if ! ufw status | grep -q 'Status: active'; then
        if ask_yn "ufw is not active. Turn it on now? (SSH $SSH_PORT is allowed)" y; then
            ufw --force enable >/dev/null
        fi
    fi
    ufw status | sed 's/^/    /'

    step "Done"
    info "Relays on this VPS${myip:+ ($myip)}:"
    for r in $RELAYS; do info "  :${r%%:*}  →  $OUTSIDE_IP:${r##*:}"; done
    if [[ $ROLE == iran && $VIA_RELAY == y ]]; then
        local code
        code=$(http_code "https://$FRONT_TARGET/" --resolve "$FRONT_TARGET:443:127.0.0.1")
        if [[ $code == 000 ]]; then
            warn "The whole way does not work yet: no answer from $FRONT_TARGET through the chain."
            info "Check in this order: 1) the website name is the one in SUMMARY.txt on the outside server,"
            info "2) role 3 runs on the relay server, 3)  bash setup-v2.sh --chain  was run on the outside server,"
            info "4) its firewall at Hetzner (if any) allows TCP $FRONT_REALITY_PORT. Then run this script here again."
        else
            ok "The whole way works: this server → relay → outside server → $FRONT_TARGET answers $code"
        fi
        todo "Next:" \
             "  • If this provider has its own firewall panel: allow TCP 443 there." \
             "  • In Iran: update the subscription and open web pages with the entry 🇮🇷 Bridge." \
             "  • Check here:  systemctl status haproxy     journalctl -u haproxy -n 30"
        return 0
    fi
    if [[ $ROLE == front ]]; then
        todo "Next:" \
             "  • If this provider has its own firewall panel: allow TCP $(for r in $RELAYS; do printf '%s ' "${r%%:*}"; done)there (source: any)." \
             "  • On the outside server:  bash setup-v2.sh --only verify   and   --only datatest" \
             "  • In Iran: update the subscription and open a web page with the entry 🛡️ Reality." \
             "  • Relay for an Iranian server (--chain)? Then go on there: this script, role 2, choice 1." \
             "  • Check here:  systemctl status haproxy     journalctl -u haproxy -n 30"
        return 0
    fi
    todo "Next:" \
         "  • The outside server must list this VPS's public IP as a bridge IP (setup B there)." \
         "    If you add it now, run on the outside server:  bash setup-v2.sh   (answers are kept)." \
         "  • Test from a phone in Iran with the 🇮🇷 Bridge entries (update the subscription first)." \
         "  • Check here:  systemctl status haproxy     journalctl -u haproxy -n 30" \
         "  • The provider may have its own firewall panel: open the relay ports there too." \
         "  • Change the relays later: run this script again."
}

# =================================================================================================
# --selftest: run every JSON transform of this script on dummy data. Changes nothing on the server.
# =================================================================================================

selftest() {
    command -v jq >/dev/null 2>&1 || die "jq is not installed. Run: apt install jq"
    local t bad=0
    t=$(mktemp -d)
    TMPD=$t OUT_DIR=$t
    SCENARIO=bridge OPT_REALITY=y OPT_NOTLS=y OPT_FASTLY=y OPT_JSON=y
    CDN_FQDN=cdn.example.com SUB_FQDN=sub.example.org IPV4=203.0.113.10 IPV6=""
    WS_PATH=/ws-test XHTTP_PATH=/xh-test R_TARGET=www.example.net R_PRIV=PRIVATEKEY R_SID=0123456789abcdef
    NOTLS_PORT=8080 NOTLS_HOST=archive.ubuntu.com ENC_DEC=dec.string ENC_ENC=enc.string
    BRIDGE_IPS="198.51.100.7 198.51.100.8" BR_TARGET=www.aparat.com IR_REALITY_PORT=443
    IR_TLS_FQDN=ir1.example.com IR_TLS_PORT=8443
    derive

    t_ok() {  # t_ok "label" FILTER FILE   (the filter must print true)
        if [[ $(jq -r "$2" "$3" 2>"$t/err") == true ]]; then
            ok "$1"
        else
            warn "FAILED: $1   $(head -c 300 "$t/err" 2>/dev/null)"
            bad=1
        fi
    }

    printf '\n\033[1mSelf-test of version %s (dummy data, nothing on this server is changed)\033[0m\n' "$VERSION"
    build_core_config || true
    t_ok "core config: 5 inbounds with the right tags and ports" \
        '([.inbounds[] | "\(.tag):\(.port)"] | join(" ")) == "VLESS_XHTTP_TLS:443 VLESS_WS_TLS:2053 VLESS_REALITY:8443 VLESS_REALITY_IR:2087 VLESS_ENC_HTTP:8080"' \
        "$t/core-config.json"
    t_ok "core config: Reality target, VLESS Encryption keys, fake HTTP host" \
        '(.inbounds[2].streamSettings.realitySettings.target == "www.example.net:443")
         and (.inbounds[4].settings.decryption == "dec.string") and (.inbounds[4].settings.encryption == "enc.string")
         and (.inbounds[4].streamSettings.tcpSettings.header.request.headers.Host == ["archive.ubuntu.com"])' \
        "$t/core-config.json"

    desired_hosts >"$t/desired.json" 2>"$t/err" || true
    t_ok "hosts: 7 entries, bridge first, roads that show the IP last" \
        '(length == 7) and (.[0].remark == "🇮🇷 Bridge Reality") and (.[1].remark == "🇮🇷 Bridge Reality 2")
         and (.[1].address == ["198.51.100.8"]) and ([.[].priority] == [1,2,3,4,5,60,61])
         and (.[4].path == "/ws-test?ed=2560") and (.[6].security == "none")' "$t/desired.json"
    if print_hosts_table "$t/desired.json" >"$t/table.txt" 2>"$t/err" && [[ $(wc -l <"$t/table.txt") -eq 9 ]]; then
        ok "hosts table prints 7 rows"
    else
        warn "FAILED: hosts table"; bad=1
    fi

    cat >"$t/old-core.json" <<'EOF'
{"id":1,"name":"default","exclude_inbound_tags":[],"fallbacks_inbound_tags":[],
 "config":{"inbounds":[{"tag":"VLESS_REALITY","port":443},{"tag":"MY_EXTRA","port":9443},{"tag":"OLD_XHTTP","port":2053}]}}
EOF
    tf_core_merge "$t/core-config.json" "$t/old-core.json" >"$t/merged.json" 2>"$t/err" || true
    t_ok "core merge: keeps MY_EXTRA, drops same tag and clashing port" \
        '([.inbounds[].tag] | index("MY_EXTRA") != null) and (.inbounds | length == 6)' "$t/merged.json"

    cat >"$t/hosts.json" <<'EOF'
[{"id":1,"remark":"old reality","address":["203.0.113.10"],"inbound_tag":"VLESS_REALITY","is_disabled":false},
 {"id":2,"remark":"gone","address":["cdn.example.com"],"inbound_tag":"VLESS_REALITY_443","is_disabled":false},
 {"id":3,"remark":"cdn","address":["cdn.example.com"],"inbound_tag":"VLESS_XHTTP_TLS","is_disabled":false}]
EOF
    HIDDEN=y
    tf_stale "$t/hosts.json" "$t/core-config.json" | jq -s '.' >"$t/stale.json" 2>"$t/err" || true
    t_ok "stale hosts: finds the server-IP host and the host of a removed inbound" '[.[].id] == [1,2]' "$t/stale.json"

    echo '[{"id":1,"remark":"a","inbound_tag":"VLESS_WS_TLS","address":["198.51.100.7"],"is_disabled":false},
           {"id":2,"remark":"b","inbound_tag":"VLESS_WS_TLS","address":["cdn.example.com"],"is_disabled":false}]' >"$t/hosts-old.json"
    OLD_IPS="198.51.100.7 2001:db8:9::1" tf_stale "$t/hosts-old.json" "$t/core-config.json" | jq -s '.' >"$t/stale-old.json" 2>"$t/err" || true
    t_ok "new IP: finds the entry with the old address" '[.[].id] == [1]' "$t/stale-old.json"
    echo '{"result":[{"id":"r1","type":"A","name":"cdn.example.com","content":"198.51.100.7","proxied":true},
                     {"id":"r2","type":"A","name":"old.example.com","content":"198.51.100.7","proxied":false},
                     {"id":"r3","type":"AAAA","name":"six.example.com","content":"2001:db8:9::1","proxied":true},
                     {"id":"r4","type":"A","name":"web.example.com","content":"192.0.2.1","proxied":true}]}' >"$t/dns.json"
    if [[ $(tf_dns_ours orange "198.51.100.7 2001:db8:9::1" <"$t/dns.json" 2>"$t/err" | cut -d' ' -f1 | paste -sd,) == r1,r3 \
        && $(tf_dns_ours grey "198.51.100.7 2001:db8:9::1" <"$t/dns.json" 2>>"$t/err" | cut -d' ' -f1) == r2 ]]; then
        ok "new IP: finds the orange and the grey DNS records with the old address"
    else
        warn "FAILED: DNS records with the old address   $(head -c 200 "$t/err")"; bad=1
    fi
    echo '{"nodes":[{"id":4,"name":"main","address":"198.51.100.7","api_port":62051},{"id":5,"name":"other","address":"192.0.2.9","api_port":1}]}' >"$t/nodes.json"
    if [[ $(OLD_IPS="198.51.100.7" tf_nodes_old <"$t/nodes.json" 2>"$t/err") == "4 62051 main" ]]; then
        ok "new IP: finds the node with the old address"
    else
        warn "FAILED: node with the old address   $(head -c 200 "$t/err")"; bad=1
    fi
    if jq --arg r "cdn" --argjson d '{"remark":"cdn","port":443,"priority":3}' \
        '[.[] | select(.remark == $r)][0] + $d' "$t/hosts.json" >"$t/upsert.json" 2>"$t/err"; then
        t_ok "host update keeps the id and other fields" '(.id == 3) and (.port == 443) and (.inbound_tag == "VLESS_XHTTP_TLS")' "$t/upsert.json"
    else
        warn "FAILED: host update merge"; bad=1
    fi

    cat >"$t/settings.json" <<'EOF'
{"subscription":{"url_prefix":"","update_interval":12,
 "rules":[{"pattern":"^([Cc]lash|[Ss]tash)","target":"clash"},{"pattern":"^.*","target":"links_base64"}]},"general":{}}
EOF
    tf_settings "$t/settings.json" "https://sub.example.org:2096" y '^([Vv]2rayNG|[Vv]2rayN)' >"$t/settings-body.json" 2>"$t/err" || true
    t_ok "settings: prefix set, xray rule placed before the catch-all" \
        '(.subscription.url_prefix == "https://sub.example.org:2096") and ([.subscription.rules[].target] == ["clash","xray","links_base64"])
         and (.subscription.update_interval == 12) and (has("general") | not)' "$t/settings-body.json"
    jq '{subscription: .subscription}' "$t/settings-body.json" >"$t/settings2.json"
    tf_settings "$t/settings2.json" "https://sub.example.org:2096" y '^([Vv]2rayNG|[Vv]2rayN)' >"$t/settings-body2.json" 2>"$t/err" || true
    t_ok "settings: running twice does not add the rule twice" '.subscription.rules | length == 3' "$t/settings-body2.json"

    cat >"$t/tpl.json" <<'EOF'
{"log":{"loglevel":"warning"},"inbounds":[{"tag":"socks","port":10808,"protocol":"socks"}],
 "outbounds":[{"protocol":"freedom","tag":"DIRECT"},{"protocol":"blackhole","tag":"BLOCK"}],
 "dns":{"servers":["1.1.1.1"]},"routing":{"domainStrategy":"AsIs","rules":[{"type":"field","domain":["x.test"],"outboundTag":"BLOCK"}]}}
EOF
    tf_template "$t/tpl.json" >"$t/tpl1.json" 2>"$t/err" || true
    tf_template "$t/tpl1.json" >"$t/tpl2.json" 2>>"$t/err" || true
    t_ok "template: 4 rules added in front, the existing rule kept, tags taken from the template" \
        '(.routing.rules | length == 5) and (.routing.rules[0].outboundTag == "BLOCK") and (.routing.rules[3].outboundTag == "DIRECT")
         and (.routing.rules[4].domain == ["x.test"]) and (.routing.domainStrategy == "AsIs")' "$t/tpl1.json"
    t_ok "template: running twice changes nothing" '.routing.rules | length == 5' "$t/tpl2.json"
    if jq -n --rawfile c "$t/tpl1.json" '{content: $c}' | jq -e '.content | fromjson | .routing.rules | length == 5' >/dev/null 2>"$t/err"; then
        ok "template: API body carries the template as text"
    else
        warn "FAILED: template API body   $(head -c 200 "$t/err")"; bad=1
    fi

    cat >"$t/sub.json" <<'EOF'
[{"remarks":"a","outbounds":[{"tag":"proxy","protocol":"vless"},{"tag":"DIRECT","protocol":"freedom"}],"routing":{"rules":[1]}},
 {"remarks":"b","outbounds":[{"tag":"proxy-b","protocol":"vless"}],"dns":{}}]
EOF
    tf_probe "$t/sub.json" 1 20808 >"$t/probe.json" 2>"$t/err" || true
    t_ok "data test: client config with the right entry and a local SOCKS port" \
        '(.outbounds[0].tag == "proxy-b") and (.inbounds[0].port == 20808) and (.inbounds[0].listen == "127.0.0.1")
         and (has("routing") | not)' "$t/probe.json"
    if [[ $(wc -l <"$t/probe.json") -ne 1 ]]; then warn "FAILED: the data test config is not one line"; bad=1; fi

    cat >"$t/fst.json" <<'EOF'
[{"id":"S1","name":"shop","type":"vcl","versions":[{"number":1,"active":false},{"number":4,"active":true},{"number":5,"active":false}]},
 {"id":"S2","name":"draft","type":"vcl","versions":[{"number":1,"active":false},{"number":2,"active":false}]},
 {"id":"S3","name":"compute","type":"wasm","versions":[{"number":1,"active":true}]}]
EOF
    if [[ $(tf_fst_services "$t/fst.json" 2>"$t/err") == $'S1\t4\ty\tshop\nS2\t2\tn\tdraft' ]]; then
        ok "Fastly: service list (active version, newest draft, no Compute services)"
    else
        warn "FAILED: Fastly service list   $(head -c 200 "$t/err")"; bad=1
    fi
    printf '[{"name":"pgv2_origin","address":"%s","port":%s,"use_ssl":true,"ssl_cert_hostname":"%s","ssl_sni_hostname":"%s","between_bytes_timeout":300000}]' \
        "$IPV4" "$XHTTP_PORT" "$CDN_FQDN" "$CDN_FQDN" >"$t/fst-b.json"
    echo '[{"name":"pass","type":"recv","content":"return(pass);"}]' >"$t/fst-s.json"
    echo '[]' >"$t/fst-s0.json"
    if [[ $(tf_fst_ok "$t/fst-b.json" "$t/fst-s.json" 2>"$t/err") == true && $(tf_fst_ok "$t/fst-b.json" "$t/fst-s0.json" 2>>"$t/err") == false \
        && $(CDN_FQDN=other.example.com tf_fst_ok "$t/fst-b.json" "$t/fst-s.json" 2>>"$t/err") == false ]]; then
        ok "Fastly: tells a finished service from one that needs work"
    else
        warn "FAILED: Fastly service check   $(head -c 200 "$t/err")"; bad=1
    fi
    echo '[{"id":1,"remark":"🌐 Fastly 1","is_disabled":false},{"id":2,"remark":"🌐 Fastly 4","is_disabled":false},{"id":3,"remark":"cdn","is_disabled":false}]' >"$t/fst-h.json"
    echo '[{"remark":"🌐 Fastly 1"}]' >"$t/fst-n.json"
    if [[ $(tf_fst_old "$t/fst-h.json" "$t/fst-n.json" 2>"$t/err" | jq -r '.id') == 2 ]]; then
        ok "Fastly: finds entries of an earlier run"
    else
        warn "FAILED: old Fastly entries   $(head -c 200 "$t/err")"; bad=1
    fi

    ECH_PATH=/ech-test CLEAN_IPS="198.51.100.21 198.51.100.22 198.51.100.23"
    tf_ech_hosts >"$t/ech.json" 2>"$t/err" || true
    t_ok "ECH: XHTTP, WS and two extra addresses, each with the address of the key" \
        '([.[].remark] == ["🔒 ECH XHTTP","🔒 ECH WS","🔒 ECH alt 1","🔒 ECH alt 2"]) and ([.[].priority] == [11,12,13,14])
         and all(.[]; .ech.xray.config_list == "cloudflare-ech.com+https://cdn.example.com:2083/ech-test" and .sni == ["cdn.example.com"])
         and (.[1].port == 2053) and (.[1].alpn == []) and (.[2].address == ["198.51.100.21"])' "$t/ech.json"
    echo '[{"id":1,"remark":"🔒 ECH WS","is_disabled":false},{"id":2,"remark":"🔒 ECH alt 3","is_disabled":false},{"id":3,"remark":"☁️ CDN WS","is_disabled":false}]' >"$t/ech-h.json"
    if [[ $(tf_ech_old "$t/ech-h.json" "$t/ech.json" 2>"$t/err" | jq -r '.id') == 2 ]]; then
        ok "ECH: finds entries of an earlier run"
    else
        warn "FAILED: old ECH entries   $(head -c 200 "$t/err")"; bad=1
    fi

    # front server
    FRONT_IPS="192.0.2.21 192.0.2.22" FRONT_PORT=443 FRONT_TARGET=www.example.org
    build_core_config 2>"$t/err" || true
    t_ok "front server: own inbound on port $FRONT_REALITY_PORT with its own website" \
        '[.inbounds[] | select(.tag == "VLESS_REALITY_FRONT")][0]
         | (.port == '"$FRONT_REALITY_PORT"') and (.streamSettings.realitySettings.target == "www.example.org:443")
           and (.streamSettings.realitySettings.serverNames == ["www.example.org"]) and (.settings.flow == "xtls-rprx-vision")' \
        "$t/core-config.json"
    desired_hosts >"$t/front.json" 2>"$t/err" || true
    t_ok "front server: one entry for each address, before the CDN entries" \
        '([.[].remark] | index("🛡️ Reality") + 2 == index("☁️ CDN XHTTP"))
         and ([.[] | select(.inbound_tag == "VLESS_REALITY_FRONT") | .address[0]] == ["192.0.2.21","192.0.2.22"])
         and ([.[] | select(.inbound_tag == "VLESS_REALITY_FRONT") | .port] == [443,443])' "$t/front.json"
    cat >"$t/fronthosts.json" <<'EOF'
[{"id":1,"remark":"🛡️ Reality","address":["192.0.2.21"],"inbound_tag":"VLESS_REALITY_FRONT","is_disabled":false},
 {"id":2,"remark":"🛡️ Reality 3","address":["192.0.2.99"],"inbound_tag":"VLESS_REALITY_FRONT","is_disabled":false}]
EOF
    tf_stale "$t/fronthosts.json" "$t/core-config.json" 2>"$t/err" | jq -s '.' >"$t/frontstale.json" 2>>"$t/err" || true
    t_ok "front server: finds the entry of a front server that is gone" '[.[].id] == [2]' "$t/frontstale.json"

    # chain through an Iranian server
    CHAIN_RELAY=192.0.2.31 CHAIN_IPS=192.0.2.99
    desired_hosts >"$t/chain.json" 2>"$t/err" || true
    t_ok "chain: entry with the Iranian address after the front server, the relay is in no entry" \
        '([.[].remark] | index("🇮🇷 Bridge") == index("🛡️ Reality 2") + 1)
         and ([.[] | select(.remark == "🇮🇷 Bridge")][0] | .address == ["192.0.2.99"] and .port == 443 and .inbound_tag == "VLESS_REALITY_FRONT")
         and (([.[].address[]] | index("192.0.2.31")) == null)' "$t/chain.json"
    tf_stale "$t/fronthosts.json" "$t/core-config.json" 2>"$t/err" | jq -s '.' >"$t/chainstale.json" 2>>"$t/err" || true
    t_ok "chain: its entry is not taken for a leftover" 'length == 0' "$t/chainstale.json"
    echo '[{"outbounds":[{"settings":{"vnext":[{"address":"192.0.2.99"}]}}]},{"outbounds":[{"settings":{"address":"192.0.2.21"}}]}]' >"$t/chainsub.json"
    if tf_uses_ip "$t/chainsub.json" 0 "$CHAIN_IPS" && ! tf_uses_ip "$t/chainsub.json" 1 "$CHAIN_IPS"; then
        ok "chain: the data test leaves out the Iranian address"
    else
        warn "FAILED: the data test would contact the Iranian server"; bad=1
    fi
    FRONT_IPS="" CHAIN_RELAY="" CHAIN_IPS=""

    # last, because it writes a new core config: both roads that show the IP are switched off
    OPT_REALITY=n OPT_NOTLS=n
    derive
    build_core_config 2>"$t/err" || true
    cat >"$t/old-core2.json" <<'EOF'
{"config":{"inbounds":[{"tag":"VLESS_REALITY","port":8443},{"tag":"VLESS_ENC_HTTP","port":8080},{"tag":"MY_EXTRA","port":9443}]}}
EOF
    tf_core_merge "$t/core-config.json" "$t/old-core2.json" >"$t/merged2.json" 2>"$t/err" || true
    t_ok "roads switched off: their inbounds are gone and are not kept by accident" \
        '[.inbounds[].tag] == ["VLESS_XHTTP_TLS","VLESS_WS_TLS","VLESS_REALITY_IR","MY_EXTRA"]' "$t/merged2.json"
    if [[ $(tf_off "$t/core-config.json" "$t/old-core2.json" 2>"$t/err") == "VLESS_REALITY, VLESS_ENC_HTTP" ]]; then
        ok "roads switched off: the script names the inbounds it removes"
    else
        warn "FAILED: list of removed inbounds   $(head -c 200 "$t/err")"; bad=1
    fi
    desired_hosts >"$t/desired2.json" 2>"$t/err" || true
    t_ok "roads switched off: no entry shows the server IP" \
        '([.[].address[]] | index("203.0.113.10")) == null' "$t/desired2.json"

    rm -rf "$t"
    TMPD=""
    echo
    if [[ $bad -eq 0 ]]; then
        ok "All self-tests passed."
    else
        die "Some self-tests failed. Do not run the setup with this copy; send the output above to whoever maintains the script."
    fi
}

# =================================================================================================

ONLY="" HIDE=0 NEWIP=0 REALITY=0 CHAIN=0

main() {
    case ${1:-} in
        -h|--help) usage; exit 0 ;;
        --guide)   if [[ -r $STATE ]]; then load_state; fi     # so the text shows your names
                   print_guide; exit 0 ;;
        --selftest) selftest; exit 0 ;;
        --list)    printf '%s\n' "${OUTSIDE_STEPS[@]}"; exit 0 ;;
        --reset)   rm -f "$STATE"; echo "Saved answers removed." ;;
        --only)    ONLY=${2:-}; [[ -n $ONLY ]] || { usage; exit 1; } ;;
        --hide)    HIDE=1 ;;
        --reality) REALITY=1 ;;
        --chain)   CHAIN=1 ;;
        --new-ip|--newip) NEWIP=1 ;;
        "") ;;
        *) usage; exit 1 ;;
    esac

    [[ $EUID -eq 0 ]] || die "Run this as root: sudo -i, then bash $0"
    export DEBIAN_FRONTEND=noninteractive
    [[ -r $TTY ]] || die "This script is interactive. Run it in a terminal (ssh), not through a pipe."

    printf '\033[1m%s\033[0m\n' "PasarGuard V2 setup: outside server, Iranian bridge, front server     version $VERSION"
    info "Every option is explained before you choose. Steps you must do yourself appear in a"
    info "YOUR TURN box; the script waits for Enter. Type q there to stop; run again to continue."

    load_state

    if [[ -n $ONLY ]]; then
        [[ $ROLE == outside ]] || die "--only is for the outside role. Run the script without it first."
        run_outside
        return 0
    fi
    if [[ $HIDE -eq 1 ]]; then
        [[ $ROLE == outside ]] || die "--hide is for the outside role. Run the script without it first."
        run_hide
        return 0
    fi
    if [[ $REALITY -eq 1 ]]; then
        [[ $ROLE == outside ]] || die "--reality is for the outside server. On the front server run the script without options and choose role 3."
        run_reality
        return 0
    fi
    if [[ $CHAIN -eq 1 ]]; then
        [[ $ROLE == outside ]] || die "--chain is for the outside server. On the Iranian server run the script without options and choose role 2."
        run_chain
        return 0
    fi
    if [[ $NEWIP -eq 1 ]]; then
        [[ $ROLE == outside ]] || die "--new-ip is for the outside server. On the bridge or front server run the script without options and type the new address of the outside server."
        run_newip
        return 0
    fi

    explain "Which machine is this?" \
        "1) The server OUTSIDE Iran. It runs the panel, holds the users and is the exit to the internet." \
        "   Run this first. It is all you need for setup A (outside only)." \
        "2) The bridge VPS INSIDE Iran. It only relays, through a relay server abroad" \
        "   (--chain, recommended) or directly (setup B). Set up the outside server first." \
        "3) A FRONT SERVER outside Iran: a very small second server that only passes phones on to the" \
        "   outside server, so that nobody in Iran sees that one's address." \
        "   Run this after  bash setup-v2.sh --reality  on the outside server." \
        "   Also for the relay server between an Iranian server and the outside server (after --chain)."
    local r def=1
    [[ $ROLE == iran ]] && def=2
    [[ $ROLE == front ]] && def=3
    while true; do
        ask r "This machine: 1 = outside server, 2 = Iran bridge, 3 = front server abroad" "$def"
        case $r in
            1) ROLE=outside; break ;;
            2) ROLE=iran; break ;;
            3) ROLE=front; break ;;
        esac
    done
    if [[ $ROLE == outside ]]; then
        check_existing outside
        run_outside
    else
        if [[ $ROLE == front && ( -d $PANEL_DIR || -d $PANEL_DATA ) ]]; then
            die "The panel runs on this machine, so this is the outside server. The front server must be another machine."
        fi
        check_existing iran         # an older relay on this machine
        guarded run_relay "the relay setup"
    fi
}

main "$@"
