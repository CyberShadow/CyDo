# Antigravity integration

## Status

Antigravity is experimental and tested with Antigravity CLI (`agy`) 1.5.31,
the version pinned in `flake.nix`. CyDo shows Antigravity in the agent picker
automatically. It is enabled when CyDo can resolve the `agy` executable and
shown as disabled with “(not installed)” otherwise. CyDo marks the agent
unavailable when its effective environment sets `AGY_ADC_AUTH`. CyDo
does not check `agy --version`, so a different version produces no notice.

## Install

Install `agy` and make it available on CyDo's PATH. With Nix, build the
tested version from the CyDo repository root.

```sh
nix build .#agy-cli
./result/bin/agy --version
```

Add the package's `bin` directory to CyDo's PATH or set `CYDO_AGY_BIN` to
the absolute path to the executable. You can also set `CYDO_AGY_BIN` in
the agent's `sandbox.env`. See [deployment.md](deployment.md) for how CyDo
resolves agent executables.

## Log in

Antigravity requires a Google account. Sign in from a terminal before
starting a CyDo task.

```sh
agy acp --login
```

CyDo ignores API keys and Application Default Credentials (`GEMINI_API_KEY`,
`GOOGLE_API_KEY`, `GOOGLE_APPLICATION_CREDENTIALS`) when selecting sign-in.
If the agent's environment sets `AGY_ADC_AUTH`, CyDo shows the agent as
unavailable and asks you to remove it.

The default profile is `~/.gemini/antigravity-cli`. To use another profile,
set `ANTIGRAVITY_APP_DATA_DIR` for `agy` when you sign in and in the CyDo
agent's `sandbox.env`. Keep the profile writable. CyDo also mounts
`~/.config/antigravity` read-write, which `agy` uses for fallback credential
and plugin secret storage, and `~/.gemini/config` read-only, which holds
Antigravity's global rules and configuration. When a D-Bus session bus
socket exists, CyDo mounts it so keyring sign-in works in the sandbox.

## Configuration

An `agents.agy` entry lets you customize the built-in Antigravity agent.

```yaml
agents:
  agy:
    model_aliases:
      small: gemini-4-hydrogen
      large:
        model: gemini-4-neon
        effort: high
    permissions:
      policy: ask
    sandbox:
      env:
        ANTIGRAVITY_APP_DATA_DIR: /home/you/.gemini/antigravity-work
```

Without aliases, `small` is `gemini-4-hydrogen` at low effort, `medium` is
`gemini-4-neon` at medium effort and `large` is `gemini-4-neon` at high
effort. `permissions.policy` applies; `allow` starts `agy` with permission
bypass. `permissions.auto_mode` is Claude-only.

Quota is polled with `agy usage --json` while a session runs, and only
when the profile is the default one. A custom `ANTIGRAVITY_APP_DATA_DIR`
reports no quota. The sidebar shows the Gemini limits on tasks with a
Gemini model and the Claude and GPT limits on tasks with any other model;
hover over it to see the rest. Antigravity cannot be a member of an account-wide plan
usage pool, and config validation rejects a `score` pool that includes it.

The profile directory must be readable and writable in the sandbox. CyDo
adds the required paths through the agent's native history rule. CyDo uses
the git identity `Antigravity <antigravity@google.com>` for sandboxed
Antigravity agents.

## Support matrix

