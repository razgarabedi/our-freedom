# HOWTO: OpenVPN on the Helsinki server, next to PasarGuard

OpenVPN as a **second, independent VPN** on the same server (`37.27.186.109`, IPv6 `2a01:4f9:c012:c177::1`,
Ubuntu 24.04). It doesn't touch PasarGuard: it uses other ports, its own service and its own users.

There are two ways to follow this guide:

- **Fast:** run `install-openvpn.sh` (Part 1). It does everything in Part 2 for you, with the settings
  from `openvpn.env`.
- **By hand:** follow Part 2 step by step. It is the same thing the script does, with explanations.

Parts 3 to 6 (client apps, tuning for Iran, user management, troubleshooting) apply to both.

> **Status:** written for OpenVPN 2.6 and Easy-RSA 3 as shipped with Ubuntu 24.04. The scripts passed a
> syntax check and a local test of the settings validation, but **neither the scripts nor the steps have
> been run on your server yet**. Section 7 lists
> what is and isn't checked.

---

## 0. Overview

### What to expect in Iran

OpenVPN is fast when it gets through, because it is a plain tunnel with little overhead. But its packets
have a recognisable shape, and Iranian operators block it by protocol on some networks and at some times.
Nothing in a standard OpenVPN setup fully hides that. So:

- Keep **PasarGuard (Reality, CDN, IPv6)** as the main way in. Treat OpenVPN as the fast extra.
- The setup below gives every profile **several ways in** (3 UDP ports, IPv6, TCP) and the app tries them in
  order, so one blocked port doesn't mean no connection.
- If every entry fails on one operator, OpenVPN is blocked there. Section 4 says what to try.

### Ports (no overlap with PasarGuard)

| Port | Protocol | Used by |
|---|---|---|
| 22, 80, 443, 2053, 2083, 8443, 8000 | **TCP** | SSH, Let's Encrypt, PasarGuard (unchanged) |
| 62050, 62051 | TCP, local | PasarGuard node (unchanged) |
| **1194** | **UDP** | OpenVPN, the port the UDP server really listens on |
| **443**, **4500** | **UDP** | OpenVPN, forwarded to 1194 by a firewall rule |
| **8080** | **TCP** | OpenVPN TCP server (fallback) |

UDP 443 and TCP 443 are different ports. Xray only listens on TCP 443, so OpenVPN on UDP 443 doesn't
collide with Reality. (If you later add a Hysteria2 inbound on UDP 443, remove 443 from the OpenVPN ports first.)

### How it is built

```
Phone ──UDP 443 / 4500 / 1194 (IPv4 or IPv6)──► openvpn-server@udp  (tun0, 10.8.0.0/24) ──┐
Phone ──TCP 8080              (IPv4 or IPv6)──► openvpn-server@tcp  (tun1, 10.9.0.0/24) ──┴─► NAT ──► Internet
```

Two OpenVPN services share one certificate authority, so **one `.ovpn` file per device** works with both.

### The Iran-specific choices, and why

| Setting | Why |
|---|---|
| `tls-crypt` | Encrypts the handshake, so filtering can't read the TLS part. The server also stays **silent** to anyone without the key, so scanners can't confirm that OpenVPN runs on your IP |
| Several `remote` lines + `server-poll-timeout 5` | The app tries the next port after 5 s instead of hanging on a blocked one |
| UDP on 443 and 4500 | 443/UDP looks like QUIC (HTTP/3). 4500/UDP is used by Wi-Fi calling, so operators tend to leave it open. Which one works differs per operator |
| IP addresses instead of a domain | No DNS lookup, so DNS poisoning can't break it |
| IPv6 entry | IPv6 on MCI/Irancell is throttled less (it worked well for your Reality entry) |
| UDP first, TCP as fallback | UDP is faster. TCP gets through where UDP is throttled, and uses the server's BBR setting, which copes with packet loss |
| `mssfix 1300` | Mobile networks have a smaller packet limit. This keeps packets small enough that they aren't split or dropped |
| Elliptic-curve certificates | The handshake needs fewer and smaller packets, so it survives a lossy link more often |
| `AES-128-GCM` first, `CHACHA20-POLY1305` second | The fastest ciphers on phones |
| No compression | Compression is a known weakness and makes the traffic easier to recognise |
| `keepalive 10 60` + `float` | Mobile operators drop idle UDP mappings quickly and change the phone's address. The tunnel survives both |
| IPv6 inside the tunnel | Without it, a phone with IPv6 would send IPv6 traffic **outside** the VPN |
| DNS pushed (1.1.1.1, 8.8.8.8) | Lookups go through the tunnel, not to the operator's DNS |

