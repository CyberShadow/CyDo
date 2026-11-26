{ pkgs, nodejs, backendStaticMusl, frontend, defs, releaseVersion }:
let
  # npm requires a semver even for tarballs built without a Git count.
  version = if releaseVersion == null then "0.0.0" else releaseVersion;
  platformName = "cydo-linux-x64";
  common = {
    inherit version;
    description = backendStaticMusl.meta.description;
    homepage = "https://github.com/CyberShadow/CyDo";
    license = "MPL-2.0";
    repository = {
      type = "git";
      url = "git+https://github.com/CyberShadow/CyDo.git";
    };
  };
  mainManifest = pkgs.writeText "cydo-package.json" (builtins.toJSON (common // {
    name = "cydo";
    bin.cydo = "launch.cjs";
    engines.node = ">=22.15.0";
    optionalDependencies.${platformName} = version;
  }));
  platformManifest = pkgs.writeText "cydo-linux-x64-package.json" (builtins.toJSON (common // {
    name = platformName;
    os = [ "linux" ];
    cpu = [ "x64" ];
  }));
in
pkgs.runCommand "cydo-npm-tarballs-${version}" {
  nativeBuildInputs = [ nodejs ];
  meta.platforms = [ "x86_64-linux" ];
} ''
  export HOME="$TMPDIR"
  mkdir -p "$out" stage/main stage/platform/web
  install -m755 ${./launch.cjs} stage/main/launch.cjs
  install -m755 ${backendStaticMusl}/bin/cydo stage/platform/cydo
  cp ${../../README.md} stage/main/README.md
  cp ${../../LICENSE} stage/main/LICENSE
  cp ${../../LICENSE} stage/platform/LICENSE
  cp ${mainManifest} stage/main/package.json
  cp ${platformManifest} stage/platform/package.json
  cp -rL ${frontend}/{dist,dist-export} stage/platform/web/
  cp -rL ${defs} stage/platform/defs
  ${pkgs.lib.optionalString (releaseVersion != null) ''
    printf '%s' ${releaseVersion} > stage/platform/cydo-version.txt
  ''}
  chmod -R u+w stage
  {
    for notice in ${backendStaticMusl}/share/licenses/*.txt; do
      cat "$notice"
      printf '\n\n'
    done
    cat ${frontend}/notices.txt
  } > stage/platform/THIRD-PARTY-NOTICES.txt

  symlinks=$(find stage -type l -print)
  if [[ -n "$symlinks" ]]; then
    printf 'Unexpected symlinks in npm staging:\n%s\n' "$symlinks" >&2
    exit 1
  fi

  for package in main platform; do
    (cd "stage/$package" && npm pack --offline --ignore-scripts --pack-destination "$out")
  done

  main="$out/cydo-${version}.tgz"
  platform="$out/cydo-linux-x64-${version}.tgz"
  tar -tvzf "$main" package/launch.cjs | grep -E '^-rwxr-xr-x '
  tar -tvzf "$platform" package/cydo | grep -E '^-rwxr-xr-x '
  mkdir unpacked
  tar -xzf "$platform" -C unpacked --wildcards 'package/defs/*'
  diff -r ${defs} unpacked/package/defs

  (cd "$out" && sha256sum ./*.tgz > SHA256SUMS)
''
