{ pkgs, seeds, sources }:
let
  aeVersion = (builtins.fromJSON (builtins.readFile ../../dub.selections.json)).versions.ae;
  identity = pkgs.runCommand "windows-tls-smoke-identity" {
    nativeBuildInputs = [ pkgs.openssl ];
  } ''
    mkdir "$out"
    # Test-only identity for the loopback server and a separate trust anchor.
    openssl req -x509 -newkey rsa:2048 -noenc -days 36500 \
      -subj '/CN=CyDo TLS Smoke CA' -addext 'basicConstraints=critical,CA:TRUE' \
      -addext 'keyUsage=critical,keyCertSign,cRLSign' -keyout ca.key -out "$out/ca.pem"
    openssl req -new -newkey rsa:2048 -noenc -subj '/CN=CyDo TLS Smoke Server' \
      -keyout server.key -out server.csr
    cat > server.ext <<'EXT'
    basicConstraints=critical,CA:FALSE
    keyUsage=critical,digitalSignature,keyEncipherment
    extendedKeyUsage=serverAuth
    subjectAltName=IP:127.0.0.1
    EXT
    openssl x509 -req -in server.csr -CA "$out/ca.pem" -CAkey ca.key \
      -CAcreateserial -CAserial ca.srl -days 36500 -extfile server.ext -out server.pem
    openssl pkcs12 -export -in server.pem -inkey server.key \
      -passout pass:tls-smoke -out "$out/server.pfx"
  '';
in
derivation {
  name = "cydo-windows-tls-smoke";
  system = "x86_64-windows";
  allowSubstitutes = false;
  SystemRoot = "C:\\Windows";
  windir = "C:\\Windows";
  ComSpec = "C:\\Windows\\System32\\cmd.exe";
  PATH = "C:\\Windows\\System32;C:\\Windows";
  PATHEXT = ".COM;.EXE;.BAT;.CMD";
  builder = "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
  inherit sources identity aeVersion;
  inherit (seeds) msvcRuntime;
  ldcBin = "${seeds.ldc}/ldc2-${pkgs.ldc.version}-windows-multilib/bin";
  nodeExe = "${seeds.node}/node-v${pkgs.nodejs_22.version}-win-x64/node.exe";
  smokeScript = ./tls-smoke.ps1;
  testSource = ./tls-smoke/main.d;
  clientScript = ./tls-smoke/client.mjs;
  args = [
    "-NoProfile"
    "-NonInteractive"
    "-Command"
    ''
      $ErrorActionPreference = 'Stop'
      try {
          & $env:smokeScript
      } catch {
          [Console]::Write($_.ToString() + "`n")
          [Console]::Write($_.ScriptStackTrace + "`n")
          exit 1
      }
    ''
  ];
}