**Left out on purpose**

| Trick | Why not |
|---|---|
| OpenVPN on TCP 443 with `port-share` | OpenVPN would have to own TCP 443, which Reality uses |
| XOR "scramble" patch | Needs a patched server and patched apps. The normal phone apps can't connect to it |
| Wrapping in stunnel / obfs4 / Shadowsocks | Needs a second app on every phone. PasarGuard already covers the obfuscated case better |
| Kernel acceleration (DCO) | Needs an extra kernel module. For a handful of users the server is not the bottleneck |

---

# Part 1: Install with the script

Four files in this folder belong together:

| File | What it is |
|---|---|
| `openvpn.env` | **All settings**: ports, tunnel networks, tuning, where profiles go |
| `install-openvpn.sh` | The installer. Reads `openvpn.env` |
| `ovpn-user.sh` | Creates and manages users. The installer puts it on the server as the command `ovpn-user` |
| `uninstall-openvpn.sh` | Removes OpenVPN again (Part 1.5) |

## 1.1 Settings: `openvpn.env`

The defaults fit this server, so you can install without changing anything. The values you are most
likely to touch later:

| Setting | Default | Meaning |
|---|---|---|
| `PUBLIC_IP4`, `PUBLIC_IP6` | empty | Server addresses in the profiles. Empty = detected. `PUBLIC_IP6="none"` = no IPv6 entry |
| `UDP_PORT` | `1194` | Port the UDP server listens on |
| `UDP_EXTRA_PORTS` | `443 4500` | Extra UDP ports, forwarded to `UDP_PORT` |
| `TCP_PORT` | `8080` | Port of the TCP server |
| `RESERVED_TCP_PORTS` | PasarGuard + SSH ports | The installer refuses to put OpenVPN on these |
| `MSSFIX` | `1300` | Largest packet in the tunnel. Lower it if pages hang |
| `DNS1`, `DNS2` | `1.1.1.1`, `8.8.8.8` | DNS the clients use while connected |
| `CLIENT_DIR` | `/root/ovpn-clients` | Where the `.ovpn` files are written |
| `POLL_TIMEOUT` | `5` | Seconds before the app tries the next entry |
| `CLIENT_REMOTES` | empty | Your own order of entries in the profiles (Part 4.1) |

The file explains every setting in comments. Format: `KEY="value"`, no spaces around `=`.

## 1.2 Install

1. **Hetzner Cloud Firewall** (only if one is attached to the server): add inbound rules for
   **UDP 1194, 443, 4500** and **TCP 8080**, each with sources `0.0.0.0/0` and `::/0`.

2. Copy the four files to the server (PowerShell on your PC, in this folder):
   ```powershell
   ssh root@37.27.186.109 "mkdir -p /root/openvpn"
   scp .\openvpn.env .\install-openvpn.sh .\ovpn-user.sh .\uninstall-openvpn.sh root@37.27.186.109:/root/openvpn/
   ```

3. Run the installer as root. `-c` creates a first client profile (optional, can be repeated):
   ```bash
   ssh root@37.27.186.109
   cd /root/openvpn
   sed -i 's/\r$//' *.sh        # removes Windows line endings, harmless if there are none
   bash install-openvpn.sh -c u01
   ```
   It takes 1–2 minutes and ends with a summary. Everything it prints is also in
   `/var/log/install-openvpn.log`.

