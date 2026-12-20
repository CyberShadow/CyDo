# Windows builder VM

Recreate this scratch VM from the Windows 11 Enterprise Evaluation box
about every 90 days. Check the actual expiration with
`vagrant winrm -c 'cscript.exe //Nologo C:/Windows/System32/slmgr.vbs /dlv'`.
The Vagrant provisioners also install the fallback development environment,
including LDC 1.41.0, MSYS2 and the winget dependencies.

## Create and deploy

Use a persistent directory for the Vagrant environment and its keys. Run
the following from the CyDo repository root to create a new environment.
For a side-by-side replacement, pick a directory, `CYDO_VM_PREFIX` and
forwarded ports distinct from the running VM's. End the prefix with
`_` so the domain ends in `_default`. Keep the same prefix and ports
for subsequent Vagrant commands in that directory.

```sh
vm_dir="$HOME/cydo-windows-builder-b"
install -d -m 0700 "$vm_dir"
cp docs/windows-vm-setup/{Vagrantfile,*.ps1,cydo-windev.yaml} "$vm_dir/"
install -m 0644 "$HOME/.ssh/id_ed25519.pub" "$vm_dir/id_ed25519.pub"
cd "$vm_dir"
export VAGRANT_LIBVIRT_OVMF_CODE=/run/libvirt/nix-ovmf/edk2-x86_64-code.fd
export VAGRANT_LIBVIRT_OVMF_VARS=/run/libvirt/nix-ovmf/edk2-i386-vars.fd
export CYDO_VM_PREFIX=cydo_windows_builder_b_
export CYDO_VM_SSH_PORT=2224 CYDO_VM_RDP_PORT=3391
domain="${CYDO_VM_PREFIX}default"
vagrant up --provider=libvirt
virsh -c qemu:///system domifaddr "$domain" --source lease
vagrant winrm -c 'Get-Content C:/ProgramData/ssh/ssh_host_ed25519_key.pub'
```

Before recreating on a host with a cached box, run
`vagrant box update --provider=libvirt` before `vagrant up`. On a host
without the box, `vagrant up` downloads it. Expect a DHCP
lease on the libvirt management network, typically `192.168.121.0/24`.
The first replacement got `192.168.121.5`. Provisioning generates new SSH
host keys once per VM. From the WinRM output, copy the bare
`ssh-ed25519 AAAA…` public key line into `vm-host-key.pub` in the
Vagrant directory. Register that key before the first SSH connection.
If DHCP reuses an address, remove its old entry with `ssh-keygen -R "$ip"`
after verifying that the lease and WinRM key belong to the replacement.

```sh
ip=192.168.121.5 # Replace with the VM's current lease.
install -d -m 0700 "$HOME/.ssh"
read -r key_type host_key _ < "$vm_dir/vm-host-key.pub"
printf '%s %s %s\n' "$ip" "$key_type" "$host_key" >> "$HOME/.ssh/known_hosts"
```

From the CyDo repository root, deploy with the agent identity that
Vagrant generated in the persistent VM directory. The deployer verifies
the installed version through the trusted account's Nix protocol
handshake. Run the same command after a fork pin update.

```sh
key="$vm_dir/agent_id_ed25519"
CYDO_WINDOWS_VM_KEY="$key" nix run .#windows-vm-deploy -- "$ip"

remote="ssh-ng://nixremote@$ip?remote-program=nix-daemon-windows.exe&ssh-key=$key"
nix store info --json --store "$remote"
nix store info --json --store "ssh-ng://nixremote-untrusted@$ip?remote-program=nix-daemon-windows.exe&ssh-key=$key"
nix build --eval-store auto --store "$remote" --no-link --print-out-paths \
  .#checks.x86_64-windows.daemon-version
```

