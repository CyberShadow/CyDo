# OpenCode v2.5.1 captures

These fixtures are verbatim SSE event streams (`*.sse.ndjson`) and projected
message histories (`*.history.json`) recorded from the pinned OpenCode v2.5.1
binary (`nix build .#opencode-cli`) running `opencode serve --stdio --port 0`
against `tests/mock-api/server.mjs` (started with `MOCK_OPENCODE_PORT=0` so the
OpenCode plain-HTTP listener is enabled on an ephemeral port).

Never hand-edit these files. Regenerate the captures by running the recorder once for root scenarios
and once for child scenarios.

```bash
nix develop -ic node tests/data/opencode/record.mjs &&
  nix develop -ic env OPENCODE_RECORD_CHILDREN=1 node tests/data/opencode/record.mjs
```

Optionally pass an explicit `opencode` binary path as the first argument to skip
`nix build .#opencode-cli`.

## Root captures

| Fixture | Scenario |
| --- | --- |
| `text` | Plain text assistant reply |
| `reasoning` | Multiple reasoning blocks followed by text |
| `shell` | Foreground `shell` tool call with permission approval |
| `shell-exit` | Foreground `shell` command that prints partial output and exits with code 3 |
| `mcp-ask` | Direct CyDo MCP tool call (`mcp__cydo__Ask`, `codemode: false`) |
| `write-edit` | Multi-turn `write` followed by `edit` |
| `failed-tool` | Failed `read` tool call (`session.tool.failed`) |
| `steer-queue` | `steer` and `queue` prompts submitted while a shell permission is pending |
| `interrupt` | `POST /api/session/:id/interrupt` during a stalled provider request |
| `background-shell` | Background `shell` call (`background: true`), `shell.exited`, and autonomous wake turn |