4. Download the profile to your PC:
   ```powershell
   scp root@37.27.186.109:/root/ovpn-clients/u01.ovpn .
   ```

5. Test it yourself (Part 3), then make one profile per device (Part 5):
   ```bash
   ovpn-user add u02 u03 u04
   ```

## 1.3 Installer options

| Command | What it does |
|---|---|
| `bash install-openvpn.sh` | Install, or apply changed settings |
| `bash install-openvpn.sh -c u01 -c u02` | Install and create profiles |
| `bash install-openvpn.sh --env /path/file.env` | Use another settings file |
| `bash install-openvpn.sh --help` | Show the options |

**Before it changes anything**, the installer checks the settings (port numbers, addresses, no PasarGuard
port) and stops if another program already uses one of the ports.

**Changing settings later:** edit `/root/openvpn/openvpn.env`, run `bash install-openvpn.sh` again, and if
the change affects the profiles (ports, addresses, `MSSFIX`, `CLIENT_REMOTES`) run `ovpn-user export --all`
and send out the new files. Certificates and users are kept on every run. If you changed ports, also update
the Hetzner firewall.

## 1.4 What the installer changes on the server

| What | Where |
|---|---|
| Packages | `openvpn`, `easy-rsa` (plus `iptables`, `openssl` if missing) |
| Settings in use | `/etc/openvpn/ovpn.env` (copy of `openvpn.env` plus the detected interface and addresses) |
| Certificates | `/etc/openvpn/easy-rsa/pki/` |
| Server configs | `/etc/openvpn/server/udp.conf`, `/etc/openvpn/server/tcp.conf` |
| Services | `openvpn-server@udp`, `openvpn-server@tcp`, `ovpn-firewall` |
| Kernel settings | `/etc/sysctl.d/99-openvpn.conf` |
| Firewall | `ufw allow 1194/udp`, `ufw allow 8080/tcp`, and the rules in `/etc/openvpn/ovpn-firewall.sh` |
| User command | `/usr/local/bin/ovpn-user` |
| Client profiles | `/root/ovpn-clients/` |
| Log | `/var/log/install-openvpn.log` |

Don't edit the generated files (`udp.conf`, `tcp.conf`, `/etc/openvpn/ovpn.env`) directly: the next
installer run overwrites them. Change `openvpn.env` instead.

## 1.5 Remove OpenVPN: `uninstall-openvpn.sh`

The script removes only what the installer set up. PasarGuard, ufw's other rules and Docker are not touched.
It asks for confirmation before it changes anything.

| Command | What it does |
|---|---|
| `bash uninstall-openvpn.sh` | Stops OpenVPN and removes the services, the firewall rules, the ufw ports, the kernel settings file and the `ovpn-user` command. **Keeps** certificates, settings and profiles |
| `bash uninstall-openvpn.sh --purge` | Also **deletes** certificates, settings, profiles, the log and the `openvpn` / `easy-rsa` packages. Writes a backup archive to `/root` first |
| `bash uninstall-openvpn.sh --purge --no-backup` | The same, without the backup archive |
| add `--yes` | Don't ask for confirmation |
| `bash uninstall-openvpn.sh --help` | Show the options |

```bash
cd /root/openvpn
bash uninstall-openvpn.sh
```

Which one to use:

