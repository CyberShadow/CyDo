# Upgrading the Claude Code pin

The protocol review gate ties the Claude Code binary, its Agent SDK declarations,
and the frames exercised in selected harness cells to
[the review manifest](../tests/data/claude-protocol-review.json).

1. **Identify the build.** Fetch the matching SDK and installer manifest. The
   CLI version is `2.1.<patch>` and the SDK version is `0.3.<patch>`.
   Run the snippets from the repository root in the same Bash session.

   ```sh
   old_cli=2.1.330
   cli=2.1.348
   sdk=0.3.${cli##*.}
   scratch=$(mktemp -d)
   registry=https://registry.npmjs.org/@anthropic-ai
   curl -fsSL "$registry/claude-agent-sdk/-/claude-agent-sdk-$sdk.tgz" -o "$scratch/sdk.tgz"
   mkdir "$scratch/sdk"
   tar -xzf "$scratch/sdk.tgz" --strip-components=1 -C "$scratch/sdk"
   curl -fsSL "https://downloads.claude.ai/claude-code-releases/$cli/manifest.json" -o "$scratch/installer.json"
   jq -er --arg version "$cli" '.claudeCodeVersion == $version | select(.)' "$scratch/sdk/package.json"
   diff -u \
     <(jq -S '{version, commit, checksums: (.platforms | map_values(.checksum))}' "$scratch/installer.json") \
     <(jq -S '{version, commit, checksums: (.platforms | map_values(.checksum))}' "$scratch/sdk/manifest.json")
   for platform in linux-x64 linux-arm64; do
     package=claude-code-$platform
     curl -fsSL "$registry/$package/-/$package-$cli.tgz" -o "$scratch/$package.tgz"
     tar -xOzf "$scratch/$package.tgz" package/claude > "$scratch/claude-$platform"
     checksum=$(jq -er --arg platform "$platform" '.platforms[$platform].checksum' "$scratch/sdk/manifest.json")
     printf '%s  %s\n' "$checksum" "$scratch/claude-$platform" | sha256sum --check
     chmod +x "$scratch/claude-$platform"
   done
   case "$(uname -m)" in
     x86_64) platform=linux-x64 ;;
     aarch64) platform=linux-arm64 ;;
     *) printf '%s\n' "Unsupported local architecture" >&2; exit 1 ;;
   esac
   package=claude-code-$platform
   old_binary="$scratch/claude-$old_cli-$platform"
   new_binary="$scratch/claude-$platform"
   curl -fsSL "$registry/$package/-/$package-$old_cli.tgz" -o "$scratch/old-cli.tgz"
   tar -xOzf "$scratch/old-cli.tgz" package/claude > "$old_binary"
   chmod +x "$old_binary"
   ```

   Stop if any identity or checksum differs. The checksum covers the original
   binary. The Nix install phase changes its ELF interpreter.

2. **Update the pins.** In `flake.nix`, set the CLI and SDK versions together.
   For each fetcher, use `final.lib.fakeHash` in the overlay and copy the
   hash from the resulting Nix mismatch. You can also use
   `nix store prefetch-file --unpack --json URL` for each npm archive,
   including arm64 on an x64 host. Use the unpacked hash for `fetchzip`
   and the binary checksum from step 1 for the review manifest. Build
   the inventory package with `nix build -L .#claude-sdk-inventory`.

3. **Diff SDK declarations.** Extract the old SDK tarball and use the same
   TypeScript module as the inventory package. See the
   [extractor contract](../scripts/claude-inspect/README.md)
   for the response naming convention and its limits.

   ```sh
   old_sdk="$scratch/old-sdk"
   old_sdk_version=0.3.${old_cli##*.}
   mkdir "$old_sdk"
   curl -fsSL "$registry/claude-agent-sdk/-/claude-agent-sdk-$old_sdk_version.tgz" -o "$scratch/old-sdk.tgz"
   tar -xzf "$scratch/old-sdk.tgz" --strip-components=1 -C "$old_sdk"
   typescript=$(nix eval --raw .#claude-sdk-inventory.CYDO_TEST_TYPESCRIPT)
   node scripts/claude-inspect/sdk-inventory.cjs --typescript "$typescript" --sdk "$old_sdk" > "$scratch/old-sdk.json"
   node scripts/claude-inspect/sdk-inventory.cjs --typescript "$typescript" --sdk "$scratch/sdk" > "$scratch/new-sdk.json"
   diff -u "$scratch/old-sdk.json" "$scratch/new-sdk.json"
   ```

   The extractor fails on TypeScript diagnostics and prints their locations.
   With SDK dependencies absent, it tolerates only TS2307 for these exact
   module specifiers:

   - `@anthropic-ai/sdk/resources`
   - `@anthropic-ai/sdk/resources/beta/messages/messages.mjs`
   - `@modelcontextprotocol/sdk/types.js`
   - `@modelcontextprotocol/sdk/server/mcp.js`
   - `child_process`, `crypto`, `stream`
   - `zod/v3`, `zod/v4`

   It also tolerates TS2304 for the exact identifiers `AbortSignal` and
   `AbortController`, and TS2503 for the exact namespace `NodeJS`. These
   exceptions cover dependencies referenced by property values. Extraction
   still fails if an unresolved dependency determines an inventoried shape.
   Review any new diagnostic during the SDK bump.

   Read the Claude Code release notes and the SDK tarball's `sdk.mjs` for
   changes to journal and transcript mirror handling.

