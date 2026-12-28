# setup-v2.sh: all options and what they do

This describes version **2026-12-27 (7)** of `setup-v2.sh`. The script prints its version in the first line. If
your server shows an older one, copy the current file again:

```powershell
scp setup-v2.sh root@<SERVER_IP>:/root/        # on your PC, from this folder
```

`howto.md` explains the whole setup and why it is built this way. This file only explains the script.

## 1. Quick overview

| I want to … | Command |
|---|---|
| Install everything, update it, add or remove a road | `bash setup-v2.sh` |
| Repeat one single step | `bash setup-v2.sh --only <step>` |
| See the names of the steps | `bash setup-v2.sh --list` |
| Add Reality through a front server, change it, or switch it off | `bash setup-v2.sh --reality` |
| Hide the server IP (switch direct Reality and No-TLS off) | `bash setup-v2.sh --hide` |
| Tell the setup that the server has a new IP address | `bash setup-v2.sh --new-ip` |
| Test whether every entry really carries data | `bash setup-v2.sh --only datatest` |
| Hide the domain name from the filter (ECH), on or off | `bash setup-v2.sh --only ech` |
| Set up or repair the Fastly road | `bash setup-v2.sh --only fastly` |
| Know which road helps in which situation | `bash setup-v2.sh --guide` |
| Test the script itself before using it | `bash setup-v2.sh --selftest` |
| Forget all saved answers and start with the questions again | `bash setup-v2.sh --reset` |
| See a short help text | `bash setup-v2.sh --help` |

Only one option per call. An unknown option prints the help text and changes nothing.

**Which options change something?**

| Changes nothing | Changes something |
|---|---|
| `--help`, `--list`, `--guide`, `--selftest`, `--only verify`, `--only datatest` | No option, `--hide`, `--new-ip`, `--reset`, every other `--only <step>` |

## 2. Good to know for every run

- **Run it as root, in an SSH window.** It asks questions, so it does not work through a pipe or from cron. Only
  `--help`, `--list`, `--guide` and `--selftest` also work without root.
- **[Brackets]** show the current value. Enter keeps it. A single `-` empties it.
- **YOUR TURN boxes** are things only you can do, for example in a browser. Press Enter when done, or type `q`
  to stop. You can continue later.
- **Your answers are saved** in `/etc/pasarguard-v2.env`. The next run offers them again.
- **Passwords and tokens are asked, but not saved by the script.** One exception: acme.sh keeps the Cloudflare
  token on the server, because it needs it to renew the certificate. The script can reuse that one if you agree.
- **Dashboard login.** Steps that change the panel ask once per run for your dashboard admin login. If you say no,
  you get the same work as a YOUR TURN box with the exact values.
- **If a step fails,** you choose: 1 = try again, 2 = skip, 3 = stop. `packages`, `questions`, `panel` and `keys`
  cannot be skipped, and with `--only` there is no skip.
- **Ctrl+C** ends only the current step. Then you get the same choices.

## 3. The options in detail

### No option: the full run

```bash
bash /root/setup-v2.sh
```

1. Asks which machine this is: **1 = outside server**, **2 = Iranian bridge** (section 6).
2. Looks for an existing installation. If it finds one, it asks:
   - **1 = keep and update** (default). Users and their links stay.
   - **2 = delete and start fresh.** You must type `DELETE`. It saves a copy in
     `/root/pasarguard-removed-<time>.tar.gz` first. **All users and links are gone**, everyone needs a new link.
   - **3 = stop.** Nothing changes.
3. If the last run stopped in the middle, it asks whether to continue there or start at the first step.
4. Runs all steps from section 4 in order.

Use it for the first installation and for every bigger change (other names, other roads, adding the bridge). It
is safe to run again: finished steps notice what is already there.

### `--only <step>`: one single step

```bash
bash /root/setup-v2.sh --only hosts
```

Runs one step with the saved answers. Works only on the outside server, and only after the script was run once
normally. Section 4 explains every step.

`--only questions` **only saves the new answers**. They take effect when the other steps run. After changing
answers, the full run is the safe way.

### `--list`: names of the steps

Prints the names for `--only`, in the order of the full run.

### `--reality`: Reality, through a front server or directly

Asks which way you want. howto.md, section 7b, explains the front server.

