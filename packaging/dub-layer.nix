{ pkgs, root, flavour, layerName, sourceFileset, lowerLayerSeeds }:
let
  inherit (pkgs) lib;
  cachePath = "cache/cydo/~master/+${layerName}";
  configuration = if flavour.settings.dubBuildType == "unittest" then "library-unittest" else "library";
in rec {
  importSeed = ''
    mkdir -p "$DUB_HOME/${cachePath}"
    cp -a ${seed}/${cachePath}/. "$DUB_HOME/${cachePath}/"
    chmod -R u+w "$DUB_HOME/${cachePath}"
  '';

  checkCacheHit = ''
    grep -F 'cydo:${layerName} ~master: target for configuration [${configuration}] is up to date.' dub-build.log || {
      echo 'Layer cache guard failed for cydo:${layerName}' >&2
      exit 1
    }
  '';

  seed = pkgs.buildDubPackage (flavour.settings // {
    pname = "cydo-${flavour.name}-${layerName}";
    src = lib.fileset.toSource {
      inherit root;
      fileset = lib.fileset.unions [ (root + "/dub.sdl") (root + "/dub.selections.json") sourceFileset ];
    };
    postPatch = (flavour.settings.postPatch or "") + ''
      sed -i '/^preGenerateCommands /d' dub.sdl
      printf 'void main() {}\n' > source/main.d
      touch -d @1 dub.sdl source/main.d
    '' + lib.optionalString (layerName == "core") ''
      sed -i '1,/^subPackage {/s/"cydo:workflow"/"cydo:core"/' dub.sdl
      touch -d @1 dub.sdl
    '';
    preConfigure = flavour.settings.preConfigure
      + lib.concatMapStrings (layer: layer.importSeed) lowerLayerSeeds;
    buildPhase = ''
      set -o pipefail
      (
        ${flavour.buildRoot}
      ) 2>&1 | tee dub-build.log
      ${lib.concatMapStrings (layer: layer.checkCacheHit) lowerLayerSeeds}
    '';
    installPhase = ''
      mkdir -p "$out/${cachePath}"
      cp -a "$DUB_HOME/${cachePath}/." "$out/${cachePath}/"
    '';
  });
}
