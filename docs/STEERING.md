# Fast roaming and active steering · 0.8.0

Two layers turn the dumb APs into one roaming network:

1. **Fast-roaming settings managed centrally.** The shared profile sets 802.11r, 802.11k and 802.11v on every managed interface, so a client can hand over quickly and the APs can tell it about each other.
2. **Active steering (optional).** The controller decides when a client should move, using measurements taken by every AP. It sends one voluntary 802.11v BSS transition request. It never forces a disconnect.

Shadow mode remains the default. It records what the policy would do and leaves usteer in charge.

## 1. Fast-roaming profile

On the Flint:

```sh
mesh-sync roaming            # show the managed roaming options
mesh-sync roaming on         # 802.11r/k/v on for every managed interface
mesh-sync preview
mesh-sync publish
```

`on` sets `ieee80211r=1`, one `mobility_domain` (derived from the SSID unless you give four hex digits, e.g. `mesh-sync roaming on 4f57`), `ft_over_ds=0`, `ft_psk_generate_local=1`, `ieee80211k=1` and `bss_transition=1`. Every AP gets the same values, which FT needs. Other commands:

| Command | Effect |
| --- | --- |
| `mesh-sync roaming off` | Explicitly turns 802.11r, 802.11k and 802.11v off on every managed interface. |
| `mesh-sync roaming unmanaged` | Removes the options from the profile. Each AP keeps whatever it has, including values set earlier by a profile. |
| `mesh-sync roaming set key=value …` | Edits single keys: ieee80211r, mobility_domain, ft_over_ds, ft_psk_generate_local, ieee80211k, bss_transition. An empty value removes the key. |

The same choice is in LuCI → Network → Mesh Wi-Fi under **Fast roaming**. The preview shows when the roaming settings will change. Changing 802.11r restarts hostapd on the affected radios, so clients reconnect once. **Rollback** restores the previous SSID and security but keeps the current roaming settings, so FT is never half-configured across the APs.

All receivers must run 0.7.0. A profile with roaming options travels as message version 2. A 0.6.0 receiver refuses it with `invalid-request`, which stops the rollout before anything changes on that AP.

## Active steering

### What it does

- **Measurement.** Each AP asks its weak clients (below −65 dBm) for 802.11k beacon reports. It sends at most one request per client every 10 seconds and one per second per AP, using active scans where the client supports them. Operating-class hints from `/var/run/mesh-sync/neighbors.json` reload dynamically; critically weak 5 GHz clients (≤ −80 dBm) also sweep 2.4 GHz (class 81) for emergency fallback. Reports and transition responses (with dialog tokens) arrive as hostapd notifications.
- **Decision.** Selectable roaming sensitivity (`sensitive` / `normal` / `lazy`, configured in LuCI or `meshsync.local.roam_profile`). Defaults (`normal`): 3 weak readings below −70 dBm, 3 paired reports showing at least 6 dB gain, a same-band target on another AP, no transfer of 5 Mbit/s or more unless gain is ≥ 12 dB or signal drops to ≤ −80 dBm, a 30-second move cooldown, and exponential backoff (60–300 s) on refusals, ignored requests, and quick returns within 60 s.
  - **Adaptive per-client thresholds:** repeated failures or ping-pong tighten a client's trigger RSSI and required gain (within safe bounds); clean roams that stay past 60 s gently relax them.
  - **Sticky-client freeze:** after 3 failed attempts while RSSI moves less than 3 dB, steering freezes for up to 300 s and unfreezes immediately once the client moves (|ΔRSSI| ≥ 3 dB).
  - **Uplink & hop awareness:** degraded uplinks (< 1 Gbps vs ≥ 1 Gbps) require +6 dB extra gain; steering toward the root or a faster uplink needs slightly less.
  - **Emergency 5 GHz → 2.4 GHz fallback:** only when 5 GHz signal is ≤ −80 dBm with no qualifying 5 GHz target and a strong 2.4 GHz target (≥ −70 dBm, ≥ +4 dB above normal gain).
  - **Per-client rules:** exclude specific clients from steering or set a preferred AP in LuCI (stored as `meshmon` `client` sections).
- **Action.** For each decision, `mesh-roam` queues up to 3 ranked candidates. `mesh-sync` collects each candidate's neighbour report and asks the source AP to send one voluntary BSS transition request (`disassociation_imminent=false`, timer `0`). Exact dialog tokens correlate responses (5 s response deadline) and associations (10 s association deadline).
- **Neighbour lists.** On each 30-second pass the controller collects every managed BSS's neighbour report and installs the others in each AP's hostapd with `rrm_nr_set`. usteer used to do this. It only contacts APs that verified the current revision. Unchanged lists are re-sent every 2 minutes, which restores them after a hostapd restart.

Outcomes show under LuCI → Status → Mesh topology → Roaming: **Transition requests** lists what was sent and **Recent outcomes** shows the associations observed afterwards.

### Enable it

Prerequisites: all nodes run 0.7.0, the profile has fast roaming on and verified, and a wired management path is available.

1. On **each AP and on the Flint** run the command below. It refuses if 802.11k/v are off on a target. It records whether usteer was enabled, then stops and disables usteer on that node, because two steering authorities would fight. It refuses while DAWN is running.

   ```sh
   mesh-sync steering active
   ```

2. On the Flint restart monitoring so each agent reconnects in measurement mode:

   ```sh
   /etc/init.d/meshmon restart
   ubus call meshmon roaming | jsonfilter -e '@.mode'
   ```

   Expect `active`. An AP without the local opt-in refuses requests with `steering-not-enabled`, which shows in the request list.

Start with one AP pair and a test phone before enabling every AP. Record a usteer baseline with [roam_probe.py](TRIAL.md#measure-service-interruption) first, and compare the two with [walk_report.py](TOOLS.md#walk-test-reports).

### Return to shadow mode

On every node:

```sh
mesh-sync steering shadow
```

This removes the opt-in and re-enables and starts usteer if it was enabled before. Then restart meshmon on the Flint. Fast-roaming settings stay as published.

### Evidence and limits

- Automated tests cover the policy, queueing, every refusal path, neighbour-list distribution, the agent's beacon requests and notification handling, and the controller's acceptance of the stream.
- On an emulated OpenWrt 25.12.6 router (QEMU, aarch64) with simulated radios (mac80211_hwsim) and real hostapd and wpa_supplicant: the agent's beacon requests produced real beacon reports from the station for both APs, and the target's neighbour report was accepted. The source hostapd sent the transition request and the station received it. The simulated station did not move, because the target was weaker or intermittently invisible to it, which is the client's decision to make.
- Not yet measured on the Cudy and Flint hardware: actual phone behaviour, interruption times, and CPU and airtime cost of beacon requests. Treat the first enablement as the [M5 trial](https://github.com/miercolesv/mesh-system/blob/main/docs/MASTER_IMPLEMENTATION_PLAN.md).
