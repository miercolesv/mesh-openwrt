# Install mesh-code 0.7.0 on OpenWrt 25.12.6

Choose the path that matches the Flint. A brand new attic AP can join an existing controller without resetting the house.

| Starting point | Order |
| --- | --- |
| Flint already has a published profile, new WR3000H has no mesh packages | [1. Check the existing mesh](#1-check-the-existing-mesh) → [2. Install packages](#2-install-packages) → [3. Prepare the new AP](#3-prepare-the-new-ap) → [4. Pair and enroll](#4-pair-and-enroll) → [5. Verify](#5-verify) |
| All devices are new to mesh-code, using LuCI | Follow the [install and use guide](GUIDE.md#install-in-a-new-house). |
| All devices are new to mesh-code, command line only | [2. Install packages](#2-install-packages) → [6. Bootstrap a new house](#6-bootstrap-a-new-house). Section 6 tells you when to use sections 3–5. |

**Scope.** Start with vanilla OpenWrt, root SSH access, working package feeds and wired management. The Flint 2 is the only router and DHCP server. Each Cudy already bridges its APs to LAN, has a unique stable management IPv4 address and can reach the Flint. Pairing needs the same IPv4 subnet and broadcast domain. Configure these basics first. The packages do not convert a factory router into a dumb AP.

Keep usteer and existing 802.11k/v/r settings unchanged. Save a private configuration backup for each router before changing anything. Backups and /etc/mesh-sync may contain credentials. Never post those files, Wi-Fi keys or pairing codes. Use wired access in case an enrolled AP reloads Wi-Fi.

## 1. Check the existing mesh

**Flint SSH**

```sh
apk info -v | grep -E '^(mesh-|luci-app-mesh)'
mesh-sync status
ubus call meshmon roaming | jsonfilter -e '@.sources' -e '@.excluded'
```

If you see a desired revision such as 1, keep it. **Skip section 6.** Leave the existing IDs, keys, targets, canary and controller state alone. Do not initialize, publish or roll back just to add an AP. Wait for any active deployment to finish before restarting services.

### If an AP reports inactive

An AP whose settings already match the profile but which is not serving one of its targets reports `inactive` with the reason, for example `hall inactive wifinet3:radio-down`. From 0.7.0 that no longer queues the APs after it, so the Flint verifies and roaming keeps evaluating the healthy APs. With 0.6.0 on the Flint, an inactive hall still queues the Flint and excludes every AP from roaming. Upgrade the Flint first.

**AP SSH, 0.7.0 or later.** This makes no changes and omits SSIDs, passwords and MAC addresses, so the output is safe to share.

```sh
mesh-diag
```

The **Sync** block lists each target as `serving` or `PROBLEM` with the reason. **Check** explains it:

| Reason | Meaning |
| --- | --- |
| radio-down | The radio is not up. It may be switched off with `wifi down`, failed to start, or missing a driver. Run `logread -e netifd -e hostapd`. |
| radio-disabled | The radio is disabled in Network → Wireless. |
| radio-pending | netifd is still configuring it. Wait and repeat. |
| hostapd-dfs | A DFS channel availability check is running. This can take 60 seconds or more. |
| ssid-mismatch | hostapd serves a different SSID from the verified profile. |
| not-configured | The section is disabled, missing or not attached to a radio. |

In LuCI → Network → Wireless, check both intended main AP interfaces, their radio state and the SSID. On the original M3000 these were wifinet2 and wifinet3. Keep hidden recovery interfaces outside the target list. Don't remove a target just to clear the error. After recovery, allow one reconciliation pass of about 30 seconds, then run `mesh-sync status` on the Flint. Package installation on the new AP can go ahead at the same time.

## 2. Install packages

Use the extracted **mesh-0.7.0.zip** package bundle. It contains five unsigned development APKs, INSTALL.md, UPGRADE.md, the workstation helpers and SHA256SUMS. GitHub's source ZIP contains source files. To build the APKs yourself, follow [the SDK build steps](../README.md#packages) and use the files in dist/. Only use `--allow-untrusted` with local files from a trusted source. The bundled hashes check integrity. Install dependencies from the normal signed OpenWrt feeds.

| Device | Packages | Restart after upgrade |
| --- | --- | --- |
| Flint 2 | mesh-agent, mesh-controller, mesh-sync, luci-app-mesh | meshsync, meshmon, rpcd |
| M3000, first and second WR3000H | mesh-agent, mesh-sync | meshsync on existing APs. Section 3 starts it on a new AP. |

**Linux or macOS terminal** — open the extracted folder. `install-node.sh` checks each APK against SHA256SUMS, copies it with `scp -O`, installs the dependencies from the signed feeds and then the packages. `--controller` adds the Flint packages. `--restart` restarts the receiver on a node that already runs mesh-code.

Verify new SSH host fingerprints from the device through a trusted channel. If an address was reused from the Archer, investigate any changed fingerprint. Do not bypass host checking. If your SCP client lacks the legacy `-O` option, use a current OpenSSH client with legacy SCP support.

**Existing house with a new attic AP** — run one line at a time. Skip devices already fully on 0.7.0. Upgrade the Flint before any agent because older controllers reject v3 snapshots. The last restart reconnects the upgraded agents.

```sh
sh install-node.sh --controller --restart 192.0.2.1   # Flint
sh install-node.sh --restart 192.0.2.3                # floor1
sh install-node.sh --restart 192.0.2.2                # hall
sh install-node.sh 192.0.2.4                          # attic, new
ssh root@192.0.2.1 '/etc/init.d/meshmon restart && mesh-sync status'
ssh root@192.0.2.4
```

If the old nodes are already current, just run the attic install and SSH lines. Refresh LuCI with Ctrl+F5 after upgrading. Proceed to section 3.

**Entirely new house only** — use this block instead of the previous block, then jump to section 6.

```sh
sh install-node.sh --controller 192.0.2.1
sh install-node.sh 192.0.2.3
sh install-node.sh 192.0.2.2
sh install-node.sh 192.0.2.4
```

## 3. Prepare the new AP

**SSH on the new Cudy** — confirm the board and both installed packages. Find the wired uplink and the exact local Wi-Fi sections.

```sh
ubus call system board
apk info -v | grep -E '^(mesh-agent|mesh-sync)'
mesh-sync list
iw dev
for path in /sys/class/net/wan* /sys/class/net/lan* /sys/class/net/eth*; do
    [ "$(cat "$path/carrier" 2>/dev/null)" = 1 ] || continue
    echo "${path##*/} $(cat "$path/speed" 2>/dev/null) Mbps"
done
```

Use LuCI → Network → Wireless to create or enable two named personal Wi-Fi AP interfaces bridged to the intended LAN if necessary. Select one per band. On a clean AP the names may be default_radio0 and default_radio1. An open or disabled default interface is unsuitable. Use a protected profile such as WPA2-PSK with CCMP and an 8–63 character printable ASCII passphrase. Apply and wait for both radios to start. Confirm the names again with `mesh-sync list`, which also shows the hidden and disabled flags.

| Device | Previously selected main interfaces | Exclude |
| --- | --- | --- |
| Flint | default_radio0, default_radio1 | wifinet2 |
| hall and floor1 | wifinet2, wifinet3 | wifinet4 |
| attic | Inspect locally | All emergency, guest and unused interfaces |

**New AP only.** Replace the two example names with the UCI section names from the list, such as wifinet2 and wifinet3. Do not enter radio names, SSIDs or Linux interface names. For a fresh install on a different AP, also replace attic with floor1 or hall. Never clone the other WR3000H's identity or private keys.

```sh
ID=attic
BAND_A=REPLACE_FIRST_SECTION
BAND_B=REPLACE_SECOND_SECTION
(
    set -e
    case "$ID" in attic|hall|floor1) ;; *) echo 'Check AP ID'; exit 1 ;; esac
    [ "$BAND_A" != "$BAND_B" ] || exit 1
    if uci -q get meshsync.local >/dev/null || [ -e /etc/mesh-sync/agent.json ]; then
        echo 'Existing mesh state found. Inspect it before changing anything.'
        exit 1
    fi
    for s in "$BAND_A" "$BAND_B"; do
        [ "$(uci -q get wireless.$s.mode)" = ap ] || { echo "Check $s"; exit 1; }
        [ "$(uci -q get wireless.$s.hidden)" != 1 ] || exit 1
        [ "$(uci -q get wireless.$s.disabled)" != 1 ] || exit 1
        case "$(uci -q get wireless.$s.encryption)" in
            psk2|psk2+ccmp|sae|sae-mixed) ;;
            *) echo "Check encryption on $s"; exit 1 ;;
        esac
    done
    touch /etc/config/meshsync
    uci set meshsync.local=sync
    uci set meshsync.local.id="$ID"
    uci add_list meshsync.local.target="$BAND_A"
    uci add_list meshsync.local.target="$BAND_B"
    uci commit meshsync
    /etc/init.d/meshsync enable
    /etc/init.d/meshsync restart
    /etc/init.d/meshsync status
)
```

Expect a running receiver. If bootstrapping floor1 for the first time, return to section 6. Otherwise continue below.

## 4. Pair and enroll

1. On the Flint, open **LuCI → Network → Mesh Wi-Fi** over trusted HTTPS and select **Start discovery**. The window lasts three minutes.
2. On the new AP run `mesh-sync pair`. Leave the SSH terminal open. Keep the one-time code private.
3. In LuCI select the matching ID and IPv4 address. Set a label and the physical parent. For attic choose **flint** if wired directly or **floor1** if connected through the first WR3000H. Enter the actual child uplink such as wan if verified. The roaming evaluator requires a live mapped port on a WR3000H. A CPU port can show a misleading speed.
4. Paste the code into LuCI and select **Pair and check AP**. This grants restricted SSH access. The receiver checks the selected interfaces using a dummy profile.
5. Check every target. Cancel if any recovery interface appears. **Enroll AP** enables sync and sends the current published profile. A change can briefly interrupt Wi-Fi. Canceling leaves the restricted keys installed. Use **New paired AP → Check AP** to resume.

If no offer appears, verify the receiver is running, both devices use 0.6.0 or later, and the same trusted LAN carries IPv4 broadcasts on UDP 45791. A usteer hint alone does not establish pairing. See [trust and recovery](DISCOVERY.md#trust-and-recovery) for key conflicts and interrupted pairing.

## 5. Verify

**Flint SSH** — after about 30–60 seconds run

```sh
mesh-sync status
ubus call meshmon status | jsonfilter -e '@.nodes[*].id' -e '@.nodes[*].state'
ubus call meshmon roaming | jsonfilter -e '@.sources' -e '@.excluded'
```

Expect all four IDs to report verified at the current revision, including attic. Check **Status → Mesh topology** for live telemetry, negotiated speed and learned paths. A missing forwarding record can leave the inferred path unknown. For a verified port correction, use the actual AP interface name in place of wan below.

```sh
uci set meshmon.attic.port='wan'
uci commit meshmon
/etc/init.d/meshmon restart
```

Run the correction only if needed. Confirm association, DHCP and connectivity on each band. Check that the hidden recovery SSIDs remain independent. Wait for fresh samples and review excluded nodes before the [walk test](HANDOUT.md#walk-test). No active steering trial is needed.

## 6. Bootstrap a new house

**Command-line alternative.** From 0.7.0 the whole first-time setup can be done in LuCI: see [the guide](GUIDE.md#install-in-a-new-house). Use the steps below only without LuCI, on an uninitialized controller and new APs. Avoid this procedure on a Flint that already has revision 1.

1. Complete the fresh package installs in section 2. Run section 3 on floor1 with `ID=floor1`. On the Flint run `mesh-sync list`. Check that default_radio0 and default_radio1 are enabled, protected main APs with matching credentials. Adjust the example names throughout if necessary.
2. **Flint SSH** — set the first AP address and verified uplink. This block stops if existing configuration is found.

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
    mkdir -p /etc/mesh-sync
    chmod 700 /etc/mesh-sync
    dropbearkey -t ed25519 -f /etc/meshmon.key >/dev/null
    dropbearkey -t ed25519 -f /etc/mesh-sync/key >/dev/null
    for file in /etc/meshmon.key /etc/mesh-sync/key; do
        dropbearkey -y -f "$file" | awk '/^ssh-ed25519 / { print $1, $2 }'
    done
)
```

3. **floor1 SSH** — paste the two public lines in order. Never copy a private key. This block preserves unrelated authorized keys. The final command displays the AP host fingerprint for comparison on the Flint.

```sh
MON='ssh-ed25519 REPLACE_MONITOR_PUBLIC_DATA'
SYNC='ssh-ed25519 REPLACE_SYNC_PUBLIC_DATA'
(
    set -e
    umask 077
    case "$MON $SYNC" in *REPLACE*) echo 'Paste both public keys first'; exit 1 ;; esac
    [ "$MON" != "$SYNC" ] || exit 1
    AUTH=/etc/dropbear/authorized_keys
    touch "$AUTH"
    chmod 600 "$AUTH"
    if grep -qF "$MON" "$AUTH" || grep -qF "$SYNC" "$AUTH"; then
        echo 'Inspect existing trust entries first'; exit 1
    fi
    printf '\ncommand="/usr/bin/mesh-agent floor1 stream",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty %s\n' "$MON" >> "$AUTH"
    printf 'command="/usr/bin/mesh-sync receive",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty %s\n' "$SYNC" >> "$AUTH"
    dropbearkey -y -f /etc/dropbear/dropbear_ed25519_host_key | grep Fingerprint
)
```

4. **Flint SSH** — in the same session as step 2, confirm FIRST_IP still holds the AP address. Verify the offered fingerprint against floor1 before accepting it. Stop with Ctrl+C after two samples. If a password prompt appears, check the restricted key setup.

```sh
dbclient -T -i /etc/meshmon.key "root@${FIRST_IP}" /usr/bin/mesh-agent floor1 stream
```

5. **Flint SSH** — enable both services and initialize once from the chosen main Wi-Fi interface.

```sh
/etc/init.d/meshmon enable &&
/etc/init.d/meshmon restart &&
/etc/init.d/meshsync enable &&
/etc/init.d/meshsync restart &&
mesh-sync init default_radio0 &&
mesh-sync preview
```

6. Confirm floor1 and flint both report ready. Check the proposed profile, target names and changed interfaces. Only if correct, run on the Flint

```sh
mesh-sync publish
mesh-sync status
```

7. Once both verify, use sections 3 and 4 for hall and then attic, one at a time. Set the correct ID and targets on each. Finish with section 5. For failed changes, see [rollback and recovery](SYNC.md#rollback-and-recovery).
