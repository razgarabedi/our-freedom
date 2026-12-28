# HOWTO: Your own PasarGuard VPN panel for family and friends in Iran

> **This is the old guide. Use `V2/howto.md` and `V2/setup-v2.sh`.** The server described here was blocked
> from Iran after about two weeks. Part A uses Reality as the main road, which shows the server IP to every
> phone. Do not use Part A, or the "Full speed" mode of `setup-pasarguard-mode.sh`, on a server that must
> stay hidden. A second server that showed its IP was blocked after about one week.

Step-by-step guide for **rexerium.com** (DNS at Cloudflare) and the **Helsinki server 37.27.186.109 (2 GB RAM)**.
It covers two modes:

- **Part A, normal / filtered internet.** Iranians can still reach foreign IPs, only through filtering.
Your Helsinki server is enough.
- **Part B, full shutdown / whitelist mode** ("اینترنت ملی"). Iranians can only reach Iranian IPs.
You add an **Iranian bridge VPS** that forwards traffic to Helsinki, the same way the
`darvaghe.com` service does (see `review.md`).
- **Part D, CDN-only / hidden IP.** Phones only talk to Cloudflare, so Iran never sees the server IP.
The script `setup-pasarguard-mode.sh` sets this up (or "full speed" with Reality) step by step.

Checked on 2026-12-08 against the PasarGuard source code (`PasarGuard/panel`, `PasarGuard/scripts`,
`PasarGuard/node`), the PasarGuard docs, Xray-core, GOST and Backhaul. Section 9 lists what was checked.

---

## 0. Overview

```
PART A (normal):
  Phone (Iran) ──VLESS Reality :443──────────────────────────────► Helsinki ──► Internet
  Phone (Iran) ──VLESS WS+TLS :2053──► Cloudflare (cdn.rexerium.com) ──► Helsinki ──► Internet

PART B (shutdown):
  Phone (Iran) ──:443 / :2053──► Iranian VPS (bridge, GOST or Backhaul) ──tunnel──► Helsinki ──► Internet
```

The software runs in three pieces, all on the Helsinki server:

| Piece | What it is | Port |
|---|---|---|
| **PasarGuard panel** | Web dashboard, users, subscription links | 8000 (HTTPS) |
| **PasarGuard node** (`pg-node`) | Runs the Xray core. **Required:** the panel has no built-in Xray and only manages nodes | 62050 (+ API 62051), local only |
| **Xray inbounds** | The actual VPN protocols, run by the node | 443 (Reality), 2053 (WS+TLS) |

**What you need before starting**

- An SSH client (Windows: `ssh` in PowerShell, or Termius / PuTTY)
- Access to your hoster's control panel (to reinstall the OS) and to Cloudflare
- About 1–2 hours

Placeholders used below. Replace them with your own values:

| Placeholder | Meaning |
|---|---|
| `<IRAN_IP>` | IP of the Iranian bridge VPS (Part B) |
| `<PRIVATE_KEY>` / `<SHORT_ID>` | Reality keys you generate in step A7 |
| `<RANDOM_PATH>` | A random string, e.g. output of `openssl rand -hex 6` |
| `<CF_TOKEN>` | Cloudflare API token (step A6) |
| `<TUNNEL_TOKEN>` | A long random password for the Backhaul tunnel (Part B) |

---

# PART A: Normal mode (Helsinki only)

## A1. Install the operating system

In your hoster's panel, (re)install **Ubuntu 24.04 LTS** (the 37.27.x.x range belongs to Hetzner, so use
Hetzner Cloud Console → *Rebuild*, or Robot → *Linux install*). Add your SSH public key during the
install if you have one. Otherwise note the root password.

On your Windows PC, create an SSH key if you don't have one:

```powershell
ssh-keygen -t ed25519
type $env:USERPROFILE\.ssh\id_ed25519.pub   # this is your public key
```

Log in:

```powershell
ssh root@37.27.186.109
```

## A2. Cloudflare DNS records

Cloudflare dashboard → **rexerium.com** → **DNS → Records** → *Add record*:

| Type | Name | Content | Proxy status | Used for |
|---|---|---|---|---|
| A | `arc1` | `37.27.186.109` | **DNS only** (grey cloud) | Panel + subscription links |
| A | `cdn` | `37.27.186.109` | **Proxied** (orange cloud) | Fallback through Cloudflare |
| A | `ir1` | `<IRAN_IP>` | **DNS only** (grey cloud) | *Part B only, add later* |

Then go to **SSL/TLS → Overview** and set the encryption mode to **Full (strict)**.

> The panel's domain **must** be grey (DNS only). Let's Encrypt validates it over port 80, and the panel
> runs on port 8000, which Cloudflare's proxy does not forward.

Check from your PC (wait 1–2 minutes):

```powershell
nslookup arc1.rexerium.com 1.1.1.1    # must show 37.27.186.109
```

## A3. Prepare and harden the server

Run all of this on the server as root:

```bash
# 1. Updates and tools
apt update && apt -y full-upgrade
apt -y install curl wget nano socat ufw fail2ban unattended-upgrades openssl tar
timedatectl set-timezone UTC
dpkg-reconfigure -f noninteractive unattended-upgrades

# 2. Personal admin user (replace "admin" if you like)
adduser admin
usermod -aG sudo admin
mkdir -p /home/admin/.ssh && cp /root/.ssh/authorized_keys /home/admin/.ssh/ 2>/dev/null
chown -R admin:admin /home/admin/.ssh && chmod 700 /home/admin/.ssh
```

Paste your PC's public key into `/home/admin/.ssh/authorized_keys` if it isn't there yet (`nano`). Then
**open a second PowerShell window and check that** `ssh admin@37.27.186.109` **works** before you continue.

```bash
# 3. Disable password login (only after the key login works!)
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
systemctl restart ssh

# 4. BBR congestion control (much better speed over lossy Iranian links)
cat > /etc/sysctl.d/99-vpn.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_fastopen=3
EOF
sysctl --system
sysctl net.ipv4.tcp_congestion_control    # should print: bbr

# 5. Firewall
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp      # SSH
ufw allow 80/tcp      # Let's Encrypt certificate renewal
ufw allow 443/tcp     # VLESS Reality
ufw allow 2053/tcp    # VLESS WS+TLS (Cloudflare / bridge)
ufw allow 8000/tcp    # Panel + subscription
ufw enable
ufw status
```

Do **not** open 62050/62051. The panel talks to the node locally.

> Docker publishes ports itself, but both PasarGuard containers use `network_mode: host`, so ufw rules
> apply normally.

## A4. Install the PasarGuard panel (with SSL)

```bash
sudo bash -c "$(curl -fsSL https://github.com/PasarGuard/scripts/raw/main/pasarguard.sh)" @ install \
  --ssl-domain arc1.rexerium.com --ssl-http-port 80
```

