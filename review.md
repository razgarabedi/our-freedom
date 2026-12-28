# Review of the working subscription link and a plan to build your own

> Inspected: 2026-12-08
> Link: `https://arc27.darvaghe.com/sub/<token>`
> **The link has your relative's login details in it (UUIDs/passwords). Anyone who has it can use their account, so don't post it anywhere. They are replaced with `REDACTED` below.**

---

## 1. What the link is

| Item | Finding |
|---|---|
| **Panel software** | **PasarGuard**, an open-source fork of the well-known Marzban panel. `/dashboard/` returns `<title>PasarGuard</title>`. |
| Evidence | The subscription headers (`profile-title`, `subscription-userinfo`, `profile-update-interval`, `support-url`, `announce`) and the `/sub/<token>/info` JSON (`group_ids`, `hwid_limit`, `next_plan`, `proxy_settings` with vmess/vless/trojan/shadowsocks/wireguard/hysteria) are PasarGuard's own format. `/api/system` replies `Could not validate credentials`, which is PasarGuard's/Marzban's API. |
| Token | `djMsNDg5MjksMTc5NjI0NjA0MQ` base64-decodes to `v3,48929,1796246041` (version, user id 48929, creation time). The part after the `.` is an HMAC signature. |
| Account | 40 GB data limit, about 22.7 GB used. Created 2026-12-02, **expires 2027-01-01**. No reset (`no_reset`). Status `active`. |
| Protocol in use | **VLESS + WebSocket + TLS on port 443**, path `/vr1027?ed=2560`, uTLS fingerprint `firefox`. Two servers ("پرسرعت" = "high speed"). |
| Sub-page | A custom Persian (RTL) template ("پنل لینک هوشمند شما") with a usage chart. |

Decoded configs (UUID redacted):
```
vless://REDACTED@gostar27.irtour123.com:443?encryption=none&security=tls&type=ws&path=/vr1027?ed=2560&sni=gostar27.irtour123.com&fp=firefox
vless://REDACTED@jahanf27.irgooshishop123.com:443?encryption=none&security=tls&type=ws&path=/vr1027?ed=2560&sni=jahanf27.irgooshishop123.com&fp=firefox
```

### Why this works during the shutdown

| Host | IP | Location / network |
|---|---|---|
| `arc27.darvaghe.com` (panel and subscription) | 185.143.232.245 / 185.143.235.245 | **ArvanCloud CDN, Tehran** (Iranian CDN, `Server: ArvanCloud`) |
| `gostar27.irtour123.com` (VPN entry 1) | 217.18.94.242 | **Tehran, IR**, AS216054 Taymaz Gostaran |
| `jahanf27.irgooshishop123.com` (VPN entry 2) | 194.1.155.116 | **Tehran, IR**, AS216054 Taymaz Gostaran |

**Everything the user connects to is inside Iran.** The entry servers are Iranian VPSes running
`nginx/1.24.0 (Ubuntu)` with Let's Encrypt certificates. nginx terminates TLS and passes the WebSocket on
to Xray. Those Iranian servers then **tunnel the traffic to a server abroad**. Iranian datacenters
keep some international connectivity even when home and mobile users are restricted to the domestic
network ("National Information Network" / whitelist mode). The subscription is also served through
ArvanCloud, so it stays reachable and keeps updating from inside Iran.

```
 Phone in Iran ──VLESS/WS/TLS:443──► Iranian VPS (Tehran)  ──tunnel──►  Foreign server  ──►  Internet
 (domestic traffic only)              nginx + Xray / relay              (Xray exit)
                                      panel sub via ArvanCloud CDN
```

**What this means for you:** a Helsinki server on its own works only while Iranians can still reach
foreign IPs (even through filtering). **In a full shutdown you also need an Iranian "bridge" VPS** in
front of Helsinki (see Phase 2).

---

## 2. Your setup

Resources: `rexerium.com` (DNS at Cloudflare) and a Helsinki server `37.27.186.109` with 2 GB RAM.

