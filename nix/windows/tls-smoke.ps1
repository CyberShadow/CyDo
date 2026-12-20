$ErrorActionPreference = 'Stop'
$env:PATH = "$env:ldcBin;$env:PATH"
Copy-Item -LiteralPath "$env:msvcRuntime/vcruntime140.dll" -Destination .

function Invoke-ProbeProcess($executable, $processArguments, $deadlineMs, $expectedError, [scriptblock] $onKeyImported) {
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $executable
    $start.Arguments = ($processArguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $null -ne $onKeyImported
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    $stderr = $process.StandardError.ReadToEndAsync()
    try {
        if ($onKeyImported) {
            $recognized = $process.StandardOutput.ReadLineAsync()
            try {
                if (!$recognized.Wait(20000) -or $recognized.Result -ne 'Machine key imported') {
                    throw 'TLS audit control did not report a successful key import'
                }
                & $onKeyImported
            } finally {
                $process.StandardInput.Close()
            }
        }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $finished = $process.WaitForExit($deadlineMs)
        if (!$finished) {
            $process.Kill()
            $process.WaitForExit()
        }
        $output = $stdout.Result.Replace("`r`n", "`n")
        [Console]::Write($output)
        $errorOutput = $stderr.Result.Replace("`r`n", "`n")
        [Console]::Write($errorOutput)
        if (!$finished) {
            throw "$executable timed out"
        }
        if ($expectedError) {
            if ($process.ExitCode -eq 0 -or !$errorOutput.Contains($expectedError)) {
                throw "$executable did not fail with the expected error: $expectedError"
            }
        } elseif ($process.ExitCode -ne 0) {
            throw "$executable exited with $($process.ExitCode)"
        }
        if ($output.Length) { return $output }
    } finally {
        $process.Dispose()
    }
}

[Console]::Write("Compiling and linking tls-smoke.exe`n")
$compilerArgs = @(
    '-i'
    "-I=$env:sources/source"
    "-I=$env:sources/.dub/packages/ae/$env:aeVersion"
    '-of=tls-smoke.exe'
    $env:testSource
)
$null = Invoke-ProbeProcess "$env:ldcBin/ldc2.exe" $compilerArgs 120000

$programData = [Environment]::GetFolderPath('CommonApplicationData')
$keyDirectories = @("$programData/Microsoft/Crypto/Keys", "$programData/Microsoft/Crypto/RSA/MachineKeys")
function Get-MachineKeys {
    Get-ChildItem -LiteralPath $keyDirectories -File -Force |
        ForEach-Object { $_.FullName } | Sort-Object
}

$serverExe = "$PWD/tls-smoke.exe"
$pfx = "$env:identity/server.pfx"
$before = @(Get-MachineKeys)
[Console]::Write("Running machine-key audit positive control`n")
$controlOutput = Invoke-ProbeProcess $serverExe @('key-audit-control', $pfx) 10000 -onKeyImported {
    $visible = @(Get-MachineKeys | Where-Object { $_ -notin $before })
    if ($visible.Count -eq 0) {
        throw 'Machine-key audit did not detect the imported PFX key'
    }
    "Positive control detected $($visible.Count) imported test key file(s)"
}

[Console]::Write("Running Windows TLS smoke`n")
$env:NODE_EXTRA_CA_CERTS = "$env:identity/ca.pem"
$output = Invoke-ProbeProcess $env:nodeExe @(
    $env:clientScript
    $serverExe
    $pfx
) 35000

[Console]::Write("Running failed TLS startup after import`n")
$null = Invoke-ProbeProcess $serverExe @('fail-after-import', $pfx) 35000 'getaddrinfo error'

$after = @(Get-MachineKeys)
$new = @($after | Where-Object { $_ -notin $before })
$missing = @($before | Where-Object { $_ -notin $after })
if ($new.Count -ne 0 -or $missing.Count -ne 0) {
    throw "Machine-key baseline changed: $($new.Count) added, $($missing.Count) missing"
}

New-Item -ItemType Directory -Path $env:out | Out-Null
@(
    $controlOutput
    $output.TrimEnd()
    'Failed startup exited nonzero with the expected address resolution error'
    "Machine-key files before: $($before.Count), after: $($after.Count), newly retained: $($new.Count)"
) | Set-Content -LiteralPath "$env:out/passed.txt" -Encoding ASCII