- The installer sets up Docker, uses **SQLite** by default (right for 2 GB RAM), requests a Let's Encrypt
certificate with acme.sh, and starts the panel.
- At the end it prints the certificate paths. They are normally:
`/var/lib/pasarguard/certs/arc1.rexerium.com/fullchain.pem` and `.../privkey.pem`.
It writes them into `/opt/pasarguard/.env` (`UVICORN_SSL_CERTFILE`, `UVICORN_SSL_KEYFILE`).
- Optional: for production the scripts repo recommends pinning a release with `--version <TAG>`
(see https://github.com/PasarGuard/panel/releases).

Check it:

```bash
sudo pasarguard status
sudo grep -E '^UVICORN_(PORT|SSL_CERTFILE|SSL_KEYFILE)' /opt/pasarguard/.env
```

### A4b. If the log says "running PasarGuard without specifying UVICORN_SSL_CERTFILE…"

That means no certificate was installed, so the panel only listens on `localhost:8000` and you can't open it
from outside. Add the certificate by hand (as root, `sudo -i`):

```bash
# 1. Checks: the IP must match, the record must be grey, port 80 must be free
curl -4 -s ifconfig.me; echo                  # this server's IP
getent hosts arc1.rexerium.com               # must print the same IP
ufw allow 80/tcp
ss -ltnp | grep ':80 ' || echo "port 80 free"

# 2. Get the certificate
apt -y install socat
[ -x ~/.acme.sh/acme.sh ] || curl https://get.acme.sh | sh
~/.acme.sh/acme.sh --set-default-ca --server letsencrypt
~/.acme.sh/acme.sh --issue --standalone -d arc1.rexerium.com
mkdir -p /var/lib/pasarguard/certs/arc1.rexerium.com
~/.acme.sh/acme.sh --install-cert -d arc1.rexerium.com \
  --fullchain-file /var/lib/pasarguard/certs/arc1.rexerium.com/fullchain.pem \
  --key-file       /var/lib/pasarguard/certs/arc1.rexerium.com/privkey.pem \
  --reloadcmd      "pasarguard restart"

# 3. Tell PasarGuard where it is
sed -i '/^[#[:space:]]*UVICORN_SSL_\(CERTFILE\|KEYFILE\|CA_TYPE\)/d' /opt/pasarguard/.env
cat >> /opt/pasarguard/.env <<'EOF'
UVICORN_SSL_CERTFILE = "/var/lib/pasarguard/certs/arc1.rexerium.com/fullchain.pem"
UVICORN_SSL_KEYFILE = "/var/lib/pasarguard/certs/arc1.rexerium.com/privkey.pem"
UVICORN_SSL_CA_TYPE = "public"
EOF
pasarguard restart
pasarguard logs     # should now say: Uvicorn running on https://0.0.0.0:8000
```

**Recommended: hide the dashboard path.** Edit the env file:

```bash
sudo pasarguard edit-env          # or: sudo nano /opt/pasarguard/.env
```

Set (or uncomment) `DASHBOARD_PATH = "/pas/"` (leading **and** trailing slash), save, then `sudo pasarguard restart`.
The dashboard is then at `https://arc1.rexerium.com:8000/pas/` (without this setting it would be `/dashboard/`).

## A5. Create your owner (admin) account

```bash
sudo pasarguard cli generate-temp-key      # one-time key, valid 5 minutes
```

In your browser, open `https://arc1.rexerium.com:8000/pas/` → choose **Owner access** →
**Create owner** → paste the key → choose a username and a **strong** password.

## A6. TLS certificate for the VPN inbounds (cdn + ir1)

The WS+TLS inbound needs a certificate for `cdn.rexerium.com`. Part B also needs one for `ir1.rexerium.com`, so
get **one certificate for both now**. `cdn` is behind Cloudflare's proxy and `ir1` points to Iran, so
the normal HTTP check can't work for them. Use Cloudflare's **DNS API** instead.

1. Cloudflare → *My Profile* → **API Tokens** → *Create Token* → template **Edit zone DNS** →
Zone Resources: *Include → Specific zone → rexerium.com* → create, then copy the token.
2. On the server:

```bash
# acme.sh was installed by the panel installer; if this path doesn't exist, install it:
#   curl https://get.acme.sh | sh -s email=you@example.com
ACME=/root/.acme.sh/acme.sh
export CF_Token="<CF_TOKEN>"

$ACME --issue --server letsencrypt --dns dns_cf -d cdn.rexerium.com -d ir1.rexerium.com

mkdir -p /var/lib/pasarguard/certs/xray
$ACME --install-cert -d cdn.rexerium.com \
  --fullchain-file /var/lib/pasarguard/certs/xray/fullchain.pem \
  --key-file       /var/lib/pasarguard/certs/xray/privkey.pem \
  --reloadcmd      "pasarguard restart"
chmod 644 /var/lib/pasarguard/certs/xray/*.pem
```

acme.sh saves the token and renews the certificate automatically.
Files must be under `/var/lib/pasarguard/...`: the **panel** reads `certificateFile`/`keyFile` itself (its container only sees
`/var/lib/pasarguard`) and sends the certificate contents to the node. If you renew or replace a certificate, save the core config again (or restart the panel) so the new one is pushed.

> If you add the `ir1` DNS record later, that's fine. The DNS check only needs the zone, not the record.

## A7. Install the PasarGuard node (Xray core) on the same server

```bash
sudo bash -c "$(curl -sL https://github.com/PasarGuard/scripts/raw/main/pg-node.sh)" @ install
```

Accept the defaults (service port **62050**, gRPC, self-signed certificate). Then:

```bash
sudo pg-node status                          # only shows running / not running
sudo grep -E "^(API_KEY|SERVICE_PORT)" /opt/pg-node/.env   # the API KEY and port (folder may differ: ls /opt)
sudo cat /var/lib/pg-node/certs/ssl_cert.pem # the node certificate (copy the whole block)
```

In the dashboard, open **Nodes** → **Create Node** and fill in:

| Field | Value |
|---|---|
| Name | `helsinki` |
| Address | `127.0.0.1` |
| Port | `62050` (API port `62051`) |
| Connection type | gRPC |
| Certificate (server CA) | paste the full `-----BEGIN CERTIFICATE----- ... -----END CERTIFICATE-----` |
| API key | the `API_KEY` value from `/opt/pg-node/.env` |
| Core config | the default core (id 1) |

Save. The node should turn **connected** (green) after a few seconds. If it doesn't, check `sudo pg-node logs`.

## A8. Configure the Xray inbounds

Dashboard → **Nodes → Core Configs** (sidebar under *Nodes*) → edit the default core config.

**Reality keys:** the core editor has **Generate → Key Pair** and **Short ID** buttons in the inbound
section. Alternatively, on the server:

```bash
docker exec -it $(docker ps -qf name=node) xray x25519   # prints  PrivateKey: ...  and  Password (PublicKey): ...
openssl rand -hex 8                                       # a Short ID
```

(If the container name differs, check `docker ps`. On the node, Xray lives at `/usr/local/bin/xray`.)

Replace the `inbounds` array with the two inbounds below and keep the existing `outbounds`/`routing`.
The editor validates the JSON when you save.

```json
"inbounds": [
  {
    "tag": "VLESS_REALITY",
    "listen": "0.0.0.0",
    "port": 443,
    "protocol": "vless",
    "settings": {
      "clients": [],
      "decryption": "none",
      "flow": "xtls-rprx-vision"
    },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "show": false,
        "target": "www.microsoft.com:443",
        "serverNames": ["www.microsoft.com"],
        "privateKey": "<PRIVATE_KEY>",
        "shortIds": ["<SHORT_ID>"]
      }
    },
    "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
  },
  {
    "tag": "VLESS_WS_TLS",
    "listen": "0.0.0.0",
    "port": 2053,
    "protocol": "vless",
    "settings": { "clients": [], "decryption": "none" },
    "streamSettings": {
      "network": "ws",
      "wsSettings": { "path": "/<RANDOM_PATH>" },
      "security": "tls",
      "tlsSettings": {
        "minVersion": "1.2",
        "alpn": ["http/1.1"],
        "certificates": [{
          "certificateFile": "/var/lib/pasarguard/certs/xray/fullchain.pem",
          "keyFile": "/var/lib/pasarguard/certs/xray/privkey.pem"
        }]
      }
    },
    "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
  }
]
```

Notes:

- `"flow": "xtls-rprx-vision"` goes in the inbound's `settings`. PasarGuard reads it from there and adds
it to every user's link (checked in the source: `app/core/hosts.py`). Do **not** set flow on the WS inbound.
- `target` (old name `dest`, both work) is the site Reality impersonates. Pick one that is
**not blocked in Iran**, supports **TLS 1.3 + HTTP/2**, and doesn't redirect. Don't pick a site behind
Cloudflare. Good candidates to test: `www.microsoft.com`, `www.apple.com`, `dl.google.com`,
`www.samsung.com`. You can test from the server with
`docker exec -it $(docker ps -qf name=node) xray tls ping www.microsoft.com`.
`serverNames` must match the target's domain.
- Port 2053 is one of the HTTPS ports Cloudflare proxies (443, 2053, 2083, 2087, 2096, 8443).

**Block torrents** (avoids Hetzner copyright complaints). Add this rule to `routing.rules`. The `BLOCK` outbound
(`"protocol": "blackhole"`) must exist in `outbounds`:

```json
{ "type": "field", "protocol": ["bittorrent"], "outboundTag": "BLOCK" }
```

Also block Iranian destinations so Iranian sites don't load through your server (that would look odd and waste traffic):

```json
{ "type": "field", "ip": ["geoip:ir"], "outboundTag": "BLOCK" },
{ "type": "field", "domain": ["regexp:.*\\.ir$"], "outboundTag": "BLOCK" }
```

Save. The panel pushes the config to the node. Check with `sudo pg-node logs` that Xray started without errors.

## A9. Create a group

Users get inbounds through **groups** (User → Groups → Inbound tags → Hosts).
Dashboard → **Groups** → create a group named `family` (3–64 characters, only `a-z` and `0-9`), then tick **both** inbounds
(`VLESS_REALITY`, `VLESS_WS_TLS`).

## A10. Configure the hosts (what users' apps connect to)

Dashboard → **Hosts**. PasarGuard creates a host per inbound. Edit them, and add more as needed:

| Remark (shown in app) | Inbound | Address | Port | SNI | Host | Fingerprint | Security |
|---|---|---|---|---|---|---|---|
| `🇫🇮 Reality` | VLESS_REALITY | `37.27.186.109` | 443 | (inbound default) | | chrome | inbound default |
| `☁️ CDN` | VLESS_WS_TLS | `cdn.rexerium.com` | 2053 | `cdn.rexerium.com` | `cdn.rexerium.com` | chrome | tls |

The CDN host connects to Cloudflare, which forwards to your server's port 2053.

## A11. Subscription settings

Dashboard → **Settings → Subscriptions** → set **URL prefix** to:

```
https://arc1.rexerium.com:8000
```

The docs say to always set this, so links in apps and QR codes are correct. Give the subscription a
neutral title here too. Don't use real names anywhere.

## A12. Create users

Dashboard → **Users** → **Create User**:

- Username: neutral (e.g. `u01`, `u02`), **no real names**
- Group: `family`
- Data limit: e.g. 50 GB, reset strategy monthly
- Expiry: e.g. 1 year (or none)
- Optional HWID limit: e.g. 2 devices

Click the user → copy the **subscription link** or show the **QR code** → send it **privately** to that person only.

## A13. Test (do this yourself before sending links)

1. Import the subscription into **v2rayN** or **Hiddify** on your PC.
2. Test both entries: `🇫🇮 Reality` and `☁️ CDN`. https://ifconfig.me should show `37.27.186.109`
(for the CDN entry it also shows your server IP, because Cloudflare forwards to it).
3. Then have someone in Iran test on **mobile data (MCI, Irancell) and home internet**. Results differ by ISP.

**Client apps for your family**

| Platform | Apps |
|---|---|
| Android | **v2rayNG**, **Hiddify** (Google Play / GitHub releases) |
| iOS | **Streisand**, **V2Box**, **Hiddify** (App Store, may need a non-Iranian Apple ID) |
| Windows | **v2rayN**, **Hiddify** |
| macOS | **Hiddify**, **V2Box** |

In the app: *Add subscription* → paste the link (or scan the QR code) → *Update* → choose a server → connect.
Have them update the subscription regularly so they always have every entry.

✅ **Part A is done.** This works as long as Iran still allows (filtered) access to foreign IPs.

---

# PART B: Full shutdown mode (Iranian bridge server)

In whitelist mode Iranian users can only reach **Iranian IPs**. The fix is a VPS **inside Iran** that relays
traffic to Helsinki. Phones connect to the Iranian IP, which counts as domestic traffic.

## B1. ⚠️ Read this first: the risks and limits

- **Identity:** since about June 2026, every Iranian server customer must pass **Shahkar** verification,
meaning a mobile number registered to their own **national ID (کد ملی)**. The server is legally tied to that
person, and datacenter traffic is reported to be monitored. Unauthorised VPN use is officially banned
(Feb 2024). **The family member who rents it carries real legal risk.** Decide this together, openly.
- **No guarantee:** in the Jan 2026 and wartime 2026 shutdowns, Iranian datacenters **were cut off as well**.
International access came back only selectively, for verified customers and some datacenters.
A bridge works only if **that datacenter still has international connectivity**. It can work one day
and fail the next. The service you inspected currently works this way, so it is possible, but not with every provider.
- **Keep it small:** a few trusted people only. High traffic and public sharing get IPs flagged.

## B2. How to get an Iranian server (for your family)

Your family member rents it: Iranian payment and identity are required, so you can't do it from abroad.

**Known Iranian providers selling Linux VPS / cloud servers** (check current offers yourself):

| Provider | Website | Notes |
|---|---|---|
| ArvanCloud | arvancloud.ir | Big Iranian cloud, several Tehran zones, **hourly billing**. Its CDN is what darvaghe.com uses for its subscription |
| ParsPack | parspack.ir | Checked 2026-12-27, see `V2/howto.md` B8. Cloud server from 32,250 toman a day (prepayment first), VPS from 955,000 toman a month. Its servers were cut off from abroad in the 2026 shutdowns |
| server.ir | server.ir | Checked 2026-12-27, see `V2/howto.md` B8. **Not for a bridge:** the rules forbid proxies, and servers in Iran are monthly only (from 990,000 toman) |
| HostIran | hostiran.net | Tehran-based, VPS with several locations |
| MobinHost | mobinhost.com | VPS in Asiatech, Respina, Afranet and HiWeb datacenters |
| Asiatech Cloud | asiatech.cloud | Datacenter operator with its own cloud |
| MihanWebHost | mihanwebhost.com | VPS (also check the location) |
| Liara | liara.ir | Iranian cloud platform |

The VPS that darvaghe.com uses are on **AS216054 (Taymaz Gostaran Naghshe Almas)**, an IP range that
currently works for them. Your family can ask providers which datacenter or upstream they use.

**What to order**

- Location: **Tehran**, and a datacenter **inside Iran** (some "Iranian" sellers host in France or
Germany, which is useless for this)
- 1 vCPU, 1 GB RAM, 10–20 GB disk is plenty (it only relays traffic)
- **Ubuntu 22.04 or 24.04**, a public IPv4, root SSH access
- **Hourly or daily billing**, so a server that can't reach abroad can be deleted without losing money
- Enough traffic quota (every GB your family uses passes through it). Check the price per GB of extra traffic
- Signup requires: an Iranian mobile number on their own national ID, SMS verification, and payment with an Iranian bank card (Shaparak gateway)

**Hints for your family**

- Ask support before buying: *"Does this server have international (خارجی) connectivity during
disruptions?"* Some datacenters give international access only to verified business customers.
- Rent from **two different providers or datacenters** if you can. If one gets cut off, the other may still work.
- Have them send you the **IP, the root password or your SSH key, and the SSH port** through a safe channel
(Signal, WhatsApp with disappearing messages), not in plain SMS.
- Better still, have them add **your SSH public key** in the provider panel when creating the server,
so no password is ever sent.

## B3. Prepare the Iranian server and test connectivity

Log in (from abroad SSH may work only in normal times, so **set everything up before a shutdown**):

```bash
ssh root@<IRAN_IP>
apt update && apt -y upgrade
apt -y install curl wget tar ufw mtr-tiny
cat > /etc/sysctl.d/99-vpn.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
sysctl --system

# Can this Iranian server reach Helsinki? (the most important test)
curl -m 10 -sk https://37.27.186.109:2053 -o /dev/null -w "%{http_code}\n"   # any number = reachable
mtr -rwc 20 37.27.186.109                                                     # loss and latency
```

If it can't reach Helsinki, the bridge won't work from this server. Try another provider, or the reverse
tunnel (B5), which connects in the other direction.

Firewall:

```bash
ufw allow 22/tcp
ufw allow 443/tcp
ufw allow 2053/tcp
ufw allow 3080/tcp     # only needed for Backhaul (B5)
ufw enable
```

Pick **one** of the two bridge methods. Start with B4, which is simpler. Use B5 if B4 is unstable or blocked.

## B4. Bridge option 1: GOST (simple TCP relay, Iran → Helsinki)

The Iranian server opens a connection to Helsinki for every user connection and passes the bytes through unchanged.
Reality and TLS stay end-to-end encrypted.

```bash
# Install GOST v3 (official install script)
bash <(curl -fsSL https://github.com/go-gost/gost/raw/master/install.sh) --install
gost -V

# systemd service relaying :443 → Helsinki:443 and :2053 → Helsinki:2053
cat > /etc/systemd/system/gost-bridge.service <<'EOF'
[Unit]
Description=GOST bridge to Helsinki
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/gost -L tcp://:443/37.27.186.109:443 -L tcp://:2053/37.27.186.109:2053
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

which gost      # if it's not /usr/local/bin/gost, fix the ExecStart path above
systemctl daemon-reload
systemctl enable --now gost-bridge
systemctl status gost-bridge --no-pager
```

Test from your PC: `curl -k https://<IRAN_IP>:2053 -o NUL -w "%{http_code}"` should return a number, not a timeout.

## B5. Bridge option 2: Backhaul (reverse tunnel, Helsinki → Iran)

Here **Helsinki connects into Iran** and keeps a pool of tunnel connections open. Users connecting to the
Iranian server are sent through that pool. This helps when Iran → abroad is blocked but connections from
abroad into the datacenter still work, and it is usually more stable. In Backhaul's terms the **Iranian
server is the** `server` and **Helsinki is the** `client`.

**On both servers**, download the latest release (https://github.com/Musixal/Backhaul/releases):

```bash
mkdir -p /root/backhaul && cd /root/backhaul
wget https://github.com/Musixal/Backhaul/releases/latest/download/backhaul_linux_amd64.tar.gz
tar -xzf backhaul_linux_amd64.tar.gz && chmod +x backhaul
```

**Iranian server**: `/root/backhaul/config.toml`

```toml
[server]
bind_addr = "0.0.0.0:3080"
transport = "tcp"
token = "<TUNNEL_TOKEN>"
keepalive_period = 75
nodelay = true
heartbeat = 40
channel_size = 2048
sniffer = false
log_level = "info"
ports = [
  "443=127.0.0.1:443",
  "2053=127.0.0.1:2053",
]
```

With the `"listen=target"` form, the Iranian server listens on the left port, and the Helsinki client
connects to the right target **on its own side**, so `127.0.0.1:443` means Helsinki's own Xray.
If it doesn't connect, also try the plain form `"443"` and `"2053"` (the README describes it as "listen on local port 443 and forward to
remote port 443") and check `journalctl -u backhaul -f` on both sides.

**Helsinki server**: `/root/backhaul/config.toml`

```toml
[client]
remote_addr = "<IRAN_IP>:3080"
transport = "tcp"
token = "<TUNNEL_TOKEN>"
connection_pool = 8
aggressive_pool = false
keepalive_period = 75
dial_timeout = 10
nodelay = true
retry_interval = 3
sniffer = false
log_level = "info"
```

**systemd service on both servers**:

```bash
cat > /etc/systemd/system/backhaul.service <<'EOF'
[Unit]
Description=Backhaul tunnel
After=network.target

[Service]
Type=simple
ExecStart=/root/backhaul/backhaul -c /root/backhaul/config.toml
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now backhaul
journalctl -u backhaul -f
```

Use either GOST **or** Backhaul on the Iranian server, not both, because both want ports 443 and 2053.
If the tcp transport gets disrupted, Backhaul also supports `tcpmux`, `ws`, `wss` and `wssmux`
(set the same `transport` on both sides).

## B6. Add the bridge to the panel

1. **Cloudflare DNS:** the `ir1` record → `<IRAN_IP>`, **DNS only (grey)**. The certificate from A6 already covers it.
2. **Dashboard → Hosts**, add two hosts:

| Remark | Inbound | Address | Port | SNI | Host | Fingerprint |
|---|---|---|---|---|---|---|
| `🇮🇷 Bridge Reality` | VLESS_REALITY | `<IRAN_IP>` | 443 | (inbound default) | | chrome |
| `🇮🇷 Bridge TLS` | VLESS_WS_TLS | `ir1.rexerium.com` | 2053 | `ir1.rexerium.com` | `ir1.rexerium.com` | chrome |

`🇮🇷 Bridge TLS` is the same setup as the darvaghe.com service: your own domain on an Iranian IP, a real
Let's Encrypt certificate, and WebSocket.
3. Tell everyone to **update their subscription** in their app. The new entries appear automatically.

## B7. Prepare *before* the next shutdown (very important)

During a shutdown your family **can't reach** `arc1.rexerium.com:8000` (Helsinki) to update their subscription.
Whatever is already imported in their apps is what they have. So:

- ✅ Add the bridge hosts **now**, while the internet works, and make sure **everyone has updated their subscription**.
- ✅ Keep a **second bridge** (another provider) in the subscription if you can afford one.
- ✅ Have each person write down or screenshot the raw `vless://` links as a backup (shown in the app or the panel).
- ✅ Make sure **you** can still manage the Helsinki server from abroad. You always can, because Helsinki isn't in Iran.
- Advanced (optional): serve the subscription through the bridge too. Forward Iran:8000 → Helsinki:8000 with
GOST/Backhaul, get the panel certificate to also cover a grey `sub.rexerium.com` → `<IRAN_IP>`, and set
URL prefix to `https://sub.rexerium.com:8000`. Only do this once everything else works.

---

# PART C: Speed optimization for mobile networks (LTE / 5G)

The server is fast from Germany but slow from Iranian mobile data (MCI, Irancell). Most of that is not the
server: mobile operators throttle and drop traffic to foreign IPs, and Hetzner ranges are hit hard. So the
biggest gains come from giving phones a **better path**, not from tuning Helsinki.

Do the steps in this order. C1 tells you which of the others will help. After each step, have the same
person in Iran test on the same mobile network, so you know what made the difference.

| Step | What | Effort | Expected gain |
|---|---|---|---|
| C1 | Measure: loss or throttling? | 5 min | Tells you what to do next |
| C2 | Kernel tuning | 5 min | Small, free |
| C3 | IPv6 entry | 20 min | Often large on mobile |
| C4 | TLS fragment in the apps | 5 min per phone | Often large |
| C5 | Cloudflare entry: early data, clean IPs, mux | 30 min | Medium to large for the CDN entry |
| C6 | Second Reality port and target | 15 min | Varies by operator |
| C7 | XHTTP inbound through Cloudflare | 20 min | Medium on lossy links |
| C8 | Iranian bridge (Part B) | see Part B | Largest |
| C9 | UDP entry (Hysteria2) | not written out | Varies, see note |

> **Ready-made config:** `core-config-4g.json` in this folder is `core-config.json` with the core changes
> from C3, C6 and C7 already applied (`listen` `::` on all inbounds, plus the `VLESS_REALITY_8443` and
> `VLESS_XHTTP_TLS` inbounds, XHTTP path `/xh-9c41e7ab52d0`). Before pasting it into **Core Configs**, open
> ports 8443 and 2083 (ufw and Hetzner firewall). Afterwards still do the group, host and DNS steps of C3, C6 and C7.

## C1. Measure first: packet loss or throttling?

Ask someone in Iran to connect over **mobile data** with the `🇫🇮 Reality` entry and start a large download
(e.g. a speed test). While it runs, on Helsinki:

```bash
ss -tin state established '( sport = :443 )'
```

Each connection prints two lines. Find the one with a lot of `bytes_sent` and read these fields:

| Field | Meaning |
|---|---|
| `rtt:180/40` | Round-trip time / variation in ms. 100–200 ms is normal for Iran |
| `retrans:0/350` | Second number = segments sent again over the connection's life |
| `segs_out:9000` | Segments sent in total. Loss rate ≈ `retrans` ÷ `segs_out` |
| `delivery_rate` | The speed the client actually receives |

- **Loss rate above roughly 2–3 %, or a jumpy** `rtt`**:** a lossy link. C2, C4 and C7 help.
- **Almost no retransmits but a low, flat** `delivery_rate`**:** the operator limits speed to your IP.
Tuning doesn't help. Use another path: C3, C5, C6, C8.

Repeat with the `☁️ CDN` entry (`sport = :2053`). There you only see Cloudflare → Helsinki, which should always
be clean. If the CDN entry is slow while this looks clean, the slow part is phone → Cloudflare (C5).

## C2. Kernel tuning (Helsinki, and the Iranian bridge if you have one)

Mobile paths often have a smaller packet size limit (MTU) and block the messages that report it, which makes
connections stall. `tcp_mtu_probing` works around that. The other lines stop the speed from dropping after
short pauses and allow bigger buffers for a high-latency link.

As root:

```bash
cat > /etc/sysctl.d/99-vpn-mobile.conf <<'EOF'
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_slow_start_after_idle=0
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
EOF
sysctl --system
sysctl net.ipv4.tcp_congestion_control net.ipv4.tcp_mtu_probing   # must print: bbr and 1
```

No restart is needed. New connections use the settings at once.

## C3. IPv6 entry

MCI and Irancell give phones IPv6 on mobile data, and it is often throttled less than IPv4.

1. **Find the server's IPv6 address** (Hetzner gives every server a /64):
   ```bash
   ip -6 addr show scope global      # e.g. 2a01:4f9:xxxx:xxxx::1
   ping -6 -c 3 2001:4860:4860::8888 # server -> internet over IPv6 must work
   curl -6 -s https://icanhazip.com  # must print that address
   ```

   If there is none, enable IPv6 for the server in the Hetzner Cloud Console (Networking) and reboot.
2. **Firewall:** `grep IPV6 /etc/default/ufw` must say `IPV6=yes` (the default). Then the existing
`ufw allow` rules already cover IPv6: `ufw status` shows each port a second time with `(v6)`.
If a **Hetzner Cloud Firewall** is attached, its rules for 443 and 2053 must also allow source `::/0`.
3. **Make Xray listen on IPv6:** Dashboard → **Nodes → Core Configs** → in **both** inbounds change
`"listen": "0.0.0.0"` to `"listen": "::"` → Save. On Linux `::` accepts IPv4 and IPv6 together.
Check: `ss -ltnp | grep -E ':(443|2053) '` must show `*:443` or `[::]:443`, and the existing IPv4 entries
must still connect.
4. **DNS:** Cloudflare → add record: Type **AAAA**, Name `v6`, Content = the IPv6 address, **DNS only (grey)**.
Don't add an A record for `v6`, so this name is IPv6-only.
5. **Host:** Dashboard → **Hosts** → add:
   | Remark | Inbound | Address | Port | SNI | Fingerprint |
   |---|---|---|---|---|---|
   | `🇫🇮 Reality v6` | VLESS_REALITY | `v6.rexerium.com` | 443 | (inbound default) | chrome |
6. Users update their subscription. To check that a phone has IPv6 at all, open `https://test-ipv6.com` on
mobile data with the VPN off. On Wi-Fi at home this entry usually won't connect, which is expected.

The `☁️ CDN` entry needs nothing: Cloudflare already answers on IPv6 for `cdn.rexerium.com`.

## C4. TLS fragment (set in each phone's app)

Iranian filtering looks at the first TLS packet (the ClientHello) and throttles what it recognises. Fragment
splits that packet into small pieces so it isn't recognised. It only changes the first packet, so it costs
no speed.

> **Update 2026-12-09:** MahsaNet's measurements for November 2026 report that TLS fragmentation was blocked
> again on every tested Iranian ISP from 2 November (net4people/bbs issue #692). Expect this step to do
> nothing or to break the connection right now. Try it, and switch it off again if it doesn't help.

Values to use: packets `tlshello`, length `100-200`, interval `10-20` (ms).

- **v2rayNG:** Settings → enable **Fragment** → enter the three values → reconnect.
- **Hiddify:** Settings → Config Options → **TLS Tricks** → enable **TLS Fragment**, size `100-200`, sleep `10-20`.
- **Other apps:** look for "Fragment" in the settings. If the app has none, use one of the two above.

If it gets worse or stops connecting, try length `10-30` with interval `10-20`, or turn it off again.

> The panel can also send fragment settings: Dashboard → Hosts → edit a host → **Fragment** (same three
> values). This only reaches apps that receive the subscription in **Xray JSON** format, not as plain
> `vless://` links, so setting it in the app is the reliable way.

## C5. Make the Cloudflare entry faster

**a) Early data (saves one round trip per connection).** Dashboard → Hosts → `☁️ CDN` → set **Path** to the
inbound's path plus `?ed=2560`:

```
/ws-62ad2c3b71ec?ed=2560
```

The inbound itself stays unchanged.

**b) Clean Cloudflare IPs.** `cdn.rexerium.com` resolves to an arbitrary Cloudflare IP, and many of them are
throttled on mobile. Other Cloudflare IPs are fast on the same operator, and every Cloudflare IP serves your
domain as long as SNI and Host are right.

1. Someone **in Iran, on the mobile network you want to improve**, runs a Cloudflare IP scanner, e.g.
`MortezaBashsiz/CFScanner` or `XIU2/CloudflareSpeedTest` (both on GitHub). A scan from Germany is useless.
The result differs per operator, so scan MCI and Irancell separately.
2. Take the 2–3 fastest IPs per operator and add a host for each:
   | Remark | Inbound | Address | Port | SNI | Host | Path | Fingerprint | Security |
   |---|---|---|---|---|---|---|---|---|
   | `☁️ CDN MCI 1` | VLESS_WS_TLS | `<clean IP>` | 2053 | `cdn.rexerium.com` | `cdn.rexerium.com` | `/ws-62ad2c3b71ec?ed=2560` | chrome | tls |
3. Keep the original `☁️ CDN` host as a fallback. Clean IPs stop working after some weeks. Then scan again and
change the address in the host. Users only need to update their subscription.

**c) Mux (optional).** Mux sends many requests over one connection, which avoids repeated handshakes on a
slow link. Dashboard → Hosts → edit the **CDN** hosts → enable **Mux**. Like fragment, this reaches only apps
on the JSON subscription format. **Never enable mux for the Reality entries** (Vision doesn't work with mux),
so don't switch on the app-wide mux setting in v2rayNG.

## C6. A second Reality port and target

Throttling differs by port and by the site name (SNI) the connection shows. A second inbound gives users
another combination to try, without touching the one that works.

1. Test candidate targets from the server (need TLS 1.3 + HTTP/2, not blocked in Iran, not behind Cloudflare):
   ```bash
   docker exec -it node xray tls ping www.apple.com
   docker exec -it node xray tls ping dl.google.com
   ```
2. Dashboard → Core Configs → add a third inbound. Copy `VLESS_REALITY` and change four values
(the private key and Short ID stay the same):
   ```json
   {
     "tag": "VLESS_REALITY_8443",
     "listen": "::",
     "port": 8443,
     "protocol": "vless",
     "settings": { "clients": [], "decryption": "none", "flow": "xtls-rprx-vision" },
     "streamSettings": {
       "network": "tcp",
       "security": "reality",
       "realitySettings": {
         "show": false,
         "target": "www.apple.com:443",
         "serverNames": ["www.apple.com"],
         "privateKey": "<PRIVATE_KEY>",
         "shortIds": ["<SHORT_ID>"]
       }
     },
     "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
   }
   ```
3. `ufw allow 8443/tcp` (and in the Hetzner firewall).
4. **Groups → family:** tick `VLESS_REALITY_8443`.
5. **Hosts:** add `🇫🇮 Reality 8443`, inbound `VLESS_REALITY_8443`, address `37.27.186.109`, port `8443`,
fingerprint `chrome`. With C3 done, add a second one with address `v6.rexerium.com`.

## C7. XHTTP inbound through Cloudflare (optional)

XHTTP is Xray's newer transport for CDNs. It sends data as ordinary HTTP requests instead of one long
WebSocket, which holds up better when the link drops packets. Add it **next to** the WS inbound, so nothing
breaks for apps that don't support it (it needs a recent v2rayNG, v2rayN, Streisand or Hiddify).

1. Dashboard → Core Configs → add an inbound (port 2083 is also proxied by Cloudflare):
   ```json
   {
     "tag": "VLESS_XHTTP_TLS",
     "listen": "::",
     "port": 2083,
     "protocol": "vless",
     "settings": { "clients": [], "decryption": "none" },
     "streamSettings": {
       "network": "xhttp",
       "xhttpSettings": { "path": "/xh-<RANDOM_PATH>", "mode": "auto" },
       "security": "tls",
       "tlsSettings": {
         "minVersion": "1.2",
         "alpn": ["h2", "http/1.1"],
         "certificates": [{
           "certificateFile": "/var/lib/pasarguard/certs/xray/fullchain.pem",
           "keyFile": "/var/lib/pasarguard/certs/xray/privkey.pem"
         }]
       }
     },
     "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
   }
   ```
2. `ufw allow 2083/tcp` (and in the Hetzner firewall).
3. **Groups → family:** tick `VLESS_XHTTP_TLS`.
4. **Hosts:** add `☁️ CDN XHTTP`, inbound `VLESS_XHTTP_TLS`, address `cdn.rexerium.com` (or a clean IP from
C5), port `2083`, SNI and Host `cdn.rexerium.com`, ALPN `h2`, fingerprint `chrome`, security `tls`.
5. Test it yourself on a PC first (A13), then in Iran. If it is no better than WS, remove it again.

## C8. The Iranian bridge

If C1 shows throttling and C3–C7 don't fix it, the bridge from **Part B** is what does. Phone → Iranian IP is
domestic traffic and isn't throttled the same way, and a datacenter's international link is far better than
a mobile one. This is why the darvaghe.com service feels fast. Read B1 (risks) first. Run C2 on the bridge
server too.

## C9. UDP entry (Hysteria2), not written out

Hysteria2 runs over UDP and is built for lossy links, so it can be much faster on mobile. Two reasons it has
no steps here: some Iranian operators throttle UDP heavily, so it may be slower than what you have, and the
exact inbound config for the current PasarGuard/Xray version has **not been checked**. Try it only after the
steps above, and check the PasarGuard docs for the inbound format first.

# PART D: CDN-only mode (hide the server IP)

Our first server was blocked after two weeks. Every Reality entry puts the **server IP** into every
subscription, and every phone in Iran connects straight to it, so the filter learns the IP quickly. In
**CDN-only mode** phones only ever talk to Cloudflare. Iran never sees the server IP, and if it blocks the IP
anyway, nothing breaks: Cloudflare reaches the server from outside Iran.

```
Phone (Iran) ──VLESS XHTTP+TLS :2083──► Cloudflare (cdn.rexerium.com) ──► server ──► Internet
Phone (Iran) ──VLESS WS+TLS    :2053──► Cloudflare (cdn.rexerium.com) ──► server ──► Internet
Phone (Iran) ──subscription    :2096──► Cloudflare (sub.rexerium.com) ──► panel
```

| | With Reality (Part A) | CDN only (Part D) |
|---|---|---|
| Speed | Reality is faster | A bit slower; clean Cloudflare IPs (C5) help |
| Server IP | In every subscription, contacted from Iran | Never contacted from Iran |
| When Iran blocks the IP | Reality entries and the subscription stop working | Nothing happens |
| When Cloudflare is throttled | Reality is the fallback | No fallback on this server |

Want Reality's speed too? Put Reality on a **second cheap server** (a second node in the panel). If its IP
gets blocked you replace it, and the hidden CDN server isn't affected.

## D0. The script does all of this for you

`setup-pasarguard-mode.sh` (in this folder) does every step below that can be done from the shell, and stops with a
**YOUR TURN** box for each step you must do in the dashboard, Cloudflare or Hetzner. It waits until you press Enter.
It first asks which mode you want:

- **1) Hide IP:** this part (CDN only).
- **2) Full speed:** the same CDN setup and panel behind Cloudflare, plus Reality on 443 and 8443.