| Feature | Supported |
| --- | :---: |
| Live sessions with text prompts and images | ✔ |
| Prompts sent during a response | ✔ Delivered into the running turn, one at a time. After one message is delivered, CyDo sends the next at once if a root tool from this turn is still running, otherwise after new output. A daemon command or daemon cron job does not count as a running tool. If a root tool permission is awaiting your answer in CyDo, messages stay queued. CyDo waits for current-turn output after answering a root permission. A message that Antigravity refuses while opening a permission or waiting for an internal answer returns to the composer. |
| Interrupt, end and resume, including after a CyDo restart | ✔ |
| Importing existing Antigravity sessions | ✔ |
| Conversation titles and inline reply chips | ✔ Uses Antigravity's native conversation title by default (set `native_titles: false` to use CyDo's generated titles instead). |
| Model and effort selection at launch | ✔ |
| Live model and effort switching | ✔ |
| CyDo MCP workflow tools | ✔ With the [known issues](#known-issues-and-limitations) below. |
| Native tool renderers and tracked-file diffs | ✔ Native renderers for `run_command`, `read_file`, `write_file`, `edit_file` and `search_web`, with tracked-file diffs for `write_file` and `edit_file`. |
| Permission policy | ✔ `policy` only, no `auto_mode`. |
| Quota polling | ✔ Default profile only. |
| Fork | ✔ From a reply or before a prompt in a stopped or idle task. |
| Conversation undo | ✔ At a prompt boundary. The original conversation becomes the (pre-undo) task. |
| File revert | ✘ |
| Message editing and raw-event editing | ✘ |
| Manual compaction | ✘ |
| Backgrounding a blocked CyDo call | ✘ |
| Child-task links on `Task` calls | ✘ |
| Account-wide plan usage pools | ✘ |

## Known issues and limitations

- After reloading from Antigravity’s own history, a steered message appears where Antigravity read it. Live steers have no fork or undo actions. A steered message that follows assistant output gains those actions after reload.
- The first prompt and any prompt after a turn with no assistant text or thought have no fork or undo action. You can cut before the prompt that first launched a native subagent. Its reply and all later rows have no cut. Antigravity's subagent tasks have no fork or undo actions.
- A user message that did not come from CyDo, such as one injected by a hook, appears as its own message. It has no live fork or undo action.
- Antigravity omits image-only prompts from native replay. A cut at such a prompt is available only in the live history.
- A hard Kill or worker crash can lose a steer that Antigravity accepted but had yet to consume. A message still queued in CyDo returns to the composer when the worker stops.

### Blocking CyDo tools time out after 3 minutes

Blocking CyDo MCP tools (`Task`, `Ask`, `Request`, `AskUserQuestion` and
others) fail after 3 minutes with `MCP tool call to server "cydo" timed
out after 3m0s: context deadline exceeded`.

CyDo registers its per-task `cydo` MCP server through ACP `session/new` and
`session/load`. Inside `agy`, `cli/acp/mcp.FromConfig` converts the ACP
server entry into an internal `McpServerSpec` without setting
`TimeoutSeconds`, which stays `0`. `(*McpClientSessionInstance).callToolMCP`
treats `0` as a hard wall-clock deadline of 3m0s. Connect and list calls use
5m0s in `(*McpManager).withTimeout`. MCP `notifications/progress` keepalives
do not reset the deadline. The ACP entry has no timeout field, and its
`_meta.antigravity` extension is read only for `forceAllToolsEager`. This was
established on the pinned `agy` 1.5.31 by probes and Go type and disassembly
inspection.

CyDo does not cancel the work. A spawned sub-task or question keeps running,
and CyDo delivers the pending result as a system message once the agent ends
its turn.

CyDo cannot override the limit through ACP. Only a negative `timeoutSeconds`
(for example `-1`) in `mcp_config.json` disables the timeout, and a duplicate
`cydo` entry in `mcp_config.json` does not apply to the ACP-registered
server. Moving `cydo` into `mcp_config.json` needs per-worker file isolation,
such as a private `--gemini-dir` or a mount overlay, because each task passes
a distinct `CYDO_TID`, `CYDO_SOCKET`, `CYDO_INCLUDE_TOOLS` and
`CYDO_TOOL_PLACEHOLDERS` while all tasks share `~/.gemini`. Upstream ACP
support for a per-server timeout would allow a clean driver fix.

### Turns Antigravity starts by itself

Antigravity starts a turn of its own when, while the task is idle, a daemon
command finishes, a daemon cron job fires, or a subagent's daemon command
finishes. CyDo shows the turn's output and asks for tool permissions as usual,
and you can send messages during it. Antigravity does not report when such a
turn ends, so the task shows no working state, no Interrupt button and no
turn-finished notification. If you send a message during the turn, the rest of
Antigravity's own text can appear below it.

- **A CyDo tool call leaves the task "working".** After the turn calls a CyDo
  tool, the task keeps showing as working. Neither Interrupt nor the first End
  clears this, and CyDo holds back system messages such as sub-task results and
  answers to `Ask`. Send a message: the state clears once it is answered. A
  second End ends the task.
- **The last row looks unfinished.** It keeps its streaming cursor and has no
  Fork action until your next message. A subagent's row keeps the cursor until
  that subagent next runs.
- **Interrupt followed at once by a message can lose the message.** The
  Interrupt button appears during such a turn only after it has called a CyDo
  tool. Antigravity sometimes cancels the new message along with the turn. Send
  it again.
- **Fork can include more than you selected.** Forking at the reply just before
  a turn Antigravity started also copies that turn's text so far. To leave it
  out, fork before the preceding prompt instead. That gives a clean prefix,
  without that prompt and its reply.

CyDo does not restrict Antigravity's scheduled jobs. For Claude Code, CyDo
offers the scheduling tools only in interactive sessions. An Antigravity daemon
cron job can keep starting turns, and using quota, while the session is alive.
Ending the task stops it.

### Other limitations

- Antigravity does not propagate the ACP `toolCallId` into MCP `tools/call`
  `_meta` (`UncorrelatedMcpAgent`). `Task` calls do not link to their child
  tasks, and blocked CyDo calls do not offer a Background button.
- CyDo does not set `_meta.antigravity.forceAllToolsEager` on the ACP MCP
  entry, so `agy` 1.5.31 exposes `cydo` tools to the model behind its generic
  `call_mcp_tool` wrapper (with an untyped `Arguments` object) rather than
  eager typed tool declarations. CyDo unwraps `call_mcp_tool` for display and
  permission prompts, but the model calls CyDo tools without structural
  argument-schema enforcement.
- Antigravity ACP does not distinguish safety escalations from ordinary
  permission requests. CyDo treats every request as a normal pre-tool check.
- Antigravity serializes access to a conversation with a per-task worker
  lock. Offline exports with `cydo export-html` fail while the task's worker
  is live or loading, until the worker exits.
- CyDo does not enforce a minimum `agy` version.

## Bumping Antigravity (maintainers)

1. Read the upstream release notes for changes to ACP, the session format
   and CLI flags.
2. In the `agy-cli` derivation in `flake.nix`, update `version`, `buildTag`
   and the `sha512` of both the `x86_64-linux` and `aarch64-linux`
   tarballs (for example from `nix store prefetch-file --hash-type sha512`).
3. Re-run the OAuth restart-gate probe (spike 64547), as the comment in
   `flake.nix` says. Also verify the ACP MCP behavior: whether the 3 minute
   timeout still applies, whether `session/new` accepts a per-server timeout,
   and whether `cydo` tools still arrive through `call_mcp_tool`. Check
   whether the new version reports the end of the
   [turns it starts by itself](#turns-antigravity-starts-by-itself). If it
   does, replace CyDo's handling of them with a normal working turn.
4. Run `unittests` and every `e2e-*-agy-*` check, including the native fork
   and undo cases in `agy-fork-undo`. The cut uses undocumented vendor metadata.

   ```bash
   system="$(nix eval --impure --raw --expr builtins.currentSystem)"
   nix build -L ".#checks.$system.unittests"
   nix eval --json ".#checks.$system" --apply builtins.attrNames |
     node -e 'for (const name of JSON.parse(require("node:fs").readFileSync(0, "utf8"))) if (/^e2e-.*-agy-/.test(name)) console.log(name)' |
     xargs -r -I '{}' nix build -L ".#checks.$system.{}"
   ```

5. Update the tested version in this guide and in the changelog.
