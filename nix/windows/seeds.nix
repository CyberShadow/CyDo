{ pkgs }:
let
  archive = url: hash: pkgs.fetchurl { inherit url hash; };
  seed = name: outputHash: tools: unpack: pkgs.runCommand name {
    inherit outputHash;
    outputHashMode = "recursive";
    nativeBuildInputs = [ pkgs._7zz pkgs.python3 ] ++ tools;
  } ''
    ${unpack}
    python3 ${./check-tree.py} "$out"
  '';
  extract = name: outputHash: src: seed name outputHash [] ''
    7zz x ${src} -o"$out"
  '';

  ldcVersion = pkgs.ldc.version;
  nodeVersion = pkgs.nodejs_22.version;
  sqliteVersion = pkgs.sqlite.version;
in
{
  ldc = extract "ldc-windows-${ldcVersion}"
    "sha256-Ku8ueCNWbguSOAz468govLXfSbP8n56Z5vObojzA9jM="
    (archive
      "https://github.com/ldc-developers/ldc/releases/download/v${ldcVersion}/ldc2-${ldcVersion}-windows-multilib.7z"
      "sha256-Ra1bKPQnWGLMKgskYu1OOBLnpaTrq0FAFxfp8IB8ipc=");
  node = extract "node-windows-${nodeVersion}"
    "sha256-rXef+6Qu5hkI1oSdlRxwnOMWKNcGdN2Y3n5GoXAPa9g="
    (archive
      "https://nodejs.org/dist/v${nodeVersion}/node-v${nodeVersion}-win-x64.zip"
      "sha256-fJPp2Sv2jAcYK0caoYfjXubNCO8PJKsGDf/2BfzBxXw=");
  git = extract "portablegit-windows-2.56.1.2"
    "sha256-RJcppqUvLHCRAmGjUGk3bdmuBYrSZ1zhABZ1fgfWyB8="
    (archive
      "https://github.com/git-for-windows/git/releases/download/v2.56.1.windows.2/PortableGit-2.56.1.2-64-bit.7z.exe"
      "sha256-YcOygooF6AHIsPcKv9bfPYr4wl39EX2Wqtso9vMm85E=");
  sqlite = assert sqliteVersion == "3.51.2"; seed "sqlite-windows-${sqliteVersion}"
    "sha256-Jwt5ujOjfY44z04AZpH1bXzVMEoU8Y/GmYAJHstV1JM=" [ pkgs.llvmPackages.llvm ] ''
      7zz x ${archive
        "https://sqlite.org/2026/sqlite-dll-win-x64-3510200.zip"
        "sha256-ZGfKZ4fr2LYNBO3nbhHTveampnAG1FyyF58gWQAmzdo="} -o"$out"
      llvm-dlltool -m i386:x86-64 -D sqlite3.dll -d "$out/sqlite3.def" -l "$out/sqlite3.lib"
    '';

  # Microsoft VC++ 2022 x64 Redistributable 14.44.35211, for local builds
  # and checks only. This seed is not redistributed. Never include it in
  # release artifacts or push it to a public cache.
  msvcRuntime = seed "msvc-runtime-windows-14.44.35211"
    "sha256-awTAXhxfRSzANbY8o3w+QmqhVr6SKM0Yxuyd2vtx2yk=" [] ''
      # The attached WiX Burn cabinet starts after the bootstrapper cabinet.
      # Payload a12 is the x64 CRT cabinet for this pinned installer.
      dd if=${archive
        "https://download.visualstudio.microsoft.com/download/pr/ced55bd0-7b56-4221-832d-ba87f2f40e8c/CC0FF0EB1DC3F5188AE6300FAEF32BF5BEEBA4BDD6E8E445A9184072096B713B/VC_redist.x64.exe"
        "sha256-zA/w6x3D9RiK5jAPrvMr9b7rpL3W6ORFqRhAcglrcTs="} \
        of=payload.cab iflag=skip_bytes,count_bytes skip=686152 count=24939223 status=none
      7zz x payload.cab a12
      7zz x a12 vcruntime140.dll_amd64 -o"$out"
      mv "$out/vcruntime140.dll_amd64" "$out/vcruntime140.dll"
    '';
}