4. **Run the declaration gate.** Use
   `nix build -L .#checks.x86_64-linux.unittests`. Update `claudeCode`,
   `agentSdk`, and the two `binarySha256` values. Classify each reported
   declaration. The D translator's serialized fields and comments own
   translated kinds. Classify other declarations in the manifest, preserving
   independent source evidence when removing stale `sdk` claims.
   Record new keys on ignored kinds and unused operations in the parent
   note when the key affects the rationale. For native tool result
   payloads that the e2e diagnostics report, review the entries in
   [toolResultFields.ts](../web/src/toolResultFields.ts).

   Look up meanings with
   `python3 scripts/claude-inspect/aot-image.py describe BINARY FIELD` or
   with `bun build --aot-stored-strings` from the version-compatible
   `@oven/bun-linux-x64` canary. Record the reader version and check its
   stderr for format mismatches.

   Description lookup searches stored text. The layout table associates names
   with object slots, and the description strings have separate records. When
   the description omits the property name, search for distinctive wording
   and check that the property appears in the corresponding candidate layout.
   For example, on 2.1.348:

   ```sh
   python3 scripts/claude-inspect/aot-image.py describe "$new_binary" 'SessionStart hooks of the repository' | rg '@internal Only'
   python3 scripts/claude-inspect/aot-image.py describe "$new_binary" strictPluginOnlyCustomization | rg '@internal Only'
   python3 scripts/claude-inspect/aot-image.py describe "$new_binary" deniedMcpServers | rg '@internal Only'
   python3 scripts/claude-inspect/aot-image.py layouts "$new_binary" | rg 'start_hook_failures|mcp_servers_left_out_by_lock|mcp_servers_denied_by_name'
   ```

   These lookups recover the candidate descriptions for
   `start_hook_failures`, `mcp_servers_left_out_by_lock`, and
   `mcp_servers_denied_by_name`, respectively. Wording and layout membership
   support the association. Proving the schema attachment would require
   resolving the compiled calls that bind descriptions to properties.

5. **Compare real runs.** Run the same scenarios against both binaries and
   compare the inventories. Classify new kinds, keys and journal rows, and
   review findings from the opted-in harness cells.

   ```sh
   node scripts/claude-inspect/capture.mjs "$old_binary" > "$scratch/old-capture.json"
   node scripts/claude-inspect/capture.mjs "$new_binary" > "$scratch/new-capture.json"
   node scripts/claude-inspect/capture.mjs --diff "$scratch/old-capture.json" "$scratch/new-capture.json"
   ```

   The standalone capture also sends diagnostic operations CyDo does not
   send. Review their new keys under the unused operation's disposition.
   The six harness cases with `claudeProtocol` check CyDo's actual requests
   and responses.

   - Basic message and response ([basic-flow.test.ts](../tests/harness/basic-flow.test.ts)).
   - Usage model follows Claude's overload fallback for the turn, then the
     next turn's model ([usage-rollover.test.ts](../tests/harness/usage-rollover.test.ts)).
   - Task waiting for a background command is nudged after restart
     ([resume.test.ts](../tests/harness/resume.test.ts)).
   - Restores headless history after two peer reloads and a request error
     ([history-resume.test.ts](../tests/harness/history-resume.test.ts)).
   - Viewing a finished Claude subagent keeps its activity time
     ([claude-subagent-recency.test.ts](../tests/harness/claude-subagent-recency.test.ts)).
   - Replays stale checkpoints after a backend restart
     ([history-resume.test.ts](../tests/harness/history-resume.test.ts)).

