# Channel surveys and advice · 0.8.0

`mesh-radio` measures one AP radio and streams the result to the controller. LuCI then compares the eligible channels for that AP using the cost function in the [radio advice section](TRIAL.md#radio-advice). Nothing changes channel, width or power automatically.

## Run a survey

Run surveys off-peak, one radio at a time. A survey takes the radio off its channel for a few seconds and clients on that radio can notice a short gap, which is why it never runs automatically from a service.

**In LuCI (with `luci-app-mesh-ap`):** open **Network → Mesh node → Channel survey** on the AP (or controller), click **Survey** next to one interface, and confirm. The page shows the running state, last survey age and neighbour count, and any `Last survey error:` written to `/var/run/mesh-radio/survey.log` if `mesh-radio` fails.

**Over SSH:**

```sh
mesh-radio list                       # AP interfaces, frequency, width, last survey age
mesh-radio survey phy1-ap0 --yes      # scan once and save the result
```

The output omits SSIDs and BSSIDs. The file is kept in RAM under `/var/run/mesh-radio` for 15 minutes. While it is fresh, `mesh-agent` adds it to the live stream (snapshot version 4). Use `--no-save` to print the JSON only, for example to upload it on the Radio advice page.

## What is measured

- **Busy time per 20 MHz channel during the scan.** Some drivers keep cumulative counters, which always grow on the operating channel. For those the survey uses the change across the scan. Others report only the last dwell and start again at each scan. For those it uses the new reading. A bonded block (40, 80 or 160 MHz) counts as busy as its busiest part.
- **Regulatory flags** come from the driver for the active domain. A block is allowed only if every sub-channel is enabled and not no-IR, unless it is a radar channel. DFS blocks are listed but the comparison skips them.
- **Neighbouring radios** come from the scan results: primary, centre and width from the HT, VHT and HE operation elements, and signal in dBm. Several SSIDs from one radio count once. Our own BSSs are excluded. Other mesh APs are included, because they compete for the same airtime.
- One candidate per block: the current primary for the current block, otherwise the quietest sub-channel.

Supported: 20 MHz on 2.4 GHz and 20–160 MHz on 5 GHz. 6 GHz and 2.4 GHz at 40 MHz are refused.

## Read the advice

Under **LuCI → Status → Mesh topology → Radio advice**, **Measured surveys** shows each fresh survey with a ranked table. Cost is 50% busy fraction plus 40% weighted overlap, plus 0.10 for changing. The page holds the current channel unless the best block is at least 0.10 better and no other block ties with it. Change one AP, wait for it to settle, then survey the others again before acting on their advice. Neighbouring APs react to your change too.

## Evidence

The survey ran on an emulated OpenWrt 25.12.6 router with `mac80211_hwsim` radios, and is exercised end-to-end across a 3-router OpenWrt 25.12.6 QEMU/KVM mesh (`tests/mesh-vm.sh`). Real hostapd beacons were parsed as an 80 MHz neighbour on 5745/5775 MHz, the regulatory flags matched the US domain, a second survey with per-dwell counters returned the same blocks, and the streamed v4 survey reached `ubus call meshmon status`. Not yet measured on hardware: mt76 counter behaviour on the Flint 2 and Cudy AX3000 radios, and the client-visible gap during a scan.
