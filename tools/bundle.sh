#!/bin/sh
# Assemble the release ZIP from dist/: five APKs, install and upgrade guides,
# workstation helpers and one SHA256SUMS covering every file in the archive.
set -eu
cd "$(dirname "$0")/.."
release=$(sed -n 's/^version=//p' tools/build-apk.sh)
[ -n "$release" ] || { echo "no version= line in tools/build-apk.sh" >&2; exit 1; }
version=${release%-r*}
out="dist/mesh-$version"
for name in mesh-agent mesh-controller mesh-sync luci-app-mesh luci-app-mesh-ap; do
    [ -f "dist/$name-$release.apk" ] || { echo "run tools/build-apk.sh first" >&2; exit 1; }
done
rm -rf "$out" "$out.zip"
mkdir -p "$out"
cp dist/*-"$release".apk docs/GUIDE.md docs/INSTALL.md docs/UPGRADE.md tools/install-node.sh tools/roam_probe.py \
    tools/walk_report.py tools/sanitize.py "$out/"
(cd "$out" && sha256sum -- * | sed 's#^\([0-9a-f]*\) \*#\1  #') > "$out.SHA256SUMS"
mv "$out.SHA256SUMS" "$out/SHA256SUMS"
(cd dist && python3 - "mesh-$version" <<'EOF'
import sys, zipfile, pathlib
root = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(root.name + '.zip', 'w', zipfile.ZIP_DEFLATED) as z:
    for p in sorted(root.iterdir()):
        z.write(p, p.name)
EOF
)
echo "dist/mesh-$version.zip"
