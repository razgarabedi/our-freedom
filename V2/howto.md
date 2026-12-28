# HOWTO V2: a PasarGuard VPN for family in Iran that is hard to block

This version replaces `../howto.md` (Parts A–D) and `../setup-pasarguard-mode.sh`. It is built on what we
learned from a commercial subscription that works well in Iran (inspected 2026-12-20, see section 1).

There are two setups, and one script for both:

- **Setup A, outside server only.** One server abroad, nothing in Iran. This is your case.
- **Setup B, outside server + Iranian bridge.** Setup A plus a small VPS inside Iran that relays to it.

| File in this folder | What it is |
|---|---|
| `setup-v2.sh` | The install script. Run it on the outside server (role 1) and, for setup B, on the Iranian VPS (role 2) |
| `script-options.md` | All options, steps and questions of the script, and what each one really does |
| `iran-nettest.cmd` | For a Windows PC **in Iran**, VPN off: tests which foreign providers get through at full speed (section 9) |
| `core-config-outside-only.json` | Example Xray core config for setup A (only needed if you configure by hand) |
| `core-config-with-bridge.json` | Example Xray core config for setup B (same, plus the bridge inbound) |

Checked on 2026-12-20 against the PasarGuard panel and scripts source, the Xray-core source and the Xray
docs. The outside role has run to the end on a real server since. The bridge role has not run on a real
VPS yet. Updated on 2026-12-27 with what we learned from two blocked servers (next box, section 9).
Section 10 lists what was checked and what was not.

> **Phones connect but nothing loads?** Go to "Connected, but no data" in section 9.
>
> **Cloudflare slowed down, everything too slow?** Reality through a front server, section 7b.
>
> **Is the server IP really hidden?** Only if direct Reality **and** No-TLS are off. Check with
> `grep ^OPT_ /etc/pasarguard-v2.env`. Switch both off with `bash /root/setup-v2.sh --hide`.

---

## 1. What we learned, and what changed

The working subscription does not rely on one road. It gives every phone five roads over three different
networks and lets the app pick one that works:

| Road in that subscription | What it really is |
|---|---|
| XHTTP to a Fastly address, showing `www.python.org` | A second CDN (Fastly). The provider's own name is hidden inside the encryption (domain fronting) |
| XHTTP to `216.24.57.1` / `.9` on port 443 | Cloudflare, reached through an address range that is not Cloudflare's own (it belongs to Render), so it is throttled less |
| WebSocket to their own name on port 2083 | Plain Cloudflare, the same as our old setup |
| Reality on an Iranian IP, showing `www.aparat.com` | An Iranian VPS that relays abroad. Iranian IP plus Iranian site name looks fully domestic |
| VLESS on port 22 without TLS | VLESS Encryption wrapped in a fake HTTP request. Works when TLS itself is disturbed |

Their subscription server is inside Iran too, and the configs carry routing rules (Iranian sites direct,
QUIC blocked).

Our old setup had one road family: Cloudflare only, one domain for everything, on ports 2053/2083. One
block of the domain name, or throttling of Cloudflare, took out everything. V2 changes this:

| Old | V2 |
|---|---|
| XHTTP on port 2083 | XHTTP on **port 443** (least suspicious, least throttled). WS stays on 2053 for old apps |
| One domain for VPN, subscription and panel | CDN name and subscription name can be in **different domains** |
| Cloudflare IPs as DNS returns them | Script tests **extra Cloudflare addresses** and adds the working ones |
| Cloudflare only | Optional **Fastly** road that shows a harmless name instead of yours |
| Every connection shows the CDN name | Optional **ECH** entries: through Cloudflare, but the name is encrypted too (section 6) |
| Reality on 443 and 8443 in "Full speed" mode | Optional Reality on 8443 only (443 belongs to the CDN road now) |
| No road without TLS | Optional **No-TLS** road (VLESS Encryption + fake HTTP) |
| Bridge: GOST relay, target `www.microsoft.com` | Bridge: HAProxy relay, **Iranian site** as Reality target, subscription relayed too |
| Each person sets "Iran direct" in the app | **Routing rules inside the subscription** for v2rayNG and v2rayN |
| Dashboard steps by hand | Script does them through the **panel API**, with a manual fallback |

One thing we cannot copy with stock PasarGuard: their subscription puts all roads into **one** config with an
automatic balancer. PasarGuard creates one entry per road. The apps can still pick automatically (section 6).

### What happened to our own servers

| Server | Road that showed its IP | What happened |
|---|---|---|
| First server (Helsinki, old howto) | Reality on 443 and 8443 | No answer from Iran after about two weeks |
| Second server (V2, installed 2026-12-20) | No-TLS on port 8080 | Blocked from Iran after about one week |

On both, every phone contacted the server IP directly, and the IP was in every subscription. That is the most
likely reason, but not proven: both servers also used the same domain and the same provider. That the No-TLS
data is encrypted does not help against this: the IP gets blocked, not the content.

Two separate things can be blocked, and they need different answers:

| | The **IP** is blocked | The **domain name** is blocked |
|---|---|---|
| What you see | Ping to the server IP fails. Reality and No-TLS are dead | The CDN name still answers a ping, the app says "connected", but no data flows |
| Who still works | All CDN entries (Cloudflare reaches the server from outside Iran) | ECH, Fastly and bridge entries (they do not show your CDN name) |
| Does a new server help? | Not needed for the CDN entries | **No** |
| What helps | Leave the IP alone, keep only roads that hide it | ECH entries, Fastly road, a new domain, or a bridge |

There is a third case: **Cloudflare as a whole is slowed down.** Then the ping is fine but no page loads, for
every entry through Cloudflare. See "Connected, but no data" in section 9.

---

## 2. Which setup, and which roads

### Setup A or B?

| | A: outside only | B: outside + Iranian bridge |
|---|---|---|
| Servers | 1 abroad | 1 abroad + 1 small VPS in Iran |
| Filtered internet (normal state) | Works | Works, usually faster on mobile data |
| Heavy throttling of foreign traffic | Works, can be slow | Works well |
| Full shutdown (only Iranian IPs reachable) | **Does not work** | Works, if that datacenter keeps its international link |
| Who can set it up | You, from abroad | Someone in Iran must rent the VPS under their own identity |
| Risk | None in Iran | Legal risk for the person who rents the VPS |
| Cost | Server abroad | Plus the Iranian VPS and its (expensive) international traffic |

Start with A. You can run the script again later and switch to B. Nothing is lost.

### Which roads?

| Situation | What to use |
|---|---|
| Filtered internet, server must not get blocked | Cloudflare roads. Always set up. They hide the server IP |
| Cloudflare is slow or throttled on mobile data | Extra Cloudflare addresses first, then the Fastly road |
| Phones connect, but no data flows | ECH entries first. See "Connected, but no data" in section 9 |
| Your domain name gets blocked (SNI filter) | ECH entries, then the Fastly road (your name is not visible in both). Or a new domain for the CDN name, which can be blocked again |
| TLS itself is disturbed (handshakes fail) | No-TLS road, **only on a second, disposable server**. It shows the server IP |
| Cloudflare is slowed down, or you want speed and low delay | Reality through a **front server** (section 7b). Only the front server's address can get blocked |
| Full shutdown | Iranian bridge (setup B). Nothing else works then |

Three rules:

- **More different roads means fewer outages.** Add them one at a time and test each one in Iran.
- **Never switch on direct Reality or No-TLS on the server that must stay hidden.** One such road is enough to show
  the IP. The CDN roads keep working after an IP block, because the CDN reaches the server from outside Iran.
- **Hiding the IP does not hide the domain name.** The filter reads the CDN name when a phone connects (SNI)
  and can block it. All normal Cloudflare entries show the same name, so they fail together. You need at least
  one road that does not show it: ECH, Fastly or a bridge.

**For your case** (one Hetzner server, two servers blocked so far): setup A, Reality **no**, No-TLS **no**,
routing rules yes, extra Cloudflare addresses yes, ECH **yes**, Fastly as a reserve. Use a CDN name in a domain that was never
used with a blocked server, and keep the subscription name in another domain.

---

## 3. Before you start

- A server abroad with **Ubuntu 24.04** (22.04 also works), root SSH access, and SSH keys set up.
  Hardening the server (admin user, no password login, BBR) is unchanged: see `../howto.md` step A3.
- A domain in **Cloudflare** (free plan is enough). Better: two cheap domains, one for the CDN name and
  one for the subscription name. Both must be in the same Cloudflare account.
- A **Cloudflare API token**: My Profile → API Tokens → Create Token → template *Edit zone DNS* →
  include the zone(s). Optional extra permission *Zone → Zone Settings → Edit*, so the script can set the
  SSL mode and WebSockets itself.
- For setup B: the IPv4 of the Iranian VPS (section 5 explains how to get one).
- 30–60 minutes.

Copy the script to the server and test it first:

```powershell
scp setup-v2.sh root@<SERVER_IP>:/root/        # from this folder on your PC
ssh root@<SERVER_IP>
```

```bash
apt -y install jq
bash /root/setup-v2.sh --selftest     # tests the script's JSON logic on dummy data, changes nothing
bash /root/setup-v2.sh --guide        # prints the "which road for which situation" table
pasarguard backup                     # if the panel is already installed: back up first
bash /root/setup-v2.sh                # the real run
```

If `--selftest` reports a failure, stop and do not run the setup with that copy.

How the script behaves (every option in detail: `script-options.md`):

- It **checks first whether something is already installed** and asks what to do with it. See
  "If something is already installed" below.
- It **explains every option** in a purple box before the question: what it is, when it helps, what it
  costs, and a recommendation.
- It **does everything it can itself**. For the dashboard steps it asks once for your dashboard admin login
  and uses the panel's API on the server. The password is not saved.
