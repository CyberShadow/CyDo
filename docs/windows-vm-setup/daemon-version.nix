{ version }:

# Read the active release's version record created by the deployer and
# check it against the locked version.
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
