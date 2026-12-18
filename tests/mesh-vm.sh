#!/bin/sh
# End-to-end 3-router integration test on real emulated OpenWrt 25.12.6 routers
# (QEMU/KVM): flint (controller + AP + hwsim STA), hall (AP 1), floor1 (AP 2).
#
#   sh tests/mesh-vm.sh
#
# Needs: dist/*-<version>.apk (run tools/build-apk.sh first), qemu-system-x86_64
# (KVM recommended), ssh, scp, curl, python3, and internet access for OpenWrt
# package feeds (kmod-mac80211-hwsim, wpad-mbedtls, iw, ucode modules).
# KEEP=1 leaves all three routers running after the test for manual inspection.
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
RELEASE=${OPENWRT_RELEASE:-25.12.6}
WORK=${WORK:-$(mktemp -d)}
CACHE=${VM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/mesh-feed-vm}
VERSION=$(sed -n 's/^version=//p' "$REPO/tools/build-apk.sh")
[ -n "$VERSION" ] || { echo "FAIL: no version= in tools/build-apk.sh" >&2; exit 1; }

PORT_FLINT=${PORT_FLINT:-2231}
PORT_HALL=${PORT_HALL:-2232}
PORT_FLOOR1=${PORT_FLOOR1:-2233}
LUCI_FLINT=${LUCI_FLINT:-8031}
LINK_HALL=${LINK_HALL:-13101}
LINK_FLOOR1=${LINK_FLOOR1:-13102}

step() { printf '\n== %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

for pkg in mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh; do
    [ -f "$REPO/dist/$pkg-$VERSION.apk" ] || fail "missing dist/$pkg-$VERSION.apk (run tools/build-apk.sh first)"
done

ssh_port() {
    case "$1" in
        flint) echo "$PORT_FLINT" ;;
        hall) echo "$PORT_HALL" ;;
        floor1) echo "$PORT_FLOOR1" ;;
        *) fail "unknown node $1" ;;
    esac
}

vm() {
    node=$1; shift
    ssh -p "$(ssh_port "$node")" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=10 root@127.0.0.1 "$@"
}

put() {
    node=$1; src=$2; dst=$3
    vm "$node" "cat > '$dst'" < "$src"
}

cleanup() {
    if [ "${KEEP:-0}" = 1 ]; then
        echo "KEEP=1: VMs running in $WORK"
        echo "  flint:  ssh -p $PORT_FLINT root@127.0.0.1  (LuCI: http://127.0.0.1:$LUCI_FLINT)"
        echo "  hall:   ssh -p $PORT_HALL root@127.0.0.1"
        echo "  floor1: ssh -p $PORT_FLOOR1 root@127.0.0.1"
        return
    fi
    for n in flint hall floor1; do
        if [ -s "$WORK/$n.pid" ]; then kill "$(cat "$WORK/$n.pid")" 2>/dev/null || true; fi
    done
    rm -rf "$WORK"
}
trap cleanup EXIT

step "image: OpenWrt $RELEASE x86-64"
img=openwrt-$RELEASE-x86-64-generic-ext4-combined.img
base=https://downloads.openwrt.org/releases/$RELEASE/targets/x86/64
mkdir -p "$CACHE"
if [ ! -s "$CACHE/$img" ]; then
    curl -fsSL --max-time 600 -o "$CACHE/$img.gz" "$base/$img.gz"
    want=$(curl -fsSL --max-time 60 "$base/sha256sums" | awk -v f="*$img.gz" '$2 == f { print $1 }')
    if [ -z "$want" ] || [ "$(sha256sum "$CACHE/$img.gz" | cut -d' ' -f1)" != "$want" ]; then
        rm -f "$CACHE/$img.gz"; fail "checksum mismatch for $img.gz"
    fi
    gunzip -c "$CACHE/$img.gz" > "$CACHE/$img" 2>/dev/null || [ -s "$CACHE/$img" ]
    rm -f "$CACHE/$img.gz"
fi
ok "$CACHE/$img"

accel=tcg
[ -w /dev/kvm ] && accel=kvm
ok "QEMU accelerator: $accel"

step "boot 3 virtual OpenWrt routers (flint, hall, floor1)"
for n in flint hall floor1; do
    cp "$CACHE/$img" "$WORK/$n.img"
done

# flint: eth0=mgmt (host SSH/LuCI), eth1=wan (internet), eth2=e1000->hall, eth3=e1000->floor1
nohup qemu-system-x86_64 -accel "$accel" -m 512 -smp 2 -nographic \
    -drive "file=$WORK/flint.img,format=raw,if=virtio" \
    -netdev "user,id=mgmt,net=192.168.1.0/24,host=192.168.1.254,hostfwd=tcp:127.0.0.1:$PORT_FLINT-192.168.1.1:22,hostfwd=tcp:127.0.0.1:$LUCI_FLINT-192.168.1.1:80" \
    -device virtio-net-pci,netdev=mgmt,mac=52:54:00:10:01:00 \
    -netdev user,id=wan -device virtio-net-pci,netdev=wan,mac=52:54:00:10:01:01 \
    -netdev "socket,id=lan1,listen=127.0.0.1:$LINK_HALL" \
    -device e1000,netdev=lan1,mac=52:54:00:10:01:02 \
    -netdev "socket,id=lan2,listen=127.0.0.1:$LINK_FLOOR1" \
    -device e1000,netdev=lan2,mac=52:54:00:10:01:03 \
    -serial "file:$WORK/flint.console" -monitor none > "$WORK/flint.out" 2>&1 &
