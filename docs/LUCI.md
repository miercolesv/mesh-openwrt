# LuCI pages and permissions · 0.9.0

`mesh-openwrt` provides three native LuCI views using the installed OpenWrt theme with no custom stylesheets:

| Page | Package | Installed on |
| --- | --- | --- |
| **Status → Mesh topology** | `luci-app-mesh` | Controller (Flint 2) |
| **Network → Mesh Wi-Fi** | `luci-app-mesh` | Controller (Flint 2) |
| **Network → Mesh node** | `luci-app-mesh-ap` | Every node (controller + APs) |

If a menu entry does not appear after installing or upgrading, sign out of LuCI and sign back in (the post-install hook clears `/tmp/luci-indexcache*` and reloads `rpcd`).

## Status → Mesh topology

Polls `meshmon.status` (and `meshmon.roaming` on the Roaming tab) every 3 seconds.

- **Topology:** Shows every node's configured path, uplink port and negotiated speed, reporting status (`online`, `partial`, `stale`, `waiting`), steering mode (`active`/`shadow`), sync result, and alerts (`Below N Mbps`, `Uplink down`, `Check uplink port`, `Weak signal`, `Roaming paused`). Select any node to inspect its radios, 30-sample airtime sparklines, Ethernet links, and connected stations. **Learned wired paths** compares Linux bridge FDB evidence against saved wiring and offers a one-click **Apply** button when they differ.
- **Clients:** Combined client list across all reporting APs sorted weakest RSSI first, showing DHCP hostnames and IPs (from `/tmp/dhcp.leases`), PHY TX/RX rates, and active steering rules. Select **Rule** on any device to give it a friendly name, disable mesh steering, or pin a preferred AP.
- **Roaming:** Shows shadow or active mode, steering-mode mismatch warnings, **Sensitivity** profile selector (`Sensitive` / `Normal` / `Lazy`), **Reconnect streams** button, per-client decisions with adaptive limits (`T / D`) and `2.4G fallback` tags, submitted transition requests, and recent outcomes.
- **Radio advice:** Shows every AP's radios (including channel, `htmode`/MHz width, busy%, co-channel overlap, and any down/`no-hostapd` radios), a **Refresh radios** button, and an **Edit** button per radio to change channel and bandwidth centrally with live regulatory/block filtering and automatic rollback. Also shows streamed `mesh-radio` surveys (with one-click **Apply ch N** for better candidates) and local JSON upload comparison. Never changes channels automatically.

## Network → Mesh Wi-Fi

- **First run:** Guides you to pick the controller's Node ID and Wi-Fi targets on **Network → Mesh node**, then **Set up this router as controller** generates the two restricted Ed25519 keys and saves the baseline profile (revision 0). Enrolling the first AP makes it the First AP (canary) and publishes revision 1.
- **Shared profile:** Edit SSID, encryption (`psk2`, `psk2+ccmp`, `sae-mixed`, `sae`), optional passphrase rotation (never echoed back to the browser), and **Fast roaming (802.11r/k/v)** (`Keep`, `On`, `Off`, `Leave to each AP`, optional 4-hex-digit mobility domain). **Preview** checks all APs before **Apply** (valid 5 minutes); **Rollback** restores the immediately preceding credentials as a new revision while preserving roaming settings.
- **Synchronization:** Lists each AP's role, live steering mode, pause state, revision, sync result, and age.
  - **Edit** opens a modal to update Display name, Wired parent (with cycle check), AP uplink port, Expected uplink speed (`min_mbps`), Roaming maintenance (`roam_disabled`), and **First AP (canary)** promotion.
  - **Remove** removes an AP from controller management and monitoring; if it was the First AP and another enrolled AP remains, that AP is automatically promoted to First AP.
  - Below the table: **Roaming sensitivity** selector and **Reconnect monitoring** button (restarts `meshmon` without SSH).
- **Revision history:** Last 20 desired revisions (metadata only, no passphrases).
- **Discover & Enroll:** Opens a 3-minute UDP 45791 discovery window (plus passive `usteer` IPv4 hints), pairs with a one-time code, checks target sections with a dummy profile, and enrolls after confirmation.

## Network → Mesh node (every node)

- **This node:** Set the Node ID (locked after enrollment) and tick which named, protected, non-hidden Wi-Fi sections the controller may manage.
- **Pair with the controller** (APs only): **Start pairing** displays a 3-minute one-time code; **Leave mesh** removes the controller's two forced-command keys and enrollment state (also available if an AP was paired but never enrolled) while keeping Wi-Fi serving.
- **Roaming steering:** Toggle this node between **Shadow** (`usteer` in charge) and **Active** (stops/disables `usteer` and remembers its prior state).
- **Channel survey:** Trigger `mesh-radio survey` on any supported radio (with confirmation modal) and display any failure reported in `survey.log`.
- **Diagnostics:** Run read-only `mesh-diag` directly in the browser (redacted, safe to share).

## RPCs and ACLs

- `luci-app-mesh` (read-only): `meshmon.status`, `meshmon.roaming`.
- `luci-app-mesh-admin`: `meshsync.summary` (read) and `meshsync.submit`, `meshsync.result`, `meshsync.setup`, `meshsync.edit_node`, `meshsync.client_rule`, `meshsync.set_roam`, `meshsync.reconnect` (write).
- `luci-app-mesh-ap`: `meshnode.status`, `meshnode.diag` (read) and `meshnode.configure`, `meshnode.pair`, `meshnode.steering`, `meshnode.survey`, `meshnode.leave` (write).

Long-running sync jobs (`preview`, `publish`, `rollback`, `probe`, `enroll`, `discover`, `close`, `remove`, `radio-list`, `radio-set`) execute asynchronously in the `meshsync` controller worker so radio reloads never block `rpcd`.