```powershell
scp setup-pasarguard-mode.sh root@<SERVER_IP>:/root/       # from this folder on your PC
ssh root@<SERVER_IP>
```

```bash
bash /root/setup-pasarguard-mode.sh
```

It asks for the domain, subdomains, IPs, SSH port, bridge IPs and the Cloudflare token (nothing is hard-coded).
It installs the panel and node if they are missing. Your answers are saved in `/etc/pasarguard-mode.env`, so running it
again (for example to switch modes) offers them as defaults. `--reset` forgets them.

What it does automatically, and what it leaves to you:

| Step | Automatic | Your turn |
|---|---|---|
| Cloudflare DNS | Creates/updates `cdn` and `sub` as **proxied** A (and AAAA) records | Turn on **gRPC** (Network). SSL **Full (strict)** and **WebSockets** only if the token may not change settings |
| Certificate | Let's Encrypt for `cdn` + `sub` (keeps other names such as `ir1`) via the DNS check | – |
| Panel | Port **2096**, certificate, `DASHBOARD_PATH` in `/opt/pasarguard/.env`, restart | – |
| Firewall | Ports 2053/2083/2096 only from Cloudflare (+ bridge IPs), closes 8000 and TCP 443/8443, optionally 80. Weekly refresh of Cloudflare's list | Hetzner firewall |
| Owner / node | Prints the one-time key, the node API key and certificate | Create owner, *Create Node* |
| Core config | Writes `/root/pasarguard-mode/core-config.json` | Paste it in Core Configs |
| Subscription, group, hosts | Prints the exact values | Enter them in the dashboard |
| Checks | Tests the panel, WS and XHTTP through Cloudflare and explains the errors | Test with an app, then in Iran |
| Grey records | Lists grey records pointing to the server and offers to delete them | – |