echo $! > "$WORK/flint.pid"

# Wait briefly for flint's listening link sockets before starting APs.
i=0
until vm flint true 2>/dev/null; do
    i=$((i + 1)); [ "$i" -lt 60 ] || fail "flint SSH timeout (see $WORK/flint.console)"
    kill -0 "$(cat "$WORK/flint.pid")" 2>/dev/null || fail "flint exited: $(cat "$WORK/flint.out")"
    sleep 2
done
ok "flint booted"

# hall: eth0=mgmt, eth1=wan, eth2=e1000 connected to flint:eth2
nohup qemu-system-x86_64 -accel "$accel" -m 384 -smp 2 -nographic \
    -drive "file=$WORK/hall.img,format=raw,if=virtio" \
    -netdev "user,id=mgmt,net=192.168.1.0/24,host=192.168.1.254,hostfwd=tcp:127.0.0.1:$PORT_HALL-192.168.1.1:22" \
    -device virtio-net-pci,netdev=mgmt,mac=52:54:00:10:02:00 \
    -netdev user,id=wan -device virtio-net-pci,netdev=wan,mac=52:54:00:10:02:01 \
    -netdev "socket,id=uplink,connect=127.0.0.1:$LINK_HALL" \
    -device e1000,netdev=uplink,mac=52:54:00:10:02:02 \
    -serial "file:$WORK/hall.console" -monitor none > "$WORK/hall.out" 2>&1 &
echo $! > "$WORK/hall.pid"

# floor1: eth0=mgmt, eth1=wan, eth2=e1000 connected to flint:eth3
nohup qemu-system-x86_64 -accel "$accel" -m 384 -smp 2 -nographic \
    -drive "file=$WORK/floor1.img,format=raw,if=virtio" \
    -netdev "user,id=mgmt,net=192.168.1.0/24,host=192.168.1.254,hostfwd=tcp:127.0.0.1:$PORT_FLOOR1-192.168.1.1:22" \
    -device virtio-net-pci,netdev=mgmt,mac=52:54:00:10:03:00 \
    -netdev user,id=wan -device virtio-net-pci,netdev=wan,mac=52:54:00:10:03:01 \
    -netdev "socket,id=uplink,connect=127.0.0.1:$LINK_FLOOR1" \
    -device e1000,netdev=uplink,mac=52:54:00:10:03:02 \
    -serial "file:$WORK/floor1.console" -monitor none > "$WORK/floor1.out" 2>&1 &
echo $! > "$WORK/floor1.pid"

for n in hall floor1; do
    i=0
    until vm "$n" true 2>/dev/null; do
        i=$((i + 1)); [ "$i" -lt 60 ] || fail "$n SSH timeout (see $WORK/$n.console)"
        kill -0 "$(cat "$WORK/$n.pid")" 2>/dev/null || fail "$n exited: $(cat "$WORK/$n.out")"
        sleep 2
    done
    ok "$n booted"
done

for n in flint hall floor1; do
    i=0
    until vm "$n" 'ip -4 route | grep -q ^default'; do
        i=$((i + 1)); [ "$i" -lt 30 ] || fail "$n has no WAN default route"
        sleep 2
    done
done
ok "all 3 VMs have WAN routes"

