#!/bin/sh
# Add the signed mesh-code package feed to an OpenWrt 25.12 router (apk-tools v3).
# Run on the router as root:
#
#   wget -qO- https://raw.githubusercontent.com/miercolesv/mesh-openwrt/main/tools/add-feed.sh | sh
#
# Installs the feed's public key in /etc/apk/keys/, adds the feed to
# /etc/apk/repositories.d/customfeeds.list (once), lets packages that were
# installed from .apk files follow the feed, and runs apk update. It installs
# nothing: afterwards use apk add, and later apk update && apk upgrade.
#
# Optional argument: a different feed URL (the directory holding packages.adb).
set -e
FEED=${1:-https://raw.githubusercontent.com/miercolesv/mesh-openwrt/feed}
FEED=${FEED%/}
KEY=/etc/apk/keys/mesh-feed.pem
LIST=/etc/apk/repositories.d/customfeeds.list
LINE=$FEED/packages.adb
NAMES='mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh'

die() { echo "add-feed: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run this as root"
command -v apk >/dev/null 2>&1 || die "this needs OpenWrt 25.12 or later (apk)"

mkdir -p /etc/apk/keys /etc/apk/repositories.d
wget -q -O "$KEY.tmp" "$FEED/mesh-feed.pem" || { rm -f "$KEY.tmp"; die "could not download $FEED/mesh-feed.pem"; }
if [ "$(head -n 1 "$KEY.tmp")" != '-----BEGIN PUBLIC KEY-----' ] ||
   [ "$(grep -c -- '-----' "$KEY.tmp")" != 2 ]; then
    rm -f "$KEY.tmp"
    die "$FEED/mesh-feed.pem is not a single PEM public key"
fi
mv "$KEY.tmp" "$KEY"
chmod 644 "$KEY"

touch "$LIST"
if grep -qxF "$LINE" "$LIST"; then
    echo "feed already listed in $LIST"
else
    echo "$LINE" >> "$LIST"
    echo "added $LINE to $LIST"
fi

# A package installed from a local .apk file is pinned to that file in
# /etc/apk/world ("name><Q1..."), and apk upgrade would never replace it.
if [ -f /etc/apk/world ]; then
    for name in $NAMES; do
        sed -i "s/^$name><.*/$name/" /etc/apk/world
    done
fi

# apk update also reads the other feeds and fails if any of them is down.
apk update || echo "add-feed: apk update reported a problem (see above)" >&2
apk search -x mesh-agent | grep -q . || die "the mesh feed could not be read: check the messages above"
echo
echo "Feed ready. Available:"
for name in $NAMES; do apk search -x "$name"; done
echo
echo "Install on an AP:          apk add mesh-agent mesh-sync luci-app-mesh-ap"
echo "Install on the controller: apk add mesh-agent mesh-sync luci-app-mesh-ap mesh-controller luci-app-mesh"
echo "Update later:              apk update && apk upgrade"
