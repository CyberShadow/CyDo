$ErrorActionPreference = 'Stop'
[Console]::Write("Preparing Windows toolchain`n")
$env:PATH = "$env:ldcBin;$env:PATH"
Copy-Item -LiteralPath "$env:msvcRuntime/vcruntime140.dll" -Destination .

$sources = $env:sources
# Compile the imported modules directly so the test can run before the root package
# and the full D unit-test suite can be built on Windows.
$compilerArgs = @(
    '-i'
    "-I=$sources/source"
    '-of=terminal-smoke.exe'
    $env:testSource
)
[Console]::Write("Compiling and linking terminal-smoke.exe`n")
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

[Console]::Write("Running Windows terminal smoke`n")
$start = New-Object Diagnostics.ProcessStartInfo
$start.FileName = "$PWD/terminal-smoke.exe"
$start.UseShellExecute = $false
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$test = [Diagnostics.Process]::Start($start)
$stderrBytes = New-Object IO.MemoryStream
try {
    $stdout = $test.StandardOutput.ReadToEndAsync()
    $stderr = $test.StandardError.BaseStream.CopyToAsync($stderrBytes)
    # Leave the pipe open without input so a blocking read hits the deadline.
    if (!$test.WaitForExit(30000)) {
        $test.Kill()
        throw "Windows terminal smoke timed out"
    }

    $report = $stdout.Result.Replace("`r`n", "`n")
    [void]$stderr.GetAwaiter().GetResult()
    $utf8 = New-Object Text.UTF8Encoding($false, $true)
    $log = $utf8.GetString($stderrBytes.ToArray()).Replace("`r`n", "`n")
    [Console]::Write($report)
    [Console]::Write($log)
    if ($test.ExitCode -ne 0) {
        throw "Windows terminal smoke exited with $($test.ExitCode)"
    }
    $message = "terminal smoke redirected stderr: caf$([char]0x00e9) $([char]0x20ac)"
    $record = '(?m)^\S+ \[info\] [^\r\n]+ ' + [regex]::Escape($message) + '\n\z'
    if ($log -cnotmatch $record) {
        throw "Expected the UTF-8 RobustStderrLogger record on redirected stderr"
    }

    New-Item -ItemType Directory -Path $env:out | Out-Null
    [IO.File]::WriteAllText("$env:out/stdout.txt", $report)
    [IO.File]::WriteAllText("$env:out/stderr.txt", $log)
} finally {
    $stderrBytes.Dispose()
    $test.Dispose()
}
