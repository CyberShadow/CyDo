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
    "-I=$packages/ae/$env:aeVersion"
    '-of=process-smoke.exe'
    $env:testSource
)
[Console]::Write("Compiling and linking process-smoke.exe`n")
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

$cases = @('quoting', 'environment', 'environment-case', 'environment-unicode', 'executable-paths', 'drive-relative-executable', 'drive-relative-path-entry', 'handle-inheritance', 'pipes', 'nonzero', 'no-parent-stdin', 'batch-script', 'stop-tree', 'pathext', 'concurrent-capture')
foreach ($case in $cases) {
    [Console]::Write("Running Windows process case $case`n")
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = "$PWD/process-smoke.exe"
    $start.Arguments = $case
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $test = [Diagnostics.Process]::Start($start)
    $stdout = $test.StandardOutput.ReadToEndAsync()
    $stderr = $test.StandardError.ReadToEndAsync()
    try {
        if (!$test.WaitForExit(30000)) {
            $test.Kill()
            throw "Windows process case $case timed out"
        }
        [Console]::Write($stdout.Result.Replace("`r`n", "`n"))
        [Console]::Write($stderr.Result.Replace("`r`n", "`n"))
        if ($test.ExitCode -ne 0) {
            throw "Windows process case $case exited with $($test.ExitCode)"
        }
    } finally {
        $test.Dispose()
    }
}

New-Item -ItemType Directory -Path $env:out | Out-Null
$cases | Set-Content -LiteralPath "$env:out/passed.txt" -Encoding ASCII
