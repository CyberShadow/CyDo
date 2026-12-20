# Bootstrap OpenSSH Server on a freshly provisioned Win11 Vagrant box and inject
# the host's public key, so that `ssh -p 2222 vagrant@127.0.0.1 ...` works
# afterwards. Runs elevated via the Vagrantfile shell provisioner.

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

Write-Host "==> Ensuring OpenSSH Server is present..."
# We deliberately avoid the WindowsCapability/Windows Update mechanism here -
# it has been unreliable on this box (10-30 minute installs, services in
# "marked for deletion" state, Installed-marker without on-disk binaries).
# Instead we install Win32-OpenSSH directly from its GitHub release - small,
# offline-safe, and ships its own install-sshd.ps1.
if (-not (Get-Service -Name sshd -ErrorAction SilentlyContinue)) {
    $installDir    = "C:\Program Files\OpenSSH-Win64"
    $installScript = Join-Path $installDir "install-sshd.ps1"

    if (-not (Test-Path $installScript)) {
        Write-Host "    Downloading Win32-OpenSSH from GitHub..."
        $url = "https://github.com/PowerShell/Win32-OpenSSH/releases/latest/download/OpenSSH-Win64.zip"
        $zip = Join-Path $env:TEMP "OpenSSH-Win64.zip"
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
        Expand-Archive -Path $zip -DestinationPath "C:\Program Files" -Force
        Remove-Item $zip
    }

    Write-Host "    Registering sshd service from $installScript..."
    & PowerShell -ExecutionPolicy Bypass -File $installScript
}

Write-Host "==> Configuring sshd service..."
# Retry Set-Service for transient "marked for deletion" SCM states.
$retries = 30
while ($true) {
    try {
        Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
        break
    } catch {
        $retries--
        if ($retries -le 0) { throw }
        Start-Sleep -Seconds 2
    }
}
# The box ships shared host keys. Replace them before publishing this VM's key.
$hostKeyMarker = 'C:\ProgramData\ssh\cydo-host-keys-generated'
if (-not (Test-Path -LiteralPath $hostKeyMarker)) {
    Stop-Service sshd
    Get-ChildItem -LiteralPath 'C:\ProgramData\ssh' -Filter 'ssh_host_*_key*' |
        Remove-Item -Force
    $sshd = (Get-CimInstance Win32_Service -Filter "Name = 'sshd'").PathName.Trim('"')
    & (Join-Path (Split-Path $sshd) 'ssh-keygen.exe') -A
    if ($LASTEXITCODE -ne 0) { throw 'Generating unique SSH host keys failed' }
    New-Item -ItemType File -Path $hostKeyMarker | Out-Null
}
$hostKeyAcl = New-Object System.Security.AccessControl.FileSecurity
$systemSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$adminsSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$hostKeyAcl.SetOwner($systemSid)
$hostKeyAcl.SetAccessRuleProtection($true, $false)
foreach ($sid in $systemSid, $adminsSid) {
    $hostKeyAcl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
}
Get-ChildItem -LiteralPath 'C:\ProgramData\ssh' -Filter 'ssh_host_*_key' |
    Set-Acl -AclObject $hostKeyAcl
Start-Service sshd

Write-Host "==> Opening firewall TCP/22..."
if (-not (Get-NetFirewallRule -Name "OpenSSH-Server-In-TCP" -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule `
        -Name "OpenSSH-Server-In-TCP" `
        -DisplayName "OpenSSH Server (sshd)" `
        -Enabled True -Direction Inbound -Protocol TCP `
        -Action Allow -LocalPort 22 | Out-Null
}

# cmd.exe starts much faster than PowerShell, which every SSH command
# (including the Nix remote-build connections) otherwise pays for. Commands that
# need PowerShell run it explicitly: powershell.exe -NoProfile -Command ...
Write-Host "==> Setting default shell to cmd.exe..."
New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" `
    -Name DefaultShell `
    -Value "C:\Windows\System32\cmd.exe" `
    -PropertyType String -Force | Out-Null

# Place every host-supplied public key.
#
# Default `vagrant` user IS in the Administrators group on these boxes; for
# Administrators, sshd reads from %ProgramData%\ssh\administrators_authorized_keys
# (and IGNORES the user's ~/.ssh/authorized_keys). We write to both for
# robustness - whichever the user ends up promoted/demoted to, ssh keeps working.
#
# Each operator/agent identity is uploaded as a separate *.pub by the
# Vagrantfile; we install all of them. Adding another identity is a one-line
# `provision "file"` change - no edits here required.

$pubFiles = Get-ChildItem -Path "C:\Users\vagrant\*.pub" -File
if ($pubFiles.Count -eq 0) {
    throw "No *.pub files found in C:\Users\vagrant - file provisioners did not run."
}
Write-Host "    Installing $($pubFiles.Count) public key(s):"
$pubFiles | ForEach-Object { Write-Host "      $($_.Name)" }
$pubkey = ($pubFiles | ForEach-Object { (Get-Content $_.FullName -Raw).TrimEnd() }) -join "`n"

# 1) User-scope authorized_keys.
$userSshDir = "C:\Users\vagrant\.ssh"
if (-not (Test-Path $userSshDir)) {
    New-Item -ItemType Directory -Path $userSshDir | Out-Null
}
$userAuth = Join-Path $userSshDir "authorized_keys"
Set-Content -Path $userAuth -Value $pubkey -NoNewline -Encoding ascii

# 2) Administrators-scope authorized_keys (the one sshd actually reads
# for accounts in the Administrators group).
$adminAuth = "C:\ProgramData\ssh\administrators_authorized_keys"
Set-Content -Path $adminAuth -Value $pubkey -NoNewline -Encoding ascii

Write-Host "==> Locking down ACLs on key files..."
# sshd refuses to read keyfiles writable by anyone other than the owner /
# SYSTEM / Administrators. Reset ACLs to match what sshd expects.
icacls $userAuth /inheritance:r | Out-Null
icacls $userAuth /grant "vagrant:F" "SYSTEM:F" "Administrators:F" | Out-Null

icacls $adminAuth /inheritance:r | Out-Null
icacls $adminAuth /grant "SYSTEM:F" "Administrators:F" | Out-Null

Write-Host "==> Restarting sshd to pick up config + ACL changes..."
Restart-Service sshd

Write-Host "==> Done. SSH should now accept the host's public key on TCP/22."
