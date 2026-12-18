# mesh-openwrt

One controller for every OpenWrt access point in the house. The main router (e.g. a GL.iNet Flint 2) manages the dumb wired APs (e.g. Cudy M3000 / WR3000H AX3000) and coordinates roaming between them. It runs on vanilla OpenWrt 25.12: no cloud, no reflashing and no extra daemons on the APs beyond a few ucode scripts.

**→ [Install and use guide](docs/GUIDE.md)**: from installation to everyday use, roaming, channel surveys, troubleshooting and removal.

![Mesh topology in LuCI, sample data](docs/img/topology.png)

## What it does

| Area | What you get |
| --- | --- |
| Manage APs | One shared SSID, security and 802.11r/k/v profile for every AP. Preview, then roll out to a first AP before the rest. Each AP restores its old settings by itself if a change isn't confirmed within 90 s. Edit AP names, wiring, expected speeds, maintenance and First AP role directly in LuCI, with automatic First AP promotion on removal. |
| Set up and add APs | All in LuCI: choose each node's networks, make the router the controller, discover and pair APs with a one-time code. Each AP gets two restricted keys and no shell access. |
| Monitor | Live topology, negotiated link speeds, wired paths learned from the bridges (with one-click apply), DHCP device names & IPs, per-AP steering mode visibility, clients and airtime. Alerts for slow links, weak clients and APs that aren't serving. |
| Roam | Shadow mode (default) records what the policy would do while usteer stays in charge. Opt-in active mode makes the controller the only steering authority: APs measure clients with beacon reports, and the controller uses Deco/ASUS-inspired steering (exact BTM dialog correlation, sticky-client freeze, adaptive per-client thresholds, uplink & hop-aware multi-candidate BTM, selectable sensitivity profiles, per-client exclusions/preferred APs, and gentle 5 GHz → 2.4 GHz emergency fallback). |
| Channels | Change any AP's channel, bandwidth (20/40/80/160 MHz), TX power, and country centrally from the controller's **Radio advice** tab (or `mesh-sync radio-set`), with live regulatory/block validation and automatic rollback if `hostapd` fails. `mesh-radio survey` measures a radio and ranks alternatives without changing channels automatically. |
| Diagnose | `mesh-diag` shows radio, hostapd, sync, service and resource state, and is safe to share. |

## Quick start

From a Linux or macOS computer with OpenSSH, in the extracted release folder (`mesh-0.9.0.zip`):

```sh
sh install-node.sh --controller 192.0.2.1   # the router: controller, agent, LuCI
sh install-node.sh 192.0.2.2                # each AP: agent and sync receiver
```

`install-node.sh` checks every APK against SHA256SUMS, copies it with `scp -O` and installs it with its dependencies from the signed OpenWrt feeds. The rest happens in LuCI:

1. On each node, **Network → Mesh node**: choose its ID and main Wi-Fi networks.
2. On the router, **Network → Mesh Wi-Fi**: **Set up this router as controller**.
3. Start discovery there, select **Start pairing** on an AP, paste its code and enroll it. The first AP receives the router's settings as revision 1.

The [guide](docs/GUIDE.md) walks through it.

![Mesh node page on an AP, sample data](docs/img/node.png) Upgrading from 0.8.0 or earlier? See [UPGRADE.md](docs/UPGRADE.md).

The APKs in the bundle are unsigned development builds, installed with `--allow-untrusted`. Use only packages you built yourself or checked against SHA256SUMS. The package feed below is signed and needs neither.

## Install from the feed

