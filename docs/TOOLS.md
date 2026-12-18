# Diagnostics and workstation tools · 0.8.0

## mesh-diag

Installed with `mesh-agent` on every node (and runnable from **Network → Mesh node → Diagnostics** when `luci-app-mesh-ap` is installed). It is read-only and prints no SSIDs, passwords, keys or MAC addresses, so the output can be shared.

```sh
mesh-diag                # summary
mesh-diag --cpu 60       # also measure CPU of mesh processes over 60 s
mesh-diag --json         # machine-readable
```

It reports:

- Board, release, memory and free overlay space. It warns below 1 MiB, because a pending change needs room for the wireless backup.
- Installed mesh packages with their size, plus `ucode`, `usteer`, DAWN, `wpad` and `dropbear`.
- Which of `meshmon`, `meshsync`, `usteer`, DAWN and `rpcd` are running, and a warning when two steering daemons run at once.
- Each radio's band, channel, mode and netifd state.
- Each sync target as `serving` (with frequency) or `PROBLEM` with the same reason token as `mesh-sync status`, plus a hint.
- Mesh processes with PSS (or RSS where the kernel lacks `smaps_rollup`) and, with `--cpu`, CPU as a percentage of one core. Resource targets: controller with local agent below 32 MiB, AP agent below 8 MiB. On the 3-router OpenWrt 25.12.6 KVM test mesh (`tests/mesh-vm.sh`), measured PSS is ~14.0 MiB on the controller and ~4.2 MiB on each AP.

## Walk-test reports

`tools/walk_report.py` combines `roam_probe.py report` output and `mesh-roam replay` output (or roaming snapshots collected over time) per label. It prints transitions, median, p95 and worst excess gap, missed 20 ms probes, observed moves, returns within 60 seconds, suggestions (counting both shadow-mode `would suggest` and active-mode `transition requested`), moves to the suggested or a different target, BTM refusals and accepted-without-move.

```sh
python3 tools/walk_report.py usteer=walk1.json usteer=walk1-roam.jsonl \
                             active=walk2.json active=walk2-roam.jsonl
```

With fewer than ten transitions per label it recommends showing individual trials rather than relying on p95. Use `--json` for machine-readable output.

## Share traces safely

`tools/sanitize.py` pseudonymizes JSON and JSON Lines before you share them. MAC addresses, including inside longer strings, become stable locally administered addresses. SSIDs become `ssid-XXXXXX` and boot IDs become fake UUIDs. Fields named `key`, `password`, `psk`, `token`, `code` and similar are removed. Text that is not JSON is refused.

```sh
python3 tools/sanitize.py --key-file mesh.key captures/*.local.jsonl --out-dir shared/
```

Keep the key file private. It keeps pseudonyms consistent across files. With the key, a pseudonym can be traced back to the original by brute force. Without `--key-file` a random key is used and thrown away.

## Host build, UI check and KVM tests

Build the host tools (`libubox`, `uci`, `ucode` at the OpenWrt 25.12.6 pin with `uci`, `socket` and `digest` modules, and `apk-tools` 3.0.8), run the unit suite and package the APKs and ZIP bundle:

```sh
sudo apt-get install build-essential cmake meson ninja-build pkg-config libjson-c-dev \
    libssl-dev zlib1g-dev libzstd-dev libmd-dev fakeroot openssh-client shellcheck
PREFIX=$HOME/mesh-host tools/build-host-tools.sh
export PATH=$HOME/mesh-host/bin:$PATH LD_LIBRARY_PATH=$HOME/mesh-host/lib UCLIB=$HOME/mesh-host/lib/ucode
shellcheck -s sh tools/*.sh tests/*.sh packages/mesh-sync/files/mesh-sync
python3 -m unittest discover -s tests -v
APK=$HOME/mesh-host/bin/apk tools/build-apk.sh && tools/bundle.sh
```

Check the LuCI views in headless Chromium at both desktop (`1280px`) and mobile (`375px`) viewports:

```sh
python3 tools/preview.py --port 8765 &
python3 tools/check-ui.py http://127.0.0.1:8765
```

### Real OpenWrt 25.12.6 QEMU/KVM integration tests

On a Linux host with `qemu-system-x86_64`, `/dev/kvm`, `ssh`, `scp`, `curl` and `python3`:

- `sh tests/mesh-vm.sh` — boots a full 3-router OpenWrt 25.12.6 mesh (`flint` controller + `hall` and `floor1` APs) wired over virtual 1000 Mbps Ethernet links with `kmod-mac80211-hwsim`, `wireless-regdb`, `wpad-mbedtls` and a real `wpa_supplicant` client. Installs all 5 built `0.8.0-r1` APKs, pairs and enrolls both APs, publishes shared Wi-Fi with 802.11r/k/v, verifies DHCP client name resolution, client rules, node editing, `mesh-radio` v4 survey streaming, active-mode multi-candidate BTM steering with live dialog-token tracking, canary auto-promotion on node removal, and `mesh-diag` memory budgets. Pass `KEEP=1` to leave the three VMs running for manual inspection.
- `sh tests/feed-vm.sh` — verifies `apk` feed installation of the signed/local repository index inside a single OpenWrt 25.12.6 VM.
