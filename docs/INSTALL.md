# Install mesh-openwrt 0.8.0 on OpenWrt 25.12

Choose the path that matches your router. A new AP can join an existing controller without resetting the house.

| Starting point | Path |
| --- | --- |
| All devices are new to mesh-openwrt, using LuCI (recommended) | Follow [GUIDE.md](GUIDE.md#install-in-a-new-house) |
| Controller already has a published profile; adding a new AP | [1. Check the existing mesh](#1-check-the-existing-mesh) → [2. Install packages](#2-install-packages) → [3. Prepare the new AP](#3-prepare-the-new-ap) → [4. Pair and enroll](#4-pair-and-enroll) → [5. Verify](#5-verify) |
| All devices are new, command line only (no LuCI) | [2. Install packages](#2-install-packages) → [6. Bootstrap a new house](#6-bootstrap-a-new-house-cli-only-without-luci) |

**Scope.** Start with vanilla OpenWrt 25.12, root SSH access, working package feeds, and wired management. The main router (e.g. Flint 2) is the only router and DHCP server. Each AP (e.g. Cudy M3000 / WR3000H AX3000) already bridges its Wi-Fi to LAN, has a unique static LAN IPv4 address, and can reach the controller on the same IPv4 subnet and broadcast domain. The packages do not convert a factory router into a dumb AP.

Save a private backup of each router before making changes (**System → Backup / Flash firmware**). Backups and `/etc/mesh-sync` may contain Wi-Fi keys — keep them private.

## 1. Check the existing mesh

On the controller over SSH:

```sh
apk info -v | grep -E '^(mesh-|luci-app-mesh)'
mesh-sync status
ubus call meshmon roaming | jsonfilter -e '@.mode' -e '@.sources' -e '@.excluded'
```

If you already see a desired revision (such as `1`), keep it and **skip section 6**. Leave existing IDs, keys, targets, canary, and controller state alone.

### If an AP reports `inactive`

An AP whose settings match the profile but whose target interface is not serving reports `inactive` with the section and reason (e.g. `hall inactive wifinet3:radio-down`). It does not block the remaining APs from verifying. Run `mesh-diag` on that AP (or **Run diagnostics** on **Network → Mesh node**); the output omits SSIDs, passwords, and MACs.

| Reason | Meaning |
| --- | --- |
| `radio-down` | Radio is not up (`wifi down`, failed start, or missing driver). Check `logread -e netifd -e hostapd`. |
| `radio-disabled` | Radio is disabled in **Network → Wireless**. |
| `radio-pending` | `netifd` is still configuring the radio. Wait and retry. |
| `hostapd-dfs` | DFS channel availability check in progress (60 s or longer). |
| `ssid-mismatch` | `hostapd` serves a different SSID from the verified profile. |
| `not-configured` | Section is disabled, missing, or not attached to a radio. |

## 2. Install packages

| Device | Packages |
| --- | --- |
| Controller (Flint 2) | `mesh-agent`, `mesh-sync`, `luci-app-mesh-ap`, `mesh-controller`, `luci-app-mesh` |
| Each wired AP (Cudy AX3000) | `mesh-agent`, `mesh-sync`, `luci-app-mesh-ap` (omit `luci-app-mesh-ap` with `--no-luci` if LuCI is not installed) |

### Option A — From `mesh-0.8.0.zip`

Extract `mesh-0.8.0.zip` (five APKs, guides, workstation tools, and `SHA256SUMS`). From the extracted folder on Linux or macOS (replace the example addresses):

```sh
sh install-node.sh --controller 192.0.2.1   # Flint 2 (add --restart if upgrading)
sh install-node.sh 192.0.2.2                # AP 1
sh install-node.sh 192.0.2.3                # AP 2
sh install-node.sh 192.0.2.4                # AP 3
```

### Option B — From the signed apk feed

Add the feed once per node, then install with `apk add` (see [GUIDE.md](GUIDE.md#install-from-the-feed)).

## 3. Prepare the new AP

**In LuCI (recommended):** Open **Network → Mesh node** on the new AP, enter its unique Node ID (e.g. `hall`, `floor1`, `attic`), tick its two main Wi-Fi networks (one per band; leave guest, IoT, and hidden recovery networks unticked), and select **Save**.

**Command-line alternative (without LuCI):** Run `mesh-sync list` on the new AP to inspect named AP sections, confirm both target sections are enabled, non-hidden, and use `psk2`, `psk2+ccmp`, `sae`, or `sae-mixed` with an 8–63 character passphrase, then configure `meshsync`:

```sh
ID=attic
BAND_A=wifinet2
BAND_B=wifinet3
(
    set -e
    [ "$BAND_A" != "$BAND_B" ] || exit 1
    if uci -q get meshsync.local >/dev/null || [ -e /etc/mesh-sync/agent.json ]; then
        echo 'Existing mesh state found. Inspect it before changing anything.'
        exit 1
    fi
    touch /etc/config/meshsync
    uci set meshsync.local=sync
    uci set meshsync.local.id="$ID"
    uci add_list meshsync.local.target="$BAND_A"
    uci add_list meshsync.local.target="$BAND_B"
    uci commit meshsync
    /etc/init.d/meshsync enable
    /etc/init.d/meshsync restart
)
```

## 4. Pair and enroll

1. On the controller, open **LuCI → Network → Mesh Wi-Fi** over HTTPS and select **Start discovery** (3-minute window).
2. On the new AP, open **Network → Mesh node** and select **Start pairing** (or run `mesh-sync pair` over SSH). Keep the one-time code private.
3. On the controller, select the matching offer (verify ID and IPv4 address), set Display name, Wired parent, and optional AP uplink port (`wan` or `eth0`), paste the code, and select **Pair and check AP**.
4. Review the listed target interfaces in the confirmation dialog (cancel if a recovery or guest section appears), then select **Enroll AP**.

If no offer appears, check that both nodes are on the same IPv4 subnet and broadcast domain (UDP 45791) and inspect any warning on the AP's **Mesh node** page. See [DISCOVERY.md](DISCOVERY.md#trust-and-recovery) for interrupted pairing or key conflicts.

## 5. Verify

Wait 30–60 seconds, then check **Status → Mesh topology** on the controller (or run `mesh-sync status` and `ubus call meshmon status`):
- All nodes should show `verified` at the current revision and report `online` telemetry with expected Ethernet speeds.
- Under **Learned wired paths**, if the inferred parent or port differs from your saved wiring, select **Apply** (or adjust via **Edit** on **Network → Mesh Wi-Fi**).
- Verify a real client associates, gets DHCP, and browses on both 2.4 GHz and 5 GHz, and confirm hidden recovery SSIDs remain independent.

## 6. Bootstrap a new house (CLI only, without LuCI)

If you have LuCI on the controller, use [GUIDE.md](GUIDE.md#install-in-a-new-house) instead. Use these steps only on a headless controller with no existing mesh state:

1. Complete section 2 on all nodes and section 3 on the first AP (e.g. `floor1`). Confirm the controller's own main Wi-Fi sections with `mesh-sync list` (e.g. `default_radio0`, `default_radio1`).
2. On the controller, create `/etc/config/meshmon`, `/etc/config/meshsync`, and both restricted Ed25519 keys:

```sh
FIRST_IP=192.0.2.3
FIRST_PORT=wan
(
    set -e
    umask 077
    for f in /etc/config/meshmon /etc/config/meshsync /etc/mesh-sync/desired.json /etc/mesh-sync/agent.json /etc/meshmon.key /etc/mesh-sync/key; do
        [ ! -s "$f" ] || { echo "Existing state in $f. Stop."; exit 1; }
    done
    touch /etc/config/meshmon /etc/config/meshsync
    uci set meshmon.flint=node
    uci set meshmon.flint.host=local
    uci set meshmon.floor1=node
    uci set meshmon.floor1.host="$FIRST_IP"
    uci set meshmon.floor1.parent=flint
    uci set meshmon.floor1.port="$FIRST_PORT"
    uci set meshmon.floor1.sync=1
    uci commit meshmon
    uci set meshsync.local=sync
    uci set meshsync.local.id=flint
    uci set meshsync.local.controller=1
    uci set meshsync.local.canary=floor1
    uci add_list meshsync.local.target=default_radio0
    uci add_list meshsync.local.target=default_radio1
    uci commit meshsync
    mkdir -p /etc/mesh-sync && chmod 700 /etc/mesh-sync
    dropbearkey -t ed25519 -f /etc/meshmon.key >/dev/null
    dropbearkey -t ed25519 -f /etc/mesh-sync/key >/dev/null
    for file in /etc/meshmon.key /etc/mesh-sync/key; do
        dropbearkey -y -f "$file" | awk '/^ssh-ed25519 / { print $1, $2 }'
    done
)
```

3. On `floor1`, add the two forced-command public keys to `/etc/dropbear/authorized_keys` (see [SYNC.md](SYNC.md#manual-key-provisioning-without-udp-pairing)) and display its host fingerprint with `dropbearkey -y -f /etc/dropbear/dropbear_ed25519_host_key | grep Fingerprint`.
4. On the controller, verify the fingerprint once with `dbclient -T -i /etc/meshmon.key "root@${FIRST_IP}" /usr/bin/mesh-agent floor1 stream` (Ctrl+C after two samples), then initialize and publish revision 1:

```sh
/etc/init.d/meshmon enable && /etc/init.d/meshmon restart &&
/etc/init.d/meshsync enable && /etc/init.d/meshsync restart &&
mesh-sync init default_radio0 && mesh-sync preview && mesh-sync publish && mesh-sync status
```

5. Add the remaining APs one at a time using sections 3–5.
