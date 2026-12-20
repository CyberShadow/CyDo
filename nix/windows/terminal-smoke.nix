{ pkgs, seeds, sources }:
derivation {
  name = "cydo-windows-terminal-smoke";
  system = "x86_64-windows";
  allowSubstitutes = false;
  SystemRoot = "C:\\Windows";
  windir = "C:\\Windows";
  ComSpec = "C:\\Windows\\System32\\cmd.exe";
  PATH = "C:\\Windows\\System32;C:\\Windows";
  PATHEXT = ".COM;.EXE;.BAT;.CMD";
  builder = "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
  inherit sources;
  smokeScript = ./terminal-smoke.ps1;
  testSource = ./terminal-smoke/main.d;
  inherit (seeds) msvcRuntime;
  ldcBin = "${seeds.ldc}/ldc2-${pkgs.ldc.version}-windows-multilib/bin";
  args = [
    "-NoProfile"
    "-NonInteractive"
    "-Command"
    ''
      $ErrorActionPreference = 'Stop'
      try {
          [Console]::Write("Starting Windows terminal smoke`n")
          & $env:smokeScript
      } catch {
          [Console]::Write($_.ToString() + "`n")
          [Console]::Write($_.ScriptStackTrace + "`n")
          exit 1
      }
    ''
  ];
}