| Choice | What happens |
|---|---|
| 1 = front server | Asks for the address of the front server, the port and the website it should look like. Switches direct Reality off |
| 2 = direct | Reality on this server, port 8443. **Shows the server IP**, so it asks a second time |
| 3 = off | Closes the ports and removes both kinds of Reality |
| 4 | Changes nothing |

After 1 and 2 it runs these steps: Reality keys, `core`, `group`, `hosts`, `firewall`, `summary`. Connections drop for
a moment. For choice 1 you then run the script on the front server too (role 3, section 6b).

Use it again when the front server got blocked and you have a new one: choose 1 and type the new address.

### `--hide`: hide the server IP

Switches off the two roads that show the server IP to everyone: direct Reality and No-TLS. It asks whether to start
and then runs these steps:

| Step | What happens |
|---|---|
| `firewall` | Closes the ports of the two roads |
| `core` | Removes them from Xray. Connections drop for a moment |
| `group` | Takes them away from the users |
| `hosts` | Offers to disable every entry that contains the server IP. Answer yes |
| `summary` | Writes the summary again |

Users, links and the Cloudflare entries stay. Afterwards **everyone must update the subscription**, otherwise the
old entry with the IP stays in the app. An IP that is already blocked stays blocked, but the Cloudflare and Fastly
entries do not need it.

### `--new-ip`: the server got a new address

(also `--newip`)

Use it **after** you changed the address at Hetzner (howto.md, section A5). It asks for the new IPv4 and IPv6. For
IPv4 it suggests the address the server has now. If you type one the server does not have, it warns you.

| Place | What happens |
|---|---|
| Cloudflare | Both names point to the new address. It asks for every other orange record with the old address |
| Grey DNS records | Offers to delete them. In hidden mode it never writes the new address into a grey record, because everyone could see it there |
| IPv6 on the server | Replaces the old address in `/etc/netplan/`, with a copy. If the server loses its IPv4 connection, the old file comes back |
| Panel | The node uses `127.0.0.1` instead of the old address. Offers to disable entries with an old address |
| Fastly | Sends to the new address. Only if the Fastly road is set up. Asks for a Fastly token |
| Reality / No-TLS | If one is on, it offers to switch it off, because the new address would get blocked too |

At the end it runs the checks and writes the summary. It remembers old addresses, so you can repeat it after a stop.
In hidden mode nobody has to change anything in the app.

It does not help when Iran blocks your domain **name**: that has nothing to do with the address.

### `--guide`: which road helps when

Prints two texts and ends: a table "situation → what to use", and what to do when phones connect but nothing loads.
It fills in your own names if the answers are saved.

### `--selftest`: test the script itself

Tests the script's internal logic with invented data. It does not touch the server, the panel or Cloudflare. Run it
after every new copy. If a line says FAILED, do not use that copy. It needs `jq` (`apt -y install jq`).

It does **not** test your server. For that use `--only verify` and `--only datatest`.

### `--reset`: forget the saved answers

> **Careful:** `--reset` does not stop after deleting. It continues directly with the full run.

It deletes `/etc/pasarguard-v2.env`. The panel, the users and the subscription links stay. But the secret paths and
keys of the entries were in that file too. The script makes new ones, so **every entry changes and everyone must
update the subscription**. To keep the entries, type the old paths in the `keys` step (they are in
`/root/pasarguard-v2/SUMMARY.txt`; copy that file before you start).

You rarely need this. To change single answers, use the full run: it shows every saved value and you can overwrite it.

### `--help`

(also `-h`) Prints a short list of the options.

## 4. The steps of the outside server

In the order of the full run. "Login" = asks for the dashboard admin login. "CF" = needs the Cloudflare token.

