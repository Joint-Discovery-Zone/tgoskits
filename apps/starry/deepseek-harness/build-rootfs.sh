#!/usr/bin/env bash
# Build once on the Linux host. Keep npm's many small files off shared mounts.
set -euo pipefail
cd "${STARRY_APP_DIR:?}"
output="${STARRY_ROOTFS:?}"
base="${STARRY_WORKSPACE:?}/target/axbuild/rootfs/rootfs-x86_64-alpine.img"
[[ "${STARRY_ARCH:?}" == x86_64 && "${output##*/}" == rootfs-x86_64-dsh.img ]]
if [[ $(uname -s) == Darwin ]]; then
    # The Alpine provisioning tools run on Linux. Share only the finished disk.
    if [[ ! -s "$output" || "${DSH_REBUILD:-0}" == 1 ]]; then
        echo "DSH: prepare $output in Linux first (see README.md)" >&2
        exit 1
    fi
    echo "DSH: using prebuilt Linux image $output"
    exit 0
fi

exec 9>"$output.lock"
flock 9
if [[ ! -s "$base" ]]; then
    (cd "$STARRY_WORKSPACE" && cargo xtask starry rootfs --arch x86_64)
fi

key=$(
    {
        stat -c '%s %y' "$base"
        sha256sum build-rootfs.sh prebuild.sh ../node-lang/prebuild.sh package{,-lock}.json dsh.sh *.mjs
    } | sha256sum
)
if [[ "${DSH_REBUILD:-0}" != 1 && -s "$output" && -f "$output.key" && "$(<"$output.key")" == "$key" ]]; then
    echo "DSH: reusing $output"
    exit 0
fi

work=$(mktemp -d /tmp/starry-dsh.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
export STARRY_STAGING_ROOT="$work/root" STARRY_OVERLAY_DIR="$work/overlay"
STARRY_ROOTFS="$base" bash ./prebuild.sh

# node-lang installs Alpine packages in the staging tree. Restore guest DNS
# after apk and add just the DSH files and the musl search path from the overlay.
root="$STARRY_STAGING_ROOT"
debugfs -R 'cat /etc/resolv.conf' "$base" > "$root/etc/resolv.conf"
test -s "$root/etc/resolv.conf"
chmod 0700 "$root/root"
mkdir -p "$root/opt"
mv "$STARRY_OVERLAY_DIR/opt/deepseek-harness" "$root/opt/"
cp -a "$STARRY_OVERLAY_DIR/etc" "$root/"
install -m0755 "$STARRY_OVERLAY_DIR"/usr/bin/dsh{,-tui} "$root/usr/bin/"
test -x "$root/bin/bash"
test -x "$root/usr/bin/node"

# Populate in one pass, then publish atomically alongside the managed drive.
mke2fs -q -t ext4 -b 4096 -d "$root" "$work/rootfs.img" 5G
tmp=$(mktemp "$output.XXXXXXXX")
trap 'rm -rf -- "$work"; rm -f -- "$tmp"' EXIT
cp --sparse=always "$work/rootfs.img" "$tmp"
mv -f "$tmp" "$output"
printf '%s\n' "$key" > "$output.key"
echo "DSH: prepared $output"