step "configure wired mesh LAN (192.168.50.1/.2/.3) and install packages in parallel"
setup_vm() {
    node=$1 ip=$2 ports=$3 is_ctrl=$4 radios=$5
    # Upload APKs first
    for pkg in mesh-agent mesh-sync luci-app-mesh-ap; do
        put "$node" "$REPO/dist/$pkg-$VERSION.apk" "/tmp/$pkg-$VERSION.apk"
    done
    if [ "$is_ctrl" = 1 ]; then
        for pkg in mesh-controller luci-app-mesh; do
            put "$node" "$REPO/dist/$pkg-$VERSION.apk" "/tmp/$pkg-$VERSION.apk"
        done
    fi
    # Configure separate mgmt interface on eth0 (192.168.1.1) and real mesh br-lan on eth2[/eth3] (192.168.50.X)
    vm "$node" sh -s "$node" "$ip" "$ports" "$is_ctrl" "$radios" "$VERSION" <<'EOF'
set -eu
node=$1; ip=$2; ports=$3; is_ctrl=$4; radios=$5; ver=$6
uci set system.@system[0].hostname="$node"
uci commit system

# Preserve host SSH/LuCI on eth0 via mgmt interface in lan firewall zone
uci set network.mgmt=interface
uci set network.mgmt.device='eth0'
uci set network.mgmt.proto='static'
uci set network.mgmt.ipaddr='192.168.1.1'
uci set network.mgmt.netmask='255.255.255.0'
uci add_list firewall.@zone[0].network='mgmt'
uci commit firewall

# Move br-lan onto the inter-VM e1000 port(s)
uci -q delete network.@device[0].ports
for p in $(printf '%s\n' "$ports" | tr ',' ' '); do
    uci add_list network.@device[0].ports="$p"
done
uci set network.lan.ipaddr="$ip"
uci set network.lan.netmask='255.255.255.0'
uci commit network

if [ "$is_ctrl" = 0 ]; then
    uci set dhcp.lan.ignore='1'
    uci commit dhcp
    /etc/init.d/dnsmasq stop 2>/dev/null || true
    /etc/init.d/dnsmasq disable 2>/dev/null || true
fi

# Allow UDP 45791 broadcast pairing on lan zone (lan zone accepts INPUT by default)
/etc/init.d/network reload
/etc/init.d/firewall reload

# Install simulated Wi-Fi stack + mesh dependencies + our 0.8.0-r1 packages
apk update >/dev/null 2>&1
apk add kmod-mac80211-hwsim wireless-regdb wpad-mbedtls iw \
    ucode-mod-ubus ucode-mod-nl80211 ucode-mod-uci ucode-mod-uloop ucode-mod-socket ucode-mod-digest >/dev/null
if [ "$is_ctrl" = 1 ]; then
    apk add --allow-untrusted \
        "/tmp/mesh-agent-$ver.apk" "/tmp/mesh-sync-$ver.apk" "/tmp/luci-app-mesh-ap-$ver.apk" \
        "/tmp/mesh-controller-$ver.apk" "/tmp/luci-app-mesh-$ver.apk" >/dev/null
else
    apk add --allow-untrusted \
        "/tmp/mesh-agent-$ver.apk" "/tmp/mesh-sync-$ver.apk" "/tmp/luci-app-mesh-ap-$ver.apk" >/dev/null
fi

# Persist mac80211_hwsim radio count so phy0/phy1(/phy2) appear cleanly at boot
echo "mac80211_hwsim radios=$radios" > /etc/modules.d/mac80211-hwsim
/etc/init.d/wpad enable 2>/dev/null || true

if [ "$is_ctrl" = 1 ]; then
    sec2='default_radio0'; sec5='default_radio1'; rec='wifinet2'; ch5='36'; nid='01'
else
    sec2='wifinet2'; sec5='wifinet3'; rec='wifinet4'
    if [ "$node" = hall ]; then ch5='149'; nid='02'; else ch5='36'; nid='03'; fi
fi

cat > /etc/config/wireless <<WCFG
config wifi-device 'radio0'
	option type 'mac80211'
	option path 'virtual/mac80211_hwsim/hwsim0'
	option band '2g'
	option channel '1'
	option htmode 'HT20'
	option country 'US'

config wifi-device 'radio1'
	option type 'mac80211'
	option path 'virtual/mac80211_hwsim/hwsim1'
	option band '5g'
	option channel '$ch5'
	option htmode 'VHT80'
	option country 'US'

config wifi-iface '$sec2'
	option device 'radio0'
	option network 'lan'
	option mode 'ap'
	option macaddr '02:50:$nid:00:00:01'
	option ssid 'HomeMesh'
	option encryption 'psk2+ccmp'
	option key 'initial-passphrase'

config wifi-iface '$sec5'
	option device 'radio1'
	option network 'lan'
	option mode 'ap'
	option macaddr '02:50:$nid:00:00:02'
	option ssid 'HomeMesh'
	option encryption 'psk2+ccmp'
	option key 'initial-passphrase'

config wifi-iface '$rec'
	option device 'radio0'
	option network 'lan'
	option mode 'ap'
	option macaddr '02:50:$nid:00:00:03'
	option ssid 'Emergency-$node'
	option hidden '1'
	option encryption 'psk2'
	option key 'recovery-secret-key'
WCFG

if [ "$is_ctrl" = 1 ]; then
    cat >> /etc/config/wireless <<WCFG2

config wifi-device 'radio2'
	option type 'mac80211'
	option path 'virtual/mac80211_hwsim/hwsim2'
	option band '5g'
	option channel '36'
	option htmode 'VHT80'
	option country 'US'
	option disabled '1'
WCFG2
fi

# Reboot so ubusd loads wpad/rpcd ACLs, mac80211_hwsim creates phy0..N, and netifd starts hostapd
touch /tmp/preboot
(sleep 1; reboot) >/dev/null 2>&1 </dev/null &
EOF
}

setup_vm flint 192.168.50.1 "eth2,eth3" 1 3 > "$WORK/setup-flint.log" 2>&1 & p1=$!
setup_vm hall 192.168.50.2 "eth2" 0 2 > "$WORK/setup-hall.log" 2>&1 & p2=$!
setup_vm floor1 192.168.50.3 "eth2" 0 2 > "$WORK/setup-floor1.log" 2>&1 & p3=$!

