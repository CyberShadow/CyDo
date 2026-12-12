<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-banner-dark.webp">
    <source media="(prefers-color-scheme: light)" srcset="docs/logo-banner-light.webp">
    <img alt="CyDo — UI and orchestration for AI coding agents" src="docs/logo-banner-dark.webp" width="520">
  </picture>
</p>

<p align="center">
  <em>UI and orchestration for AI coding agents</em>
</p>

---

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/main-page-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/main-page-light.png">
    <img alt="Welcome page with project overview and active sessions" src="https://files.cy.md/CyDo/docs/screenshots/main-page-dark.png" width="800">
  </picture>
</p>

## What is this?

CyDo provides a browser-based control plane for running multiple AI coding agents in parallel.
Instead of interacting with one agent at a time in a terminal, you get:

- **An enhanced experience with your existing subscription** — CyDo wraps the official agent CLIs (Claude Code, Codex, Copilot) rather than replacing them.
  This means:

  - **No API key required** — use your existing Claude Code, Codex, or Copilot subscription as-is.
  - **No account risk** — CyDo runs the real, unmodified agent binaries.
    It doesn't impersonate official software or make direct API calls on your behalf, so there's no risk of violating terms of service.
  - **Always up to date** — when the underlying CLI updates, you get new features and fixes automatically.
    CyDo talks to the agent over its documented streaming protocol, not internal APIs.

- **Multi-session management** — Run multiple agent sessions concurrently from a single interface.
  A sidebar lets you easily switch between sessions, see their status, and steer any of them in real time.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/conversation-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/conversation-light.png">
    <img alt="Conversation view with live streaming, suggestions, and task sidebar" src="https://files.cy.md/CyDo/docs/screenshots/conversation-dark.png" width="800">
  </picture>
</p>

- **Simple model** — One issue → one task → one session → one Git worktree.
  No learning curve - you will be productive right away.

- **Agentic workflows** — CyDo comes pre-configured with a set of single-purpose tasks.
  The agentic flow diagnoses bugs, creates reproducers, carefully plans out large changes,
  runs spikes to confirm feasibility, decomposes large plans, reviews and verifies implementation outputs automatically.
  Everything is fully observable, and sub-tasks are directly steerable.

  - **Not interested?** No problem: the blank, direct, and isolated task types provide a more classic experience.
  - **Not satisfied?** Everything is defined using a YAML-driven task type system; customize or replace at your leisure.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/new-task-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/new-task-light.png">
    <img alt="New task view with task type selector and agent picker" src="https://files.cy.md/CyDo/docs/screenshots/new-task-dark.png" width="800">
  </picture>
</p>

- **Cross-task communication** — Tasks can send questions to their parents and children and receive answers through Ask/Answer tools, keeping related work coordinated without leaving the workflow.