- Steps only you can do (Cloudflare token, Hetzner firewall, Fastly account, tests in Iran) appear in a
  cyan **YOUR TURN** box. It waits for Enter. Type `q` to stop there.
- Your answers are saved in `/etc/pasarguard-v2.env`. Run it again any time: they are the defaults. It also
  reads the old script's answers (`/etc/pasarguard-mode.env`) the first time.
- `bash setup-v2.sh --only <step>` repeats one step (`--list` shows the names), for example
  `--only hosts` or `--only fastly`.
- `bash setup-v2.sh --new-ip` changes the server's address everywhere after you got a new one (section A5).
- `bash setup-v2.sh --reality` adds Reality through a front server (section 7b), changes the front server's
  address, or switches Reality off.
- `bash setup-v2.sh --hide` switches off direct Reality and No-TLS in one go: it closes their ports, removes their
  inbounds and offers to disable their entries. Users and links stay. Everyone must update the subscription
  afterwards, because the old entry with the server IP stays in the app until then.
- `bash setup-v2.sh --only datatest` downloads a file through every entry of one user, from the server
  itself. This shows whether data really flows, which "connected" and a ping do not.
- If an API call fails, you get the same step as a YOUR TURN box with the exact values to enter.

### If a step fails (failover)

The script does not end when something goes wrong, and it does not wait forever:

1. **It retries by itself.** Package installs, downloads of the installers, and read requests to Cloudflare
   and to the panel are tried again after a short pause. A download that is empty or is not a script is
   never run.
2. **It has a second way for the weak spots.**

   | Step | First way | If that fails |
   |---|---|---|
   | Certificate | A certificate acme.sh already holds | A new Let's Encrypt request, trying the key types `ec-384`, `ec-256`, acme.sh's default and RSA 2048 in turn. Different acme.sh versions accept different ones |
   | Certificate, no luck at all | – | It offers an **emergency certificate** (self-signed) so the setup can go on. See below |
   | Cloudflare SSL mode, WebSockets | API | A YOUR TURN box with the two clicks (a token without *Zone Settings* is normal) |
   | All dashboard steps | Panel API | A YOUR TURN box with the exact values |

3. **It never waits for a key press that nobody asked for.** `pasarguard restart` and the panel installer
   end by showing the container logs until someone presses Ctrl+C. The script does not use
   `pasarguard restart`. It restarts the panel with its own helper, `/usr/local/sbin/pg-panel-restart`,
   which returns when the containers are up. It closes the installer's log view itself after a few seconds.
   The helper is also what acme.sh calls after a certificate renewal. Old renewal entries that still say
   `pasarguard restart` (from the old script) are changed to the helper, because from cron they would wait
   forever and block every later renewal.
4. **Ctrl+C is safe.** Inside a step it ends only that step, and you get the choices below.
5. **It asks you.** If a step still fails, you see the error and three choices:
   **1 = try again** (after a network problem, or after you fixed the cause in a second SSH window),
   **2 = skip** (the box says what skipping costs; `packages`, `questions`, `panel` and `keys` cannot be
   skipped), **3 = stop**.

After a stop, run the script again. It asks whether to **continue at the step that failed** or to start at
the first step. Skipped steps are listed at the end and in `SUMMARY.txt`. Repeat each with
`--only <step>`.

**The emergency certificate.** It is only offered when no Let's Encrypt certificate can be had, and the
default answer is no. With it:

- The Cloudflare roads and the panel work, if Cloudflare's SSL mode is **Full** instead of *Full (strict)*.
  The script sets that, or shows where.
- Fastly entries and the Bridge TLS entry do **not** work. They need a real certificate.
- Cloudflare no longer checks that it talks to your server. The traffic stays encrypted.
- `bash /root/setup-v2.sh --only certificate` gets the real certificate later and sets *Full (strict)* again.
  Every normal run tries that too.

### If something is already installed

Right after the first question (which machine is this), the script looks for an existing installation. On
the outside server that is the PasarGuard panel, the node, their data and their containers. On the Iranian
VPS it is this script's HAProxy relay or a GOST / Backhaul relay from the old howto. If it finds one, it
lists what it found and asks:

| Choice | What happens | Take it when |
|---|---|---|
| **1 = keep and update** (default) | Nothing is deleted. The script changes the existing install in place. Users and subscription links stay | The install works. Moving from the old setup to V2, adding a road, adding the bridge |
| **2 = delete and start fresh** | Everything listed is removed, then the normal setup starts | The install is broken or half finished, or you want a clean start |
| **3 = stop** | Nothing is changed | You want to look first, or make your own backup |

What choice 2 does, in this order:

1. Asks you to type `DELETE`. Any other answer goes back to "keep".
2. Asks whether your earlier answers (names, IPs, chosen roads) should be offered as defaults again. Keys
   and secret paths of the deleted install are never reused.
3. Stops the containers and services.
4. Saves a copy of everything it will remove as `/root/pasarguard-removed-<time>.tar.gz` (readable by root
   only). If the copy cannot be written, it asks before going on. If you say no, it starts the services
   again and deletes nothing.
5. Removes the panel and node (folders in `/opt`, data in `/var/lib`, the `pasarguard` and `pg-node`
   commands, their Docker images), the CDN firewall rules with their weekly job, and the files of this
   script and the old script. On the Iranian VPS: the relay services, the relay firewall rules, and it puts
   HAProxy's original config back.
6. Asks whether to continue with the fresh setup now.

**The cost on the outside server: all users and all subscription links are gone.** A fresh install makes
new users with new links, and every person must add the new link in their app. On the Iranian VPS no users
are lost, because they live on the outside server.

Not touched: Docker itself, acme.sh and its certificates (the new setup installs the existing certificate
again and does not request a new one), Cloudflare DNS records, OpenVPN, AmneziaWG, SSH, and ufw rules
that open a single port to everyone.

The copy holds the folders (database, settings, certificates), not the `pasarguard` command. To get the old
install back, unpack it on a server where the panel is not installed and start the containers:

```bash
tar -xzf /root/pasarguard-removed-<time>.tar.gz -C /
docker compose -f /opt/pasarguard/docker-compose.yml -p pasarguard up -d
docker compose -f /opt/pg-node/docker-compose.yml -p pg-node up -d
```

This restore is not tested. If you may want the users back, also run `pasarguard backup` (the panel's own
backup) **before** you choose 2.

---

# PART A: Outside server only (your case)

```
Phone (Iran) ──VLESS XHTTP+TLS :443──► Cloudflare (cdn name) ─────────────► server ──► Internet
Phone (Iran) ──VLESS XHTTP+TLS :443──► Cloudflare via extra addresses ────► server
Phone (Iran) ──VLESS WS+TLS   :2053──► Cloudflare (cdn name) ─────────────► server
Phone (Iran) ──VLESS XHTTP+TLS :443──► Fastly (harmless name) [optional] ─► server
Phone (Iran) ──subscription   :2096──► Cloudflare (sub name) ─────────────► panel
```

The server only accepts connections from the CDNs. Phones never contact its IP.

## A1. Run the script

Run `bash /root/setup-v2.sh`, choose **1 = outside server**, then **1 = setup A**.

| Step (name for `--only`) | The script does | Your turn |
|---|---|---|
| (always first) | Looks for an existing installation and lists it | Choose: keep and update, delete and start fresh, or stop |
| `packages` | Installs curl, jq, openssl, ufw, socat, cron | – |
| `questions` | Asks setup, names, IPs, optional roads. Shows a summary | Answer |
| `panel` | Installs the PasarGuard panel if it is missing | Accept the installer defaults |
| `cloudflare` | Creates the proxied DNS records, sets SSL *Full (strict)* and WebSockets | Paste the API token |
| `certificate` | Let's Encrypt certificate for all names over the DNS check. Tries several key types. Last resort: emergency certificate | Only if it fails: choose |
| `panelenv` | Panel on port 2096 with the certificate and a hidden dashboard path | Confirm the move (changes links if the port changes) |
| `firewall` | ufw: ports 443, 2053, 2096 only from Cloudflare (and Fastly, bridge). Weekly refresh | Hetzner firewall |
| `owner` | Prints a one-time key if you have no login yet | Create the owner in the browser |
| `node` | Installs the node if missing and adds it to the panel | – (by hand only if the API is off) |
| `keys` | Paths, Reality keys and VLESS Encryption keys as needed | Have the Reality targets checked in Iran |
| `core` | Writes the Xray config and saves it in the panel. Backs up the old one | – |
| `group` | Gives the group exactly the new inbounds | – |
| `hosts` | Creates or updates the entries. Offers to disable entries that no longer fit | – |
| `subscription` | URL prefix, JSON format for v2rayNG/v2rayN, routing rules in the template | – |
| `cleanips` | Tests extra Cloudflare addresses and adds the working ones as entries | – |
| `fastly` | Creates the Fastly service or uses one you already have, tests it, creates the entries (only if chosen) | Create a Fastly account and paste an API token. Or do it by hand with the script's guide |
| `verify` | Checks that the panel answers through Cloudflare, and XHTTP and WS on exactly the right path (answer 400) | Test with an app, then in Iran |
| `datatest` | Downloads up to 1 MB through every entry of one user, from the server itself | Choose the user |
| `dnscleanup` | Lists grey DNS records that point to the server and offers to delete them | Confirm each |
| `summary` | Prints and saves `/root/pasarguard-v2/SUMMARY.txt` | Send the links |

## A2. The questions, and what to answer

**Names.** The *CDN name* (for example `cdn.example.com`) is what phones connect to through Cloudflare.
The filter can see it. The *subscription name* (for example `sub.example.org`) is where apps fetch their
list and where your dashboard lives. If both are in one domain and that domain is blocked by name, the VPN
and the subscription die together. With two domains, the subscription survives and you can hand out a new
CDN name through it. The script warns you when both are in one domain. A `.shop` or `.info` domain costs a
few euros a year. Do not reuse a domain that belonged to a blocked server, not even with a new subdomain: in
one report from Iran the whole domain was blocked although only a subdomain had been used.