for pair in "flint:$p1" "hall:$p2" "floor1:$p3"; do
    n=${pair%:*} p=${pair#*:}
    if ! wait "$p"; then
        cat "$WORK/setup-$n.log"
        fail "setup failed on $n"
    fi
    ok "$n packages, networking and hwsim radios configured (rebooting)"
done
sleep 6
for n in flint hall floor1; do
    i=0
    until vm "$n" '[ ! -f /tmp/preboot ]' 2>/dev/null; do
        i=$((i + 1)); [ "$i" -lt 45 ] || fail "$n SSH did not return after reboot"
        sleep 2
    done
    ok "$n rebooted cleanly"
done

step "verify L2 mesh connectivity and hostapd radios up"
for ip in 192.168.50.2 192.168.50.3; do
    i=0
    until vm flint "ping -c 1 -W 2 $ip >/dev/null 2>&1"; do
        i=$((i + 1)); [ "$i" -lt 15 ] || fail "flint cannot ping $ip"
        sleep 1
    done
done
ok "flint <-> hall (192.168.50.2) and flint <-> floor1 (192.168.50.3) Ethernet links up"

for n in flint hall floor1; do
    i=0
    until [ "$(vm "$n" "ubus list | grep -c '^hostapd\.'")" -ge 3 ]; do
        i=$((i + 1))
        if [ "$i" -ge 15 ]; then
            vm "$n" "ubus list | grep -E 'hostapd|mesh'; ps w | grep -E 'hostapd|wpad|rpcd'; logread | grep -v dropbear | tail -n 45" || true
            fail "$n hostapd interfaces did not start"
        fi
        sleep 2
    done
    ok "$n hostapd interfaces serving (2.4 GHz + 5 GHz + hidden recovery)"
done
vm flint "ubus list | grep -qx meshsync" || fail "meshsync ubus object missing on flint"
vm flint "ubus list | grep -qx meshmon" || fail "meshmon ubus object missing on flint"
vm flint "ubus list | grep -qx meshnode" || fail "meshnode ubus object missing on flint"
ok "all rpcd ubus objects (meshsync, meshmon, meshnode) registered cleanly"

step "configure all 3 nodes via LuCI meshnode rpcd and initialize controller via meshsync setup"
vm flint "ubus call meshnode configure '{\"id\":\"flint\",\"targets\":[\"default_radio0\",\"default_radio1\"]}'" | grep -q '"saved"' || fail "flint meshnode configure"
vm hall "ubus call meshnode configure '{\"id\":\"hall\",\"targets\":[\"wifinet2\",\"wifinet3\"]}'" | grep -q '"saved"' || fail "hall meshnode configure"
vm floor1 "ubus call meshnode configure '{\"id\":\"floor1\",\"targets\":[\"wifinet2\",\"wifinet3\"]}'" | grep -q '"saved"' || fail "floor1 meshnode configure"
# Hidden recovery section must be refused as ineligible
vm hall "ubus call meshnode configure '{\"id\":\"hall\",\"targets\":[\"wifinet4\"]}'" | grep -q 'target-not-eligible' || fail "hidden section was not rejected"
vm flint "ubus call meshsync setup" | grep -q '"initialized"' || fail "flint meshsync setup"
ok "all 3 nodes configured and flint initialized as controller (rev 0)"

wait_job() {
    jid=$1
    for _ in $(seq 1 60); do
        out=$(vm flint "ubus call meshsync result '{\"id\":\"$jid\"}'")
        case "$out" in
            *'"state": "running"'*|*'"state":"running"'*) sleep 1 ;;
            *) echo "$out"; return 0 ;;
        esac
    done
    fail "meshsync job $jid timed out"
}

submit_web() {
    action=$1 payload=$2
    jid=$(vm flint "ubus call meshsync submit '{\"action\":\"$action\",\"payload\":$payload}'" | \
        python3 -c 'import sys,json; print(json.load(sys.stdin)["id"])')
    wait_job "$jid"
}

