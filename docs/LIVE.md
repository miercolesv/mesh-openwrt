# Live monitoring · 0.8.0

`mesh-agent` runs on every node (controller and APs). `mesh-controller` and `luci-app-mesh` run only on the controller. Each configured node has its own `procd` worker in `/etc/init.d/meshmon`: the local controller runs `mesh-agent <id> stream` directly, and each remote AP uses one persistent Dropbear SSH connection (`-K 10 -I 35`, strict host-key checking, dedicated read-only `/etc/meshmon.key`) with exponential reconnect backoff (1–30 s).

## What is monitored

- **Radios & airtime:** Per-PHY/frequency grouping (co-channel VAPs on the same PHY share one utilization reading; independent PHYs stay separate), noise floor, association count, and a 30-sample rolling airtime sparkline in RAM.
- **Clients & DHCP names:** Authorized/associated stations per AP (up to 64 per AP displayed), AP-side RSSI, PHY TX/RX rates (automatically normalized for OpenWrt `25.12.*` hostapd `×100` scaling), enriched on the controller with `/tmp/dhcp.leases` hostnames and IPs plus any custom `meshmon` `client` names and steering rules.
- **Ethernet links & FDB paths:** Carrier, negotiated speed, and duplex for `eth*`/`lan*`/`wan*` ports, plus Linux bridge FDB (`brforward`) entries used to infer upstream wired paths.
- **Per-AP steering mode & channel surveys:** Reports each AP's live steering mode (`active`/`shadow`) and any fresh `mesh-radio` survey (v4 stream, up to 15 minutes old).

## Alerts and states

- **Waiting:** No accepted snapshot cached yet.
- **Online:** Fresh snapshot (< 30 s) with no collector warnings.
- **Partial:** Fresh snapshot with warnings (select the AP in Topology to view missing readings).
- **Stale:** 30 s or more since the last accepted snapshot (old readings are hidden).
- **Weak signal:** One or more clients at or below −75 dBm (total count includes stations beyond the 64-client display limit).
- **Below N Mbps:** Negotiated uplink speed below `min_mbps` (default `1000` Mbps; edit per AP in **Network → Mesh Wi-Fi → Edit** to expect e.g. `2500` Mbps).
- **Check uplink port:** Saved uplink port doesn't match any interface on that AP. On a Cudy M3000 with no matching `wan`, a sole live `eth0`/`eth1` is inferred automatically; use **Apply** under **Learned wired paths** or **Edit** on **Network → Mesh Wi-Fi** to pin it.
- **Roaming paused:** `roam_disabled=1` is set on that AP (toggle via **Edit** on **Network → Mesh Wi-Fi**).

## Configuration (`/etc/config/meshmon`)

LuCI manages `/etc/config/meshmon` automatically during setup, pairing, **Edit**, **Apply** learned wiring, and client **Rule** edits. Example UCI structure:

```uci
config node 'flint'
    option host 'local'
    option label 'Living room · Flint 2'

config node 'hall'
    option host '192.0.2.2'
    option label 'Entrance hall · M3000'
    option parent 'flint'
    option port 'eth0'
    option min_mbps '1000'
    option sync '1'

config node 'floor1'
    option host '192.0.2.3'
    option label 'First floor · WR3000H'
    option parent 'flint'
    option port 'wan'
    option min_mbps '2500'
    option sync '1'

config client 'cli_02000000010c'
    option mac '02:00:00:00:01:0c'
    option name 'Living Room TV'
    option steer '0'
    option prefer 'flint'
```

## Storage & stopping

Atomic per-node cache files live in RAM under `/var/run/meshmon/` (`0700`) and omit SSIDs and boot IDs. To stop monitoring:

```sh
/etc/init.d/meshmon stop
/etc/init.d/meshmon disable
```

No radio, bridge, or DHCP settings are modified by monitoring.