The sections below explain the same steps by hand.

## D1. Panel and subscription behind Cloudflare

The panel used to run on `arc1.rexerium.com:8000` with a **grey** record. Anyone who looks up that name gets the
server IP, and if Iran blocks the IP, nobody can update their subscription anymore. Port 8000 is not proxied by
Cloudflare, but **2096** is (443, 2053, 2083, 2087, 2096 and 8443 are).

1. Cloudflare DNS: A record `sub` → server IP, **Proxied (orange)**. Keep SSL/TLS on **Full (strict)**.
2. Certificate for both names, with the DNS method from A6:
   ```bash
   export CF_Token="<CF_TOKEN>"
   ~/.acme.sh/acme.sh --issue --server letsencrypt --dns dns_cf --keylength ec-256 \
     -d cdn.rexerium.com -d sub.rexerium.com            # add -d ir1.rexerium.com if you use the bridge
   ~/.acme.sh/acme.sh --install-cert -d cdn.rexerium.com --ecc \
     --fullchain-file /var/lib/pasarguard/certs/xray/fullchain.pem \
     --key-file       /var/lib/pasarguard/certs/xray/privkey.pem \
     --reloadcmd      "pasarguard restart"
   chmod 644 /var/lib/pasarguard/certs/xray/*.pem
   ```
   (If acme.sh says the certificate is not due for renewal, run the `--issue` line again with `--force`.)