- **Switch OpenVPN off for now** (e.g. you suspect it draws attention to the server's IP): run it without
  options. Running `bash install-openvpn.sh` later brings it back with the same users, and the profiles
  people already have work again.
- **Remove it for good:** `--purge`. Every `.ovpn` file you handed out stops working permanently, because
  the certificate authority is deleted. The backup archive (`/root/openvpn-backup-<date>.tar.gz`) holds
  the private keys: copy it off the server if you want to keep it, then delete it there. To go back,
  unpack it with `tar -xzf <archive> -C /` and run the installer.

Afterwards the script shows that OpenVPN no longer listens and which PasarGuard ports still do. If a
Hetzner Cloud Firewall is attached, remove the OpenVPN rules (UDP 1194, 443, 4500, TCP 8080) there yourself.

---

# Part 2: Install by hand (what the script does)

All commands as root (`sudo -i`). The values shown are the defaults from `openvpn.env`.

## 2.1 Check that the ports are free

```bash
ss -H -lun | grep -E ':(1194|443|4500) ' || echo "UDP ports free"
ss -H -ltn | grep -E ':8080 '            || echo "TCP 8080 free"
```
Both must say "free". If not, choose other ports and use them everywhere below.

## 2.2 Install the packages

```bash
apt update
apt -y install openvpn easy-rsa iptables openssl
openvpn --version | head -n1      # should be 2.6.x
```

## 2.3 Certificates

Easy-RSA creates the certificate authority (CA), the server certificate and later one certificate per device.

```bash
mkdir -p /etc/openvpn/easy-rsa
cp -a /usr/share/easy-rsa/. /etc/openvpn/easy-rsa/
cd /etc/openvpn/easy-rsa

# Settings for every easyrsa call in this shell
export EASYRSA_BATCH=1 EASYRSA_ALGO=ec EASYRSA_CURVE=prime256v1
export EASYRSA_CA_EXPIRE=3650 EASYRSA_CERT_EXPIRE=3650 EASYRSA_CRL_DAYS=3650

./easyrsa init-pki
EASYRSA_REQ_CN="ovpn-ca" ./easyrsa build-ca nopass
./easyrsa build-server-full server nopass
./easyrsa gen-crl

# Copy what the server needs
cp pki/ca.crt pki/issued/server.crt pki/private/server.key pki/crl.pem /etc/openvpn/server/
chmod 644 /etc/openvpn/server/crl.pem
chmod 600 /etc/openvpn/server/server.key

# Shared key that encrypts the handshake
openvpn --genkey secret /etc/openvpn/server/tls-crypt.key
```

> `EASYRSA_CRL_DAYS=3650` matters. The revocation list expires after 180 days by default, and when it
> expires **nobody can connect** until it is renewed.

## 2.4 Server configs

**UDP server**: `/etc/openvpn/server/udp.conf`
```
port 1194
proto udp6
dev tun0
topology subnet
server 10.8.0.0 255.255.255.0
server-ipv6 fd42:42:42:1::/64

ca ca.crt
cert server.crt
key server.key
dh none
tls-crypt tls-crypt.key
crl-verify crl.pem
remote-cert-tls client
tls-version-min 1.2
data-ciphers AES-128-GCM:CHACHA20-POLY1305:AES-256-GCM
allow-compression no

keepalive 10 60
float
persist-key
persist-tun
user nobody
group nogroup
max-clients 50

mssfix 1300
sndbuf 524288
rcvbuf 524288
explicit-exit-notify 1

push "redirect-gateway def1 ipv6 bypass-dhcp"
push "route-ipv6 2000::/3"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"
push "block-outside-dns"

verb 3
```
`proto udp6` listens on IPv4 and IPv6 together.

**TCP server**: `/etc/openvpn/server/tcp.conf`. Same file with these differences:
```
port 8080
proto tcp6
dev tun1
server 10.9.0.0 255.255.255.0
server-ipv6 fd42:42:42:2::/64
tcp-nodelay
sndbuf 0
rcvbuf 0
push "sndbuf 0"
push "rcvbuf 0"
```
and **without** the `explicit-exit-notify` line (it is UDP-only). `sndbuf 0` lets the kernel size the TCP
buffers itself.

## 2.5 Kernel settings

```bash
NIC=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
echo "$NIC"        # usually eth0

cat > /etc/sysctl.d/99-openvpn.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.$NIC.accept_ra=2
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
sysctl --system
```
The `accept_ra=2` line keeps the server's own IPv6 working after forwarding is switched on.
BBR is already set from the main howto (step A3) and applies to the TCP server automatically.

## 2.6 Firewall and NAT

Open the ports in ufw:
```bash
ufw allow 1194/udp
ufw allow 8080/tcp
```
UDP 443 and 4500 need no ufw rule: they are rewritten to 1194 before ufw sees them. In the **Hetzner Cloud
Firewall** you do need all of them: UDP 1194, 443, 4500 and TCP 8080.

The NAT and forwarding rules go into a small script that runs at boot. Docker (used by PasarGuard) sets the
kernel's forwarding policy to "drop", so these rules are required and are inserted at the top.

`/etc/openvpn/ovpn-firewall.sh` (use your interface name for `NIC`). The installer's version is the same,
except that it reads these five values from `/etc/openvpn/ovpn.env`:
```sh
#!/bin/sh
# NAT and forwarding rules for OpenVPN. Usage: ovpn-firewall.sh start|stop
NIC="eth0"
UDP_PORT="1194"
EXTRA_UDP="443,4500"
NET4="10.8.0.0/24 10.9.0.0/24"
NET6="fd42:42:42:1::/64 fd42:42:42:2::/64"

rule() {
    act=$1; bin=$2; table=$3; chain=$4; shift 4
    if [ "$act" = add ]; then
        $bin -w -t "$table" -C "$chain" "$@" 2>/dev/null || $bin -w -t "$table" -I "$chain" "$@"
    else
        $bin -w -t "$table" -D "$chain" "$@" 2>/dev/null || true
    fi
}

apply() {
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

case "$1" in
    start) apply add ;;
    stop)  apply del ;;
    *) echo "usage: $0 start|stop"; exit 1 ;;
esac
```

`/etc/systemd/system/ovpn-firewall.service`:
```ini
[Unit]
Description=NAT and forwarding rules for OpenVPN
After=network-online.target ufw.service docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/etc/openvpn/ovpn-firewall.sh start
ExecStop=/etc/openvpn/ovpn-firewall.sh stop

[Install]
WantedBy=multi-user.target
```

```bash
chmod 755 /etc/openvpn/ovpn-firewall.sh
systemctl daemon-reload
systemctl enable --now ovpn-firewall
```

What the rules allow: VPN clients reach the internet. They do **not** allow clients to reach each other or the
server's own ports (panel, node), because ufw still denies that.

## 2.7 Start OpenVPN

```bash
systemctl enable --now openvpn-server@udp openvpn-server@tcp
systemctl is-active openvpn-server@udp openvpn-server@tcp     # active, active
ss -lun | grep ':1194 '      # UDP server listening
ss -ltn | grep ':8080 '      # TCP server listening
ss -ltn | grep ':443 '       # Xray still listening on TCP 443
```
If a service isn't active: `journalctl -u openvpn-server@udp -n 30 --no-pager`.

## 2.8 Create a client profile

A profile is one `.ovpn` text file with the settings, the certificates and the key inside.

```bash
cd /etc/openvpn/easy-rsa
export EASYRSA_BATCH=1 EASYRSA_ALGO=ec EASYRSA_CURVE=prime256v1 EASYRSA_CERT_EXPIRE=3650
./easyrsa build-client-full u01 nopass
```

Then build `u01.ovpn` from this template followed by the four blocks:
```
client
dev tun
nobind
persist-tun
auth-nocache
resolv-retry infinite
remote-cert-tls server
verify-x509-name server name
data-ciphers AES-128-GCM:CHACHA20-POLY1305:AES-256-GCM
mssfix 1300
server-poll-timeout 5
connect-retry 2 10
verb 3

remote 37.27.186.109 443 udp
remote 2a01:4f9:c012:c177::1 443 udp
remote 37.27.186.109 4500 udp
remote 37.27.186.109 1194 udp
remote 37.27.186.109 8080 tcp
remote 2a01:4f9:c012:c177::1 8080 tcp

<ca>
... contents of /etc/openvpn/server/ca.crt ...
</ca>
<cert>
... output of: openssl x509 -in pki/issued/u01.crt ...
</cert>
<key>
... contents of pki/private/u01.key ...
</key>
<tls-crypt>
... contents of /etc/openvpn/server/tls-crypt.key ...
</tls-crypt>
```
The app tries the `remote` lines from top to bottom and moves on after 5 seconds.

`ovpn-user add u01` does this whole step in one command (Part 5). For a by-hand install you can still use
it: copy `ovpn-user.sh` to `/usr/local/bin/ovpn-user`, `chmod 755` it, and create `/etc/openvpn/ovpn.env`
from `openvpn.env` with `PUBLIC_IP4`, `PUBLIC_IP6` and `NIC="eth0"` filled in.

---

# Part 3: Client devices

## 3.1 Apps

| Platform | App | Notes |
|---|---|---|
| Android | **OpenVPN for Android** (Arne Schwabe) | Most settings, per-app VPN. Google Play, F-Droid or GitHub |
| Android | OpenVPN Connect | Simpler |
| iOS | **OpenVPN Connect** | App Store, may need a non-Iranian Apple ID |
| Windows | **OpenVPN GUI** (community, 2.6) or OpenVPN Connect | Put the file in `C:\Users\<name>\OpenVPN\config\` |
| macOS | Tunnelblick or OpenVPN Connect | |

Install the apps **while the internet works**. During a disruption the app stores may be unreachable.

## 3.2 Import

Send the `.ovpn` file through a private channel (Signal, or WhatsApp with disappearing messages). On the
phone: open the file with the OpenVPN app → *Import* → *Connect*. No username or password is asked.

**One profile per device.** Two devices on the same profile kick each other off. The file is the login, so
treat it like a password, and revoke it if a phone is lost (Part 5).

## 3.3 Phone settings worth changing

- **Android, battery:** Settings → Apps → the OpenVPN app → Battery → **Unrestricted**. Otherwise Android
  stops the tunnel in the background.
- **Android, always-on:** Settings → Network → VPN → gear icon → **Always-on VPN**, so it reconnects after
  a network change.
- **Iranian apps (banking, Snapp, Digikala):** with OpenVPN all traffic leaves through Helsinki, and many
  Iranian services refuse foreign IPs. In **OpenVPN for Android**: edit the profile → *Allowed Apps* →
  "VPN is used for all apps but exclude selected" → tick the Iranian apps. They then bypass the VPN.
  (PasarGuard blocks Iranian destinations on the server. OpenVPN doesn't, so this is done on the phone.)
- **OpenVPN Connect:** Settings → **Seamless Tunnel** on. Leave "Connection timeout" on its default.

## 3.4 Test before you send profiles

1. Import `u01.ovpn` on your own PC or phone and connect.
2. `https://icanhazip.com` must show `37.27.186.109`.
3. `https://test-ipv6.com` must show the server's IPv6 or no IPv6, never your own provider's IPv6.
4. Force the TCP path once: copy the file, delete all `remote ... udp` lines, connect again.
5. Then have someone in Iran test on **mobile data and on home internet**, per operator.

---

# Part 4: Tuning for Iran

The app's log shows which `remote` line it used (look for `Peer Connection Initiated with ...` or
`link remote:`). Ask each tester for that line, with operator and time of day.

