{ pkgs, backendStaticMusl, frontend, defs, releaseVersion }:
pkgs.runCommand "cydo-release-tarball" {
  meta.platforms = [ "x86_64-linux" ];
} ''
  mkdir -p "$out" stage/cydo/web
  install -m755 ${backendStaticMusl}/bin/cydo stage/cydo/cydo
  cp ${../../LICENSE} stage/cydo/LICENSE
  cp ${../cydo.service} stage/cydo/cydo.service
  cp -rL ${frontend}/{dist,dist-export} stage/cydo/web/
  cp -rL ${defs} stage/cydo/defs
  # The runtime reports "unknown" when the file is absent in unversioned builds.
  ${pkgs.lib.optionalString (releaseVersion != null) ''
    printf '%s' ${releaseVersion} > stage/cydo/cydo-version.txt
  ''}
  {
    for notice in ${backendStaticMusl}/share/licenses/*.txt; do
      cat "$notice"
      printf '\n\n'
    done
    cat ${frontend}/notices.txt
  } > stage/cydo/THIRD-PARTY-NOTICES.txt

  archive=cydo-linux-x64.tar.gz
  tar --sort=name --mtime=@1 --owner=0 --group=0 --numeric-owner \
    -czf "$out/$archive" -C stage cydo
  (cd "$out" && sha256sum "$archive" > "$archive.sha256")
''
