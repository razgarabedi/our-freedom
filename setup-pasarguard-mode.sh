#!/usr/bin/env bash
#
# setup-pasarguard-mode.sh - set up a PasarGuard server (Ubuntu 24.04) in one of two modes:
#
#   1) Hide IP     : CDN only. Phones in Iran only ever talk to Cloudflare (VLESS XHTTP + WS over TLS).
#                    The server IP is never contacted from Iran and is not in any subscription.
#   2) Full speed  : Same CDN entries, plus VLESS Reality on 443 and 8443 directly to the server IP.
#                    Faster, but the IP is public and can get blocked (the CDN entries keep working).
#
# In both modes the panel and the subscription move behind Cloudflare (sub.<domain>:2096), so
# family members can still update their subscription when Iran blocks the server IP, and the
# origin ports only accept connections from Cloudflare (ufw).
#
# The script does everything that can be done from the shell (packages, Cloudflare DNS, certificate,
# panel settings, firewall, core config file, checks) and stops with a "YOUR TURN" box for every step
# you must do yourself in a browser (dashboard, Cloudflare, Hetzner). It waits until you press Enter.
#
# Safe to run again: your answers are saved in /etc/pasarguard-mode.env and offered as defaults.
# See howto.md, Part D. Run "bash setup-pasarguard-mode.sh --help" for the options.

set -Eeuo pipefail

# --- fixed values (override with environment variables if you really need to) --------------------

WS_PORT=${WS_PORT:-2053}          # VLESS WS+TLS        (Cloudflare-proxied port)
XHTTP_PORT=${XHTTP_PORT:-2083}    # VLESS XHTTP+TLS     (Cloudflare-proxied port)
PANEL_PORT=${PANEL_PORT:-2096}    # panel + subscription (Cloudflare-proxied port)
REALITY_PORT=${REALITY_PORT:-443}
REALITY2_PORT=${REALITY2_PORT:-8443}

STATE=/etc/pasarguard-mode.env
OUT_DIR=/root/pasarguard-mode
PANEL_ENV=/opt/pasarguard/.env
NODE_ENV=/opt/pg-node/.env
NODE_CERT=/var/lib/pg-node/certs/ssl_cert.pem
CERT_DIR=/var/lib/pasarguard/certs/xray
ACME=/root/.acme.sh/acme.sh
CF_API=https://api.cloudflare.com/client/v4
FW_HELPER=/usr/local/sbin/pg-cf-firewall
FW_CONF=/etc/pg-cf-firewall.conf
FW_CRON=/etc/cron.weekly/pg-cf-firewall
TTY=/dev/tty

# answers (loaded from $STATE if it exists)
MODE="" DOMAIN="" CDN_NAME="" SUB_NAME="" V6_NAME="" IPV4="" IPV6="" SSH_PORT="" DASH_PATH=""
WS_PATH="" XHTTP_PATH="" R1_TARGET="" R2_TARGET="" R_PRIV="" R_SID="" BRIDGE_IPS="" USE_V6=""

# runtime only
CF_TOKEN="" ZONE_ID="" NODE_CTR="" NEW_PANEL=0 NEW_NODE=0 CF_MANUAL=()

# --- output ---------------------------------------------------------------------------------------

