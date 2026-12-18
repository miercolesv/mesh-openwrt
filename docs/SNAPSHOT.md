# Snapshot schema (v1–v4) · 0.8.0

`mesh-agent` produces snapshots and `mesh-controller` validates and reduces them. The Python helper `tools/mesh_snapshot_summary.py` provides a quick display for trusted agent output; use `mesh-controller` to validate saved input. [The synthetic fixture](../tests/fixtures/home.jsonl) is a complete example.

## Envelope

Every nonempty input line must contain one object with exactly these fields. UTF-8 JSON, maximum 256 KiB per line. End a capture by closing stdin. The reducer reads buffered blocks and may delay output until EOF.

| Key | Meaning |
| --- | --- |
| v, kind | Integer `1`–`4` and string `snapshot` |
| node_id | Operator-assigned stable label, 1–32 ASCII letters, digits, underscore or hyphen, starting alphanumeric |
| boot_id | Lowercase Linux boot UUID. A changed ID starts a new counter epoch. |
| seq | Monotonic milliseconds at collection start within a boot. Use one collector per node. |
| age_ms | Elapsed collection time. It excludes transport delay and time spent in a saved file. |
| data | `board`, `release`, `links`, `bss`, `warnings` (plus `roam` in v2+, `bridge` in v3+, `rf` in v4) |

Only compare sequences on the same node and boot. Input order establishes boot order. The first appearance of a previously unseen boot is assumed newer. The controller remembers up to 32 nodes and 32 retired boots per node per invocation. It reports duplicate, out-of-order and retired-boot events without changing the last accepted sample. A repeated sequence is a duplicate regardless of payload. A malformed record returns no summary, prints a line number on stderr and causes a final nonzero exit. Later valid lines can still be read.

## Data