3. `/opt/pasarguard/.env` (`sudo pasarguard edit-env`):
   ```
   UVICORN_PORT = 2096
   UVICORN_SSL_CERTFILE = "/var/lib/pasarguard/certs/xray/fullchain.pem"
   UVICORN_SSL_KEYFILE = "/var/lib/pasarguard/certs/xray/privkey.pem"
   UVICORN_SSL_CA_TYPE = "public"
   DASHBOARD_PATH = "/pas/"
   ```
   Then `sudo pasarguard restart`. The dashboard is now `https://sub.rexerium.com:2096/pas/`.
4. Dashboard → **Settings → Subscriptions** → URL prefix `https://sub.rexerium.com:2096`.

> ⚠️ This **changes every subscription link**. Old links (`arc1…:8000`) stop working. Send each user the new link,
> and have them delete the old subscription in the app and add the new one.

## D2. Inbounds, group and hosts

1. **Core config:** only the two CDN inbounds, `VLESS_WS_TLS` (2053) and `VLESS_XHTTP_TLS` (2083).
   `core-config-cdn-only.json` in this folder is `core-config-4g.json` without the Reality inbounds. Paste it into
   **Nodes → Core Configs** and save.
2. **Groups → family:** tick only `VLESS_XHTTP_TLS` and `VLESS_WS_TLS`.
3. **Hosts:**

