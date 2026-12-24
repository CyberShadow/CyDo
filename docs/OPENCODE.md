# OpenCode integration

## Status

OpenCode support is experimental, requires v2 and is tested with 2.5.1.
CyDo shows OpenCode in the agent picker and disables it with “(not installed)”
if the executable is missing. Other versions show an untested-version notice.

## Install

Install the tested v2 CLI and make it available on CyDo's PATH. The
`opencode-ai` package is the v1 CLI.

```sh
npm i -g @opencode/cli@2.5.1
```

With Nix, build the package from the CyDo repository root.

```sh
nix build .#opencode-cli &&
  ./result/bin/opencode --version
```

Add the package's `bin` directory to CyDo's PATH or set `CYDO_OPENCODE_BIN`
to the absolute path to the executable. You can also set it in the agent's
`sandbox.env`.

## Log in

Run `opencode auth login --standalone` before starting an OpenCode task
in CyDo. If you set `CYDO_OPENCODE_BIN`, use that same executable. For
example, after building with Nix, run
`./result/bin/opencode auth login --standalone`.

OpenCode stores credentials in its database under
`$XDG_DATA_HOME/opencode` (by default `~/.local/share/opencode`).
CyDo's sandbox maps that profile directory. If you use a custom
profile, set the same `XDG_DATA_HOME` when running the login command
and in the agent's `sandbox.env`. Use `--standalone` for either profile
so login uses the database selected by your environment. Without that
flag, login can use a running managed service discovered through
`XDG_STATE_HOME`, and that service can use a different database.

## Configuration

Use exact `provider/model` IDs in `model_aliases`. Unless you configure an
alias, the `small`, `medium` and `large` model classes use the profile's
default model. An alias can include an `effort` that names a variant
defined by the model. See the custom OpenCode entry under `agents` in the
[config.yaml example](../source/cydo/cli/init_templates/config.yaml).

You can change model and effort between turns. CyDo accepts a nonempty
effort only when the resolved model is explicit. With an explicit model
selected, you can change effort on its own or clear it to use that model's
default variant. End a running task before clearing its explicit model.
On a stopped task, you can select the profile default with no effort.
If a model ID or variant is well-formed but unknown to OpenCode, the
next execution fails with `provider.no-route`. On resume, CyDo applies any
explicit selection before opening input. With the default selection,
OpenCode keeps the session's current model.

## Isolation

The sandbox mounts the OpenCode profile selected by `XDG_DATA_HOME`
and grants read access to the default user configuration directory,
`~/.config/opencode`. To use a custom configuration directory, set
`XDG_CONFIG_HOME` in the agent's `sandbox.env` and grant read access in
`sandbox.paths` to its `opencode` subdirectory if it lies outside the
existing mounts. OpenCode reads the project configuration from the
task's working directory.

CyDo appends its instructions file and permission rules and adds its own
MCP entry with `codemode: false`. User MCP servers follow their existing
Code Mode settings. CyDo appends a global rule with wildcards for action and
resource and a decision of `ask` or `allow` according to the task's policy. This rule
supersedes earlier user global rules, such as a global deny on `read`.
CyDo then allows its MCP tools, denies `question`, and denies `subagent`
unless the task type sets `allow_native_subagents`. OpenCode 2.5.1
applies agent-specific rules after the global rules. The last matching
rule wins, so agent-specific rules can override CyDo's global rules.
CyDo disables OpenCode auto-updates in its launched process.

