# Roaming policy and replay · 0.8.0

`mesh-roam` runs on the controller and evaluates every authorized client across all healthy, synchronized APs every two seconds.

- **Shadow mode (default):** Reads client beacon reports and BTM responses from `usteer`, records what the policy would do and watches subsequent associations, and sends no steering requests.
- **Active mode (opt-in):** Reads beacon reports and dialog-tagged BTM responses directly from each AP's `mesh-agent` and queues ranked multi-candidate 802.11v transitions to `mesh-sync`. See [STEERING.md](STEERING.md).

## Reading the Roaming tab

Open **LuCI → Status → Mesh topology → Roaming**:

- **Sensitivity & Reconnect streams:** Switch between `Sensitive`, `Normal`, and `Lazy` profiles on the fly (takes effect on the next 2 s tick) and reconnect agent streams after toggling steering mode on an AP.
- **Steering mode mismatch:** In active mode, flags any online AP still reporting `shadow` mode.
- **Current decisions:** Shows each station (with DHCP hostname/IP when known), serving AP, median AP-side RSSI (up to 5 samples), current adaptive limits (`T dBm / D dB` in active mode, or `usteer` state in shadow mode), candidate AP, client-reported RCPI gain, and decision reason:
  - `would suggest` (or `would suggest (2.4G fallback)`): candidate cleared all thresholds; in active mode a transition is queued.
  - `sampling` / `confirming gain`: waiting for the profile's required consecutive samples.
  - `gain below N dB`: best candidate didn't meet the required gain (including uplink/hop adjustments and adaptive tightening).
  - `busy transfer`: client exceeds the profile's transfer cap without ≥ 12 dB gain (overridden at ≤ −80 dBm).
  - `move cooldown` / `refusal backoff` / `sticky client freeze`: per-client anti-ping-pong or sticky-client hold.
  - `steering disabled` / `preferred AP`: per-client rule set via **Clients → Rule** (or `meshmon` `client` UCI section).
  - `need fresh paired reports`: client has not reported both the serving BSSID and a candidate within the freshness window.
- **Excluded:** APs omitted from comparison due to stale telemetry (> 12 s), unverified profile revision (> 90 s or revision mismatch), down wired uplink, parent cycle, or roaming maintenance (`roam_disabled=1`, editable on **Network → Mesh Wi-Fi → Edit**).
- **Transition requests & Recent outcomes:** Shows submitted 802.11v requests and the rolling 64-event outcome history (`BTM accepted`, `BTM refused`, `BTM no response`, `suggested target authorized`, `different target authorized`, `no move observed`, `accepted without observed move`, `returned within 60s`).

## Policy rules and bounds

- **Freshness & limits:** Eligible snapshots ≤ 12 s old; verified sync ≤ 90 s old; beacon reports ≤ 10 s old and within 5 s of the serving report; new pairs must advance both report timestamps by > 1 s. Up to 64 stations per AP, 256 output rows, 512 station histories in RAM (pruned after 600 s absence; transient sampling streaks reset after 60 s absence).
- **Profiles (`meshsync.local.roam_profile`):**
  - `sensitive`: 2 samples, −68 dBm trigger, 5 dB gain, 5 Mbps busy cap.
  - `normal` (default): 3 samples, −70 dBm trigger, 6 dB gain, 5 Mbps busy cap.
  - `lazy`: 5 samples, −74 dBm trigger, 8 dB gain, 2 Mbps busy cap.
- **Load trigger:** 80%+ airtime busy for `samples` consecutive periods with traffic > 0 (requires a less busy target).
- **Uplink & hop adjustments:** Target path < 1000 Mbps vs source ≥ 1000 Mbps adds +6 dB required gain; escaping < 1000 Mbps to ≥ 1000 Mbps reduces by 2 dB; moving closer to root (equal/better speed) reduces by 1 dB; moving into a cascaded 2+ hop adds +1 dB.
- **Adaptive & sticky-client guards:** Failures (BTM refusal, `accepted without observed move`, active `no move observed`, or `returned within 60s`) apply 60/120/240/300 s backoff, lower trigger RSSI by 1 dB (floor `T0 − 10`), and raise required gain by 1 dB (cap 15 dB). Three failed attempts with |ΔRSSI| < 3 dB freeze steering for 300 s (unfreezing immediately once |ΔRSSI| ≥ 3 dB). Staying ≥ 60 s after moving to a suggested target gently relaxes limits back toward normal.
- **Emergency 5 GHz → 2.4 GHz fallback:** Only at ≤ −80 dBm on 5 GHz when no 5 GHz candidate qualifies and a 2.4 GHz target has RCPI ≥ 80 (≥ −70 dBm) and gain ≥ `minGain + 4`.
- **Per-client rules (`/etc/config/meshmon`):** `config client` sections with `mac`, optional `name`, `steer '0'` (exclude), and `prefer '<node_id>'` (holds while signal > −82 dBm; steers back when away if preferred AP has RCPI ≥ 76).

## Capture and offline replay

Capture normalized controller frames during a walk test (keep private — contains MACs; sanitize with `tools/sanitize.py` before sharing):

```sh
umask 077
for i in $(seq 1 24); do mesh-roam sample; sleep 5; done > /tmp/mesh-walk.jsonl
mesh-roam replay < /tmp/mesh-walk.jsonl > /tmp/mesh-walk-roam.jsonl
```

Replay runs the exact same policy without touching `/var/run/mesh-sync/steer`. Imported traces may also include `profile`, `rules`, `steers`, or exact `events` (`request`/`response` with dialog tokens). See [test_roam.py](../tests/test_roam.py) and [walk_report.py](TOOLS.md#walk-test-reports).