| Remark | Inbound | Address | Port | SNI | Host | ALPN | Security | Fingerprint |
|---|---|---|---|---|---|---|---|---|
| `☁️ CDN XHTTP` | VLESS_XHTTP_TLS | `cdn.rexerium.com` or a clean IP (C5) | 2083 | `cdn.rexerium.com` | `cdn.rexerium.com` | h2 | tls | chrome |
| `☁️ CDN WS` | VLESS_WS_TLS | `cdn.rexerium.com` or a clean IP (C5) | 2053 | `cdn.rexerium.com` | `cdn.rexerium.com` | | tls | chrome |

   Put `☁️ CDN XHTTP` first. **Delete every host whose address is the server IP** (or a grey name pointing to it).

XHTTP needs a current app (v2rayNG 1.9+, v2rayN 7+, Hiddify, Streisand, V2Box). If the entry is missing or fails,
update the app first. WS stays as the fallback for old apps. With Cloudflare **Network → gRPC: On**, XHTTP can use
its faster `stream-up` mode. The default `auto` mode also works without it.

## D3. Firewall: only Cloudflare may reach the server

If ports 2053/2083 are open to everyone, internet scanners (Censys, Shodan) find the `cdn.rexerium.com`
certificate on the IP and link your domain to the server. Allow those ports only from Cloudflare's ranges:

```bash
for ip in $(curl -s https://www.cloudflare.com/ips-v4) $(curl -s https://www.cloudflare.com/ips-v6); do
  ufw allow proto tcp from $ip to any port 2053,2083,2096 comment pg-cf
done
ufw delete allow 2053/tcp; ufw delete allow 2083/tcp; ufw delete allow 8000/tcp
ufw delete allow 443/tcp;  ufw delete allow 8443/tcp           # no Reality in this mode
```

