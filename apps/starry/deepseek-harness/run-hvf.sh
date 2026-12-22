#!/usr/bin/env bash
# Run the existing DSH cases with native x86_64 macOS QEMU.
set -euo pipefail
cd "$(dirname "$0")/../../.."
app=apps/starry/deepseek-harness
case "${1:-web}" in
    web|smoke|task|tui) config="qemu-x86_64-${1:-web}.toml" ;;
    offline) config=qemu-x86_64.toml ;;
    *) echo "Usage: $0 [web|offline|smoke|task|tui]" >&2; exit 2 ;;
esac

if [[ $(uname -s) != Darwin || $(uname -m) != x86_64 ||
      $(sysctl -n sysctl.proc_translated 2>/dev/null || true) == 1 ||
      $(sysctl -n kern.hv_support) != 1 ]]; then
    echo "DSH: x86_64 HVF requires an Intel Mac with hardware virtualization" >&2
    exit 1
fi
if ! qemu-system-x86_64 -accel help | grep -qx hvf; then
    echo "DSH: install macOS QEMU with HVF support" >&2
    exit 1
fi

# Keep the Mac build and UEFI files separate from Docker's target directory.
export CARGO_TARGET_DIR="$PWD/target/dsh-macos"
export TGOS_IMAGE_EXTRACT_DIR="$PWD/target/axbuild/rootfs"
if [[ ! -s "$TGOS_IMAGE_EXTRACT_DIR/rootfs-x86_64-dsh.img" ]]; then
    echo "DSH: run the Linux image preparation in README.md first" >&2
    exit 1
fi
port=${DSH_WEB_PORT:-3080}
if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
    echo "DSH: invalid DSH_WEB_PORT" >&2
    exit 2
fi

# lwprintf-rs invokes the musl compiler by name, including -print-sysroot.
if ! command -v x86_64-linux-musl-gcc >/dev/null; then
    tools="$CARGO_TARGET_DIR/host-tools"
    mkdir -p "$tools"
    if [[ ! -f "$tools/.headers-ready" ]]; then
        container=${DSH_CONTAINER:-tgoskits-dsh}
        sysroot=$(docker exec "$container" x86_64-linux-musl-gcc -print-sysroot)
        [[ $sysroot == /* && $sysroot != / ]]
        docker cp "$container:$sysroot/include" "$tools/"
        test -s "$tools/include/stdio.h"
        touch "$tools/.headers-ready"
    fi
    cat > "$tools/x86_64-linux-musl-gcc" <<'EOF'
#!/usr/bin/env bash
root=$(dirname "$0")
if [[ $1 == -print-sysroot ]]; then echo "$root"; exit 0; fi
exec clang --target=x86_64-linux-musl --sysroot="$root" -isystem "$root/include" "$@"
EOF
    chmod +x "$tools/x86_64-linux-musl-gcc"
    export PATH="$tools:$PATH"
    export AR_x86_64_unknown_none=rust-ar
fi

tmp=$(mktemp -d)
trap 'rm -f "$tmp/$config"; rmdir "$tmp"' EXIT
sed -e 's/q35,accel=kvm:tcg/q35,accel=hvf/' \
    -e "s/hostfwd=tcp:127\.0\.0\.1:3080-/hostfwd=tcp:127.0.0.1:$port-/" \
    "$app/$config" > "$tmp/$config"
if ! grep -q '"q35,accel=hvf"' "$tmp/$config"; then
    echo "DSH: cannot select HVF in $config" >&2
    exit 1
fi
if [[ $config == qemu-x86_64-web.toml ]]; then
    echo "DSH: HVF Web forwarding 127.0.0.1:$port -> 10.0.2.15:3080"
fi
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
    --qemu-config "$tmp/$config"