| Step | What it does | Needs |
|---|---|---|
| `packages` | Checks for Ubuntu and installs missing tools: curl, jq, openssl, ufw, socat, cron | |
| `questions` | Asks everything (section 5) and saves the answers. Changes nothing else | |
| `panel` | Installs the PasarGuard panel with its official installer, if it is missing | |
| `cloudflare` | Points the CDN name and the subscription name to the server (orange cloud). Sets the SSL mode to *Full (strict)* and WebSockets on | CF |
| `certificate` | Gets one Let's Encrypt certificate for all names and sets up the renewal. Keeps a valid one. If that is impossible, it offers a temporary emergency certificate | CF |
| `panelenv` | Moves the panel to port 2096 with the certificate and sets the secret dashboard path. **The first move changes all subscription links.** Restarts the panel | |
| `firewall` | Ports 443, 2053 and 2096 only answer Cloudflare (and Fastly on 443, and the bridge). Keeps SSH open. Removes rules that open these ports to everyone. Sets up a weekly refresh | |
| `owner` | If you have no dashboard login yet: makes a one-time key and shows how to create the owner | |
| `node` | Installs the PasarGuard node (it runs Xray), if it is missing, and adds it to the panel | Login |
| `keys` | Secret paths of the Cloudflare roads. Keys for Reality and No-TLS, if you use them | |
| `core` | Writes the Xray config, saves it in the panel and sends it to the node. Saves the old one first. **Connections drop for a moment** | Login |
| `group` | Creates your user group, or gives it exactly the inbounds of the config. Others are taken out of the group | Login |
| `hosts` | Creates or updates the entries that the apps show. Offers to disable entries that no longer fit | Login |
| `subscription` | Sets the address of the subscription links. Adds the routing rules for v2rayNG and v2rayN | Login |
| `cleanips` | Tests extra Cloudflare addresses and adds the working ones as `☁️ CDN alt 1`, `2`, … | Login |
| `ech` | Adds entries that hide your domain name from the filter, or removes them (below) | Login |
| `fastly` | Sets up the Fastly road (below) | Login, Fastly token |
| `verify` | Checks from outside whether the panel, XHTTP and WS answer correctly. Changes nothing | |
| `datatest` | Downloads up to 1 MB through every entry of one user (below). Changes nothing | Login |
| `dnscleanup` | Lists grey DNS records that show the server IP and offers to delete each one | CF |
| `summary` | Prints the most important values and saves them in `SUMMARY.txt` | |

### Things that surprise people

- **`hosts` overwrites its own entries.** If you changed or disabled `☁️ CDN XHTTP` or `☁️ CDN WS` in the dashboard,
  this step sets them back and switches them on again. It does not change entries with other names, but it offers to
  disable those that no longer fit. `cleanips`, `ech` and `fastly` do the same with their own entries.
- **`cleanips` never removes entries.** If you type fewer addresses than last time, the old `☁️ CDN alt` entries stay.
  Delete them in the dashboard.
- **`core` replaces the whole Xray config.** If there are inbounds the script does not know, it asks whether to keep
  them. The default is no. The old config is saved as `core-config.before-<time>.json`.
- **The server blocks Iranian websites, private addresses and BitTorrent** on purpose. Iranian sites must go directly
  from the phone. That is what the routing rules in the subscription are for.
- **`verify` counts 400 as good** for XHTTP and WS. It proves that the right path is reached. 404 means a wrong path.

### `ech` in detail

```bash
bash /root/setup-v2.sh --only ech
```

First it asks whether you want the ECH entries. **Yes** sets them up or repairs them:

1. Checks that Cloudflare offers ECH for your CDN name. On the Free plan it is on by default.
2. Installs the service `pg-ech-key`. It fetches Cloudflare's current key every few minutes and gives it to the
   phones, because Iran blocks the normal lookup.
3. Runs the `firewall` step if port 2083 is not open for Cloudflare yet. If you use a Hetzner firewall, allow TCP
   2083 there too.
4. Checks that the key arrives through Cloudflare. If not, it makes no entries.
5. Creates `🔒 ECH XHTTP`, `🔒 ECH WS`, and `🔒 ECH alt 1` and `2` if you have extra Cloudflare addresses.
6. Offers to run `datatest`.

**No** switches these entries off, removes the service and closes the port. All other entries stay as they are in
both cases. Afterwards everyone must update the subscription. Details and limits: howto.md, section 6.

### `fastly` in detail

First explains what is needed, then asks how you want to do it:

1. **Automatic:** you paste a Fastly API token. The script lists the domains in your account. Choose one, or `n` for a
   new one. It creates or repairs the service.
2. **By hand:** six boxes that say where to click and what to type.
3. **Finished domain:** you type its name, the script tests it.
4. **Later.**

Then it tests the service and checks the visible name. If the saved name is not a website at Fastly, it warns you and
suggests `deb.debian.org`. After that it tests each Fastly address, and creates the entries `🌐 Fastly 1`, `2`, … If the road was
switched off in your answers, `--only fastly` offers to switch it on. Details: howto.md, section 7.

### `datatest` in detail