CyDo starts `opencode serve --stdio` with a private, password-protected
loopback listener. CyDo is the sole writer to the sessions on its server.
The server starts without resuming executions. See “CyDo owns the session”
under [Agent processes](assumptions.md#agent-processes-all-agents).
If conversation records or executions change in the root session or a
rediscovered child during opening, the open fails with “OpenCode session changed while CyDo was opening it”.
CyDo uses the TypeScript server through `opencode serve`.
`opencode-native` is a Rust client for that server.

The live owner worker subscribes to `mcp.status.changed` over SSE. CyDo
refreshes its MCP server list when the owner location reports a change.

## Native subagents

To allow new children, set `allow_native_subagents` on a task type with
an empty `creatable_tasks` map. The `blank` task type already enables it.
Each child session appears under
its owner in the sidebar as a separate task with its own conversation.
Open it from the sidebar or the chip on the parent's subagent tool call.
With input open, you can draft a message, send it to an idle child,
or steer a running child. Choosing End on the owner immediately closes
child input. A child accepted after the owner's input closes has no
input route. You can answer a child's permission prompts while the
owner is alive and the child route is attached. You can interrupt a
running child while its route is attached. Messages from the parent
agent carry a “parent agent” badge.

Interrupting the parent leaves its children running. Running children
and background shells keep the owner from finishing through CyDo's
background-work reminder, which can trigger an additional turn.
When the server closes, any child still running is marked failed.
Child conversations become read-only after the owner's server exits.
CyDo rediscovers existing children on resume even if new spawns are disabled.

CyDo stores OpenCode child task identities in task database schema 48. Back up
the database before upgrading if you may need to downgrade CyDo.

## End and queued messages

**End** lets the current parent turn finish before closing the server
through stdin EOF. Before EOF, CyDo can send prompts to handle remaining
work. These include background-work reminders, reminders to answer a
child task's question, and requests to supply missing outputs, switch
the worktree branch, or clean up disk usage. Any such prompt can wake
OpenCode and cause it to deliver parked input before the server exits.

OpenCode retains any input that stays queued across End and resume,
such as a steer left behind by Interrupt. Resume opens input, and the
next prompt wakes OpenCode so it can deliver the parked input.
Recalling a queued message is currently unavailable.

## Support matrix

| Feature | Supported |
| --- | :---: |
| Text prompts, draft images, steering and Interrupt | ✔ |
| Resume, including after a CyDo restart | ✔ |
| Permission prompts and CyDo ask/answer | ✔ |
| Live model and effort switching between turns | ✔ |
| SwitchMode and Handoff continuations | ✔ |
| Change the task type of a stopped task and resume its conversation | ✔ |
| Native tool cards for read, write, edit, patch, glob, grep, webfetch, websearch, execute, shell and subagent | ✔ |
| CyDo MCP workflow tools | ✔ |
| Child tasks with an open route for sending, drafting and steering until the owner starts ending | ✔ |
| Child permission replies while the owner is alive and the child route is attached | ✔ |
| Interrupt for a running child with an attached route | ✔ |
| Native background shells and wakeups | ✔ |
| View file opens the Live file | ✔ |
| Fork and undo, including child tasks while the owner runs; file revert in Git workspaces | ✔ |
| Standalone session import | ✘ |
| Message editing, raw event editing and manual compaction | ✘ |
| Live shell output streaming and moving active tool calls to the background | ✘ |
| Files-panel and file-viewer history tracking for OpenCode write, edit and patch tools | ✘ |
| MCP call correlation | ✘ |

## Known limits

- CyDo gives a prompt a fork and undo point when OpenCode receives it
  before an execution's first step. A steer delivered mid-turn has no
  boundary. A queued prompt that stays parked until a later execution
  starts, such as after Interrupt, can get a boundary. A turn cut off by
  server shutdown leaves no idle record, so the first prompt that follows
  it in history has no boundary.
- File revert requires a Git workspace. It is offered when undoing a message
  if none of the undone turns started subagents. Undoing an assistant turn
  only changes conversation history. Revert can overwrite manual edits on
  affected paths.
- Every undo first creates a `(pre-undo)` fork task.
- Child histories are read-only for fork and undo after the owner exits.
  Resume the owner to use these operations on its children.
- If the OpenCode worker exits or another OpenCode execution intervenes
  (HTTP 409) between staging and committing a revert, CyDo reports a failed
  undo. Files may already have been restored, and the pre-undo backup task
  holds the full history. The next message makes OpenCode commit the staged
  revert. The message reaches the provider and is saved in OpenCode history,
  and CyDo ends the session. After Resume, history is cut at the undo point
  and includes that message.
- A child's or shell's terminal event clears its background work before
  the owner's wake starts. A wake that starts after End's final idle
  check may be cut short. An autonomous wake can also race a live
  model change.
- A child's agent, model or location switches, moves and shell events
  appear after you reopen the child once the owner has exited. Some
  in-place tool and message updates also lack live parity with history.
- In cold replay, an “Instructions updated” notice can appear before the
  user row that preceded it live.
- If the server exits abruptly during a child history read, CyDo can show
  “Failed to load session history”. Reopen the child to load its history.
- After a keep-context mode switch, the initial instructions remain in
  the session baseline. New guidance arrives as an OpenCode instruction
  update. On resume, changed instructions reach the model in a user-role
  `<system-update>` block.
- A message sent to a child from outside CyDo is labelled “parent agent”.
- Losing the event stream while the server is alive fails the session.
- OpenCode probes local providers on loopback ports 11434, 1234 and 8000.
- MCP forms and links appear in the owning task, including requests from native children. You can answer or dismiss them. OpenCode accepts empty forms automatically and supports dismissal as cancellation. CyDo cancels other OpenCode form kinds and shows a notice.
- OpenCode edits are absent from the Files panel. This includes patches
  made by GPT-family models.
- The driver relies on OpenCode 2.5.1's experimental
  `POST /api/experimental/session/:id/wait` for End and when applying a
  model change while an accepted message awaits delivery. CyDo no longer
  uses the experimental session `/log` endpoint.

## Bumping OpenCode (maintainers)

1. Update the version in the `opencode-cli` derivation in
   [flake.nix](../flake.nix). Run `nix store prefetch-file <tarball-url>`
   for each new tarball URL and update both hashes (`x86_64-linux` and
   `aarch64-linux`). Update `opencodeTestedVersion` in
   [session.d](../source/cydo/agent/drivers/opencode/session.d), the npm
   install hint in
   [task_runner.d](../source/cydo/workflow/sessions/task_runner.d), and
   the tested version and install command in this guide. Search for the
   previous version to review references in driver comments and tests,
   the fixture README and recorder, and the web tool parser and fixtures.
   Keep version references that identify the provenance of unchanged
   samples or code.
2. Build `nix build .#opencode-cli`. Verify that the derivation still
   extracts and packages `opencode-pty` and that the install check runs
   a shell through the packaged helper.
3. Compare upstream event types with the subscription lists in
   [server.d](../source/cydo/agent/drivers/opencode/server.d) and
   [record.mjs](../tests/data/opencode/record.mjs), and update both lists.
   A removed or renamed type still listed in a subscription makes OpenCode
   reject the entire request with HTTP 400, which fails CyDo session startup.
   OpenCode filters out new types outside the subscription list, so they
   never reach the fold and produce no `agent/unrecognized` diagnostic.

   Recheck the experimental `/wait` endpoint and re-record
   [tests/data/opencode](../tests/data/opencode) with the new CLI. Run the recorder once for root scenarios and once for child scenarios.

   ```sh
   nix develop -ic node tests/data/opencode/record.mjs &&
     nix develop -ic env OPENCODE_RECORD_CHILDREN=1 node tests/data/opencode/record.mjs
   ```

4. Run `unittests` and every `e2e-*-opencode-*` check.

   ```bash
   (
     set -e
     system="$(nix eval --impure --raw --expr builtins.currentSystem)"
     nix build -L ".#checks.$system.unittests"
     checks="$(nix eval --json ".#checks.$system" --apply builtins.attrNames)"
     opencode_checks="$(nix develop -ic node -e '
       const fs = require("node:fs");
       const checks = JSON.parse(fs.readFileSync(0, "utf8"));
       const selected = checks.filter(name => /^e2e-.*-opencode-/.test(name));
       if (!selected.length) throw new Error("No OpenCode e2e checks found");
       console.log(selected.join("\n"));
     ' <<< "$checks")"
     while IFS= read -r check; do
       nix build -L ".#checks.$system.$check"
     done <<< "$opencode_checks"
   )
   ```

   For events it receives, the live fold reports unknown or malformed
   events as `agent/unrecognized` with the raw JSON. It fails the session on
   protocol errors such as invalid inbox lifecycle events or malformed
   events that require a native reply. A history decoding error fails
   the history read. Review the DTOs in
   [events.d](../source/cydo/agent/drivers/opencode/events.d) and
   [history.d](../source/cydo/agent/drivers/opencode/history.d) when
   investigating changes in the upstream API.
