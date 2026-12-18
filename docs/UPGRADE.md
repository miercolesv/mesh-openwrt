# Upgrade to mesh-openwrt 0.9.0

0.9.0 adds centralized per-AP channel and bandwidth (20 / 40 / 80 / 160 MHz) control directly from the controller's LuCI and CLI — with live regulatory/block validation (preventing invalid combinations such as channel 149 + 160 MHz) and automatic rollback if `hostapd` fails to start. **Shadow mode stays the default after the upgrade.** No Wi-Fi setting changes until you explicitly apply one.

| Area | What changes in 0.9.0 |
| --- | --- |
| Centralized radio control (`mesh-sync`, `luci-app-mesh`) | **Status → Mesh topology → Radio advice** now shows each AP radio's `htmode`/MHz width (and any down/`no-hostapd` radios), a **Refresh radios** button, an **Edit** modal per radio with live width→channel regulatory filtering and DFS warnings, and **Apply ch N** buttons on measured survey recommendations. CLI adds `mesh-sync radios [node]` and `mesh-sync radio-set <node> <radio> <ch\|auto> <htmode>`. |
| Safety & auto-rollback | Reuses the existing `/etc/mesh-sync/key` restricted SSH channel (no re-pairing). Rejects invalid channel/width blocks before editing `/etc/config/wireless`, preserves valid DFS CAC checks (~60 s), rolls back automatically within 10 s if `hostapd` fails to start, and refreshes 802.11k neighbor reports across all APs in active steering mode. |
| Included from 0.8.0 | Deco/ASUS-inspired roaming engine (sensitivity profiles, exact BTM `dialog-token` tracking, adaptive thresholds, sticky-client freeze, uplink/hop scoring, multi-candidate BTM, 5→2.4 GHz emergency fallback, per-client rules), DHCP hostnames/IPs, full AP **Edit** modal, one-click **Apply** learned wiring, canary auto-promotion on removal, and OpenWrt `25.12.*` `musl`/`rpcd` fixes. |

## Order

Upgrade the Flint (controller) first, then each AP, then reconnect monitoring once. Both controller and APs need `0.9.0-r1` for remote channel/width editing; older `0.8.0`/`0.7.0` APs keep monitoring and SSID sync working normally during the rollout. Use wired management and wait until `mesh-sync status` shows no rollout in progress.

### From the release ZIP (`mesh-0.9.0.zip`)

Check the APKs against `SHA256SUMS`, then run from the extracted `mesh-0.9.0` folder (replace the addresses and skip any AP you don't have):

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
mesh-sync radios
ubus call meshmon roaming | jsonfilter -e '@.mode' -e '@.profile' -e '@.sources' -e '@.excluded'
```

Expect every AP to be `verified` at the current revision, `mesh-sync radios` to list every AP's managed radios, `profile` to be `normal` (unless changed), and `excluded` to be empty. Existing keys, targets, revisions, and canary carry over with no re-pairing or republishing required.

## Roll back

- **To 0.8.0:** Reinstall the 0.8.0 APKs controller-first, then APs, and restart `meshmon` and `meshsync`. Existing radio channels/widths stay as configured in `/etc/config/wireless`.
- **To 0.7.0:** Reinstall the 0.7.0 APKs controller-first, then APs, and restart `meshmon` and `meshsync`. Remove any `config client` sections in `/etc/config/meshmon` if desired (0.7.0 ignores them).
- **To 0.6.0:** First run `mesh-sync roaming unmanaged`, `mesh-sync preview`, and `mesh-sync publish` on the Flint, and `mesh-sync steering shadow` on every node using active mode. Then reinstall the 0.6.0 APKs controller-first. A 0.6.0 receiver refuses profiles containing roaming keys with `invalid-request`.
