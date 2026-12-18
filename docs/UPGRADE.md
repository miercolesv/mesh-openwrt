# Upgrade to mesh-openwrt 0.8.0

0.8.0 upgrades the roaming engine with Deco/ASUS-inspired steering controls, moves everyday AP and client administration into LuCI, adds DHCP device naming, and fixes real-OpenWrt `musl` and `rpcd` issues. **Shadow mode stays the default after the upgrade.** No Wi-Fi setting changes until you publish a new profile.

| Area | What changes in 0.8.0 |
| --- | --- |
| Active roaming engine | Exact live BTM dialog-token correlation (5 s response / 10 s association deadlines), adaptive per-client RSSI and gain thresholds, ASUS-style sticky-client freeze (300 s when RSSI moves < 3 dB after 3 failed attempts, immediate unfreeze on movement), uplink-speed and hop-depth scoring, multi-candidate BTM (up to 3 ranked targets), gentle 5 GHz → 2.4 GHz emergency fallback (at ≤ −80 dBm), critical-RSSI transfer override, and selectable sensitivity profiles (`Sensitive` / `Normal` / `Lazy`). See [STEERING.md](STEERING.md). |
| Per-client controls & DHCP names | Topology, Clients, and Roaming resolve `/tmp/dhcp.leases` hostnames and IPs. Select **Rule** on any device to name it, disable mesh steering, or pin a preferred AP. |
| Full AP editing in LuCI | **Network → Mesh Wi-Fi** adds **Edit** on every node (label, wired parent with cycle check, uplink port, `min_mbps`, roaming maintenance, First AP promotion), automatic First AP promotion when removing the current canary while other APs remain, one-click **Apply** for learned wired paths, per-AP steering mode visibility + mismatch warnings, and **Reconnect monitoring / streams** (no SSH needed). |
| AP node page | **Leave mesh** works even for paired-but-not-yet-enrolled APs; background `mesh-radio` survey errors from `survey.log` are surfaced in LuCI. |
| Real-OpenWrt reliability fixes | Fixed `musl` `RE_DUP_MAX` (255) regex failure in 802.11k neighbor-list distribution, dynamic reload of `/var/run/mesh-sync/neighbors.json` in `mesh-agent`, OpenWrt `25.12.*` hostapd PHY rate normalization (not just `25.12.6`), active-mode request counting in `walk_report.py`, and dynamic version lookup in `bundle.sh`. |

## Order

Upgrade the Flint (controller) first, then each AP, then reconnect monitoring once. The 0.8.0 controller remains backwards-compatible with 0.7.0 agents during the rollout. Use wired management and wait until `mesh-sync status` shows no rollout in progress.

### From the release ZIP (`mesh-0.8.0.zip`)

Check the APKs against `SHA256SUMS`, then run from the extracted `mesh-0.8.0` folder (replace the addresses and skip any AP you don't have):

```sh
sh install-node.sh --controller --restart 192.0.2.1   # Flint 2
sh install-node.sh --restart 192.0.2.2                # AP 1
sh install-node.sh --restart 192.0.2.3                # AP 2
sh install-node.sh --restart 192.0.2.4                # AP 3
ssh root@192.0.2.1 '/etc/init.d/meshmon restart && mesh-sync status'
```

`install-node.sh` verifies SHA-256 hashes, copies the APKs with `scp -O`, installs `ucode-mod-socket`, `ucode-mod-digest`, and `ucode-mod-uloop` from the signed OpenWrt feeds, installs the packages, and restarts `meshsync` on configured nodes.

### From the signed feed

On the Flint first, then each AP:

```sh
apk update && apk upgrade mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh   # Flint
apk update && apk upgrade mesh-agent mesh-sync luci-app-mesh-ap                                 # each AP
```

Once `mesh-sync status` shows no rollout in progress, restart `meshsync` on each node (`[ -z "$(uci -q get meshsync.local.id)" ] || /etc/init.d/meshsync restart`), then select **Reconnect monitoring** on the Flint's **Mesh Wi-Fi** page (or run `/etc/init.d/meshmon restart`).

Refresh LuCI with Ctrl+F5 (or sign out and back in if a menu or ACL changed).

## Verify

On the Flint:

```sh
mesh-sync status
ubus call meshmon roaming | jsonfilter -e '@.mode' -e '@.profile' -e '@.sources' -e '@.excluded'
```

Expect every AP to be `verified` at the current revision, `profile` to be `normal` (unless changed), and `excluded` to be empty. Existing keys, targets, revisions, and canary carry over with no re-pairing or republishing required.

## Roll back

- **To 0.7.0:** Reinstall the 0.7.0 APKs controller-first, then APs, and restart `meshmon` and `meshsync`. Remove any `config client` sections in `/etc/config/meshmon` if desired (0.7.0 ignores them).
- **To 0.6.0:** First run `mesh-sync roaming unmanaged`, `mesh-sync preview`, and `mesh-sync publish` on the Flint, and `mesh-sync steering shadow` on every node using active mode. Then reinstall the 0.6.0 APKs controller-first. A 0.6.0 receiver refuses profiles containing roaming keys with `invalid-request`.