step "real UDP 45791 LAN discovery, one-time pairing and enrollment (hall & floor1)"
pair_and_enroll() {
    ap=$1 ip=$2 label=$3 rev=$4 port=$5
    # Start discovery on controller
    res=$(submit_web discover "\"{\\\"revision\\\":$rev}\"")
    echo "$res" | grep -q 'searching' || fail "discover failed: $res"
    # Start pairing on AP via meshnode rpcd
    vm "$ap" "ubus call meshnode pair '{\"action\":\"start\"}'" | grep -q 'started' || fail "$ap pair start failed"
    code=''
    for _ in $(seq 1 30); do
        code=$(vm "$ap" "ubus call meshnode status" | python3 -c 'import sys,json; print(json.load(sys.stdin)["pair"]["code"] or "")')
        [ -n "$code" ] && break
        sleep 1
    done
    [ -n "$code" ] || fail "$ap did not produce pairing code"
    # Wait for controller to receive UDP broadcast offer
    session=''
    for _ in $(seq 1 30); do
        session=$(vm flint "ubus call meshsync summary" | python3 -c "
import sys,json
d=json.load(sys.stdin)['discovery']['offers']
for x in d:
    if x['id']=='$ap' and x['host']=='$ip':
        print(x['session']); break
")
        [ -n "$session" ] && break
        sleep 1
    done
    [ -n "$session" ] || fail "flint did not hear UDP 45791 pairing offer from $ap"
    # Probe (pairs over UDP + pins host key + checks dummy profile over Dropbear SSH)
    probe_payload=$(python3 -c "import json; print(json.dumps(json.dumps({'revision':$rev,'id':'$ap','host':'$ip','label':'$label','parent':'flint','port':'$port','session':'$session','code':'$code'})))")
    pres=$(submit_web probe "$probe_payload")
    token=$(echo "$pres" | python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["state"]=="review", r; print(r["token"])')
    # Enroll (publishes revision & reconciles)
    enroll_payload=$(python3 -c "import json; print(json.dumps(json.dumps({'revision':$rev,'token':'$token'})))")
    eres=$(submit_web enroll "$enroll_payload")
    echo "$eres" | grep -q 'verified' || fail "enroll $ap failed: $eres"
    ok "$ap paired over UDP 45791 and enrolled (verified)"
}

# Intentionally give hall wrong initial port ('wan') so we can verify FDB mismatch + one-click Apply later
pair_and_enroll hall 192.168.50.2 "Entrance Hall" 0 wan
pair_and_enroll floor1 192.168.50.3 "First Floor" 1 eth2

step "publish SSID + 802.11r/k/v profile rollout (rev 1 -> rev 2)"
prev_payload=$(python3 -c 'import json; print(json.dumps(json.dumps({"revision":1,"ssid":"MeshHouse","encryption":"psk2+ccmp","key":"new-mesh-pass-08","roaming":"on","mobility_domain":"4f57"})))')
prev_res=$(submit_web preview "$prev_payload")
ptok=$(echo "$prev_res" | python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["state"]=="review" and r["key_changed"] and r["roaming_changed"], r; print(r["token"])')
pub_payload=$(python3 -c "import json; print(json.dumps(json.dumps({'revision':1,'token':'$ptok'})))")
pub_res=$(submit_web publish "$pub_payload")
echo "$pub_res" | grep -q 'verified' || fail "publish rev 2 failed: $pub_res"

for n in flint hall floor1; do
    if [ "$n" = flint ]; then sec=default_radio1 rec=wifinet2; else sec=wifinet3 rec=wifinet4; fi
    ssid=$(vm "$n" "uci get wireless.$sec.ssid")
    ft=$(vm "$n" "uci get wireless.$sec.ieee80211r")
    k11=$(vm "$n" "uci get wireless.$sec.ieee80211k")
    v11=$(vm "$n" "uci get wireless.$sec.bss_transition")
    md=$(vm "$n" "uci get wireless.$sec.mobility_domain")
    recssid=$(vm "$n" "uci get wireless.$rec.ssid")
    if ! [ "$ssid" = "MeshHouse" ] || ! [ "$ft" = 1 ] || ! [ "$k11" = 1 ] || ! [ "$v11" = 1 ] || ! [ "$md" = 4f57 ]; then
        fail "$n wireless mismatch: ssid=$ssid r=$ft k=$k11 v=$v11 md=$md"
    fi
    [ "$recssid" = "Emergency-$n" ] || fail "$n recovery SSID was altered: $recssid"
done
ok "rev 2 (MeshHouse + 802.11r/k/v md=4f57) verified on all 3 VMs; recovery SSIDs untouched"

step "verify live telemetry, e1000 1000 Mbps uplink, and bridge FDB path inference"
# Generate traffic on br-lan so bridge FDB entries are fresh on every router
vm flint "ping -c 2 -W 1 192.168.50.2 >/dev/null; ping -c 2 -W 1 192.168.50.3 >/dev/null"
vm hall "ping -c 2 -W 1 192.168.50.1 >/dev/null"
vm floor1 "ping -c 2 -W 1 192.168.50.1 >/dev/null"

st_ok=0
for _ in $(seq 1 25); do
    status=$(vm flint "ubus call meshmon status")
    if echo "$status" | python3 -c '
import sys, json
d = json.load(sys.stdin)["nodes"]
by = {n["id"]: n for n in d}
assert len(by) == 3, list(by)
for k in ("flint", "hall", "floor1"):
    assert by[k]["state"] in ("online", "partial"), (k, by[k]["state"])
    assert by[k]["steering"] == "shadow", (k, by[k].get("steering"))
assert by["hall"]["observed"]["state"] == "inferred", by["hall"].get("observed")
assert by["hall"]["observed"]["parent"] == "flint", by["hall"]["observed"]
assert by["hall"]["observed"]["parent_port"] == "eth2", by["hall"]["observed"]
assert by["hall"]["observed"]["port"] == "eth2", by["hall"]["observed"]
assert by["hall"]["observed"]["mismatch"] is True, by["hall"]["observed"]
assert by["floor1"]["observed"]["state"] == "inferred", by["floor1"].get("observed")
assert by["floor1"]["observed"]["parent_port"] == "eth3", by["floor1"]["observed"]
assert by["floor1"]["uplink"] == "ok", by["floor1"].get("uplink")
' 2>/dev/null; then
        st_ok=1; break
    fi
    sleep 2
done
[ "$st_ok" = 1 ] || { vm flint "ubus call meshmon status"; fail "telemetry or FDB inference check failed"; }
ok "all 3 VMs reporting live telemetry; FDB inferred flint:eth2->hall:eth2 (mismatch flagged) and flint:eth3->floor1:eth2 (1000 Mbps ok)"

step "Phase 3 admin RPCs: Apply learned wiring, edit_node, set_roam, canary promotion on remove"
vm flint "ubus call meshsync edit_node '{\"id\":\"hall\",\"parent\":\"flint\",\"port\":\"eth2\",\"min_mbps\":\"2500\",\"roam_disabled\":false}'" | grep -q 'saved' || fail "edit_node hall"
vm flint "ubus call meshsync set_roam '{\"profile\":\"sensitive\"}'" | grep -q 'sensitive' || fail "set_roam"
sleep 3
vm flint "ubus call meshmon status" | python3 -c '
import sys, json
by = {n["id"]: n for n in json.load(sys.stdin)["nodes"]}
assert by["hall"]["port"] == "eth2", by["hall"]
assert by["hall"]["uplink"] == "slow" and by["hall"]["min_mbps"] == 2500, by["hall"]
assert by["hall"]["observed"]["mismatch"] is False, by["hall"]["observed"]
' || fail "applied wiring or min_mbps alert check failed"
ok "edit_node applied learned wiring (mismatch cleared) and triggered slow-uplink alert at min_mbps=2500"
# Reset hall min_mbps back to 1000 so it is healthy
vm flint "ubus call meshsync edit_node '{\"id\":\"hall\",\"min_mbps\":\"1000\"}'" | grep -q 'saved' || fail "reset min_mbps"

step "switch all 3 routers to active steering, reconnect via RPC, and verify 802.11k neighbor distribution"
for n in flint hall floor1; do
    vm "$n" "ubus call meshnode steering '{\"mode\":\"active\"}'" | grep -q '"active"' || fail "$n active steering failed"
done
vm flint "ubus call meshsync reconnect" | grep -q 'restarted' || fail "meshsync reconnect failed"

act_ok=0
for _ in $(seq 1 25); do
    st=$(vm flint "ubus call meshmon status")
    rmg=$(vm flint "ubus call meshmon roaming")
    if python3 -c '
import sys, json
st = json.loads(sys.argv[1])["nodes"]
rmg = json.loads(sys.argv[2])
assert all(n.get("steering") == "active" for n in st), [n.get("steering") for n in st]
assert rmg.get("mode") == "active" and rmg.get("profile") == "sensitive", rmg
assert set(rmg.get("sources", [])) == {"flint", "hall", "floor1"}, rmg
assert rmg.get("excluded") == [], rmg
' "$st" "$rmg" 2>/dev/null; then
        act_ok=1; break
    fi
    sleep 2
done
[ "$act_ok" = 1 ] || { vm flint "ubus call meshmon roaming"; fail "active steering status mismatch"; }
ok "all 3 routers reporting active steering; controller mode=active, profile=sensitive, 0 excluded"

# Trigger neighbor-list sync and verify real 802.11k rrm_nr_set + neighbors.json classes
vm flint "mesh-sync reconcile >/dev/null 2>&1 || true"
for n in flint hall floor1; do
    ok_nr=0
    for _ in $(seq 1 20); do
        hint=$(vm "$n" "cat /var/run/mesh-sync/neighbors.json 2>/dev/null || true")
        if echo "$hint" | grep -q '115' && echo "$hint" | grep -q '124'; then
            ok_nr=1; break
        fi
        sleep 2
    done
    if [ "$ok_nr" != 1 ]; then
        fail "$n missing 802.11k operating-class hints (115 & 124) in neighbors.json: $hint"
    fi
done
ok "802.11k neighbor lists distributed across all 3 APs (classes 115 & 124 in neighbors.json)"

step "real mac80211_hwsim wpa_supplicant client: DHCP directory, client_rule, 802.11k beacon report & 802.11v BTM"
ap5_if() {
    vm "$1" "ubus call network.wireless status | jsonfilter -e '@.radio1.interfaces[0].ifname'"
}
flint_if5=$(ap5_if flint)
hall_if5=$(ap5_if hall)
floor1_if5=$(ap5_if floor1)
if [ -z "$flint_if5" ] || [ -z "$hall_if5" ] || [ -z "$floor1_if5" ]; then
    fail "missing 5G interface names"
fi

vm flint sh -s "$flint_if5" <<'EOF'
set -eu
if5=$1
sta_phy=$(ls /sys/class/ieee80211 | sort -V | tail -n 1)
iw phy "$sta_phy" interface add sta0 type managed 2>/dev/null || true
ip link set sta0 up
bssid=$(ubus call "hostapd.$if5" get_status | jsonfilter -e '@.bssid')
cat > /tmp/wpa.conf <<WCONF
ctrl_interface=/var/run/wpa_supplicant_test
country=US
network={
    ssid="MeshHouse"
    psk="new-mesh-pass-08"
    key_mgmt=WPA-PSK
    bssid=$bssid
}
WCONF
wpa_supplicant -B -i sta0 -c /tmp/wpa.conf -D nl80211
EOF
# Wait for full WPA 4-way handshake (authorized=true) & get real DHCP lease with hostname
sta_mac=$(vm flint "cat /sys/class/net/sta0/address")
i=0
until vm flint "ubus call hostapd.$flint_if5 get_clients" | python3 -c "
import sys, json
c = json.load(sys.stdin).get('clients', {}).get('$sta_mac', {})
assert c.get('assoc') and c.get('authorized')
" 2>/dev/null; do
    i=$((i + 1)); [ "$i" -lt 25 ] || fail "hwsim wpa_supplicant client failed to authorize"
    sleep 1
done
vm flint "udhcpc -i sta0 -x hostname:test-phone -s /bin/true -q -n -t 5 >/dev/null 2>&1 || true"
sleep 6
# First verify DHCP hostname resolution from /tmp/dhcp.leases before overriding via client_rule
vm flint "ubus call meshmon status" | python3 -c "
import sys, json
by = {n['id']: n for n in json.load(sys.stdin)['nodes']}
clis = by['flint']['clients']
c = next((x for x in clis if x['mac'] == '$sta_mac'), None)
assert c is not None, clis
assert c.get('name') == 'test-phone' and (c.get('ip') or '').startswith('192.168.50.'), c
" || { vm flint "cat /tmp/dhcp.leases 2>/dev/null || true; logread | grep -i dhcp | tail -n 10"; fail "DHCP lease hostname/IP not resolved in meshmon status"; }
# Now verify custom client_rule override + steering exclusion
vm flint "ubus call meshsync client_rule '{\"mac\":\"$sta_mac\",\"name\":\"Lab-Phone\",\"steer\":false,\"prefer\":\"hall\"}'" | grep -q 'saved' || fail "client_rule failed"
sleep 4
vm flint "ubus call meshmon status" | python3 -c "
import sys, json
by = {n['id']: n for n in json.load(sys.stdin)['nodes']}
clis = by['flint']['clients']
c = next((x for x in clis if x['mac'] == '$sta_mac'), None)
assert c is not None, clis
assert c.get('name') == 'Lab-Phone', c
assert c.get('steer') is False and c.get('prefer') == 'hall', c
" || fail "client directory / client_rule not reflected in meshmon status"
vm flint "ubus call meshmon roaming" | python3 -c "
import sys, json
rmg = json.load(sys.stdin)
c = next((x for x in rmg['clients'] if x['mac'] == '$sta_mac'), None)
assert c is not None, rmg
assert c['reason'] == 'steering disabled', c
" || fail "mesh-roam did not enforce client steering exclusion"
ok "real hwsim station ($sta_mac) associated, resolved as Lab-Phone, and client_rule enforced by mesh-roam"

# Clear exclusion and test real 802.11v multi-candidate BTM transmission from flint -> hall + floor1
vm flint "ubus call meshsync client_rule '{\"mac\":\"$sta_mac\",\"name\":\"Lab-Phone\",\"steer\":true,\"prefer\":\"\"}'" | grep -q 'saved' || fail "clear client_rule"
flint_bssid=$(vm flint "ubus call hostapd.$flint_if5 get_status | jsonfilter -e '@.bssid'")
hall_bssid=$(vm hall "ubus call hostapd.$hall_if5 get_status | jsonfilter -e '@.bssid'")
floor1_bssid=$(vm floor1 "ubus call hostapd.$floor1_if5 get_status | jsonfilter -e '@.bssid'")
now_s=$(vm flint "awk '{print int(\$1)}' /proc/uptime")
vm flint "cat > /var/run/mesh-sync/steer.tmp <<'SQ'
{\"at\":$now_s,\"revision\":2,\"mac\":\"$sta_mac\",\"src\":\"$flint_bssid\",\"dst\":\"$hall_bssid\",\"from\":\"flint\",\"to\":\"hall\",\"candidates\":[{\"dst\":\"$hall_bssid\",\"to\":\"hall\"},{\"dst\":\"$floor1_bssid\",\"to\":\"floor1\"}]}
SQ
mv /var/run/mesh-sync/steer.tmp /var/run/mesh-sync/steer"
btm_ok=0
for _ in $(seq 1 15); do
    stlog=$(vm flint "cat /var/run/mesh-sync/steer-log 2>/dev/null || true")
    if echo "$stlog" | python3 -c "
import sys, json
items = json.load(sys.stdin).get('items', [])
hit = [x for x in items if x.get('mac') == '$sta_mac' and x.get('state') == 'submitted' and isinstance(x.get('token'), int)]
assert hit, items
" 2>/dev/null; then
        btm_ok=1; break
    fi
    sleep 1
done
[ "$btm_ok" = 1 ] || { vm flint "cat /var/run/mesh-sync/steer-log 2>/dev/null || true"; fail "real multi-candidate BTM not submitted by sync-loop"; }
# Verify submitted request appears in LuCI meshmon roaming endpoint with device name
vm flint "ubus call meshmon roaming" | python3 -c "
import sys, json
steers = json.load(sys.stdin).get('steers', [])
assert any(x['mac'] == '$sta_mac' and x['state'] == 'submitted' and x.get('name') == 'Lab-Phone' for x in steers), steers
" || fail "submitted BTM request missing from meshmon roaming"
ok "real multi-candidate 802.11v BTM request (hall + floor1) processed by sync-loop and submitted to hostapd"

step "real mesh-radio channel survey streamed as v4 snapshot"
vm flint "ubus call meshnode survey '{\"dev\":\"$flint_if5\"}'" | grep -q 'started' || fail "meshnode survey start"
rf_ok=0
for _ in $(seq 1 25); do
    if vm flint "ubus call meshmon status" | python3 -c "
import sys, json
by = {n['id']: n for n in json.load(sys.stdin)['nodes']}
rf = by['flint'].get('rf') or []
assert len(rf) >= 1 and rf[0]['dev'] == '$flint_if5' and len(rf[0]['channels']) >= 1, rf
" 2>/dev/null; then
        rf_ok=1; break
    fi
    sleep 2
done
[ "$rf_ok" = 1 ] || fail "streamed v4 channel survey did not appear in meshmon status"
ok "mesh-radio survey ran on hwsim $flint_if5 and streamed v4 survey to controller"

step "centralized radio channel & bandwidth control (radio-list, invalid 149+160 rejection, live radio-set)"
rlist_payload=$(python3 -c 'import json; print(json.dumps(json.dumps({"id":"floor1"})))')
rlist_res=$(submit_web radio-list "$rlist_payload")
echo "$rlist_res" | python3 -c '
import sys, json
r = json.load(sys.stdin)
assert r["state"] == "radios" and r["id"] == "floor1", r
r1 = next((x for x in r["radios"] if x["radio"] == "radio1"), None)
assert r1 and r1["band"] == "5g" and r1["htmode"] == "VHT80" and r1["channel"] == "36", r1
assert any(c["ch"] == 149 for c in r1["channels"]), r1
' || fail "radio-list floor1 failed: $rlist_res"
bad_payload=$(python3 -c 'import json; print(json.dumps(json.dumps({"id":"floor1","radio":"radio1","channel":"149","htmode":"VHT160"})))')
bad_res=$(submit_web radio-set "$bad_payload")
echo "$bad_res" | python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["state"]=="invalid-channel-width", r' || \
    fail "expected invalid-channel-width for 149+VHT160: $bad_res"
set_payload=$(python3 -c 'import json; print(json.dumps(json.dumps({"id":"floor1","radio":"radio1","channel":"149","htmode":"VHT40","txpower":"17","country":"US"})))')
set_res=$(submit_web radio-set "$set_payload")
echo "$set_res" | python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["state"]=="applied" and r["live_channel"]==149 and r["txpower"]==17 and r["country"]=="US", r' || \
    fail "centralized radio-set floor1 failed: $set_res"
vm flint "ubus call meshmon status" | python3 -c '
import sys, json
by = {n["id"]: n for n in json.load(sys.stdin)["nodes"]}
rc = by["floor1"].get("radio_cfg") or []
r1 = next((x for x in rc if x["radio"] == "radio1"), None)
assert r1 and r1["channel"] == "149" and r1["htmode"] == "VHT40" and r1["txpower"] == 17 and r1["country"] == "US", rc
' || fail "radio_cfg not exposed in meshmon status after radio-set"
ok "centralized radio control verified: rejected 149+VHT160, moved floor1 radio1 to ch 149 VHT40 live"

step "real mesh-diag & secret-redaction check on all 3 routers"
for n in flint hall floor1; do
    diag=$(vm "$n" "mesh-diag")
    echo "$diag" | grep -q "PROBLEM" && { echo "$diag"; fail "$n mesh-diag reported a PROBLEM"; }
    echo "$diag" | grep -qiE "MeshHouse|new-mesh-pass|recovery-secret|$sta_mac" && fail "$n mesh-diag leaked private data"
    pss=$(vm "$n" "mesh-diag --json" | python3 -c 'import sys,json; print(json.load(sys.stdin)["budget"]["pss_kb"])')
    ok "$n mesh-diag clean (total mesh PSS: ${pss} KiB)"
done

step "canary removal auto-promotion & AP Leave mesh"
rem_payload=$(python3 -c 'import json; print(json.dumps(json.dumps({"revision":2,"id":"hall"})))')
rem_res=$(submit_web remove "$rem_payload")
echo "$rem_res" | python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["state"]=="removed" and r["canary"]=="floor1", r' || \
    fail "removing canary hall did not auto-promote floor1: $rem_res"
leave_res=$(vm hall "ubus call meshnode leave")
echo "$leave_res" | python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["state"]=="left" and r["keys_removed"]==2, r' || \
    fail "hall leave mesh failed: $leave_res"
ok "removing canary hall auto-promoted floor1; hall left mesh cleanly (2 keys removed)"

step "verify LuCI static assets served by uhttpd on flint"
curl -fsS "http://127.0.0.1:$LUCI_FLINT/luci-static/resources/view/status/mesh.js" > "$WORK/mesh.js"
curl -fsS "http://127.0.0.1:$LUCI_FLINT/luci-static/resources/view/network/mesh.js" > "$WORK/manage.js"
curl -fsS "http://127.0.0.1:$LUCI_FLINT/luci-static/resources/view/network/mesh-node.js" > "$WORK/node.js"
grep -q 'editClientRule' "$WORK/mesh.js" || fail "mesh.js not served"
grep -q 'openRadioModal' "$WORK/mesh.js" || fail "mesh.js radio modal not served"
grep -q 'editAP' "$WORK/manage.js" || fail "manage.js not served"
grep -q 'survey_error' "$WORK/node.js" || fail "node.js not served"
ok "all 3 LuCI 0.9.0 view scripts served cleanly by real OpenWrt uhttpd"

printf '\nPASS: 3-router real OpenWrt %s mesh integration test (%s)\n' "$RELEASE" "$VERSION"
