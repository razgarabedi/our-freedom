# HOWTO: AmneziaWG on the Helsinki server, next to PasarGuard

AmneziaWG is WireGuard with its recognisable packet shape disguised. It is a real VPN: **all** traffic of the
device goes through it, including UDP, which is what games such as Battle.net need. It runs on the same server
(`37.27.186.109`, IPv6 `2a01:4f9:c012:c177::1`, Ubuntu 24.04) and doesn't touch PasarGuard: it only uses
one UDP port, and Reality keeps TCP 443.

Every user gets **two config files**: one that connects over **IPv4** and one over **IPv6**. Inside the tunnel
both carry IPv4 and IPv6 traffic.

- **Fast:** run `install-amneziawg.sh` (Part 1).
- **By hand:** Part 2 shows what the installer does.

> **Status:** the install commands, paths and parameter rules were checked on 2026-12-09 against the official
> AmneziaWG documentation and repositories. The scripts passed a syntax check and local tests of the settings
> validation, the parameter generator and the generated configs. **Nothing has been run on your server yet.**
> Section 7 lists what is and isn't checked.

---

## 0. Overview

### What to expect

- **Reality stays your main entry.** It is the one thing confirmed to work for you. AmneziaWG is the fast,
  full-tunnel addition for games and for apps that don't cope with a proxy.
- **The IPv6 config is the one more likely to work well.** Measurements from November 2026 show Iranian ISPs
  throttling connections to Hetzner's IPv4 ranges after a few packets, whatever the protocol. Your own
  Reality entry only became fast over IPv6. Expect the same here: try `<name>-v6.conf` first on any network
  that has IPv6 (mobile data usually does), and `<name>-v4.conf` where it doesn't.
- **Nobody has measured AmneziaWG in Iran recently.** There are single user reports that it works, and
  reports that plain WireGuard is blocked. Whether UDP gets through differs by operator. Test before you rely on it.
- **A home line without IPv6** (common on Iranian fixed lines) leaves only the IPv4 config. If that is
  throttled, the fix is a server outside Hetzner, not another protocol.

### Ports

| Port | Protocol | Used by |
|---|---|---|
| 22, 80, 443, 2053, 2083, 8443, 8000 | **TCP** | SSH, Let's Encrypt, PasarGuard (unchanged) |
| 1194, 443, 4500 | UDP | OpenVPN, if it is still installed |
| **8443** | **UDP** | AmneziaWG (IPv4 and IPv6) |

UDP 8443 and TCP 8443 are different ports, so the second Reality inbound on TCP 8443 is not affected.

### How it is built

```
PC / phone ──UDP 8443 over IPv4──┐
                                 ├─► awg0 (10.66.66.0/24 + fd42:66:66::/64) ──► NAT ──► Internet
PC / phone ──UDP 8443 over IPv6──┘
```

### What makes it different from WireGuard

| Setting | What it does |
|---|---|
| `Jc`, `Jmin`, `Jmax` | Sends a few random "junk" packets before the handshake |
| `S1`, `S2` | Adds random padding to the two handshake packets, so their size isn't the WireGuard size |
| `S3`, `S4` (version 2.0) | Pads the cookie packet and **every data packet** |
| `H1`–`H4` | Replaces the four fixed packet-type numbers WireGuard uses |

The installer generates random values once. **Server and every client config must use the same values**, which
is why you can't mix these configs with a normal WireGuard app.

---

# Part 1: Install with the script

Four files in this folder belong together:

| File | What it is |
|---|---|
| `amneziawg.env` | All settings |
| `install-amneziawg.sh` | The installer. Reads `amneziawg.env` |
| `awg-user.sh` | Creates and manages users. Installed on the server as the command `awg-user` |
| `uninstall-amneziawg.sh` | Removes AmneziaWG again (Part 1.4) |

## 1.1 Settings: `amneziawg.env`

The defaults fit this server. The values you might change:

