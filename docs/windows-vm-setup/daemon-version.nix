{ version }:

# Check the version recorded by the active deployment. Launching the daemon
# from the Windows build sandbox fails to initialize a DLL (0xC0000142).
derivation {
  name = "windows-daemon-version";
  system = "x86_64-windows";
  allowSubstitutes = false;
  SystemRoot = "C:\\Windows";
  builder = "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
  expectedVersion = "nix-daemon-windows (Nix) ${version}";
  args = [
    "-NoProfile"
    "-NonInteractive"
    "-Command"
    ''
      $ErrorActionPreference = 'Stop'
      $root = 'C:/ProgramData/CyDo-Nix'
      $release = Get-Content -LiteralPath "$root/current.txt"
      $version = Get-Content -LiteralPath "$root/$release/version.txt"
      if ($version -cne $env:expectedVersion) {
        throw "Expected '$env:expectedVersion', got '$version'"
      }
      Set-Content -LiteralPath $env:out -Value $version -Encoding ASCII
    ''
  ];
}
