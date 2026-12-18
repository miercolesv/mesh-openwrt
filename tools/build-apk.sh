#!/bin/sh
# Host-only build of the architecture-independent mesh packages.
#
# Either point STAGING_DIR_HOST at an unpacked OpenWrt 25.12.6 SDK's
# staging_dir/host (uses its fakeroot and apk), or set APK to an apk-tools v3
# binary such as the one from tools/build-host-tools.sh and have fakeroot on PATH.
set -eu
cd "$(dirname "$0")/.."
version=0.8.0-r1
if [ -n "${STAGING_DIR_HOST:-}" ]; then
    export STAGING_DIR_HOST
    APK="$STAGING_DIR_HOST/bin/apk"
    FAKEROOT="$STAGING_DIR_HOST/bin/fakeroot"
else
    : "${APK:?Set STAGING_DIR_HOST to the SDK staging_dir/host, or APK to an apk-tools v3 binary}"
    FAKEROOT=${FAKEROOT:-fakeroot}
fi
mkdir -p dist
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Hooks never touch wireless, network or sync state. mesh-sync has none:
# restarting its watchdog during a confirmation window would roll back.
cat > "$tmp/luci.sh" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
rm -f /tmp/luci-indexcache* 2>/dev/null
rm -rf /tmp/luci-modulecache 2>/dev/null
[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload
exit 0
EOF
cat > "$tmp/controller.sh" <<'EOF'
#!/bin/sh
# Monitoring is read-only, so reconnecting the streams is safe at any time.
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
/etc/init.d/meshmon enabled 2>/dev/null && /etc/init.d/meshmon restart
exit 0
EOF

for name in mesh-agent mesh-controller luci-app-mesh luci-app-mesh-ap mesh-sync; do
    root="$tmp/$name"
    deps='ucode ucode-mod-fs'
    scripts=''
    src="packages/$name/files"
    case "$name" in
      mesh-agent)
        deps="$deps ucode-mod-ubus ucode-mod-nl80211 ucode-mod-uci ucode-mod-uloop"
        install -Dm755 "$src/$name" "$root/usr/bin/$name"
        install -Dm755 "$src/mesh-diag" "$root/usr/sbin/mesh-diag"
        install -Dm755 "$src/mesh-radio" "$root/usr/sbin/mesh-radio" ;;
      mesh-controller)
        deps="$deps dropbear ucode-mod-uci"
        scripts="--script post-upgrade:$tmp/controller.sh"
        install -Dm755 "$src/mesh-roam" "$root/usr/bin/mesh-roam"
        install -Dm755 "$src/$name" "$root/usr/bin/$name"
        install -Dm755 "$src/meshmon" "$root/etc/init.d/meshmon" ;;
      mesh-sync)
        deps="$deps ucode-mod-uci ucode-mod-ubus ucode-mod-socket ucode-mod-digest dropbear ubus"
        install -Dm600 "$src/pair.uc" "$root/usr/share/mesh-sync/pair.uc"
        install -Dm755 "$src/mesh-sync" "$root/usr/bin/mesh-sync"
        install -Dm755 "$src/init" "$root/etc/init.d/meshsync"
        install -Dm600 "$src/main.uc" "$root/usr/share/mesh-sync/main.uc" ;;
      luci-app-mesh-ap)
        deps="$deps mesh-sync mesh-agent luci-base rpcd-mod-ucode ucode-mod-uci"
        scripts="--script post-install:$tmp/luci.sh --script post-upgrade:$tmp/luci.sh"
        install -Dm644 "$src/meshnode" "$root/usr/share/rpcd/ucode/meshnode"
        install -Dm644 "$src/node.js" "$root/www/luci-static/resources/view/network/mesh-node.js"
        install -Dm644 "$src/menu.json" "$root/usr/share/luci/menu.d/$name.json"
        install -Dm644 "$src/acl.json" "$root/usr/share/rpcd/acl.d/$name.json" ;;
      luci-app-mesh)
        deps="$deps mesh-controller luci-base rpcd-mod-ucode ucode-mod-uci"
        scripts="--script post-install:$tmp/luci.sh --script post-upgrade:$tmp/luci.sh"
        install -Dm644 "$src/meshsync" "$root/usr/share/rpcd/ucode/meshsync"
        install -Dm644 "$src/manage.js" "$root/www/luci-static/resources/view/network/mesh.js"
        install -Dm644 "$src/meshmon" "$root/usr/share/rpcd/ucode/meshmon"
        install -Dm644 "$src/menu.json" "$root/usr/share/luci/menu.d/$name.json"
        install -Dm644 "$src/acl.json" "$root/usr/share/rpcd/acl.d/$name.json"
        install -Dm644 "$src/mesh.js" "$root/www/luci-static/resources/view/status/mesh.js" ;;
    esac
    # fakeroot records package ownership without modifying the source tree.
    # shellcheck disable=SC2016,SC2086 # inner script expands its own args; scripts holds whole words
    "$FAKEROOT" sh -ec '
        apk=$1 root=$2 name=$3 version=$4 deps=$5 out=$6; shift 6
        "$apk" mkpkg --info "name:$name" --info "version:$version" \
          --info "arch:noarch" --info "description:OpenWrt mesh system ($name)" \
          --info "depends:$deps" "$@" --files "$root" --output "$out"
    ' sh "$APK" "$root" "$name" "$version" "$deps" "$tmp/$name.apk" $scripts
    out="dist/$name-$version.apk"
    "$APK" verify --allow-untrusted "$tmp/$name.apk" >/dev/null
    mv "$tmp/$name.apk" "$out"
done
(cd dist && sha256sum ./*-"$version".apk | sed 's# \./# #' > SHA256SUMS && cat SHA256SUMS)
