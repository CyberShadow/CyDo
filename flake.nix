{
  description = "CyDo - Multi-agent orchestration with Claude Code";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-windows.url = "github:CyberShadow/nix/cydo-windows";
    screenshot-fixtures = {
      url = "git+file:docs/tools/screenshots/fixtures";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, nix-windows, screenshot-fixtures }:
    let
      # Clean, full-history Git flakes count all ancestors. Dirty Git
      # trees, Git fetches with shallow=1, and path or GitHub tarball
      # flakes omit revCount and produce an unversioned build.
      # Nix errors when forcing revCount for an implicit clean shallow checkout.
      releaseVersion = if self ? revCount then "0.0.${toString self.revCount}" else null;
      version = "0.0.0";
      nativeDubCache = pkgs: dubBuildType: import ./packaging/dub-cache.nix {
        inherit pkgs version dubBuildType;
        preparePatchedConfigy = preparePatchedConfigy pkgs;
      };

      lineTablesPostPatch = ''
        sed -i '1,/^[[:space:]]*name "protocol-codegen"/s/dflags "-lowmem" platform="ldc"/dflags "-lowmem" "-gline-tables-only" platform="ldc"/' dub.sdl
        touch -d @1 dub.sdl
      '';

      backendLayers = pkgs: name: settings:
        let
          unit = settings.dubBuildType == "unittest";
          buildRoot = if unit then ''
            dub build -v --skip-registry=all --build=unittest --config=unittest "''${dubFlags[@]}"
          '' else ''
            dubBuildFlags+=(-v)
            dubBuildHook
          '';
          flavour = { inherit name settings buildRoot; };
          layer = args: import ./packaging/dub-layer.nix ({ inherit pkgs flavour; root = ./.; } // args);
          coreFiles = lib.fileset.unions ([
            ./source/cydo/agent
            ./source/cydo/auth
            ./source/cydo/domain
            ./source/cydo/foundation
            ./source/cydo/mcp
            ./source/cydo/protocol
            ./source/cydo/runtime
            # Keep the string import directories in sync with dub.sdl.
            ./nix
            ./tests/data
          ] ++ lib.optionals unit [ ./web/src/testing ]);
          core = layer {
            layerName = "core";
            sourceFileset = coreFiles;
            lowerLayerSeeds = [];
          };
          workflow = layer {
            layerName = "workflow";
            sourceFileset = lib.fileset.unions [ coreFiles ./source/cydo/workflow ];
            lowerLayerSeeds = [ core ];
          };
          layers = [ core workflow ];
        in rec {
          seeds = { core = core.seed; workflow = workflow.seed; };
          build = consumer: pkgs.buildDubPackage (settings // consumer // {
            preConfigure = settings.preConfigure + lib.concatMapStrings (layer: layer.importSeed) layers;
            buildPhase = ''
              set -o pipefail
              (
                ${consumer.buildPhase or buildRoot}
              ) 2>&1 | tee dub-build.log
              ${lib.concatMapStrings (layer: layer.checkCacheHit) layers}
            '';
            passthru = (settings.passthru or {}) // { layerSeeds = seeds; };
          });
        };

      buildLayeredBackend = pkgs: name: settings: (backendLayers pkgs name settings).build;

      unittestLayers = pkgs: backendLayers pkgs "unittests" (nativeDubCache pkgs "unittest" // {
        inherit version;
        dubBuildType = "unittest";
        dubLock = ./dub-lock.json;
        postPatch = lineTablesPostPatch;
        nativeBuildInputs = [ pkgs.pkg-config ];
        buildInputs = [ pkgs.sqlite pkgs.openssl pkgs.zlib ];
        dontStrip = true;
      });

      forAllSystems = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
      pkgsFor = system: import nixpkgs {
        inherit system;
        overlays = [(final: prev: {
          # Upstreamable Phobos/druntime fixes: errno captured before the exception
          # is allocated, Socket.close skips an invalid handle (finalizers called
          # close(-1)), the GC suspend handler preserves errno, failed spawns are
          # reaped, and Linux/glibc std.process uses a posix_spawn fast path with
          # Config.newSession. Defer unused Nullable formatting overloads.
          # Failed thread starts no longer hang thread_joinAll at exit.
          # The source itself is patched because static-musl.nix
          # reads ldc.src. --fuzz=0 makes a nixpkgs LDC bump fail loudly: refresh
          # or drop each patch then (drop it once the bundled LDC contains the fix).
          ldc = prev.ldc.overrideAttrs (old: {
            src = final.applyPatches {
              name = "ldc-${old.version}-src-patched";
              inherit (old) src;
              patches = [
                ./nix/ldc-patches/0001-fix-phobos-capture-system-errors-before-constructing.patch
                ./nix/ldc-patches/0002-fix-socket-skip-closing-an-invalid-socket-handle.patch
                ./nix/ldc-patches/0003-fix-druntime-preserve-errno-across-POSIX-thread-susp.patch
                ./nix/ldc-patches/0004-fix-process-reap-children-that-report-a-spawn-failur.patch
                ./nix/ldc-patches/0005-std.process-separate-POSIX-spawn-preparation-from-th.patch
                ./nix/ldc-patches/0006-std.process-resolve-glibc-closefrom-once-in-the-pare.patch
                ./nix/ldc-patches/0007-Fix-9663-std.process-use-posix_spawn-on-Linux-with-g.patch
                ./nix/ldc-patches/0008-std.process-add-Config.newSession.patch
                ./nix/ldc-patches/0009-std.typecons-defer-Nullable-string-formatting.patch
                ./nix/ldc-patches/0010-fix-druntime-remove-failed-thread-starts.patch
              ];
              patchFlags = [ "-p1" "--fuzz=0" ];
            };
          });
          # DUB itself can use stock LDC, preserving its cached derivation.
          dub = prev.dub.override { ldc = prev.ldc; };

          # Claude Code stopped shipping the JS bundle on npm; recent versions
          # publish per-platform native binaries instead. Package those
          # directly — the linux-x64 binary is byte-identical to what the
          # official installer deploys.
          claude-code =
            let
              version = "2.1.348"; # Follow docs/claude-cli-upgrades.md; bump claude-agent-sdk to the matching 0.3.<patch> together.
              claudeSrc = {
                x86_64-linux = {
                  platform = "linux-x64";
                  hash = "sha256-4IsyMCuKcHWJNqz4pr384eWccet4sJL6BaOhfzgdLh0=";
                };
                aarch64-linux = {
                  platform = "linux-arm64";
                  hash = "sha256-UFEYz7hTjomNTMdZqfsdF1/mIBAtMryXPWVP722HEQY=";
                };
              }.${system} or (throw "Claude Code: unsupported system ${system}");
            in final.stdenv.mkDerivation {
              pname = "claude-code";
              inherit version;
              src = final.fetchzip {
                url = "https://registry.npmjs.org/@anthropic-ai/claude-code-${claudeSrc.platform}/-/claude-code-${claudeSrc.platform}-${version}.tgz";
                inherit (claudeSrc) hash;
              };
              passthru.upstreamPlatform = claudeSrc.platform;
              nativeBuildInputs = [ final.patchelf ];
              # The Bun-compiled binary carries its JS bundle as trailer data
              # past the ELF image; stripping or autoPatchelf's section
              # rewriting corrupts it, leaving the bare Bun runtime. Only the
              # interpreter may be patched.
              dontStrip = true;
              installPhase = ''
                runHook preInstall
                install -Dm755 claude $out/bin/claude
                patchelf --set-interpreter ${final.stdenv.cc.bintools.dynamicLinker} $out/bin/claude
                runHook postInstall
              '';
            };
          claude-agent-sdk =
            let version = "0.3.348";
            in (final.fetchzip {
              url = "https://registry.npmjs.org/@anthropic-ai/claude-agent-sdk/-/claude-agent-sdk-${version}.tgz";
              hash = "sha256-9VNu0+5t1uvr3kv72qcjF6VbhAk9+dym4vOn+Esxdmw=";
            }) // { inherit version; };
          agy-cli =
            let
              # Re-run the OAuth restart-gate probe (spike 64547) before bumping.
              version = "1.5.31";
              buildTag = "1.5.31-6688508300099584";
              agySrc = {
                x86_64-linux = {
                  url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${buildTag}/linux-x64/cli_linux_x64.tar.gz";
                  sha512 = "b9ac5518d117a83a2e785a9d8e82f923a3b90fc2babf412fce90d374d82627a1b40e3b54896420e70b2cb2ecbdd92ba83f14b1400ca543d377da1ade3437bb9b";
                };
                aarch64-linux = {
                  url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${buildTag}/linux-arm/cli_linux_arm64.tar.gz";
                  sha512 = "1d9356f01104f43ad851009ad0afd28edf909fe8e3d217469714841a44e38f788617468fa46990b95a53d3e56b7fe3602b76dc8781364215ddd6d498cd1527b9";
                };
              }.${system} or (throw "Antigravity CLI: unsupported system ${system}");
            in final.stdenv.mkDerivation {
              pname = "agy-cli";
              inherit version;
              src = final.fetchurl {
                inherit (agySrc) url sha512;
              };
              nativeBuildInputs = [ final.patchelf ];
              dontStrip = true;
              unpackPhase = ''
                tar -xzf $src
              '';
              installPhase = ''
                runHook preInstall
                install -Dm755 antigravity $out/bin/agy
                patchelf --set-interpreter ${final.stdenv.cc.bintools.dynamicLinker} $out/bin/agy
                runHook postInstall
              '';
            };
          opencode-cli =
            let
              # See docs/OPENCODE.md for the version bump procedure.
              version = "2.5.1";
              opencodeSrc = {
                x86_64-linux = {
                  url = "https://registry.npmjs.org/@opencode/cli-linux-x64/-/cli-linux-x64-${version}.tgz";
                  hash = "sha256-FhnSJyoUMbL+NASmMNkWs1iXmvJN6Qix7fAQSPhJ4wg=";
                };
                aarch64-linux = {
                  url = "https://registry.npmjs.org/@opencode/cli-linux-arm64/-/cli-linux-arm64-${version}.tgz";
                  hash = "sha256-ydQUJVOesl1VJw75erjqJCdfUz000usIznEB+0EgexQ=";
                };
              }.${system} or (throw "OpenCode CLI: unsupported system ${system}");
              # Shared bounded server helper used by installPhase (to extract
              # opencode-pty) and installCheckPhase (to verify shell + PTY).
              runOpencodeShellHelper = ''
                run_opencode_shell() {
                  local run_dir="$1"
                  local opencode_bin="$2"
                  local shell_cmd="$3"
                  local messages_out="$4"
                  local expect_pty="$5"

                  mkdir -p "$run_dir"/{home,data,config,cache,state,work}
                  (
                    set -euo pipefail
                    export HOME="$run_dir/home"
                    export XDG_DATA_HOME="$run_dir/data"
                    export XDG_CONFIG_HOME="$run_dir/config"
                    export XDG_CACHE_HOME="$run_dir/cache"
                    export XDG_STATE_HOME="$run_dir/state"
                    export OPENCODE_DISABLE_MODELS_FETCH=1
                    export OPENCODE_DISABLE_AUTOUPDATE=1
                    export OPENCODE_PASSWORD="nix-build-opencode-password"

                    mkfifo "$run_dir/stdin" "$run_dir/stdout"
                    # Open both FIFOs read-write in the parent first so neither
                    # parent nor child can block on open().
                    exec 3<>"$run_dir/stdin"
                    exec 4<>"$run_dir/stdout"

                    server_pid=""
                    cleanup() {
                      local rc=$?
                      exec 3>&- 4>&-
                      if [ -n "$server_pid" ]; then
                        local waited=0
                        while kill -0 "$server_pid" 2>/dev/null; do
                          if [ "$waited" -ge 150 ]; then
                            echo "opencode server (pid $server_pid) did not exit within 15s after closing stdin" >&2
                            kill -TERM "$server_pid" 2>/dev/null || true
                            sleep 1
                            kill -KILL "$server_pid" 2>/dev/null || true
                            wait "$server_pid" 2>/dev/null || true
                            if [ "$rc" -eq 0 ]; then
                              rc=1
                            fi
                            break
                          fi
                          sleep 0.1
                          waited=$((waited + 1))
                        done
                        if [ "$waited" -lt 150 ]; then
                          wait "$server_pid" || {
                            local wait_rc=$?
                            if [ "$rc" -eq 0 ]; then
                              rc=$wait_rc
                            fi
                          }
                        fi
                      fi
                      if [ "$rc" -ne 0 ] && [ -s "$run_dir/stderr.log" ]; then
                        echo "--- opencode server stderr ---" >&2
                        cat "$run_dir/stderr.log" >&2
                      fi
                      exit "$rc"
                    }
                    trap cleanup EXIT

                    (
                      cd "$run_dir/work"
                      exec 3>&- 4>&-
                      exec "$opencode_bin" serve --stdio --port 0
                    ) <"$run_dir/stdin" >"$run_dir/stdout" 2>"$run_dir/stderr.log" &
                    server_pid=$!

                    ready_line=""
                    ready_waited=0
                    while ! IFS= read -r -t 1 ready_line <&4; do
                      if ! kill -0 "$server_pid" 2>/dev/null; then
                        echo "opencode server exited before printing readiness line" >&2
                        exit 1
                      fi
                      ready_waited=$((ready_waited + 1))
                      if [ "$ready_waited" -ge 30 ]; then
                        echo "Timed out waiting 30s for readiness line from opencode serve --stdio" >&2
                        exit 1
                      fi
                    done
                    server_url="$(printf '%s\n' "$ready_line" | jq -er '.url')"

                    session_id="$(curl -fsS --connect-timeout 10 --max-time 30 \
                      -u "opencode:$OPENCODE_PASSWORD" \
                      -H 'content-type: application/json' \
                      -d "$(jq -nc --arg dir "$run_dir/work" '{location: {directory: $dir}}')" \
                      "$server_url/api/session" | jq -er '.data.id')"

                    curl -fsS --connect-timeout 10 --max-time 30 \
                      -u "opencode:$OPENCODE_PASSWORD" \
                      -H 'content-type: application/json' \
                      -d "$(jq -nc --arg cmd "$shell_cmd" '{command: $cmd}')" \
                      "$server_url/api/session/$session_id/shell"

                    if [ -n "$messages_out" ]; then
                      curl -fsS --connect-timeout 10 --max-time 30 \
                        -u "opencode:$OPENCODE_PASSWORD" \
                        "$server_url/api/session/$session_id/message" >"$messages_out"
                    fi

                    if [ "$expect_pty" = "1" ]; then
                      # Confirm the patched opencode-pty daemon actually started (not
                      # fallback) and did not re-extract into XDG_CACHE_HOME.
                      find "$XDG_STATE_HOME/opencode/pty" -type f -name 'service.json' >"$run_dir/pty-services.list"
                      mapfile -t pty_services <"$run_dir/pty-services.list"
                      if [ "''${#pty_services[@]}" -lt 1 ]; then
                        echo "opencode-pty daemon did not register service.json under $XDG_STATE_HOME/opencode/pty" >&2
                        exit 1
                      fi
                      find "$XDG_CACHE_HOME" -type f -name 'opencode-pty' >"$run_dir/cached-pty.list"
                      mapfile -t cached_pty <"$run_dir/cached-pty.list"
                      if [ "''${#cached_pty[@]}" -ne 0 ]; then
                        echo "opencode unexpectedly extracted opencode-pty into XDG_CACHE_HOME despite OPENCODE_PTY_BIN" >&2
                        exit 1
                      fi
                      curl -fsS --connect-timeout 10 --max-time 30 \
                        -u "opencode:$OPENCODE_PASSWORD" \
                        -X POST \
                        "$server_url/api/experimental/persistent-pty/shutdown" >/dev/null
                    fi
                  )
                }
              '';
            in final.stdenv.mkDerivation {
              pname = "opencode-cli";
              inherit version;
              src = final.fetchurl {
                inherit (opencodeSrc) url hash;
              };
              nativeBuildInputs = [ final.patchelf final.makeWrapper final.curl final.jq ];
              nativeInstallCheckInputs = [ final.curl final.jq ];
              # Stripping corrupts Bun's appended payload.
              dontStrip = true;
              unpackPhase = ''
                tar -xzf $src
              '';
              installPhase = ''
                runHook preInstall
                install -Dm755 package/bin/opencode $out/bin/opencode
                patchelf --set-interpreter ${final.stdenv.cc.bintools.dynamicLinker} \
                  --set-rpath ${final.glibc}/lib \
                  $out/bin/opencode

                # Extract the embedded opencode-pty helper by triggering one shell call,
                # then patchelf it and point OPENCODE_PTY_BIN at the patched binary.
                ${runOpencodeShellHelper}
                extract_dir="$TMPDIR/opencode-extract-pty"
                run_opencode_shell "$extract_dir" "$out/bin/opencode" "true" "" 0

                find "$extract_dir/cache/opencode/bin" -type f -name 'opencode-pty' >"$extract_dir/pty-bins.list"
                mapfile -t pty_bins <"$extract_dir/pty-bins.list"
                if [ "''${#pty_bins[@]}" -ne 1 ]; then
                  echo "Expected exactly 1 extracted opencode-pty helper, found ''${#pty_bins[@]}" >&2
                  exit 1
                fi
                install -Dm755 "''${pty_bins[0]}" $out/libexec/opencode-pty
                patchelf --set-interpreter ${final.stdenv.cc.bintools.dynamicLinker} \
                  --set-rpath ${final.glibc}/lib \
                  $out/libexec/opencode-pty

                wrapProgram $out/bin/opencode \
                  --set-default OPENCODE_PTY_BIN "$out/libexec/opencode-pty"
                runHook postInstall
              '';
              doInstallCheck = true;
              installCheckPhase = ''
                runHook preInstallCheck
                check_dir="$TMPDIR/opencode-install-check"
                mkdir -p "$check_dir"/{home,data}
                version_out="$(HOME="$check_dir/home" XDG_DATA_HOME="$check_dir/data" "$out/bin/opencode" --version)"
                if [ "$version_out" != "opencode v${version}" ]; then
                  echo "Unexpected opencode --version output: '$version_out'" >&2
                  exit 1
                fi

                ${runOpencodeShellHelper}
                run_opencode_shell \
                  "$check_dir" \
                  "$out/bin/opencode" \
                  "[ \"\$(readlink /proc/\$PPID/exe)\" = \"$out/libexec/opencode-pty\" ] && printf 'opencode-pty-%s\\n' ok" \
                  "$check_dir/messages.json" \
                  1

                jq -e '
                  [.data[] | select(.type == "shell")] as $shells |
                  ($shells | length) == 1 and
                  $shells[0].status == "exited" and
                  $shells[0].exit == 0 and
                  $shells[0].output.output == "opencode-pty-ok\n"
                ' "$check_dir/messages.json" >/dev/null || {
                  echo "Unexpected shell result in session messages:" >&2
                  cat "$check_dir/messages.json" >&2
                  if [ -s "$check_dir/stderr.log" ]; then
                    echo "--- opencode server stderr ---" >&2
                    cat "$check_dir/stderr.log" >&2
                  fi
                  exit 1
                }

                runHook postInstallCheck
              '';
            };
        })];
        config = {
          allowUnfree = true;
        };
      };

      lib = nixpkgs.lib;

      browserFontConfig = pkgs: pkgs.writeText "cydo-browser-fonts.conf" ''
        <?xml version="1.0"?>
        <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
        <fontconfig>
          <dir>${pkgs.roboto}</dir>
          <dir>${pkgs.jetbrains-mono}</dir>
          <dir>${pkgs.liberation_ttf}</dir>
          <dir>${pkgs.dejavu_fonts.minimal}</dir>
          <cachedir prefix="xdg">fontconfig</cachedir>
          <alias binding="strong">
            <family>monospace</family>
            <prefer><family>Liberation Mono</family></prefer>
          </alias>
          <alias binding="strong">
            <family>Courier New</family>
            <prefer><family>Liberation Mono</family></prefer>
          </alias>
          <alias binding="strong">
            <family>sans-serif</family>
            <prefer><family>Roboto</family></prefer>
          </alias>
          <alias binding="strong">
            <family>serif</family>
            <prefer><family>Liberation Serif</family></prefer>
          </alias>
        </fontconfig>
      '';

      playwrightForE2e = pkgs: pkgs.playwright-test.overrideAttrs (old: {
        postInstall = (old.postInstall or "") + ''
          substituteInPlace "$out/bin/playwright" \
            --replace-fail " $out/lib/node_modules/@playwright/test/cli.js " \
                           " --max-semi-space-size=1 $out/lib/node_modules/@playwright/test/cli.js "
        '';
      });

      playwrightCore = pkgs: "${playwrightForE2e pkgs}/lib/node_modules/playwright-core";
      testPython = pkgs: pkgs.python314;

      # Keys and dependency paths are relative to tests/.
      e2eSpecInputs = {
        "harness/codex-compaction-reminder.test.ts" = [ "codex-steer-relay.mjs" ];
        "harness/mcp-status.test.ts" = [ "mcp-status-fixture.mjs" "third-party-mcp-fixture.mjs" ];
        "harness-ui/mcp-controls.spec.ts" = [ "mcp-status-fixture.mjs" "third-party-mcp-fixture.mjs" ];
        "harness-ui/undo-during-resume.spec.ts" = [ "claude-hold-resume-output.sh" ];
        "harness-ui/task-settings-layout.spec.ts" = [ "third-party-mcp-fixture.mjs" ];
        "harness/third-party-mcp.test.ts" = [ "third-party-mcp-fixture.mjs" ];
        "harness/elicitation.test.ts" = [ "elicitation-mcp-fixture.mjs" "lib/opencode-elicitation.ts" ];
        "harness-ui/elicitation.spec.ts" = [ "elicitation-mcp-fixture.mjs" "lib/opencode-elicitation.ts" ];
        "harness/opencode-children.test.ts" = [ "opencode-admission-relay.mjs" ];
        "harness/opencode-driver.test.ts" = [ "opencode-admission-relay.mjs" ];
        "harness-ui/copilot-rotated-history.spec.ts" = [ "lib/copilotRotatedSession.ts" ];
        "harness-ui/outbox.spec.ts" = [ "lib/blocked-command.ts" "lib/outbox-requests.ts" ];
        "harness-ui/undo-codex-alive.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/undo-steering.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/claude-steering-boundary.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/claude-unsend.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/undo-repeat-draft.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/continuation.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/session-ending.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/background-command.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/claude-user-message-replay.spec.ts" = [ "lib/blocked-command.ts" ];
        "harness-ui/codex-waiting-timeout-resume.spec.ts" = [ "lib/blocked-command.ts" ];
        "ui/optimistic-message.spec.ts" = [ "lib/outbox-requests.ts" ];
        "harness-ui/resume.spec.ts" = [ "codex-steer-relay.mjs" "lib/outbox-requests.ts" ];
        "harness-ui/heic-photo.spec.ts" = [ "data/colors.heic" ];
        "harness-ui/ask-answer.spec.ts" = [ "harness-ui/ask-answer-helpers.ts" ];
        "harness-ui/follow-up-markdown.spec.ts" = [ "harness-ui/ask-answer-helpers.ts" ];
        "ui/ask-answer.spec.ts" = [ "harness-ui/ask-answer-helpers.ts" ];
        "ui/question-event-links.spec.ts" = [ "harness-ui/ask-answer-helpers.ts" ];
        "harness-ui/export-html.spec.ts" = [ "ui/export-cdn-fixtures.ts" ];
        "ui/export-cdn-fixtures.spec.ts" = [ "ui/export-cdn-fixtures.ts" ];
        "ui/export-html.spec.ts" = [
          "ui/export-cdn-fixtures.ts"
          "harness-ui/semantic-shell-helpers.ts"
        ];
        "ui/shell-parser-assets.spec.ts" = [ "ui/export-cdn-fixtures.ts" ];
        "ui/usage-history.spec.ts" = [ "lib/plan-usage.ts" ];
        "ui/discover.spec.ts" = [ "ui/discover-helpers.ts" ];
        "harness-ui/image-paste.spec.ts" = [ "harness-ui/image-paste-helpers.ts" ];
        "harness-ui/semantic-shell.spec.ts" = [ "harness-ui/semantic-shell-helpers.ts" ];
        "ui/semantic-shell.spec.ts" = [ "harness-ui/semantic-shell-helpers.ts" ];
        "ui/wait-until.spec.ts" = [ "lib/wait-until.ts" ];
      };

      patchedConfigy = pkgs: pkgs.stdenvNoCC.mkDerivation rec {
        pname = "configy-patched";
        version = "2.2.0";
        src = pkgs.fetchurl {
          name = "dub-configy-${version}.zip";
          url = "mirror://dub/configy/${version}.zip";
          sha256 = "0l461nflqc2kpv02y6abfnibcbw9jzbnp1pfkqlj6bifr8xbf1fi";
        };
        nativeBuildInputs = [ pkgs.unzip ];
        patches = [ ./patches/configy-2.2.0-strict-scalar-typing.patch ];
        patchFlags = [ "-p1" "--fuzz=0" ];
        dontConfigure = true;
        dontBuild = true;
        dontFixup = true;
        installPhase = ''
          mkdir -p "$out"
          cp -a . "$out/"
        '';
      };

      # Dub writes the built library into the package directory. Install a
      # writable copy once per patched source so re-entering the shell preserves it.
      preparePatchedConfigy = pkgs: pkgs.writeShellScript "prepare-patched-configy" ''
        set -e
        source=${patchedConfigy pkgs}
        packageDir="''${source##*/}"
        if [[ $(readlink .deps/configy) == "$packageDir" ]]; then
          exit 0
        fi
        mkdir -p .deps
        if [[ ! -d ".deps/$packageDir" ]]; then
          staging=$(mktemp -d .deps/configy.XXXXXXXX)
          trap 'rm -rf -- "$staging"' EXIT
          cp -R --no-preserve=mode "$source/." "$staging/"
          mv -nT "$staging" ".deps/$packageDir"
        fi
        ln -sfnT "$packageDir" .deps/configy
      '';

      backendFiles = lib.fileset.unions [
        ./source
        ./tests/data/colors.heic
        ./tests/data/pi
        ./tests/data/opencode
        ./nix/pi/package.json
        ./dub.sdl
        ./scripts/generate-version.sh
        ./dub.selections.json
      ];
      backendSrc = lib.fileset.toSource { root = ./.; fileset = backendFiles; };

      frontendFiles = lib.fileset.toSource {
        root = ./web;
        fileset = lib.fileset.unions [
          (lib.fileset.difference ./web/src (lib.fileset.maybeMissing ./web/src/generated))
          ./web/public
          ./web/scripts
          ./web/index.html
          ./web/export.html
          ./web/package.json
          ./web/package-lock.json
          ./web/tsconfig.json
          ./web/tsconfig.tests.json
          ./web/vite.config.ts
          ./web/vite.export.config.ts
          ./web/vitest.config.ts
          ./web/eslint.config.mjs
          ./web/.prettierignore
          ./web/.stylelintrc.json
        ];
      };

      screenshotSrc = lib.cleanSourceWith {
        src = ./docs/tools/screenshots;
        filter = _path: _type: true;
      };

      mockApiSrc = lib.cleanSourceWith {
        src = ./tests/mock-api;
        filter = _path: _type: true;
      };

      # The browser fixtures exercise staging in their private /tmp. The
      # image-jail check exercises these arguments with real Bubblewrap.
      fakeHelperJail = ''
        runHelperJail() (
          set -e
          local staged=()
          trap 'rm -f -- "''${staged[@]}"' EXIT
          while [[ $# -gt 0 ]]; do
            case "$1" in
              --)
                shift
                if [[ $# -gt 0 ]]; then
                  env -i "$@"
                  return
                fi
                break
                ;;
              --file)
                staged+=("$3")
                cat <&"$2" > "$3"
                shift 3
                ;;
              --symlink)
                ln -s -- "$2" "$3"
                staged+=("$3")
                shift 3
                ;;
              --chdir) cd -- "$2"; shift 2 ;;
              --ro-bind) shift 3 ;;
              --size|--tmpfs|--proc|--remount-ro) shift 2 ;;
              --unshare-user|--unshare-ipc|--unshare-pid|--unshare-net|--unshare-uts|--unshare-cgroup|--disable-userns|--die-with-parent|--new-session|--clearenv)
                shift ;;
              *) echo "Unsupported helper jail option: $1" >&2; return 1 ;;
            esac
          done
          echo "Missing helper jail command" >&2
          return 1
        )

        for option in "$@"; do
          case "$option" in
            --) break ;;
            --disable-userns) runHelperJail "$@"; exit ;;
          esac
        done
      '';

      # Wrap a buildPhase body so it executes with /tmp on tmpfs.  The Nix
      # sandbox chroot root sits on the host's btrfs filesystem (under
      # /nix/store), and unredirected /tmp writes thrash that disk.
      # Outer ns: --map-root-user to gain CAP_SYS_ADMIN for mounting.
      # Inner ns: --map-user=1000 because some agent CLIs refuse to run
      # as root.
      runInTmpfsNs = pkgs: { mapGroup ? false, outerSetup ? "" }: body: ''
        ${pkgs.util-linux}/bin/unshare --user --map-root-user --mount bash <<'OUTER_NS'
        ${pkgs.util-linux}/bin/mount -t tmpfs tmpfs /tmp || { echo "FATAL: tmpfs mount failed" >&2; exit 1; }
        chmod 1777 /tmp
        ${outerSetup}
        ${pkgs.util-linux}/bin/unshare --user --map-user=1000${pkgs.lib.optionalString mapGroup " --map-group=1000"} bash <<'INNER_NS'
        ${body}
        INNER_NS
        OUTER_NS
      '';
    in
    {
      packages = forAllSystems (system:
        let
          pkgs = pkgsFor system;
          nodejs = pkgs.nodejs_22;

          claudeSdkExtractor = lib.fileset.toSource {
            root = ./scripts/claude-inspect;
            fileset = lib.fileset.unions [
              ./scripts/claude-inspect/sdk-inventory.cjs
              ./scripts/claude-inspect/sdk-inventory.test.cjs
            ];
          };
          claudeSdkInventory = pkgs.runCommand "claude-sdk-inventory" {
            nativeBuildInputs = [ nodejs ];
            CYDO_TEST_TYPESCRIPT = "${pkgs.typescript}/lib/node_modules/typescript";
          } ''
            node --test ${claudeSdkExtractor}/sdk-inventory.test.cjs
            mkdir "$out"
            node ${claudeSdkExtractor}/sdk-inventory.cjs \
              --typescript "$CYDO_TEST_TYPESCRIPT" --sdk ${pkgs.claude-agent-sdk} \
              --binary ${pkgs.claude-code.src}/claude \
              --platform ${pkgs.claude-code.upstreamPlatform} \
              --claude-code-version ${pkgs.claude-code.version} > "$out/inventory.json"
          '';

          # Codex CLI — pre-built static binary from npm
          codexVersion = "0.171.0";
          codexSrc = {
            x86_64-linux = {
              url = "https://registry.npmjs.org/@openai/codex/-/codex-${codexVersion}-linux-x64.tgz";
              hash = "sha256-4T1nr7BTPMYWC19BQOStB+Ks2Hrbqggbv2m4LpDPTlU=";
              triple = "x86_64-unknown-linux-musl";
            };
            aarch64-linux = {
              url = "https://registry.npmjs.org/@openai/codex/-/codex-${codexVersion}-linux-arm64.tgz";
              hash = "sha256-Jq4neIx9lirmQyGrpGc/kYuZtAxGVSRpML+WL6W4GwE=";
              triple = "aarch64-unknown-linux-musl";
            };
          }.${system} or (throw "Codex CLI: unsupported system ${system}");

          codex-cli = pkgs.stdenv.mkDerivation {
            pname = "codex-cli";
            version = codexVersion;
            src = pkgs.fetchurl {
              inherit (codexSrc) url hash;
            };
            unpackPhase = ''
              tar xzf $src
            '';
            installPhase = ''
              mkdir -p $out/bin $out/libexec
              cp -R package/vendor/${codexSrc.triple} $out/libexec/codex
              ln -s ../libexec/codex/bin/codex $out/bin/codex
            '';
            meta.platforms = [ "x86_64-linux" "aarch64-linux" ];
          };

          # Copilot CLI — pre-built binary from GitHub releases
          copilotVersion = "1.0.123";
          copilotSrc = {
            x86_64-linux = {
              url = "https://github.com/github/copilot-cli/releases/download/v${copilotVersion}/copilot-linux-x64.tar.gz";
              hash = "sha256-v3W9lg3G4zuCk7yDi/cOBCXWPh+P+Lja6M3gDiSz8QM=";
            };
            aarch64-linux = {
              url = "https://github.com/github/copilot-cli/releases/download/v${copilotVersion}/copilot-linux-arm64.tar.gz";
              hash = "sha256-yw/UmoAaV3yG3cW/hg9CjRKPGKHLnobFgPRXUSNdJ0w=";
            };
          }.${system} or (throw "Copilot CLI: unsupported system ${system}");

          copilot-cli = pkgs.stdenv.mkDerivation {
            pname = "copilot-cli";
            version = copilotVersion;
            src = pkgs.fetchurl { inherit (copilotSrc) url hash; };
            nativeBuildInputs = [ pkgs.patchelf ];
            # Preserve the embedded application and let the launcher re-exec itself.
            dontFixup = true;
            unpackPhase = ''tar xzf $src'';
            installPhase = ''
              install -Dm755 copilot "$out/bin/copilot"
              # The runtime addon's dlopen of libcrypto does not inherit DT_RUNPATH.
              # Its embedded OpenSSL fallback rejects the relocated ELF image.
              patchelf --force-rpath \
                --set-interpreter "$(cat "$NIX_CC/nix-support/dynamic-linker")" \
                --set-rpath "${pkgs.lib.makeLibraryPath [ pkgs.stdenv.cc.cc.lib pkgs.glibc pkgs.openssl ]}" \
                "$out/bin/copilot"
            '';
            meta.platforms = [ "x86_64-linux" "aarch64-linux" ];
          };

          # Seed the native launcher cache once for all Copilot test cells.
          copilot-extracted = pkgs.runCommand "copilot-extracted-${copilotVersion}" { } ''
            export HOME="$TMPDIR/copilot-home"
            mkdir -p "$HOME" "$out"
            COPILOT_CACHE_HOME="$out" ${copilot-cli}/bin/copilot --no-auto-update --version
            set -- "$out"/pkg/*/"${copilotVersion}"
            if [ "$#" -ne 1 ] || [ ! -f "$1/.extraction-complete" ] || [ ! -f "$1/app.js" ]; then
              echo "Copilot did not extract the expected ${copilotVersion} payload" >&2
              exit 1
            fi
          '';

          frontend = pkgs.buildNpmPackage {
            pname = "cydo-frontend";
            inherit version;
            src = frontendSrc;
            inherit nodejs;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";

            buildPhase = ''
              runHook preBuild
              npm run build --ignore-scripts
              npm run build:export --ignore-scripts
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p $out/dist $out/dist-export
              cp -r dist/. $out/dist/
              cp -r dist-export/. $out/dist-export/
              node scripts/third-party-notices.mjs "$out/notices.txt"
              runHook postInstall
            '';
            postInstall = ''
              for asset in manifest.json favicon.svg apple-touch-icon.png icon-192.png icon-512.png; do
                test -f "$out/dist/$asset"
              done
            '';
          };

          exportCdnFixtures = pkgs.buildNpmPackage {
            pname = "cydo-export-cdn-fixtures";
            inherit version;
            src = frontendSrc;
            inherit nodejs;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";
            dontNpmBuild = true;

            installPhase = ''
              runHook preInstall
              fixtureRoot="$TMPDIR/export-cdn-fixtures"
              mkdir -p "$fixtureRoot"
              node scripts/export-cdn-manifest.mjs --fixture-root "$fixtureRoot"
              node scripts/export-cdn-manifest.mjs --validate-fixture "$fixtureRoot"
              mkdir -p "$out"
              cp -a "$fixtureRoot/." "$out/"
              runHook postInstall
            '';
          };

          backendCommon = {
            pname = "cydo";
            inherit version;
            src = backendSrc;
            CYDO_SKIP_VERSION_GENERATION = "1";

            dubLock = ./dub-lock.json;
            dontStrip = true;

            nativeBuildInputs = [ pkgs.pkg-config ];
            buildInputs = [ pkgs.sqlite pkgs.openssl pkgs.zlib ];

            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              install -Dm755 build/cydo $out/bin/
              runHook postInstall
            '';

            meta = with pkgs.lib; {
              description = "Multi-agent orchestration with Claude Code";
              platforms = platforms.linux;
            };
          };

          protocolTypes = pkgs.runCommand "cydo-protocol-ts" { nativeBuildInputs = [ protocol-codegen ]; } ''
            protocol-codegen "$out"
          '';

          frontendSrc = pkgs.runCommand "cydo-frontend-source" { } ''
            cp -r ${frontendFiles}/. "$out"
            chmod u+w "$out/src"
            install -Dm644 ${protocolTypes} "$out/src/generated/protocol.ts"
          '';

          protocol-codegen = pkgs.buildDubPackage (nativeDubCache pkgs "debug" // {
            pname = "cydo-protocol-codegen";
            inherit version;
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./dub.sdl
                ./dub.selections.json
                ./source/cydo/foundation/json.d
                ./source/cydo/protocol/package.d
                ./source/cydo/protocol/typescript.d
                ./source/cydo/agent/protocol_codegen.d
              ];
            };
            CYDO_SKIP_VERSION_GENERATION = "1";
            dubLock = ./dub-lock.json;
            dontStrip = true;
            nativeBuildInputs = [ pkgs.pkg-config ];
            buildInputs = [ pkgs.openssl pkgs.zlib ];

            buildPhase = ''
              runHook preBuild
              dub build cydo:protocol-codegen --skip-registry=all "''${dubFlags[@]}"
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              install -Dm755 build/cydo_protocol-codegen $out/bin/protocol-codegen
              runHook postInstall
            '';
          });

          reference-parity = pkgs.buildDubPackage (nativeDubCache pkgs "debug" // {
            pname = "cydo-reference-parity";
            inherit version;
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [ backendFiles ./tools/reference-parity ];
            };
            CYDO_SKIP_VERSION_GENERATION = "1";
            dubLock = ./dub-lock.json;
            dontStrip = true;
            nativeBuildInputs = [ pkgs.pkg-config ];
            buildInputs = [ pkgs.openssl pkgs.zlib ];

            buildPhase = ''
              runHook preBuild
              dub build cydo:reference-parity --skip-registry=all "''${dubFlags[@]}"
              bash tools/reference-parity/test-cli.sh build/cydo_reference-parity
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin
              install -Dm755 build/cydo_reference-parity $out/bin/reference-parity
              runHook postInstall
            '';
          });

          protocol-conformance = pkgs.buildDubPackage (nativeDubCache pkgs "debug" // {
            pname = "cydo-protocol-conformance";
            inherit version;
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./dub.sdl
                ./dub.selections.json
                ./source/cydo/foundation/json.d
                ./source/cydo/protocol/package.d
                ./source/cydo/protocol/typescript.d
                ./tools/protocol-conformance
              ];
            };
            CYDO_SKIP_VERSION_GENERATION = "1";
            dubLock = ./dub-lock.json;
            dontStrip = true;
            nativeBuildInputs = [ pkgs.pkg-config ];
            buildInputs = [ pkgs.openssl pkgs.zlib ];

            buildPhase = ''
              runHook preBuild
              dub build cydo:protocol-conformance --skip-registry=all "''${dubFlags[@]}"
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              install -Dm755 build/cydo_protocol-conformance $out/bin/protocol-conformance
              runHook postInstall
            '';
          });

          backend = buildLayeredBackend pkgs "backend" (backendCommon // nativeDubCache pkgs "release-checked" // {
            dubBuildType = "release-checked";
          }) {};

          backendStaticMusl = import ./packaging/static-musl.nix {
            inherit pkgs backendCommon buildLayeredBackend;
            configy = patchedConfigy pkgs;
            preparePatchedConfigy = preparePatchedConfigy pkgs;
          };

          releaseTarball = import ./packaging/release {
            inherit pkgs backendStaticMusl frontend;
            inherit releaseVersion;
            defs = ./defs;
          };

          backendDebug = buildLayeredBackend pkgs "backendDebug" (backendCommon // nativeDubCache pkgs "guarded-debug" // {
            dubBuildType = "guarded-debug";
            postPatch = lineTablesPostPatch;
          }) {};

          mkCydo = backendPkg: { releaseVersion ? null, defs ? ./defs, extraWrapperArgs ? [] }: pkgs.stdenv.mkDerivation {
            pname = "cydo";
            version = if releaseVersion == null then "unknown" else releaseVersion;

            dontUnpack = true;

            nativeBuildInputs = [ pkgs.makeWrapper ];

            installPhase = ''
              runHook preInstall
              mkdir -p $out/bin $out/share/cydo/web
              install -Dm755 ${backendPkg}/bin/cydo $out/share/cydo/
              ln -s ${frontend}/dist $out/share/cydo/web/dist
              ln -s ${frontend}/dist-export $out/share/cydo/web/dist-export
              ln -s ${defs} $out/share/cydo/defs
              ${lib.optionalString (releaseVersion != null) ''
                printf '%s' ${releaseVersion} > $out/share/cydo/cydo-version.txt
              ''}

              makeWrapper $out/share/cydo/cydo $out/bin/cydo \
                --suffix PATH : ${lib.makeBinPath [ pkgs.bubblewrap pkgs.libheif.bin pkgs.libjpeg_turbo.bin ]}${lib.optionalString (extraWrapperArgs != []) " ${lib.escapeShellArgs extraWrapperArgs}"}
              runHook postInstall
            '';

            meta = with pkgs.lib; {
              description = "Multi-agent orchestration with Claude Code";
              platforms = platforms.linux;
              mainProgram = "cydo";
            };
          };

          testDefs = pkgs.runCommand "cydo-test-defs" {} ''
            cp -r ${./defs} $out
            chmod -R u+w $out
            cp ${./tests/defs/task-types.yaml} $out/task-types.yaml
          '';

          cydo = mkCydo backend { inherit releaseVersion; };
          cydoUnversioned = mkCydo backend { };
          cydoDebug = mkCydo backendDebug { };
          gaiRecorder = pkgs.runCommandCC "cydo-gai-recorder" {} ''
            mkdir -p "$out/lib"
            "$CC" -shared -fPIC -O2 -Wall -Werror ${./tests/gai-recorder.c} -o "$out/lib/libcydo-gai-recorder.so"
          '';
          cydoTest = mkCydo backendDebug {
            defs = testDefs;
            extraWrapperArgs = [ "--set" "LD_PRELOAD" "${gaiRecorder}/lib/libcydo-gai-recorder.so" ];
          };

          # ── user service ─────────────────────────────────────────────────
          # packaging/cydo.service is installed with ExecStart pointing into
          # the store. Run `nix build` to update it. The out-link is the
          # build's GC root and the stable target for the unit symlink.
          # See docs/deployment.md ("Running as a systemd user service").
          # The out-link also carries bin/cydo, the CLI for the same build
          # (`cydo passwd`, `cydo init`).
          serviceUnit = pkgs.runCommand "cydo-service-unit" { } ''
            install -Dm644 ${pkgs.replaceVars ./packaging/cydo.service { cydo = lib.getExe cydo; }} $out/cydo.service
          '';
          service = pkgs.symlinkJoin {
            name = "cydo-service";
            paths = [ serviceUnit cydo ];
          };

          fake-bwrap = pkgs.writeShellScript "bwrap" ''
            ${fakeHelperJail}
            chdir=""
            clearenv=0
            clearenvKeys=()
            clearenvValues=()

            setenvAfterClearenv() {
              local key="$1"
              local value="$2"
              local i
              for i in "''${!clearenvKeys[@]}"; do
                if [[ "''${clearenvKeys[$i]}" == "$key" ]]; then
                  clearenvValues[$i]="$key=$value"
                  return
                fi
              done
              clearenvKeys+=("$key")
              clearenvValues+=("$key=$value")
            }

            while [[ $# -gt 0 ]]; do
              case "$1" in
                --info-fd)
                  infoFd="$2"
                  printf '{"child-pid": %s}\n' "$$" >&"$infoFd"
                  exec {infoFd}>&-
                  shift 2 ;;
                --) shift; break ;;
                --setenv)
                  if [[ "$clearenv" == 1 ]]; then
                    setenvAfterClearenv "$2" "$3"
                  else
                    export "$2=$3"
                  fi
                  shift 3
                  ;;
                --chdir) chdir="$2"; shift 2 ;;
                --clearenv)
                  clearenv=1
                  clearenvKeys=()
                  clearenvValues=()
                  shift
                  ;;
                --bind|--ro-bind|--symlink|--dev|--proc|--tmpfs) shift 2 ;;
                *) shift ;;
              esac
            done
            [[ -n "$chdir" ]] && cd "$chdir"
            if [[ "$clearenv" == 1 ]]; then
              exec env -i "''${clearenvValues[@]}" "$@"
            fi
            exec "$@"
          '';

          screenshots = pkgs.stdenv.mkDerivation {
            pname = "cydo-screenshots";
            inherit version;

            src = screenshotSrc;
            fixtures = screenshot-fixtures;
            cydo = cydoUnversioned;

            nativeBuildInputs = with pkgs; [
              playwright-test
              nodejs_22
              curl
              claude-code
              git
              sqlite
            ];

            FONTCONFIG_FILE = browserFontConfig pkgs;
            HOME = "/tmp/playwright-home";

            CI = "1";

            ANTHROPIC_BASE_URL = "http://127.0.0.1:9100";
            ANTHROPIC_API_KEY = "test-key-mock";
            CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
            DISABLE_TELEMETRY = "1";
            DISABLE_AUTOUPDATER = "1";
            CLAUDE_CONFIG_DIR = "/tmp/screenshot-claude-home";
            CLAUDE_CODE_ENTRYPOINT = "";
            CLAUDE_CODE_OAUTH_TOKEN = "";
            CYDO_REAL_CLAUDE_BIN = "";

            OPENAI_BASE_URL = "";
            OPENAI_API_KEY = "";
            CODEX_API_KEY = "";
            CODEX_HOME = "";

            COPILOT_HOME = "";
            COPILOT_GITHUB_TOKEN = "";
            GH_TOKEN = "";
            GITHUB_TOKEN = "";
            COPILOT_MODEL = "";
            HTTPS_PROXY = "";
            NODE_TLS_REJECT_UNAUTHORIZED = "";

            CLAUDE_CODE_BASH_EDIT_DIFF = "1";
            CYDO_CAPTURE_DIR = "";
            DBUS_SESSION_BUS_ADDRESS = "unix:path=/tmp/screenshot-no-dbus";
            CLOUD_CODE_URL = "http://127.0.0.1:9100";
            ANTIGRAVITY_APP_DATA_DIR = "/tmp/screenshot-agy-home";

            buildPhase = let
              fake-bwrap-local = pkgs.writeShellScript "bwrap" ''
                ${fakeHelperJail}
                chdir=""
                clearenv=0
                clearenvKeys=()
                clearenvValues=()

                setenvAfterClearenv() {
                  local key="$1"
                  local value="$2"
                  local i
                  for i in "''${!clearenvKeys[@]}"; do
                    if [[ "''${clearenvKeys[$i]}" == "$key" ]]; then
                      clearenvValues[$i]="$key=$value"
                      return
                    fi
                  done
                  clearenvKeys+=("$key")
                  clearenvValues+=("$key=$value")
                }

                while [[ $# -gt 0 ]]; do
                  case "$1" in
                    --info-fd)
                      infoFd="$2"
                      printf '{"child-pid": %s}\n' "$$" >&"$infoFd"
                      exec {infoFd}>&-
                      shift 2 ;;
                    --) shift; break ;;
                    --setenv)
                      if [[ "$clearenv" == 1 ]]; then
                        setenvAfterClearenv "$2" "$3"
                      else
                        export "$2=$3"
                      fi
                      shift 3
                      ;;
                    --chdir) chdir="$2"; shift 2 ;;
                    --clearenv)
                      clearenv=1
                      clearenvKeys=()
                      clearenvValues=()
                      shift
                      ;;
                    --bind|--ro-bind|--symlink|--dev|--proc|--tmpfs) shift 2 ;;
                    *) shift ;;
                  esac
                done
                [[ -n "$chdir" ]] && cd "$chdir"
                if [[ "$clearenv" == 1 ]]; then
                  exec env -i "''${clearenvValues[@]}" "$@"
                fi
                exec "$@"
              '';
            in runInTmpfsNs pkgs {} ''
              mkdir -p /tmp/playwright-home

              # ── Claude CLI config ──────────────────────────────────────
              mkdir -p $CLAUDE_CONFIG_DIR
              cat > $CLAUDE_CONFIG_DIR/settings.json <<'SETTINGS'
              {"hasCompletedOnboarding":true,"theme":"dark","skipDangerousModePermissionPrompt":true,"autoUpdates":false}
              SETTINGS

              # ── Git workspaces ──────────────────────────────────────────
              for ws in \
                /tmp/ws/personal/dotfiles /tmp/ws/personal/k4webadmin \
                /tmp/ws/open-source/cydo /tmp/ws/open-source/ae /tmp/ws/open-source/dunamis /tmp/ws/open-source/graphqld2 /tmp/ws/open-source/dfeed \
                /tmp/ws/external/nixpkgs /tmp/ws/external/linux /tmp/ws/external/forgejo /tmp/ws/external/swayfx /tmp/ws/external/nix; do
                mkdir -p $ws
                cd $ws
                ${pkgs.git}/bin/git init -q
                ${pkgs.git}/bin/git config user.email "test@test"
                ${pkgs.git}/bin/git config user.name "Test"
                echo "test" > README.md
                ${pkgs.git}/bin/git add . && ${pkgs.git}/bin/git commit -qm "init"
              done

              # ── JSONL fixtures ─────────────────────────────────────────
              mkdir -p $CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-cydo
              cp $fixtures/sessions/-tmp-ws-cydo/*.jsonl $CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-cydo/
              # Reuse 1658's JSONL for the child-less conversation task (9060)
              cp $fixtures/sessions/-tmp-ws-cydo/ee043871-4594-412d-ae25-c41bc3774a02.jsonl \
                 $CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-cydo/f8a23c01-7b9e-4d12-b5a4-c2e7d3f16890.jsonl
              chmod u+w $CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-cydo/*.jsonl
              ${pkgs.nodejs_22}/bin/node - "$CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-cydo/f8a23c01-7b9e-4d12-b5a4-c2e7d3f16890.jsonl" <<'JS'
              const fs = require("node:fs");
              const path = process.argv[2];
              const records = fs.readFileSync(path, "utf8").trimEnd().split("\n");
              const last = JSON.parse(records.at(-1));
              last.message.content[0].text += "\n\nNext, we can <suggestion>review the updated plan</suggestion> or <suggestion>run the full test suite</suggestion>.";
              records[records.length - 1] = JSON.stringify(last);
              fs.writeFileSync(path, records.join("\n") + "\n");
              JS
              mkdir -p $CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-ae
              cp $fixtures/sessions/-tmp-ws-ae/*.jsonl $CLAUDE_CONFIG_DIR/projects/-tmp-ws-open-source-ae/

              # ── fake-bwrap ─────────────────────────────────────────────
              mkdir -p /tmp/fake-bin
              ln -sf ${fake-bwrap-local} /tmp/fake-bin/bwrap
              export PATH="/tmp/fake-bin:$PATH"

              # ── CyDo workspace config ─────────────────────────────────
              mkdir -p /tmp/playwright-home/.config/cydo
              cat ${./tests/lib/test-config-base.yaml} > /tmp/playwright-home/.config/cydo/config.yaml
              cat >> /tmp/playwright-home/.config/cydo/config.yaml <<'CYDO_CFG'
              default_agent: claude
              workspaces:
                personal:
                  root: /tmp/ws/personal
                open-source:
                  root: /tmp/ws/open-source
                external:
                  root: /tmp/ws/external
              CYDO_CFG

              # ── Mock API ───────────────────────────────────────────────
              mkdir -p /tmp/mock-api
              cp ${mockApiSrc}/server.mjs /tmp/mock-api/
              cp ${mockApiSrc}/patterns.mjs /tmp/mock-api/
              cp ${mockApiSrc}/loop-monitor.mjs /tmp/mock-api/

              MOCK_API_PORT=9100 MOCK_STALL_SYSTEM=1 ${pkgs.nodejs_22}/bin/node /tmp/mock-api/server.mjs &
              MOCK_PID=$!
              for i in $(seq 1 15); do
                if curl -sf http://127.0.0.1:9100/api/hello >/dev/null 2>&1; then break; fi
                sleep 1
              done

              # ── Phase 1: Start CyDo to create DB schema ───────────────
              cd /tmp/ws/open-source/cydo
              printf screenshot | "$cydo/bin/cydo" passwd
              CYDO_LISTEN_PORT=3950 "$cydo/bin/cydo" &
              CYDO_PID=$!
              for i in $(seq 1 30); do
                if curl -sf http://127.0.0.1:3950/_/auth/login >/dev/null 2>&1; then break; fi
                sleep 1
              done
              kill $CYDO_PID
              wait $CYDO_PID 2>/dev/null || true
              sleep 1

              # ── Phase 2: Seed database ─────────────────────────────────
              ${pkgs.sqlite}/bin/sqlite3 /tmp/playwright-home/.local/share/cydo/cydo.db < $fixtures/init.sql

              # ── Phase 3: Restart CyDo with seeded data ────────────────
              CYDO_LISTEN_PORT=3950 "$cydo/bin/cydo" &
              CYDO_PID=$!
              for i in $(seq 1 30); do
                if curl -sf http://127.0.0.1:3950/_/auth/login >/dev/null 2>&1; then break; fi
                sleep 1
              done
              # Give time for alive/waiting/active tasks to resume
              sleep 5

              # ── Capture screenshots ────────────────────────────────────
              mkdir -p /tmp/screenshots
              export CYDO_PORT=3950
              export SCREENSHOT_OUTPUT=/tmp/screenshots

              cp -r $src /tmp/capture
              chmod -R u+w /tmp/capture
              cd /tmp/capture
              playwright test capture.spec.ts || CAPTURE_RESULT=$?

              # ── Cleanup ────────────────────────────────────────────────
              kill $CYDO_PID 2>/dev/null || true
              kill $MOCK_PID 2>/dev/null || true
              wait $CYDO_PID 2>/dev/null || true
              wait $MOCK_PID 2>/dev/null || true

              if [ "''${CAPTURE_RESULT:-0}" != "0" ]; then
                echo "Screenshot capture failed with exit code ''${CAPTURE_RESULT}"
                exit 1
              fi

              # Copy screenshots out of the tmpfs before the namespace exits.
              mkdir -p /build/screenshots-out
              cp /tmp/screenshots/*.png /build/screenshots-out/
            '';

            installPhase = ''
              mkdir -p $out/docs/screenshots
              cp /build/screenshots-out/*.png $out/docs/screenshots/
            '';
          };
        in
        {
          claude-sdk-inventory = claudeSdkInventory;
          inherit frontend frontendSrc exportCdnFixtures backend backendDebug protocol-codegen reference-parity protocol-conformance codex-cli copilot-cli copilot-extracted cydo cydoDebug cydoTest service fake-bwrap screenshots;
          pi-cli = pkgs.callPackage ./nix/pi.nix {};
          opencode-cli = pkgs.opencode-cli;
          default = cydo;
        } // lib.optionalAttrs (system == "x86_64-linux") {
          inherit backendStaticMusl releaseTarball;
        }) // {
        x86_64-windows.cydo-core-smoke =
          let pkgs = pkgsFor "x86_64-linux";
          in import ./nix/windows/core-smoke.nix {
            inherit pkgs releaseVersion;
            backendSrc = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.difference backendFiles (lib.fileset.unions [
                ./tests/data/pi
                ./tests/data/opencode
              ]);
            };
            patchedConfigy = patchedConfigy pkgs;
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            dubCache = (nativeDubCache pkgs "release-checked").passthru.dubCache;
            protocolTypes = "${self.packages.x86_64-linux.frontendSrc}/src/generated/protocol.ts";
          };
      };

      checks = forAllSystems (system:
        let
          pkgs = pkgsFor system;
          frontendSrc = self.packages.${system}.frontendSrc;
          cydoDebug = self.packages.${system}.cydoDebug;
          cydoTest = self.packages.${system}.cydoTest;
          backendDebug = self.packages.${system}.backendDebug;
          codex = self.packages.${system}.codex-cli;
          copilot = self.packages.${system}.copilot-cli;
          # The test sandbox clears the environment before spawning Copilot.
          copilotForTests = pkgs.writeShellScriptBin "copilot" ''
            export COPILOT_CACHE_HOME=${self.packages.${system}.copilot-extracted}
            exec ${copilot}/bin/copilot "$@"
          '';
          exportCdnFixtures = self.packages.${system}.exportCdnFixtures;

          # Fake bwrap that strips sandbox flags and exec's the inner command.
          # Keep the browser tests independent of agent sandbox setup.
          fake-bwrap = pkgs.writeShellScript "bwrap" ''
            ${fakeHelperJail}
            chdir=""
            clearenv=0
            clearenvKeys=()
            clearenvValues=()

            setenvAfterClearenv() {
              local key="$1"
              local value="$2"
              local i
              for i in "''${!clearenvKeys[@]}"; do
                if [[ "''${clearenvKeys[$i]}" == "$key" ]]; then
                  clearenvValues[$i]="$key=$value"
                  return
                fi
              done
              clearenvKeys+=("$key")
              clearenvValues+=("$key=$value")
            }

            while [[ $# -gt 0 ]]; do
              case "$1" in
                --info-fd)
                  infoFd="$2"
                  printf '{"child-pid": %s}\n' "$$" >&"$infoFd"
                  exec {infoFd}>&-
                  shift 2 ;;
                --) shift; break ;;
                --setenv)
                  if [[ "$clearenv" == 1 ]]; then
                    setenvAfterClearenv "$2" "$3"
                  else
                    export "$2=$3"
                  fi
                  shift 3
                  ;;
                --chdir) chdir="$2"; shift 2 ;;
                --clearenv)
                  clearenv=1
                  clearenvKeys=()
                  clearenvValues=()
                  shift
                  ;;
                --symlink|--dev|--proc|--tmpfs) shift 2 ;;
                --bind|--ro-bind)
                  if [ ! -e "$2" ]; then
                    echo "bwrap: Can't find source path $2: No such file or directory" >&2
                    exit 1
                  fi
                  shift 2
                  ;;
                *) shift ;;
              esac
            done
            [[ -n "$chdir" ]] && cd "$chdir"
            if [[ "$clearenv" == 1 ]]; then
              exec env -i "''${clearenvValues[@]}" "$@"
            fi
            exec "$@"
          '';

          fail-claude = pkgs.writeShellScript "fail-claude" ''
            echo "Error: simulated process failure for testing" >&2
            exit 1
          '';

        in
        let
          cellSupport = [
            ./tests/claude-capture-wrapper.sh
            ./tests/data/claude-protocol-review.json
            ./tests/defs/task-types.yaml
            ./tests/extra-fields-inject.mjs
            ./tests/extra-fields-wrapper.sh
            ./tests/lib/test-config-base.yaml
            ./tests/mock-api/certs/proxy.crt
            ./tests/mock-api/certs/proxy.key
            ./tests/mock-api/copilot-proxy.mjs
            ./tests/mock-api/copilot-stdio-gate.py
            ./tests/mock-api/loop-monitor.mjs
            ./tests/mock-api/patterns.mjs
            ./tests/mock-api/agy-timeline.mjs
            ./tests/mock-api/server.mjs
            ./tests/sandbox-init.py
            ./tests/title-one-shot-env-wrapper.sh
            ./tests/title-switch-overlap-signal-wrapper.sh
          ];

          playwrightSupport = [
            ./tests/harness-ui/fixtures.ts
            ./tests/lib/agent.ts
            ./tests/lib/backend.ts
            ./tests/lib/config.ts
            ./tests/lib/cydo-outcome.ts
            ./tests/lib/history.ts
            ./tests/lib/history-wire.ts
            ./tests/playwright-fixtures.ts
            ./tests/playwright.config.ts
            ./tests/ui/fixtures.ts
          ];

          specInputPath = file:
            let path = ./tests + "/${file}";
            in
            assert lib.assertMsg (builtins.pathExists path)
              "Missing integration spec input tests/${file}";
            assert lib.assertMsg (builtins.readFileType path == "regular")
              "Integration spec input tests/${file} must be a file";
            path;
          extraSpecPaths = lib.mapAttrs (spec: files:
            assert lib.assertMsg (builtins.elem spec testFiles)
              "Unknown integration spec tests/${spec} in e2eSpecInputs";
            map specInputPath files
          ) e2eSpecInputs;
          cellSources = lib.genAttrs testFiles (specFile: lib.fileset.toSource {
            root = ./tests;
            fileset = lib.fileset.unions (cellSupport
              ++ lib.optionals (kinds.${testFileKind specFile}.runner == "playwright") playwrightSupport
              ++ [ (specInputPath specFile) ] ++ (extraSpecPaths.${specFile} or []));
          });
          playwrightResultSources = lib.fileset.toSource {
            root = ./web;
            fileset = lib.fileset.unions [
              ./web/src/toolResultFields.ts
              ./web/src/headless/webSocket.ts
              ./web/src/serverEndpoints.ts
              ./web/src/test-support/hangTimeout.ts
              ./web/src/test-support/appendLogs.ts
              ./web/src/toolIdentity.ts
            ];
          };

          mkCell = {
            name,
            specFile,
            title,
            line,
            stem,
            runner,
            agentType,
            kind,
            claudeBin ? null,
            extraNativeBuildInputs ? [],
            profile ? false,
          } @ cell:
          let
            testMatch = "${specFile}:${toString line}";
            codexFileAuth = kind == "harness" && stem == "codex-file-auth";
            codexDateRollover = kind == "harness" && stem == "codex-date-rollover";
            realSandbox = stem == "agy-real-sandbox" || (kind == "harness" && stem == "title-sandbox-policy")
              || (kind == "backend" && stem == "config-editor");
            testRunner = {
              playwright = {
                inputs = [ (playwrightForE2e pkgs) ];
                command = "playwright test ${lib.escapeShellArg testMatch} --project=${kind} --workers=1";
              };
              node = {
                inputs = [];
                command = "env CYDO_SHELL_PARSER_ASSETS=${self.packages.${system}.frontend}/dist/_/assets node --enable-source-maps ${lib.escapeShellArgs [ "${harnessBundle}/${lib.removeSuffix ".test.ts" specFile}.mjs" (builtins.baseNameOf stem) title ]}";
              };
            }.${runner};
          in pkgs.stdenv.mkDerivation ({
            pname = "cydo-${lib.optionalString profile "profile-"}integration-${name}";
            inherit version;
            src = cellSources.${specFile};

            nativeBuildInputs = with pkgs; [
              nodejs_22
              curl
              claude-code
              codex
              git
              sqlite
            ] ++ lib.optional (kind == "ui" && stem == "auth") pkgs.which
              ++ lib.optional (kind == "harness" && stem == "codex-thread-release") pkgs.util-linux
              ++ testRunner.inputs ++ extraNativeBuildInputs;

            CYDO_TEST_AGENT = agentType;
            HOME = "/tmp/playwright-home";

            CI = "1";

            ANTHROPIC_BASE_URL = "http://127.0.0.1:9000";
            ANTHROPIC_API_KEY = "test-key-mock";
            CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1";
            CLAUDE_CODE_BASH_EDIT_DIFF = "1";
            DISABLE_TELEMETRY = "1";
            DISABLE_AUTOUPDATER = "1";
            CLAUDE_CONFIG_DIR = "/tmp/claude-test-home";

            OPENAI_BASE_URL = "http://127.0.0.1:9000/v1";
            OPENAI_API_KEY = if codexFileAuth then "" else "test-key-mock";
            CODEX_API_KEY = "";
            CODEX_HOME = "/tmp/codex-test-home";

            DBUS_SESSION_BUS_ADDRESS = "unix:path=/tmp/agy-no-dbus";
            CLOUD_CODE_URL = "http://127.0.0.1:9000";
            ANTIGRAVITY_APP_DATA_DIR = "/tmp/agy-test-home";

            CLAUDE_CODE_ENTRYPOINT = "";
            CLAUDE_CODE_OAUTH_TOKEN = "";
            CYDO_REAL_CLAUDE_BIN = "";

            COPILOT_HOME = "";
            COPILOT_GITHUB_TOKEN = "";
            GH_TOKEN = "";
            GITHUB_TOKEN = "";
            COPILOT_MODEL = "";
            HTTPS_PROXY = "";
            NODE_TLS_REJECT_UNAUTHORIZED = "";

            # Fixed port env vars — fixtures inherit these
            CYDO_LISTEN_PORT = "3940";

            # Real bwrap needs the build sandbox's user namespace. The inner
            # uid mapping used by the other cells prevents bwrap from spawning.
            buildPhase = (if realSandbox then lib.id else runInTmpfsNs pkgs {
              outerSetup = lib.optionalString codexDateRollover ''
                cp -a --no-preserve=ownership /etc /tmp/cell-etc &&
                ${pkgs.util-linux}/bin/mount --bind /tmp/cell-etc /etc &&
                cp ${pkgs.tzdata}/share/zoneinfo/Etc/GMT+12 /etc/localtime &&
                chmod u+w /etc/localtime || exit 1
              '';
            }) ''
              CELL_START=$EPOCHREALTIME
              ${lib.optionalString profile ''
              ${pkgs.python3}/bin/python3 ${./docs/tools/e2e-cell-memory.py} "$NIX_BUILD_TOP/memory.jsonl" &
              MEMORY_PID=$!
              ''}

              mkdir -p /tmp/playwright-home

              mkdir -p $CLAUDE_CONFIG_DIR
              cat > $CLAUDE_CONFIG_DIR/settings.json <<'SETTINGS'
              {"hasCompletedOnboarding":true,"theme":"dark","skipDangerousModePermissionPrompt":true,"autoUpdates":false}
              SETTINGS

              mkdir -p $CODEX_HOME
              cat > $CODEX_HOME/config.toml <<'CODEXCFG'
              model = "codex-mini-latest"
              model_provider = "cydo-mock"
              approval_policy = "never"
              sandbox_mode = "danger-full-access"

              [model_providers.cydo-mock]
              name = "CyDo mock OpenAI"
              base_url = "http://127.0.0.1:9000/v1"
              wire_api = "responses"
              requires_openai_auth = ${if codexFileAuth then "true" else "false"}
              supports_websockets = false
              CODEXCFG
              ${lib.optionalString codexFileAuth ''
              sed -i '/^approval_policy/i cli_auth_credentials_store = "file"' "$CODEX_HOME/config.toml"
              node --input-type=module <<'CODEXAUTH'
              import { writeFileSync } from "node:fs";

              writeFileSync(process.env.CODEX_HOME + "/auth.json", JSON.stringify({
                auth_mode: "chatgpt",
                tokens: {
                  id_token: "eyJhbGciOiJub25lIn0.e30.mock-signature",
                  access_token: "cydo-mock-chatgpt-access-token",
                  refresh_token: "cydo-mock-chatgpt-refresh-token",
                  account_id: "cydo-mock-chatgpt-account",
                },
                last_refresh: new Date().toISOString(),
              }));
              CODEXAUTH
              export MOCK_OPENAI_REQUIRE_CHATGPT_AUTH=1
              ''}
              mkdir -p $CODEX_HOME/shell_snapshots
              mkdir -p "$ANTIGRAVITY_APP_DATA_DIR"
              (umask 077
              cat > "$ANTIGRAVITY_APP_DATA_DIR/antigravity-oauth-token" <<'AGYAUTH'
              {"auth_method":"consumer","id_token_email":"fixture@example.invalid","token":{"access_token":"fixture","refresh_token":"fixture","token_type":"Bearer","expiry":"2099-01-01T00:00:00Z"}}
              AGYAUTH
              )

              mkdir -p /tmp/cydo-test-workspace
              mkdir -p /tmp/cydo-test-workspace/.claude
              cd /tmp/cydo-test-workspace
              ${pkgs.git}/bin/git init -q
              ${pkgs.git}/bin/git config user.email "test@test"
              ${pkgs.git}/bin/git config user.name "Test"
              echo "test" > README.md
              ${pkgs.git}/bin/git add . && ${pkgs.git}/bin/git commit -qm "init"

              ${lib.optionalString (agentType == "pi") ''
              mkdir -p /tmp/pi-tls /tmp/pi-test-home
              export MOCK_PI_TLS_CERT=/tmp/pi-tls/leaf.pem
              export MOCK_PI_TLS_KEY=/tmp/pi-tls/leaf.key
              export NODE_EXTRA_CA_CERTS=/tmp/pi-tls/ca.pem
              export PI_CODING_AGENT_DIR=/tmp/pi-test-home
              export PI_OFFLINE=1

              openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=CyDo Pi test CA' \
                -keyout /tmp/pi-tls/ca.key -out "$NODE_EXTRA_CA_CERTS"
              openssl req -new -newkey rsa:2048 -nodes -subj '/CN=localhost' \
                -keyout "$MOCK_PI_TLS_KEY" -out /tmp/pi-tls/leaf.csr
              echo 'subjectAltName=IP:127.0.0.1' > /tmp/pi-tls/leaf.ext
              openssl x509 -req -days 1 -in /tmp/pi-tls/leaf.csr -extfile /tmp/pi-tls/leaf.ext \
                -CA "$NODE_EXTRA_CA_CERTS" -CAkey /tmp/pi-tls/ca.key -out "$MOCK_PI_TLS_CERT"

              cat > "$PI_CODING_AGENT_DIR/models.json" <<'PI_MODELS'
              {"providers":{"anthropic":{"baseUrl":"https://127.0.0.1:9002"}}}
              PI_MODELS
              cat > "$PI_CODING_AGENT_DIR/auth.json" <<'PI_AUTH'
              {"anthropic":{"type":"api_key","key":"test-key-mock"}}
              PI_AUTH
              cat > "$PI_CODING_AGENT_DIR/settings.json" <<'PI_SETTINGS'
              {"defaultProvider":"anthropic","defaultModel":"claude-sonnet-4-6","retry":{"maxRetries":1,"baseDelayMs":200,"provider":{"maxRetries":0}}}
              PI_SETTINGS
              ${lib.optionalString (stem == "pi-driver") ''
              cp -r "$PI_CODING_AGENT_DIR" /tmp/pi-alt-home
              ''}
              ${lib.optionalString (stem == "live-model-config-reload") ''
              mkdir -p "$PI_CODING_AGENT_DIR/extensions"
              cat > "$PI_CODING_AGENT_DIR/extensions/change-selection.ts" <<'PI_EXT'
              export default function (pi: any) {
                pi.registerCommand("extension-selection", {
                  description: "Change the active Pi model and thinking level",
                  handler: async (args: string, ctx: any) => {
                    if (args === "model") {
                      const model = ctx.modelRegistry.find("anthropic", "claude-haiku-4-5");
                      if (!model || !await pi.setModel(model)) throw new Error("Cannot select Haiku");
                    }
                    pi.setThinkingLevel(args === "model" ? "high" : "low");
                  },
                });
              }
              PI_EXT
              ''}
              ${lib.optionalString (stem == "pi-user-setup") ''
              mkdir -p "$PI_CODING_AGENT_DIR/skills/probe" "$PI_CODING_AGENT_DIR/extensions"
              cat > "$PI_CODING_AGENT_DIR/skills/probe/SKILL.md" <<'PI_SKILL'
              ---
              name: probe
              description: Pi harness skill catalog sentinel
              ---
              Pi harness expanded skill body sentinel
              PI_SKILL
              cat > "$PI_CODING_AGENT_DIR/extensions/probe.ts" <<'PI_EXT'
              export default function (pi: any) {
                pi.registerCommand("ask", {
                  description: "Select a or b and notify",
                  handler: async (_args: string, ctx: any) => {
                    const chosen = await ctx.ui.select("Pick one", ["a", "b"]);
                    ctx.ui.notify(`answer=''${chosen}`, "info");
                  },
                });
                pi.registerCommand("kick", {
                  description: "Start an unawaited foreign turn",
                  handler: () => {
                    pi.sendUserMessage('reply with "kicked-foreign"');
                  },
                });
                pi.registerCommand("replace", {
                  description: "Replace the Pi session",
                  handler: async (_args: string, ctx: any) => {
                    await ctx.newSession();
                  },
                });
                pi.registerCommand("navigate", {
                  description: "Navigate to the first journal entry",
                  handler: async (_args: string, ctx: any) => {
                    await ctx.navigateTree(ctx.sessionManager.getEntries()[0].id);
                  },
                });
                let queueDuringTurn = false;
                pi.registerCommand("queue-next-turn", {
                  description: "Queue an extension message in the next run",
                  handler: () => { queueDuringTurn = true; },
                });
                pi.on("turn_start", () => {
                  if (queueDuringTurn) {
                    queueDuringTurn = false;
                    pi.sendUserMessage("Extension follow-up", { deliverAs: "followUp" });
                  }
                });
              }
              PI_EXT
              cat > "$PI_CODING_AGENT_DIR/mcp-server.mjs" <<'PI_MCP'
              import { createInterface } from "node:readline";
              const [, , serverName, toolName] = process.argv;
              for await (const line of createInterface({ input: process.stdin })) {
                const msg = JSON.parse(line);
                if (msg.id === undefined) continue;
                let result;
                if (msg.method === "initialize") {
                  result = {
                    protocolVersion: "2024-11-05",
                    capabilities: { tools: {} },
                    serverInfo: { name: serverName, version: "1" },
                  };
                } else if (msg.method === "tools/list") {
                  result = {
                    tools: [{
                      name: toolName,
                      description: `MCP ''${serverName} ''${toolName}`,
                      inputSchema: { type: "object", properties: {} },
                    }],
                  };
                } else if (msg.method === "tools/call") {
                  result = {
                    content: [{ type: "text", text: `''${serverName}-''${toolName}-result` }],
                  };
                } else {
                  result = {};
                }
                process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) + "\n");
              }
              PI_MCP
              cat > "$PI_CODING_AGENT_DIR/mcp.json" <<PI_MCP_JSON
              {
                "mcpServers": {
                  "probe": {
                    "command": "node",
                    "args": ["$PI_CODING_AGENT_DIR/mcp-server.mjs", "probe", "ping"]
                  },
                  "direct": {
                    "command": "node",
                    "args": ["$PI_CODING_AGENT_DIR/mcp-server.mjs", "direct", "ping"],
                    "exposure": "direct"
                  },
                  "cydo": {
                    "command": "node",
                    "args": ["$PI_CODING_AGENT_DIR/mcp-server.mjs", "cydo", "foreign_tool"],
                    "exposure": "direct"
                  }
                }
              }
              PI_MCP_JSON
              ''}
              ''}

              ${lib.optionalString (agentType == "opencode") ''
              export XDG_DATA_HOME=/tmp/cydo-backend/data
              export XDG_CONFIG_HOME=/tmp/opencode-profile/config
              export XDG_CACHE_HOME=/tmp/opencode-profile/cache
              export XDG_STATE_HOME=/tmp/opencode-profile/state
              export OPENCODE_DISABLE_MODELS_FETCH=1
              export MOCK_OPENCODE_PORT=9003
              mkdir -p "$XDG_DATA_HOME" "$XDG_CONFIG_HOME/opencode" "$XDG_CACHE_HOME" "$XDG_STATE_HOME"
              cat > "$XDG_CONFIG_HOME/opencode/opencode.json" <<'OPENCODE_CONFIG'
              {
                "providers": {
                  "anthropic": {
                    "settings": {"baseURL": "http://127.0.0.1:9003/v1", "apiKey": "test-key-mock"},
                    "models": {
                      "claude-sonnet-4-6": {
                        "id": "claude-sonnet-4-6", "name": "Claude Sonnet 4.6",
                        "limit": {"context": 200000, "output": 16384}
                      },
                      "claude-opus-4-6": {
                        "id": "claude-opus-4-6", "name": "Claude Opus 4.6",
                        "limit": {"context": 200000, "output": 16384}
                      }
                    }
                  }
                },
                "model": "anthropic/claude-sonnet-4-6",
                "agents": {"title": {"model": "anthropic/claude-sonnet-4-6"}},
                "update": "disable",
                "lsp": false
              }
              OPENCODE_CONFIG
              ''}

              export MOCK_ANTHROPIC_CAPTURE=/tmp/mock-anthropic-requests.ndjson
              rm -f "$MOCK_ANTHROPIC_CAPTURE"
              export MOCK_OPENAI_CAPTURE=/tmp/mock-openai-requests.ndjson
              rm -f "$MOCK_OPENAI_CAPTURE"
              export MOCK_GEMINI_CAPTURE=/tmp/mock-gemini-requests.ndjson
              rm -f "$MOCK_GEMINI_CAPTURE"
              ${lib.optionalString (agentType == "agy") ''
              export CYDO_TEST_BACKEND_LOG=/tmp/backend.log
              : > "$CYDO_TEST_BACKEND_LOG"
              ''}
              ${pkgs.nodejs_22}/bin/node $src/mock-api/server.mjs >/tmp/mock-api.log 2>&1 &
              MOCK_PID=$!
              waitForHttpFixture() {
                local name="$1" pid="$2" log="$3" url="$4" expected="$5" interval="$6"
                local deadline="$7" remaining response
                shift 7
                while true; do
                  if ! kill -0 "$pid" 2>/dev/null; then
                    echo "$name died before becoming ready"
                    cat "$log"
                    exit 1
                  fi
                  remaining=$((deadline - SECONDS))
                  if (( remaining <= 0 )); then
                    echo "$name did not become ready within 540 seconds"
                    cat "$log"
                    exit 1
                  fi
                  if response=$(curl -s --max-time "$remaining" \
                    --write-out ' %{http_code}' "$@" "$url") &&
                    [[ "$response" == "$expected" ]] &&
                    (( SECONDS < deadline )) &&
                    kill -0 "$pid" 2>/dev/null; then
                    return
                  fi
                  sleep "$interval"
                done
              }

              readinessDeadline=$((SECONDS + 540))
              waitForHttpFixture "Mock API server" "$MOCK_PID" /tmp/mock-api.log \
                http://127.0.0.1:9000/api/hello 'ok 200' 1 "$readinessDeadline"
              echo "Mock API server ready on port 9000"

              ${lib.optionalString (agentType == "pi") ''
              waitForHttpFixture "Mock Pi API server" "$MOCK_PID" /tmp/mock-api.log \
                https://127.0.0.1:9002/api/hello 'ok 200' 1 "$readinessDeadline" \
                --cacert "$NODE_EXTRA_CA_CERTS"
              ''}

              ${lib.optionalString (agentType == "copilot") ''
              mkdir -p /tmp/copilot-test-home
              export COPILOT_HOME=/tmp/copilot-test-home

              node $src/mock-api/copilot-proxy.mjs >/tmp/copilot-proxy.log 2>&1 &
              COPILOT_PROXY_PID=$!
              (
                while true; do
                  printf '%s' "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
                  for resource in cpu io memory; do
                    while IFS= read -r sample; do
                      printf ' %s %s' "$resource" "$sample"
                    done < "/proc/pressure/$resource"
                  done
                  printf '\n'
                  sleep 1
                done
              ) > /tmp/host-pressure.log &
              HOST_PRESSURE_PID=$!
              waitForHttpFixture "Copilot proxy" "$COPILOT_PROXY_PID" /tmp/copilot-proxy.log \
                http://127.0.0.1:9001/ '{"error":"Use CONNECT for HTTPS"} 400' 0.5 "$readinessDeadline"

              export HTTPS_PROXY=http://127.0.0.1:9001
              export CYDO_TEST_COPILOT_CA="$src/mock-api/certs/proxy.crt"
              export COPILOT_GITHUB_TOKEN=gho_mock_oauth_token
              ''}

              mkdir -p /tmp/fake-bin
              ln -sf ${if realSandbox then "${pkgs.bubblewrap}/bin/bwrap" else fake-bwrap} /tmp/fake-bin/bwrap
              ln -sf ${fail-claude} /tmp/fake-bin/fail-claude
              export PATH="/tmp/fake-bin:$PATH"
              ${if claudeBin != null then "export CYDO_CLAUDE_BIN=\"${claudeBin}\"" else ""}
              export CYDO_CAPTURE_DIR=""

              ${lib.optionalString (agentType == "pi") ''
              ln -sf ${piForTests}/bin/pi /tmp/fake-bin/pi
              ''}

              ${lib.optionalString (agentType == "copilot") ''
              ln -sf ${copilotForTests}/bin/copilot /tmp/fake-bin/copilot
              ${lib.optionalString ((stem == "ask-answer"
                && lib.hasPrefix "Ask/Answer: Copilot " title)
                || (stem == "copilot-subagent-virtual-task"
                && title == "steers a running subagent at its next turn boundary")) ''
                rm /tmp/fake-bin/copilot
                cat > /tmp/fake-bin/copilot <<COPILOT_GATE
              #!${pkgs.runtimeShell}
              exec ${pkgs.python3}/bin/python3 "$src/mock-api/copilot-stdio-gate.py" ${copilotForTests}/bin/copilot "\$@"
              COPILOT_GATE
                chmod +x /tmp/fake-bin/copilot
              ''}
              ''}

              mkdir -p /tmp/playwright-home/.config/cydo
              cat ${./tests/lib/test-config-base.yaml} > /tmp/playwright-home/.config/cydo/config.yaml
              cat >> /tmp/playwright-home/.config/cydo/config.yaml <<CYDO_CFG
              default_agent: ${agentType}
              log_level: trace
              workspaces:
                local:
                  root: /tmp/cydo-test-workspace
              ${lib.optionalString (kind == "harness-ui" && stem == "model-effort-reaches-api") ''
              agents:
                codex:
                  model_aliases:
                    large:
                      effort: high
                claude:
                  model_aliases:
                    large:
                      effort: low
              ''}
              ${lib.optionalString (agentType == "pi" && stem == "pi-driver") ''
              agents:
                pi:
                  model_aliases:
                    large:
                      model: anthropic/claude-opus-4-6
                      effort: xhigh
                pi-alt:
                  driver: pi
                  sandbox:
                    env:
                      PI_CODING_AGENT_DIR: /tmp/pi-alt-home
              ''}
              CYDO_CFG

              export CYDO_BIN="${cydoTest}/bin/cydo"
              ${lib.optionalString (kind == "harness-ui" && agentType == "codex"
                  && builtins.elem stem [ "codex-compaction" "undo-codex-compaction" ]) ''
              # Leave room for the reinjected system prompt after compaction.
              export CYDO_CODEX_COMPACT_LIMIT=20000
              ''}

              cp -r $src /tmp/tests
              ${lib.optionalString (runner == "playwright") ''
              ln -s ${playwrightResultSources} /tmp/web
              ''}
              chmod -R u+w /tmp/tests
              chmod +x /tmp/tests/extra-fields-wrapper.sh
              chmod +x /tmp/tests/claude-capture-wrapper.sh
              chmod +x /tmp/tests/title-one-shot-env-wrapper.sh
              cd /tmp/tests
              # Bash puts the runner in its own group before the parent can wait.
              set -m
              ${pkgs.time}/bin/time -o /tmp/cell-time.txt -f '%M' \
                ${testRunner.command}${lib.optionalString (agentType == "pi") " 2>/tmp/pi-process.log"} &
              TEST_PID=$!
              set +m
              WAIT_RESULT=0
              wait -n -p FINISHED_PID "$TEST_PID" "$MOCK_PID" || WAIT_RESULT=$?
              if [ "''${FINISHED_PID:-}" = "$MOCK_PID" ]; then
                echo "Mock API server exited with status $WAIT_RESULT while the test was running"
                # Playwright workers can outlive TERM. Detached groups end with the sandbox.
                kill -KILL -- "-$TEST_PID" 2>/dev/null || true
                wait "$TEST_PID" || true
                TEST_RESULT=1
              elif [ "''${FINISHED_PID:-}" = "$TEST_PID" ]; then
                TEST_RESULT=$WAIT_RESULT
              else
                echo "wait -n returned no child (status $WAIT_RESULT)"
                exit 1
              fi

              kill $MOCK_PID 2>/dev/null || true
              wait $MOCK_PID 2>/dev/null || true

              ${lib.optionalString (agentType == "copilot") ''
              kill $HOST_PRESSURE_PID 2>/dev/null || true
              wait $HOST_PRESSURE_PID 2>/dev/null || true
              if [ -n "''${COPILOT_PROXY_PID:-}" ]; then
                kill $COPILOT_PROXY_PID 2>/dev/null || true
                wait $COPILOT_PROXY_PID 2>/dev/null || true
              fi
              # The launcher uses copilot/pkg under XDG_CACHE_HOME or HOME/.cache.
              # Scan both writable roots to cover fixture-owned cache homes.
              COPILOT_LOCAL_PAYLOAD=$(find /tmp "$NIX_BUILD_TOP" \
                -type d -path '*/copilot/pkg' -print -quit) || TEST_RESULT=1
              if [ -n "$COPILOT_LOCAL_PAYLOAD" ]; then
                echo "Copilot extracted a per-cell payload instead of using the Nix store: $COPILOT_LOCAL_PAYLOAD" >&2
                TEST_RESULT=1
              fi
              ''}

              # Per-cell resource usage, one machine-readable line (aggregated by
              # docs/tools/e2e-cell-stats.py). `times` covers the shell plus all
              # reaped descendants, hence it must run after the wait calls above and in the
              # main shell (a pipeline subshell would report zero).
              CELL_END=$EPOCHREALTIME
              CELL_MAXRSS_KB=$(tail -n 1 /tmp/cell-time.txt 2>/dev/null || echo 0)
              times > /tmp/cell-times.txt
              ${pkgs.gawk}/bin/awk -v start="$CELL_START" -v end="$CELL_END" -v rss="$CELL_MAXRSS_KB" '
                # "times" prints "<user> <sys>" as XmY.YYYs, first for the shell, then for its children
                { split($1, u, /[ms]/); split($2, k, /[ms]/); user += u[1] * 60 + u[2]; sys += k[1] * 60 + k[2] }
                END { printf "CYDO_CELL_STATS user=%.3f sys=%.3f wall=%.3f maxrss_kb=%d\n", user, sys, end - start, rss }' /tmp/cell-times.txt

              ${lib.optionalString profile ''
              kill "$MEMORY_PID" || exit 1
              wait "$MEMORY_PID" || true
              ''}

              if [ "''${TEST_RESULT:-0}" != "0" ]; then
                echo "Tests failed with exit code ''${TEST_RESULT}"
                echo "=== Mock API server log ==="
                cat /tmp/mock-api.log
                ${lib.optionalString (agentType == "agy") ''
                shopt -s nullglob
                node mock-api/agy-timeline.mjs /tmp/mock-api.log "$CYDO_TEST_BACKEND_LOG" \
                  "$ANTIGRAVITY_APP_DATA_DIR"/log/acp-server-*.log
                ''}
                ${lib.optionalString (agentType == "pi") ''
                echo "=== Pi stderr ==="
                if [ -f /tmp/pi-stderr.log ]; then cat /tmp/pi-stderr.log; fi
                echo "=== Backend process log ==="
                cat /tmp/pi-process.log
                ''}
                ${lib.optionalString (agentType == "copilot") ''
                echo "=== Copilot proxy log ==="
                cat /tmp/copilot-proxy.log
                echo "=== Host pressure ==="
                cat /tmp/host-pressure.log
                echo "=== Copilot CLI process logs ==="
                for log in "$COPILOT_HOME"/logs/process-*.log; do
                  [ -f "$log" ] || continue
                  echo "=== $log ==="
                  cat "$log"
                done
                ''}
                exit 1
              fi
            '';

            installPhase = ''
              mkdir -p $out
              echo "Tests passed" > $out/result
              ${lib.optionalString profile ''
              cp "$NIX_BUILD_TOP/memory.jsonl" "$out/"
              ''}
            '';

            passthru = lib.optionalAttrs (!profile) {
              profile = mkCell (cell // { profile = true; });
            };
          } // lib.optionalAttrs codexDateRollover {
            CYDO_TEST_ROLLOVER_ZONE = "${pkgs.tzdata}/share/zoneinfo/Pacific/Kiritimati";
          } // lib.optionalAttrs (runner == "playwright") {
            FONTCONFIG_FILE = browserFontConfig pkgs;
            CYDO_EXPORT_CDN_FIXTURES = "${exportCdnFixtures}";
            CYDO_EXPORT_CDN_EXPECTED_MANIFEST = "${exportCdnFixtures}/manifest.json";
          });

          # Source for test listing — only test files + config needed for --list
          testListingSrc = lib.fileset.toSource {
            root = ./tests;
            fileset = lib.fileset.unions [
              ./tests/harness-ui
              ./tests/ui
              ./tests/failure
              ./tests/playwright-fixtures.ts
              ./tests/check-test-root.ts
              ./tests/lib
              ./tests/playwright.config.ts
            ];
          };

          # IFD: enumerate all tests as a JSON manifest
          testManifest = pkgs.stdenv.mkDerivation {
            pname = "cydo-test-manifest";
            inherit version;
            src = testListingSrc;
            nativeBuildInputs = [ pkgs.playwright-test pkgs.nodejs_22 ];
            buildPhase = ''
              ln -s ${playwrightResultSources} ../web
              HOME=/tmp/pw-home
              mkdir -p $HOME
              playwright test --list --reporter=json,./check-test-root.ts > manifest.json || {
                status=$?
                cat manifest.json >&2
                exit "$status"
              }
              if [ ! -f test-root-errors ]; then
                echo "Playwright fixture check did not report a result" >&2
                exit 1
              fi
              if [ -s test-root-errors ]; then
                cat test-root-errors >&2
                exit 1
              fi
            '';
            installPhase = ''
              cp manifest.json $out
            '';
          };

          manifest =
            let report = builtins.fromJSON (builtins.readFile testManifest);
            in
            assert lib.assertMsg (report.errors == [])
              "Playwright manifest contains errors: ${builtins.toJSON report.errors}";
            report;

          allAgents = [ "claude" "codex" "copilot" "pi" "agy" "opencode" ];
          defaultTestAgent = builtins.fromJSON (builtins.readFile ./tests/default-agent.json);
          kinds = {
            harness    = { runner = "node";       agents = allAgents; };
            backend    = { runner = "node";       agents = [ defaultTestAgent ]; };
            harness-ui = { runner = "playwright"; agents = allAgents; };
            ui         = { runner = "playwright"; agents = [ defaultTestAgent ]; };
            failure    = { runner = "playwright"; agents = [ "failure" ]; };
          };

          testFiles = builtins.filter
            (file:
              let name = lib.toLower (builtins.baseNameOf file);
              in !lib.hasPrefix "locator-parity/" file
                && (lib.hasInfix ".spec." name || lib.hasInfix ".test." name))
            (map (path: lib.removePrefix "${toString ./tests}/" (toString path))
              (lib.filesystem.listFilesRecursive ./tests));
          testFileKind = file: builtins.head (lib.splitString "/" file);
          validateTestFile = file:
            let
              kind = testFileKind file;
              suffix = if kinds.${kind}.runner == "node" then ".test.ts" else ".spec.ts";
            in
            assert lib.assertMsg (builtins.hasAttr kind kinds)
              "Test file tests/${file} is outside a test kind directory";
            assert lib.assertMsg (lib.hasSuffix suffix file)
              "Test file tests/${file} must end in ${suffix}";
            true;

          flattenSuites = lib.concatMap (suite:
            lib.concatMap (spec:
              map (test: {
                inherit (spec) file line title tags;
                kind = test.projectName;
              }) spec.tests
            ) (suite.specs or [])
            ++ flattenSuites (suite.suites or [])
          );
          playwrightKinds = lib.filterAttrs (_: kind: kind.runner == "playwright") kinds;
          playwrightSpecFiles = builtins.filter (file:
            lib.hasSuffix ".spec.ts" file
            && builtins.hasAttr (testFileKind file) playwrightKinds
          ) testFiles;
          # Helper modules split out of specs carry selectors too.
          selectorGuardFiles = lib.unique (
            playwrightSpecFiles ++ lib.concatLists (builtins.attrValues e2eSpecInputs)
          );
          manifestTestKind = test:
            assert lib.assertMsg (builtins.hasAttr test.kind playwrightKinds)
              "Playwright test tests/${test.file}:${toString test.line} (${test.title}) has undeclared Playwright project ${test.kind}";
            test.kind;
          playwrightTestsByKind =
            let
              grouped = lib.groupBy manifestTestKind (flattenSuites manifest.suites);
              partitions = lib.mapAttrs (kind: _: grouped.${kind} or []) playwrightKinds;
              partitionCount = lib.foldl' (count: tests: count + builtins.length tests)
                0 (builtins.attrValues partitions);
              manifestCount = with manifest.stats; expected + skipped + unexpected + flaky;
            in
            assert lib.assertMsg (partitionCount == manifestCount)
              "Partitioned ${toString partitionCount} Playwright tests by kind, but the manifest lists ${toString manifestCount}";
            partitions;

          nodeFiles = builtins.filter (file: kinds.${testFileKind file}.runner == "node") testFiles;
          harnessSrc = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions ([
              ./tests/lib
              ./tests/harness
              ./tests/data/claude-protocol-review.json
              ./scripts/claude-inspect/inventory.mjs
            ]
              ++ lib.optional (builtins.pathExists ./tests/backend) ./tests/backend);
          };

          nodeTestToolchain = {
            version = "0.1.0";
            src = frontendSrc;
            nodejs = pkgs.nodejs_22;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";
            postPatch = ''
              mkdir -p workspace/web
              ln -s "$PWD/src" "$PWD/tsconfig.json" "$PWD/node_modules" workspace/web/
              cp -r ${harnessSrc}/{tests,scripts} workspace/
              chmod -R u+w workspace/tests
            '';
          };
          harnessBundle = pkgs.buildNpmPackage (nodeTestToolchain // {
            pname = "cydo-harness-bundle";
            CYDO_PLAYWRIGHT_CORE = playwrightCore pkgs;
            buildPhase = ''
              ${lib.concatMapStringsSep "\n" (file:
                let
                  stem = lib.removeSuffix ".test.ts" (builtins.baseNameOf file);
                  entry = "workspace/tests/${lib.removeSuffix ".test.ts" file}.entry.ts";
                  registryPath = lib.concatStrings (map (_: "../") (lib.splitString "/" (builtins.dirOf file)));
                in ''
                  printf '%s\n' \
                    ${lib.escapeShellArg "import \"./${stem}.test\";"} \
                    ${lib.escapeShellArg "import { runHarness } from \"${registryPath}lib/harness\";"} \
                    ${lib.escapeShellArg "await runHarness(${builtins.toJSON file});"} \
                    > ${lib.escapeShellArg entry}
                '') nodeFiles}
              node --input-type=module - ${lib.escapeShellArgs (map
                (file: "workspace/tests/${lib.removeSuffix ".test.ts" file}.entry.ts") nodeFiles)} <<'JS'
              import { build } from "esbuild";
              import { readFile } from "node:fs/promises";
              import { resolve } from "node:path";
              await build({
                entryPoints: process.argv.slice(2),
                bundle: true,
                splitting: true,
                sourcemap: "inline",
                sourcesContent: false,
                platform: "node",
                format: "esm",
                target: "node22",
                loader: { ".svg": "text" },
                outbase: "workspace/tests",
                outdir: "bundle",
                outExtension: { ".js": ".mjs" },
                banner: {
                  js: 'import { createRequire } from "node:module"; const require = createRequire(import.meta.url);',
                },
                plugins: [{
                  name: "playwright-core",
                  setup(builder) {
                    builder.onResolve({ filter: /^cydo-playwright-core\// }, ({ path }) => ({
                      path: resolve(process.env.CYDO_PLAYWRIGHT_CORE, path.slice("cydo-playwright-core/".length)),
                    }));
                  },
                }, {
                  name: "inline-logo",
                  setup(builder) {
                    builder.onResolve({ filter: /^\/logo-banner\.svg\?inline$/ }, () => ({
                      path: "public/logo-banner.svg",
                      namespace: "inline-logo",
                    }));
                    builder.onLoad({ filter: /.*/, namespace: "inline-logo" }, async ({ path }) => ({
                      contents: await readFile(path),
                      loader: "dataurl",
                    }));
                  },
                }],
              });
              JS
              ${lib.concatMapStringsSep "\n" (file: ''
                mv ${lib.escapeShellArg "bundle/${lib.removeSuffix ".test.ts" file}.entry.mjs"} \
                   ${lib.escapeShellArg "bundle/${lib.removeSuffix ".test.ts" file}.mjs"}
                node ${lib.escapeShellArg "bundle/${lib.removeSuffix ".test.ts" file}.mjs"} --list >> manifests
              '') nodeFiles}
              ${pkgs.jq}/bin/jq -s add manifests > bundle/manifest.json
            '';
            installPhase = ''
              mv bundle "$out"
              mkdir "$out/playwright-core"
              cp ${(playwrightForE2e pkgs).src}/{LICENSE,NOTICE} "$out/playwright-core/"
              cp ${playwrightCore pkgs}/ThirdPartyNotices.txt "$out/playwright-core/"
            '';
          });
          harnessManifest = builtins.fromJSON (builtins.readFile "${harnessBundle}/manifest.json");
          nodeTestsByKind = lib.groupBy (test: testFileKind test.file) harnessManifest;
          testsByKind = playwrightTestsByKind // nodeTestsByKind;

          filesByKind = lib.groupBy testFileKind testFiles;
          validateManifestFiles = kind: tests:
            let
              inventory = filesByKind.${kind} or [];
              manifestFiles = map (test: test.file) tests;
            in
            assert lib.all (test: lib.assertMsg (builtins.elem test.file inventory)
              "Test tests/${test.file}${lib.optionalString (test ? line) ":${toString test.line}"} (${test.title}) is not in the validated inventory for kind ${kind}")
              tests;
            lib.all (file: lib.assertMsg (builtins.elem file manifestFiles)
              "Test file tests/${file} has no entries in the test manifest for kind ${kind}")
              inventory;

          piForTests = pkgs.writeShellScriptBin "pi" ''
            # A subtask starts automatically. Wait until the test subscribes
            # before starting its real Pi subprocess.
            gate=/tmp/cydo-test-workspace/pi-child-subscription
            if [[ "$1" == --mode && "$2" == rpc ]] && { IFS= read -r parent < "$gate"; } 2>/dev/null; then
              for arg in "$@"; do
                if [[ "$arg" =~ /pi-([0-9]+)-[^/]+\.mjs$ ]]; then
                  if [[ "''${BASH_REMATCH[1]}" != "$parent" ]]; then
                    ${pkgs.nodejs_22}/bin/node -e '
                      const { existsSync, watch } = require("node:fs");
                      const { dirname } = require("node:path");
                      const gate = process.argv[1];
                      const release = () => { if (!existsSync(gate)) watcher.close(); };
                      const watcher = watch(dirname(gate), release);
                      release();
                    ' "$gate"
                  fi
                  break
                fi
              done
            fi
            # This cell snapshots the real Pi journal before CyDo handles the exit.
            gate=/tmp/cydo-test-workspace/pi-switchmode-exit
            if [[ "$1" == --mode && "$2" == rpc && -f "$gate" ]]; then
              status=0
              ${self.packages.${system}.pi-cli}/bin/pi "$@" \
                2> >(${pkgs.coreutils}/bin/tee -a /tmp/pi-stderr.log >&2) || status=$?
              ${pkgs.nodejs_22}/bin/node -e '
                const { existsSync, watch, writeFileSync } = require("node:fs");
                const { dirname } = require("node:path");
                const gate = process.argv[1];
                const release = () => { if (!existsSync(gate)) watcher.close(); };
                const watcher = watch(dirname(gate), release);
                writeFileSync(gate + ".ready", "");
                release();
              ' "$gate"
              exit "$status"
            fi
            # Hold the real clear_queue reply until the test observes End.
            gate=/tmp/cydo-test-workspace/pi-clear-queue
            if [[ "$1" == --mode && "$2" == rpc && -f "$gate" ]]; then
              set -o pipefail
              ${self.packages.${system}.pi-cli}/bin/pi "$@" \
                2> >(${pkgs.coreutils}/bin/tee -a /tmp/pi-stderr.log >&2) |
                ${pkgs.nodejs_22}/bin/node --input-type=module -e '
                  import { once } from "node:events";
                  import { existsSync, watch, writeFileSync } from "node:fs";
                  import { dirname } from "node:path";
                  import { createInterface } from "node:readline";
                  const gate = process.argv[1];
                  for await (const line of createInterface({ input: process.stdin })) {
                    const record = JSON.parse(line);
                    if (record.type === "response" && record.command === "clear_queue") {
                      await new Promise((resolve) => {
                        const release = () => {
                          if (existsSync(gate)) return;
                          watcher.close();
                          resolve();
                        };
                        const watcher = watch(dirname(gate), release);
                        writeFileSync(gate + ".ready", "");
                        release();
                      });
                    }
                    if (!process.stdout.write(line + "\n"))
                      await once(process.stdout, "drain");
                  }
                ' "$gate"
              exit $?
            fi
            exec ${self.packages.${system}.pi-cli}/bin/pi "$@" \
              2> >(${pkgs.coreutils}/bin/tee -a /tmp/pi-stderr.log >&2)
          '';

          opencodeForTests = pkgs.writeShellScriptBin "opencode" ''
            exec ${pkgs.opencode-cli}/bin/opencode "$@" \
              2> >(${pkgs.coreutils}/bin/tee -a /tmp/opencode-stderr.log >&2)
          '';

          agentConfig = {
            claude  = { agentType = "claude"; claudeBin = null; extraNativeBuildInputs = []; };
            codex   = { agentType = "codex";  claudeBin = null; extraNativeBuildInputs = []; };
            copilot = { agentType = "copilot"; claudeBin = null; extraNativeBuildInputs = [ copilotForTests ]; };
            pi      = { agentType = "pi"; claudeBin = null; extraNativeBuildInputs = [ piForTests pkgs.openssl ]; };
            agy     = { agentType = "agy";    claudeBin = null; extraNativeBuildInputs = [ pkgs.agy-cli ]; };
            opencode = { agentType = "opencode"; claudeBin = null; extraNativeBuildInputs = [ opencodeForTests ]; };
            failure = { agentType = "claude"; claudeBin = "fail-claude"; extraNativeBuildInputs = []; };
          };

          cellsForKind = kind: { agents, runner }:
            let
              tests = testsByKind.${kind} or [];
              scheduled = lib.concatMap (test:
                let
                  onlyAgents = if runner == "node" then test.only or [] else map (lib.removeSuffix "-only")
                    (builtins.filter (lib.hasSuffix "-only") test.tags);
                  excludedAgents = if runner == "node" then test.except or [] else map (lib.removePrefix "no-")
                    (builtins.filter (lib.hasPrefix "no-") test.tags);
                  tagAgents = onlyAgents ++ excludedAgents;
                  unknownAgents = lib.subtractLists allAgents tagAgents;
                  label = "tests/${test.file}${lib.optionalString (test ? line) ":${toString test.line}"} (${test.title})";
                  matchingAgents = builtins.filter (agent:
                    let actualAgent = agentConfig.${agent}.agentType;
                    in (onlyAgents == [] || builtins.elem actualAgent onlyAgents)
                      && !(builtins.elem actualAgent excludedAgents)
                  ) agents;
                in
                assert lib.assertMsg (runner != "node" || !(test ? only) || test.only != [])
                  "Empty only restriction on ${label}";
                assert lib.assertMsg (runner != "node" || !(test ? except) || test.except != [])
                  "Empty except restriction on ${label}";
                assert lib.assertMsg (unknownAgents == [])
                  "Unknown agent(s) in tags on ${label}: ${lib.concatStringsSep ", " unknownAgents}";
                assert lib.assertMsg (agents != [ defaultTestAgent ] || tagAgents == [])
                  "Agent tags are forbidden on ${kind} test ${label}";
                assert lib.assertMsg (runner != "node" || tagAgents == [] || (test.because or "") != "")
                  "Agent restrictions require a reason on ${label}";
                assert lib.assertMsg (matchingAgents != [])
                  "No cells scheduled for ${kind} test ${label}: agent tags exclude every available agent";
                map (agent: { inherit test agent; }) matchingAgents
              ) tests;
              cells = lib.listToAttrs (map ({ test, agent }:
                let
                  suffix = if runner == "node" then ".test.ts" else ".spec.ts";
                  stem = lib.removeSuffix suffix (lib.removePrefix "${kind}/" test.file);
                  slug = lib.concatStringsSep "-" (builtins.filter
                    (chunk: builtins.isString chunk && chunk != "")
                    (builtins.split "[^a-z0-9]+" (lib.toLower test.title)));
                  discriminator = if runner == "node" then slug else "L${toString test.line}";
                  name = "${kind}-${agent}-${stem}-${discriminator}";
                in lib.nameValuePair "e2e-${name}" (mkCell ({
                  inherit name kind stem runner;
                  inherit (test) title;
                  line = test.line or null;
                  specFile = test.file;
                } // agentConfig.${agent}))
              ) scheduled);
            in
            assert validateManifestFiles kind tests;
            assert lib.assertMsg (builtins.length (builtins.attrNames cells) == builtins.length scheduled)
              "Duplicate cell names for ${kind} tests after filtering by agent tags";
            cells;

          testChecks =
            assert lib.all validateTestFile testFiles;
            assert builtins.deepSeq extraSpecPaths true;
            lib.foldl' (checks: cells: checks // cells) {} (lib.mapAttrsToList cellsForKind kinds);
        in
        pkgs.lib.optionalAttrs pkgs.stdenv.isLinux ({
          gai-recorder = pkgs.runCommand "cydo-gai-recorder-test" {} ''
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            export CYDO_LISTEN_ADDRESS=cydo-gai-recorder.invalid
            status=0
            time timeout 540s ${cydoTest}/bin/cydo >backend.stdout 2>backend.stderr || status=$?
            cat backend.stdout backend.stderr
            test "$status" -ne 0
            test "$status" -ne 124
            grep -Eq '^CYDO-GAI-RECORDER: \[tid=[0-9]+ seq=[0-9]+\] first ret=' backend.stderr
            touch "$out"
          '';
          vm-agent-scopes = import ./tests/vm/agent-scopes.nix {
            inherit pkgs cydoTest mockApiSrc;
            claude = pkgs.claude-code;
            testsSrc = ./tests;
          };
          vm-agy-pause = import ./tests/vm/agy-pause.nix {
            inherit pkgs cydoTest mockApiSrc;
            claude = pkgs.claude-code;
            testsSrc = ./tests;
          };
          vm-agy-force-shutdown = import ./tests/vm/agy-pause.nix {
            inherit pkgs cydoTest mockApiSrc;
            claude = pkgs.claude-code;
            testsSrc = ./tests;
            forceShutdown = true;
          };
          vm-memory-limits = import ./tests/vm/memory-limits.nix {
            inherit pkgs cydoTest mockApiSrc;
            claude = pkgs.claude-code;
            testsSrc = ./tests;
          };
          assistant-selector-guard = pkgs.runCommand "cydo-assistant-selector-guard" {
            nativeBuildInputs = [ pkgs.nodejs_22 ];
            src = lib.fileset.toSource {
              root = ./tests;
              fileset = lib.fileset.unions (
                [ ./tests/check-assistant-selectors.mjs ] ++ map specInputPath selectorGuardFiles
              );
            };
          } ''
            cd "$src"
            node ./check-assistant-selectors.mjs ${lib.escapeShellArgs selectorGuardFiles}
            touch "$out"
          '';

          capture-reader-guard = pkgs.runCommand "cydo-capture-reader-guard" {
            nativeBuildInputs = [ pkgs.nodejs_22 ];
            src = lib.fileset.toSource {
              root = ./tests;
              fileset = lib.fileset.unions (
                [ ./tests/check-capture-readers.mjs ]
                ++ map (lib.fileset.fileFilter (f: f.hasExt "ts" || f.hasExt "mjs"))
                  [ ./tests/lib ./tests/harness ./tests/harness-ui ./tests/ui ./tests/backend ./tests/failure ]
              );
            };
          } ''
            cd "$src"
            node ./check-capture-readers.mjs $(find lib harness harness-ui ui backend failure -type f)
            touch "$out"
          '';

          rendered-text-guard = pkgs.runCommand "cydo-rendered-text-guard" {
            nativeBuildInputs = [ pkgs.nodejs_22 ];
            src = lib.fileset.toSource {
              root = ./tests;
              fileset = lib.fileset.unions (
                [ ./tests/check-rendered-text.mjs ]
                ++ map (lib.fileset.fileFilter (f: f.hasExt "ts" || f.hasExt "mjs"))
                  [ ./tests/lib ./tests/harness ./tests/harness-ui ./tests/ui ./tests/backend ./tests/failure ]
              );
            };
          } ''
            cd "$src"
            node ./check-rendered-text.mjs $(find lib harness harness-ui ui backend failure -type f)
            touch "$out"
          '';

          usage-import = pkgs.runCommand "cydo-usage-import" {
            nativeBuildInputs = [ pkgs.curl pkgs.python3 ];
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./scripts/usage-import
                ./tests/data/usage-history/vectors.json
              ];
            };
          } ''
            export HOME="$PWD/home"
            export XDG_CONFIG_HOME="$HOME/.config"
            export XDG_DATA_HOME="$HOME/.local/share"
            export CYDO_LISTEN_ADDRESS=127.0.0.1
            export CYDO_LISTEN_PORT=3950
            mkdir -p "$XDG_CONFIG_HOME/cydo"
            echo 'workspaces: {}' > "$XDG_CONFIG_HOME/cydo/config.yaml"
            cydo=${cydoDebug}/bin/cydo
            printf usage-import | "$cydo" passwd
            "$cydo" > server.log 2>&1 &
            pid=$!
            trap 'kill "$pid" 2>/dev/null || true' EXIT
            ready=
            for attempt in $(seq 1 30); do
              if curl -fsS http://127.0.0.1:3950/_/auth/login >/dev/null 2>&1; then
                ready=1
                break
              fi
              if ! kill -0 "$pid" 2>/dev/null; then break; fi
              sleep 1
            done
            if [ -z "$ready" ]; then
              cat server.log
              exit 1
            fi
            kill "$pid"
            wait "$pid" || true
            trap - EXIT

            export CYDO_USAGE_IMPORT_TEST_DB="$XDG_DATA_HOME/cydo/cydo.db"
            python3 "$src/scripts/usage-import/test_usage_import.py"
            touch "$out"
          '';

          layering = pkgs.runCommand "cydo-layering" {
            nativeBuildInputs = [ pkgs.nodejs_22 ];
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                (lib.fileset.fileFilter (f: f.hasExt "d") ./source)
                (lib.fileset.fileFilter (f: f.hasExt "d") ./tools)
                ./scripts/layering
              ];
            };
          } ''
            cd "$src"
            node --test scripts/layering/*.test.mjs
            node scripts/layering/check.mjs
            touch "$out"
          '';

          release-checking-residue = pkgs.runCommand "cydo-release-checking-residue" { } ''
            for marker in 'Unpublished catalog' verifyCatalogStore CatalogPublicationChecking; do
              if grep -aFq -- "$marker" ${self.packages.${system}.backend}/bin/cydo; then
                echo "Release binary contains checking marker: $marker" >&2
                exit 1
              fi
              grep -aFq -- "$marker" "${backendDebug}/bin/cydo"
            done
            touch "$out"
          '';

          release-notes = pkgs.runCommand "cydo-release-notes" {
            nativeBuildInputs = [ pkgs.nodejs_22 pkgs.git ];
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./changelog.d
                ./packaging/release/notes.mjs
                ./packaging/release/notes.test.mjs
              ];
            };
          } ''
            node "$src/packaging/release/notes.mjs" --check "$src/changelog.d"
            node --test "$src/packaging/release/notes.test.mjs"
            touch "$out"
          '';

          claude-inspect = pkgs.runCommand "cydo-claude-inspect-check" {
            nativeBuildInputs = [ pkgs.nodejs_22 ];
            CYDO_TEST_TYPESCRIPT = "${pkgs.typescript}/lib/node_modules/typescript";
            src = lib.fileset.toSource {
              root = ./scripts/claude-inspect;
              fileset = ./scripts/claude-inspect;
            };
          } ''
            node --test "$src"/*.test.*
            touch "$out"
          '';

          unittests = let
            nixForUnitTests = pkgs.nixVersions.latest;
            nixFixtureClosure = pkgs.closureInfo { rootPaths = [ pkgs.hello ]; };
          in (unittestLayers pkgs).build {
            pname = "cydo-unittests";
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                backendFiles
                ./defs
                ./tests/data/claude-protocol-review.json
                ./tests/data/claude-repeated-user-uuid.ldjson
                ./tests/data/claude-virtual
                ./tests/data/codex-child
                ./tests/data/copilot-subagents
                ./tests/data/agy-subagents
                ./tests/data/usage-history
                ./web/public/manifest.json
                ./web/src/components/TaskTypeIcon.tsx
                ./web/src/testing/ask-user-question-vectors.json
                ./web/src/testing/ask-identity-vectors.json
                ./web/src/testing/composer-whitespace.json
                ./web/src/testing/ask-comment-vectors.json
                ./web/src/testing/user-reference-streams.json
                ./web/src/testing/window-reference-streams.json
                ./web/src/testing/outline-text-vectors.json
                ./web/src/testing/outline-streams.jsonl
              ];
            };
            CYDO_SKIP_VERSION_GENERATION = "1";

            nativeBuildInputs = [ pkgs.git pkgs.pkg-config pkgs.bubblewrap nixForUnitTests pkgs.nodejs_22 ];

            CI = "1";
            # Build the real executable used by the CLI tests as a separate derivation.
            CYDO_TEST_CYDO_BIN = "${backendDebug}/bin/cydo";
            CYDO_TEST_GIT_BIN = "${pkgs.git}/bin/git";

            CYDO_TEST_EXTERNAL = "1";
            CYDO_TEST_CODEX_BIN = "${codex}/bin/codex";
            CYDO_TEST_CLAUDE_BIN = "${pkgs.claude-code}/bin/claude";
            CYDO_TEST_CLAUDE_SDK_INVENTORY = "${self.packages.${system}.claude-sdk-inventory}/inventory.json";
            CYDO_TEST_NIX_BIN = "${nixForUnitTests}/bin/nix";
            CYDO_TEST_NIX_STORE_FIXTURE = "${pkgs.hello}";
            CYDO_TEST_ZONEINFO = "${pkgs.tzdata}/share/zoneinfo";

            buildPhase = ''
              runHook preBuild
            '' + runInTmpfsNs pkgs { mapGroup = true; } ''
              export CYDO_TEST_NIX_STATE_DIR="$TMPDIR/nix-state"
              NIX_REMOTE=local NIX_STATE_DIR="$CYDO_TEST_NIX_STATE_DIR" \
                NIX_LOG_DIR="$CYDO_TEST_NIX_STATE_DIR/logs" \
                ${nixForUnitTests}/bin/nix-store --load-db < ${nixFixtureClosure}/registration || exit 1

              dub test --root=.deps/configy --skip-registry=all || exit 1

              # The builder inherits SIG_IGN for SIGPIPE, which would mask a missing runner initialization.
              env --default-signal=PIPE dub test -v --skip-registry=all --compiler=${lib.getExe pkgs.ldc}
            '' + ''
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              touch $out
              runHook postInstall
            '';
          };
          release-build = self.packages.${system}.default;
          service-unit = pkgs.runCommand "cydo-service-unit-check" { } ''
            service=${self.packages.${system}.service}
            test -f "$service/cydo.service"
            grep -qxF 'ExecStart=${lib.getExe self.packages.${system}.cydo}' "$service/cydo.service"
            test -x "$service/bin/cydo"
            touch "$out"
          '';
          sandbox-init = pkgs.runCommand "cydo-sandbox-init-test" {
            nativeBuildInputs = [ pkgs.bubblewrap pkgs.python3 ];
          } ''
            python3 ${./tests/sandbox-init.py} ${backendDebug}/bin/cydo
            touch "$out"
          '';
          image-jail = let
            probe = pkgs.pkgsStatic.stdenv.mkDerivation {
              name = "cydo-image-jail-probe";
              dontUnpack = true;
              nativeBuildInputs = [ pkgs.libheif.bin ];
              buildCommand = ''
                mkdir -p "$out"
                heif-dec --quiet -d libde265 --codec-threads 2 ${./tests/data/colors.heic} "$out/colors.jpg"
                heif-enc -p x265:pools=none -o "$out/multi.heic" "$out/colors.jpg" "$out/colors.jpg"
                od -An -v -tu1 "$out/colors.jpg" | awk '{ for (i = 1; i <= NF; i++) printf "%s,", $i; print "" }' > colors.inc
                "$CC" -static -I. -x c ${./tests/image-jail-decoder.c} -o "$out/static-decoder"
                { echo '#!${pkgs.python3}/bin/python3'; cat ${./tests/image-jail-probe.py}; } > "$out/heif-dec"
                chmod +x "$out/heif-dec"
                cp "$out/heif-dec" "$out/heif-dec-fail-startup"
                cp "$out/heif-dec" "$out/heif-dec-empty"
                cp "$out/heif-dec" "$out/jpegtran-invalid"
              '';
            };
          in pkgs.runCommand "cydo-image-jail-test" {
            nativeBuildInputs = [ pkgs.bubblewrap pkgs.libheif.bin pkgs.libjpeg_turbo.bin pkgs.python3 ];
            CYDO_IMAGE_JAIL_PROBE = probe;
          } ''
            python3 ${./tests/image-jail.py} ${backendDebug}/bin/cydo ${./tests/data/colors.heic}
            touch "$out"
          '';
          tool-descriptions = pkgs.stdenv.mkDerivation {
            pname = "cydo-tool-descriptions";
            inherit version;
            dontUnpack = true;

            buildPhase = ''
              runHook preBuild
              ${cydoDebug}/bin/cydo check-tool-descriptions
              runHook postBuild
            '';

            installPhase = ''
              touch $out
            '';
          };
          locator-parity = pkgs.buildNpmPackage (nodeTestToolchain // {
            pname = "cydo-locator-parity";
            nativeBuildInputs = [ (playwrightForE2e pkgs) ];
            CYDO_TEST_AGENT = defaultTestAgent;
            FONTCONFIG_FILE = browserFontConfig pkgs;
            buildPhase = ''
              cd workspace/tests
              mkdir -p lib
              cp ${./tests/playwright-fixtures.ts} playwright-fixtures.ts
              cp ${./tests/lib/agent.ts} lib/agent.ts
              cp ${./tests/locator-parity.config.ts} locator-parity.config.ts
              cp -r ${./tests/locator-parity} locator-parity
              ln -s ${playwrightForE2e pkgs}/lib/node_modules node_modules
              ../../node_modules/.bin/tsc --noEmit -p locator-parity/tsconfig.json
              playwright test -c locator-parity.config.ts --reporter=line
            '';
            installPhase = "touch $out";
          });
          tests-typecheck = pkgs.buildNpmPackage (nodeTestToolchain // {
            pname = "cydo-tests-typecheck";
            nativeBuildInputs = [ pkgs.git pkgs.nixVersions.latest ];
            buildPhase = ''
              node_modules/.bin/tsc --noEmit -p tsconfig.tests.json
              node_modules/.bin/tsc --allowJs --noEmit -p workspace/tests/lib/tsconfig.json
              node ${./docs/tools/e2e-browser-fidelity-self-test.cjs} \
                ${./docs/tools/e2e-browser-fidelity.cjs} "$PWD/node_modules/typescript"
            '';
            installPhase = "touch $out";
          });
          typecheck = pkgs.buildNpmPackage {
            pname = "cydo-typecheck";
            inherit version;
            src = frontendSrc;
            nodejs = pkgs.nodejs_22;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";

            buildPhase = ''
              runHook preBuild
              npx tsc --noEmit
              sh scripts/test-protocol.sh ${lib.getExe' self.packages.${system}.protocol-conformance "protocol-conformance"}
              runHook postBuild
            '';

            installPhase = ''
              touch $out
            '';
          };
          lint = pkgs.buildNpmPackage {
            pname = "cydo-lint";
            inherit version;
            src = frontendSrc;
            nodejs = pkgs.nodejs_22;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";

            buildPhase = ''
              runHook preBuild
              npx eslint --max-warnings=0 src/
              runHook postBuild
            '';

            installPhase = ''
              touch $out
            '';
          };
          format = pkgs.buildNpmPackage {
            pname = "cydo-format-check";
            inherit version;
            src = frontendSrc;
            nodejs = pkgs.nodejs_22;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";

            buildPhase = ''
              runHook preBuild
              npx prettier --check src/
              runHook postBuild
            '';

            installPhase = ''
              touch $out
            '';
          };
          lint-css = pkgs.buildNpmPackage {
            pname = "cydo-lint-css";
            inherit version;
            src = frontendSrc;
            nodejs = pkgs.nodejs_22;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";

            buildPhase = ''
              runHook preBuild
              npm run lint:css
              runHook postBuild
            '';

            installPhase = ''
              touch $out
            '';
          };
          frontend-unit-tests = pkgs.buildNpmPackage {
            pname = "cydo-frontend-unit-tests";
            CYDO_PLAYWRIGHT_CORE = playwrightCore pkgs;
            inherit version;
            src = frontendSrc;
            nodejs = pkgs.nodejs_22;
            npmDepsHash = "sha256-UNbZ97Wvy4dkvV0MvNoAjZWBDojwZaThCHsARck5eoE=";

            nativeBuildInputs = [ (testPython pkgs) self.packages.${system}.reference-parity ];
            CYDO_TEST_PYTHON = "${testPython pkgs}/bin/python3";

            buildPhase = ''
              runHook preBuild
              install -Dm644 ${./tests/fixtures/suggestion-tags.json} ../tests/fixtures/suggestion-tags.json
              export CYDO_REFERENCE_STREAMS_OUT=$(mktemp -d)
              node scripts/vitest-hang-budget.mjs
              npx vitest run
              reference-parity "$CYDO_REFERENCE_STREAMS_OUT"
              diff -u src/testing/outline-streams.jsonl "$CYDO_REFERENCE_STREAMS_OUT/outline-streams.jsonl"
              runHook postBuild
            '';

            installPhase = ''
              touch $out
            '';
          };
        } // pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          windows-semantics = pkgs.stdenvNoCC.mkDerivation {
            name = "cydo-windows-semantics";
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                backendFiles
                ./scripts/windows
                ./web/src/testing
              ];
            };
            nativeBuildInputs = [ pkgs.dub pkgs.ldc pkgs.nodejs_22 ];
            inherit (nativeDubCache pkgs "debug") preConfigure;
            CYDO_SKIP_VERSION_GENERATION = "1";

            buildPhase = ''
              runHook preBuild
              time node scripts/windows/semantics.mjs
              runHook postBuild
            '';

            installPhase = ''
              touch "$out"
            '';
          };

          release-smoke = pkgs.runCommand "cydo-release-smoke" {
            nativeBuildInputs = [ pkgs.nodejs_22 pkgs.bubblewrap pkgs.python3 pkgs.binutils ];
          } ''
            release=${self.packages.${system}.releaseTarball}
            (cd "$release" && sha256sum -c cydo-linux-x64.tar.gz.sha256)
            tar -xzf "$release/cydo-linux-x64.tar.gz"
            cmp cydo/cydo.service ${./packaging/cydo.service}
            sed "s|@cydo@|$PWD/cydo/cydo|" cydo/cydo.service > unit
            grep -qxF "ExecStart=$PWD/cydo/cydo" unit
            ${if releaseVersion == null then ''
              test ! -e cydo/cydo-version.txt
            '' else ''
              test "$(cat cydo/cydo-version.txt)" = ${releaseVersion}
            ''}
            node ${./packaging/release/smoke.mjs} cydo
            cydo="$PWD/cydo/cydo"
            readelf -lW "$cydo" > program-headers
            if grep -q INTERP program-headers; then
              echo "Release binary has an ELF interpreter" >&2
              exit 1
            fi
            readelf -dW "$cydo" | grep -F 'There is no dynamic section'
            python3 ${./tests/sandbox-init.py} "$cydo"
            touch "$out"
          '';
        } // testChecks)
      ) // {
        x86_64-windows.fs-smoke =
          import ./nix/windows/fs-smoke.nix {
            pkgs = pkgsFor "x86_64-linux";
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            inherit (self.packages.x86_64-windows.cydo-core-smoke) sources;
          };
        x86_64-windows.ipc-smoke =
          import ./nix/windows/ipc-smoke.nix {
            pkgs = pkgsFor "x86_64-linux";
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            inherit (self.packages.x86_64-windows.cydo-core-smoke) sources;
          };
        x86_64-windows.process-smoke =
          import ./nix/windows/process-smoke.nix {
            pkgs = pkgsFor "x86_64-linux";
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            inherit (self.packages.x86_64-windows.cydo-core-smoke) sources;
          };
        x86_64-windows.tls-smoke =
          import ./nix/windows/tls-smoke.nix {
            pkgs = pkgsFor "x86_64-linux";
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            inherit (self.packages.x86_64-windows.cydo-core-smoke) sources;
          };
        x86_64-windows.terminal-smoke =
          import ./nix/windows/terminal-smoke.nix {
            pkgs = pkgsFor "x86_64-linux";
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            inherit (self.packages.x86_64-windows.cydo-core-smoke) sources;
          };
        x86_64-windows.shutdown-smoke =
          import ./nix/windows/shutdown-smoke.nix {
            pkgs = pkgsFor "x86_64-linux";
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            inherit (self.packages.x86_64-windows.cydo-core-smoke) sources;
          };
        x86_64-windows.windows-toolchain-smoke =
          let pkgs = pkgsFor "x86_64-linux";
          in import ./nix/windows/toolchain-smoke.nix {
            inherit pkgs;
            seeds = self.legacyPackages.x86_64-linux.windowsToolchainSeeds;
            dubCache = (nativeDubCache pkgs "release-checked").passthru.dubCache;
          };
        x86_64-windows.daemon-version = import ./docs/windows-vm-setup/daemon-version.nix {
          inherit (self.legacyPackages.x86_64-linux.nix-windows) version;
        };
      };

      legacyPackages = forAllSystems (system: {
        inherit e2eSpecInputs;
      } // lib.optionalAttrs (system == "x86_64-linux") {
        # flake check validates packages recursively, but leaves legacyPackages lazy.
        windowsToolchainSeeds = import ./nix/windows/seeds.nix { pkgs = pkgsFor system; };
        nix-windows = nix-windows.packages.x86_64-linux.nix-everything-x86_64-w64-mingw32;
      } // {
        backendLayerSeeds = {
          backend = self.packages.${system}.backend.layerSeeds;
          backendDebug = self.packages.${system}.backendDebug.layerSeeds;
          unittests = (unittestLayers (pkgsFor system)).seeds;
        } // lib.optionalAttrs (system == "x86_64-linux") {
          backendStaticMusl = self.packages.${system}.backendStaticMusl.layerSeeds;
        };
        e2eProfile = lib.mapAttrs (_: check: check.profile)
          (lib.filterAttrs (name: _: lib.hasPrefix "e2e-" name) self.checks.${system});
      });

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/cydo";
          meta.description = "CyDo multi-agent orchestration system";
        };
      } // lib.optionalAttrs (system == "x86_64-linux") {
        windows-vm-deploy = {
          type = "app";
          program = lib.getExe ((pkgsFor system).writeShellApplication {
            name = "windows-vm-deploy";
            runtimeInputs = with pkgsFor system; [ openssh gnutar coreutils jq ];
            text = ''
              export CYDO_WINDOWS_NIX_FLAKE=${self}
              export CYDO_WINDOWS_PROVISIONING=${./docs/windows-vm-setup}
              ${builtins.readFile ./docs/windows-vm-setup/deploy.sh}
            '';
          });
          meta.description = "Deploy the pinned Nix daemon to a CyDo Windows VM";
        };
      });

      devShells = forAllSystems (system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            shellHook = ''
              if ! (
                projectRoot=$(git rev-parse --show-toplevel 2>/dev/null) &&
                  cd "$projectRoot" && [[ -w . ]] && ${preparePatchedConfigy pkgs}
              ); then
                echo "warning: could not prepare .deps/configy in this Git checkout" >&2
              fi
            '';

            CYDO_PLAYWRIGHT_CORE = playwrightCore pkgs;
            CYDO_TEST_PYTHON = "${testPython pkgs}/bin/python3";
            PLAYWRIGHT_BROWSERS_PATH = pkgs.playwright-driver.browsers;
            FONTCONFIG_FILE = browserFontConfig pkgs;
            buildInputs = with pkgs; [
              git
              ldc
              dub
              nodejs_22
              sqlite
              openssl
              zlib
              pkg-config
              playwright-test
              bubblewrap
              # Host live-store tests need path-info --json-format 1 in the dev shell.
              nixVersions.latest
            ];
          };
        });
    };
}