- **Sandbox isolation** — Agent sessions run inside [bubblewrap](https://github.com/containers/bubblewrap) sandboxes with configurable read-only and read-write filesystem paths.
  Agents can't escape their workspace.

- **Git worktree isolation** — Tasks that produce code changes run in their own git worktrees.
  Changes stay isolated until explicitly pulled into the main tree, so parallel agents never conflict.

- **Rich rendering** — Syntax-highlighted code blocks (via Shiki), ANSI color rendering for terminal output, Markdown with Mermaid diagrams, and structured tool call display.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/tool-calls-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/tool-calls-light.png">
    <img alt="Tool calls: file edits, bash commands, and search results" src="https://files.cy.md/CyDo/docs/screenshots/tool-calls-dark.png" width="800">
  </picture>
</p>

- **No lock-in** — CyDo sessions are regular terminal sessions, and are stored in the agent's native format.
  Sessions you create in CyDo show up in the official CLI, and CLI sessions can be imported into CyDo. Use both interchangeably.

- **Cross-session search** — Find tasks across all workspaces and sessions.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/search-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/search-light.png">
    <img alt="Search popup with results across workspaces" src="https://files.cy.md/CyDo/docs/screenshots/search-dark.png" width="800">
  </picture>
</p>

- **Resilient** — Backend restarts preserve all sessions.
  In-progress working agents are resumed automatically.
  Message and task drafts are persisted server-side, and synced across all clients.
  The UI reconnects automatically, and picks up where you left off.

- **Inline file viewer** — View file contents and diffs directly in the conversation without leaving the UI.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/file-viewer-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/file-viewer-light.png">
    <img alt="Inline file viewer with syntax-highlighted diff" src="https://files.cy.md/CyDo/docs/screenshots/file-viewer-dark.png" width="800">
  </picture>
</p>

- **Multi-agent support** — Not locked to a single AI provider.
  Supports Claude Code, OpenAI Codex, GitHub Copilot CLI, and Pi as agent backends, selectable per workspace or task.

- **Export to HTML** — Export any task (and its subtask tree) as a single compact HTML file
  for sharing or archival.

- **Mobile-friendly** — Responsive layout with a slide-out sidebar for use on phones and tablets.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-main-page-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-main-page-light.png">
    <img alt="Mobile welcome page" src="https://files.cy.md/CyDo/docs/screenshots/mobile-main-page-dark.png" height="400">
  </picture>
  &nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-new-task-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-new-task-light.png">
    <img alt="Mobile new task view" src="https://files.cy.md/CyDo/docs/screenshots/mobile-new-task-dark.png" height="400">
  </picture>
  &nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-conversation-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-conversation-light.png">
    <img alt="Mobile conversation view" src="https://files.cy.md/CyDo/docs/screenshots/mobile-conversation-dark.png" height="400">
  </picture>
  &nbsp;&nbsp;
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-sidebar-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="https://files.cy.md/CyDo/docs/screenshots/mobile-sidebar-light.png">
    <img alt="Mobile sidebar with task tree" src="https://files.cy.md/CyDo/docs/screenshots/mobile-sidebar-dark.png" height="400">
  </picture>
</p>

- **Strongly tested** — CyDo's integration test suite runs against the real software (the official, unmodified Claude Code / Codex / Copilot binaries), mocking only the AI inference API servers.

## Task Type System

CyDo uses a declarative YAML-based task type system (`defs/task-types.yaml`) that defines agent roles, their capabilities, and how work flows between them:

| Role | Purpose |
|------|---------|
| <img src="docs/icons/conversation.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**conversation** | Interactive session — plans, delegates, reviews via sub-agents |
| <img src="docs/icons/bug.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**bug** | Investigate and diagnose a bug report |
| <img src="docs/icons/reproduce.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**reproduce** | Create a minimal bug reproducer for fail-first development |
| <img src="docs/icons/plan.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**plan** | Designs implementation plans by reading the codebase |
| <img src="docs/icons/spike.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**spike** | Prototype in a disposable worktree to test feasibility |
| <img src="docs/icons/triage.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**triage** | Decides whether to implement directly or decompose into sub-tasks |
| <img src="docs/icons/implement.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**implement** | Executes a plan in an isolated worktree, produces commits |
| <img src="docs/icons/review.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**review** | Code review against the original plan |
| <img src="docs/icons/verify.svg" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;**verify** | Adversarial testing — tries to break the implementation |

Task types control which sub-tasks an agent can create,
what model class to use, whether the session is read-only, and what output it produces.
Continuations define state machine transitions between types.

Task type definitions are customizable and extensible with per-project or global personal overrides.

## Support Matrix

### Agent support

| Agent                                                                                                                                                                                            | Status             |
|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|--------------------|
| <img src="https://www.google.com/s2/favicons?domain=claude.ai&sz=32"         width="16" height="16" align="absmiddle"> &nbsp;&nbsp;[Claude Code](https://docs.anthropic.com/en/docs/claude-code) | ✅ Fully supported |
| <img src="https://www.google.com/s2/favicons?domain=openai.com&sz=32"        width="16" height="16" align="absmiddle"> &nbsp;&nbsp;[OpenAI Codex CLI](https://github.com/openai/codex)           | ✅ Fully supported |
| <img src="https://www.google.com/s2/favicons?domain=github.com&sz=32"        width="16" height="16" align="absmiddle"> &nbsp;&nbsp;[GitHub Copilot CLI](https://github.com/github/copilot-cli)   | 💥 Experimental    |
| [Pi](docs/PI.md) | 💥 Experimental |
| <img src="https://www.google.com/s2/favicons?domain=opencode.ai&sz=32"       width="16" height="16" align="absmiddle"> &nbsp;&nbsp;[OpenCode](https://github.com/sst/opencode)                   | ⏳ Planned         |
| <img src="https://www.google.com/s2/favicons?domain=gemini.google.com&sz=32" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;[Gemini CLI](https://github.com/google-gemini/gemini-cli)     | ⏳ Planned         |

### OS support

| Platform                                                                                                                                   | Status             |
|--------------------------------------------------------------------------------------------------------------------------------------------|--------------------|
| <img src="https://www.google.com/s2/favicons?domain=kernel.org&sz=32"    width="16" height="16" align="absmiddle"> &nbsp;&nbsp;Linux / WSL | ✅ Fully supported |
| <img src="https://www.google.com/s2/favicons?domain=microsoft.com&sz=32" width="16" height="16" align="absmiddle"> &nbsp;&nbsp;Windows     | ⏳ Planned         |
| <img src="https://www.google.com/s2/favicons?domain=apple.com&sz=32"     width="16" height="16" align="absmiddle"> &nbsp;&nbsp;macOS       | ⏳ Planned         |

## Running

### Prebuilt binary

On Linux x86-64:

```bash
curl -fsSL https://github.com/CyberShadow/CyDo/releases/latest/download/cydo-linux-x64.tar.gz | tar xz
cydo/cydo init
cydo/cydo
```

Make the runtime tools for the features you use available on the server's `PATH`.

- `bwrap` (Bubblewrap) for sandboxed agents. On Ubuntu 24.04 and later, use the distro's system `bwrap`
  with an active AppArmor profile that permits unprivileged user namespaces.
- `git` for Git operations.
- `claude`, `codex`, or `copilot` for the corresponding agent.
- `heif-dec` and `jpegtran` for optional [HEIC conversion](#heic-attachments).

Without a tool, the feature that needs it is unavailable.

### Via Nix

1. Install Nix, e.g. using the [Determinate Nix Installer](https://determinate.systems/nix-installer/).
2. Install the documented first-run configuration: `nix run github:CyberShadow/CyDo -- init`.
3. Start CyDo: `nix run github:CyberShadow/CyDo`.

For a persistent installation, run `nix profile add github:CyberShadow/CyDo`.
Run `cydo init` on first use and `cydo` to start. To update, run
`nix profile upgrade CyDo`.

### From source

Install a [D compiler](https://dlang.org/download.html), [Dub](https://dub.pm/),
Node.js, and npm. Then build and start CyDo:

```bash
git clone https://github.com/CyberShadow/CyDo.git
cd CyDo
dub build
npm --prefix web ci
npm --prefix web run build
build/cydo init
build/cydo
```

### HTML and SVG previews

CyDo renders agent-written HTML and SVG from a separate hostname that never
receives CyDo's cookies. On `localhost`, previews work without setup.

For remote access, create a DNS name such as `cydo-content.example.net`. Prefer a
separate registrable domain. A same-site subdomain also works with CyDo's
host-only cookies. Forward both hostnames to the same backend, preserving each
original `Host` header. Make sure your TLS certificates cover both names.
Start CyDo with `CYDO_CONTENT_HOST=cydo-content.example.net`. Without a configured
content host, remote HTML and SVG are available as source.

### Running as a user service

The flake's `service` package is a systemd user unit for the build it is in,
together with the `cydo` CLI. Build it to an out-link, which keeps it from
being garbage-collected, and link the unit through it once:

```bash
nix build -o ~/.local/state/cydo-unit .#service
ln -s ~/.local/state/cydo-unit/cydo.service ~/.config/systemd/user/
mkdir -p ~/.config/systemd/user/default.target.wants
ln -s ../cydo.service ~/.config/systemd/user/default.target.wants/
systemctl --user daemon-reload && systemctl --user start cydo
```

`systemctl enable` would link the store file itself, which the next build
leaves behind. To update, run the `nix build` line again, then
`systemctl --user daemon-reload && systemctl --user restart cydo`.
Use `~/.local/state/cydo-unit/bin/cydo` for CLI commands such as
`cydo passwd`.

Set environment variables such as `CYDO_LISTEN_ADDRESS` or `CYDO_TLS_CERT`
in a drop-in, `~/.config/systemd/user/cydo.service.d/local.conf`:

```ini
[Service]
Environment=CYDO_LISTEN_ADDRESS=*
Environment=CYDO_TLS_CERT=/path/to/fullchain.pem CYDO_TLS_KEY=/path/to/key.pem
```

Uncaught errors are logged with a stack trace. Read the log with
`journalctl --user -u cydo`. As a user service, CyDo can apply the
`sandbox.memory` and `total_agent_memory` limits from `config.yaml`.
With memory limits enabled, CyDo can automatically resume tasks after a
recognized memory kill and uses the overridable `prompts/memory_kill_resume.md`
template for the resume message.

### Running under systemd

Start CyDo with `cydo server --no-resume-tasks` to leave interrupted tasks
paused after a restart. Choose **Resume** on a paused task to start its
agent again. For a systemd user unit, use a drop-in with an empty
`ExecStart=` followed by the unit's CyDo executable and
`server --no-resume-tasks` on a new `ExecStart=` line.

The `service` unit above already uses these settings. For your own unit, set
`KillMode=mixed` and `TimeoutStopSec=infinity` in the service's
`[Service]` section. On stop, systemd sends SIGTERM to the CyDo backend,
which asks its agents to exit and waits for them. If an agent stalls during
shutdown, run `systemctl kill --kill-whom=main --signal=SIGTERM cydo.service`
to send the second signal and have CyDo force-kill the remaining agents.

When signalling CyDo directly, send SIGTERM to the backend PID only.

### HEIC attachments

On Linux, CyDo discovers `heif-dec` with the libde265 decoder, `jpegtran`,
and `bwrap` on the server's `PATH`. The Nix package supplies these tools.
CyDo checks the converter at startup and reports a reason when conversion
is unavailable. HEIC files containing multiple images are unsupported.

By default, the converter runs in Bubblewrap with read-only runtime mounts.
If both global `sandbox.isolate_filesystem` and `sandbox.isolate_processes`
are set to `false`, CyDo runs the two image tools directly without needing
`bwrap`.

### Development setup

Run `nix develop` to get the build dependencies and
`git config core.hooksPath .githooks` to gate updates of master on the full test suite.
Use the build steps above for first-run setup. `dub run` starts the backend at
http://localhost:3940. Set the sign-in password with `build/cydo passwd`.
For frontend hot reload, use `npm --prefix web run dev`.
Frontend dev, build, export build and test commands generate the protocol types
from the shared D definitions. Run `npm --prefix web run generate` before using
an editor or `tsc` in a fresh worktree. Run the full test suite with `nix flake check`.

## Configuration

CyDo reads `~/.config/cydo/config.yaml` and `~/.config/cydo/task-types.yaml`.
Run `cydo init` to generate fully commented versions. If you already have
configuration, see the [config.yaml template](source/cydo/cli/init_templates/config.yaml)
and the [task-types.yaml template](source/cydo/cli/init_templates/task-types.yaml).
For Pi setup and agent configuration, see the [Pi guide](docs/PI.md).
Run `cydo --help` for commands and see [docs/](docs/) for further documentation.

Claude and Codex report plan usage in the sidebar. Codex requires a ChatGPT
sign-in in the agent's `CODEX_HOME`. API-key sessions show no plan usage.
Usage is tracked per agent definition. Agents that share a profile but use
different accounts each show their own usage. Antigravity reports quota only
for its default profile. Claude agents whose account comes only from the
`CLAUDE_CODE_OAUTH_TOKEN` environment variable cannot be polled. They show
five-hour and weekly usage from the rate-limit events of their turns, without
per-model weekly limits.

Supported sessions poll at session start. While the session is live, Claude
defaults to `{turns: 1, timespan: {minutes: 20}}` and Codex defaults to
`{timespan: {minutes: 20}}`. Under `agents:`, set `usage_polling_period`
to a different turn count, duration, or both. Set
`usage_polling_period: never` to disable polling, which suits agents using
only `CLAUDE_CODE_OAUTH_TOKEN`.

### Agent pools

An `agents:` entry can name a pool of configured agents. Use the pool name
in `default_agent`, in a task type's `agent:`, or when selecting an agent
for a new task. CyDo chooses a member at the task's first session start.
The task keeps that member for subsequent sessions.

Use the pool name in workspace and task type `allowed_agents` lists to
permit choosing the pool. To allow choosing a member directly, list that
member by name. When an allocated task changes type or continues in the same
session, it can keep its concrete agent if the destination allows that agent
or a pool containing it.

```yaml
agents:
  claude-work:
    driver: claude
    sandbox: {env: {CLAUDE_CONFIG_DIR: ~/.claude-work}}
  claude-home:
    driver: claude
    sandbox: {env: {CLAUDE_CONFIG_DIR: ~/.claude-home}}
  claude-rotate:
    pool:
      members: [claude-work, claude-home]
      strategy: round_robin
default_agent: claude-rotate
```

Members need the same driver, permissions, and sandbox settings apart from
`env`. A pool can have its own `display_name`. A pool name must differ from
every built-in driver name, and its members must be runnable agent names.

- `round_robin` cycles through members in order. A restart resets the cycle.
  Reload keeps the cursor when the strategy and ordered member list stay the same.
- `least_recently_used` chooses an unused member first, then the member whose
  most recent task activity is oldest. Activity within the same second is
  compared at full precision. Member order breaks ties.
- `score` renders a required `score_formula` template for each member and
  chooses the highest finite number. Member order breaks ties. Every member
  must use Claude or Codex and have polling enabled.

This example uses the lowest headroom across the limits that apply to the
task's model. When exhausted, it prefers the member whose blocking limits reset
soonest.

```yaml
strategy: score
score_formula: |-
  {%- set ns = namespace(headroom=100, blocked=now) -%}
  {%- for r in rows -%}
    {%- set h = 0 if r.status == 'rejected' else r.headroom | default(100) -%}
    {%- set ns.headroom = min(ns.headroom, h) -%}
    {%- if h <= 0 -%}{%- set ns.blocked = max(ns.blocked, r.resets_at | default(now + 604800)) -%}{%- endif -%}
  {%- endfor -%}
  {{ ns.headroom if ns.headroom > 0 else now - ns.blocked }}
```

| Variable | Value |
| --- | --- |
| `member`, `driver` | Member agent name and driver name |
| `model_class`, `model` | The class and resolved model for this member |
| `now`, `last_used` | Unix seconds. `last_used` is none for an unused member |
| `rows` | Applicable limits in provider report order |
| `r.id`, `r.label` | Provider limit ID and display label |
| `r.kind` | Measure kind, currently `percent` |
| `r.utilization`, `r.headroom` | Percentage used and percentage left, or none |
| `r.resets_at` | Reset time in Unix seconds, or none |
| `r.period` | Limit period in seconds, or none |
| `r.observed_age` | Seconds since CyDo observed the limit |
| `r.status` | `allowed`, `warning`, `rejected`, or `unknown` |

This formula handles weekly-only accounts, accounts with five-hour and weekly
limits, and any model-specific limits that apply. Usage is unknown after a
reset or when the provider supplies a limit without a value. The example uses
`default(100)` to give these rows full headroom and scores a member with no
known limits at 100. Use `default(50)` to score rows with unknown usage more
cautiously.

Division between integers truncates, and rendered floats keep six significant
digits, so keep timestamps in integer arithmetic.
The tags `include`, `import`, `from … import`, and `extends` are unavailable
in CyDo templates. To insert a file, use `read_file` where it is available.
See the [template helper reference](docs/task-types.md#prompt-templates).

To retire a member, first remove it from `members`. Keep its `agents:`
entry until the tasks assigned to it finish.

## Project Status

CyDo is under active development. The current implementation covers phases 1-9 of the [roadmap](docs/VISION.md):

- [x] Web UI with real-time streaming
- [x] Multi-session management
- [x] SQLite persistence
- [x] Workspace discovery and bubblewrap sandboxing
- [x] Custom MCP tools for sub-task creation
- [x] YAML-driven task type system
- [x] Git worktree isolation
- [x] Continuations (automatic successor task spawning)
- [x] Inter-task communication (child-parent clarification)
- [ ] Steward review agents
- [ ] Merge train (CI queue with conflict handling)

## License

CyDo is licensed under the Mozilla Public License 2.0. See [LICENSE](LICENSE).
