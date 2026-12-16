{ pkgs, backendCommon, buildLayeredBackend, configy, preparePatchedConfigy }:
let
  inherit (pkgs) lib;
  cross = pkgs.pkgsCross.musl64;
  static = cross.pkgsStatic;
  triple = cross.stdenv.hostPlatform.config;
  cc = cross.stdenv.cc;
  crossCC = "${cc}/bin/${cc.targetPrefix}cc";

  runtime = pkgs.runCommand "ldc-runtime-musl-${pkgs.ldc.version}" {
    nativeBuildInputs = [ pkgs.ldc pkgs.cmake pkgs.ninja cc ];
  } ''
    export CC=${crossCC}
    export HOME=$TMPDIR
    ldc-build-runtime --ninja --ldcSrcDir=${pkgs.ldc.src} \
      --dFlags="-mtriple=${triple};-O;--release" BUILD_SHARED_LIBS=OFF
    mkdir -p "$out/lib"
    cp ldc-build-runtime.tmp/lib/*.a "$out/lib/"
  '';

  # DUB runs the OpenSSL binding generator on the build host.
  compiler = pkgs.writeShellScriptBin "ldc2" ''
    for arg; do
      if [[ "$arg" == -run ]]; then
        exec ${pkgs.ldc}/bin/ldc2 "$@"
      fi
    done
    exec ${pkgs.ldc}/bin/ldc2 \
      -mtriple=${triple} --gcc=${crossCC} --linker=lld \
      -I${pkgs.ldc.src}/runtime/druntime/src \
      -I${pkgs.ldc.src}/runtime/phobos \
      -L-L${runtime}/lib -link-defaultlib-shared=false \
      -L-static \
      -L-L${lib.getLib static.openssl}/lib \
      -L-L${lib.getLib static.sqlite}/lib \
      -L-L${lib.getLib static.zlib}/lib "$@"
  '';

  buildSettings = {
    inherit compiler;
    dubBuildType = "release-checked";
    dubFlags = [ "--arch=${triple}" ];
    nativeBuildInputs = [ pkgs.pkg-config cc pkgs.lld ];
    buildInputs = [ ];
    PKG_CONFIG_LIBDIR = "${lib.getDev static.openssl}/lib/pkgconfig";
  };
  dubCache = import ./dub-cache.nix (buildSettings // { inherit pkgs preparePatchedConfigy; inherit (backendCommon) version; });

  dubPackages = (lib.importJSON backendCommon.dubLock).dependencies;
  # ae and the OpenSSL binding publish their license notices in README.md.
  readmeLicenses = {
    ae = {
      declared = "MPL-2.0";
      notice = "Mozilla Public License, v. 2.0";
    };
    openssl = {
      declared = "OpenSSL or SSLeay";
      notice = "original SSLeay license";
    };
  };
  dubLicenses = {
    ae = "README.md";
    bolts = "LICENSE";
    configy = "LICENSE";
    djinja = "LICENSE.md";
    dyaml = "LICENSE_1_0.txt";
    openssl = "README.md";
    tinyendian = "LICENSE_1_0.txt";
    uninode = "LICENSE.md";
  };
in
assert builtins.attrNames dubLicenses == builtins.attrNames ((removeAttrs dubPackages [ "silly" ]) // { inherit configy; });
buildLayeredBackend pkgs "backendStaticMusl" (backendCommon // buildSettings // dubCache) {
  pname = "cydo-static-musl";
  nativeBuildInputs = buildSettings.nativeBuildInputs ++ [ pkgs.binutils pkgs.jq pkgs.unzip ];
  dontStrip = false;
  meta = backendCommon.meta // { platforms = [ "x86_64-linux" ]; };

  postInstall = ''
    programHeaders=$(readelf -lW "$out/bin/cydo")
    dynamicSection=$(readelf -dW "$out/bin/cydo")
    if [[ "$programHeaders" == *INTERP* || "$dynamicSection" != *"There is no dynamic section"* ]]; then
      echo "Expected a static ELF without an interpreter or dynamic section" >&2
      exit 1
    fi

    appendLicense() {
      if ! grep -q '[^[:space:]]' "$1"; then
        echo "Missing or blank license text for $2 ($1)" >&2
        exit 1
      fi
      cat "$1"
    }

    licenses="$out/share/licenses"
    mkdir -p "$licenses"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: filename: ''
      packageDir=${if name == "configy" then configy else ''"$DUB_HOME/packages/${name}/${dubPackages.${name}.version}/${name}"''}
      {
        printf '%s\n' '${name} (DUB)'
        ${lib.optionalString (filename == "README.md") ''
          if ! jq -er --arg expected ${lib.escapeShellArg readmeLicenses.${name}.declared} \
            '.license | select(. == $expected)' "$packageDir/dub.json"; then
            echo "Unexpected declared license for ${name}; review its ${filename} notice" >&2
            exit 1
          fi
          if ! grep -Fq -- ${lib.escapeShellArg readmeLicenses.${name}.notice} "$packageDir/${filename}"; then
            echo "Missing license notice in ${name}'s ${filename}" >&2
            exit 1
          fi
        ''}
        appendLicense "$packageDir/${filename}" '${name} (DUB)'
      } > "$licenses/dub-${name}.txt"
    '') dubLicenses)}

    # The Phobos copy of the Boost license covers druntime too.
    {
      echo "druntime/Phobos"
      appendLicense ${pkgs.ldc.src}/runtime/phobos/LICENSE_1_0.txt druntime/Phobos
    } > "$licenses/druntime-phobos.txt"
    tar -xOf ${static.stdenv.cc.libc.src} musl-${static.stdenv.cc.libc.version}/COPYRIGHT > extracted-license.txt
    {
      echo "musl"
      appendLicense extracted-license.txt musl
    } > "$licenses/musl.txt"
    tar -xOf ${static.openssl.src} openssl-${static.openssl.version}/LICENSE.txt > extracted-license.txt
    {
      echo "OpenSSL"
      appendLicense extracted-license.txt OpenSSL
    } > "$licenses/openssl.txt"
    tar -xOf ${static.zlib.src} zlib-${static.zlib.version}/LICENSE > extracted-license.txt
    {
      echo "zlib"
      appendLicense extracted-license.txt zlib
    } > "$licenses/zlib.txt"
    unzip -p ${static.sqlite.src} '*/src/sqlite.h.in' > sqlite.h.in
    sed -n '2,/^\*\*\*\*/{ /^\*\*\*\*/d; p; }' sqlite.h.in > extracted-license.txt
    {
      echo "SQLite"
      appendLicense extracted-license.txt SQLite
      if ! grep -Fq 'disclaims copyright' extracted-license.txt; then
        echo "Missing SQLite public-domain statement" >&2
        exit 1
      fi
    } > "$licenses/sqlite.txt"
  '';
}
