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
    '--d-version=CydoShutdownSmoke'
    "-I=$sources/source"
    "-I=$packages/ae/$env:aeVersion"
    '-of=shutdown-smoke.exe'
    $env:testSource
)
[Console]::Write("Compiling and linking shutdown-smoke.exe`n")
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = "$env:ldcBin/ldc2.exe"
$start.Arguments = ($compilerArgs | ForEach-Object { '"' + $_ + '"' }) -join ' '
$start.UseShellExecute = $false
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$compiler = [Diagnostics.Process]::Start($start)
$stdout = $compiler.StandardOutput.ReadToEndAsync()
$stderr = $compiler.StandardError.ReadToEndAsync()
if (!$compiler.WaitForExit(60000)) {
    $compiler.Kill()
    throw "LDC timed out"
}
[Console]::Write($stdout.Result.Replace("`r`n", "`n"))
[Console]::Write($stderr.Result.Replace("`r`n", "`n"))
if ($compiler.ExitCode -ne 0) {
    throw "LDC exited with $($compiler.ExitCode)"
}

$cases = @('ctrl-c graceful', 'ctrl-c force', 'ctrl-break graceful', 'ctrl-break force', 'ctrl-c default',
    'ctrl-c drain', 'ctrl-c drain-fallback')
$results = foreach ($case in $cases) {
    [Console]::Write("Running Windows shutdown case $case`n")
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = "$PWD/shutdown-smoke.exe"
    $start.Arguments = $case
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $test = [Diagnostics.Process]::Start($start)
    $stdout = $test.StandardOutput.ReadToEndAsync()
    $stderr = $test.StandardError.ReadToEndAsync()
    try {
        if (!$test.WaitForExit(20000)) {
            $test.Kill()
            throw "Windows shutdown case $case timed out"
        }
        [Console]::Write($stdout.Result.Replace("`r`n", "`n"))
        [Console]::Write($stderr.Result.Replace("`r`n", "`n"))
        if ($test.ExitCode -ne 0) {
            throw "Windows shutdown case $case exited with $($test.ExitCode)"
        }
        $case
    } finally {
        $test.Dispose()
    }
}

New-Item -ItemType Directory -Path $env:out | Out-Null
$results | Set-Content -LiteralPath "$env:out/passed.txt" -Encoding ASCII
