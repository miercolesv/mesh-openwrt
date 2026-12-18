# Home mesh handout · 0.8.0

**OpenWrt 25.12 · 1× GL.iNet Flint 2 controller + 3× Cudy AX3000 wired APs**

Upgrade and pair APs independently of walk testing — see [INSTALL.md](INSTALL.md) for a fresh rollout or [UPGRADE.md](UPGRADE.md) for upgrading an existing mesh. Start in **shadow mode** with `usteer` enabled so you have a baseline before enabling active steering.

## Verification status

- **Automated & VM verification (passing on `0.8.0-r1`):**
  - 97 unit tests covering snapshots, sync, pairing, roaming policy (sensitivity profiles, dialog-token tracking, adaptive thresholds, sticky freeze, uplink/hop scoring, multi-candidate BTM, 5→2.4 GHz emergency fallback, client rules), radio surveys, diagnostics, and LuCI RPC endpoints.
  - LuCI desktop (`1280px`) and mobile (`375px`) Playwright checks in Chromium.
  - 3-router real OpenWrt 25.12.6 QEMU/KVM integration test (`tests/mesh-vm.sh`) with `mac80211_hwsim` radios, `wpad-mbedtls`, and a real `wpa_supplicant` client: pairing, enrollment, 802.11r/k/v publish, DHCP names, client rules, node editing, `mesh-radio` v4 survey streaming, active-mode multi-candidate BTM steering with live dialog-token correlation, canary auto-promotion on node removal, and memory budgets (~14.0 MiB PSS controller, ~4.2 MiB PSS AP).
- **Pending real hardware verification (Flint 2 + 3× Cudy AX3000):**
  - Physical walk-test baseline (`usteer` shadow vs `mesh-openwrt` active steering) with `roam_probe.py` and `walk_report.py`.
  - Real `mt76` channel survey counters and scan interruption timing via `mesh-radio survey`.
  - Real-world client BTM behavior across phones/laptops on the three profiles (`sensitive`, `normal`, `lazy`).

## Layout and Wi-Fi ownership

The Flint 2 routes traffic, runs the controller and provides Wi-Fi. All three Cudy AX3000 units run as dumb wired APs in bridge mode.

| Node | Location and device | Upstream path | Managed Wi-Fi sections |
| --- | --- | --- | --- |
| `flint` | Ground floor, living room · Flint 2 | Root | `default_radio0`, `default_radio1` |
| `hall` | Ground floor, entrance hall · Cudy M3000 | Direct to Flint | `wifinet2`, `wifinet3` |
| `floor1` | First floor · Cudy WR3000H | Direct to Flint (2.5 Gbps) | `wifinet2`, `wifinet3` |
| `attic` | Attic · Cudy WR3000H | Direct to Flint or cascaded via `floor1` | Inspect locally before enrollment |

Only the main dual-band network is shared. Keep each node's hidden emergency SSID (and any guest/IoT networks) outside sync. **Never copy the Flint's section list to the Cudys** — each AP picks its own sections on **Network → Mesh node** (or via `uci add_list meshsync.local.target=...`).

Check uplink speeds in **Status → Mesh topology → Overview** before each walk test. If a gigabit cable drops to 100 Mbps, the 0.8.0 roaming engine automatically penalizes that AP (`+6 dB` harder to enter, `-2 dB` easier to leave), and **Network → Mesh Wi-Fi → Apply** can update recorded wiring if you move a cable.

## Before the walk

1. On each node run `mesh-diag` (or click **Run diagnostics** on **Network → Mesh node**). Confirm `0.8.0-r1` packages, every target `serving`, no dual-steering warning, and free overlay space above 1 MiB.
2. On the Flint run:

```sh
mesh-sync status
ubus call meshmon status
ubus call meshmon roaming
```

3. Expect all four nodes online and verified on the same revision, with no unexpected exclusions.
4. In **LuCI → Status → Mesh topology → Clients**, locate your test phone (now shown with its DHCP hostname and IP). Open **Roaming** on a second device so you can watch live decisions and outcomes.

## Walk test

Connect the phone to the main SSID. Run `tools/roam_probe.py` (see [TRIAL.md](TRIAL.md#measure-service-interruption)) or a continuous ping to the Flint's LAN address. Walk slowly from the living room to the hall, upstairs to floor 1, up to the attic, and back. Pause 20–30 seconds at each stop, then repeat in reverse without changing radio settings.

| Stop | Serving AP and RSSI | Suggested / steered AP and gain | Actual next AP | Lost probes or interruption | Returned within 60 s? |
| --- | --- | --- | --- | --- | --- |
| Living room | | | | | |
| Entrance hall | | | | | |
| First floor | | | | | |
| Attic | | | | | |
| Return | | | | | |

What the **Roaming** tab shows:

- **Would suggest** (shadow mode) — policy saw sustained weakness/load and sufficient gain over the required streak; no BTM request was sent.
- **Transition requested** (active mode) — controller sent a ranked multi-candidate BTM request and is tracking the live `dialog-token` response (5 s response deadline, 10 s association deadline).
- **Sticky — waiting for movement** — client declined or ignored 3 steering attempts at roughly the same RSSI (`|ΔRSSI| < 3 dB`); frozen for 300 s or until signal moves by `>= 3 dB`.
- **Excluded** — check agent version, revision, telemetry age, per-node `roam_disabled`, or physical uplink.
- **Association changed** — client moved to another AP; use `roam_probe.py` to measure interruption.

Keep raw captures private because they contain MAC addresses and SSIDs. Run `tools/sanitize.py` before sharing traces, and compare shadow (`usteer`) vs active runs with `tools/walk_report.py` ([TOOLS.md](TOOLS.md)).

## Operating the network

- **Shared Wi-Fi & fast roaming:** use **Network → Mesh Wi-Fi** on the Flint to preview, publish and roll back SSID, passphrase, 802.11r/k/v, and steering sensitivity (`sensitive`, `normal`, `lazy`). Use wired administration; a failed confirmation triggers automatic local rollback after ~90 s, and **Rollback** restores the previous revision.
- **Per-AP settings:** click **Edit** on a node in **Network → Mesh Wi-Fi** to change its display label, parent, port, minimum uplink speed, canary role, or temporarily exclude it from steering (`roam_disabled`).
- **Per-client rules:** click **Rule** next to any client in **Status → Mesh topology → Clients** to give it a friendly name, pin it to a preferred AP, or disable steering for it (`Never steer`).
- **Active steering rollout:** enable 802.11r/k/v first, then switch all participating nodes to active steering (**Network → Mesh node → Switch to active steering**, or `mesh-sync steering active`) and click **Reconnect monitoring** on the Flint. Watch for any steering mismatch warning banner on **Status → Mesh topology → Roaming**. To return to `usteer`, switch nodes back to shadow mode (`mesh-sync steering shadow`).
