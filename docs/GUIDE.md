# mesh-openwrt 0.9.0: install and use guide

17 December 2026 · OpenWrt 25.12.6

## Before you start

mesh-openwrt makes the Flint 2 the controller for every wired OpenWrt AP in the house (such as three Cudy AX3000 APs). It keeps one Wi-Fi profile on all of them, shows the whole network in LuCI, and coordinates roaming. Nothing changes on your Wi-Fi until you publish a profile or turn on active steering.

| Node | Packages | Role |
| --- | --- | --- |
| Flint 2 (router) | mesh-agent, mesh-sync, mesh-controller, luci-app-mesh, luci-app-mesh-ap | Controller and AP |
| Each Cudy AP (M3000, WR3000H) | mesh-agent, mesh-sync, luci-app-mesh-ap | Managed AP |

You need:

- OpenWrt 25.12.6 on every node, with root SSH and working package feeds.
- Each Cudy already set up as a bridged (dumb) AP with its own fixed LAN IPv4 address, cabled to the Flint and on the same subnet. The packages do not convert a router into a dumb AP.
- The Flint as the only router and DHCP server.
- LuCI on every node for the setup pages (standard on OpenWrt images). An AP without LuCI can be set up from the command line instead; `install-node.sh --no-luci` skips the page there.
- A wired computer for administration, so a Wi-Fi reload cannot cut you off.
- A Linux or macOS computer with OpenSSH (`ssh`, `scp`) and root key or password login to each router. Python 3 only for the optional walk-test tools.
- The mesh-0.9.0.zip bundle: five APKs, SHA256SUMS, `install-node.sh`, the guides and the walk-test tools.

Save a private backup of each router first (System → Backup / Flash firmware). Backups and /etc/mesh-sync can hold Wi-Fi keys, so never post them.

The commands below use example addresses: Flint `192.0.2.1`, hall `192.0.2.2`, floor1 `192.0.2.3`, attic `192.0.2.4`. Replace them with yours.

## Install from the feed

Instead of the zip bundle, every node can take the packages from the signed mesh-openwrt feed. apk then checks them against the feed's key, installs the dependencies and later finds updates by itself. The feed is for OpenWrt 25.12 (apk-tools v3) and is served from the repository's `feed` branch.

**1. Add the feed** to each node, from your computer:

```sh
ssh root@192.0.2.1 'wget -qO- https://raw.githubusercontent.com/miercolesv/mesh-openwrt/main/tools/add-feed.sh | sh'
```

The script installs the feed's public key as `/etc/apk/keys/mesh-feed.pem`, adds this line to `/etc/apk/repositories.d/customfeeds.list` once:

```
https://raw.githubusercontent.com/miercolesv/mesh-openwrt/feed/packages.adb
```

and runs `apk update`. It also unpins mesh-openwrt packages that were installed from `.apk` files with `install-node.sh`, so `apk upgrade` can replace them. Running it again changes nothing. It ends by listing the versions on the feed.

**2. Install the packages** on the node:

```sh
apk add mesh-agent mesh-sync luci-app-mesh-ap                                   # each AP
apk add mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh     # Flint
```

