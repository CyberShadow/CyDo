$ErrorActionPreference = 'Stop'
$env:DUB_HOME = "$PWD/.dub"
$env:LOCALAPPDATA = "$PWD/AppData/Local"
$env:APPDATA = "$PWD/AppData/Roaming"
$env:USERPROFILE = "$PWD"
$env:PATH = "$env:ldcBin;$env:PATH"
$env:LIB = $env:sqlite

function Invoke-Checked($Program, $Arguments) {
    $result = & $Program @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Program exited with $LASTEXITCODE"
    }
    $result
}

Copy-Item -Recurse -LiteralPath "$env:sources/.dub", "$env:sources/source", "$env:sources/dub.sdl" -Destination .
Copy-Item -LiteralPath "$env:sqlite/sqlite3.dll", "$env:msvcRuntime/vcruntime140.dll" -Destination .

$compiler = [IO.Path]::GetFullPath("$env:ldcBin/ldc2.exe")
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = "$env:ldcBin/dub.exe"
$start.Arguments = 'build --skip-registry=all --compiler=ldc2'
$start.UseShellExecute = $false

$timer = [Diagnostics.Stopwatch]::StartNew()
$build = [Diagnostics.Process]::Start($start)
$peak = 0
do {
    $workingSet = (Get-Process -Name dub, ldc2 -ErrorAction SilentlyContinue |
        Where-Object { $_.Id -eq $build.Id -or $_.Path -eq $compiler } |
        Measure-Object -Property WorkingSet64 -Sum).Sum
    $peak = [Math]::Max($peak, $workingSet)
} while (!$build.WaitForExit(25))
$timer.Stop()
if ($build.ExitCode -ne 0) {
    throw "DUB exited with $($build.ExitCode)"
}
$measurement = "DUB wall time {0:F3} s, sampled peak DUB + LDC working set {1:F1} MiB" -f $timer.Elapsed.TotalSeconds, ($peak / 1MB)

$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = "$PWD/windows-toolchain-smoke.exe"
$start.UseShellExecute = $false
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$smoke = [Diagnostics.Process]::Start($start)
$stdout = $smoke.StandardOutput.ReadToEndAsync()
$stderr = $smoke.StandardError.ReadToEndAsync()
$smoke.WaitForExit()
if ($smoke.ExitCode -ne 0) {
    throw "Smoke exited with $($smoke.ExitCode): $($stderr.Result)"
}
if ($stderr.Result.Length -ne 0) {
    throw "Unexpected smoke stderr: $($stderr.Result)"
}
$lines = New-Object IO.StringReader($stdout.Result)
$result = $lines.ReadLine()
if (![string]::Equals($result, 'Windows toolchain smoke passed', [StringComparison]::Ordinal) -or
    $null -ne $lines.ReadLine()) {
    throw "Unexpected smoke output: $($stdout.Result)"
}
$report = @(
    $measurement
    $result
    Invoke-Checked $env:nodeExe @('--version')
    Invoke-Checked "$env:gitRoot/cmd/git.exe" @('--version')
    Invoke-Checked "$env:gitRoot/bin/bash.exe" @('--version')
)
$report | ForEach-Object { [Console]::WriteLine($_) }

New-Item -ItemType Directory -Path $env:out | Out-Null
Copy-Item -LiteralPath windows-toolchain-smoke.exe -Destination $env:out
$report | Set-Content -LiteralPath "$env:out/report.txt" -Encoding ASCII
