$ErrorActionPreference = 'Stop'
$env:DUB_HOME = "$PWD/.dub"
$env:LOCALAPPDATA = "$PWD/AppData/Local"
$env:APPDATA = "$PWD/AppData/Roaming"
$env:USERPROFILE = "$PWD"
$env:PATH = "$env:ldcBin;$env:PATH"

[Console]::Write("Copying staged sources`n")
Get-ChildItem -LiteralPath $env:sources -Force | Copy-Item -Recurse -Destination .
Copy-Item -LiteralPath "$env:msvcRuntime/vcruntime140.dll" -Destination build

function Build-Package($package) {
    $compiler = [IO.Path]::GetFullPath("$env:ldcBin/ldc2.exe")
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = "$env:ldcBin/dub.exe"
    $start.Arguments = "build cydo:${package} --skip-registry=all --compiler=ldc2"
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true

    [Console]::Write("Building cydo:${package}`n")
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $build = [Diagnostics.Process]::Start($start)
    $stdout = $build.StandardOutput.ReadToEndAsync()
    $stderr = $build.StandardError.ReadToEndAsync()
    [long]$peak = 0
    do {
        $workingSet = (Get-Process -Name dub, ldc2 -ErrorAction SilentlyContinue |
            Where-Object { $_.Id -eq $build.Id -or $_.Path -eq $compiler } |
            Measure-Object -Property WorkingSet64 -Sum).Sum
        $peak = [Math]::Max($peak, [long]$workingSet)
    } while (!$build.WaitForExit(25))
    $timer.Stop()
    [Console]::Write($stdout.Result.Replace("`r`n", "`n"))
    [Console]::Write($stderr.Result.Replace("`r`n", "`n"))
    $measurement = "DUB wall time {0:F3} s, sampled peak DUB + LDC working set {1:F1} MiB" -f $timer.Elapsed.TotalSeconds, ($peak / 1MB)
    [Console]::Write($measurement + "`n")
    if ($build.ExitCode -ne 0) {
        throw "DUB building cydo:${package} exited with $($build.ExitCode)"
    }
    return $measurement
}

$coreMeasurement = Build-Package core
$codegenMeasurement = Build-Package protocol-codegen

& .\build\cydo_protocol-codegen.exe "$PWD/protocol.ts"
if ($LASTEXITCODE -ne 0) {
    throw "Protocol codegen exited with $LASTEXITCODE"
}
$actual = [IO.File]::ReadAllText("$PWD/protocol.ts").Replace("`r`n", "`n")
$expected = [IO.File]::ReadAllText("$PWD/expected-protocol.ts")
if (![string]::Equals($actual, $expected, [StringComparison]::Ordinal)) {
    throw 'Windows protocol.ts differs from Linux protocol.ts'
}

$result = 'cydo:protocol-codegen matches the Linux protocol.ts'
[Console]::Write($result + "`n")
New-Item -ItemType Directory -Path $env:out | Out-Null
Copy-Item -LiteralPath protocol.ts -Destination $env:out
@($coreMeasurement, $codegenMeasurement, $result) | Set-Content -LiteralPath "$env:out/report.txt" -Encoding ASCII