STEP_NO=0
step() { STEP_NO=$((STEP_NO + 1)); printf '\n\033[1;32m==> Step %s: %s\033[0m\n' "$STEP_NO" "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    \033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m    WARNING: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

on_error() {
    printf '\033[1;31mERROR: the script stopped at line %s (command: %s).\033[0m\n' "$1" "$2" >&2
    printf 'Your answers so far are saved in %s. Fix the problem and run the script again.\n' "$STATE" >&2
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

# A box with things the user must do by hand. Each argument is one line.
todo() {
    printf '\n\033[1;36m    ┌─ YOUR TURN ────────────────────────────────────────────────────────────\033[0m\n'
    local l
    for l in "$@"; do printf '\033[1;36m    │\033[0m %s\n' "$l"; done
    printf '\033[1;36m    └────────────────────────────────────────────────────────────────────────\033[0m\n'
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

# ask VAR "question" [default]
ask() {
    local __var=$1 q=$2 def=${3-} ans
    if [[ -n $def ]]; then
        read -r -p "    $q [$def]: " ans <"$TTY" || true
    else
        read -r -p "    $q: " ans <"$TTY" || true
    fi
    ans=${ans:-$def}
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
        for v in MODE DOMAIN CDN_NAME SUB_NAME V6_NAME IPV4 IPV6 USE_V6 SSH_PORT DASH_PATH \
                 WS_PATH XHTTP_PATH R1_TARGET R2_TARGET R_PRIV R_SID BRIDGE_IPS; do
            printf '%s=%q\n' "$v" "${!v-}"
        done >"$STATE"
    )
}

usage() {
    cat <<EOF
Usage: bash setup-pasarguard-mode.sh [options]

Sets up PasarGuard in "Hide IP" (CDN only) or "Full speed" (Reality + CDN) mode.
Asks for everything it needs and waits for you at every step you must do by hand.

  --reset     forget the saved answers in $STATE and ask everything again
  -h, --help  show this text

Ports used: WS $WS_PORT, XHTTP $XHTTP_PORT, panel/subscription $PANEL_PORT,
Reality $REALITY_PORT and $REALITY2_PORT (Full speed mode only).
Files written: $STATE, $OUT_DIR/core-config.json, $FW_HELPER, $FW_CONF, $FW_CRON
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

valid_domain() { [[ $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; }
valid_label()  { [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }

# --- Cloudflare API -----------------------------------------------------------------------------------

cf() {  # cf METHOD PATH [JSON]
    local args=(-sS --max-time 30 -X "$1" "$CF_API$2" -H "Authorization: Bearer $CF_TOKEN")
    [[ -n ${3-} ]] && args+=(-H "Content-Type: application/json" --data "$3")
    curl "${args[@]}" || echo '{"success":false,"errors":[{"message":"network error"}]}'
}
cf_ok()  { jq -e '.success == true' >/dev/null 2>&1 <<<"$1"; }
cf_err() { jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null <<<"$1"; }

cf_upsert() {  # cf_upsert TYPE FQDN CONTENT true|false
    local type=$1 name=$2 content=$3 proxied=$4 res id count body
    res=$(cf GET "/zones/$ZONE_ID/dns_records?type=$type&name=$name")
    cf_ok "$res" || die "Cloudflare: cannot read DNS records: $(cf_err "$res")"
    count=$(jq '.result | length' <<<"$res")
    id=$(jq -r '.result[0].id // empty' <<<"$res")
    [[ $count -gt 1 ]] && warn "$name has $count $type records. Only the first is changed. Delete the others in Cloudflare."
    body=$(jq -nc --arg t "$type" --arg n "$name" --arg c "$content" --argjson p "$proxied" \
        '{type:$t, name:$n, content:$c, proxied:$p, ttl:1}')
    if [[ -n $id ]]; then
        res=$(cf PUT "/zones/$ZONE_ID/dns_records/$id" "$body")
    else
        res=$(cf POST "/zones/$ZONE_ID/dns_records" "$body")
    fi
    cf_ok "$res" || die "Cloudflare: cannot save $type $name: $(cf_err "$res")"
    if [[ $proxied == true ]]; then
        ok "DNS $type $name → $content (Proxied, orange cloud)"
    else
        ok "DNS $type $name → $content (DNS only, grey cloud)"
    fi
}

cf_setting() {  # cf_setting ID VALUE "label for manual fallback"
    local res
    res=$(cf PATCH "/zones/$ZONE_ID/settings/$1" "{\"value\":\"$2\"}")
    if cf_ok "$res"; then
        ok "Cloudflare setting $1 = $2"
    else
        warn "Could not set $1 through the API (the DNS token may not allow it): $(cf_err "$res")"
        CF_MANUAL+=("$3")
    fi
}

# =================================================================================================
# Steps
# =================================================================================================

step_checks() {
    step "Checks and packages"
    [[ $EUID -eq 0 ]] || die "Run this as root: sudo -i, then bash $0"
    [[ -r $TTY ]] || die "This script is interactive. Run it in a terminal (ssh), not through a pipe."
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        [[ ${ID:-} == ubuntu ]] || warn "This was written for Ubuntu 24.04. You run ${PRETTY_NAME:-unknown}."
    fi
    export DEBIAN_FRONTEND=noninteractive
    local need=() p
    for p in curl jq openssl ufw socat cron; do
        command -v "$p" >/dev/null 2>&1 || need+=("$p")
    done
    if ((${#need[@]})); then
        info "Installing: ${need[*]}"
        apt-get update -qq
        apt-get install -y -qq "${need[@]}" >/dev/null
    fi
    ok "Tools present (curl, jq, openssl, ufw, socat, cron)"
}

step_questions() {
    step "Questions"
    if [[ -f $STATE ]]; then
        # shellcheck disable=SC1090
        . "$STATE"
        info "Loaded your earlier answers from $STATE. Press Enter to keep a value."
    fi

    echo
    info "Which mode do you want?"
    info "  1) Hide IP   - CDN only (XHTTP + WS through Cloudflare). The server IP is never used"
    info "                 from Iran and is not in any subscription. A bit slower. Recommended."
    info "  2) Full speed - CDN entries plus VLESS Reality on $REALITY_PORT/$REALITY2_PORT straight to the IP."
    info "                 Faster, but the IP is public and Iran can block it (CDN entries keep working)."
    local m def=1
    [[ $MODE == speed ]] && def=2
    while true; do
        ask m "Mode 1 or 2" "$def"
        case $m in
            1) MODE=hide; break ;;
            2) MODE=speed; break ;;
        esac
    done

    while true; do
        ask DOMAIN "Your domain in Cloudflare (the zone, e.g. example.com)" "$DOMAIN"
        DOMAIN=${DOMAIN,,}
        valid_domain "$DOMAIN" && break
        warn "That doesn't look like a domain."
    done
    while true; do
        ask CDN_NAME "Subdomain for the VPN entries through Cloudflare" "${CDN_NAME:-cdn}"
        valid_label "${CDN_NAME,,}" && { CDN_NAME=${CDN_NAME,,}; break; }
        warn "Only a-z, 0-9 and '-' (just the first part, e.g. cdn)."
    done
    while true; do
        ask SUB_NAME "Subdomain for the panel + subscription links" "${SUB_NAME:-sub}"
        valid_label "${SUB_NAME,,}" && [[ ${SUB_NAME,,} != "$CDN_NAME" ]] && { SUB_NAME=${SUB_NAME,,}; break; }
        warn "Only a-z, 0-9 and '-', and not the same as the CDN subdomain."
    done

    local det4 det6
    det4=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1 || true)
    det6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | sed -n 's/.* src \([0-9a-fA-F:]*\).*/\1/p' | head -n1 || true)
    while true; do
        ask IPV4 "This server's public IPv4" "${IPV4:-$det4}"
        [[ $IPV4 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && break
        warn "That is not an IPv4 address."
    done
    if [[ -n ${IPV6:-$det6} ]]; then
        ask IPV6 "This server's public IPv6 (type - for none)" "${IPV6:-$det6}"
        [[ $IPV6 == - ]] && IPV6=""
    else
        ask IPV6 "This server's public IPv6 (empty for none)" ""
    fi
    case $IPV4 in 10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)
        warn "$IPV4 is a private address. Behind NAT, Cloudflare must reach the public IP instead." ;;
    esac

    local detssh
    detssh=$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)
    ask SSH_PORT "SSH port (it will stay open in the firewall)" "${SSH_PORT:-${detssh:-22}}"

    ask BRIDGE_IPS "Iranian bridge server IPs that must still reach this server (Part B), space separated, empty = none" "$BRIDGE_IPS"

    USE_V6=${USE_V6:-n}
    if [[ $MODE == speed && -n $IPV6 ]]; then
        if ask_yn "Also offer Reality over IPv6 (some Iranian mobile networks filter IPv6 less)?" "${USE_V6}"; then
            USE_V6=y
            ask V6_NAME "Subdomain for the IPv6 Reality entry (grey record)" "${V6_NAME:-v6}"
        else
            USE_V6=n
        fi
    fi

    CDN_FQDN="$CDN_NAME.$DOMAIN"
    SUB_FQDN="$SUB_NAME.$DOMAIN"
    save_state

    echo
    info "Summary:"
    info "  Mode            : $([[ $MODE == hide ]] && echo 'Hide IP (CDN only)' || echo 'Full speed (Reality + CDN)')"
    info "  CDN entries     : $CDN_FQDN  ports $WS_PORT (WS) and $XHTTP_PORT (XHTTP)"
    info "  Panel + subs    : https://$SUB_FQDN:$PANEL_PORT"
    info "  Server          : $IPV4 ${IPV6:+/ $IPV6}"
    [[ $MODE == speed ]] && info "  Reality         : $IPV4 ports $REALITY_PORT and $REALITY2_PORT"
    [[ -n $BRIDGE_IPS ]] && info "  Bridge IPs      : $BRIDGE_IPS"
    ask_yn "Is this correct?" y || die "Run the script again and correct the answers."
}

step_panel_install() {
    step "PasarGuard panel"
    if [[ -f $PANEL_ENV ]] && command -v pasarguard >/dev/null 2>&1; then
        ok "Panel is installed ($PANEL_ENV)"
        return
    fi
    warn "The PasarGuard panel is not installed on this server."
    ask_yn "Install it now with the official PasarGuard script?" y || die "The panel is needed. See howto.md A4."
    info "The installer may ask questions. The defaults are fine (SQLite is right for a small server)."
    info "Don't give it a domain: this script adds the certificate and port itself afterwards."
    bash -c "$(curl -fsSL https://github.com/PasarGuard/scripts/raw/main/pasarguard.sh)" @ install
    [[ -f $PANEL_ENV ]] || die "Install finished but $PANEL_ENV is missing. Check the installer output."
    NEW_PANEL=1
    ok "Panel installed"
}

step_cloudflare() {
    step "Cloudflare: token, DNS records, settings"
    if [[ -n ${CF_Token:-} ]]; then
        CF_TOKEN=$CF_Token
        info "Using the Cloudflare token from the CF_Token environment variable."
    else
        todo "Create a Cloudflare API token (or reuse the one from howto.md A6):" \
             "  Cloudflare → My Profile → API Tokens → Create Token → template \"Edit zone DNS\"" \
             "  Zone Resources: Include → Specific zone → $DOMAIN → Continue → Create Token." \
             "  Optional, so the script can also set SSL mode and WebSockets for you:" \
             "  add the permission  Zone → Zone Settings → Edit." \
             "Copy the token. You paste it below (it is not shown and not saved by this script;" \
             "acme.sh stores it for certificate renewals)."
        while [[ -z $CF_TOKEN ]]; do ask_secret CF_TOKEN "Paste the Cloudflare API token"; done
    fi

    local res
    res=$(cf GET "/user/tokens/verify")
    cf_ok "$res" || die "Cloudflare rejected the token: $(cf_err "$res")"
    res=$(cf GET "/zones?name=$DOMAIN")
    ZONE_ID=$(jq -r '.result[0].id // empty' <<<"$res" 2>/dev/null || true)
    if [[ -z $ZONE_ID ]]; then
        warn "Could not look up the zone ID of $DOMAIN with this token."
        info "Cloudflare → $DOMAIN → Overview → right column, API section → Zone ID."
        ask ZONE_ID "Paste the Zone ID" ""
        [[ -n $ZONE_ID ]] || die "No zone ID."
    fi
    ok "Token works, zone $DOMAIN = $ZONE_ID"

    cf_upsert A "$CDN_FQDN" "$IPV4" true
    cf_upsert A "$SUB_FQDN" "$IPV4" true
    if [[ -n $IPV6 ]]; then
        cf_upsert AAAA "$CDN_FQDN" "$IPV6" true
        cf_upsert AAAA "$SUB_FQDN" "$IPV6" true
    fi
    if [[ $MODE == speed && $USE_V6 == y ]]; then
        cf_upsert AAAA "$V6_NAME.$DOMAIN" "$IPV6" false
    fi

    cf_setting ssl strict "SSL/TLS → Overview → encryption mode: Full (strict)"
    cf_setting websockets on "Network → WebSockets: On"

    todo "In Cloudflare → $DOMAIN:" \
         "${CF_MANUAL[@]/#/  • }" \
         "  • Network → gRPC: On   (lets XHTTP use its faster stream-up mode; optional)" \
         "  • SSL/TLS → Edge Certificates → Minimum TLS Version: 1.2 (default is fine)"
    wait_user
}

step_certificate() {
    step "TLS certificate for $CDN_FQDN and $SUB_FQDN"
    local cert=$CERT_DIR/fullchain.pem key=$CERT_DIR/privkey.pem
    mkdir -p "$CERT_DIR"

    cert_covers() {
        [[ -s $cert && -s $key ]] || return 1
        openssl x509 -in "$cert" -noout -checkend 1209600 >/dev/null 2>&1 || return 1
        local h
        for h in "$@"; do
            openssl x509 -in "$cert" -noout -checkhost "$h" 2>/dev/null | grep -q 'does match' || return 1
        done
    }

    if cert_covers "$CDN_FQDN" "$SUB_FQDN"; then
        ok "The existing certificate in $CERT_DIR already covers both names and is valid for 14+ days"
        return
    fi

    # keep the names the current certificate has (e.g. ir1 for the bridge)
    local names=("$CDN_FQDN" "$SUB_FQDN") n
    if [[ -s $cert ]]; then
        while read -r n; do
            [[ -n $n && $n != "$CDN_FQDN" && $n != "$SUB_FQDN" && $n == *"$DOMAIN" ]] && names+=("$n")
        done < <(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -n 's/.*DNS:\(.*\)/\1/p')
    fi
    info "Requesting a Let's Encrypt certificate for: ${names[*]} (Cloudflare DNS check, no open port needed)"

    if [[ ! -x $ACME ]]; then
        info "Installing acme.sh"
        curl -fsSL https://get.acme.sh | sh >/dev/null
    fi
    [[ -x $ACME ]] || die "acme.sh not found at $ACME"

    export CF_Token="$CF_TOKEN" CF_Zone_ID="$ZONE_ID"
    local args=() rc
    for n in "${names[@]}"; do args+=(-d "$n"); done
    set +e
    "$ACME" --issue --server letsencrypt --dns dns_cf --keylength ec-256 "${args[@]}"
    rc=$?
    if [[ $rc -eq 2 ]]; then
        info "acme.sh skipped (not due yet), forcing a new certificate with the new names"
        "$ACME" --issue --server letsencrypt --dns dns_cf --keylength ec-256 "${args[@]}" --force
        rc=$?
    fi
    set -e
    [[ $rc -eq 0 ]] || die "Certificate request failed (acme.sh exit $rc). Read the acme.sh output above."

    if [[ -s $cert ]]; then
        cp -a "$cert" "$cert.bak-$(date +%Y%m%d%H%M%S)"
        cp -a "$key"  "$key.bak-$(date +%Y%m%d%H%M%S)"
        info "Old certificate backed up next to it (*.bak-...)"
    fi
    "$ACME" --install-cert -d "$CDN_FQDN" --ecc \
        --fullchain-file "$cert" --key-file "$key" --reloadcmd "pasarguard restart"
    chmod 644 "$CERT_DIR"/*.pem
    cert_covers "$CDN_FQDN" "$SUB_FQDN" || die "The installed certificate does not cover both names."
    ok "Certificate installed in $CERT_DIR (renews automatically)"
}

step_panel_config() {
    step "Panel on port $PANEL_PORT behind Cloudflare"
    local cur_port cur_cert cur_path ca_type
    cur_port=$(get_env "$PANEL_ENV" UVICORN_PORT)
    cur_cert=$(get_env "$PANEL_ENV" UVICORN_SSL_CERTFILE)
    cur_path=$(get_env "$PANEL_ENV" DASHBOARD_PATH)
    info "Now: port ${cur_port:-8000}, certificate ${cur_cert:-none}, dashboard path ${cur_path:-/dashboard/}"

    if [[ ${cur_port:-8000} != "$PANEL_PORT" ]]; then
        warn "Moving the panel changes every subscription link (new address https://$SUB_FQDN:$PANEL_PORT/...)."
        info "Old links stop working at that moment. Plan to send everyone their new link today"
        info "(do it while the old server/link still works for them, if it does)."
        ask_yn "Move the panel to https://$SUB_FQDN:$PANEL_PORT now?" y || die "Stopped before changing the panel."
    fi

    while true; do
        ask DASH_PATH "Dashboard path (leading and trailing /, hard to guess)" "${DASH_PATH:-${cur_path:-/p-$(randhex 4)/}}"
        [[ $DASH_PATH == /*/ ]] && break
        warn "It must start and end with / (example: /p-3fa9/)."
    done
    save_state

    if openssl x509 -in "$CERT_DIR/fullchain.pem" -noout -issuer 2>/dev/null | grep -qi cloudflare; then
        ca_type=private     # Cloudflare Origin Certificate (only Cloudflare trusts it; fine behind the proxy)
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

    pasarguard restart >/dev/null 2>&1 || pasarguard restart
    local i
    for i in $(seq 1 30); do
        ss -ltn "sport = :$PANEL_PORT" 2>/dev/null | grep -q LISTEN && break
        sleep 2
    done
    if ss -ltn "sport = :$PANEL_PORT" | grep -q LISTEN; then
        ok "Panel listens on port $PANEL_PORT"
    else
        warn "Nothing listens on $PANEL_PORT after 60 s. Check: pasarguard logs"
        ask_yn "Continue anyway?" n || die "Fix the panel first (see howto.md FAQ Q1/Q5)."
    fi
}

write_fw_helper() {
    cat >"$FW_HELPER" <<'HELPER'
#!/usr/bin/env bash
# pg-cf-firewall - written by setup-pasarguard-mode.sh.
# Allows the origin ports only from Cloudflare's IP ranges (and the bridge IPs) in ufw.
# Runs weekly from cron and only changes ufw when the lists or the settings changed.
# Use --force to rewrite the rules anyway.
set -euo pipefail
CONF=/etc/pg-cf-firewall.conf
APPLIED=/var/lib/pg-cf-firewall.applied
TAG=pg-cf
# shellcheck disable=SC1090
. "$CONF"      # CF_PORTS="2053,2083,2096"  EXTRA_SOURCES="1.2.3.4 ..."  EXTRA_PORTS="..."

v4=$(curl -fsS --max-time 20 https://www.cloudflare.com/ips-v4)
v6=$(curl -fsS --max-time 20 https://www.cloudflare.com/ips-v6)
n4=$(grep -cE '^[0-9.]+/[0-9]+$' <<<"$v4" || true)
n6=$(grep -cE '^[0-9a-f:]+/[0-9]+$' <<<"$v6" || true)
if [[ $n4 -lt 10 || $n6 -lt 3 ]]; then
    echo "pg-cf-firewall: the Cloudflare IP list looks wrong ($n4 v4, $n6 v6). Firewall not changed." >&2
    exit 1
fi

want=$(printf '%s\n%s\nports=%s\nextra=%s/%s\n' "$(sort <<<"$v4")" "$(sort <<<"$v6")" \
    "$CF_PORTS" "${EXTRA_SOURCES:-}" "${EXTRA_PORTS:-}")
if [[ ${1:-} != --force && -f $APPLIED ]] && [[ $(cat "$APPLIED") == "$want" ]]; then
    exit 0
fi

# remove the old tagged rules (highest number first so the numbers don't shift)
while read -r n; do
    ufw --force delete "$n" >/dev/null
done < <(ufw status numbered | sed -n "s/^\[ *\([0-9]\+\)\].*# $TAG\$/\1/p" | sort -rn)

for src in $v4 $v6; do
    ufw allow proto tcp from "$src" to any port "$CF_PORTS" comment "$TAG" >/dev/null
done
for src in ${EXTRA_SOURCES:-}; do
    ufw allow proto tcp from "$src" to any port "$EXTRA_PORTS" comment "$TAG" >/dev/null
done
printf '%s\n' "$want" >"$APPLIED"
echo "pg-cf-firewall: ports $CF_PORTS allowed from $n4 + $n6 Cloudflare ranges${EXTRA_SOURCES:+ and $EXTRA_SOURCES}"
HELPER
    chmod 755 "$FW_HELPER"
    printf '#!/bin/sh\n%s >/dev/null 2>>/var/log/pg-cf-firewall.log\n' "$FW_HELPER" >"$FW_CRON"
    chmod 755 "$FW_CRON"
}

step_firewall() {
    step "Firewall (ufw): origin ports only from Cloudflare"
    info "Other rules (for example AmneziaWG/OpenVPN UDP ports) are not touched."
    ufw allow "$SSH_PORT/tcp" >/dev/null
    ok "SSH port $SSH_PORT/tcp allowed"

    local extra_ports="$WS_PORT,$XHTTP_PORT"
    [[ $MODE == speed ]] && extra_ports="$REALITY_PORT,$REALITY2_PORT,$WS_PORT,$XHTTP_PORT"
    cat >"$FW_CONF" <<EOF
# written by setup-pasarguard-mode.sh
CF_PORTS="$WS_PORT,$XHTTP_PORT,$PANEL_PORT"
EXTRA_SOURCES="$BRIDGE_IPS"
EXTRA_PORTS="$extra_ports"
EOF
    write_fw_helper
    "$FW_HELPER" --force
    ok "Cloudflare-only rules added; refreshed weekly by $FW_CRON"

    # remove rules that open these ports to everybody
    local p
    for p in "$WS_PORT" "$XHTTP_PORT" "$PANEL_PORT" 8000; do
        ufw delete allow "$p/tcp" >/dev/null 2>&1 || true
        ufw delete allow "$p" >/dev/null 2>&1 || true
    done
    ok "Removed 'open to everyone' rules for $WS_PORT, $XHTTP_PORT, $PANEL_PORT and 8000 (if there were any)"

    if [[ $MODE == speed ]]; then
        ufw allow "$REALITY_PORT/tcp" >/dev/null
        ufw allow "$REALITY2_PORT/tcp" >/dev/null
        ok "Reality ports $REALITY_PORT and $REALITY2_PORT open to everyone"
    else
        # only the TCP rules: OpenVPN (UDP 443) and AmneziaWG (UDP 8443) may use the same numbers
        for p in "$REALITY_PORT" "$REALITY2_PORT"; do
            ufw delete allow "$p/tcp" >/dev/null 2>&1 || true
            if ufw status | grep -qE "^$p +ALLOW"; then
                warn "ufw has a rule '$p' for TCP and UDP together. It is left alone because a UDP VPN may use it."
                info "If nothing uses UDP $p, remove it with: ufw delete allow $p"
            fi
        done
        ok "TCP ports $REALITY_PORT and $REALITY2_PORT closed (no Reality in Hide IP mode)"
    fi

    if ufw status | grep -qE '^80(/tcp)? +ALLOW'; then
        info "Port 80 is open. It was only needed for the old grey panel certificate (HTTP check)."
        if ask_yn "Close port 80? (the new certificate renews over DNS)" "$([[ $MODE == hide ]] && echo y || echo n)"; then
            ufw delete allow 80/tcp >/dev/null 2>&1 || true
            ufw delete allow 80 >/dev/null 2>&1 || true
            ok "Port 80 closed"
        fi
    fi

    if ! ufw status | grep -q 'Status: active'; then
        ask_yn "ufw is not active. Turn it on now? (SSH $SSH_PORT is allowed)" y && ufw --force enable >/dev/null
    fi
    echo
    ufw status | sed 's/^/    /'

    local hz="$WS_PORT, $XHTTP_PORT, $PANEL_PORT"
    [[ $MODE == speed ]] && hz="$REALITY_PORT, $REALITY2_PORT, $hz"
    todo "Hetzner Cloud Console → Firewalls (only if a firewall is attached to this server):" \
         "  • Inbound TCP $SSH_PORT and $hz must be allowed (source: any)." \
         "    ufw on the server does the Cloudflare-only filtering, so 'any' is fine here." \
         "  • Remove inbound rules you no longer need: 8000$([[ $MODE == hide ]] && echo ", $REALITY_PORT, $REALITY2_PORT"), and 80 if you closed it." \
         "  • Keep the UDP ports of AmneziaWG/OpenVPN if you use them." \
         "No Hetzner firewall attached? Then there is nothing to do."
    wait_user
}

step_owner() {
    step "Owner (admin) account"
    local url="https://$SUB_FQDN:$PANEL_PORT$DASH_PATH"
    if [[ $NEW_PANEL -eq 0 ]] && ask_yn "Do you already have an owner/admin login for this panel?" y; then
        todo "Open the dashboard at its new address and log in:" "  $url"
        wait_user
        return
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
    step "PasarGuard node (Xray core)"
    find_node_ctr
    if [[ -z $NODE_CTR && ! -f $NODE_ENV ]]; then
        warn "The PasarGuard node is not installed."
        ask_yn "Install it now with the official PasarGuard script? (accept the defaults)" y \
            || die "The node is needed. See howto.md A7."
        bash -c "$(curl -sL https://github.com/PasarGuard/scripts/raw/main/pg-node.sh)" @ install
        NEW_NODE=1
        sleep 5
        find_node_ctr
    fi
    [[ -n $NODE_CTR ]] && ok "Node container: $NODE_CTR" || warn "No running node container found (docker ps)."

    if [[ $NEW_NODE -eq 1 ]] || ! ask_yn "Is the node already added in the dashboard and green (connected)?" y; then
        local api port proto
        api=$(get_env "$NODE_ENV" API_KEY)
        port=$(get_env "$NODE_ENV" SERVICE_PORT)
        proto=$(get_env "$NODE_ENV" SERVICE_PROTOCOL)
        echo
        info "Node certificate (copy everything from BEGIN to END):"
        cat "$NODE_CERT" 2>/dev/null | sed 's/^/    /' || warn "Not found: $NODE_CERT"
        todo "Dashboard → Nodes → Create Node:" \
             "  Name: any (e.g. main)   Address: 127.0.0.1   Port: ${port:-62050}" \
             "  Connection type: ${proto:-grpc} (must match SERVICE_PROTOCOL in $NODE_ENV)" \
             "  Certificate (server CA): the block printed above" \
             "  API key: ${api:-<see API_KEY in $NODE_ENV>}" \
             "  Core config: the default one" \
             "Save and wait until the node is green. Red? See howto.md FAQ Q6/Q7."
        wait_user
    fi
}

check_reality_target() {  # prints a short verdict, returns 0 if it looks usable
    local t=$1 v hdr
    v=$(curl -s -o /dev/null --max-time 10 --tlsv1.3 --http2 -w '%{http_version}' "https://$t/" || true)
    hdr=$(curl -sI --max-time 10 "https://$t/" 2>/dev/null | tr -d '\r' || true)
    if [[ $v != 2 ]]; then
        warn "$t: no TLS 1.3 + HTTP/2 connection (got '${v:-nothing}'). Not usable."
        return 1
    fi
    if grep -qi '^server: *cloudflare' <<<"$hdr"; then
        warn "$t is behind Cloudflare. Pick another one."
        return 1
    fi
    ok "$t: TLS 1.3 + HTTP/2 work, not behind Cloudflare"
}

pick_target() {  # pick_target VAR "label" default
    local __var=$1 label=$2 def=$3 t
    while true; do
        ask t "Reality target for $label" "$def"
        t=${t#https://}; t=${t%%/*}; t=${t%%:*}
        if check_reality_target "$t"; then
            printf -v "$__var" '%s' "$t"
            return
        fi
        ask_yn "Use $t anyway?" n && { printf -v "$__var" '%s' "$t"; return; }
    done
}

step_reality() {
    [[ $MODE == speed ]] || return 0
    step "Reality: target sites and keys"
    info "The target is the site Reality pretends to be. Best: a boring site in the same datacenter"
    info "as this server, NOT blocked in Iran, TLS 1.3 + HTTP/2, not behind Cloudflare."
    info "How to find one: howto.md Part D (RealiTLScanner). Big names work but everyone uses them."
    pick_target R1_TARGET "port $REALITY_PORT" "${R1_TARGET:-www.microsoft.com}"
    pick_target R2_TARGET "port $REALITY2_PORT" "${R2_TARGET:-www.apple.com}"

    if [[ -n $R_PRIV ]] && ask_yn "Keep the saved Reality private key and short ID (existing links keep working)?" y; then
        :
    else
        local pasted
        ask pasted "Paste an existing Reality private key to keep old links working (empty = make a new one)" ""
        if [[ -n $pasted ]]; then
            R_PRIV=$pasted
            ask R_SID "Its short ID" "$R_SID"
        else
            find_node_ctr
            [[ -n $NODE_CTR ]] || die "No node container to run 'xray x25519'. Install the node first."
            R_PRIV=$(docker exec "$NODE_CTR" xray x25519 | awk -F': *' 'tolower($1) ~ /private/ {print $2; exit}')
            [[ -n $R_PRIV ]] || die "Could not read the private key from 'xray x25519'."
            R_SID=$(randhex 8)
            ok "New key pair and short ID created (the panel works out the public key itself)"
        fi
    fi
    [[ -n $R_SID ]] || R_SID=$(randhex 8)
    save_state

    todo "Ask someone in Iran to open these WITHOUT VPN, on mobile data and home internet:" \
         "  https://$R1_TARGET     https://$R2_TARGET" \
         "Both must load. (Or: check-host.net → HTTP check → look at the Iran nodes.)" \
         "If one is blocked, run the script again and pick another target."
    wait_user
}

step_core_config() {
    step "Xray core config"
    [[ -n $WS_PATH ]]    || WS_PATH="/ws-$(randhex 6)"
    [[ -n $XHTTP_PATH ]] || XHTTP_PATH="/xh-$(randhex 6)"
    ask WS_PATH    "WS path (keep your current one so existing hosts still match)" "$WS_PATH"
    ask XHTTP_PATH "XHTTP path" "$XHTTP_PATH"
    save_state

    local reality='[]'
    if [[ $MODE == speed ]]; then
        reality=$(jq -n --arg t1 "$R1_TARGET" --arg t2 "$R2_TARGET" --arg k "$R_PRIV" --arg s "$R_SID" \
            --argjson p1 "$REALITY_PORT" --argjson p2 "$REALITY2_PORT" '
          def r($tag; $port; $t): {
            tag: $tag, listen: "::", port: $port, protocol: "vless",
            settings: { clients: [], decryption: "none", flow: "xtls-rprx-vision" },
            streamSettings: { network: "tcp", security: "reality",
              realitySettings: { show: false, target: ($t + ":443"), serverNames: [$t],
                                 privateKey: $k, shortIds: [$s] } },
            sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] } };
          [ r("VLESS_REALITY"; $p1; $t1), r("VLESS_REALITY_8443"; $p2; $t2) ]')
    fi

    mkdir -p "$OUT_DIR"
    jq -n --argjson reality "$reality" --arg cdn "$CDN_FQDN" --arg ws "$WS_PATH" --arg xh "$XHTTP_PATH" \
        --arg crt "$CERT_DIR/fullchain.pem" --arg key "$CERT_DIR/privkey.pem" \
        --argjson wsp "$WS_PORT" --argjson xhp "$XHTTP_PORT" '
      def tls($alpn): { serverName: $cdn, minVersion: "1.2", alpn: $alpn,
                        certificates: [ { certificateFile: $crt, keyFile: $key } ] };
      def sniff: { enabled: true, destOverride: ["http", "tls", "quic"] };
      {
        log: { loglevel: "warning" },
        inbounds: ($reality + [
          { tag: "VLESS_WS_TLS", listen: "::", port: $wsp, protocol: "vless",
            settings: { clients: [], decryption: "none" },
            streamSettings: { network: "ws", wsSettings: { path: $ws, host: $cdn },
                              security: "tls", tlsSettings: tls(["http/1.1"]) },
            sniffing: sniff },
          { tag: "VLESS_XHTTP_TLS", listen: "::", port: $xhp, protocol: "vless",
            settings: { clients: [], decryption: "none" },
            streamSettings: { network: "xhttp", xhttpSettings: { path: $xh, mode: "auto" },
                              security: "tls", tlsSettings: tls(["h2", "http/1.1"]) },
            sniffing: sniff }
        ]),
        outbounds: [ { tag: "DIRECT", protocol: "freedom" }, { tag: "BLOCK", protocol: "blackhole" } ],
        routing: { domainStrategy: "IPIfNonMatch", rules: [
          { type: "field", ip: ["geoip:private"], outboundTag: "BLOCK" },
          { type: "field", protocol: ["bittorrent"], outboundTag: "BLOCK" },
          { type: "field", ip: ["geoip:ir"], outboundTag: "BLOCK" },
          { type: "field", domain: ["regexp:.*\\.ir$"], outboundTag: "BLOCK" } ] }
      }' >"$OUT_DIR/core-config.json"
    chmod 600 "$OUT_DIR/core-config.json"
    ok "Written: $OUT_DIR/core-config.json"

    if [[ $MODE == speed ]] && ss -ltnp "sport = :$REALITY_PORT" 2>/dev/null | grep -v -i xray | grep -q LISTEN; then
        warn "Another program already uses port $REALITY_PORT:"
        ss -ltnp "sport = :$REALITY_PORT" | sed 's/^/    /'
    fi

    echo
    sed 's/^/    /' "$OUT_DIR/core-config.json"
    todo "Dashboard → Nodes → Core Configs → edit the default config →" \
         "replace EVERYTHING with the JSON printed above → Save." \
         "  (Same file on the server: $OUT_DIR/core-config.json." \
         "   On your PC you can fetch it with: scp root@$IPV4:$OUT_DIR/core-config.json .)" \
         "  If your current config has other inbounds you still need, add them back." \
         "Then check on the server that Xray started cleanly:  pg-node logs"
    wait_user
}

step_panel_ui() {
    step "Dashboard: subscription address, group, hosts"
    local inb="VLESS_XHTTP_TLS, VLESS_WS_TLS"
    [[ $MODE == speed ]] && inb="VLESS_REALITY, VLESS_REALITY_8443, VLESS_XHTTP_TLS, VLESS_WS_TLS"

    todo "1) Settings → Subscriptions → URL prefix:  https://$SUB_FQDN:$PANEL_PORT" \
         "   Use a neutral subscription title (no real names)." \
         "2) Groups → your group (e.g. family) → tick exactly: $inb" \
         "$([[ $MODE == hide ]] && echo "   Untick VLESS_REALITY / VLESS_REALITY_8443 if they are still listed.")"
    wait_user

    echo
    info "3) Hosts. Make them look like this (Remark = name shown in the app):"
    echo
    printf '    %-20s %-20s %-22s %-6s %-22s %-22s %-6s %-8s %s\n' \
        Remark Inbound Address Port SNI Host ALPN Security Fingerprint
    printf '    %s\n' "$(printf '%.0s─' $(seq 1 150))"
    if [[ $MODE == speed ]]; then
        printf '    %-20s %-20s %-22s %-6s %-22s %-22s %-6s %-8s %s\n' \
            "🚀 Reality" VLESS_REALITY "$IPV4" "$REALITY_PORT" "(inbound default)" "" "" "default" chrome \
            "🚀 Reality 8443" VLESS_REALITY_8443 "$IPV4" "$REALITY2_PORT" "(inbound default)" "" "" "default" chrome
        [[ $USE_V6 == y ]] && printf '    %-20s %-20s %-22s %-6s %-22s %-22s %-6s %-8s %s\n' \
            "🚀 Reality v6" VLESS_REALITY "$V6_NAME.$DOMAIN" "$REALITY_PORT" "(inbound default)" "" "" "default" chrome
    fi
    printf '    %-20s %-20s %-22s %-6s %-22s %-22s %-6s %-8s %s\n' \
        "☁️ CDN XHTTP" VLESS_XHTTP_TLS "$CDN_FQDN" "$XHTTP_PORT" "$CDN_FQDN" "$CDN_FQDN" h2 tls chrome \
        "☁️ CDN WS" VLESS_WS_TLS "$CDN_FQDN" "$WS_PORT" "$CDN_FQDN" "$CDN_FQDN" "" tls chrome
    echo
    local hostlines=(
        "Dashboard → Hosts: edit or add the hosts in the table above."
        "  • Put '☁️ CDN XHTTP' at the top (apps use the first entry by default)."
        "  • WS path for early data (faster): $WS_PATH?ed=2560   (XHTTP: leave the path empty = inbound path)"
        "  • Clean Cloudflare IPs (howto.md C5): copy the CDN hosts, put the clean IP in Address,"
        "    keep SNI and Host = $CDN_FQDN."
    )
    if [[ $MODE == hide ]]; then
        hostlines+=("  • DELETE or disable every host whose address is the server IP ($IPV4${IPV6:+ / $IPV6})"
                    "    or a grey name pointing to it. In Hide IP mode no host may contain the server IP.")
    fi
    todo "${hostlines[@]}"
    wait_user
}

http_code() {  # http_code URL -> HTTP status (000 = no answer)
    curl -s -o /dev/null --max-time 15 -w '%{http_code}' "$1" || true
}

explain_code() {
    case $1 in
        000) echo "no answer (DNS not ready yet, or Cloudflare can't be reached)" ;;
        521) echo "Cloudflare: origin refused the connection (nothing listening on that port?)" ;;
        522) echo "Cloudflare: origin timed out (firewall: ufw or Hetzner blocks Cloudflare)" ;;
        525) echo "Cloudflare: TLS handshake with the origin failed (certificate / inbound TLS)" ;;
        526) echo "Cloudflare: invalid origin certificate (Full strict needs a valid cert for the name)" ;;
        5*)  echo "server or Cloudflare error" ;;
        *)   echo "answer from your server through Cloudflare" ;;
    esac
}