| Setting | Default | Meaning |
|---|---|---|
| `PUBLIC_IP4`, `PUBLIC_IP6` | empty | Server addresses in the configs. Empty = detected. `PUBLIC_IP6="none"` = no IPv6 configs |
| `LISTEN_PORT` | `8443` | UDP port, for IPv4 and IPv6 |
| `EXTRA_PORTS` | empty | Extra UDP ports forwarded to `LISTEN_PORT` |
| `AWG_PROFILE` | `2` | `2` = with `S3`/`S4` (needs current apps). `1` = classic values only |
| `MTU` | `1280` | Packet size in the tunnel. 1280 is the safe value for mobile networks and IPv6 |
| `CLIENT_DNS` | `1.1.1.1, 2606:4700:4700::1111` | DNS while connected |
| `TUNNEL_NET4`, `TUNNEL_NET6` | `10.66.66`, `fd42:66:66::` | Tunnel networks |
| `CLIENT_DIR` | `/root/awg-clients` | Where config files and QR codes are written |

## 1.2 Install

1. **Hetzner Cloud Firewall** (only if one is attached): add an inbound rule for **UDP 8443**, sources
   `0.0.0.0/0` and `::/0`.

2. Copy the files to the server (PowerShell on your PC, in this folder):
   ```powershell
   ssh root@37.27.186.109 "mkdir -p /root/amneziawg"
   scp .\amneziawg.env .\install-amneziawg.sh .\awg-user.sh .\uninstall-amneziawg.sh root@37.27.186.109:/root/amneziawg/
   ```

3. Run the installer as root. `-c` creates a user (optional, can be repeated):
   ```bash
   ssh root@37.27.186.109
   cd /root/amneziawg
   sed -i 's/\r$//' *.sh        # removes Windows line endings, harmless if there are none
   bash install-amneziawg.sh -c pc1
   ```
   The first run takes **5–10 minutes**, because the kernel module is compiled on the server. Everything it
   prints is also in `/var/log/install-amneziawg.log`.

   If it stops with *"No kernel headers for the running kernel"*, the server has a kernel update waiting:
   ```bash
   apt -y full-upgrade && reboot
   ```
   Log in again and run the installer again.

4. Download the configs to your PC:
   ```powershell
   scp "root@37.27.186.109:/root/awg-clients/pc1-*.conf" .
   ```
   You get `pc1-v4.conf` and `pc1-v6.conf`.

5. Import them (Part 3), test, then make one user per device:
   ```bash
   awg-user add phone1 phone2
   ```

## 1.3 Installer options

| Command | What it does |
|---|---|
| `bash install-amneziawg.sh` | Install, or apply changed settings |
| `bash install-amneziawg.sh -c pc1 -c phone1` | Install and create users |
| `bash install-amneziawg.sh --env /path/file.env` | Use another settings file |
| `bash install-amneziawg.sh --new-params` | Generate new obfuscation values (see below) |
| `bash install-amneziawg.sh --help` | Show the options |

**Before it changes anything**, the installer checks the settings and stops if the UDP port is used by
another program or by OpenVPN.

**Changing settings later:** edit `amneziawg.env`, run the installer again. It rewrites every user's config
files. If you changed the port, the addresses, the MTU or the DNS, send out the new files. Keys and users are kept.

**`--new-params`:** makes new random obfuscation values. Use it if a network seems to have learned to
recognise the current ones, or after changing `AWG_PROFILE`. Every config you handed out stops working until
people import the new files, so plan for that.

**What the installer changes on the server**

