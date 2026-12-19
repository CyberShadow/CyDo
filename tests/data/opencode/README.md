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
| `git-write` | Write, edit, and shell steps in three idle-separated turns in a dedicated Git workspace, followed by a staged revert with file diffs |
| `git-failed-step` | Interrupt a shell after it writes a Git workspace file, then stage a revert that includes that file |
| `fork-revert` | Fork before the first user, through a turn, and at the tip, then stage and commit a root revert |

## Child captures

| Fixture | Scenario |
| --- | --- |
| `child-revert` | Stage and commit a revert at an idle child's first user record |

`OPENCODE_RECORD_ONLY` takes a comma-separated list of scenarios from the
selected root or child group. Set `OPENCODE_RECORD_CHILDREN=1` for the child
group.

The revert captures include `*.pre-revert.history.json` snapshots taken
before staging. Each `fork-revert.fork-<label>.json` is the verbatim fork
response. Its `opening.history.json` and `opening.inbox.json` snapshots
capture what a CyDo task reads when opening the fork. The corresponding
`sse.ndjson` starts at that opening point, and `history.json` captures the
fork after the first prompt.
