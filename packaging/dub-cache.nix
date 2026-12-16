{ pkgs, version, dubBuildType, preparePatchedConfigy
, compiler ? pkgs.ldc
, dubFlags ? []
, nativeBuildInputs ? [ pkgs.pkg-config ]
, buildInputs ? [ pkgs.sqlite pkgs.openssl pkgs.zlib ]
, PKG_CONFIG_LIBDIR ? ""
}:
let
  # Use the real dependency declarations and build types with an empty main.
  # Give the dummy executable a separate DUB cache key from the real CLI.
  rootRecipe = builtins.head (pkgs.lib.splitString "\nsubPackage {" (builtins.readFile ../dub.sdl));
  recipe = builtins.replaceStrings
    [ ''name "cydo"'' ''preGenerateCommands "sh scripts/generate-version.sh"'' ]
    [ ''name "cydo-dependency-cache"'' "" ]
    (pkgs.lib.concatStringsSep "\n" (builtins.filter
      (line: !(pkgs.lib.hasPrefix ''dependency "cydo:'' line || pkgs.lib.hasPrefix ''subConfiguration "cydo:'' (pkgs.lib.trim line)))
      (pkgs.lib.splitString "\n" rootRecipe)));
  # The local package must have the same absolute path in both sandboxes.
  src = pkgs.runCommand "source" {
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
    postPatch = "${preparePatchedConfigy}";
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
      cp -Tr .deps "$out/.deps"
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
    cp -Trp ${cache}/.deps .deps
    chmod -R +w "$DUB_HOME" .deps
  '';
  passthru.dubCache = cache;
}
