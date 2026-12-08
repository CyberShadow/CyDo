#!/usr/bin/env bash
# Run from the repository root inside nix develop. The fixture directory must
# contain data/cydo/cydo.db and config/cydo/config.yaml.
set -euo pipefail

fixture=$(realpath "${1:?fixture directory}")
port=${2:?loopback port (other than 3940)}
if [[ ! $port =~ ^[0-9]+$ || $port == 3940 || $port == 0 ]]; then
    echo "Choose a dedicated nonzero port other than 3940" >&2
    exit 2
fi
test -f "$fixture/data/cydo/cydo.db"
test -f "$fixture/config/cydo/config.yaml"
mkdir -p "$fixture"/{home,cache,runtime,tmp,bin}
ln -sf "$(command -v git)" "$fixture/bin/git"
ln -sf "$(command -v env)" "$fixture/bin/env"
ln -sfnT ../config "$fixture/home/.config"
mount=/tmp/task-list-fixture

# A read-only host mount protects production checkouts and state. A private
# HOME, XDG dirs and restricted PATH keep production agent profiles out.
exec bwrap --die-with-parent --unshare-pid --ro-bind / / --dev /dev --proc /proc \
    --tmpfs /tmp --bind "$fixture" "$mount" --clearenv \
    --setenv HOME "$mount/home" \
    --setenv XDG_DATA_HOME "$mount/data" --setenv XDG_CACHE_HOME "$mount/cache" \
    --setenv XDG_RUNTIME_DIR "$mount/runtime" --setenv TMPDIR "$mount/tmp" \
    --setenv PATH "$mount/bin" --setenv CYDO_AUTH disabled \
    --setenv CYDO_LISTEN_ADDRESS 127.0.0.1 --setenv CYDO_LISTEN_PORT "$port" \
    --chdir "$PWD" "$PWD/build/cydo"