step_verify() {
    step "Checks through Cloudflare"
    local name url code i all_ok=1
    local checks=(
        "Panel/subscription|https://$SUB_FQDN:$PANEL_PORT/"
        "CDN WS inbound|https://$CDN_FQDN:$WS_PORT$WS_PATH"
        "CDN XHTTP inbound|https://$CDN_FQDN:$XHTTP_PORT$XHTTP_PATH"
    )
    for c in "${checks[@]}"; do
        name=${c%%|*}; url=${c#*|}
        for i in 1 2 3 4 5 6; do
            code=$(http_code "$url")
            [[ $code != 000 && $code != 52? ]] && break
            sleep 10
        done
        if [[ $code == 000 || $code == 5* ]]; then
            warn "$name: $url → $code: $(explain_code "$code")"
            all_ok=0
        else
            ok "$name: $url → $code ($(explain_code "$code"))"
        fi
    done
    [[ $all_ok -eq 1 ]] || warn "Fix the failed checks (see howto.md Part D troubleshooting), then run the script again."

    todo "Test from your PC (outside Iran):" \
         "  1) Import YOUR user's NEW subscription link into v2rayN or Hiddify, update it," \
         "     connect with '☁️ CDN XHTTP', then '☁️ CDN WS'$([[ $MODE == speed ]] && echo ", then the Reality entries")." \
         "     https://ifconfig.me should show $IPV4 (normal: traffic leaves from this server)." \
         "  2) The server must NOT answer directly on the CDN ports. In PowerShell:" \
         "       curl.exe -k -m 8 https://$IPV4:$WS_PORT     → must time out" \
         "       curl.exe -k -m 8 https://$IPV4:$PANEL_PORT  → must time out" \
         "$([[ $MODE == hide ]] && echo "       curl.exe -k -m 8 https://$IPV4:$REALITY_PORT   → must time out")" \
         "  3) Then someone in Iran tests on mobile data (MCI, Irancell) and home internet."
    wait_user
}

step_cleanup_dns() {
    [[ $MODE == hide ]] || return 0
    step "Cloudflare: grey records that reveal the server IP"
    local res recs
    res=$(cf GET "/zones/$ZONE_ID/dns_records?per_page=500")
    cf_ok "$res" || { warn "Could not list DNS records: $(cf_err "$res")"; return 0; }
    recs=$(jq -r --arg a "$IPV4" --arg b "${IPV6:-none}" \
        '.result[] | select((.type=="A" or .type=="AAAA") and .proxied==false and (.content==$a or .content==$b))
         | "\(.id) \(.type) \(.name) \(.content)"' <<<"$res")
    if [[ -z $recs ]]; then
        ok "No grey (DNS only) record points to this server. Anyone looking up your domain only sees Cloudflare."
        return 0
    fi
    warn "These grey records show the server IP to anyone who looks them up:"
    local id type name content
    while read -r id type name content; do
        info "  $type $name → $content"
    done <<<"$recs"
    info "The old panel name (e.g. arc1) is not needed anymore once everyone has the new link."
    while read -r id type name content; do
        if ask_yn "Delete $type $name → $content?" y; then
            res=$(cf DELETE "/zones/$ZONE_ID/dns_records/$id")
            cf_ok "$res" && ok "Deleted $name" || warn "Could not delete $name: $(cf_err "$res")"
        fi
    done <<<"$recs"
}

step_summary() {
    step "Done"
    save_state
    info "Mode: $([[ $MODE == hide ]] && echo 'Hide IP (CDN only)' || echo 'Full speed (Reality + CDN)')"
    info "Dashboard:     https://$SUB_FQDN:$PANEL_PORT$DASH_PATH"
    info "Subscriptions: https://$SUB_FQDN:$PANEL_PORT/... (copy each user's link in Users)"
    info "Core config:   $OUT_DIR/core-config.json"
    info "Firewall:      $FW_HELPER (weekly via $FW_CRON), settings in $FW_CONF"
    info "Your answers:  $STATE (run the script again to change the mode)"
    todo "Last things, by you:" \
         "  • Send every user their NEW subscription link or QR code, privately, one by one." \
         "    In the app: delete the old subscription, add the new one, Update." \
         "  • Don't share links in groups or channels. A leaked link is how servers get found." \
         "$([[ $MODE == speed ]] && echo "  • If Iran blocks $IPV4: users switch to the ☁️ CDN entries; nothing else breaks.")" \
         "  • Old DNS records stay visible on DNS-history sites. If an old grey record ever pointed" \
         "    to THIS IP, it is not fully secret; the steps above still protect it from now on."
}

# =================================================================================================

main() {
    case ${1:-} in
        -h|--help) usage; exit 0 ;;
        --reset)   rm -f "$STATE"; echo "Saved answers removed." ;;
        "") ;;
        *) usage; exit 1 ;;
    esac

    printf '\033[1m%s\033[0m\n' "PasarGuard mode setup: Hide IP (CDN only) or Full speed (Reality + CDN)"
    info "Every step you must do yourself appears in a YOUR TURN box; the script waits for Enter."
    info "Type q at any of those prompts to stop. Running the script again continues safely."

    step_checks
    step_questions
    step_panel_install
    step_cloudflare
    step_certificate
    step_panel_config
    step_firewall
    step_owner
    step_node
    step_reality
    step_core_config
    step_panel_ui
    step_verify
    step_cleanup_dns
    step_summary
}

main "$@"
