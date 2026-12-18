# Fast roaming and active steering · 0.8.0

Two layers turn wired OpenWrt APs into one roaming network:

1. **Fast-roaming settings managed centrally.** The shared profile sets 802.11r, 802.11k, and 802.11v on every managed interface so clients hand over quickly and APs exchange neighbor lists.
2. **Active steering (optional).** The controller decides when a client should move using measurements taken by every AP, with Deco/ASUS-inspired safeguards, and sends one voluntary 802.11v BSS transition request (up to 3 ranked candidates). It never forces a disconnect.

Shadow mode remains the default: decisions are recorded while `usteer` stays in control.

## 1. Fast-roaming profile

In **LuCI → Network → Mesh Wi-Fi**, set **Fast roaming (802.11r/k/v)** to **On for all managed APs**, preview, and apply. Or on the controller CLI:

```sh
mesh-sync roaming            # show the managed roaming options
mesh-sync roaming on         # 802.11r/k/v on for every managed interface
mesh-sync preview
mesh-sync publish
```

`on` sets `ieee80211r=1`, one shared `mobility_domain` (derived from the SSID unless you pass 4 hex digits, e.g. `mesh-sync roaming on 4f57`), `ft_over_ds=0`, `ft_psk_generate_local=1`, `ieee80211k=1`, and `bss_transition=1`.

| Command | Effect |
| --- | --- |
| `mesh-sync roaming off` | Explicitly turns 802.11r, 802.11k, and 802.11v off on every managed interface. |
| `mesh-sync roaming unmanaged` | Removes the options from the profile. Each AP keeps its current local values. |
| `mesh-sync roaming set key=value …` | Edits single keys (`ieee80211r`, `mobility_domain`, `ft_over_ds`, `ft_psk_generate_local`, `ieee80211k`, `bss_transition`). An empty value removes the key. |

Changing 802.11r restarts hostapd on the affected radios once. **Rollback** restores the previous SSID and security while preserving the current roaming options so FT is never left half-configured across APs. Profiles with roaming options travel as wire version 2, so a 0.6.0 receiver refuses them with `invalid-request`.

## 2. Active steering

### How it works

- **Measurement.** Each AP asks weak clients (below −65 dBm) for 802.11k beacon reports (at most once per client every 10 s and once per second per AP, active scan where supported). Operating-class hints in `/var/run/mesh-sync/neighbors.json` reload dynamically without restarting `meshmon`. When a 5 GHz client drops to ≤ −80 dBm, the AP also sweeps 2.4 GHz (operating class 81) for emergency fallback. Beacon reports and transition responses (including `dialog-token`) arrive as hostapd ubus notifications.
- **Sensitivity profiles.** Choose `Sensitive`, `Normal` (default), or `Lazy` on **Status → Mesh topology → Roaming** or **Network → Mesh Wi-Fi** (UCI `meshsync.local.roam_profile`):

  | Profile | Consecutive samples | Default RSSI trigger | Default min gain | Busy-transfer cap |
  | --- | ---: | ---: | ---: | ---: |
  | `sensitive` | 2 | −68 dBm | 5 dB | 5 Mbit/s |
  | `normal` | 3 | −70 dBm | 6 dB | 5 Mbit/s |
  | `lazy` | 5 | −74 dBm | 8 dB | 2 Mbit/s |

- **Adaptive thresholds & sticky-client freeze.** Refusals, ignored active requests (`no move observed` / `accepted without observed move`), and quick ping-pong returns (`< 60 s`) trigger exponential backoff (60–300 s) and tighten that client's trigger RSSI and required gain (within safe bounds). Clean roams that stay ≥ 60 s gently relax them. After 3 failed attempts while RSSI moves < 3 dB, steering freezes for up to 300 s and unfreezes immediately once the client moves (|ΔRSSI| ≥ 3 dB).
- **Uplink & hop awareness.** A degraded uplink (< 1 Gbps vs ≥ 1 Gbps) requires +6 dB extra gain so clients aren't steered onto a slow cable; steering toward a faster uplink or toward the root relaxes required gain slightly.
- **Traffic & critical-RSSI override.** Transfers above the profile's busy cap defer steering unless gain is ≥ 12 dB **or** signal drops to ≤ −80 dBm (critical RSSI override).
- **Emergency 5 GHz → 2.4 GHz fallback.** Only when a 5 GHz client is ≤ −80 dBm with no qualifying 5 GHz target and a strong 2.4 GHz candidate (≥ −70 dBm, ≥ +4 dB above normal required gain).
- **Per-client rules.** On **Status → Mesh topology → Clients**, select **Rule** on any device to name it, disable steering (`steering disabled`), or pin a preferred AP (`preferred AP`).
- **Action & exact correlation.** `mesh-roam` queues up to 3 ranked candidates. `mesh-sync` collects each candidate's own neighbor report and asks the source AP to send one voluntary `bss_transition_request` (`disassociation_imminent=false`, timer `0`). Dialog tokens correlate responses (5 s response deadline → `BTM no response`) and associations (10 s association deadline). Per-AP guardrails enforce a 30 s per-station cooldown, 5 s per-AP rate limit, and refuse if `usteer`/`dawn` is running.
- **802.11k neighbor lists.** Every 30 s reconciliation pass collects every verified AP's `rrm_nr_get_own`, installs peers via `rrm_nr_set`, and writes `/var/run/mesh-sync/neighbors.json`. Unchanged lists re-send every 2 minutes to recover from hostapd restarts.

### Enable active steering

Prerequisites: all nodes on 0.8.0, fast roaming published and verified, and a wired management path available.

1. On **the controller and every participating AP**, open **Network → Mesh node** and select **Switch to active steering** (or run `mesh-sync steering active`). This checks that 802.11k/v are enabled on every target, refuses if DAWN is running, remembers whether `usteer` was enabled, and stops/disables `usteer` on that node.
2. On the controller, select **Reconnect streams** on **Status → Mesh topology → Roaming** (or **Reconnect monitoring** on **Network → Mesh Wi-Fi**, or run `/etc/init.d/meshmon restart`).
3. Confirm **Roaming · Active steering** shows no steering-mode mismatch warning and all participating APs appear under `sources`.

Record a `usteer` baseline first with [roam_probe.py](TRIAL.md#measure-service-interruption) and compare with [walk_report.py](TOOLS.md#walk-test-reports).

### Return to shadow mode

On every node, select **Return to shadow mode** on **Network → Mesh node** (or run `mesh-sync steering shadow`), then select **Reconnect streams** on the controller. `usteer` is restored to its previous state and fast-roaming settings stay as published.

### Verification & limits

- Automated unit/integration suite: 97 tests covering exact dialog correlation, sticky-client freeze/unfreeze, adaptive thresholds, uplink/hop scoring, multi-candidate BTM, 5 GHz → 2.4 GHz emergency fallback, sensitivity profiles, per-client rules, refusal paths, and neighbor-list distribution.
- 3-router real OpenWrt 25.12.6 QEMU/KVM suite ([mesh-vm.sh](../tests/mesh-vm.sh)) with `mac80211_hwsim` radios, real `hostapd`, `wpa_supplicant`, `rpcd`, and `dropbear`: verified active steering mode, 802.11k neighbor-list distribution across all 3 routers (`classes 115 & 124`), live `client_rule` enforcement, and multi-candidate 802.11v BTM submission through `sync-loop` into `hostapd`.
- Next on real hardware (Flint 2 + 3× Cudy AX3000): walk-test gap measurements and sensitivity profile tuning with real phones.
