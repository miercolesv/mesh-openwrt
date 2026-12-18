#!/bin/sh
# Install or upgrade mesh-code on one OpenWrt node over SSH, from Linux or macOS.
#
#   sh install-node.sh [--controller] [--restart] [--no-luci] ADDRESS
#
# Run it from the extracted release folder (APKs and SHA256SUMS next to it), or
# set APK_DIR. --controller adds mesh-controller and luci-app-mesh (the Flint).
# --restart restarts the sync watchdog on a node that already runs mesh-code.
# --no-luci skips the Mesh node page (luci-app-mesh-ap) on an AP without LuCI.
# Needs ssh and scp with working root login and a verified host key.
set -eu

usage() {
    echo "usage: $0 [--controller] [--restart] [--no-luci] [--allow-unverified] ADDRESS" >&2
    exit 2
}
controller=0
restart=0
luci=1
allow_unverified=0
while [ $# -gt 1 ]; do
    case "$1" in
        --controller) controller=1 ;;
        --restart) restart=1 ;;
        --no-luci) luci=0 ;;
        --allow-unverified) allow_unverified=1 ;;
        *) usage ;;
    esac
    shift
done
[ $# -eq 1 ] || usage
node=$1
case "$node" in -*|*[!A-Za-z0-9.:_@-]*|'') usage ;; esac

dir=${APK_DIR:-$(dirname "$0")}
version=${VERSION:-}
if [ -z "$version" ]; then
    for f in "$dir"/mesh-agent-*.apk; do
        [ -f "$f" ] || continue
        version=${f##*/mesh-agent-}
        version=${version%.apk}
        break
    done
fi
: "${version:=0.9.0-r2}"
case "$version" in ''|*[!A-Za-z0-9._+-]*)
    echo "invalid package version: $version" >&2
    exit 2 ;;
esac
names='mesh-agent mesh-sync'
[ "$luci" = 1 ] && names="$names luci-app-mesh-ap"
[ "$controller" = 1 ] && names="$names mesh-controller luci-app-mesh"

if [ ! -f "$dir/SHA256SUMS" ] && [ "$allow_unverified" != 1 ]; then
    echo "missing $dir/SHA256SUMS (pass --allow-unverified to install local unsigned builds without checksums)" >&2
    exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then sum='sha256sum'; else sum='shasum -a 256'; fi
set --
remote=''
for name in $names; do
    file="$name-$version.apk"
    [ -f "$dir/$file" ] || {
        echo "missing $dir/$file" >&2
        echo "run this from the unzipped mesh-$(echo "$version" | cut -d- -f1) bundle, set APK_DIR, or build the packages with tools/build-apk.sh" >&2
        exit 1
    }
    if [ -f "$dir/SHA256SUMS" ]; then
        hash=$(cd "$dir" && $sum "$file" | cut -d' ' -f1)
        grep -qxF "$hash  $file" "$dir/SHA256SUMS" || { echo "checksum mismatch: $file" >&2; exit 1; }
    else
        echo "warning: installing $file without SHA256SUMS (--allow-unverified)" >&2
    fi
    set -- "$@" "$dir/$file"
    remote="$remote /tmp/$file"
done

target=$node
case "$node" in *@*) ;; *) target="root@$node" ;; esac

# scp -O uses the legacy protocol, because the routers have no sftp server.
scp -O "$@" "$target:/tmp/"
cmd="apk update && apk add ucode-mod-socket ucode-mod-digest ucode-mod-uloop && apk add --allow-untrusted$remote"
[ "$restart" = 1 ] && cmd="$cmd && { [ -z \"\$(uci -q get meshsync.local.id)\" ] || /etc/init.d/meshsync restart; }"
cmd="$cmd && apk info -v | grep -E '^(mesh-|luci-app-mesh)'"
# shellcheck disable=SC2029 # the command is meant to be built here and run there
ssh "$target" "$cmd"
echo "done: $node"