The two queries should report `trusted: true` and `trusted: false`.
The probe checks the active deployed release's version record against the
locked build. The deployer creates the record by executing the installed
daemon and independently verifies its version over the Nix protocol. The
probe reads that record inside the build. The native startup probe below
checks the executable directly. The `daemon-version` check belongs to
`checks.x86_64-windows` for direct use and for normal distributed builds.
Its output can be cached on the VM.
To force the active VM to run the probe again after a deploy or snapshot
restore, select the VM store explicitly when rebuilding. The Linux
daemon does not delegate check mode to the remote builder.

```sh
nix build --rebuild --eval-store auto --store "$remote" --no-link --print-out-paths \
  .#checks.x86_64-windows.daemon-version
```

The cross build is available with `nix build ".#nix-windows^out"`. It lives
under `legacyPackages.x86_64-linux` because `nix flake check` evaluates
every ordinary package for the local system. The deploy app resolves the
build at runtime. Linux checks can evaluate without fetching the fork.

Both ForceCommand scripts launch the active daemon in stdio mode and
ignore the client's requested command. The endpoints share the same
store. The untrusted account's Modify access to
the store, state and logs is a limitation of the fork's stdio proof of
concept. Both accounts require the agent key. The Defender exclusion
covers `C:\ProgramData\nix`, including the dedicated build directory.

## Start, stop and recover

From the Vagrant directory with the same environment variables, use
`vagrant up --provider=libvirt` to start the VM and `vagrant halt` to stop it.
Use `domain="${CYDO_VM_PREFIX}default"` with the prefix chosen at
creation. The default prefix is `cydo_windows_builder_`. The first
replacement at `192.168.121.5` uses `cydo_windows_builderdefault`
because it was created with `CYDO_VM_PREFIX=cydo_windows_builder`.

After verifying the builder, enable autostart and save a baseline snapshot.

```sh
virsh -c qemu:///system autostart "$domain"
vagrant halt
virsh -c qemu:///system snapshot-create-as "$domain" nix-builder-baseline
vagrant up --provider=libvirt --no-provision
```

To recover that baseline, halt the VM, revert the snapshot and restart it.

```sh
vagrant halt
virsh -c qemu:///system snapshot-revert "$domain" nix-builder-baseline
vagrant up --provider=libvirt --no-provision
```

Autostart and the internal `nix-builder-baseline` snapshot were enabled
on the first replacement. After a successful revert and restart, it
retained its DHCP lease and SSH host key, and both trust queries and the
daemon probe passed.

If a deploy reports that the SSH restart and rollback both failed, use
WinRM from the Vagrant directory. Restore the saved config if it is still
present, then start sshd before retrying the deploy.

```sh
vagrant winrm -c 'if (Test-Path C:/ProgramData/ssh/sshd_config.cydo-previous) { Move-Item -Force C:/ProgramData/ssh/sshd_config.cydo-previous C:/ProgramData/ssh/sshd_config }; Start-Service sshd -ErrorAction Stop'
```
A snapshot retains the evaluation's expiry date. Use a fresh box when it
expires. Destroy a retired VM with `vagrant destroy` from its own Vagrant
directory after verifying the replacement.

## Register with the Linux host's Nix daemon

The host owner should add the following machine to its NixOS configuration
and use a private key path readable by the host Nix daemon. After every
recreation, use the new DHCP lease and host key. Set `publicHostKey` to
the output of `printf '%s\n' 'ssh-ed25519 AAAA…' | base64 -w0`, using
the full key type and public key data from WinRM.

```nix
{
  nix.distributedBuilds = true;
  nix.settings.builders-use-substitutes = false;
  nix.buildMachines = [{
    hostName = "192.168.121.5?remote-program=nix-daemon-windows.exe";
    protocol = "ssh-ng";
    sshUser = "nixremote";
    sshKey = "/root/.ssh/cydo-windows-builder";
    publicHostKey = "<base64 of the public host key line>";
    systems = [ "x86_64-windows" ];
    maxJobs = 1;
  }];
}
```

Once the owner applies this configuration, use
`nix build .#checks.x86_64-windows.daemon-version`. The Linux daemon then
dispatches the build and brings the result back to its own store.

### Connection overhead