6. **Review layout candidates.** Run
   `python3 scripts/claude-inspect/aot-image.py diff OLD NEW` for two
   supported AOT images. For the JS-to-AOT transition from 2.1.330 to 2.1.348,
   run `python3 scripts/claude-inspect/aot-image.py layouts NEW` and review the
   full table using the x64 binary from step 1. Match the candidate
   key sets against each translated kind’s D struct, its nested structs,
   and the field maps for partially translated kinds. Use distinctive
   keys to distinguish variants that share an envelope. Classify a
   layout-only candidate when its meaning is established by a describe
   string, corroborating stored strings, or SDK wrapper text. Put these
   fields on the matching D struct or in the applicable manifest field map
   with the `layout` source. Leave undescribed layout-only candidates
   unclassified. The gates can report observed kinds and outer fields,
   including extras from full translators and nested structs that collect
   extras. Nested partial structs that discard undeclared keys are a
   blind spot. See [Residual gap](#residual-gap). The kind entry covers
   fields of ignored kinds. When a layout suggests a journal row,
   corroborate its purpose with the SDK wrapper or other stored strings
   before classifying it.

7. **Investigate unresolved behaviour.** For a specific function, locate the
   relevant string reference and disassemble the corresponding range in a
   disposable copy of the binary. The native-layout research in task 67287
   §4 shows `objdump -D -b binary -m i386:x86-64 --adjust-vma=…` for this
   workflow.

8. **Run the Claude e2e checks.** Select the Claude checks listed by
   `nix eval --json .#checks.x86_64-linux --apply builtins.attrNames`.
   Run them with `nix --option keep-going true build`, report flakes to
   the `flaky_tests` singleton, and follow [CONTRIBUTING](../CONTRIBUTING.md)
   for landing.

## Review manifest

The `stdout` classifications are `translated`, `partial` and `ignored`.
A partial kind requires a `fields` map. For each listed stdout kind or journal
row, the `ignored` classification agrees with the corresponding driver
drop table. Generic journal retention does not count as a dedicated consumer.
The `stdin` maps review host frame types and their outer keys. Control operations use
`sent`/`host_to_cli` with a `response` map, `handled`/`cli_to_host` with
a `request` map, or `unused` with either direction or `both`. Use `both`
only for unused controls that can flow in either direction. A capture of
an unused control fails the review in either direction. Handled operations
can declare an `echo` map for keys the CLI returns when
it acknowledges a host reply. The [capture checker](../scripts/claude-inspect/README.md)
correlates the echo with the CLI request and requires the same response
envelope as the host reply in that process. The
`controlEnvelope` maps cover the fields of the success and error wrappers.
The `journal` maps row types to `translated` or `ignored`.

Fields are `read` or `ignored`. Every entry requires one or more sources
from `sdk`, `observed`, `layout` and `source-330`. The last is the
historical extraction from the 2.1.330 JS bundle. Include a meaning or
disposition note for every entry except unused controls, where the note is
optional.

## Residual gap

The capture wrapper observes invocations with both input and output set to
`stream-json`. Separately framed one-shot output, including titles and
suggestions, stays outside the session capture.

The gate guarantees complete classification of three inputs: the SDK declarations, the kinds and keys the opted-in cells and the e2e unknown-data gates observe, and the pinned digest. It cannot see **CLI-private variants that the SDK does not declare and no test run produces**: new stdout kinds or subtypes, fields of partial kinds, control operations and journal row types. On the 2.1.330 control, 33 of 77 stdout groups were such variants. In production those surface only as `agent/unrecognized` (unknown kinds and full-translator extras) or as silently dropped keys (partial envelopes). Also lost from the old canary:

- the static recall check that each type CyDo dispatches still exists in the binary;
- the hidden mirror-flag anchor;
- history-row discovery from the binary's policy tables.

For stdout events, the capture inventory records outer keys. For mirrored
journals, it records row types. A nested partial parser that collects no
extras can drop an undeclared field even in an observed frame. For example,
the capture can observe `compact_metadata` without reporting a new key such
as `post_tokens` inside it. The same applies to the entries in
`background_tasks_changed.tasks`.

Journal coverage is now observation plus layout review only. A native decoder project that would close this gap is drafted separately.
