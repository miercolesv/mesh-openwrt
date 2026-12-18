# Centralized radio channels and surveys · 0.9.0

You can inspect and change every enrolled AP's **channel, bandwidth (20 / 40 / 80 / 160 MHz), TX power, and country** centrally from the controller, and run `mesh-radio` channel surveys to compare interference before choosing channels. Nothing changes channel, width or power automatically without your action.

## Change channel, bandwidth, TX power, and country from the controller

Open **LuCI → Status → Mesh topology → Radio advice** on the controller:

1. Select **Refresh radios** (if widths, TX power, or country aren't shown yet) to pull current `channel`, `htmode`, `txpower`, `country`, and any down-radio status from every enrolled AP.
2. Select **Edit** next to any AP radio (including a down/`no-hostapd` radio so you can fix a bad setting centrally).
3. Choose **Width (MHz)**, **Channel**, **TX power** (`Auto` or `0–30 dBm`), and **Country** (2-letter ISO code, `00`, or blank for driver default).
   - The modal queries the AP's active `nl80211` regulatory table live and hides invalid channel/width combinations (for example, channel 149–165 are automatically hidden when 160 MHz is selected, and channel 165 is hidden above 20 MHz).
   - DFS channels (and 160 MHz blocks spanning DFS channels such as 36–64) are clearly marked `· DFS` with a ~60 s radar-check notice.
4. Select **Apply**. The AP validates the block against its regulatory domain, atomically updates `/etc/config/wireless`, reloads the radio, and waits up to 10 seconds for `hostapd`:
   - **`applied`** — radio is serving on the new channel and width (and in active steering mode, 802.11k neighbor reports are refreshed across all APs automatically).
   - **`dfs-cac`** — `hostapd` accepted the config and started a DFS radar check (~60 s).
   - **`rolled-back`** — if `hostapd` fails to start, the AP restores its previous `/etc/config/wireless` automatically.

**Over SSH (on the controller):**

```sh
mesh-sync radios                              # list managed radios on all enrolled APs
mesh-sync radios floor1                       # list managed radios on one AP
mesh-sync radio-set floor1 radio1 149 HE80 [txpower|auto|-] [country|auto|-]  # set channel, htmode, and optional TX power / country
```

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

Supported for surveys: 20 MHz on 2.4 GHz and 20–160 MHz on 5 GHz. 6 GHz and 2.4 GHz at 40 MHz are refused by `mesh-radio survey`.

## Read and apply survey advice

Under **LuCI → Status → Mesh topology → Radio advice**, **Measured surveys** shows each fresh survey with a ranked table. Cost is 50% busy fraction plus 40% weighted overlap, plus 0.10 for changing. The page holds the current channel unless the best block is at least 0.10 better and no other block ties with it. When a candidate beats the current channel, select **Apply ch N** next to the recommendation to open the Edit radio dialog pre-selected to that channel. Change one AP, wait for it to settle, then survey the others again before acting on their advice.

## Evidence

Centralized `radio-list` / `radio-set` (including `149 + VHT160` rejection and live `floor1` 5 GHz channel/width switching) and `mesh-radio survey` v4 streaming are verified end-to-end across a 3-router OpenWrt 25.12.6 QEMU/KVM mesh (`tests/mesh-vm.sh`) with `mac80211_hwsim` radios and `nl80211`. Not yet measured on hardware: `mt76` survey counter behaviour on the Flint 2 and Cudy AX3000 radios, and client-visible scan gap.
