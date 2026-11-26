set -eu

[ -z "${CYDO_SKIP_VERSION_GENERATION:-}" ] || exit 0
cd -P "$(dirname "$0")/.."
version_file=build/cydo-version.txt
if [ "$(git rev-parse --show-toplevel 2>/dev/null)" != "$(pwd -P)" ] ||
    [ "$(git rev-parse --is-shallow-repository)" != false ]; then
    rm -f "$version_file"
    exit 0
fi
count=$(git rev-list --count HEAD)
version="0.0.$count"

if ! printf '%s' "$version" | cmp -s - "$version_file"; then
    mkdir -p build
    printf '%s' "$version" > "$version_file"
fi