The same packages are published as a signed apk feed on the [`feed` branch](https://github.com/miercolesv/mesh-openwrt/tree/feed), for OpenWrt 25.12 (apk-tools v3). Add it once on each node, from a computer with SSH:

```sh
ssh root@192.0.2.1 'wget -qO- https://raw.githubusercontent.com/miercolesv/mesh-openwrt/main/tools/add-feed.sh | sh'
```

[`add-feed.sh`](tools/add-feed.sh) installs the feed's public key as `/etc/apk/keys/mesh-feed.pem`, adds `https://raw.githubusercontent.com/miercolesv/mesh-openwrt/feed/packages.adb` to `/etc/apk/repositories.d/customfeeds.list` (only once, however often it runs), lets packages installed earlier from `.apk` files follow the feed, and runs `apk update`. It installs nothing. Then, on the node:

```sh
apk add mesh-agent mesh-sync luci-app-mesh-ap                                   # each AP
apk add mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh     # the router
```

Dependencies come from the normal OpenWrt feeds. Setup continues in LuCI as in the quick start.

## Update

```sh
apk update && apk upgrade
```

A plain `apk upgrade` also upgrades OpenWrt's own packages. To update only mesh-openwrt, name the packages: `apk upgrade mesh-agent mesh-sync luci-app-mesh-ap` (plus `mesh-controller luci-app-mesh` on the router). Update the router first, then the APs, as in the [guide](docs/GUIDE.md#update). The router's monitoring restarts by itself. The sync service does not, so that an update can never cut into a rollout. Once `mesh-sync status` on the router shows no rollout in progress, restart it on each node that has a mesh ID: `[ -z "$(uci -q get meshsync.local.id)" ] || /etc/init.d/meshsync restart`.

apk only installs a higher version. Every published release has a new `-rN`, and publishing refuses a version that isn't higher (see [Build and test](#build-and-test)).

## Documentation

| Guide | Covers |
| --- | --- |
| [GUIDE.md](docs/GUIDE.md) | Install and use, start to finish |
| [UPGRADE.md](docs/UPGRADE.md) | Upgrading to 0.9.0, what changed, rolling back |
| [INSTALL.md](docs/INSTALL.md) | Detailed install, adding the attic AP, bootstrapping a new house |
| [STEERING.md](docs/STEERING.md) | Fast-roaming profile and active steering |
| [RADIO.md](docs/RADIO.md) | Channel surveys and advice |
| [TOOLS.md](docs/TOOLS.md) | `mesh-diag`, walk-test reports, trace sanitizer, host build |
| [SYNC.md](docs/SYNC.md) · [LUCI.md](docs/LUCI.md) · [DISCOVERY.md](docs/DISCOVERY.md) | Profile sync, LuCI management, pairing |
| [LIVE.md](docs/LIVE.md) · [ROAMING.md](docs/ROAMING.md) · [TRIAL.md](docs/TRIAL.md) | Monitoring, shadow policy, one-client trial |
| [SNAPSHOT.md](docs/SNAPSHOT.md) | Agent stream format v1–v4 |
| [HANDOUT.md](docs/HANDOUT.md) | Deployment status, AP layout, walk-test worksheet |

## Packages

| Package | Installed on | Contents |
| --- | --- | --- |
| mesh-agent | Every node | [mesh-agent](packages/mesh-agent/files/mesh-agent) telemetry stream (and beacon-report measurement in active mode), [mesh-diag](packages/mesh-agent/files/mesh-diag), [mesh-radio](packages/mesh-agent/files/mesh-radio) |
| mesh-sync | Every node | [Profile controller and AP receiver](packages/mesh-sync/files/main.uc): preview, publish, verify, roll back, pairing, steering requests, neighbour lists |
| mesh-controller | Router | [Stream validator and cache](packages/mesh-controller/files/mesh-controller), [roaming policy](packages/mesh-controller/files/mesh-roam) |
| luci-app-mesh | Router | [Topology, clients, roaming and radio views](packages/luci-app-mesh/files/mesh.js), [management page](packages/luci-app-mesh/files/manage.js), rpcd backends |
| luci-app-mesh-ap | Every node | [Mesh node page](packages/luci-app-mesh-ap/files/node.js): node ID and networks, pairing, steering mode, survey, diagnostics; [rpcd backend](packages/luci-app-mesh-ap/files/meshnode) |

Dependencies come from the standard OpenWrt feeds: ucode with the fs, ubus, uci, nl80211, uloop, socket and digest modules, plus dropbear, LuCI and rpcd-mod-ucode.

![Roaming in active mode, sample data](docs/img/roaming.png)

## Try it without hardware

```sh
python3 tools/observe.py --demo                     # replay synthetic agent snapshots
python3 tools/preview.py && open build/demo.html    # offline LuCI preview (xdg-open on Linux)
```

The preview runs the production LuCI views against simulated data. To read a real AP over SSH without installing anything, run `python3 tools/observe.py hall=root@192.0.2.2`. Raw captures (`--jsonl`) contain SSIDs and MAC addresses. Pass them through `tools/sanitize.py` before sharing.

## Build and test

On Linux (Debian or Ubuntu packages listed in [TOOLS.md](docs/TOOLS.md#host-build-ui-check-and-kvm-tests)):

```sh
PREFIX=$HOME/mesh-host tools/build-host-tools.sh    # libubox, uci, ucode at the 25.12.6 pin, apk-tools
export PATH=$HOME/mesh-host/bin:$PATH LD_LIBRARY_PATH=$HOME/mesh-host/lib UCLIB=$HOME/mesh-host/lib/ucode
python3 -m unittest discover -s tests                # mocks only, never contacts a router
APK=$HOME/mesh-host/bin/apk tools/build-apk.sh       # noarch APKs into dist/
tools/bundle.sh                                      # dist/mesh-0.9.0.zip
APK_DIR=dist tools/install-node.sh --controller 192.0.2.1
```

The signed feed is published by the `feed` job of the [workflow](.github/workflows/ci.yml): on every push to main, after the tests pass, it checks whether the version in `tools/build-apk.sh` is higher than the feed's. If it is, it runs [tests/feed-vm.sh](tests/feed-vm.sh) on an emulated OpenWrt 25.12.6 router, signs `packages.adb` with the `FEED_SIGNING_KEY` repository secret and pushes the `feed` branch. Otherwise it publishes nothing. To release:

```sh
STAGING_DIR_HOST=<sdk>/staging_dir/host sh tools/publish-feed.sh --bump    # raises -rN above the feed's and commits "Release ..."
git push origin main                                                        # CI tests, signs and publishes
```

[keys/mesh-feed.pem](keys/mesh-feed.pem) is the public half of the signing key. The private half is kept outside the repository, in `~/.config/mesh-feed/mesh-feed.key` and the repository secret. `tools/publish-feed.sh` refuses a version that isn't higher than the feed's and a key that doesn't match the public key. It checks the signed index against the public key before pushing. The previous release's packages stay on the branch for one release, because raw.githubusercontent.com can serve the old index for a few minutes. Without CI, the same script publishes from your machine: `STAGING_DIR_HOST=<sdk>/staging_dir/host sh tools/publish-feed.sh`. `tests/feed-vm.sh` uses a throwaway clone, key and local remote. It adds the feed on a QEMU router, installs, publishes a higher release, upgrades, and checks that a changed or re-signed index is rejected.

`python3 tools/check-ui.py` drives the offline preview in Chromium with Playwright on desktop and phone widths. Set `LUCI_THEME` to a LuCI theme directory for a styled preview.

For a full multi-router end-to-end test on real OpenWrt 25.12.6 VMs (QEMU/KVM with `mac80211_hwsim` radios, real `hostapd`, `wpa_supplicant`, `rpcd`, `dropbear`, and virtual Ethernet links):

```sh
sh tests/mesh-vm.sh              # boots flint + hall + floor1 and runs the full integration suite
KEEP=1 sh tests/mesh-vm.sh       # leaves all 3 routers running (LuCI on http://127.0.0.1:8031)
```

## Status

Verified by 97 automated unit/integration tests, offline Chromium Playwright checks (1280 px and 375 px), and the 3-router real OpenWrt 25.12.6 QEMU/KVM suite ([mesh-vm.sh](tests/mesh-vm.sh)) covering pairing, SSID + 802.11r/k/v sync, bridge FDB inference, LuCI admin RPCs, active steering, 802.11k neighbor distribution, real `wpa_supplicant` client DHCP/rules/multi-candidate BTM, `mesh-radio` surveys, and `mesh-diag` (~14 MiB PSS on controller, ~4.2 MiB PSS on APs). Hardware walk tests on the Flint 2 and 3× Cudy AX3000 APs are the next step to tune sensitivity profiles and measure real client roam gaps.
