# One-client roaming trial and radio advice · 0.8.0

**For continuous controller-driven steering see [STEERING.md](STEERING.md).** The manual trial below remains useful when you want to test one exact client and AP pair by hand without enabling continuous active steering.

**Upgrading an existing mesh to 0.8.0?** Use the [upgrade guide](UPGRADE.md). For a fresh install use [GUIDE.md](GUIDE.md) or [INSTALL.md](INSTALL.md).

**Installation keeps shadow mode and existing steering settings.** The manual trial below is an operator-run experiment for an isolated pair. No scheduled task or dashboard control starts it. Get a baseline with [the walk test](HANDOUT.md) and keep `usteer` enabled on the home network until you are ready to test steering. Never run the manual trial while another service controls the test radios.

## Measure service interruption

Use Python 3.9+ on a wired LAN computer and on the walking Wi-Fi client. In a checkout the script is in `tools/`. The release ZIP also includes `roam_probe.py`. Replace the example address with the wired computer's private LAN address. Keep the UDP port on your trusted LAN and stop the temporary echo process with Ctrl+C afterward.

On the wired host run:

```sh
python3 tools/roam_probe.py echo 192.168.1.50
```

On the walking client run:

```sh
python3 tools/roam_probe.py walk 192.168.1.50 --seconds 120 --out walk.local.json
```

Remain still for ten seconds. Note elapsed times when changing APs. Use one window per independently observed transition. For example, for moves at 33 and 74 seconds run:

```sh
python3 tools/roam_probe.py report walk.local.json --window 30 36 --window 71 77
```

The client sends separate 5 ms and 20 ms sequence streams. It allows a one-second drain for delayed replies. The first stream measures gaps between arriving echoes. Excess interruption is the largest receive gap overlapping the window minus the stationary baseline median gap. Windows with a sender gap above 10 ms or no replies bracketing the window are excluded from the nearest-rank p95. The other stream counts missing echoes by send sequence after reordering. There is no clock synchronization requirement.

This measures round-trip service, including both wireless directions, host scheduling and the wired path. It cannot isolate one-way loss. Keep FT and non-FT results separate and repeat the same route and traffic load. Compare p95 excess gap, missed echoes and returns within 60 seconds with the `usteer` baseline using `tools/walk_report.py`. The project targets under 50 ms p95 on FT clients and at most one lost 20 ms probe per move. These targets have not yet been demonstrated on hardware.

## Optional isolated trial

Use one consenting test client and two managed APs with matching SSID, security and network connectivity. Use a wired management path. Verify there is no concurrent Wi-Fi writer or steering process on either AP. Preserve the existing steering-service state and restore it after the trial. The trial never stops or starts another service for you. It checks `ubus` and `procd` for `usteer` and DAWN. Other steering implementations require manual verification.

1. Run `mesh-sync trial-radios` on both APs. Choose two enabled, non-hidden, managed BSSIDs in the same band. Use the actual MAC associated with the test SSID. Confirm the target has usable signal and wired connectivity independently. This is a manually selected target, independent of the shadow recommendation.
2. On the controller, replace the example IDs and addresses below. The order is source node, destination node, station MAC, source BSSID and destination BSSID. Use lowercase addresses.

```sh
mesh-sync trial-check floor1 hall 02:00:00:00:00:11 02:00:00:00:00:aa 02:00:00:00:00:bb
```

3. After a ready result, authorize that exact tuple **locally on both APs**. If the controller is one of them, authorize there too. This permission expires after 120 seconds and is invalid after reboot or a revision change. Use `mesh-sync trial-cancel` locally to withdraw unused approval.

```sh
mesh-sync trial-arm 02:00:00:00:00:11 02:00:00:00:00:aa 02:00:00:00:00:bb
```

4. Start the traffic recording and allow the stationary baseline. On the controller run once:

```sh
mesh-sync trial-run floor1 hall 02:00:00:00:00:11 02:00:00:00:00:aa 02:00:00:00:00:bb
```

The source must report an authorized 802.11v-capable station and have `bss_transition` enabled. The destination must have `rrm_neighbor_report` enabled. Both must match their verified configuration. The receiver checks the destination's own neighbor report, including BSSID and channel. One hostapd BSS transition request lists one target. `disassociation_imminent` and `abridged` are false, and `disassociation_timer` is zero. No kick or forced disconnect occurs. A five-minute source cooldown and one-use approvals prevent immediate repeats. An ambiguous transport result is never retried automatically.

5. Under **Status → Mesh topology → Roaming**, check the last operator trial. `target-authorized` requires authorization at the target and absence from the source within the polling window. `still-on-source`, `unclear` or incomplete observations do not prove refusal. The client can decline the suggestion. The controller polls both APs for up to ten seconds subject to SSH latency. It does not claim an exact BTM response from association state (unlike continuous active mode, which correlates live `dialog-token` responses). Check traffic, DHCP and continued connectivity separately. Cancel outstanding approvals on both APs and restore any steering service you paused for the isolated test. Verify its prior state before leaving the bench.

## Radio advice

`mesh-radio survey` (or **Network → Mesh node → Channel survey** on the AP) produces this survey from real measurements and streams it to LuCI. See [RADIO.md](RADIO.md). The format below still applies to manually uploaded files.

**Status → Mesh topology → Radio advice** shows live primary frequencies, shared frequencies and utilization. The optional JSON comparison runs entirely in the browser. The controller cannot change channels from this page. No scans, regulatory lookups or power changes run automatically.

Supply a survey measured at one AP with fixed channel width and transmit power. Use the AP's current regulatory domain and supported channel list to mark permitted blocks. The browser trusts this operator-supplied evidence. Exclude unavailable channels and any DFS or CAC restrictions. The example uses synthetic numbers. Replace `measured` with a current Unix timestamp in seconds and all RF fields with actual readings. Files are limited to 64 KiB.

```json
{
  "node": "flint", "dev": "phy0-ap0", "country": "IE",
  "measured": 0, "primary": 2412, "width": 20,
  "channels": [
    {"primary":2412, "center":2412, "width":20, "busy":60, "allowed":true, "dfs":false},
    {"primary":2462, "center":2462, "width":20, "busy":15, "allowed":true, "dfs":false}
  ],
  "neighbors": [{"center":2412, "width":20, "dbm":-50}]
}
```

Use MHz for frequencies and widths, percent for busy time and one entry per measured neighboring radio. Omit your own BSSs. Neighbor weights scale linearly from zero at −90 dBm to one at −50 dBm. Sum the fractions of each candidate block covered by neighbors times those weights and cap at one. Cost is 50% busy fraction plus 40% weighted overlap plus 0.10 for changing. Hold on ties, evidence older than 15 minutes, a missing current channel or improvement under 0.10. Only compare eligible non-DFS alternatives at the supplied width. A candidate is a reason for a separate experiment, never a guarantee of higher throughput.
