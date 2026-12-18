# Centralized Wi-Fi profile sync · 0.9.0

`mesh-sync` keeps one shared Wi-Fi profile (SSID, security mode, passphrase, and optional 802.11r/k/v fast-roaming options) synchronized across the controller and every enrolled wired AP. For everyday LuCI management see [GUIDE.md](GUIDE.md) and [LUCI.md](LUCI.md); this document covers the CLI workflow, guarantees, and recovery.

**Use wired administration.** Publishing reloads wireless on changed nodes and can briefly disconnect clients. Confirmation verifies `netifd` and `hostapd` state over SSH — always check real client association and DHCP after credential changes.

## Profile scope

- **Managed keys:** `ssid` (1–32 bytes), `encryption` (`psk2`, `psk2+ccmp`, `sae-mixed`, `sae`), `key` (8–63 printable ASCII characters), and optional roaming keys (`ieee80211r`, `mobility_domain`, `ft_over_ds`, `ft_psk_generate_local`, `ieee80211k`, `bss_transition`).
- **Untouched by shared profile sync:** Channel, width, transmit power, country, bridges/VLANs, DHCP, and any Wi-Fi sections not listed in each node's `meshsync.local.target` (such as guest, IoT, or hidden recovery SSIDs). Per-AP channel, bandwidth (`htmode`), TX power, and country can be changed individually via `mesh-sync radio-set` or **Status → Mesh topology → Radio advice → Edit** (see [RADIO.md](RADIO.md)).
- **Eligibility:** Targets must be named, enabled, non-hidden `wifi-iface` sections in `ap` mode without multi-key options (`key1`, `sae_password`, `wpa_psk_file`, `wpa_psk`).

## CLI commands

On any node:

```sh
mesh-sync list                       # list AP wifi-iface sections without keys
mesh-sync steering                   # show current steering mode (shadow or active)
mesh-sync steering active|shadow     # toggle active steering locally (manages usteer)
mesh-sync pair                       # advertise for 3 minutes and print a one-time pairing code (AP only)
mesh-sync abort                      # cancel/restore a pending local sync change immediately
```

On the controller:

```sh
mesh-sync init <section>             # initialize revision 0 once from a local target section
mesh-sync edit                       # edit draft SSID, security, and hidden passphrase
mesh-sync roaming [on|off|unmanaged|set key=value ...]
mesh-sync preview                    # validate proposal on First AP, peers, and controller
mesh-sync publish                    # roll out previewed draft as the next revision
mesh-sync rollback                   # restore previous SSID/security as a new revision
mesh-sync status                     # show desired revision and per-AP state
mesh-sync radios [node]              # list managed radios, channels, widths and allowed blocks
mesh-sync radio-set <node> <radio> <ch|auto> <htmode> [txpower|auto|-] [country|auto|-]   # set one AP radio's channel, width, TX power, and country with auto-rollback
```

## Rollout order and safety

1. **Canary first:** Every rollout applies to the First AP (`meshsync.local.canary`), waits for confirmation (polling up to 48 s), then proceeds to the other enrolled APs, and updates the controller last.
2. **90-second auto-rollback:** Before writing `/etc/config/wireless`, an AP saves a private snapshot in `/etc/mesh-sync/agent.json`. Its local 3-second watchdog (`guard-loop`) restores the prior settings automatically if confirmation misses the 90 s deadline or if the AP reboots with a pending transaction. Independent local edits made during the window are preserved by re-staging only the managed keys.
3. **Offline & inactive handling:** An `offline` non-canary peer or an `inactive` non-canary peer (matching config whose radio is down, e.g. `wifinet3:radio-down`) does not block the rest of the rollout; the 30 s controller reconciliation loop catches it up automatically when it recovers. An `offline` or `inactive` First AP still halts a new revision until it verifies.
4. **Drift protection:** Local edits to managed keys at the same revision report `local-drift`; review and publish a new revision to overwrite intentionally.

## Manual key provisioning (without UDP pairing)

If you prefer not to use UDP 45791 pairing, generate `/etc/mesh-sync/key` on the controller (`dropbearkey -t ed25519 -f /etc/mesh-sync/key`) and append its public key to `/etc/dropbear/authorized_keys` on each AP with:

```text
command="/usr/bin/mesh-sync receive",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty ssh-ed25519 REPLACE_WITH_PUBLIC_DATA
```

Keep `/etc/mesh-sync` (`0700`) and router backups private — they hold the sync key and Wi-Fi passphrase.

## Recovery & removal

- **Emergency stop:** Run `/etc/init.d/meshsync stop` on the controller (then on an AP if needed). Wi-Fi retains its last confirmed settings.
- **Remove an AP:** Use **Remove** on **Network → Mesh Wi-Fi** (automatically promotes another enrolled AP to First AP if the canary was removed), then **Leave mesh** on the AP's **Mesh node** page.
- **Package upgrades:** `mesh-sync` intentionally has no automatic `post-upgrade` restart hook so an upgrade can never interrupt a 90 s confirmation window; restart `/etc/init.d/meshsync restart` once `mesh-sync status` shows no rollout in progress.