- Only delete the **TCP** rules: OpenVPN uses UDP 443 and AmneziaWG uses UDP 8443 (see their env files).
- Using the Iranian bridge (Part B)? Also allow its IP: `ufw allow proto tcp from <IRAN_IP> to any port 2053,2083`.
- Cloudflare changes its list now and then. The script installs `/usr/local/sbin/pg-cf-firewall`, which runs weekly
  and rewrites the rules only when the list changed.
- Hetzner firewall: allow TCP 22, 2053, 2083, 2096 and remove 8000, 443 and 8443 (keep the VPN UDP ports). ufw does the
  Cloudflare filtering.
- Afterwards the dashboard is only reachable through `sub.rexerium.com:2096` (or `ssh -L`, FAQ Q1).

Check from your PC. Both must **time out**:

```powershell
curl.exe -k -m 8 https://<SERVER_IP>:2053
curl.exe -k -m 8 https://<SERVER_IP>:2096
```

## D4. Remove the grey records

Cloudflare → DNS: delete grey (DNS only) records that point to the server, such as `arc1`, once everyone has the new link.
DNS-history sites keep old records. If a grey record ever pointed to **this** IP, it isn't fully secret, but D1–D3
still protect it from now on. For a truly unknown IP, take a new server or a new IP and never put it in a grey record.

## D5. Finding your own Reality target (Full speed mode or a second server)

Don't use the targets everyone copies (`www.microsoft.com`, `www.apple.com`, `speedtest.net`). Use a boring
site **in the same datacenter as your server**, so the connection looks natural:

```bash
# RealiTLScanner (from the XTLS team) checks the IPs next to yours. Keep the thread count low
# and stop after a few minutes (Ctrl+C): aggressive scans from a VPS cause abuse reports.
wget -O scanner https://github.com/XTLS/RealiTLScanner/releases/latest/download/RealiTLScanner-linux-64
chmod +x scanner
./scanner -addr <SERVER_IP> -port 443 -thread 10 -timeout 5 -out found.csv
```

