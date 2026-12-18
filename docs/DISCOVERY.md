# Wired discovery, pairing and topology · 0.8.0

Discovery and pairing add wired APs to the controller over the trusted management LAN without manually copying SSH keys or granting shell access.

## Add a wired AP

1. Ensure the AP is configured as a bridged (dumb) AP with a static LAN IPv4 address on the same subnet and broadcast domain as the controller, with `mesh-agent`, `mesh-sync`, and `luci-app-mesh-ap` installed (see [INSTALL.md](INSTALL.md)).
2. On the AP, open **Network → Mesh node**, set its unique Node ID, tick its main Wi-Fi networks (leave guest/IoT/hidden recovery networks out), and select **Save**.
3. On the controller, open **Network → Mesh Wi-Fi** over HTTPS and select **Start discovery** (3-minute window; passive `usteer` IPv4 hints are also listed for reference only).
4. On the AP, select **Start pairing** on **Network → Mesh node** (or run `mesh-sync pair` over SSH). It advertises on UDP 45791 for up to three minutes and displays a 32-hex-character one-time code.
5. On the controller, select the matching offer (verify ID and IPv4 address), set Display name, Wired parent, and optional AP uplink port, paste the code, and select **Pair and check AP**. This installs the two restricted SSH keys on the AP, pins the AP's host key on the controller, and runs a dummy preview without sending the household Wi-Fi password yet.
6. Verify the target section list in the dialog and select **Enroll AP**. If it is the first AP on a newly initialized controller, it becomes the First AP (canary) and receives revision 1.
7. After 30–60 s, confirm the AP shows `verified` under **Synchronization** and `online` under **Status → Mesh topology**.

## Learned wired paths

**Status → Mesh topology** keeps saved wiring separate from **Learned wired paths**, which reads recent Linux bridge forwarding table (`brforward`) entries from each reporting node:

| Evidence | Meaning |
| --- | --- |
| `inferred` | Bridge FDB records consistently identify the nearest upstream managed AP and ports (an unmanaged switch in between may be invisible). |
| `Inferred · check saved wiring` | Learned parent or AP port differs from saved config. Select **Apply** to update saved wiring in one click (or adjust manually via **Network → Mesh Wi-Fi → Edit**). |
| `ambiguous` | Multiple paths are plausible, a peer is missing, or observations disagree. |
| `unknown` | Missing fresh FDB evidence (idle link, older agent, bridge offload, or missing `brforward`). |

## Trust and recovery

- **Bounded LAN rendezvous:** The AP broadcasts only while pairing is active (UDP 45791 on its LAN device); the controller listens only during the 3-minute discovery window. Both require local IPv4 addressing.
- **Authenticated key exchange:** Each pairing run generates a fresh random session and 128-bit secret code. HMAC-SHA256 authenticates the offer, the controller's challenge carrying both restricted Ed25519 public keys, and the AP's acknowledgement. The code never travels in UDP, URLs, logs, or telemetry.
- **Strict SSH pinning:** The AP appends only two forced-command entries (`mesh-agent <id> stream` and `mesh-sync receive`, with `no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty`) to `/etc/dropbear/authorized_keys`, preserving administrator keys. The controller pins the AP's Ed25519 host key in `/root/.ssh/known_hosts`. Key conflicts are refused until reviewed.
- **Interrupted pairing:** If an acknowledgement is lost after keys were written on the AP, repeat pairing with a fresh code (matching keys are idempotent), or select **Leave mesh** on the AP's **Mesh node** page to clear the installed mesh keys and start cleanly.
- **Removing an AP:** Select **Remove** on the controller's **Mesh Wi-Fi** page (auto-promotes another enrolled AP if the removed node was the First AP), then select **Leave mesh** on the AP's **Mesh node** page. Wi-Fi keeps serving its current settings.
- **Verified:** Covered by loopback pairing unit tests ([test_pair.py](../tests/test_pair.py)) and end-to-end across 3 real networked OpenWrt 25.12.6 KVM routers ([mesh-vm.sh](../tests/mesh-vm.sh)).