An app says "connected" as soon as it runs, so that proves nothing. This step takes the subscription of one user you
choose, starts a test client for every entry, and downloads a file through it. Best choose a person who has the problem.

- **An entry fails here:** the fault is on your side (config, node, user limit, Cloudflare setting).
- **All entries carry data, but phones in Iran do not:** the connection is cut between the phone and the CDN. The step
  then prints what to test in Iran.

It runs outside Iran, so it cannot see the filter.

### Which steps after which change?

The full run is always right. If you only want the necessary steps, run `--only questions` first if the change is one
of the answers, then these in order:

| Change | Steps |
|---|---|
| New CDN name | `cloudflare`, `certificate`, `core`, `hosts`, `cleanips`, `ech` (if used), `fastly` (if used), `verify`, `datatest` |
| New subscription name | `cloudflare`, `certificate`, `subscription`, `verify`. Everyone needs the new link |
| ECH on or off | Only `--only ech` |
| Fastly on | Only `--only fastly` |
| Front server added, replaced or removed | Only `--reality`, and role 3 on the new front server |
| Direct Reality or No-TLS off | Only `--hide` |
| No-TLS on | `firewall`, `keys`, `core`, `group`, `hosts` |
| New server address | Only `--new-ip` |
| Faster Cloudflare addresses found in Iran | `cleanips`, `ech` (if used) |

After every change of the entries, everyone must update the subscription in the app.

## 5. The questions

| Question | Meaning | Recommended |
|---|---|---|
| Setup 1 or 2 | 1 = only the server abroad. 2 = plus a VPS in Iran, which also works in a full shutdown | 1 |
| Full CDN name | The name the phones connect to. The filter can see it | A name in a cheap domain only for this |
| Name for panel + subscription links | For the dashboard and the links | In a **different** domain than the CDN name |
| Public IPv4 / IPv6 | Address of the server. Filled in automatically | Enter |
| SSH port | Stays open in the firewall. **A wrong value can lock you out** | Enter |
| Add the ECH entries? | Extra entries through Cloudflare that hide your domain name | Yes |
| Add the Fastly road? | Second CDN that hides your domain name | Yes |
| Do you have a front server now? | Reality through a small second server abroad. This server stays hidden | Yes, if you rented one |
| Add direct Reality? | Fast, but shows the server IP. Asks twice | **No** |
| Add the No-TLS road? | Works without TLS, but shows the server IP. Asks twice, then for a port and a website name | **No** |
| Send routing rules with the subscription? | Iranian sites open directly in v2rayNG and v2rayN | Yes |
| Name of the user group | Group in the panel that gets the entries | `family` |

Only for setup 2, the bridge:

| Question | Meaning |
|---|---|
| IPv4 of the Iranian bridge VPS | One or more addresses. The firewall lets them in |
| Reality target for the bridge road | The Iranian website this road pretends to be. The script tests it |
| Port for Bridge Reality | Port on the Iranian VPS, normally 443 |
| Name and port for Bridge TLS | Your own name that points to the Iranian VPS. `-` skips this road |
| Name and port for the subscription through the bridge | So apps can update in a shutdown. `-` skips it |

For direct Reality and No-TLS, Enter always means **no**, even if the road is on at the moment.

## 6. The Iranian bridge (role 2)

Run the script without options on the Iranian VPS and choose **2**. The options `--only`, `--hide` and `--new-ip` do
not work there. It only passes connections on: no users and no keys are on this machine.

1. Installs HAProxy, curl and ufw.
2. Asks for the IPv4 of the outside server, the relays and the SSH port. A relay is `port here:port outside`, for
   example `443:2087 8443:443 2096:2096`. The right line is at the end of `SUMMARY.txt` on the outside server.
3. Tests whether the outside server answers.
4. Sets up HAProxy, opens the relay ports and starts it.

To change the relays or the address of the outside server, run it again. The bridge role has not been tested on a real
VPS yet.

## 6b. The front server (role 3)

Run the script without options on the front server and choose **3**. It works like the bridge, but outside Iran, and
with one relay: `443:2088`. Run `--reality` on the outside server **first**, otherwise its firewall refuses the front
server. If the panel is installed on this machine, the script stops: the front server must be another machine.

This role is new and has not run on a real server yet.

## 7. Values you can change from outside

You normally do not need these. Write them **in front of** the command:

```bash
CLEAN_IP_CANDIDATES="1.2.3.4 5.6.7.8" bash /root/setup-v2.sh --only cleanips
```

