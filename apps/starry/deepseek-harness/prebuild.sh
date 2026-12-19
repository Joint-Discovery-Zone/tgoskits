#!/usr/bin/env bash
set -euo pipefail

app_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
arch="${STARRY_ARCH:?prebuild: STARRY_ARCH required}"
overlay="${STARRY_OVERLAY_DIR:?prebuild: STARRY_OVERLAY_DIR required}"
if [[ "$arch" != x86_64 ]]; then
    echo "prebuild: DeepSeek Harness is configured for x86_64, not $arch" >&2
    exit 1
fi
if ! command -v npm >/dev/null; then
    echo 'prebuild: host npm is required to install the locked DSH packages' >&2
    exit 1
fi

node_dir="$app_dir/../node-lang"
STARRY_APP_DIR="$node_dir" NODE_LANG_NODE_MAJOR=24 NODE_LANG_WITH_BASH=1 bash "$node_dir/prebuild.sh"
# The Node app also installs its own test programs, which DSH does not use.
rm -- "$overlay/usr/bin/"{node-carpet.js,node-cli-carpet.sh,run_node_carpet.sh}

# Install Linux/musl native addons even when the host itself uses glibc.
install_dir="$overlay/opt/deepseek-harness"
mkdir -p "$install_dir"
cp "$app_dir/"package{,-lock}.json "$install_dir/"
(
    cd "$install_dir"
    npm ci --ignore-scripts --no-audit --no-fund --os=linux --cpu=x64 --libc=musl
)
test -f "$install_dir/node_modules/@deepseek-ai/dsh/lib/bin.js"
test -f "$install_dir/node_modules/node-addon-require-builtin-linux-x64-musl/prebuilt/linux-x64-musl-napi-v9.node"

install -Dm0755 "$app_dir/dsh.sh" "$overlay/usr/bin/dsh"
install -m0644 "$app_dir/web-smoke.mjs" "$install_dir/"
install -Dm0755 "$app_dir/tui.mjs" "$overlay/usr/bin/dsh-tui"
install -m0644 "$app_dir/task-smoke.mjs" "$install_dir/"
