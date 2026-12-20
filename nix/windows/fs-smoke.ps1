$ErrorActionPreference = 'Stop'
[Console]::Write("Preparing Windows toolchain`n")
$env:PATH = "$env:ldcBin;$env:PATH"
Copy-Item -LiteralPath "$env:msvcRuntime/vcruntime140.dll" -Destination .

$sources = $env:sources
$packages = "$sources/.dub/packages"
# Compile the imported modules directly so the test can run before cydo:core
# and the full D unit-test suite can be built on Windows.
$compilerArgs = @(
    '-i'
    "-I=$sources/source"
    "-I=$packages/ae/$env:ae"
    "-I=$sources/.deps/configy/source"
    "-I=$packages/bolts/$env:bolts/bolts/source"
    "-I=$packages/djinja/$env:djinjaVersion/djinja/source"
    "-I=$packages/dyaml/$env:dyaml/dyaml/source"
    "-I=$packages/tinyendian/$env:tinyendian/tinyendian/source"
    "-I=$packages/uninode/$env:uninodeVersion/uninode/source"
    '-of=fs-smoke.exe'
    $env:testSource
)
[Console]::Write("Compiling and linking fs-smoke.exe`n")
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = "$env:ldcBin/ldc2.exe"
$start.Arguments = ($compilerArgs | ForEach-Object { '"' + $_ + '"' }) -join ' '
$start.UseShellExecute = $false
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$compiler = [Diagnostics.Process]::Start($start)
$stdout = $compiler.StandardOutput.ReadToEndAsync()
$stderr = $compiler.StandardError.ReadToEndAsync()
$compiler.WaitForExit()
[Console]::Write($stdout.Result.Replace("`r`n", "`n"))
[Console]::Write($stderr.Result.Replace("`r`n", "`n"))
if ($compiler.ExitCode -ne 0) {
    throw "LDC exited with $($compiler.ExitCode)"
}

New-Item -ItemType Directory -Path "$PWD/Mixed Case Target" | Out-Null
New-Item -ItemType Junction -Path "$PWD/junction" -Target "$PWD/Mixed Case Target" | Out-Null

# Seed broader ACLs on the reused private directory and the atomic replacement parent.
$user = [Security.Principal.WindowsIdentity]::GetCurrent().User
$everyone = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
foreach ($path in @('reused-private-directory', 'Atomic Replacement')) {
    New-Item -ItemType Directory -Path $path | Out-Null
    $acl = Get-Acl -LiteralPath $path
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($everyone, 'Read', 'Allow'))
    Set-Acl -LiteralPath $path -AclObject $acl
}

New-Item -ItemType Directory -Path 'Denied Executables', 'Accessible Executables' | Out-Null
$deniedDirectory = 'Denied Executables'
$deniedFile = "$deniedDirectory/metadata-probe.exe"
Set-Content -LiteralPath $deniedFile -Value 'denied PATH candidate'
$originalFileAcl = Get-Acl -LiteralPath $deniedFile
$deniedFileAcl = Get-Acl -LiteralPath $deniedFile
$deniedFileAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user, 'ReadAttributes', 'Deny'))
Set-Acl -LiteralPath $deniedFile -AclObject $deniedFileAcl

# Windows can grant access to a file's attributes through its parent directory.
$originalDirectoryAcl = Get-Acl -LiteralPath $deniedDirectory
$deniedDirectoryAcl = Get-Acl -LiteralPath $deniedDirectory
$deniedDirectoryAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($user, 'ListDirectory, Traverse', 'Deny'))
Set-Acl -LiteralPath $deniedDirectory -AclObject $deniedDirectoryAcl

[Console]::Write("Running Windows filesystem smoke`n")
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = "$PWD/fs-smoke.exe"
$start.UseShellExecute = $false
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$test = [Diagnostics.Process]::Start($start)
$stdout = $test.StandardOutput.ReadToEndAsync()
$stderr = $test.StandardError.ReadToEndAsync()
try {
    if (!$test.WaitForExit(30000)) {
        $test.Kill()
        throw "Windows filesystem smoke timed out"
    }
    $report = $stdout.Result.Replace("`r`n", "`n")
    [Console]::Write($report)
    [Console]::Write($stderr.Result.Replace("`r`n", "`n"))
    if ($test.ExitCode -ne 0) {
        throw "Windows filesystem smoke exited with $($test.ExitCode)"
    }
} finally {
    $test.Dispose()
    Set-Acl -LiteralPath $deniedDirectory -AclObject $originalDirectoryAcl
    Set-Acl -LiteralPath $deniedFile -AclObject $originalFileAcl
}

# Check the actual on-disk rules using the builder account's SID.
foreach ($path in @('private-directory', 'reused-private-directory', 'Atomic Replacement', 'Atomic Replacement/replacement.txt')) {
    $acl = Get-Acl -LiteralPath $path
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (!$acl.AreAccessRulesProtected -or $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $user -or
        $rules[0].IsInherited -or $rules[0].AccessControlType -ne 'Allow') {
        throw "Expected one explicit allow rule for $user on ${path}: $($acl.Sddl)"
    }
    [Console]::Write("Passed current-user-only DACL on $path`n")
}

New-Item -ItemType Directory -Path $env:out | Out-Null
$report + "Passed protected current-user-only DACLs on reused directories and replacement file" |
    Set-Content -LiteralPath "$env:out/passed.txt" -Encoding ASCII
