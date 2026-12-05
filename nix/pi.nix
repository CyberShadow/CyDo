{ lib, buildNpmPackage, nodejs_22, makeWrapper, bash, ripgrep, fd, patchelf, libxcb, stdenv }:

buildNpmPackage {
  pname = "pi-coding-agent";
  inherit (lib.importJSON ./pi/package.json) version;
  src = ./pi;

  nodejs = nodejs_22;
  npmDepsHash = "sha256-pozYDZCkgepEIkTscQAHi7TrC940EwvxVAUmJp6ea+4=";
  npmFlags = [ "--omit=dev" "--ignore-scripts" ];
  npmRebuildFlags = [ "--ignore-scripts" ];
  dontNpmBuild = true;
  nativeBuildInputs = [ makeWrapper patchelf ];

  x11Addon = let
    arch = { x86_64 = "x64"; aarch64 = "arm64"; }.${stdenv.hostPlatform.parsed.cpu.name};
  in "lib/pi/node_modules/@earendil-works/pi-tui/native/linux/prebuilds/linux-${arch}/linux-platform-x11.node";

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/pi" "$out/bin"
    cp -R node_modules "$out/lib/pi/"
    patchelf --set-rpath ${lib.makeLibraryPath [ libxcb ]} "$out/$x11Addon"
    makeWrapper ${nodejs_22}/bin/node "$out/bin/pi" \
      --add-flags "$out/lib/pi/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js" \
      --prefix PATH : ${lib.makeBinPath [ bash ripgrep fd ]}
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    test "$("$out/bin/pi" --version)" = "$version"
    ${nodejs_22}/bin/node -e 'require(process.argv[1])' "$out/$x11Addon"
  '';

  meta = {
    homepage = "https://github.com/earendil-works/pi";
    license = lib.licenses.mit;
    mainProgram = "pi";
    platforms = [ "x86_64-linux" "aarch64-linux" ];
  };
}