**ECH entries** (default yes). Extra entries through Cloudflare that encrypt your domain name too. Nothing to
rent, no new account. Section 6 has the details.

**Fastly road** (default yes). Section 7 has the details. Like ECH, it shows neither the server IP nor your domain
name, and it does not need Cloudflare. Free up to 100 GB and 1 million requests a month.

**Reality through a front server** (default no, until you have one). A second, very small server abroad passes
the phones on. Section 7b has the details. You can add it any time with `--reality`.

**Direct Reality** (default no). Fast, but every phone contacts the server IP. Our first server was blocked
like this. Take the front server instead.

**No-TLS road** (default no). VLESS Encryption (the data is encrypted by VLESS itself) inside a fake plain
HTTP request, on a port you choose. It is for networks where TLS to foreign IPs is throttled or reset. It
shows the server IP like Reality: our second server had it on and was blocked after about a week. So the same
rule applies: only on a second, disposable server. It needs current apps. The script asks for a port and for
the website name the fake request should show. Pick a foreign site that is not blocked and that people
really download from over plain HTTP.

For Reality and No-TLS the script always offers **no** as the default, even if the road is on at the moment,
and it asks a second time after a yes.

**Routing rules in the subscription** (default yes). The server refuses Iranian destinations (so Iranian
sites are never loaded through it). Without client rules, Iranian sites then do not load while the VPN is
on. With this option v2rayNG and v2rayN get complete configs with these rules built in:

- Iranian sites and IPs go direct, not through the VPN.
- QUIC (UDP 443) is blocked, so browsers fall back to TCP, which works better through a tunnel.

In those two apps the entries become "custom configs": the app's own routing, fragment and mux settings do
not apply to them. Hiddify and Streisand are not affected and still get normal links. To undo it, remove
the rule under Settings → Subscriptions.

**Extra Cloudflare addresses.** The script tests `216.24.57.1` and `216.24.57.9` (the ones the working
subscription uses) and any others you type. An address passes when it serves your CDN name exactly like
the normal road. That only proves it works at all. Whether it is fast on an Iranian mobile network can only
be tested there. Section 6 explains how to find more with a scanner. These entries show the same CDN
name as the normal road. They help against slow addresses, not against a blocked name.

## A3. If you come from the old setup

Choose **1 = keep and update** when the script reports the existing installation. That keeps your users.
What changes for them:

- **Subscription links stay the same** if the panel already ran on `sub…:2096`.
- The XHTTP entry moves from port 2083 to **443**. Apps keep the old port until they update the
  subscription. The WS entry (2053) is unchanged and keeps working in between.
- Reality entries on port 443 disappear. If you choose Reality again, it is on 8443.
- The script saves the old core config as `/root/pasarguard-v2/core-config.before-<time>.json`.
- The old firewall helper (`pg-cf-firewall`) is replaced by `pg-edge-firewall`. Its rules are removed.

## A4. After the install

1. **Users.** Dashboard → Users → Create User. Neutral names (`u01`, `u02`), group = the group you named in
   the script, data limit, expiry. Copy the subscription link or QR code and send it **privately**.
2. **Your own test** (outside Iran): import your link into v2rayN or Hiddify and connect with each entry in
   turn. `https://ifconfig.me` must show the server IP every time.
3. **The server must not answer directly.** In PowerShell, both must time out:
   ```powershell
   curl.exe -k -m 8 https://<SERVER_IP>:443
   curl.exe -k -m 8 https://<SERVER_IP>:2096
   ```
4. **Test in Iran**, on mobile data (MCI, Irancell) and home internet separately. A test only counts if a web
   page loads: "connected" and a ping prove nothing. Write down which entry works on which network. Disable
   entries that work nowhere (Dashboard → Hosts).
5. **Grey DNS records.** Old records such as `arc1` that point to the server show its IP to anyone. The
   script offers to delete them. DNS-history sites keep old records, so an IP that was ever in a grey record
   is not fully secret. For a truly unknown IP, take a new server and never put its IP in a grey record.

---

## A5. When the server gets a new IP address

For example after you changed the *Primary IP* at Hetzner. Users, links, names and certificates stay, because
the phones use names, not the address.

**Does it help?** Only if a road needs the address itself. The Cloudflare and Fastly entries also work with a
blocked address. If Iran blocks your domain **name**, a new address changes nothing (section 9).

**1. At Hetzner.** The server must be **off** for this, and the new address must be in the **same location**.

1. Console → *IPs* → *Primary IPs* → *Create Primary IP*. Choose the location of the server and IPv4 or IPv6.
2. Switch the server off.
3. Take the old Primary IP away from the server, then assign the new one. (A server can have one IPv4 and one
   IPv6.) Do not delete the old one yet.
4. Switch the server on. IPv4 works by itself. IPv6 does not: the script changes it on the server.

From step 2 until the script is done, the VPN does not work.

**2. On the server.** Log in with the new address and run:

```bash
bash /root/setup-v2.sh --new-ip
```

It shows the address the server has now, so for IPv4 you mostly just press Enter. Paste an IPv6 as Hetzner shows
it (`2001:db8:1:2::/64`). Then it does this:

| Where | What the script does |
|---|---|
| Cloudflare | CDN and subscription name to the new address. Asks for every other orange record with the old one |
| Grey DNS records | Offers to **delete** them. It never writes the new address into a grey record in hidden mode, because that would show it to everyone |
| Server | Replaces the old IPv6 in `/etc/netplan/`. Keeps a copy and puts it back if the server loses its network |
| Panel | Node on `127.0.0.1` instead of the old address. Offers to switch off entries with the old address |
| Fastly | Changes the origin (asks for a Fastly token). Only if the Fastly road is set up |
| Reality / No-TLS | If one is on, it offers to switch it off. Otherwise the new address gets blocked like the old ones |

It uses the Cloudflare token that is stored on the server for the certificate, if you agree. If the run stops in the
middle, run it again: it remembers the old addresses.

**3. Afterwards.** Check with `--only datatest`. When everything works, delete the old Primary IP at Hetzner: an
IPv4 costs money as long as it exists. If you use a bridge, type the new address there too.

---

# PART B: Outside server + Iranian bridge

```
Phone ──Reality, shows www.aparat.com──► Iranian VPS :443  ──relay──► outside :2087 ──► Internet
Phone ──XHTTP+TLS to ir1.<domain>──────► Iranian VPS :8443 ──relay──► outside :443  ──► Internet
Phone ──subscription irsub.<domain>────► Iranian VPS :2096 ──relay──► outside :2096 (panel)
        (all roads of Part A stay as well)
```

The Iranian VPS only forwards TCP connections (HAProxy). It has no users, no keys and no panel. Everything
stays encrypted between the phone and the outside server.

## B1. Read this first: risks and limits

- **Identity.** Every Iranian server customer must pass **Shahkar** verification (a mobile number
  registered to their national ID). The VPS is legally tied to that person, and unauthorised VPN use is
  banned. **The family member who rents it carries real legal risk.** Decide this together, openly.
- **No guarantee.** In the 2026 shutdowns Iranian datacenters were cut off as well. International access
  came back only for some datacenters and customers. A bridge works only while **that datacenter can reach
  your outside server**. It can work one day and fail the next.
- **Cost.** International traffic from Iranian datacenters is expensive. The working subscription counts
  traffic on its Iranian road ten times. Check the price per GB before your family streams video over it.
- **Keep it small.** A few trusted people only.

## B2. Getting the Iranian VPS

Your family member rents it (Iranian payment and identity are required). `../howto.md` section B2 has a
provider list. **ParsPack and server.ir were checked in detail, see B8** (short: test with ParsPack's daily
cloud server; server.ir forbids proxies). What to order:

- A datacenter **inside Iran** (some sellers host in Europe, which is useless here), Tehran if possible.
- 1 vCPU, 1 GB RAM, Ubuntu 22.04 or 24.04, a public IPv4, root SSH.
- **Hourly or daily billing**, so a VPS that cannot reach abroad can be deleted without losing money.
- Ask support before buying: *"Does this server have international (خارجی) connectivity during
  disruptions?"*
- If you can, rent from **two providers**. The script accepts several bridge IPs.
- Have them add **your SSH public key** in the provider panel, so no password is sent.

## B3. Order of work

1. **Outside server:** `bash /root/setup-v2.sh` → role 1 → **setup B**. Extra questions:
   - *Bridge IPs:* the IPv4 of the Iranian VPS (several: space separated).
   - *Reality target for the bridge:* default `www.aparat.com`. See B4.
   - *Port for Bridge Reality:* the port phones connect to on the Iranian VPS (default 443).
   - *Name for Bridge TLS:* default `ir1.<domain>`. The script creates a grey record to the Iranian IP and
     adds the name to the certificate. Type `-` to skip this road.
   - *Name for the subscription through the bridge:* default `irsub.<domain>`. Type `-` to skip.

   At the end the script prints a block **"For the Iranian VPS"** with the outside IP and a relay line such
   as `443:2087 8443:443 2096:2096`. It is also in `/root/pasarguard-v2/SUMMARY.txt`.
