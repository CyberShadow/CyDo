$ErrorActionPreference = 'Stop'
[Console]::Write("Preparing Windows toolchain`n")
$env:PATH = "$env:ldcBin;$env:PATH"
$env:LIB = $env:sqlite
Copy-Item -LiteralPath "$env:sqlite/sqlite3.dll", "$env:msvcRuntime/vcruntime140.dll" -Destination .

$sources = $env:sources
$packages = "$sources/.dub/packages"
# Compile the imported modules directly so the test can run before cydo:core
# and the full D unit-test suite can be built on Windows.
$compilerArgs = @(
    '-i'
    "-I=$sources/source"
    "-J=$sources/source/cydo/web"
    "-I=$packages/ae/$env:ae"
    "-I=$sources/.deps/configy/source"
    "-I=$packages/bolts/$env:bolts/bolts/source"
    "-I=$packages/djinja/$env:djinjaVersion/djinja/source"
    "-I=$packages/dyaml/$env:dyaml/dyaml/source"
    "-I=$packages/tinyendian/$env:tinyendian/tinyendian/source"
    "-I=$packages/uninode/$env:uninodeVersion/uninode/source"
    '-of=ipc-smoke.exe'
    $env:testSource
)
[Console]::Write("Compiling and linking ipc-smoke.exe`n")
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

function Invoke-SmokeCase($case) {
    [Console]::Write("Running Windows IPC case $case`n")
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = "$PWD/ipc-smoke.exe"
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
            throw "Windows IPC case $case timed out"
        }
        [Console]::Write($stdout.Result.Replace("`r`n", "`n"))
        [Console]::Write($stderr.Result.Replace("`r`n", "`n"))
        if ($test.ExitCode -ne 0) {
            throw "Windows IPC case $case exited with $($test.ExitCode)"
        }
    } finally {
        $test.Dispose()
    }
}

Invoke-SmokeCase 'private-directory'
$path = 'directory-runtime/control'
& icacls.exe $path /grant '*S-1-1-0:(R)'
if ($LASTEXITCODE -ne 0) {
    throw "Could not grant Everyone read access to $path"
}

$cases = @('unsafe-directory', 'pipe-http', 'mcp-bridge', 'shutdown')
foreach ($case in $cases) {
    Invoke-SmokeCase $case
}

New-Item -ItemType Directory -Path $env:out | Out-Null
(@('private-directory') + $cases) | Set-Content -LiteralPath "$env:out/passed.txt" -Encoding ASCII