- `board` and `release` are nullable strings. `warnings` lists unavailable facilities and per-interface gaps.
- `links` contains `dev`, `carrier`, `speed_mbps` and `duplex`. The collector reads `eth`, `lan` and `wan` with optional numeric suffixes. Down ports report null speed and duplex. No physical adjacency is inferred here.
- `bss` contains `dev`, `phy`, `bssid`, `status`, `ssid`, `frequency_mhz`, `channel`, `survey` and `clients`. Multiple BSSs may share a PHY. Never sum their utilization. The frequency is the operating primary frequency. Missing surveys and client lists are null. An empty list means no associated stations observed.
- Each associated client carries `mac`, `authorized`, `signal_dbm`, `tx_kbps`, `rx_kbps`, `tx_bytes` and `rx_bytes`. For compatibility with deployed agents, v1–v4 `tx_kbps` and `rx_kbps` contain raw hostapd values. On OpenWrt `25.12.*` ([hostapd `ubus.c`](https://github.com/openwrt/openwrt/blob/v25.12.6/package/network/services/hostapd/src/src/ap/ubus.c#L320-L321)) the live controller divides by 100 to recover kbit/s before publishing to rpcd; LuCI then divides by 1000 for Mbps. Other release strings pass through unchanged. Signal is AP-side dBm. Byte counters and PHY rates are AP-relative where the driver reports them. A PHY rate does not measure application goodput.
- `survey` contains `active_ms`, `busy_ms` and nullable `noise_dbm` on the operating frequency. Utilization is `100 × Δbusy / Δactive` truncated to 0.1 percentage points. The reducer requires the same node, boot, BSSID, PHY and frequency, two valid samples within 30 seconds, collection times up to 5 seconds and positive active delta. Negative or impossible deltas, counter resets and missing data give null. A slow snapshot clears the baseline.

## Scope of verification

The target hardware is a GL.iNet Flint 2 controller and bridged Cudy AX3000 (WR3000H / M3000) nodes on OpenWrt 25.12. The snapshot format itself is transport-independent and carries no key material or complete UCI/ubus dumps, though raw identifiers (MACs, BSSIDs, SSIDs) are still private. Keep the reducer on trusted local input.

Automated verification runs against the OpenWrt 25.12.6 `ucode` pin (`85922056ef7abeace3cca3ab28bc1ac2d88e31b1`) in unit tests (97 cases) and across a live 3-router OpenWrt 25.12.6 QEMU/KVM mesh (`tests/mesh-vm.sh`) with `mac80211_hwsim` radios, `wpad-mbedtls`, and a real `wpa_supplicant` client.

### Hardware checklist

1. Record the board, OpenWrt version, available hostapd methods and interface names. Run a two-sample capture with usteer unchanged.
2. Compare associated counts with LuCI and check the reported WAN or LAN port against the known cable and negotiated rate. Confirm the down ports have no positive speed.
3. If survey data is available, check a quiet interval and a loaded interval. Record any missing counters. Do not equate missing counters with idle airtime.
4. Verify no radio restart or bridge membership change. Record CPU and memory overhead (`mesh-diag --cpu 60`) and sanitize any saved captures (`tools/sanitize.py`) before sharing.

## Live transport

`mesh-agent NODE stream` flushes each record immediately. It adds JSON whitespace before LF to align each frame to 4096 bytes including the delimiter. This allows bounded block reads over an open SSH pipe. The 256 KiB limit includes padding. The one-shot command stays unpadded.

`mesh-controller watch NODE HOST` validates the configured identity before reduction. Only accepted records advance the cache timestamp. A truncated final line is dropped on disconnect. The worker retains ordering checks across reconnects and resets the survey baseline and history. See [live setup](LIVE.md) for the read-only status interface.

## Managed stream v2

The one-shot command keeps v1. The streaming agent adds a strict `data.roam` object when local `mesh-sync` targets are configured.

Its fields are `available`, `radios`, `stations`, and (optional, added in 0.8.0) `steering` (`"active"` or `"shadow"`). Each managed radio identifies its `bssid` and `encryption`. Station observations carry `mac`, `bssid`, `capable` (BTM capability), `state` (usteer state, or `null` in active mode), nullable last response `code` (`0..255`), `age` in ms (`1..15000`), optional (0.8.0) `token` (nullable integer `0..255`, null when `code` is null, carrying the hostapd BTM `dialog-token`), and a bounded list of up to 16 `reports` with `bssid`, `age` in ms and `rcpi`.

In shadow mode the source is [usteer ubus](https://github.com/openwrt/usteer/blob/master/ubus.c) (existing reports only). In active steering mode, `mesh-agent` collects observations directly from the AP's own hostapd beacon reports (including 2.4 GHz op-class 81 sweeps for 5 GHz stations at `<= -80 dBm`) and BTM responses (`bss-transition-response`), reloads `/var/run/mesh-sync/neighbors.json` dynamically on mtime change, and sets `state` to `null`. The 0.8.0 controller accepts both the 0.7.0 shape (without `steering` / `token`) and the 0.8.0 shape so rolling upgrades work smoothly. See [ROAMING.md](ROAMING.md) and [STEERING.md](STEERING.md).

## Version 3

The live stream adds `data.bridge` when the LAN management MAC is available. The object contains `mac` and up to 128 learned `{mac, port}` entries on wired ports with carrier. The agent reads at most 16 KiB of `brforward` per sample on little-endian targets, excluding local, multicast and entries older than 20 seconds. Missing FDB support yields an empty list. Missing bridge identity keeps the v1 or v2 stream. The v3 `roam` field can be `null` on a monitoring-only agent. The controller accepts v1–v4 and keeps bridge data in its private RAM cache. The status endpoint correlates only fresh snapshots under 15 seconds old and omits the raw forwarding table. See [learned wired paths](DISCOVERY.md#learned-wired-paths).

## Version 4

The live stream adds `data.rf` while an operator-run survey from `mesh-radio` is at most 15 minutes old. The agent sends v1–v3 otherwise, so an older controller keeps working until a survey exists. In v4, `roam` and `bridge` are always present and may be null. `rf` lists up to four surveys, one per interface. Each has `dev`, `country` (two uppercase letters or `00`, nullable), `age_s` (`0–900`), `primary` MHz and `width` (`20`, `40`, `80` or `160`). It also carries up to 64 `channels` with `primary`, `center`, `width`, `busy` percent (`0–100`, one decimal) and the `allowed` and `dfs` flags, and up to 64 `neighbors` with `primary`, `center`, `width` and `dbm` (`−127` to `−1`). The interface must appear in `bss`, and every channel must match the survey width. See [RADIO.md](RADIO.md).
