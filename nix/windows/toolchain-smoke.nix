{ pkgs, seeds, dubCache }:
let
  aeVersion = (builtins.fromJSON (builtins.readFile ../../dub.selections.json)).versions.ae;
  sources = pkgs.runCommand "windows-toolchain-smoke-sources" {
    nativeBuildInputs = [ pkgs.python3 ];
    allowedReferences = [];
  } ''
    mkdir -p "$out/.dub/packages"
    (
      cd ${dubCache}/.dub/packages
      find "ae/${aeVersion}/ae" \( -name '*.d' -o -name dub.json -o -type l \) -print0 \
        | tar --null -T - -cf - \
        | tar -C "$out/.dub/packages" -xf -
    )
    cp -R ${./smoke}/. "$out"
    cat > "$out/dub.sdl" <<'EOF'
    name "windows-toolchain-smoke"
    targetType "executable"
    dependency "ae:sqlite" version="${aeVersion}"
    EOF
    python3 ${./check-tree.py} "$out"
  '';
in
derivation {
  name = "windows-toolchain-smoke";
  system = "x86_64-windows";
  allowSubstitutes = false;
  SystemRoot = "C:\\Windows";
  windir = "C:\\Windows";
  ComSpec = "C:\\Windows\\System32\\cmd.exe";
  PATH = "C:\\Windows\\System32;C:\\Windows";
  PATHEXT = ".COM;.EXE;.BAT;.CMD";
  builder = "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
  inherit sources;
  smokeScript = ./toolchain-smoke.ps1;
  inherit (seeds) sqlite msvcRuntime;
  ldcBin = "${seeds.ldc}/ldc2-${pkgs.ldc.version}-windows-multilib/bin";
  nodeExe = "${seeds.node}/node-v${pkgs.nodejs_22.version}-win-x64/node.exe";
  gitRoot = seeds.git;
  args = [
    "-NoProfile"
    "-NonInteractive"
    "-Command"
    ''
      $ErrorActionPreference = 'Stop'
      $ProgressPreference = 'SilentlyContinue'
      try {
          & $env:smokeScript
      } catch {
          [Console]::WriteLine(($_ | Out-String))
          [Console]::WriteLine($_.ScriptStackTrace)
          exit 1
      }
    ''
  ];
}
