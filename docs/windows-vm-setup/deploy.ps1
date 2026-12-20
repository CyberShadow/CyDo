param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9]{32}-nix-[a-zA-Z0-9._+-]+$')]
    [string]$Release,
    [Parameter(Mandatory)]
    [string]$ExpectedVersion
)

$ErrorActionPreference = 'Stop'
$root = 'C:\ProgramData\CyDo-Nix'
$storeRoot = 'C:\ProgramData\nix'
$sshRoot = 'C:\ProgramData\ssh'
$archive = 'C:\Users\vagrant\cydo-nix-release.tar'

function Invoke-Icacls {
    & icacls.exe @args | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed for $args" }
}

function Set-DeploymentFile($Path, $Content) {
    if ((Test-Path -LiteralPath $Path) -and (Get-Content -LiteralPath $Path -Raw) -ceq $Content) {
        return
    }
    Set-Content -LiteralPath $Path -Value $Content -Encoding Ascii -NoNewline
}

if (-not (Test-Path -LiteralPath $root)) {
    New-Item -ItemType Directory -Path $root | Out-Null
}
Invoke-Icacls $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX'

$releasePath = Join-Path $root $Release
$newRelease = -not (Test-Path -LiteralPath $releasePath)
$stage = $releasePath
if ($newRelease) {
    $stage = Join-Path $root 'stage'
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    New-Item -ItemType Directory -Path $stage | Out-Null
    & "$env:SystemRoot\System32\tar.exe" -xf $archive -C $stage
    if ($LASTEXITCODE -ne 0) { throw 'Extracting the daemon release failed' }
}
$version = & "$stage\nix-daemon-windows.exe" --version
if ($LASTEXITCODE -ne 0) { throw 'The staged daemon could not start' }
$expected = "nix-daemon-windows (Nix) $ExpectedVersion"
if ($version -isnot [string] -or $version -cne $expected) {
    throw "Expected '$expected', got '$version'"
}

$configPath = Join-Path $sshRoot 'sshd_config'
$config = Get-Content -LiteralPath $configPath -Raw
$match = @"
# BEGIN CyDo Nix endpoints
Match User nixremote
    AuthenticationMethods publickey
    AuthorizedKeysFile __PROGRAMDATA__/ssh/nixremote_authorized_keys
    DisableForwarding yes
    PermitTTY no
    ForceCommand C:/ProgramData/CyDo-Nix/nixremote.cmd
Match User nixremote-untrusted
    AuthenticationMethods publickey
    AuthorizedKeysFile __PROGRAMDATA__/ssh/nixremote-untrusted_authorized_keys
    DisableForwarding yes
    PermitTTY no
    ForceCommand C:/ProgramData/CyDo-Nix/nixremote-untrusted.cmd
# END CyDo Nix endpoints
"@
$match = ($match -replace '\r?\n', "`r`n") + "`r`n"
$managedBlock = '(?ms)^# BEGIN CyDo Nix endpoints\r?\n.*?^# END CyDo Nix endpoints\r?\n'
$oldBlock = [regex]::Match($config, $managedBlock)
if ($oldBlock.Success) {
    $updated = $config.Remove($oldBlock.Index, $oldBlock.Length).Insert($oldBlock.Index, $match)
} else {
    # Put the dedicated key file before the box's Match Group administrators.
    $firstMatch = [regex]::Match($config, '(?im)^\s*Match\s')
    $position = $config.Length
    if ($firstMatch.Success) { $position = $firstMatch.Index }
    $updated = $config.Insert($position, "`r`n$match")
}

$configChanged = $updated -cne $config
$candidate = "$configPath.cydo-new"
$validationPath = $configPath
if ($configChanged) {
    Set-DeploymentFile $candidate $updated
    $validationPath = $candidate
}
$sshd = (Get-CimInstance Win32_Service -Filter "Name = 'sshd'").PathName.Trim('"')
& $sshd -t -f $validationPath
if ($LASTEXITCODE -ne 0) { throw 'The proposed sshd_config did not pass validation' }

