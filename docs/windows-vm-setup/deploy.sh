if [[ $# != 1 || ! $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]; then
    echo "Usage: nix run .#windows-vm-deploy -- <host>" >&2
    exit 2
fi

host=$1
key=$(realpath -e -- "${CYDO_WINDOWS_VM_KEY:-docs/windows-vm-setup/agent_id_ed25519}")
# Optional extra ssh options, e.g. "-o UserKnownHostsFile=/path/known_hosts".
read -ra extra_ssh_options <<<"${CYDO_WINDOWS_VM_SSH_OPTIONS:-}"
ssh_options=(-i "$key" -o BatchMode=yes -o IdentitiesOnly=yes "${extra_ssh_options[@]}")
target=vagrant@"$host"
package_ref=$CYDO_WINDOWS_NIX_FLAKE#legacyPackages.x86_64-linux.nix-windows
package=$(nix build --no-link --print-out-paths "${package_ref}^out")
release=${package##*/}

version=$(nix eval --raw "$package_ref.version")
if [[ ! $version =~ ^[a-zA-Z0-9._+-]+$ ]]; then
    echo "Unexpected Windows Nix version: $version" >&2
    exit 1
fi
expected_banner="nix-daemon-windows (Nix) $version"

# The release is the basename of a local Nix store path.
# shellcheck disable=SC2029
installed=$(ssh "${ssh_options[@]}" "$target" "powershell.exe -NoProfile -Command Test-Path -LiteralPath C:/ProgramData/CyDo-Nix/$release" | tr -d '\r')
case "$installed" in
    True) ;;
    False)
        archive=$(mktemp)
        trap 'rm -f -- "$archive"' EXIT
        tar -chf "$archive" -C "$package/bin" .
        scp "${ssh_options[@]}" "$archive" "$target:cydo-nix-release.tar"
        ;;
    *)
        echo "Unexpected response to Windows release query: $installed" >&2
        exit 1
        ;;
esac
scp "${ssh_options[@]}" "$CYDO_WINDOWS_PROVISIONING/deploy.ps1" "$target:cydo-nix-deploy.ps1"
# shellcheck disable=SC2029
ssh "${ssh_options[@]}" "$target" "powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:/Users/vagrant/cydo-nix-deploy.ps1 -Release $release -ExpectedVersion $version"

ssh_key_uri=$(jq -rn --arg key "$key" '$key | @uri')
remote="ssh-ng://nixremote@$host?ssh-key=$ssh_key_uri"
actual_version=$(
    NIX_SSHOPTS="-oBatchMode=yes -oIdentitiesOnly=yes ${CYDO_WINDOWS_VM_SSH_OPTIONS:-} ${NIX_SSHOPTS:-}" \
        nix store info --json --store "$remote" | jq -er '.version | strings'
)
actual="nix-daemon-windows (Nix) $actual_version"
if [[ $actual != "$expected_banner" ]]; then
    echo "Expected $expected_banner, got $actual" >&2
    exit 1
fi
printf '%s\n' "$actual"