On the shared VM, three warm trivial builds through the Linux daemon
took 6.7–7.6 seconds after removing the PowerShell version guard, down
from 10.6–10.9 seconds. The hook took 2.3–2.8 seconds from connecting
to copying dependencies, down from 5.0–5.9 seconds.

On the trusted endpoint, the time from SSH exec acknowledgement to the
first Nix greeting was 2.01–2.17 seconds. Guest probes as `vagrant`
reached the greeting in 65–155 ms with the executable and 110–145 ms
with the batch script. A separate non-interactive PowerShell startup
took 2.00–2.80 seconds as `vagrant`. These measurements point to the
OpenSSH session's PowerShell startup as the main remaining cost, with
session and profile overhead still included in the live measurement.

The VM's OpenSSH 8.0 [runs external commands through its configured shell](https://github.com/PowerShell/openssh-portable/blob/1137942918204a72af0b5f1fc2a96a2cfdccc26c/contrib/win32/win32compat/w32-doexec.c#L285-L350),
so every command, including the `nixremote` `ForceCommand`, paid for a
PowerShell start. `bootstrap-ssh.ps1` now sets
`HKLM:\SOFTWARE\OpenSSH\DefaultShell` to `C:\Windows\System32\cmd.exe`,
and `deploy.ps1` applies the same value to an existing VM. sshd reads it for
each new session, so no restart is needed.

On the shared VM, the time for `nix store info` through the trusted
endpoint (connect to result) dropped from 1.29–1.35 seconds to
0.37–0.41 seconds. A plain `ssh vagrant@… ver` takes 0.32 seconds, and an
explicit `powershell.exe -NoProfile -Command …` takes 1.4–1.6 seconds
(2.5–2.8 seconds before the change). Fresh trivial `x86_64-windows`
derivations built through the host daemon in 3.7–5.7 seconds end to end,
compared with 6.7–7.6 seconds in the earlier measurement above.

Remote commands over SSH now run under cmd.exe. Run PowerShell
explicitly: `ssh vagrant@$ip 'powershell.exe -NoProfile -Command
$PSVersionTable.PSVersion'`. Interactive sessions also start in cmd.exe.
Set `CYDO_WINDOWS_VM_SSH_OPTIONS` to pass extra options (such as
`-o UserKnownHostsFile=…`) to the deployer's SSH commands.

Host-side SSH multiplexing could save transport and authentication time,
while each channel would still start a shell and daemon.

## Windows native startup regression probe

On fork pin `8fe23d4a`, launching the installed MinGW daemon from
sandboxed PowerShell returned `-1073741502` (`0xC0000142`,
`STATUS_DLL_INIT_FAILED`) without printing its version. Fork commit
`ee304cc83ab7` fixed startup for builds running without a Windows user
profile. The probe now records exit status `0` followed by the
installed daemon version.

Save this as `daemon-exec-repro.nix` and run
`nix build --eval-store auto --store "$remote" --no-link --print-out-paths --file daemon-exec-repro.nix`.
Read the output with `nix store cat --store "$remote" <out>`. The
derivation records the native exit status as its first output line. Change
the derivation name for a fresh run if the VM already has a cached result.

```nix
derivation {
  name = "windows-daemon-exec-repro";
  system = "x86_64-windows";
  allowSubstitutes = false;
  SystemRoot = "C:\\Windows";
  windir = "C:\\Windows";
  ComSpec = "C:\\Windows\\System32\\cmd.exe";
  PATH = "C:\\Windows\\System32;C:\\Windows";
  PATHEXT = ".COM;.EXE;.BAT;.CMD";
  builder = "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
  args = [ "-NoProfile" "-NonInteractive" "-Command" ''
    $root = 'C:/ProgramData/CyDo-Nix'
    $release = Get-Content -LiteralPath "$root/current.txt"
    $version = & "$root/$release/nix-daemon-windows.exe" --version
    Set-Content -LiteralPath $env:out -Value @($LASTEXITCODE, $version) -Encoding ASCII
  '' ];
}
```