$accounts = [ordered]@{
    'nixremote' = '--extra-experimental-features windows-builder --force-trusted'
    'nixremote-untrusted' = '--force-untrusted'
}
$admins = Get-LocalGroup -SID 'S-1-5-32-544'
$key = (Get-Content -LiteralPath 'C:\Users\vagrant\agent_id_ed25519.pub' -Raw).Trim()
foreach ($user in $accounts.Keys) {
    if (-not (Get-LocalUser -Name $user -ErrorAction SilentlyContinue)) {
        $password = ConvertTo-SecureString ("aZ1!" + [guid]::NewGuid().ToString('N')) -AsPlainText -Force
        New-LocalUser -Name $user -Password $password -PasswordNeverExpires | Out-Null
    }
    if ($user -eq 'nixremote' -and -not (Get-LocalGroupMember $admins | Where-Object Name -eq "$env:COMPUTERNAME\$user")) {
        Add-LocalGroupMember -Group $admins -Member "$env:COMPUTERNAME\$user"
    }

    $auth = Join-Path $sshRoot "${user}_authorized_keys"
    Set-DeploymentFile $auth "$key`r`n"
    Invoke-Icacls $auth /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F'

    # Keep the daemon's protocol on the native process's stdin and stdout.
    # Run the same daemon for every SSH command, without inspecting client input.
    $wrapper = @"
@echo off
setlocal
set /p "release="<"$root\current.txt"
set "NIX_CONFIG=build-dir = C:/ProgramData/nix/build"
"$root\%release%\nix-daemon-windows.exe" --stdio --extra-experimental-features daemon-trust-override $($accounts[$user])
"@
    Set-DeploymentFile "$root\$user.cmd" ($wrapper -replace '\r?\n', "`r`n")
}

# Stdio endpoints use the same local store directly. Both accounts need
# Modify on the store, state and log directories, as on the reference VM.
foreach ($directory in 'store', 'state', 'log', 'build') {
    $path = Join-Path $storeRoot $directory
    if (-not (Test-Path -LiteralPath $path)) {
        New-Item -ItemType Directory -Path $path -Force | Out-Null
    }
    if ($directory -ne 'build') {
        Invoke-Icacls $path /grant:r 'nixremote:(OI)(CI)M' 'nixremote-untrusted:(OI)(CI)M'
    }
}
if ($storeRoot -notin (Get-MpPreference).ExclusionPath) {
    Add-MpPreference -ExclusionPath $storeRoot
}

Set-DeploymentFile "$stage\version.txt" "$version`r`n"
if ($newRelease) {
    Move-Item -LiteralPath $stage -Destination $releasePath
    Remove-Item -LiteralPath $archive
    Write-Output "Installed $Release"
} else {
    Write-Output "Already installed $Release"
}

$previousConfig = "$configPath.cydo-previous"
$noBackup = [System.Management.Automation.Language.NullString]::Value
if ($configChanged) {
    # The backup also records that sshd has yet to accept the replacement.
    # Preserve the last working config if a previous run was interrupted.
    if (Test-Path -LiteralPath $previousConfig) {
        [IO.File]::Replace($candidate, $configPath, $noBackup)
    } else {
        [IO.File]::Replace($candidate, $configPath, $previousConfig)
    }
}
if (Test-Path -LiteralPath $previousConfig) {
    try {
        Restart-Service sshd
    } catch {
        $restartFailure = $_
        try {
            [IO.File]::Replace($previousConfig, $configPath, $noBackup)
            Start-Service sshd
        } catch {
            throw "sshd restart failed ($restartFailure) and rollback could not restore service ($_). Recover over Vagrant WinRM."
        }
        throw "sshd restart failed ($restartFailure). The previous config is restored and sshd is running."
    }
    Remove-Item -LiteralPath $previousConfig
    Write-Output 'Configured OpenSSH for the Nix endpoints'
}

$current = Join-Path $root 'current.txt'
$active = "$Release`r`n"
if (-not (Test-Path -LiteralPath $current)) {
    Set-DeploymentFile "$current.new" $active
    [IO.File]::Move("$current.new", $current)
} elseif ((Get-Content -LiteralPath $current -Raw) -cne $active) {
    Set-DeploymentFile "$current.new" $active
    [IO.File]::Replace("$current.new", $current, [System.Management.Automation.Language.NullString]::Value)
}

# Run SSH commands through cmd.exe instead of PowerShell, whose startup costs
# about 2 s per connection. sshd reads the value for each new session, so no
# restart is needed and running sessions are unaffected.
$defaultShell = 'C:\Windows\System32\cmd.exe'
$openSshKey = 'HKLM:\SOFTWARE\OpenSSH'
if ((Get-ItemProperty -Path $openSshKey -Name DefaultShell -ErrorAction SilentlyContinue).DefaultShell -cne $defaultShell) {
    New-ItemProperty -Path $openSshKey -Name DefaultShell -Value $defaultShell -PropertyType String -Force | Out-Null
    Write-Output 'Set the OpenSSH default shell to cmd.exe'
}