## 4.1 Put the working entry first

Reorder the `remote` lines so the entry that works on that person's operator comes first. That removes the
5-second waits.

- **One person:** edit the `remote` lines in their `.ovpn` file by hand.
- **Everyone:** set the order in `openvpn.env` with `CLIENT_REMOTES`, entries separated by `;`:
  ```
  CLIENT_REMOTES="2a01:4f9:c012:c177::1 443 udp; 37.27.186.109 443 udp; 37.27.186.109 8080 tcp"
  ```
  Then:
  ```bash
  cd /root/openvpn && bash install-openvpn.sh
  ovpn-user export --all        # rewrites every .ovpn file
  ```
  and send out the new files. Only the entries you list are in the profile, so keep at least one UDP and
  one TCP entry.

## 4.2 If nothing connects on one operator

Work through these in order and test after each:

1. **IPv6 first** (mobile data only): move the `remote 2a01:4f9:c012:c177::1 ...` lines to the top.
2. **TCP only:** delete the `udp` lines. Some operators throttle all unknown UDP.
3. **Other ports:** add ports to `UDP_EXTRA_PORTS` in `openvpn.env` (e.g. `"443 4500 2408 51820"`), run the
   installer again, open them in the Hetzner firewall, then `ovpn-user export --all`.
4. **Smaller packets:** change `mssfix 1300` to `mssfix 1200` in the profile. If that fixes stalls
   (connects, but pages hang), set `MSSFIX="1200"` in `openvpn.env`, run the installer again, then
   `ovpn-user export --all`.
