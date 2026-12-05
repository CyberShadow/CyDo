{ pkgs, version, dubBuildType
, compiler ? pkgs.ldc
, dubFlags ? []
, nativeBuildInputs ? [ pkgs.pkg-config ]
, buildInputs ? [ pkgs.sqlite pkgs.openssl pkgs.zlib ]
, PKG_CONFIG_LIBDIR ? ""
}:
let
  # Use the real dependency declarations and build types with an empty main.
  recipe = builtins.replaceStrings [ ''preGenerateCommands "sh scripts/generate-version.sh"'' ] [ "" ]
    (builtins.readFile ../dub.sdl);
  src = pkgs.runCommand "cydo-dub-cache-source" {
    inherit recipe;
    passAsFile = [ "recipe" ];
  } ''
    mkdir -p "$out/source"
    cp "$recipePath" "$out/dub.sdl"
    cp ${../dub.selections.json} "$out/dub.selections.json"
    echo 'void main() {}' > "$out/source/main.d"
  '';

  cache = pkgs.buildDubPackage ({
    pname = "cydo-dub-cache-${dubBuildType}";
    inherit version src dubBuildType compiler nativeBuildInputs buildInputs PKG_CONFIG_LIBDIR;
    dubLock = ../dub-lock.json;
    dontStrip = true;
    buildPhase = pkgs.lib.optionalString (dubBuildType == "unittest") ''
      runHook preBuild
      dub test --skip-registry=all "''${dubFlags[@]}"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      cp -Tr "$DUB_HOME" "$out/.dub"
      runHook postInstall
    '';
  } // pkgs.lib.optionalAttrs (dubFlags != []) { inherit dubFlags; });
in
{
  dontDubSetup = true;
  preConfigure = ''
    # DUB keys artifacts on absolute dependency paths. Both sandboxes
    # use the same DUB_HOME, including for generated dependency sources.
    export DUB_HOME="$NIX_BUILD_TOP/.dub"
    cp -Trp ${cache}/.dub "$DUB_HOME"
    chmod -R +w "$DUB_HOME"
  '';
  passthru.dubCache = cache;
}