(If the download name doesn't exist, pick the Linux file from the releases page.) For each real domain in `found.csv`:

```bash
curl -sI --tlsv1.3 --http2 https://<candidate> -o /dev/null -w "%{http_version} %{http_code}\n"   # want: 2 200
curl -sI https://<candidate> | grep -i '^server'        # must NOT say cloudflare
docker exec -it node xray tls ping <candidate>
```

A good target: TLS 1.3, HTTP/2, no redirect to another domain, not behind a CDN, not famous, and it **opens in Iran
without VPN** (ask the family, or check-host.net → HTTP → Iran nodes). The script checks the first three for you.

## D6. Troubleshooting

| Problem | Check |
|---|---|
| Error **521** through Cloudflare | Nothing listens on that port: `ss -ltnp \| grep -E '2053\|2083\|2096'`, `pg-node logs`, `pasarguard logs` |
| Error **522** | Firewall drops Cloudflare: `ufw status \| grep pg-cf`, Hetzner firewall |
| Error **525 / 526** | Certificate: does it cover the name (`openssl x509 -in /var/lib/pasarguard/certs/xray/fullchain.pem -noout -ext subjectAltName`)? SSL mode Full (strict)? |
| Subscription link doesn't update in the app | The URL prefix (D1 step 4) and the link must use `sub…:2096`. Old `arc1…:8000` links are dead: re-add the subscription |
| XHTTP entry missing or fails, WS works | Update the app. Check the host's ALPN (`h2`) and that the XHTTP host path is empty or matches the inbound |
| Certificate renewed but inbounds still use the old one | Save the core config again (the panel copies the certificate into it when you save, see FAQ Q10) |
| Slow | Clean Cloudflare IPs per operator (C5), early data on WS (`?ed=2560`), mux on the CDN hosts |

---

## 7. Maintenance commands

| Task | Command (Helsinki) |
|---|---|
| Panel status / logs / restart | `sudo pasarguard status` / `logs` / `restart` |
| Update panel | `sudo pasarguard update` |
| Backup (users + settings) | `sudo pasarguard backup` (copy the file off the server!) |
| Node status / logs / update | `sudo pg-node status` / `logs` / `update` |
| Update the Xray core | `sudo pg-node core-update --version latest` |
| Renew node certificate | `sudo pg-node renew-cert` |
| Edit panel settings | `sudo pasarguard edit-env` then `sudo pasarguard restart` |
| Iranian bridge | `systemctl status gost-bridge` or `systemctl status backhaul` |

Update roughly monthly, and back up before every update.

## 8. Troubleshooting

| Problem | Check |
|---|---|
| Dashboard won't open | `pasarguard status`; is the DNS record grey? Port 8000 open in ufw? Correct `DASHBOARD_PATH`? |
| SSL error during install | Port 80 free and open? `arc1` record grey and pointing to the right IP? |
| Node not connected | `pg-node status` / `pg-node logs`; API key from `/opt/pg-node/.env`; address `127.0.0.1`, port 62050, correct API key and full certificate pasted |
| Xray won't start after editing the core | `pg-node logs`: usually a JSON error, port 443 already in use, or a wrong certificate path |
| Reality connects but no internet | `target`/`serverNames` mismatch, or the target is blocked in Iran. Try another target. Check the phone's time is correct |
| CDN entry doesn't work | Cloudflare SSL mode **Full (strict)**, `cdn` record orange, the certificate covers cdn.rexerium.com, path matches, port 2053 |
| Worked yesterday, not today (Iran) | IP probably blocked: try the other entries. Hetzner can assign a new IP (then update the DNS record and the Reality host address). To stop it happening again, see **Part D** (CDN-only) |
| Connects, but slow on mobile data (LTE / 5G) | See **Part C**. Start with C1 to find out whether it is packet loss or throttling |
| Bridge doesn't work | On the Iranian server: `curl -k https://37.27.186.109:2053` (GOST) or `journalctl -u backhaul` (Backhaul). The datacenter may have lost international access: try another provider |
| Users get Iranian sites slowly | That's expected with the `geoip:ir` block. Apps should route Iranian sites directly (in v2rayNG/Hiddify set the region to **Iran** for routing) |

## 9. What was checked

| Item | Status |
|---|---|
| Panel install command, `--ssl-domain` and `--ssl-http-port`, SQLite default | Checked in docs + `PasarGuard/scripts` |
| Panel certificate path `/var/lib/pasarguard/certs/<domain>/{fullchain,privkey}.pem` | Checked in `pasarguard.sh` |
| Owner creation with `pasarguard cli generate-temp-key` | Checked in docs |
| Node required (panel only manages nodes over gRPC/REST), default ports 62050/62051, node fields (address, port, server CA, API key, core config) | Checked in source `app/models/node.py` |
| Both containers use `network_mode: host`; node data in `/var/lib/pg-node` | Checked in the `docker-compose.yml` files |
| **Menu names:** Users, Statistics, Hosts, Groups, Admins, Nodes → Core Configs, Settings → Subscriptions, Create Node, Create User | Checked in dashboard source (`sidebar.tsx`, `en.json`) |
| **Vision flow** goes in the inbound's `settings.flow` | Checked in source (`app/core/xray.py`, `app/core/hosts.py`) |
| **Reality keys:** dashboard has *Generate Key Pair* / *Short ID*; `xray x25519` prints `PrivateKey:` / `Password (PublicKey):` | Checked in dashboard source + Xray-core source |
| `target` = new name of `dest` in Reality | Checked in Xray docs |
| **GOST** install script and `-L tcp://:PORT/HOST:PORT` syntax | Checked in GOST README/docs (the systemd unit above is my own; the shipped unit uses a YAML config) |
| **Backhaul** server = Iran, client = abroad; config keys | Checked in README; the exact behaviour of the `ports` target form should be confirmed with the logs (B5) |
| Iranian provider list, Shahkar rule, datacenter shutdown behaviour | Based on Iranian news reports (Zoomit, Digiato, Shargh, mid-2026). Prices and connectivity change often |
| **Part D and `setup-pasarguard-mode.sh`** | **Not tested on a server yet** (syntax-checked only). Cloudflare API calls (DNS records, `settings/ssl`, `settings/websockets`) and the acme.sh/ufw commands are standard. Not checked against the PasarGuard source: that the panel accepts `UVICORN_PORT = 2096` behind Cloudflare, and the `UVICORN_SSL_CA_TYPE` value for Origin certificates. Run it on a fresh or backed-up server first (`pasarguard backup`) |
| **Part C (mobile optimization)** | **Not tested on this server.** The sysctl keys, `ss` fields and Xray config keys are standard. The host dialog fields (Fragment, Mux, ALPN), the app menu names and XHTTP client support were written from memory, not re-checked against the source. Test each step before relying on it |
| Exact field labels inside the *Create Node* and *Host* dialogs | Field names come from the API model. Labels in the UI may be worded slightly differently |

## 10. FAQ: real problems from our first install

These came up during the actual setup of this server, in the order we hit them.

### Q1. I can't open the dashboard. The log says *"You're running PasarGuard without specifying UVICORN_SSL_CERTFILE and UVICORN_SSL_KEYFILE … only accessible through localhost"*

The panel has no SSL certificate. Without one, PasarGuard only listens on `localhost:8000` and **can't be reached
from outside**. The install ran without `--ssl-domain`, or the certificate request failed. The script has no
"add SSL later" command, so follow **step A4b** (get the certificate with acme.sh, then set the
`UVICORN_SSL_*` lines in `/opt/pasarguard/.env`). It works when the log shows `Uvicorn running on https://0.0.0.0:8000`.

To get into the dashboard without SSL in the meantime: `ssh -L 8000:localhost:8000 admin@37.27.186.109`, then open
`http://localhost:8000/pas/` (subscriptions won't work this way).

### Q2. How do I change the panel domain and the dashboard path? (we use `arc1.rexerium.com` and `/pas/`)

1. Cloudflare: an A record `arc1` → `37.27.186.109`, **grey** (DNS only).
2. Get a certificate for the new name (step A4b with `arc1.rexerium.com`).
3. In `/opt/pasarguard/.env` set the `UVICORN_SSL_CERTFILE`/`UVICORN_SSL_KEYFILE` paths to the new certificate and
`DASHBOARD_PATH = "/pas/"` (**leading and trailing slash**). Then run `pasarguard restart`.
4. Dashboard → **Settings → Subscriptions** → URL prefix `https://arc1.rexerium.com:8000`.

Dashboard: `https://arc1.rexerium.com:8000/pas/`.

### Q3. `apt` says *"Could not open lock file … are you root?"* / `mkdir` says *"Permission denied"*

You're logged in as `admin`, not root. Run `sudo -i` first. The prompt must change to
`root@...:~#`. Also note:

- `ufw allow ...` without root does **nothing**, so your ports stay closed.
- If acme.sh was installed as `admin` by mistake (it ends up in `/home/admin/.acme.sh`), remove it as admin:
`~/.acme.sh/acme.sh --uninstall; rm -rf ~/.acme.sh; sed -i '/acme.sh.env/d' ~/.bashrc`. Then install it again as root.

### Q4. acme.sh fails with *"Timeout during connect (likely firewall problem)"*

Let's Encrypt can't reach your server on **port 80**. Check:

1. As root: `ufw allow 80/tcp` and `ufw status`.
2. **Hetzner Cloud Console → Firewalls**: if a firewall is attached to the server, allow inbound TCP **80, 443,
2053, 8000** there as well. ufw alone isn't enough.
3. The DNS record must be **grey** and point to this server (`getent hosts arc1.rexerium.com`).

If port 80 stays blocked, use the DNS method instead. It needs no open port:

```bash
export CF_Token="<Cloudflare API token with Edit zone DNS for rexerium.com>"
~/.acme.sh/acme.sh --issue --dns dns_cf -d arc1.rexerium.com
```

### Q5. After setting SSL the panel keeps restarting: *"SSL certificate file '…/fullchain.pem' does not exist"*

`.env` points to a certificate that was never installed, because `--issue` or `--install-cert` failed or ran as
non-root. Check with `~/.acme.sh/acme.sh --list` (as root):

- The domain is listed: run the `--install-cert` command again (add `--ecc`).
- It isn't listed: run `--issue` again and read the error (Q4).

To stop the crash loop meanwhile: `sed -i 's/^UVICORN_SSL_/# UVICORN_SSL_/' /opt/pasarguard/.env && pasarguard restart`.
Undo it once the files exist: `sed -i 's/^# UVICORN_SSL_/UVICORN_SSL_/' /opt/pasarguard/.env && pasarguard restart`.

### Q6. Where is the node's API key? `pg-node status` only says "running"

In the node's env file:

```bash
sudo grep -E '^(API_KEY|SERVICE_PORT|SERVICE_PROTOCOL)' /opt/pg-node/.env
sudo cat /var/lib/pg-node/certs/ssl_cert.pem      # "Server CA" for Create Node (copy BEGIN…END)
```

If `/opt/pg-node` doesn't exist: `sudo grep -H '^API_KEY' /opt/*/.env`.

### Q7. The node won't turn green. Its log shows `PRI, *, 401` again and again

The **protocol doesn't match**. The node log says `HTTP Server listening on 0.0.0.0:62050`, so the node runs in **REST**
mode, but the panel connects with **gRPC**. The `PRI `* line is the start of a gRPC (HTTP/2) connection, and the node rejects it with 401.
Fix one side:

- Dashboard → Nodes → edit the node → **Connection type: REST**, **or**
- switch the node to gRPC:
`sudo sed -i 's/^SERVICE_PROTOCOL.*/SERVICE_PROTOCOL= "grpc"/' /opt/pg-node/.env && sudo pg-node restart`
(the log then says `gRPC Server listening …`).

If it's still red, check that the API key and the full Server CA certificate were pasted exactly.
The warning *"Failed to load env file … don't worry"* in the node log is harmless.

### Q8. Where do I create the inbounds? `cd /usr/local/bin/xray` doesn't exist

The inbounds are **not** created in the shell. They go into the **dashboard → Nodes → Core Configs** → edit the
default config → paste the full JSON (see `core-config.json` in this folder) → Save.
`xray` is a program **inside the node container**, not a folder on the server. To run it:

```bash
docker exec -it node xray x25519        # Reality keys: PrivateKey + Password (PublicKey)
openssl rand -hex 8                     # a Short ID
```

Only the **PrivateKey** goes into the inbound. The panel works out the public key for the client links itself.
Before saving, make sure nothing else uses port 443: `ss -ltnp | grep ':443 '`.

### Q9. How do I add `cdn.rexerium.com` (Cloudflare) as a second inbound?

1. Get a certificate for the cdn name. The easiest is a **Cloudflare Origin Certificate**: Cloudflare →
SSL/TLS → **Origin Server → Create Certificate** (defaults: `*.rexerium.com`, 15 years). Save the two texts as:
   ```bash
   mkdir -p /var/lib/pasarguard/certs/xray
   nano /var/lib/pasarguard/certs/xray/fullchain.pem   # "Origin Certificate"
   nano /var/lib/pasarguard/certs/xray/privkey.pem     # "Private Key" (shown only once!)
   chmod 644 /var/lib/pasarguard/certs/xray/*.pem
   ```
2. Cloudflare: `cdn` record **orange**, SSL/TLS mode **Full (strict)**, Network → **WebSockets On**.
3. `ufw allow 2053/tcp` (and in the Hetzner firewall).
4. Add the `VLESS_WS_TLS` inbound (port 2053, `ws`, path `/ws-…`, TLS with the certificate files above). It's in `core-config.json`.
5. **Groups → family**: tick `VLESS_WS_TLS`. **Hosts**: address/SNI/Host `cdn.rexerium.com`, port `2053`,
security `tls`, fingerprint `chrome`.

The Origin Certificate is only trusted by Cloudflare, which is fine for `cdn`. For the Iranian bridge
domain (`ir1`, Part B), phones connect directly, so you need a **real Let's Encrypt** certificate (step A6, DNS
method). Install it into the same two files and save the core config again.

### Q10. Saving the inbound gives *"[Errno 2] No such file or directory: '/var/lib/pg-node/certs/xray/fullchain.pem'"*, but the file exists

The **panel** opens `certificateFile`/`keyFile` itself, copies the contents into the config, and sends them to
the node (checked in the source, `app/core/xray.py`). The panel container can **only see** `/var/lib/pasarguard`, not
`/var/lib/pg-node`. Move the certificate there and change the paths:

```bash
mkdir -p /var/lib/pasarguard/certs/xray
cp /var/lib/pg-node/certs/xray/*.pem /var/lib/pasarguard/certs/xray/
chmod 644 /var/lib/pasarguard/certs/xray/*.pem
```

```json
"certificateFile": "/var/lib/pasarguard/certs/xray/fullchain.pem",
"keyFile": "/var/lib/pasarguard/certs/xray/privkey.pem"
```

Because the contents are copied in when you save, **save the core config again (or run** `pasarguard restart`**) whenever the
certificate changes**.
