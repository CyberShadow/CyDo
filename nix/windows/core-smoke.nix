{ pkgs, seeds, dubCache, backendSrc, patchedConfigy, releaseVersion, protocolTypes }:
let
  selections = (builtins.fromJSON (builtins.readFile ../../dub.selections.json)).versions;
  packagePaths = pkgs.lib.mapAttrsToList
    (name: selection: "${name}/${if builtins.isString selection then selection else selection.version}/${name}")
    (removeAttrs selections [ "configy" ]);
  sources = pkgs.runCommand "windows-cydo-smoke-sources" {
    nativeBuildInputs = [ pkgs.python3 ];
    allowedReferences = [];
    dontFixup = true;
  } ''
    mkdir -p "$out/.dub/packages" "$out/.deps/configy" "$out/build"
    cp -R ${backendSrc}/. "$out"
    (
      cd ${dubCache}/.dub/packages
      find ${pkgs.lib.escapeShellArgs packagePaths} \
        \( -name '*.d' -o -name '*.di' -o -name dub.json -o -name dub.sdl -o -type l \) -print0 \
        | tar --null -T - -cf - \
        | tar -C "$out/.dub/packages" -xf -
    )
    (
      cd ${patchedConfigy}
      find . \( -name '*.d' -o -name '*.di' -o -name dub.json -o -name dub.sdl -o -type l \) -print0 \
        | tar --null -T - -cf - \
        | tar -C "$out/.deps/configy" -xf -
    )
    ${pkgs.lib.optionalString (releaseVersion != null) ''
      printf '%s' ${releaseVersion} > "$out/build/cydo-version.txt"
    ''}
    cp ${protocolTypes} "$out/expected-protocol.ts"
    python3 ${./check-tree.py} "$out"
  '';
in
derivation {
  name = "cydo-core-smoke";
  system = "x86_64-windows";
  allowSubstitutes = false;
  SystemRoot = "C:\\Windows";
  windir = "C:\\Windows";
  ComSpec = "C:\\Windows\\System32\\cmd.exe";
  PATH = "C:\\Windows\\System32;C:\\Windows";
  PATHEXT = ".COM;.EXE;.BAT;.CMD";
  CYDO_SKIP_VERSION_GENERATION = "1";
  builder = "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
  inherit sources;
  smokeScript = ./core-smoke.ps1;
  inherit (seeds) msvcRuntime;
  ldcBin = "${seeds.ldc}/ldc2-${pkgs.ldc.version}-windows-multilib/bin";
  args = [
    "-NoProfile"
    "-NonInteractive"
    "-Command"
    ''
      $ErrorActionPreference = 'Stop'
      $ProgressPreference = 'SilentlyContinue'
      try {
          [Console]::Write("Starting Windows CyDo smoke`n")
          & $env:smokeScript
      } catch {
          [Console]::Write($_.ToString() + "`n")
          [Console]::Write($_.ScriptStackTrace + "`n")
          exit 1
      }
    ''
  ];
}