2. **Iranian VPS:** copy the same script there, run it, choose **role 2**:
   ```bash
   scp setup-v2.sh root@<IRAN_IP>:/root/     # from your PC, while SSH to Iran still works
   ssh root@<IRAN_IP>
   bash /root/setup-v2.sh
   ```
   If a relay is already there (this script's, or GOST / Backhaul from the old howto), it asks first
   whether to keep it or delete it. Delete an old GOST or Backhaul relay: it holds the same ports.
   It asks for the outside IP and the relay line, tests whether this VPS can reach the outside ports,
   turns on BBR, writes `/etc/haproxy/haproxy.cfg` (the original is kept as `*.orig-<time>`), starts
   HAProxy and opens the relay ports in ufw. It installs only from Ubuntu's package mirrors. If `apt` hangs,
   set the Ubuntu mirror your provider documents in `/etc/apt/sources.list.d/ubuntu.sources` and run again.
3. **Phones:** update the subscription. The 🇮🇷 entries appear at the top.

If the reach test on the Iranian VPS fails: either the outside firewall does not list this VPS's IP yet
(run the outside script again and add it), or the datacenter has no route abroad (try another provider, or
B6).

## B4. The Reality target for the bridge

The bridge road pretends to be another website. An **Iranian** site is the most natural choice on a domestic
connection: the working subscription uses `www.aparat.com` on an Iranian IP, and it answers with Aparat's
real certificate.

One technical condition: the **outside server** must be able to reach that site at all times, because
Reality fetches the real handshake from it for every connection. The script tests this and warns you. If
Iranian sites are not reachable from your outside server, use a foreign site that opens in Iran. If the
target becomes unreachable later (for example in a shutdown), the Bridge Reality entry stops working while
Bridge TLS keeps working. That is why the script sets up both.

## B5. Before the next shutdown

During a shutdown your family cannot reach the normal subscription, and you may not reach the Iranian VPS
by SSH. Whatever is in their apps is what they have. So, while the internet still works:

- Add the bridge and make sure **everyone has updated their subscription**.
- Give everyone the **second subscription link** through the bridge: the same link as the normal one, with
  the host and port replaced by `irsub.<domain>:2096`. Both links show the same entries.
- Have each person keep a screenshot or copy of the raw `vless://` links (shown in the app).
- If you can afford it, keep a second bridge at another provider.

## B6. If the VPS cannot open connections abroad: reverse tunnel

Some datacenters block connections from Iran to abroad but accept connections from abroad. Then let the
outside server connect **into** Iran with **Backhaul** (https://github.com/Musixal/Backhaul). In Backhaul's
terms the Iranian VPS is the `server` and the outside server is the `client`. Stop HAProxy on the Iranian
VPS first (`systemctl disable --now haproxy`), because both want the same ports.

On both machines:

```bash
mkdir -p /root/backhaul && cd /root/backhaul
wget https://github.com/Musixal/Backhaul/releases/latest/download/backhaul_linux_amd64.tar.gz
tar -xzf backhaul_linux_amd64.tar.gz && chmod +x backhaul
```

Iranian VPS, `/root/backhaul/config.toml` (also `ufw allow 3080/tcp`):

```toml
[server]
bind_addr = "0.0.0.0:3080"
transport = "tcp"
token = "<LONG_RANDOM_PASSWORD>"
keepalive_period = 75
nodelay = true
heartbeat = 40
channel_size = 2048
ports = [
  "443=127.0.0.1:2087",
  "8443=127.0.0.1:443",
  "2096=127.0.0.1:2096",
]
```

Outside server, `/root/backhaul/config.toml`:

```toml
[client]
remote_addr = "<IRAN_IP>:3080"
transport = "tcp"
token = "<LONG_RANDOM_PASSWORD>"
connection_pool = 8
keepalive_period = 75
dial_timeout = 10
nodelay = true
retry_interval = 3
```

Run it on both with a systemd unit (`ExecStart=/root/backhaul/backhaul -c /root/backhaul/config.toml`,
`Restart=always`), as in `../howto.md` section B5. Connections then arrive on the outside server from
`127.0.0.1`, so the firewall needs no bridge IP for them. The exact meaning of the `ports` lines should be
confirmed with `journalctl -u backhaul -f` on both sides. This part is carried over from the old howto and
is still untested.

## B7. Advanced: a real node inside Iran

Instead of a relay you can install a PasarGuard node on the Iranian VPS and let it terminate Reality
itself, with an Iranian target it can always reach. The PasarGuard scripts repository has installers for
this that work from Iranian mirrors (`iran-sanction/pg-node-standalone.sh`). It is more robust for the
target, but it puts user keys on the Iranian machine and needs a second core config whose outbound leads
to your outside server. It is not covered by the script.

## B8. Iranian providers we checked

Read on their websites on 2026-12-27. **Nobody has rented there or tested a bridge there yet.** Prices and
rules change, so check them again before paying. Prices are in toman.

| | ParsPack cloud server (سرور ابری) | ParsPack VPS | server.ir VPS |
|---|---|---|---|
| Page | https://parspack.ir/cloud-server | https://parspack.ir/vps/iran | https://server.ir/vps/iran/ |
| **Verdict** | **Best of the three for a test** | Only after a good test | **Don't use it for the bridge** |
| Smallest plan | `irCloud1`: 1 vCPU, 1 GB RAM, 25 GB HDD | `irVPS1`: 1 vCPU, 1 GB RAM, 25 GB SSD | `IRRB2011`: 1 vCPU, 1 GB RAM, 20 GB |
| Price | from 32,250 a day | from 955,000 a month | 990,000 a month |
| Billing in Iran | A prepayment first, then daily | Monthly or longer | Monthly only (hourly is for servers abroad) |
| Money back | No | No | No |
| Traffic | Upload free, a free amount of download, then charged per day | Upload free, 100 GB download, more as packages | Upload free, 100 GB download, more as packages |
| Location | Choice of Tehran 1, 2, 3, 11, 16. Some are sold out | Iran, city not stated | Tehran (Respina, Afranet), Mashhad, Ahvaz |
| VPN / proxy in the rules | Allowed **with** login, forbidden without | Same | **Proxy forbidden: server and backups are deleted at once, without warning** |

Rules: https://parspack.ir/terms (points 7 and 13) and https://server.ir/policies/.

**Traffic counts more than it seems.** "Download" is what the server *receives*. A bridge receives
everything your family downloads (from the outside server) and uploads (from the phones). So 100 GB
of download is about **100 GB of family use** in total.

### ParsPack: what to know

- **It was cut off in every 2026 shutdown.** From https://status.parspack.com/: all connections abroad cut
  on 9 January 2026; little bandwidth from 27 January; cut again in March; on 28 May home internet was back
  but the servers were still offline; on 21 June only some data centres were connected; all of them in
  mid July. A bridge there would probably have been dead for months (the page does not say whether the
  servers were offline the whole time from March to May).
- **Avoid Tehran 11 if you can.** On 2 September its addresses could not be reached from outside Iran ("ایران
  اکسس"), so no SSH from Germany. It also had a network failure on 9 December. In August, GitHub and Docker
  did not work properly from Tehran 3 and Tehran 11.
- **The VPN rule is a grey area for us.** Our VPN needs a key, which is a login. But the relay on the
  Iranian server passes everything on without asking for one. The customer is liable in any case.
- **Set a daily spending limit** for traffic in the cloud panel. The default is unlimited.
- Registration needs the real name, national ID number (کد ملی) and address. Payment goes through
  Iranian bank gateways.

### server.ir: what to know

- The rules list "راه اندازی پروکسی" (setting up a proxy) next to phishing and DDoS as forbidden use. A
  bridge is a proxy in practice, so the server could disappear any day, with the month's money.
- The smallest plan is in the Respina data centre. server.ir names three locations without a fair-use rule
  for download (Afranet, Fanhab, HiWeb), and Respina is not one of them. Elsewhere a ratio of
  1 to 10 can apply. A relay receives as much as it sends, so it would break such a rule.
- The Afranet plans have unlimited traffic but only 8 Mbit/s: one or two people watching video.
- Every customer is checked by staff. Which documents they want is decided case by case.
- Nothing is said about connections abroad during a shutdown, or about open ports.

### Order of work for a test

1. Ask support **before** paying (your family member can copy this):

   > سلام. آیا این سرور به اینترنت بین‌الملل، مثلاً سرورهای آلمان، دسترسی کامل دارد؟
   > آیا از خارج از ایران می‌توان با SSH به آن وصل شد؟
   > آیا پورت‌های ۴۴۳، ۸۴۴۳ و ۲۰۹۶ باز هستند؟
   > مبلغ پیش‌پرداخت سرور ابری چقدر است و هزینه هر گیگابایت ترافیک دانلود اضافه چقدر است؟

   (Does the server have full access to the international internet, for example servers in Germany? Can I
   log in by SSH from outside Iran? Are ports 443, 8443 and 2096 open? How much is the prepayment for the
   cloud server, and what does each extra GB of download cost?)
2. Order the smallest cloud server: location Iran, not Tehran 11, Ubuntu 22.04 or 24.04.
3. First command on the new server, before installing anything:
   ```bash
   curl -so /dev/null -m 30 -r 0-9999999 -w '%{size_download} bytes, %{speed_download} bytes/s\n' https://fsn1-speed.hetzner.com/100MB.bin
   ```
   Good: about 10,000,000 bytes at more than 1,000,000 bytes/s. If it stops early or is very slow,
   **delete the server** in the panel, because it costs money every day until you do.
4. Good result: continue with B3. SSH from Germany does not work, but the download was fine: the bridge can
   still work. Your family member then runs the commands in the provider's web console.
5. Leave it running for a few days and test from a phone on MCI before anyone pays for a month.

Try **Reality through a front server** (section 7b) first. It is cheaper, and nobody in Iran has to rent
anything in their name.

---

# PART C: Reference

## 6. Apps, automatic selection, extra Cloudflare addresses

| Platform | Apps |
|---|---|
| Android | **v2rayNG**, **Hiddify** |
| iOS | **Streisand**, **V2Box**, **Hiddify** |
| Windows | **v2rayN**, **Hiddify** |
| macOS | **Hiddify**, **V2Box** |

Use current versions. XHTTP, ECH, pinned certificates and VLESS Encryption need a recent Xray core inside the app.

**Picking a working road automatically.** The subscription lists the roads in this order: bridge, CDN
XHTTP, CDN WS, ECH, extra addresses, Fastly, Reality, No-TLS.

- **Hiddify** tests all entries and uses the fastest one by itself.
- **v2rayNG / v2rayN**: run the delay test for all entries and pick the fastest. Repeat it when the
  connection stops. (Menu names differ between versions. Not re-checked for this howto.)

**Finding more Cloudflare addresses.** Someone in Iran, on the mobile network you want to improve, runs a
Cloudflare IP scanner (for example `MortezaBashsiz/CFScanner` or `XIU2/CloudflareSpeedTest` on GitHub). A
scan from abroad is useless, and results differ per operator. Take the two or three fastest addresses per
operator, then on the server:

```bash
bash /root/setup-v2.sh --only cleanips      # type the addresses when asked
```

Addresses stop being fast after some weeks. Scan again and repeat the step.

### ECH: hide your domain name behind Cloudflare

Normally the filter can read your CDN name at the start of every connection. With ECH (Encrypted Client Hello)
the name is encrypted too. The filter only sees `cloudflare-ech.com`, a name of Cloudflare that all websites with
ECH share.

```bash
bash /root/setup-v2.sh --only ech      # switch it on, repair it, or switch it off
```

You get these entries. All other entries stay as they are:

| Entry | Way |
|---|---|
| `🔒 ECH XHTTP` | Like `☁️ CDN XHTTP`, port 443 |
| `🔒 ECH WS` | Like `☁️ CDN WS`, port 2053 |
| `🔒 ECH alt 1`, `2` | XHTTP through the first two extra Cloudflare addresses, if you have any |

**Why there is a small service on the server.** The phone needs Cloudflare's current key. Two simple ways do not
work: the key changes every 1 to 2 hours, so it cannot be written into the subscription (apps update it every 12
hours), and Iran blocks the normal lookup. So the service `pg-ech-key` fetches the key every few minutes and hands
it out under your CDN name, port 2083, with a secret path. The request is tiny.

**What can still go wrong**

- **Iran blocks the name `cloudflare-ech.com`.** Then all 🔒 entries fail. Test in Iran with the VPN off:
  `https://cloudflare-ech.com/cdn-cgi/trace` must show a few lines of text.
- **Cloudflare as a whole is slowed down,** no matter which name is shown. Then ECH does not help either.
- **The phone cannot load the key.** That one small request still shows your CDN name. If the name is blocked
  completely, the 🔒 entries fail too. They never fall back to showing the name for your traffic.
- **The app is too old,** or has no Xray core. Hiddify and other apps may show the 🔒 entries, but ignore ECH or
  not connect. Use v2rayNG or v2rayN for them.

What is known: in October 2026 one operator reached Cloudflare from a data centre in Iran only with ECH, and it was
fast (https://github.com/net4people/bbs/issues/676). In November, ECH proxies failed because the lookup of the
key was blocked (https://github.com/net4people/bbs/issues/692). Our own service avoids that lookup. **Whether it
works on your family's networks is not tested yet.**

## 7. The Fastly road in detail

> **Corrected on 2026-12-27.** Before, this guide and the script used the address of the front name
> (`www.python.org`) itself. That could not work: Fastly refuses it with error 421. If you made Fastly entries
> with an older copy of the script, run `bash /root/setup-v2.sh --only fastly` once with the current one.

What happens: the phone opens a TLS connection to an address of Fastly and shows a **visible name**, a big
harmless site (default `deb.debian.org`). Inside the encrypted connection the request names **your** Fastly
domain (`<name>.global.ssl.fastly.net`). Fastly forwards it to your server's XHTTP inbound on port 443. The
filter sees a connection to Fastly for the harmless name, not your domain and not your server.

**Words on the Fastly website**

| Word | Meaning here |
|---|---|
| Service | One setting: "requests for this domain go to that server". You need one |
| Domain | The name of the service. Take a free one: `<any word>.global.ssl.fastly.net`. No registration, no DNS record, no certificate needed. Your own domain does not work on the shared addresses |
| Host or origin | Where Fastly sends the requests: your server IP, port 443, with TLS |
| VCL snippet | One line of extra configuration. We need two: no caching, and send data on at once |
| Version, Activate | Changes go into a draft version. They only count after *Activate* |
| API token | A key with which the script does all this for you |

### Setting it up

```bash
bash /root/setup-v2.sh --only fastly
```

The script asks how you want to do it:

1. **Automatic (recommended).** You create a Fastly account and an API token: *Account → API tokens → Create
   token*, scope `global`, expiry in a few days. Paste it into the script. It is not saved. The script then lists
   the domains in your Fastly account, and you choose:
   - **an existing domain**: the script checks its service and repairs what is wrong. It works on a copy, so
     the old version stays in Fastly. If the service sends its visitors to another server, the script warns and
     asks first. If it only has your own domain, the script adds a free Fastly name.
   - **`n` = a new domain**: the script creates the domain and its own service. Your other services are not
     touched.
2. **By hand on the Fastly website.** Six small boxes, each with where to click and what to type, for a new or
   an existing service.
3. **I already have a finished Fastly domain.** Type the name, the script only tests it.
4. **Later.** Everything else keeps working.

After that it tests the service (the right answer is **400**), tests every address, and creates the entries
`🌐 Fastly 1`, `2`, … You can delete the token at Fastly afterwards.

### Values, if you do it by hand

| Page in the service | Field | Value |
|---|---|---|
| Domains | Domain | `<any word>.global.ssl.fastly.net` |
| Origins → host → pencil | Address, port | Server IP, `443` |
| | Enable TLS, verify certificate | Yes, yes |
| | Certificate hostname, SNI hostname | Your CDN name, in both |
| | Override host | Empty |
| Origins → host → Advanced options | Connection / first byte / between bytes timeout | `5000` / `60000` / `300000` |
| VCL → VCL snippets | Regular, within subroutine `recv` | `return(pass);` |
| | Regular, within subroutine `fetch` | `set beresp.do_stream = true;` |

If you type an IP address as host, Fastly switches TLS off and takes port 80. Check both again.

### Addresses and certificates

Fastly only accepts a request if the domain in it fits the certificate of **that address**. The visible name
does not matter. So the entries need Fastly's **shared** addresses. Measured from Germany on 2026-12-27:

| Address | Our free domain works there? |
|---|---|
| Addresses of `www.python.org` | **No**, always 421 |
| Addresses of `<name>.freetls.fastly.net` (`151.101.x.79`) | Yes, with HTTP/2 |
| `199.232.239.161` (used by the working subscription) | Yes, with HTTP/2 |
| Addresses of `<name>.global.ssl.fastly.net` (`151.101.x.194`) | Yes, but only HTTP/1.1. Our entries need HTTP/2 |

The certificate there belongs to Fastly and does not fit the visible name. So the app must be told what to
accept:

- **By name** (`verifyPeerCertByName`): any trusted certificate for Fastly's name. The script uses this. It
  survives a renewal, but needs an app with a current Xray core.
- **Pin** (`pinnedPeerCertSha256`): exactly this one certificate. The working subscription does this. It breaks
  when Fastly renews the certificate.

The last Fastly entry is for apps with an older core: it shows `<random>.freetls.fastly.net`, which fits the
certificate. The filter then sees a Fastly name instead of a website, but still not yours. The old
`allowInsecure` switch no longer exists in current Xray.

### Limits

- **Costs.** 100 GB and 1 million requests a month are free (Fastly's price page, 2026-12-27). After that
  Fastly charges the card in the account. The app sends each upload as its own request, so several phones that
  use this road all day can reach the limit. Use it as a reserve, and look at the usage in your account.
- **The account can be closed.** Fastly's terms do not allow this use. Take an account that is only for this.
- **The visible name matters.** Take a website that is hosted at Fastly **and** opens in Iran. The script checks the
  first part and suggests `deb.debian.org`. Bad choices were `www.python.org` (does not open in Iran) and
  `homebay.com` (hosted at Cloudflare, which Iran slows down).
- **The address matters.** `146.75.122.79`, which DNS gives in Germany, timed out from Iran. These are the same
  everywhere: `199.232.239.161 151.101.2.79 151.101.66.79 199.232.2.79`.
- **Fastly may refuse visitors from Iran.** Somebody who says they work there wrote in November 2026 that Iranian IP
  addresses are blocked because of US sanctions (https://github.com/pypa/packaging-problems/issues/1158). On MCI a
  file from Fastly still came at full speed on 2026-12-27.

## 7b. Reality through a front server

Reality needs no CDN. The phone opens one address abroad, and that looks like a visit to a normal website.
Reports from Iran in 2026 agree on the weak point: Reality itself mostly gets through, but **the address gets
blocked**, after days or weeks, sooner with a lot of traffic (https://github.com/net4people/bbs/issues/628). So the
safest Reality is one with an address that you can throw away:

```
Phone ──Reality, looks like www.libreoffice.org──► front server :443 ──relay──► outside server :2088 ──► Internet
```

The front server only passes connections on (HAProxy). It has no users, no keys and no panel. The filter sees only
its address. If that gets blocked, you replace this one small server. Users, links and the outside server stay.

### Setting it up

1. **Rent** the smallest server with Ubuntu 24.04 and its own IPv4, outside Iran, billed by the hour. Better not at
   Hetzner or OVH: MahsaNet reported for November 2026 that Iran blocked many of their addresses and slowed others
   down after ten packets (https://github.com/net4people/bbs/issues/692). Vultr ran at full speed on MCI on
   2026-12-27, but so did Hetzner's test servers: every single address can be different.
2. **Outside server:** `bash /root/setup-v2.sh --reality`, choice 1. Type the address of the front server. The script
   suggests a website that is hosted at the same provider.
3. **Front server:** copy the same script there, run it without options, choose **role 3**, and type the address of the
   outside server and the relay line (`443:2088`).
4. **Outside server:** `--only verify`, then `--only datatest`. Both also test the front server.
5. **Iran:** update the subscription, use the entry `🛡️ Reality`, open a web page.

### What keeps it alive longer

- **The website must fit the address.** The script compares the providers and warns you. `www.microsoft.com` on the
  address of a small provider is easy to recognise.
- **Port 443**, like a real website.
- **Little traffic per address.** In the reports, busy servers were blocked first, also after large uploads. Keep it
  in the family. With more people, rent two front servers and type both addresses.
- **Nothing else on it:** no website, no domain name, no other VPN. Never give out its address.
- **Keep the other entries.** When the address is blocked, the CDN entries still deliver the new subscription, if the
  subscription name still opens in Iran.

### Blocked?

Delete the front server, create a new one (a new address is what counts), run `--reality` on the outside server with
the new address, and role 3 on the new front server. Everyone updates the subscription.

### Finding a website by hand

It must be hosted at the same provider, speak TLS 1.3 and HTTP/2, not be behind Cloudflare, and open in Iran. These
worked on 2026-12-27, also from (almost) all Iranian test points of check-host.net. Those are data centres, so let
somebody open the site on mobile data too.

| Provider | Websites |
|---|---|
| Hetzner | `www.libreoffice.org`, `krita.org`, `filezilla-project.org`, `forum.manjaro.org`, `help.nextcloud.com` |
| Vultr | `lobste.rs`, `forum.virtualmin.com`, `calyxos.org` |
| OVH | `obsproject.com`, `handbrake.fr` |
| DigitalOcean | `forum.openwrt.org` |

Another provider: search the web for well-known sites hosted there, and check the owner of the site's address, for
example at https://stat.ripe.net.

---

## 8. Configuring by hand (if you said no to the API, or a step failed)

**Core config.** Dashboard → Nodes → Core Configs → edit the default → paste
`/root/pasarguard-v2/core-config.json` from the server (the script always writes it), or adapt the example
files in this folder. Optional inbounds, in the form the script generates:

```json
{
  "tag": "VLESS_REALITY", "listen": "::", "port": 8443, "protocol": "vless",
  "settings": { "clients": [], "decryption": "none", "flow": "xtls-rprx-vision" },
  "streamSettings": { "network": "tcp", "security": "reality",
    "realitySettings": { "show": false, "target": "<TARGET>:443", "serverNames": ["<TARGET>"],
                         "privateKey": "<REALITY_PRIVATE_KEY>", "shortIds": ["<SHORT_ID>"] } },
  "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
}
```

```json
{
  "tag": "VLESS_ENC_HTTP", "listen": "::", "port": 8080, "protocol": "vless",
  "settings": { "clients": [], "decryption": "<DECRYPTION>", "encryption": "<ENCRYPTION>" },
  "streamSettings": { "network": "tcp", "security": "none",
    "tcpSettings": { "header": { "type": "http",
      "request":  { "version": "1.1", "method": "GET", "path": ["/"], "headers": { "Host": ["<FAKE_HOST>"] } },
      "response": { "version": "1.1", "status": "200", "reason": "OK" } } } },
  "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
}
```

Keys: `docker exec -it node xray x25519` (Reality; only the private key goes in the inbound),
`openssl rand -hex 8` (short ID), `docker exec -it node xray vlessenc` (prints matching `decryption` and
`encryption` strings; use the first pair). PasarGuard needs **both** strings in the inbound: it keeps
`decryption` for the server and puts `encryption` into the users' links.

**Group.** Dashboard → Groups → your group → tick exactly the inbounds of the core config.

**Hosts.** Fingerprint `chrome` everywhere. Empty SNI means "take it from the inbound".

| Remark | Inbound | Address | Port | SNI | Host | ALPN | Security | Path |
|---|---|---|---|---|---|---|---|---|
| `🇮🇷 Bridge Reality` | VLESS_REALITY_IR | Iranian IP | 443 | | | | inbound default | |
| `🇮🇷 Bridge TLS` | VLESS_XHTTP_TLS | `ir1.<domain>` | 8443 | `ir1.<domain>` | `ir1.<domain>` | h2 | tls | |
| `🛡️ Reality` | VLESS_REALITY_FRONT | front server IP | 443 | | | | inbound default | |
| `☁️ CDN XHTTP` | VLESS_XHTTP_TLS | CDN name | 443 | CDN name | CDN name | h2 | tls | |
| `☁️ CDN WS` | VLESS_WS_TLS | CDN name | 2053 | CDN name | CDN name | | tls | `<WS_PATH>?ed=2560` |
| `☁️ CDN alt 1` | VLESS_XHTTP_TLS | extra Cloudflare IP | 443 | CDN name | CDN name | h2 | tls | |
| `🌐 Fastly 1` | VLESS_XHTTP_TLS | a **shared** Fastly address (section 7) | 443 | visible name | your Fastly domain | h2 | tls | |
| `🚀 Reality` | VLESS_REALITY | server IP | 8443 | | | | inbound default | |
| `🧱 No-TLS` | VLESS_ENC_HTTP | server IP | your port | | | | none | |

For a Fastly entry, also fill *Verify peer certificate by name* in the host dialog: `www.freetls.fastly.net`
for the `151.101.x.79` addresses, `default.ssl.fastly.net` for `199.232.239.161`. Or fill *Pinned peer
certificate SHA-256* (section 7). To get the hash:
`echo | openssl s_client -connect <IP>:443 -servername <VISIBLE_NAME> 2>/dev/null | openssl x509 -noout -fingerprint -sha256`.

In hidden mode (no Reality, no No-TLS) **no host may contain the server IP**.

**Subscription.** Dashboard → Settings → Subscriptions: URL prefix `https://<sub name>:2096`. For the
routing rules, add a rule above the last catch-all rule: pattern `^([Vv]2rayNG|[Vv]2rayN)`, target `xray`.
Then edit the default Xray client template and put these rules first in `routing.rules` (`DIRECT` and
`BLOCK` are the tags of the template's freedom and blackhole outbounds):

```json
{ "type": "field", "network": "udp", "port": "443", "outboundTag": "BLOCK" },
{ "type": "field", "ip": ["geoip:private"], "outboundTag": "DIRECT" },
{ "type": "field", "domain": ["geosite:category-ir", "regexp:.*\\.ir$"], "outboundTag": "DIRECT" },
{ "type": "field", "ip": ["geoip:ir"], "outboundTag": "DIRECT" }
```

Check what an app receives: `curl -s -A "v2rayNG/1.10.0" "<subscription link>" | head -c 300` must start
with `[{`. With another user agent it is base64 text.

## 9. Maintenance and troubleshooting

| Task | Command (outside server) |
|---|---|
| Panel status / logs | `pasarguard status` / `pasarguard logs` (leave the log view with Ctrl+C) |
| Restart the panel | `pg-panel-restart` (returns by itself), or `pasarguard restart -n`. Plain `pasarguard restart` shows the logs until you press Ctrl+C |
| Update panel, node, Xray core | `pasarguard update`, `pg-node update`, `pg-node core-update --version latest` |
| Backup users and settings | `pasarguard backup` (copy the file off the server) |
| Change roads or add the bridge | `bash /root/setup-v2.sh` (answers are kept) |
| Repeat one step | `bash /root/setup-v2.sh --only <step>` |
| Continue a run that stopped | `bash /root/setup-v2.sh`, then choice 1 at "Continue the last run?" |
| Replace the emergency certificate by a real one | `bash /root/setup-v2.sh --only certificate` |
| Delete the installation, or reinstall from zero | `bash /root/setup-v2.sh`, choice 2 at "Existing installation found" (copy goes to `/root/pasarguard-removed-<time>.tar.gz`) |
| Refresh CDN firewall rules now | `pg-edge-firewall --force` |
| ECH key service: status / errors | `systemctl status pg-ech-key` / `journalctl -u pg-ech-key -n 20` |
| Bridge status (Iranian VPS) | `systemctl status haproxy`, `journalctl -u haproxy -n 30` |

Update about monthly and back up first. The certificate renews by itself (acme.sh restarts the panel).

### Connected, but no data

The phone connects, the ping looks fine, but no page loads. "Connected" only means that the app runs. A ping
to the CDN name or a Cloudflare address only reaches Cloudflare. The delay test in v2rayNG does go through the
tunnel, but it only loads a tiny page. So a delay of 800 ms with no page loading means: small amounts of data get
through, larger ones do not.

There are two usual causes.

**Cause 1: Cloudflare as a whole is slowed down.** MahsaNet reported for November 2026 that Cloudflare was
throttled on every Iranian network, and that each stream stalled after some data:
https://github.com/net4people/bbs/issues/692. The same report says that many Hetzner addresses were blocked and
others were cut after ten packets, so Reality directly to a Hetzner server is no way out.

**Cause 2: a blocked domain name.** The filter lets the connection to Cloudflare open, reads the
CDN name in the first encrypted message (SNI, sent in plain text), and then cuts or drops the connection.
`CDN XHTTP`, `CDN WS` and `CDN alt` all show the same name, so they fail together. This matches public
reports from Iran in 2026:

- Connections to Cloudflare opened, and "we never received anything else after that", depending on the name
  shown: https://github.com/net4people/bbs/issues/626
- VLESS domains behind Cloudflare were blocked in less than 24 hours, DNS answered `10.10.34.34`, and
  connecting to a Cloudflare address directly with the blocked name was cut too: https://github.com/net4people/bbs/issues/628
- Splitting the first message (the "fragment" setting in the apps) no longer helped on several networks:
  https://github.com/XTLS/Xray-core/discussions/5969 (one user in the second link says it still works)

These are reports from single users, not measurements of your own network. So find out step by step:

| Step | Where | Do | Result |
|---|---|---|---|
| 1 | Server | `bash /root/setup-v2.sh --only datatest`, with the user who has the problem | A ☁️ entry **fails here too**: the fault is on this side (config, node, Cloudflare setting, user limit). Fix that first. All ☁️ entries **carry data**: go on |
| 2 | Iran, VPN off | `nslookup <CDN name>` on a PC | An address starting with `10.10.34.`: **the name is blocked** |
| 3 | Iran, VPN off | Open `https://<CDN name>/` in the browser | Error 404 or an empty page: the name is **not** blocked, update app and subscription. Loads forever or "connection reset", while other foreign sites load: **blocked** |
| 4 | Iran, VPN off | Open `https://<subscription name>:2096/` | No answer: the subscription name is blocked too, and apps cannot update |
| 5 | Iran, VPN off | Open `https://speed.cloudflare.com/__down?bytes=10000`, then the same with `1000000` | The small file arrives, the big one stops: **Cloudflare as a whole is slowed down** there |
| 6 | Iran, VPN off | Open `https://cloudflare-ech.com/cdn-cgi/trace` | A few lines of text: the name that the ECH entries show is not blocked |

**What the delay number means.** The delay test in the app is not a simple ping. It opens a new connection and
loads a tiny page through it, which takes about four to five trips between the phone and the CDN. Measured from Germany on 2026-12-27
with an artificial distance, through our real Fastly and Cloudflare entries:

| Extra round trip | Delay test | YouTube page | 5 MB file |
|---|---|---|---|
| 0 ms | about 220 ms | 1.3 s | 1.3 s |
| 120 ms | 670 to 790 ms | 1.6 s | 1.1 to 1.7 s |
| 220 ms | 1080 to 1350 ms | 1.8 s | 1.7 to 2.0 s |

So 800 to 1300 ms can be nothing but distance, and pages still load quickly then. If pages do **not** load, data is
lost or slowed down on the way, and the number does not show that.

**Which provider gets through?** Somebody in Iran runs `iran-nettest.cmd` on a Windows PC with the VPN off
(double-click, 1 to 7 minutes) and sends back the file `iran-nettest-result.txt`. Part 1 tests Fastly's shared
addresses with three visible names, exactly the way our Fastly entries connect. Part 2 downloads up to 1 MB from about
20 providers. Do it once per network (home internet, MCI, Irancell through a phone hotspot).

First result (MCI, 2026-12-27): **only Cloudflare was slowed down.** It stopped after 20 KB. Fastly, Amazon CloudFront,
Gcore, Google, Azure, Hetzner, OVH and Vultr delivered the whole file at full speed. The ECH entries (Cloudflare) had a
delay of over 2000 ms and were not usable.

- **Some foreign providers are "ok":** a server or CDN there is worth a try.
- **Only the Iranian site is "ok":** the network slows down everything foreign. Then only a bridge (part B) helps.

**In both cases** a new server, another Cloudflare address or a new subdomain does not help. Do this, in this
order:

1. **ECH entries:** `bash /root/setup-v2.sh --only ech` (section 6). The filter only sees `cloudflare-ech.com`.
2. **Fastly road:** `bash /root/setup-v2.sh --only fastly` (section 7). Another CDN, and the filter only sees a
   harmless name, for example `deb.debian.org`. **Take this first when step 5 shows that Cloudflare as a whole is
   slowed down.**
3. **New CDN name in a new domain,** on the same server. Quick, but it can be blocked again, perhaps soon. It does
   not help against cause 1.
   1. Buy a cheap domain, add it to the same Cloudflare account, and make a token that covers both zones.
   2. Run `bash /root/setup-v2.sh`, choose *keep and update*, start at the first step, and type the new CDN
      name. The script makes the DNS record, the certificate, the config and the entries.
   3. Check SSL mode and WebSockets for the **new** zone (the script shows a box if the token cannot).
   4. If you use Fastly: run `--only fastly`, choose *automatic* and your existing domain. The script puts the
      new CDN name into the service. (By hand: certificate hostname and SNI hostname of the origin.)
4. **Iranian bridge** (part B).

**How the family gets the new entries.** If the subscription name still opens in Iran without VPN, they press
Update. If it is blocked too, an update cannot work. Then give the subscription a name in another domain as
well (same run, second name question), and send each person their new link by messenger. For the first
connection you can also send a single `vless://` entry, copied from the dashboard.

| Problem | Check |
|---|---|
| Error **521** through Cloudflare | Nothing listens on that port: `ss -ltnp \| grep -E ':443 \|:2053 \|:2096 '`, `pg-node logs`, `pasarguard logs` |
| Error **522** | Firewall drops Cloudflare: `ufw status \| grep pg-edge`, Hetzner firewall |
| Error **525 / 526** | Certificate does not cover the name, or SSL mode is not Full (strict): `openssl x509 -in /var/lib/pasarguard/certs/xray/fullchain.pem -noout -ext subjectAltName` |
| Xray does not listen on 443 after the core step | `pg-node logs`. Usual reasons: node not connected, port 443 used by another program, certificate path |
| The script shows panel logs and waits, or hangs after "Updated /opt/pasarguard/.env" | Old copy of the script: it called `pasarguard restart`, which follows the logs. Press Ctrl+C, copy the current script to the server, run it again |
| A step stops with an error | Read the red line, fix the cause in a second SSH window, choose 1 (try again). Or choose 3, and run the script again later: it continues at that step |
| acme.sh says `--keylength ec-256 is no longer recommended` | Old copy of the script. The current one tries `ec-384` first and walks through the other key types by itself |
| "Could not set ssl / websockets through the API" | Normal with a DNS-only token. Do the two clicks in the box, or add *Zone → Zone Settings → Edit* to the token |
| Certificate request fails for every key type | Read `/root/pasarguard-v2/acme-last.log`. Usual reasons: the token misses a zone, Let's Encrypt's rate limit (wait an hour). Try again, or take the emergency certificate |
| Certificate request fails for the second domain | The token does not include that zone. Create a token for both zones |
| Phones connect, ping is fine, but nothing loads | "Connected, but no data" above. First `bash setup-v2.sh --only datatest` |
| The server IP does not answer a ping from Iran | The IP is blocked. The CDN entries do not need it. Do not rent a new server for this. Make sure the IP is hidden: `bash setup-v2.sh --hide` |
| `--hide` or `hosts` says "Could not disable … not found" | Old copy of the script. The entry does no harm: the panel gives no app an entry whose inbound is gone. Copy the current script to the server and run `--only hosts`, or delete the entry in the dashboard |
| The server has a new IP address and nothing works | `bash setup-v2.sh --new-ip` (section A5) |
| The script behaves differently from this guide | Old copy on the server. The first line shows the version. Copy the current one with `scp` |
| `verify` says 404, expected 400 | The server answers, but on another path than the entries use: `--only core`, then `--only hosts`. (Until 2026-12-27 the script wrongly counted this 404 as good) |
| `verify` says 403 | Cloudflare refuses the request before it reaches Xray: switch off *Bot Fight Mode* (Security → Bots) and *Under Attack* mode for the zone of the CDN name |
| All 🔒 ECH entries fail, also from outside Iran | `bash setup-v2.sh --only verify`: the line "ECH key" must be 200. Then update the app, and the Xray core of the node (`pg-node core-update --version latest`) for the data test |
| ECH: "Through Cloudflare the key does not arrive" (522) | Port 2083 is closed in the Hetzner firewall. Allow inbound TCP 2083, then try again |
| 🔒 ECH entries work in Germany, not in Iran | Step 6 in "Connected, but no data": Iran may block `cloudflare-ech.com` |
| XHTTP entry fails, WS works | Update the app. Check the host: port 443, ALPN h2 |
| Fastly: 000 (no answer at all) | The Fastly domain you typed does not exist or does not accept HTTPS: a typing mistake, or a name that does not end in `.global.ssl.fastly.net`. The script prints curl's reason. Copy the name from the service's Domains page and choose "type the domain again". Check by hand: `curl -sS -o /dev/null -w '%{http_code}\n' https://<your Fastly domain>/` |
| Fastly: 421 "Requested host does not match any Subject Alternative Names" | The entry uses an address that is not one of Fastly's shared ones, for example that of `www.python.org`. Or the domain does not end in `.global.ssl.fastly.net`. Run `bash setup-v2.sh --only fastly` |
| You only find a name like `<number>.atlas.fastly.net` | Most likely an address for DNS records (not found in Fastly's documentation). You need a name that ends in `.global.ssl.fastly.net`. Choose *automatic* in the `fastly` step, the script finds or creates it |
| Fastly: 500 "unknown domain" or "Domain Not Found" | Service not activated, or the domain is typed differently in the entry |
| Fastly: 503 | Fastly cannot reach the origin: origin IP/port/TLS names, `ufw status \| grep pg-edge` must list Fastly ranges |
| Fastly: "already taken by another customer" or similar | Somebody else has this free name. Choose another word |
| Fastly does not accept the token | Expired, copied incompletely, or without the scope `global`. Create a new one (section 7) |
| Fastly entry worked, now certificate error | The app is too old to check the certificate by name, or the entry has a pin and Fastly renewed the certificate. Update the app, then `bash setup-v2.sh --only fastly` |
| Iranian sites do not load with VPN on | The routing rules are not active for that app. v2rayNG/v2rayN: update the subscription. Other apps: set routing to "Iran direct" in the app |
| Entries appear twice in v2rayNG | Old link entries next to the new JSON ones: delete the subscription's entries and update again |
| Bridge entries do not connect | On the Iranian VPS: `systemctl status haproxy`. Reach test: `timeout 6 bash -c '</dev/tcp/<OUTSIDE_IP>/2087' && echo open`. On the outside server: `ufw status \| grep <IRAN_IP>` |
| Bridge Reality fails, Bridge TLS works | The outside server cannot reach the Reality target: `curl -sI --tlsv1.3 https://<target>` there. Choose another target (`--only keys`, then `--only core`) |
| Worked yesterday, not today | Ask which entries fail on which network. One road failing is normal: that is what the other roads are for |

## 10. What was checked

| Item | Status |
|---|---|
| Panel API used by the script: `/api/admin/token`, `/api/nodes`, `/api/node`, `/api/cores`, `/api/core/{id}?restart_nodes=`, `/api/groups`, `/api/group`, `/api/hosts`, `/api/host/`, `/api/settings`, `/api/client_templates`, `/api/client_template/{id}`, and their request fields | Checked in the panel source (`app/routers`, `app/models`, commit of 2026-11-03). **Not run against a live panel** |
| Host fields `pinned_peer_cert_sha256`, `verify_peer_cert_by_name`; `pcs` / `vcn` in links; both in the Xray JSON format | Checked in the panel source (`app/models/host.py`, `app/subscription/links.py`, `xray.py`) |
| VLESS Encryption: inbound needs `decryption` and `encryption`; `xray vlessenc` output format | Checked in the panel source (`app/core/xray.py`) and Xray-core (`main/commands/all/vlessenc.go`) |
| `allowInsecure` removed, `pinnedPeerCertSha256` is a hex SHA-256 of the certificate | Checked in Xray-core (`infra/conf/transport_security.go`) and the Xray docs |
| XHTTP `mode: auto` = `packet-up` over TLS (works through CDNs); server sends `Cache-Control: no-store` | Checked in Xray-core (`transport/internet/splithttp`) |
| One JSON config per host, built from a template stored in the panel; no balancer | Checked in the panel source (`app/subscription/xray.py`) |
| Default format rules (v2rayNG gets base64 links unless a rule says `xray`) | Checked in the panel source (settings migration) |
| The working subscription: its roads, certificates, the Fastly default certificate and its hash, Cloudflare answering on `216.24.57.x`, the Aparat certificate on the Iranian IP | Measured from Germany on 2026-12-20. Not tested with the account itself |
| Script syntax | `bash -n` passes on bash 5.2 (Ubuntu 24.04) and 5.3 |
| Script helpers without jq (name/port checks, TLS probe, reach test, Reality target test) | Run on Ubuntu 24.04. The TLS probe reproduces the pin of the working subscription |
| Script JSON logic (core config, hosts, settings, template) | **Not executed on the PC** (no jq there). The steps ran on the server on 2026-12-20. `--hide` and `datatest` ran there on 2026-12-27, and the self-test passed. The `fastly` step has run there too; its entries work from Germany and time out from Iran. The `ech` step has not run there yet. Run `bash setup-v2.sh --selftest` on the server first |
| `datatest` | Run on the server on 2026-12-27 with the real Xray and panel: all four Cloudflare entries carried data (1 MB each in about 0.2 s). Entries that get refused, stall or crash were only tested with stand-ins |
| `--hide`, the second question for Reality and No-TLS, the new `verify` answers | `--hide` worked on the server on 2026-12-27 (port, inbound and group), except that the old No-TLS entry could not be disabled. That is fixed since, checked in the panel source, not yet run on the server |
| `--new-ip` | Run on Ubuntu 24.04 with stand-ins for Cloudflare, the panel, Fastly and the network (7 cases: normal, wrong input, repeated run, No-TLS on, refused netplan file, lost network, nothing changed). **Not run on the real server**: a real `netplan apply` and the real change at Hetzner are untested |
| Change of a Primary IP at Hetzner: server off, same location, IPv4 by DHCP, IPv6 by hand | Read in Hetzner's documentation on 2026-12-27. The names of the buttons for taking away and assigning an address are not in it |
| Answers 400 (right path) and 404 (wrong path) of the XHTTP and WS inbounds | Read in Xray-core (`splithttp/hub.go`, `websocket/hub.go`). Not measured on the server |
| Why phones connect but get no data | All Cloudflare entries carry data outside Iran (2026-12-27), so server, config and Cloudflare are fine. In Iran `https://<CDN name>/` opened with 404, so on that network the **name is not blocked**. The delay test shows over 800 ms and no page loads, which fits the reported slowdown of Cloudflare. Step 5 confirms it for one network in Iran (2026-12-27): the 1 MB file from Cloudflare's own test page stops before the end, without any part of our setup. Other networks are not tested yet |
| Reality through a front server (`--reality`, role 3) | **Not run yet**, neither on a server nor in a test. The script was only checked for syntax and read through. `--selftest` on the server checks its config and entries before you use it |
| Is our server or the Fastly setup slow? | No. Through both roads from Germany: 5 MB in about 1.3 s, with 220 ms of extra distance in 1.7 to 2.0 s |
| ECH from Iran | `https://cloudflare-ech.com/cdn-cgi/trace` opens there and reports `sni=encrypted`, so ECH is not blocked on that network. Even so the ECH entries were not usable on 2026-12-27 (delay over 2000 ms): Cloudflare is slowed down no matter which name is shown |
| Fastly from Iran | A file from `deb.debian.org` (Fastly) came at full speed on MCI on 2026-12-27. Our own Fastly entries were too slow until then. They showed `homebay.com`, which is a website at **Cloudflare**, and before that `www.python.org`, which does not open in Iran. Whether they work with `deb.debian.org` is **not tested from Iran yet**; from Germany our service accepts that name on all shared addresses |
| ECH: does Cloudflare accept it for our CDN name? | Yes. Measured from Germany on 2026-12-27 with real handshakes: ports 443 and 2053, and both extra addresses. A wrong key was refused, a key from our own service was accepted |
| ECH: the service `pg-ech-key` | Run on Ubuntu 24.04 against the real Cloudflare: right path, wrong path, requests like Xray sends them, 40 visitors at once, silent visitors, broken certificate |
| ECH: the step in the script | Run on Ubuntu 24.04 with the real service and stand-ins for systemd, ufw, the panel and the way through Cloudflare (10 cases: first run, repeated run, port closed, port used, no ECH, switched off, no panel login, broken certificate, firewall). **Not run on the real server, not with a real app, not from Iran** |
| ECH: how Xray gets the key, and that it fails instead of showing the name when there is none; the ECH field of the panel | Read in Xray-core 26.11.9 (`transport/internet/tls/ech.go`) and the panel source (`app/models/host.py`). Older app versions get the setting `echForceQuery: full` for the same behaviour; that is not tested |
| ECH: the key changes every 1 to 2 hours | From a study of 2023/2024 (https://arxiv.org/html/2403.15672v1). Cloudflare's own documentation does not say it |
| "Existing installation found": detection, the three choices, the copy, the removal, both roles | Run on Ubuntu 24.04 in a test folder with stand-ins for docker, ufw and systemctl (9 cases). **Not run against a real installation**: real `docker compose down`, real ufw rule deletion and restoring from the copy are untested |
| No waiting forever: restart helper, closing the installer's log view, Ctrl+C inside a step, repair of old renewal entries | Run on Ubuntu 24.04 with stand-ins (a program that follows logs forever, a real interrupt signal, sample acme.sh entries). **Not run with real docker or the real installer.** That acme.sh accepts a renewal entry in plain text is from memory of its code, not checked |
| Failover: guarded steps (try again / skip / stop), continuing a stopped run, variables passed between steps | Run on Ubuntu 24.04 with test steps (8 cases) |
| Certificate key-type chain, reuse of a held certificate, emergency certificate and its replacement | Run on Ubuntu 24.04 with a stand-in for acme.sh that refuses key types the way the real one did on the server. **Not run with the real acme.sh**: that `ec-384` is accepted there is taken from its own error message |
| The whole install on a real server, both roles | Outside role: ran to the end (first run 2026-12-20), after fixes for the certificate (acme.sh refused `ec-256`) and for the panel restart. Bridge role: **not run on a real VPS** |
| Cloudflare API calls | Token check and DNS records worked in the real run of 2026-12-20. Setting SSL mode and WebSockets was refused for a DNS-only token, and the manual box appeared as intended. The two-domain case (zone lookup per name) is not tested |
| acme.sh with the Cloudflare DNS check, ufw helper | Worked on the server on 2026-12-20 |
| Which Fastly addresses accept a free domain behind another visible name | Measured from Germany on 2026-12-27 with a public Fastly service: shared addresses yes, addresses of `www.python.org` no (421). **Not measured from Iran** |
| Apps check Fastly's certificate by name, also for `*.freetls.fastly.net` | Read in Xray-core (`transport/internet/tls/config.go`). Not run with an app |
| Fastly setup through the API: new domain, existing domain, repair, name taken, wrong token | Run on Ubuntu 24.04 against a stand-in for Fastly's API and for jq. Addresses and fields are from Fastly's own client library. **Not run with a real Fastly account** |
| Fastly by hand: menu names and fields | From Fastly's documentation, read on 2026-12-27. Not clicked through. Whether a new account still gets `.global.ssl.fastly.net` names is **not confirmed**: Fastly calls them a legacy offer |
| Iranian providers ParsPack and server.ir (B8) | Offers, rules and ParsPack's status page read on 2026-12-27. **No server rented, nothing tested.** Not found on the pages: open ports, and at server.ir anything about connections abroad |
| No-TLS road | Was switched on on the second server (port 8080). That server was blocked from Iran after about a week. Whether the road itself carried data was not recorded |
| HAProxy relay config | Standard TCP mode. `haproxy -c` validates it during the install. Not run here |
| Backhaul (B6) | Carried over from the old howto, still untested |
| App menu names, Hiddify's automatic selection | From memory, not re-checked |