No `--allow-untrusted`: if `apk update` prints `UNTRUSTED signature` for the mesh feed, stop and check the key. Then carry on with LuCI as in [Install in a new house](#install-in-a-new-house), from step 2.

## Upgrade an existing house

Use this when the Flint already has a published profile, for example revision 1. Keep your IDs, keys, targets and canary. Don’t reinitialize or republish. Wait until `mesh-sync status` shows no rollout in progress.

1. Open a terminal on your Linux or macOS computer in the extracted mesh-0.8.0 folder.
2. Run the lines below one at a time, with your addresses. `install-node.sh` checks each APK against SHA256SUMS, copies it over SSH and installs it with the new dependency. Upgrade the Flint first, because older controllers reject newer agent streams.

```sh
sh install-node.sh --controller --restart 192.0.2.1    # Flint
sh install-node.sh --restart 192.0.2.2                 # hall
sh install-node.sh --restart 192.0.2.3                 # floor1
sh install-node.sh --restart 192.0.2.4                 # attic, if it already runs mesh-openwrt
ssh root@192.0.2.1 '/etc/init.d/meshmon restart && mesh-sync status'
```

3. Refresh LuCI with Ctrl+F5.
4. On the Flint, check the result:

```sh
mesh-sync status
ubus call meshmon roaming | jsonfilter -e '@.mode' -e '@.excluded'
```

Expect each AP to be `verified` at the current revision and the mode to be `shadow`. An AP that shows `inactive` names its interface and reason, for example `hall inactive wifinet3:radio-down`. The others carry on. To fix it, see Troubleshooting below.

The APKs in the bundle are unsigned development builds, so `--allow-untrusted` is needed. Use it only with files you built or checked against SHA256SUMS. Nodes that use the signed feed update as in [Update](#update) instead.

## Update

On a node that uses the feed (see [Install from the feed](#install-from-the-feed)):

```sh
apk update && apk upgrade
```

A plain `apk upgrade` also upgrades OpenWrt's own packages. To update only `mesh-openwrt`, name them:

```sh
apk update && apk upgrade mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh   # Flint
apk update && apk upgrade mesh-agent mesh-sync luci-app-mesh-ap                                 # each AP
```

Keep the order from the upgrade above: the Flint first, then the APs. Wait until `mesh-sync status` shows no rollout in progress. The Flint's monitoring restarts by itself after the update. The sync service doesn't, so that an update can never cut into a confirmation window. Restart it on each updated node, then reconnect the streams from the Flint:

```sh
ssh root@192.0.2.2 '[ -z "$(uci -q get meshsync.local.id)" ] || /etc/init.d/meshsync restart'   # each node, the Flint included
ssh root@192.0.2.1 '/etc/init.d/meshmon restart && mesh-sync status'
```

`apk list -I | grep -E '^(mesh-|luci-app-mesh)'` shows the installed versions. apk only installs a version higher than the installed one. Each release on the feed has a new `-rN` (for example 0.8.0-r2), and the publishing script refuses to publish a version that isn't higher. raw.githubusercontent.com can take a few minutes to serve a new release. If `apk upgrade` finds nothing right after a release, run `apk update` again a little later.

## Install in a new house

Everything after installing the packages happens in LuCI. You set up the Flint as the controller, then add the APs one at a time. The first AP you add becomes the first to receive every change after that. The example uses floor1 first.

**1. Install the packages** from the extracted mesh-0.8.0 folder on your computer:

```sh
sh install-node.sh --controller 192.0.2.1    # Flint
sh install-node.sh 192.0.2.3                 # floor1
sh install-node.sh 192.0.2.2                 # hall
sh install-node.sh 192.0.2.4                 # attic
```

Each node gets a new page, **Network → Mesh node**. The Flint also gets **Network → Mesh Wi-Fi** and **Status → Mesh topology**. If a menu entry is missing, sign out and back in.

**2. Choose the Flint's networks.** On the Flint, open **Network → Mesh node**. Enter a node ID such as `flint` and tick the two main networks, one per band (usually default_radio0 and default_radio1). Hidden, open and guest networks can't be ticked. Select **Save**.

**3. Set up the controller.** On the Flint, open **Network → Mesh Wi-Fi** and select **Set up this router as controller**. This creates the monitoring entry and two restricted SSH keys. The Flint's current Wi-Fi settings become the shared profile. No AP changes yet.

**4. Prepare the first AP.** On floor1, open **Network → Mesh node**. Enter `floor1`, tick its two main networks (on the Cudys wifinet2 and wifinet3; leave the hidden recovery network wifinet4 unticked) and select **Save**.

**5. Pair it.**

1. On the Flint's **Mesh Wi-Fi** page select **Start discovery**.
2. On floor1's **Mesh node** page select **Start pairing**. It shows a one-time code for three minutes.
3. On the Flint, select the **floor1** offer. Set the display name and the wired parent (**flint**), and enter `wan` as the uplink port.
4. Paste the code, then select **Pair and check AP**.
5. Check the interface list in the dialog and select **Enroll AP**.

Enrolling the first AP publishes the Flint's settings to it as revision 1. Its sync column should show `verified`.

**6. Add the other APs** in the same way (next section).

## Add an AP

1. Install the packages on the AP from your computer: `sh install-node.sh 192.0.2.4`.
2. On the AP open **Network → Mesh node**. Enter its ID (`hall`, `attic`), tick its main networks and select **Save**.
3. On the Flint open **Network → Mesh Wi-Fi** over HTTPS and select **Start discovery**.
4. On the AP select **Start pairing**. Keep the code private.
5. On the Flint pick the offer with the matching ID and address. Set the display name and wired parent: **flint** for a direct cable, **floor1** if it is cabled through the first WR3000H. Enter `wan` as the uplink port.
6. Paste the code and select **Pair and check AP**. The Flint checks the AP with a dummy profile; your Wi-Fi password is not sent yet.
7. Check the interface list and select **Enroll AP**. The AP receives the current profile, which can briefly reload its Wi-Fi.
8. After 30–60 seconds, every AP shows `verified` under **Synchronization**.

If no offer appears, check the **Mesh node** page on the AP for a warning. Both devices must be on the same subnet, and UDP 45791 broadcasts must reach the Flint. Without LuCI on an AP, run `mesh-sync pair` there instead and set its networks as in [INSTALL.md](INSTALL.md#3-prepare-the-new-ap).

## Everyday use in LuCI

The Flint has the topology and management pages. Every node, including the Flint, has a Mesh node page.

| Page | Tab | What it shows |
| --- | --- | --- |
| Status → Mesh topology | Topology | Each AP with its configured path, uplink port and negotiated speed, status, steering mode, sync result and alerts. Select an AP to see its radios, airtime, Ethernet links and clients (with DHCP hostnames/IPs). **Learned wired paths** shows what the bridges observed next to your saved wiring, with a one-click **Apply** button when they differ. |
|  | Clients | Every associated device, weakest signal first, with DHCP hostnames/IPs and PHY rates. Select **Rule** on any device to name it, exclude it from mesh steering, or pin a preferred AP. |
|  | Roaming | Mode (shadow or active), steering mismatch warnings, sensitivity profile selector (`Sensitive` / `Normal` / `Lazy`), **Reconnect streams** button, per-client adaptive limits, transition requests and observed outcomes. |
|  | Radio advice | Channels and airtime per AP, APs on the same channel, and channel rankings from surveys. |
| Network → Mesh Wi-Fi | — | Controller setup, shared profile, fast roaming (802.11r/k/v), per-AP sync/steering status, **Edit** AP (label, parent, uplink port, expected speed, maintenance, First AP role) and **Remove**, roaming sensitivity, **Reconnect monitoring**, revision history, discovery and enrollment. |
| Network → Mesh node (every node) | — | This node's ID and managed networks, their state, pairing & **Leave mesh**, steering mode, channel survey (with error reporting) and diagnostics. |

How to read the alerts:

- **Below 1000 Mbps** — the uplink negotiated a lower speed. Check the cable. To expect 2.5 Gb/s on a node, select **Edit** next to it on **Network → Mesh Wi-Fi** and set **Expected uplink (Mbps)** to `2500`.
- **Check uplink port** — the saved port doesn’t exist on that AP. Use **Apply** under **Learned wired paths** or **Edit** the AP on **Network → Mesh Wi-Fi**.
- **Roaming paused** — the AP is in roaming maintenance mode (toggle via **Edit** on **Network → Mesh Wi-Fi**).
- **Weak signal** — a client at or below −75 dBm.
- **Sync: inactive · wifinet3: radio down** — that interface isn’t serving. See Troubleshooting.
- **Stale** — no telemetry for 30 seconds. Check the AP is up and reachable.

From the command line on the Flint: `mesh-sync status`, `ubus call meshmon status` and `ubus call meshmon roaming`.

## Change the Wi-Fi name, password or fast roaming

Every change goes to the first AP, then to the others, then to the Flint. Each AP keeps a private copy of its old settings. If the controller can’t confirm the change within 90 seconds, the AP restores the old settings by itself. APs that are offline catch up when they return.

**In LuCI** (Network → Mesh Wi-Fi), over a wired connection:

1. Edit the SSID or encryption. To change the password, type it twice. To keep it, leave both fields blank.
2. Under **Fast roaming (802.11r/k/v)** choose **Keep**, **On for all managed APs**, **Off for all managed APs** or **Leave to each AP**. Leave the mobility domain blank to derive one from the SSID.
3. Select **Preview** and check the first AP, the interface names and the changes. The dialog says when the password or roaming settings will change.
4. Select **Apply** within five minutes.
5. Test a real phone on each band: it should connect, get an address and browse. Verification checks hostapd and the management path, not a client.

**On the command line** (Flint):

```sh
mesh-sync edit            # SSID, security, password (hidden input)
mesh-sync roaming on      # or: off | unmanaged | set key=value
mesh-sync roaming         # show the managed roaming options
mesh-sync preview
mesh-sync publish
mesh-sync status
```

`roaming on` sets 802.11r with one shared mobility domain, FT key generation on the AP, 802.11k neighbour and beacon reports, and 802.11v BSS transition, on every managed interface. Changing 802.11r restarts hostapd once, so clients reconnect.

**Undo the last change:** select **Rollback** in LuCI or run `mesh-sync rollback`. This restores the previous SSID and security as a new revision and keeps the current roaming settings.

## Active steering

In active mode the controller is the only steering authority. Each AP asks its weak clients (below −65 dBm) for 802.11k beacon reports (and sweeps 2.4 GHz too when a 5 GHz client drops to −80 dBm or weaker). When a client would clearly do better on another AP, the controller has the current AP send one voluntary 802.11v transition request (with up to 3 ranked candidate BSSIDs), never a forced disconnect.

- **Sensitivity profiles** (`Sensitive` / `Normal` / `Lazy`, set in LuCI): `Normal` requires 3 weak readings below −70 dBm, 3 paired reports showing at least 6 dB gain, and defers during transfers ≥ 5 Mbit/s unless gain is ≥ 12 dB or signal drops to ≤ −80 dBm.
- **Uplink & hop awareness:** degraded uplinks (< 1 Gbps vs ≥ 1 Gbps) require +6 dB extra gain so clients aren't steered onto a slow cable; steering toward the root or a faster uplink requires slightly less.
- **Adaptive thresholds & sticky-client freeze:** refusals, ignored requests, and quick returns (< 60 s) trigger exponential backoff (60–300 s) and tighten that client's thresholds; clean roams that stay ≥ 60 s gently relax them. After 3 failed attempts while RSSI moves < 3 dB, steering freezes for up to 300 s and unfreezes immediately once the client moves.
- **Emergency 5 GHz → 2.4 GHz fallback:** only when 5 GHz signal is ≤ −80 dBm with no qualifying 5 GHz target and a strong 2.4 GHz alternative (≥ −70 dBm, +4 dB extra gain).
- **Per-client preferences:** select **Rule** on any device under **Clients** to exclude it from steering (IoT, TV, printer) or pin a preferred AP.

The default is shadow mode: decisions are recorded, nothing is sent, and usteer stays in charge.

**Before enabling:** all nodes on 0.9.0 (or 0.8.0+), fast roaming published and verified, and a usteer baseline recorded (see the walk test below). Start with one pair of APs.

**Enable** on the Flint and on every AP that takes part: open **Network → Mesh node** and select **Switch to active steering** (or run `mesh-sync steering active`).

The switch refuses if 802.11k/v are off on a target or DAWN is running. It records whether usteer was enabled, then stops and disables usteer on that node. Then on the Flint select **Reconnect streams** on the **Roaming** tab (or **Reconnect monitoring** on **Mesh Wi-Fi**; CLI equivalent: `/etc/init.d/meshmon restart`). The **Roaming** tab warns if any AP is still in shadow mode.

**Watch it** under Status → Mesh topology → Roaming. **Transition requests** shows each request and its result. `submitted` means the AP sent the request; a refusal reason such as `source-station-cooldown` means it did not. **Recent outcomes** shows exact dialog-correlated BTM responses (`BTM accepted`, `BTM refused`, `BTM no response`) and whether the client moved or returned within 60 seconds.

**Go back to shadow mode** on every node with **Return to shadow mode** on the Mesh node page (or `mesh-sync steering shadow`).

This re-enables usteer if it was enabled before. Select **Reconnect streams** on the Flint afterwards. Fast-roaming settings stay as published.

**Walk test.** Measure each mode the same way, using the helper scripts from the bundle:

1. On a wired PC run `python3 roam_probe.py echo <PC address>`.
2. On a laptop or phone with Python, run `python3 roam_probe.py walk <PC address> --seconds 120 --out walk.local.json`. Stand still for the first 10 seconds, then walk between floors and note when you change AP.
3. Turn each move into a report: `python3 roam_probe.py report walk.local.json --window 30 36 --window 71 77 > walk1.json`. Use one window around each move.
4. On the Flint, during the walk, capture decisions: `for i in $(seq 1 24); do mesh-roam sample; sleep 5; done > /tmp/walk.jsonl`, then `mesh-roam replay < /tmp/walk.jsonl > /tmp/walk1-roam.jsonl`.
5. Compare: `python3 walk_report.py usteer=walk1.json usteer=walk1-roam.jsonl active=walk2.json active=walk2-roam.jsonl`.

Captures contain device addresses. Run them through `python3 sanitize.py` before sharing.

## Channels and surveys

From **Status → Mesh topology → Radio advice** on the Flint you can change any enrolled AP's channel, bandwidth (20 / 40 / 80 / 160 MHz), TX power, and country centrally: select **Edit** next to any radio, pick the width, allowed channel, TX power (`Auto` or `0–30 dBm`), and country code (invalid channel/width combos such as ch 149 at 160 MHz are filtered out automatically, and DFS channels are marked), and select **Apply**. If `hostapd` fails to come up, the AP automatically rolls back to its previous radio settings. CLI equivalent on the Flint: `mesh-sync radios` and `mesh-sync radio-set <node> <radio> <ch|auto> <htmode> [txpower|auto|-] [country|auto|-]`.

To measure interference first, run a survey on the AP, off-peak, one radio at a time: open **Network → Mesh node**, go to **Channel survey** and select **Survey** next to the radio. From the command line: `mesh-radio list`, then `mesh-radio survey phy1-ap0 --yes`.

The survey streams to the Flint for 15 minutes. Open **Status → Mesh topology → Radio advice**. Under **Measured surveys** each survey ends with **Hold** or **Review candidate … MHz** (with an **Apply ch N** shortcut button), followed by its table.

| Column | Meaning |
| --- | --- |
| Busy | Airtime used on the busiest 20 MHz part of that block during the scan |
| Weighted overlap | How much neighbouring radios cover the block; stronger signals count more |
| Cost | 0.5 × busy + 0.4 × overlap, plus 0.10 for changing. Lower is better |

Advice changes only when the best block is at least 0.10 better and nothing else ties with it. DFS channels are listed but not suggested automatically. Change one AP at a time, let it settle, then survey the other APs again before changing them. Supported widths for surveys: 20 MHz on 2.4 GHz, and 20 to 160 MHz on 5 GHz.

## Troubleshooting

Start with **Run diagnostics** on the node's Mesh node page, or `mesh-diag` over SSH. It changes nothing and leaves out SSIDs, passwords and MAC addresses, so you can share its output. `mesh-diag --cpu 60` also measures CPU use over 60 seconds. `--json` gives machine-readable output.

It shows packages, running services, each radio’s state, and each sync target as `serving` or `PROBLEM <reason>`. A **Check** list at the end explains what to do.

| Reason | What to do |
| --- | --- |
| radio-down | The radio is not up: switched off with `wifi down`, failed to start, or missing a driver. Run `logread -e netifd -e hostapd`, then `wifi up`. |
| radio-disabled | Enable the radio in Network → Wireless. |
| radio-pending | netifd is still starting it. Wait a minute and repeat. |
| hostapd-dfs | A radar check is running on a DFS channel. This can take 60 seconds or more. |
| ssid-mismatch | hostapd serves another SSID than the profile. Check for a local edit. Publish again to overwrite it. |
| not-configured | The section is disabled, renamed or not attached to a radio. Check Network → Wireless and `uci get meshsync.local.target`. |

Other common cases:

- **`local-drift`** — someone changed a managed setting on the AP. Review it, then publish a new revision to overwrite it.
- **`busy`** — another pass holds the controller. Wait a few seconds and repeat.
- **AP shows `offline`** — SSH from the Flint failed. Check the AP’s address and that `/etc/init.d/meshsync status` shows it running. The AP catches up automatically once it is back.
- **AP shows `stale` or `waiting` in Topology** — the monitoring stream is down. Run `logread -e meshmon` on the Flint.
- **A change was rolled back** — the AP restored its old settings because confirmation timed out. Run `mesh-sync status`, check the AP’s Wi-Fi, then publish again or roll back.
- **Emergency stop** — on the Flint run `/etc/init.d/meshsync stop`. Wi-Fi keeps its last confirmed settings.

## Remove an AP

1. On the Flint's **Mesh Wi-Fi** page, select **Remove** next to the AP under **Synchronization**. The Flint stops managing and monitoring it. If it was the First AP (canary) and another AP is still enrolled, that AP is automatically promoted to First AP; if no APs remain, the next AP you enroll takes over that role.
2. On the AP's **Mesh node** page, select **Leave mesh**. This removes the Flint's two keys and the AP's enrollment (it is also available if an AP was paired but never enrolled). Steering on the AP goes back to usteer.

The AP keeps serving its current Wi-Fi settings. Its node ID and chosen networks stay, so you can pair it again later the normal way. Over SSH the same steps are `uci delete meshmon.<id> && uci commit meshmon && /etc/init.d/meshmon reload` on the Flint (clear `meshsync.local.canary` too if it pointed at that AP). On the AP, remove the two `command="/usr/bin/mesh-…` lines from /etc/dropbear/authorized_keys and delete /etc/mesh-sync/agent.json.

## Roll back or uninstall

Uninstalling leaves your Wi-Fi as it was last applied. Only the management and monitoring stop.

**Back to 0.6.0.** First run `mesh-sync roaming unmanaged`, `mesh-sync preview` and `mesh-sync publish` on the Flint. Run `mesh-sync steering shadow` on every node that used active mode. Then install the 0.6.0 APKs in the same order as an upgrade: Flint first. A 0.6.0 AP refuses a profile that carries roaming options, so the rollout stops visibly instead of half-applying them.

**Remove completely.** On every node, in this order:

```sh
mesh-sync steering shadow 2>/dev/null           # restores usteer if needed
/etc/init.d/meshmon stop 2>/dev/null; /etc/init.d/meshmon disable 2>/dev/null
/etc/init.d/meshsync stop; /etc/init.d/meshsync disable
apk del luci-app-mesh luci-app-mesh-ap mesh-controller mesh-sync mesh-agent   # Flint
apk del luci-app-mesh-ap mesh-sync mesh-agent                                 # each AP
```

On each AP, remove the two restricted keys, and keep your own administration keys:

```sh
grep -v -e '/usr/bin/mesh-agent ' -e '/usr/bin/mesh-sync receive' /etc/dropbear/authorized_keys > /tmp/ak \
  && cat /tmp/ak > /etc/dropbear/authorized_keys && rm /tmp/ak
```

Optionally delete the leftover state: `/etc/config/meshsync`, `/etc/mesh-sync`, plus `/etc/config/meshmon` and `/etc/meshmon.key` on the Flint. These may contain the Wi-Fi password, so delete them instead of keeping copies. On the Flint, run `/etc/init.d/rpcd restart` and refresh LuCI.

Further reading in the repository’s docs folder: INSTALL.md, UPGRADE.md, STEERING.md, RADIO.md and TOOLS.md.