> **These values are not saved.** If you change a port, you must use the same value in **every** later run. Otherwise
> the next run goes back to the default port.

| Name | Default | Meaning |
|---|---|---|
| `XHTTP_PORT` | 443 | Main road (XHTTP) |
| `WS_PORT` | 2053 | WebSocket road for older apps |
| `PANEL_PORT` | 2096 | Dashboard and subscription |
| `ECH_PORT` | 2083 | Hands out the ECH key |
| `REALITY_PORT` | 8443 | Direct Reality |
| `BRIDGE_REALITY_PORT` | 2087 | Reality that only the bridge can reach |
| `FRONT_REALITY_PORT` | 2088 | Reality that only the front server can reach |
| `CLEAN_IP_CANDIDATES` | `216.24.57.1 216.24.57.9` | Suggested addresses in `cleanips` |
| `PROBE_URLS` | two test files | Files for `datatest` |
| `BACKUP_DIR` | `/root` | Where "delete and start fresh" saves its copy |
| `FASTLY_FRONT` | `deb.debian.org` | Suggested visible name for the Fastly road |
| `FASTLY_SHARED_IP` | `151.101.2.79` | First shared Fastly address |
| `FASTLY_ALT_IP` | `199.232.239.161` | Second shared Fastly address |

The first four must be ports that Cloudflare passes on for HTTPS: 443, 2053, 2083, 2087, 2096 or 8443.

`FASTLY_API`, `FASTLY_WAIT`, `NET_WAIT` and `NETPLAN_DIR` only exist for testing the script.

## 8. Files on the server

| File | What it is |
|---|---|
| `/etc/pasarguard-v2.env` | Saved answers, **with secret keys**. Do not share it |
| `/root/pasarguard-v2/SUMMARY.txt` | Names, ports, secret paths, values for the bridge. Do not share it |
| `/root/pasarguard-v2/core-config.json` | The current Xray config |
| `/root/pasarguard-v2/core-config.before-<time>.json` | Xray configs from before each change |
| `/root/pasarguard-v2/xray-template.json`, `xray-template.before-<time>.json` | Routing rules for the apps, new and old |
| `/root/pasarguard-v2/acme-last.log` | Last certificate request. Look here if it fails |
| `/var/lib/pasarguard/certs/xray/` | The certificate and its key |
| `/opt/pasarguard/.env`, `.env.bak-<time>` | Settings of the panel, and copies from before each change |
| `/usr/local/sbin/pg-panel-restart` | Restarts the panel and returns. Also used after a certificate renewal |
| `/usr/local/sbin/pg-ech-key`, `/etc/systemd/system/pg-ech-key.service` | Only with ECH: the service that hands out the key. Status: `systemctl status pg-ech-key` |
| `/usr/local/sbin/pg-edge-firewall` | Refreshes the firewall rules. Now: `pg-edge-firewall --force` |
| `/etc/pg-edge-firewall.conf` | Its settings |
| `/etc/cron.weekly/pg-edge-firewall` | Runs it every week. Errors: `/var/log/pg-edge-firewall.log` |
| `/etc/haproxy/haproxy.cfg` | Only on the bridge: the relays |

To look at the answers without the keys:

```bash
grep -E '^(OPT_|CDN_FQDN|SUB_FQDN|IPV4|IPV6|DONE_STEP)' /etc/pasarguard-v2.env
```

## 9. Common situations

**First installation**

```bash
apt -y install jq
bash /root/setup-v2.sh --selftest
bash /root/setup-v2.sh
```

**Phones connect, but nothing loads**

```bash
bash /root/setup-v2.sh --only datatest       # is the fault on our side?
bash /root/setup-v2.sh --guide               # what to test in Iran
bash /root/setup-v2.sh --only fastly         # if Cloudflare as a whole is slowed down
bash /root/setup-v2.sh --only ech            # if only your domain name is blocked
```

**The server IP was blocked and you got a new one**

```bash
bash /root/setup-v2.sh --hide                # before the change, so the new address stays hidden
# change the address at Hetzner, log in with the new one
bash /root/setup-v2.sh --new-ip
bash /root/setup-v2.sh --only datatest
```

**Something does not answer (error 521, 522, 525, 526)**

```bash
bash /root/setup-v2.sh --only verify         # says what is wrong and what to check
```

More errors and their causes are in howto.md, section 9.