5. **Through the Iranian bridge** (main howto, Part B): relay the TCP port through the bridge and connect to
   the Iranian IP. On the bridge add to the GOST command: `-L tcp://:8080/37.27.186.109:8080`, open port
   8080 there, and put `remote <IRAN_IP> 8080 tcp` first in the profile.
6. If it still fails, that operator blocks OpenVPN by protocol right now. Use the PasarGuard entries there
   and try OpenVPN again another day.

## 4.3 If it connects but is slow

- Compare UDP and TCP on the same network. On lossy mobile links the TCP entry is sometimes faster,
  because BBR recovers from loss better than the apps inside the UDP tunnel do.
- Compare IPv4 and IPv6.
- On the server, watch live traffic per client: `ovpn-user status`.
- Speed drops at certain hours for every entry: the operator is throttling the server's IP. Only another
  path helps (IPv6, the bridge, or the PasarGuard CDN entry).

---

# Part 5: Managing users

Users are managed with **`ovpn-user`** (the installed copy of `ovpn-user.sh`), as root on Helsinki.

| Task | Command |
|---|---|
| New profile | `ovpn-user add u02` → `/root/ovpn-clients/u02.ovpn` |
| Several at once | `ovpn-user add u02 u03 u04` |
| List profiles and their files | `ovpn-user list` |
| Write a profile file again | `ovpn-user export u02` |
| Write all profile files again (after changing settings) | `ovpn-user export --all` |
| Remove a user | `ovpn-user revoke u02` (restarts OpenVPN, everyone else reconnects within seconds) |
| Who is connected, and how much traffic | `ovpn-user status` |
| All commands | `ovpn-user help` |