### Recommended stack
- **OS:** Ubuntu 24.04 LTS (PasarGuard's main supported OS).
- **Panel:** PasarGuard with the **SQLite** database. That is enough for family and friends and the lightest
  option for 2 GB RAM. The official minimum is 1 GB RAM, 1 CPU, 10 GB disk. Skip TimescaleDB, which is too heavy here.
- **Core:** Xray (VLESS Reality + VLESS WS/TLS through Cloudflare).
- **Clients:** v2rayNG or Hiddify (Android), Streisand / V2Box / Hiddify (iOS), v2rayN or Hiddify (Windows).

### Cloudflare DNS records

| Name | Type | Value | Proxy | Purpose |
|---|---|---|---|---|
| `arc1.rexerium.com` | A | 37.27.186.109 | **DNS only (grey)** | Admin panel and subscription link |
| `cdn.rexerium.com` | A | 37.27.186.109 | **Proxied (orange)** | Fallback through Cloudflare if your IP gets blocked |

Cloudflare → SSL/TLS → mode **Full**. Note that Cloudflare itself is often throttled in Iran, so treat it
as a backup, not the main route.

---

## 3. Phase 1: install on the Helsinki server

### 3.1 Base system
```bash
# Reinstall the server with Ubuntu 24.04 from your hoster's panel, then log in as root:
apt update && apt -y full-upgrade
apt -y install curl socat ufw fail2ban unattended-upgrades
timedatectl set-timezone UTC

# Make a normal user, use SSH keys, and disable password login
adduser admin && usermod -aG sudo admin
# (copy your key: ssh-copy-id admin@37.27.186.109 from your PC)
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
systemctl restart ssh

# Enable BBR (better throughput on lossy Iranian links)
echo -e "net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr" > /etc/sysctl.d/99-bbr.conf
sysctl --system

# Firewall
ufw default deny incoming
ufw allow 22/tcp      # SSH
ufw allow 80/tcp      # Let's Encrypt
ufw allow 443/tcp     # VLESS Reality
ufw allow 2053/tcp    # VLESS WS+TLS (through Cloudflare)
ufw allow 8000/tcp    # Panel + subscription (change later if you change the port)
ufw enable
```

### 3.2 Install PasarGuard (panel + SSL)
```bash
sudo bash -c "$(curl -fsSL https://github.com/PasarGuard/scripts/raw/main/pasarguard.sh)" @ install
# The installer offers SSL. If you pass flags yourself:
#   ... @ install --ssl-domain arc1.rexerium.com --ssl-http-port 80
```
- Config: `/opt/pasarguard/.env` (edit with `sudo pasarguard edit-env`, then `sudo pasarguard restart`)
- Data: `/var/lib/pasarguard`
- Make sure these point to your certificate:
  ```
  UVICORN_PORT=8000
  UVICORN_SSL_CERTFILE="/var/lib/pasarguard/cert.pem"
  UVICORN_SSL_KEYFILE="/var/lib/pasarguard/key.pem"
  ```
- Create the owner account:
  ```bash
  sudo pasarguard cli generate-temp-key   # one-time key, valid 5 minutes
  ```
  Open `https://arc1.rexerium.com:8000/pas/` (after setting `DASHBOARD_PATH = "/pas/"` in `/opt/pasarguard/.env`), choose **Owner access → Create owner**, paste the key, and set a username and password.
- In the panel **Settings → Subscription**, set the URL prefix to `https://arc1.rexerium.com:8000` so
  the links you hand out use your domain.

### 3.3 Install the node (the Xray core) on the same server
In PasarGuard, Xray runs in a **node**. Install it on the same machine:
```bash
sudo bash -c "$(curl -sL https://github.com/PasarGuard/scripts/raw/main/pg-node.sh)" @ install
```
Then in the dashboard go to **Nodes → Add node**: address `127.0.0.1`, plus the port and API key the installer printed.
You don't need to open the node ports in the firewall, because the panel reaches it locally.
(Later you can add more nodes, e.g. a second exit in another country, from the same panel.)

### 3.4 Inbounds (dashboard → Core configuration)

Generate the Reality keys on the server first:
```bash
docker run --rm ghcr.io/xtls/xray-core x25519      # prints PrivateKey / Password (public key)
openssl rand -hex 8                                  # shortId
```

**Inbound A: VLESS + Reality + Vision (main, no domain or certificate needed, very hard to fingerprint)**
```json
{
  "tag": "VLESS_REALITY",
  "listen": "0.0.0.0",
  "port": 443,
  "protocol": "vless",
  "settings": { "clients": [], "decryption": "none" },
  "streamSettings": {
    "network": "tcp",
    "security": "reality",
    "realitySettings": {
      "show": false,
      "dest": "www.microsoft.com:443",
      "serverNames": ["www.microsoft.com"],
      "privateKey": "<PRIVATE_KEY>",
      "shortIds": ["<SHORT_ID>"]
    }
  },
  "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
}
```
Set the user flow to `xtls-rprx-vision` on this inbound. Pick a `dest` that is **reachable and not blocked in
Iran** and serves TLS 1.3 with HTTP/2. Ask your family to test a few domains.

**Inbound B: VLESS + WebSocket + TLS through Cloudflare (fallback, the same idea as the link you inspected)**
```json
{
  "tag": "VLESS_WS_CDN",
  "listen": "0.0.0.0",
  "port": 2053,
  "protocol": "vless",
  "settings": { "clients": [], "decryption": "none" },
  "streamSettings": {
    "network": "ws",
    "wsSettings": { "path": "/ws-<random-string>" },
    "security": "tls",
    "tlsSettings": {
      "certificates": [{
        "certificateFile": "/var/lib/pasarguard/cert.pem",
        "keyFile": "/var/lib/pasarguard/key.pem"
      }]
    }
  }
}
```
For this inbound, get a certificate that covers `cdn.rexerium.com` too (or use a Cloudflare Origin
Certificate). Then in **Hosts** set address `cdn.rexerium.com`, port `2053`, SNI and Host `cdn.rexerium.com`,
fingerprint `chrome`. Port 2053 is one of the HTTPS ports Cloudflare proxies.

### 3.5 Users
In **Users → Create**, set a data limit (e.g. 50 GB), an expiry, and both inbounds. Send each person **their own
subscription link** (`https://arc1.rexerium.com:8000/sub/...`) to import into their app. Apps refresh it
automatically, so if you change the IP or add a server, everyone gets the change.

---

## 4. Phase 2: an Iranian bridge (needed for full shutdowns)

This is what the service you inspected does. You need a **small VPS inside Iran**: any Iranian cloud provider
works, but your family has to rent it, because Iranian payment and ID are required. Then forward its port 443 to Helsinki:

**Simplest: a plain TCP relay with GOST** (Reality passes through unchanged):
```bash
# on the Iranian VPS
bash <(curl -fsSL https://github.com/go-gost/gost/raw/master/install.sh) --install
gost -L "tcp://:443/37.27.186.109:443"      # make it a systemd service afterwards
```
Then add a second **Host** in PasarGuard for the Reality inbound with address = the Iranian VPS IP/domain.
Users get both entries in their subscription automatically.

**More robust options** used by Iranian operators when plain relays get disrupted: reverse tunnels such as
**Backhaul**, **Rathole**, or a **PasarGuard node on the Iranian server** with outbound to Helsinki. These keep the
foreign link encrypted and multiplexed. Keep the subscription reachable from inside Iran too: serve it from the
Iranian VPS or put it behind an Iranian CDN, as `darvaghe.com` does with ArvanCloud.

> ⚠️ **Safety:** the Iranian VPS is rented under a real Iranian identity, and its provider is subject to Iranian
> authorities. Running a relay there carries **real legal risk for the person who rents it**. Talk this over with
> your family before doing it. Never put real names in usernames or subscription titles.

---

## 5. Operating tips
- **Keep it small and private.** Share links one-to-one, never in public groups. Mass sharing gets IPs blocked fast.
- **Hetzner Helsinki IP ranges** (37.27.x.x) are well known and are sometimes blocked in Iran. Keep the
  Cloudflare host and the bridge as backups, and if the IP is blocked you can order a new IP from Hetzner.
- **Updates:** `sudo pasarguard update`, `sudo pg-node update`, `sudo pg-node core-update --version latest`.
- **Backups:** `sudo pasarguard backup` (keeps users and configs).
- **Logs:** `sudo pasarguard logs`, `sudo pg-node logs`.
- **Abuse:** set per-user data limits, and consider blocking BitTorrent in the Xray routing rules
  (`"protocol": ["bittorrent"]` → `blackhole`). Torrents on a Hetzner server lead to copyright complaints.
- Lock down the dashboard: change `DASHBOARD_PATH` to something non-obvious, or only open port 8000 to
  your own IP and serve the subscription on a separate path or port.

---

## 6. Summary
- The link is served by **PasarGuard** (Marzban fork) and uses **Xray VLESS + WebSocket + TLS on 443**.
- It works during the shutdown because **the entry servers and the subscription CDN are inside Iran** (Tehran
  VPSes plus ArvanCloud) and tunnel out to a foreign server.
- You can build the same thing: **Ubuntu 24.04 + PasarGuard (SQLite) + pg-node on your Helsinki server**, with
  **VLESS Reality** as the main inbound and **VLESS WS/TLS through Cloudflare** as a fallback. To survive whitelist-style
  shutdowns, add an **Iranian bridge VPS** that forwards to Helsinki.