| What | Where |
|---|---|
| Packages | `amneziawg` from `ppa:amnezia/ppa` (kernel module + tools), kernel headers, `qrencode`, `iptables` |
| Package sources | Enables source repositories (`deb-src`), which the module package asks for. Backup: `*.bak-amneziawg` |
| Settings in use | `/etc/amnezia/amneziawg/awg.env` |
| Obfuscation values | `/etc/amnezia/amneziawg/params.env` |
| Keys and users | `/etc/amnezia/amneziawg/server.key`, `clients/<name>/` |
| Server config | `/etc/amnezia/amneziawg/awg0.conf` (rebuilt by `awg-user`, don't edit) |
| Firewall rules | `/etc/amnezia/amneziawg/awg-firewall.sh`, run when the tunnel starts and stops |
| Service | `awg-quick@awg0` |
| Kernel settings | `/etc/sysctl.d/99-amneziawg.conf` |
| Firewall | `ufw allow 8443/udp` |
| User command | `/usr/local/bin/awg-user` |
| Client configs | `/root/awg-clients/` |

## 1.4 Remove AmneziaWG: `uninstall-amneziawg.sh`

| Command | What it does |
|---|---|
| `bash uninstall-amneziawg.sh` | Stops AmneziaWG, removes the service, firewall rules, ufw port, kernel settings file and `awg-user`. **Keeps** keys, users and configs |
| `bash uninstall-amneziawg.sh --purge` | Also **deletes** keys, users, configs, the log, the packages and the package source. Writes a backup archive to `/root` first |
| `--purge --no-backup` | The same, without the backup |
| add `--yes` | Don't ask for confirmation |

Without `--purge` it is reversible: run the installer again and the configs people already have work again.
With `--purge` they stop working for good. PasarGuard and OpenVPN are not touched.

---

# Part 2: Install by hand (what the installer does)

All commands as root. Values are the defaults from `amneziawg.env`.

## 2.1 Packages

```bash
apt update
apt -y install software-properties-common python3-launchpadlib gnupg2 iptables qrencode \
    linux-headers-$(uname -r) linux-headers-generic

# The module package wants source repositories enabled (Ubuntu 24.04 format):
sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources

add-apt-repository -y ppa:amnezia/ppa
apt update
apt -y install amneziawg

modprobe amneziawg && awg --version      # both must work
```
`linux-headers-generic` keeps the headers in step with kernel updates, so the module is rebuilt after each one.

## 2.2 Keys

```bash
mkdir -p /etc/amnezia/amneziawg && cd /etc/amnezia/amneziawg
umask 077
awg genkey > server.key
awg pubkey < server.key > server.pub
```

## 2.3 Obfuscation values

Pick random values inside these limits (the installer does this for you):

| Value | Limits | Installer picks |
|---|---|---|
| `Jc` | 1–128 | 4–10 |
| `Jmin`, `Jmax` | `Jmin` < `Jmax` ≤ 1280 | `Jmin` 40–89, `Jmax` = `Jmin` + 50–250 |
| `S1`, `S2` | `S1` ≤ 1132, `S2` ≤ 1188, `S1` + 56 ≠ `S2` | 15–150 each |
| `S3` | not `S2` + 28 | 8–55 |
| `S4` | not 16 | 4–27 |
| `H1`–`H4` | four different numbers, 5–2147483647 | random |

## 2.4 Server config

`/etc/amnezia/amneziawg/awg0.conf`:
```ini
[Interface]
PrivateKey = <contents of server.key>
Address = 10.66.66.1/24, fd42:66:66::1/64
ListenPort = 8443
MTU = 1280
Jc = 6
Jmin = 55
Jmax = 210
S1 = 72
S2 = 41
S3 = 23
S4 = 9
H1 = 1137768141
H2 = 591065581
H3 = 1213448404
H4 = 690041694
PostUp = /etc/amnezia/amneziawg/awg-firewall.sh start
PostDown = /etc/amnezia/amneziawg/awg-firewall.sh stop

[Peer]
# pc1
PublicKey = <the user's public key>
PresharedKey = <the user's preshared key>
AllowedIPs = 10.66.66.2/32, fd42:66:66::2/128
```
The listening port accepts IPv4 and IPv6 without any extra setting. One `[Peer]` block per user.

## 2.5 Kernel settings, firewall, start

```bash
NIC=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
cat > /etc/sysctl.d/99-amneziawg.conf <<EOF
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.$NIC.accept_ra=2
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
sysctl --system
ufw allow 8443/udp
```

`awg-firewall.sh` adds the NAT and forwarding rules for `10.66.66.0/24` and `fd42:66:66::/64` (inserted at the
top, because Docker sets the forwarding policy to "drop"). It is the same script as OpenVPN's
`ovpn-firewall.sh` in `howto-openvpn.md` step 2.6, with these two networks. The installer writes it for you.

```bash
systemctl enable --now awg-quick@awg0
awg show awg0            # shows the port and the peers
```

## 2.6 A user

```bash
umask 077
awg genkey > pc1.key
awg pubkey < pc1.key > pc1.pub
awg genpsk > pc1.psk
```
Add the `[Peer]` block to `awg0.conf` (2.4) and apply it without disconnecting anyone:
```bash
awg syncconf awg0 <(awg-quick strip awg0)
```

Client config `pc1-v6.conf`. The **same obfuscation lines** as the server:
```ini
[Interface]
PrivateKey = <contents of pc1.key>
Address = 10.66.66.2/32, fd42:66:66::2/128
DNS = 1.1.1.1, 2606:4700:4700::1111
MTU = 1280
Jc = 6
Jmin = 55
Jmax = 210
S1 = 72
S2 = 41
S3 = 23
S4 = 9
H1 = 1137768141
H2 = 591065581
H3 = 1213448404
H4 = 690041694

[Peer]
PublicKey = <contents of server.pub>
PresharedKey = <contents of pc1.psk>
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = [2a01:4f9:c012:c177::1]:8443
PersistentKeepalive = 25
```
`pc1-v4.conf` is identical except for `Endpoint = 37.27.186.109:8443`.

`awg-user add pc1` does all of 2.6 in one command.

---

# Part 3: Client devices

## 3.1 Apps

| Platform | App | Needs at least (for `AWG_PROFILE="2"`) |
|---|---|---|
| Windows | **AmneziaWG** (GitHub: `amnezia-vpn/amneziawg-windows-client`) | 2.0.0 |
| Android | **AmneziaWG** (Google Play / GitHub) | 2.0.0 |
| iOS, macOS | **AmneziaWG** (App Store) | a current version; the minimum for 2.0 is not documented |
| All | **Amnezia VPN** (the full app) | 4.8.12.7 |

An older app shows an error such as *"Invalid key: s3"* or simply never connects. Update the app, or switch
the server to `AWG_PROFILE="1"` (Part 1.3, `--new-params`).

The normal **WireGuard** app does not work with these configs.

Install the apps **while the internet works**.

## 3.2 Import

- **Windows / macOS:** AmneziaWG → *Import tunnel(s) from file* → choose `pc1-v6.conf` and `pc1-v4.conf` →
  *Activate* one of them.
- **Phone:** on the server run `awg-user qr phone1 v6`, and scan the QR code in the app (*+ → Scan from QR
  code*). Do it again with `v4`. Or send the `.conf` file through Signal and import it from a file.
  The folder also holds the QR codes as pictures (`phone1-v6.png`).

**Only activate one of the two at a time.** They are the same user, so both together fight each other.

**One user per device.** The file is the login. Treat it like a password and remove the user if a device
is lost (Part 4).

## 3.3 Which config to use

| Network | Try first | Then |
|---|---|---|
| Mobile data (MCI, Irancell) | `-v6` | `-v4` |
| Home internet with IPv6 | `-v6` | `-v4` |
| Home internet without IPv6 | `-v4` (the `-v6` one can't connect) | |

To see whether a network has IPv6: open `https://test-ipv6.com` with the VPN off.

Connected means: the app shows a recent *"Latest handshake"* and the received-data counter goes up. If the
handshake never appears, that path is blocked or the app is too old.

## 3.4 Battle.net and games on Windows

- Activate the tunnel **before** starting the Battle.net launcher, and keep the Reality client (v2rayN,
  Hiddify) **off** while it is on. Two tunnels at once break each other.
- All traffic of the PC goes through Helsinki, including game UDP. Nothing more to set up.
- Expect a ping of roughly 100–200 ms from Iran to European game servers through Helsinki. Choose the
  **Europe** region in Battle.net.
- Logging in from a new country can make Blizzard ask for an extra confirmation (e-mail code or
  authenticator). That is their account protection, not a fault of the VPN.
- If the launcher logs in but the game drops: stay on one config for the whole session, and compare `-v6`
  with `-v4`.
- Iranian sites and banking apps may refuse to work while connected, because they see a foreign address.
  Switch the tunnel off for those.

## 3.5 Test before you send configs

1. Import `pc1-v4.conf` on your own PC in Germany and activate it.
2. `https://icanhazip.com` must show `37.27.186.109`.
3. `https://test-ipv6.com` must show the server's IPv6 `2a01:4f9:c012:c177::1`, not your provider's.
4. On the server: `awg-user status` must show `pc1` as seen a few seconds ago.
5. Then have someone in Iran test both files on mobile data and on home internet.

---

# Part 4: Managing users

As root on Helsinki:

| Task | Command |
|---|---|
| New user | `awg-user add pc1` → `pc1-v4.conf`, `pc1-v6.conf` (+ `.png` QR codes) |
| Several at once | `awg-user add phone1 phone2 pc2` |
| Show a QR code | `awg-user qr phone1 v6` (or `v4`) |
| List users and their tunnel addresses | `awg-user list` |
| Write a user's files again | `awg-user export pc1` |
| Write all files again | `awg-user export --all` |
| Remove a user | `awg-user revoke pc1` (nobody else is disconnected) |
| Who is connected, and how much traffic | `awg-user status` |
| All commands | `awg-user help` |

Names: letters, digits, `-` and `_`, at most 12 characters. Use neutral names, **no real names**.

**Server commands**

| Task | Command |
|---|---|
| Status | `systemctl status awg-quick@awg0`, `awg show awg0` |
| Restart | `systemctl restart awg-quick@awg0` |
| Logs | `journalctl -u awg-quick@awg0 -n 50 --no-pager` |
| Apply changed settings | `cd /root/amneziawg && bash install-amneziawg.sh` |
| Remove, keep users | `bash uninstall-amneziawg.sh` |

**Backup:** copy `/etc/amnezia/amneziawg` off the server once. It holds the server key, the obfuscation
values and all users.

**No data limits:** like OpenVPN, there is no per-user quota or expiry and nothing blocks torrents. Give
configs only to people you trust.

---

# Part 5: Tuning for Iran

Work through these in order when a config doesn't connect or is slow. Test after each step.

1. **Other address family.** Switch between `-v6` and `-v4`. This is the step most likely to help.
2. **Other port.** UDP ports are treated differently per operator. Add ports in `amneziawg.env`, e.g.
   `EXTRA_PORTS="443 4500"` (only if OpenVPN is removed or doesn't use them), run the installer, open them
   in the Hetzner firewall. Then change the port in the client's `Endpoint` line by hand to test, or change
   `LISTEN_PORT` to move everyone.
3. **New obfuscation values.** `bash install-amneziawg.sh --new-params`, then send out the new files.
4. **Smaller packets.** Only if it connects but large pages or downloads hang: MTU 1280 is already the
   minimum, so look at the path instead (step 1).
5. **Signature packets (advanced, client side only).** AmneziaWG can send up to five made-up packets before
   the handshake (`I1`–`I5` lines in the client config) to imitate another protocol such as QUIC. The
   official documentation gives the syntax but warns not to copy its example. The installer doesn't set
   them. Look at the current Amnezia documentation if steps 1–3 don't help.
6. **Still nothing on any network:** that operator blocks or throttles this path right now. Use Reality
   there. If the IPv4 path is the only one available and it is throttled, a second server at a provider
   other than Hetzner or OVH is the fix: copy the same four files there and run the installer.

---

# Part 6: Troubleshooting

| Problem | Check |
|---|---|
| Installer: "No kernel headers for the running kernel" | `apt -y full-upgrade && reboot`, then run it again |
| Installer: "The amneziawg kernel module does not load" | `dkms status` shows whether the build failed. Usually a pending kernel update: reboot and run again |
| Installer: "AmneziaWG did not start" and the log mentions `S3`/`S4` | The installed module is older than 2.0. Set `AWG_PROFILE="1"`, run with `--new-params` |
| Installer: "UDP port … is used by OpenVPN" | Choose another `LISTEN_PORT`, or remove OpenVPN first (`uninstall-openvpn.sh`) |
| `bad interpreter` or `$'\r': command not found` | Windows line endings: `sed -i 's/\r$//' *.sh` |
| App: "Invalid key: s3" or the config won't import | The app is older than 2.0. Update it |
| App shows no handshake, also from Germany | Hetzner Cloud Firewall: UDP 8443 open for `0.0.0.0/0` and `::/0`? `ufw status` shows `8443/udp`? `awg show awg0` shows the user? |
| No handshake from Iran only | That path is blocked. Try the other file (`-v4` / `-v6`), then Part 5 |
| Handshake works, but no internet | `sysctl net.ipv4.ip_forward` must be 1. `iptables -t nat -S POSTROUTING` must show `MASQUERADE` for `10.66.66.0/24`. `systemctl restart awg-quick@awg0` re-adds the rules |
| Worked, then no internet after a Docker or PasarGuard update | Docker rewrote its firewall rules: `systemctl restart awg-quick@awg0` |
| Stopped working after a server reboot | A kernel update without matching headers: `apt -y install linux-headers-$(uname -r)`, then `dkms autoinstall` and `systemctl restart awg-quick@awg0` |
| Both configs active, connection flaps | Use only one of `-v4` / `-v6` at a time |
| Two devices kick each other off | They share a user. Make one per device |
| Server's own IPv6 stopped working after the install | `sysctl net.ipv6.conf.eth0.accept_ra` must be 2, then `netplan apply` |
| Reality or CDN entries stopped working | AmneziaWG doesn't touch them. Check `ss -ltnp \| grep -E ':(443\|2053) '` and `pg-node logs` |

---

## 7. What was checked

| Item | Status |
|---|---|
| Install commands (`ppa:amnezia/ppa`, package `amneziawg`, kernel headers, helper packages) | From the official kernel-module README, read 2026-12-09 |
| Enabling source repositories on Ubuntu 24.04 | The README only describes the older `sources.list` format. The `ubuntu.sources` edit is the Ubuntu 24.04 equivalent, **not confirmed by the AmneziaWG pages** |
| Config path `/etc/amnezia/amneziawg/awg0.conf`, service `awg-quick@awg0`, `awg genkey`/`pubkey`/`syncconf` | Confirmed by a community installer's documentation. `awg genpsk`, `awg show … dump` and `awg-quick strip` are assumed from WireGuard, which AmneziaWG is a fork of. The scripts fall back to a restart if `syncconf` fails |
| Parameter limits (Part 2.3) | From the official README (`Jc`, `Jmin`, `Jmax`, `S1`, `S2`, `H1`–`H4`) and a community installer's documentation (`S3`, `S4`) |
| Whether the PPA's module accepts the 2.0 values (`S3`, `S4`) | **Not confirmed.** The installer detects a failed start and tells you to switch to profile 1 |
| App minimum versions | From a community installer's documentation, not from Amnezia itself |
| `install-amneziawg.sh`, `awg-user.sh`, `uninstall-amneziawg.sh` | Syntax-checked. Tested locally with stand-in commands: settings validation, 200 generated parameter sets against the limits, creating and removing users, the generated server and client configs. **Not run on the server**: package install, module build, service start and firewall rules are untested |
| Whether AmneziaWG gets through in Iran, on which port and address family | **Not known.** No recent measurement exists. Part 5 is the procedure to find out |