A revoked name can't be used again. Pick a new name for a replacement profile.

**Server commands**

| Task | Command |
|---|---|
| Logs | `journalctl -u openvpn-server@udp -f` (or `@tcp`) |
| Restart | `systemctl restart openvpn-server@udp openvpn-server@tcp` |
| Re-apply firewall rules | `systemctl restart ovpn-firewall` |
| Apply changed settings | `cd /root/openvpn && bash install-openvpn.sh` |
| Remove OpenVPN, keep users | `cd /root/openvpn && bash uninstall-openvpn.sh` (Part 1.5) |

Names: letters, digits, `-` and `_` only, at most 32 characters. Use neutral names (`u01`, `u02`), **no real names**.

**Backup:** copy `/etc/openvpn` off the server once after the install. It holds the CA. Without it you
can't revoke or add users after a server rebuild, and every profile has to be made again.

**No data limits:** OpenVPN has no per-user quota or expiry like the PasarGuard panel. Give profiles only to
people you trust, and tell them **no torrents** (Hetzner forwards copyright complaints).

---

# Part 6: Troubleshooting

| Problem | Check |
|---|---|
| Installer stops with "port … is used by another program" | Something else listens there. Change the port in `openvpn.env` |
| Installer stops with a message about a setting | The value in `openvpn.env` is invalid. The message names the setting |
| `bad interpreter` or `$'\r': command not found` | Windows line endings: `sed -i 's/\r$//' *.sh` |
| Installer says "ovpn-user.sh must be in the same folder" | Copy all four files into one folder (Part 1.2) |
| Installer stopped half-way | Read the last lines of `/var/log/install-openvpn.log`, fix the cause, run it again. It keeps what already exists |
| `ovpn-user` says "/etc/openvpn/ovpn.env not found" | The installer hasn't finished. Run it again |
| Service not active | `journalctl -u openvpn-server@udp -n 30 --no-pager`. Usually a typo in the config or a missing file in `/etc/openvpn/server/` |
| App hangs on "Waiting for server" for every entry, also from Germany | Hetzner Cloud Firewall: UDP 1194/443/4500 and TCP 8080 open? `ufw status` shows `1194/udp` and `8080/tcp`? |
| Port 1194 works, 443 and 4500 don't | The redirect rule is missing: `systemctl restart ovpn-firewall`, then `iptables -t nat -S PREROUTING` must show a `REDIRECT` line |
| Connects, but no internet | `sysctl net.ipv4.ip_forward` must be 1. `iptables -t nat -S POSTROUTING` must show `MASQUERADE` for `10.8.0.0/24`. Run `systemctl restart ovpn-firewall` |
| Worked, then no internet after a Docker or PasarGuard update | Docker rewrote its firewall rules: `systemctl restart ovpn-firewall` |
| Connects, small pages load, large ones hang | Packet size: `mssfix 1200` (4.2, step 4) |
| Log: `TLS Error: TLS key negotiation failed` | Packets are dropped on the way (blocked port, or a firewall). Try the next entry |
| Log: `tls-crypt unwrap error` / `packet authentication failed` | The profile has an old `tls-crypt` key: run `ovpn-user export <name>` and import the new file |
| Log: `VERIFY ERROR … CRL has expired` | `cd /etc/openvpn/easy-rsa && EASYRSA_BATCH=1 EASYRSA_CRL_DAYS=3650 ./easyrsa gen-crl && cp pki/crl.pem /etc/openvpn/server/` |
| Disconnects every minute | Two devices use the same profile. Make one per device |
| Server's own IPv6 stopped working after the install | `sysctl net.ipv6.conf.eth0.accept_ra` must be 2, then `netplan apply` |
| The Reality or CDN entries stopped working | OpenVPN doesn't touch them. Check `ss -ltnp \| grep -E ':(443\|2053) '` and `pg-node logs` |
| Iranian apps refuse to work while connected | Exclude them from the VPN in the app (3.3) |

---

## 7. What was checked

| Item | Status |
|---|---|
| `install-openvpn.sh`, `ovpn-user.sh`, `uninstall-openvpn.sh`, `openvpn.env` | Syntax-checked with `bash -n`. The settings validation and the generated `remote` lines were tested locally, with the shipped settings and with wrong values. **Not run on the server**: package install, certificates, services and firewall rules are untested |
| OpenVPN options (`tls-crypt`, `data-ciphers`, `proto udp6`, `server-ipv6`, `redirect-gateway … ipv6`, `mssfix`, `float`, `server-poll-timeout`) | Standard OpenVPN 2.5/2.6 options, written from knowledge of the manual, not re-read against it |
| Easy-RSA commands and environment variables | Easy-RSA 3 syntax. The exact version on your server was not checked |
| `openvpn-server@<name>` service reading `/etc/openvpn/server/<name>.conf` | Standard on Ubuntu's `openvpn` package |
| Docker setting the forwarding policy to drop | Known Docker behaviour, the reason for the inserted rules |
| Which ports and protocols get through in Iran | **Not known in advance.** It differs by operator and changes over time. The profile's fallback order is a starting point, to be adjusted from real tests (Part 4) |
| App menu names (Part 3) | From memory. Wording may differ between app versions |
