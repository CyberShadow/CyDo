# Task Type System

Task types define agent behavior, capabilities, and flow control. Each task
type is a template that determines how an agent approaches work, what tools it
has, and what happens when it finishes.

Concrete definitions are in [task-types.yaml](../defs/task-types.yaml).

Use the [commented task-type template](../source/cydo/cli/init_templates/task-types.yaml)
for the full option reference and a walkthrough for defining a type. The
packaged definitions are the starting point for project and user overrides.

## Configuration packs

A pack groups a task-type overlay with its prompt files. Put each pack in
its own directory under `~/.config/cydo/packs/` for all projects or under
`<project>/.cydo/packs/` for one project. Each pack can contain any of
these paths:

```text
<pack>/
  task-types.yaml
  prompts/
  system_prompts/
```

Prompt-only and YAML-only packs are both valid. Each directory in
`packs/` is active. Move it out of `packs/` or remove it to deactivate
it. To activate a pack shipped under `defs/packs/`, copy or symlink its
directory into `~/.config/cydo/packs/`.

CyDo merges YAML from lowest to highest precedence in this order:

1. Shipped `defs/task-types.yaml`
2. User packs, in lexical directory-name order
3. `~/.config/cydo/task-types.yaml`
4. Project packs, in lexical directory-name order
5. `<project>/.cydo/task-types.yaml`

Mappings merge by key. Later values override earlier scalars and
sequences. A null value (an empty value after the key, `~`, or `null`)
leaves the earlier layer’s value in place. Only `enabled: false` removes
an entry. Prefix pack names with numbers such as `10-` and `20-` to
control their relative order. CyDo logs the YAML layer order and prompt
search path on a successful load. If a layer prevents loading, CyDo logs
a warning and keeps the last successfully loaded configuration for that
project.

`cydo dot`, `cydo dump-context`, `cydo simulate`, and `cydo export-html`
read the same layers as the server and print the load order to stderr.
They use the Git root of the current directory as the project by default.
Pass `--project <path>` to select an existing directory explicitly. Outside
a Git checkout, the commands load only shipped and user layers unless
`--project` is supplied.

For `cydo dump-context`, pass `--workspace <name>` for an exact preview
of that workspace's settings and default agent. Without it, the CLI
approximates workspace selection using the first configured workspace whose
root contains the project. The backend selects the workspace by discovery,
which honors exclusions and workspace order. Pass `--agent <name>` to preview
a configured agent in either case.

### Defaults for all types

`task_type_defaults` sets `disk_cleanup`, `allow_wait_until`, `status_file`
or `memory` for every type that does not set its own value. CyDo merges the
block across the layers above, then applies the result under each type. A
type's own value always wins, even when it comes from a lower layer than the
default. `disk_cleanup` merges field by field.

```yaml
task_type_defaults:
  disk_cleanup: {on_exit: false}
task_types:
  spike:
    disk_cleanup: {on_exit: true}
```

Null inherits, so cancel a default with an explicit value such as
`daily: ""`. Shipped types set few of these fields, but where they do, a
default does not change them: `verify` keeps `memory: true`.

For whether a setting belongs in `config.yaml` or `task-types.yaml`, see
"Which file a setting belongs in" in the
[commented config template](../source/cydo/cli/init_templates/config.yaml).

### Automatic reload

CyDo watches the user `config.yaml`, `task-types.yaml`, and `packs/`.
For each known project it watches `.cydo/task-types.yaml`, `.cydo/packs/`,
and the `.cydo/defs` entry. It also watches each pack's `task-types.yaml`.
User task-type changes reload every project. Project changes reload the
affected project.

The user configuration files and `packs/`, a project's `.cydo` and its
`task-types.yaml` and `packs/` entries, each pack directory, and its
`task-types.yaml` may be symlinks or chains of up to 40 symlinks.
CyDo detects creating, removing, renaming, or retargeting a link in the
chain. It also detects creation, removal, renaming, or replacement at the
final target path, and writes to a watched target file.

Changes to an ancestor or intermediate component of a link's target path
are picked up on the next re-scan triggered by a watched event, or on
restart. In particular, replacing a directory reached through a symlink
target ending in `/..` requires another watched event or a restart.
The same applies to moving or deleting a project root or
`~/.config/cydo`, and to retargeting `~/.config/cydo` itself if it is a
symlink.

CyDo logs a warning when it cannot watch a directory. Changes inside it
are missed until its permissions or its entry in a watched parent change.
CyDo watches the `.cydo/defs` entry for presence. It reads prompt files
when they are used.

### Disabling definitions

Task types, `creatable_tasks` entries, `creatable_entry_points` entries,
`continuations` entries,
`on_yield`, and `user_entry_points` entries support a boolean `enabled`
field that defaults to `true`. Set it to `false` in an overlay to remove
the entry. A higher layer can set it back to `true` to restore the
merged definition.

CyDo checks that `enabled` is a boolean and rejects unknown keys at the
top level of a disabled definition. Its other fields use their defaults
without validation. CyDo checks enabled entries in full, including routes
whose target type is disabled.

Disabling a task type also removes every creatable task, continuation,
`on_yield`, and entry point that targets it. An edge to a name that was
never defined still produces an unknown-type warning. The `blank` type
and entry point must stay enabled. If you disable the integrator's
target type, also set `singletons.integrator.task_type` to `""` to turn
off the singleton, or point it at an available type. A singleton
targeting a disabled type causes a load error.

Generated guidance follows the remaining edges. Override any handwritten
prompts that name a type your pack disables. Existing tasks keep their
stored type and session history and can still send messages or resume
their sessions. Subsequent lookups skip type-specific behavior when the
definition is missing, including prompt wrapping, the model override on
session launch, and automatic continuation on yield. Disk cleanup checks
for such tasks use `task_type_defaults`.

In task-type YAML, `agent`, `model_class`, `unsandboxed_command_execution` and
`status_file` accept Djinja expressions. The
choice of prompt file, `enabled`, and the workflow edges are fixed for
the merged configuration. Use separate packs for setups that need
different wording for different model families.

`agent:` can name a configured agent or pool. A task that requests a pool
gets a concrete member when its first message is sent, or when it is created
as a sub-task or successor. When a running parent creates a child, `parent_agent_type` is the parent's concrete agent name.
A draft that names a pool has no model, effort or sandbox settings. Pick a concrete agent to set them. CyDo evaluates `model_class` with the assigned agent.

A pool can use a built-in driver name such as `claude`, replacing the
synthesized agent. To use that account in the pool for new tasks, configure it
as `claude-main` and list it as a member. Tasks with native history can resume
only while their original name identifies a runnable agent.

Pools can contain other pools and mix agents with different drivers,
permissions, and sandbox settings. For example, the `implementer` pool can list
`members: [claude-main, codex-accounts]`, where `codex-accounts` is a pool of
Codex profiles. Each inner pool proposes a candidate agent using its own
strategy when considered by its parent. In a `score` formula, `member` is
that candidate agent. Round-robin cursors advance only along the chosen path.
An agent reachable through multiple paths can get more turns in a rotation.
Direct members must be unique, and cycles are errors.

List a pool by name in `allowed_agents` to allow selecting it. Direct member
choices require their own entries. A stopped type change or keep-context
continuation can retain an allocated member when the destination allows the
member or a pool containing it. A started task keeps its assigned agent
and can only switch to a concrete agent with the same driver.

A loaded project can veto a global reload if a keep-context cluster has a
conflict under the candidate configuration, has no conflict under the current
configuration, and every literal agent name in that cluster keeps its
kind. Adding or removing a name, or switching it between an agent and a pool,
changes its kind. A single vetoing conflict rejects the whole candidate, even
if other changes would only cause ordinary project catalog errors.

If the global candidate passes, CyDo applies it and handles project catalog
errors as usual. It logs the project error and keeps the previous project catalog.

## Prompt Templates

Configured prompts use [Jinja](https://jinja.palletsprojects.com/) templates
under `prompts/` or `system_prompts/`. CyDo takes the first matching file in
this search order:

1. `<project>/.cydo/defs/`
2. Project pack directories, in reverse lexical order
3. `~/.config/cydo/defs/`
4. User pack directories, in reverse lexical order
5. Shipped `defs/`

A task can override its first-message template (`prompt_template`) or its
role template (`system_prompt_template`). An override replaces the configured
template, or can extend it with `{{ default }}` when a configured template exists.
Overrides render as the server user. Setting an override and using a saved
override require `sandbox.allow_privileged_task_overrides`. After the first
submission is accepted, later messages skip the first-message template.

A file higher up replaces the one below it. To add to a prompt instead of
replacing it, write `{{ default }}` where the prompt from further down should
go:

```markdown
{{ default }}

In this project, run `make check` before every commit.
```

`{{ read_file("path") }}` is the text of a file outside these directories,
taken as it is. The path is absolute or starts with `~`:

```markdown
{{ default }}

{{ read_file("~/notes/landing-workflow.md") }}
```

CyDo rejects the file-loading tags `include`, `import`, `from … import`,
and `extends` in templates. Use `read_file` to insert external file contents
where that helper is available, or `include_prompt` inside
`system_prompts/master.md` and its sections to include files through the prompt
search path.

Use `| trim` to remove leading and trailing whitespace from a string.

All CyDo DJinja templates provide `min(a, b, ...)` and `max(a, b, ...)`.
They return the smallest or largest of one or more positional numbers.
Missing values, non-numeric arguments, and NaN raise an error. For example,
`{{ max(0, min(percent | default(0), 100)) }}` bounds a numeric percentage
between 0 and 100.

Prompt templates, `agent:` and `model_class:` expressions, and sandbox
environment templates also provide `read_file(path)` and `sections(a, b, ...)`.
`sections(...)` strips each positional argument, drops empty strings, and joins
the rest with a blank line (`"\n\n"`).
Project discovery expressions provide `has_entry(name)`, `has_file(name)`
and `has_dir(name)` to check paths relative to the directory being scanned.
Helper names are reserved where available. Helpers take precedence over
same-named macros in function calls, pipe and block filters, `is` tests, and
attribute lookups when the mapping key is missing. Use `{% call %}` to invoke
a same-named macro. Plain variable lookup is unaffected. Avoid naming macros
or variables after helpers.

Keep these DJinja rules in mind when writing expressions:

- Parenthesize membership tests when combining them, as in `(a in b) and (c in d)`.
- Dividing two integers truncates the result. Use a floating-point operand, as in
  `10 / 4.0`.
- Floats render with six significant digits. For example, `1700000000.5`
  renders as `1.7e+09`. Keep Unix timestamp arithmetic in integers.

### System Prompt Master and Sections

`system_prompts/master.md` assembles the system prompt from `role_prompt` and
seven section templates under `system_prompts/master/`. The master applies to
every catalogued type. For types without a role template, `role_prompt` is empty.

The shipped sections are:

- `system_prompts/master/guidance.md` — CyDo task and tool guidance (omitted when `generated_guidance` is empty)
- `system_prompts/master/local_files.md` — linking local files
- `system_prompts/master/commits.md` — referring to commits
- `system_prompts/master/task_links.md` — referring to CyDo tasks
- `system_prompts/master/suggestions.md` — reply suggestions (included when `interactive` and `suggestions` are both set)
- `system_prompts/master/status_file.md` — the task's status file (included when `status_file` is set)
- `system_prompts/master/singleton.md` — reaching the user through AskUserQuestion (included when `singleton_session` is set)

Each section file resolves through the same prompt search path as other
templates. Placing an empty file at a higher-priority layer removes that
section, and writing `{{ default }}` inside a section override extends the
lower-priority section.

The master and its sections receive `task_type`, `tid` (the task ID),
`role_prompt`, `generated_guidance`, `interactive`, `suggestions`,
`status_file`, and `singleton_session` (set for singleton tasks), plus
`output_file` and `output_dir` when set. Role templates also receive
`task_type` and `tid`. To exclude a section for a single task type, gate
`{{ default }}` on `task_type` in a section override:

```jinja
{% if task_type != "blank" %}{{ default }}{% endif %}
```

Inside `system_prompts/master.md` and files it
includes, `include_prompt(name)` resolves `name` through the prompt search path
and renders it with the same variables and helpers. Missing files, absolute
paths, `..` path segments, and recursive includes raise an error. `sections(...)`
joins non-empty stripped sections with blank lines.

## Singletons

The top-level `singletons:` map in `task-types.yaml` defines named tasks that
CyDo starts on demand. The shipped `integrator` singleton lands finished work
on the main branch.

```yaml
singletons:
  integrator:
    task_type: integrator
    prompt_template: prompts/integrator.md
    title: Integrator
    offered_to: interactive
    description: Lands finished work on the main branch.
```

The name is the address passed to `Request(to, message)`. The prompt template
wraps the singleton's first message and the title labels its task in the
sidebar. The description tells callers what to send and what its answer means.
A project overlay can disable a singleton by setting its `task_type` to `""`.

By default, `offered_to: interactive` gives interactive sessions access.
`offered_to: all` includes sub-tasks as well. You can also pass a non-empty
list of task type names (for example `offered_to: [plan_mode, oversee]`) to
offer the singleton only to those types, whether interactive or autonomous.
An overlay value replaces the inherited `offered_to` outright; lists are not
merged, and an empty `offered_to:` inherits the previous audience. A session can request other singletons, and its own type is excluded.
Singleton types are interactive and keep their sessions open. CyDo starts them
through system entry points that are hidden on the new-task page. CyDo does
not flag a singleton for attention when its turn ends.
After a restart, an idle singleton with no work to recover stays stopped
until its next request resumes the same session.

CyDo routes each request to the newest unarchived singleton task in the
caller's project and workspace, starting one if needed. The caller waits
for the singleton's `Answer`. A singleton has no parent: its type's `agent:`
expression sees the workspace's default agent as `parent_agent_type`, so
which task happened to send the first request does not decide its agent.
To replace a singleton, stop and archive its
task. The next request starts a fresh one.

See the [generated task-type template](../source/cydo/cli/init_templates/task-types.yaml)
for the complete example and singleton field reference.

A singleton can receive questions while blocked in a CyDo tool call. Long
work should run in sub-tasks or background commands so it can keep receiving
requests. The integrator follows the project's instructions for checking and
landing work.

### Stewards

A singleton with a non-blank `steward_domain` is a steward. No steward
singleton is shipped; define stewards in a user or project overlay using the
shipped `steward` task type and `prompts/steward.md`:

```yaml
singletons:
  docs_steward:
    task_type: steward
    prompt_template: prompts/steward.md
    title: Documentation steward
    offered_to: [plan_mode, oversee]
    steward_domain: |
      User-facing documentation: README, docs/, config template comments, and
      changelog fragments. Consult on changes that add or alter user-visible
      behaviour, configuration, or CLI.
```

Stewards use ordinary `offered_to` filtering. Set
`offered_to: [plan_mode, oversee]` so `plan_mode` consults stewards on plans
before presenting them to the user and `oversee` consults them on commits
after review and verify pass. Plan sub-tasks, `decompose`, and implementers
are not offered stewards, and direct-edit types (`write_mode`, `isolated`,
`conversation`) are left to user review unless you add them to the list. Avoid
`offered_to: interactive` for stewards: singleton types count as interactive
because they start through system entry points, so `interactive` would offer
the steward to other singletons such as `integrator`.

When a session is offered stewards, CyDo renders them in a `## Stewards`
section backed by `system_prompts/stewards.md` (overridable in user or project
`defs/`) and sets the `stewards` prompt variable so role prompts such as
`oversee.md` include steward consultation steps. `description` is optional for
stewards; if provided, it is appended to the steward's guidance entry. Setting
`steward_domain: ""` in an overlay only clears the steward guidance for
callers (moving the entry to `## Singletons` and requiring a non-blank
`description`). The singleton still starts with its configured `task_type` and
`prompt_template`, so to turn it into a different ordinary singleton the
overlay must also set `task_type`, `prompt_template`, and `description`; set
`task_type: ""` to disable it entirely.

On commit requests, a steward can contribute commits (such as documentation or
checks for its domain) by creating a detached scratch worktree under its task
directory, committing there, removing the scratch worktree before answering,
and returning `base..tip` SHAs. The requester applies them right away with
`git cherry-pick <base>..<tip>` (or has its implement sub-task do so when the
requester is read-only). For upkeep independent of in-flight work, a steward
uses `CreateWorktree` (or `execute`) and submits to `integrator`.

Each steward keeps an in-flight ledger at `{{output_dir}}/ledger.md`. Its
`steward_domain` is read only when the steward task starts; to apply a changed
domain, archive the steward task so the next request starts a fresh one (with
a new, empty ledger). Durable domain knowledge belongs in the repository as
commits.

## Creating user tasks

A task type can list named user entry points under
`creatable_entry_points`. Each edge can override the entry point's
description in the CreateTask tool. Disabling an entry point also
removes edges that target it. At most one enabled edge per task type can
set `default: true`. A pack overlay that moves the default between
enabled edges must set `default: false` on the old edge and
`default: true` on the new edge. CyDo ships with `agentic` as the
default edge for `blank`, `conversation`, `plan_mode`, `bug_mode`,
`write_mode`, `configure`, `isolated`, `integrator`, and `steward`.

CreateTask creates an independent top-level task. It defaults to a
draft in the caller's project. If the call omits `entry_point`,
CreateTask uses the caller's edge marked `(default)` in the tool
description. If the caller has no default edge, `entry_point` is
required. The selected entry point must exist in the target project.
The target workspace supplies the default agent. The tool can start
a task immediately only in the caller's workspace.

CyDo records the creator in `creator_tid` and links to that task from
the created task's header.

On a stopped task, the task details panel lets you switch to another configured agent that uses the same driver. If the task has a saved session, the new agent must use the same native history location. The change takes effect when you resume. Isolation changes must also preserve the native history location of a saved session.

On a stopped interactive task that has started, use the Task type section of the task details panel to choose another interactive type. Destinations that require a worktree are available only when the task already has one. Overrides follow the SwitchMode carry rules, and the original entry point stays fixed. CyDo sends no message to the agent. On resume, the agent receives the new type's system prompt and tools. Codex cannot change type because it cannot receive a new system prompt on resume.

## Sandbox Paths

Use `sandbox.paths` to configure mounts by path. Global, agent, and workspace
settings apply in that order. A later declaration for the same path replaces
the earlier one.

| Mode | Effect |
| --- | --- |
| `ro` | Bind host content read-only with device access disabled. |
| `rw` | Bind host content read-write with device access disabled. Task read-only changes this to `ro`. |
| `always_rw` | Bind host content read-write even in read-only tasks, with device access disabled. |
| `dev` | Bind a host character device, block device, or directory read-write with device access enabled. Host permissions govern device and file access. |
| `tmpfs` | Overlay the path with a writable temporary filesystem. |
| `empty_dir` | Hide host content behind a read-only empty directory. |
| `empty_file` | Hide host content behind a read-only empty file. |

A `dev` declaration follows symlinks to the physical path at launch and
recreates the configured symlink in the sandbox. CyDo warns and skips missing
paths. Discovery read-only and exact read-only caps turn `dev` into `ro`,
which makes device nodes visible but unopenable. With
`isolate_filesystem: false`, the host filesystem already exposes device nodes,
so `dev` has no effect.

### GPU access

For AMD ROCm or HIP, expose the render node and `/dev/kfd` with `dev`.
Mount `/sys` read-only so the runtime can follow topology symlinks. For
Mesa or Vulkan, expose the render node and sysfs, including `/sys/dev/char`
and `/sys/bus/pci`. On NixOS, also expose `/run/opengl-driver` read-only
for the driver files. For example, an AMD workspace on NixOS can use this
configuration.

```yaml
sandbox:
  paths:
    /dev/dri/renderD128: dev
    /dev/kfd: dev
    /sys: ro
    /run/opengl-driver: ro
```

For NVIDIA, expose the relevant GPU node (such as `/dev/nvidia0`),
`/dev/nvidiactl`, `/dev/nvidia-uvm`, `/dev/nvidia-uvm-tools`, and
`/dev/nvidia-caps` with `dev`. The host must provide the UVM nodes before
launch because the sandbox cannot run setuid `nvidia-modprobe`.
The sandbox's proc mount provides `/proc/driver/nvidia`.

The host user needs permission to open the devices. Host supplementary
groups and device ACLs still apply. The sandbox's `/etc/group` lists only the
primary group, so tools such as `rocminfo` may warn about group membership
even when the user can open the device.

## Read-Only Mode

When `read_only: true`, the sandbox mounts the project directory as read-only
by default (`ro` instead of `rw`). The agent keeps all tools, including Bash,
Write, and Edit. The kernel denies writes on read-only mounts. Paths declared
`always_rw` or `dev` stay writable where host permissions allow, including
ordinary files under directories mounted with `dev`. A writable `/tmp` is
available for scratch work.

This enforces role discipline (plan agents don't accidentally implement, review
agents don't make fixes) while still allowing agents to run commands, compile
code, or write throwaway test programs to verify theories.

At the sandbox-path level, task read-only is a transform that runs after
declarations and before agent requirements. It changes declared/effective
ordinary `rw` to `ro` and preserves masks (`tmpfs`, `empty_dir`, and
`empty_file`). Task read-only keeps `dev` just as it keeps `always_rw`. A
read-only task still has access to the device. Later exact agent, task, Git, MCP,
or memory requirements can restore a task-reduced compatible write or create a
child mount beneath an ancestor mask. Exact hard caps for the base and active
worktrees remain read-only. An exact explicit user `ro` or mask at a mandatory
write key fails with both origins instead of being silently overwritten.

A task type is **tree-read-only** if `read_only: true` and every non-forking
descendant type is also read-only. CyDo uses this to enforce worktree safety:
spawning a non-tree-read-only sub-task on a worktree that already has an alive
writer is rejected with an error. Fork edges are always safe (they create an
isolated worktree).

## Unsandboxed Commands

Set `unsandboxed_command_execution` to control the `UnsandboxedCommand` tool,
which runs a command in the user's shell on the host, outside the sandbox:

- `no` omits the tool, and calls are rejected.
- `ask` offers it, and the user must approve each call.
- `yes` offers it, and calls run without approval.

CyDo never offers this tool when both filesystem and process isolation are
disabled for the task.

The field accepts a Djinja expression with `task_type` and `interactive`. It
defaults to `ask` for interactive task types and `no` for sub-agents. Operator
config can override it in the shared, agent, and workspace sandbox settings, in
that order; there the expression also sees `default`, the task type's verdict.

The sandbox and this verdict guard against accidental host damage, such as an
agent deleting the wrong directory. They do not form a trust boundary against
a malicious agent. `yes` therefore makes sense on a trusted local setup, for
task types that routinely need host tooling the sandbox blocks (nix builds,
system package queries, talking to local services), where per-call prompts
would only cause approval fatigue. Keep `ask` or `no` when working on untrusted
repositories or prompts, or on a shared machine.

## Project Memory

Every task type with `memory: true` has the contents of `MEMORY.md`
prepended to its first user message, wrapped by the preamble at
`defs/system_prompts/memory_preamble.md`. The default is `false` — a
task type must explicitly opt in. Memory is read once at task start; a
mid-session write is visible to future tasks, not to the writer's own
current session.

In the production config, only `verify` opts into memory injection.

When injection is enabled and `MEMORY.md` does not yet exist, CyDo
creates it as an empty file on demand. An empty or whitespace-only
`MEMORY.md` renders as the placeholder `(Memory is currently empty.)`
rather than an empty block.

The directory `<repoPath>/.cydo/memory/` is sandbox-writable for all
task types — including those with `memory: false` and read-only ones —
via an `always_rw` carve-out. Worktree-bound tasks reach the canonical
store via the absolute path that the preamble exposes as `{{memory_dir}}`.

See `docs/memory.md` for content conventions.

## Flow Control

A user entry point starts an interactive session. Interactive sessions can
change roles through keep-context continuations while retaining the current
conversation. They can delegate work and remain available to the user.

A child tool starts a separate task with its own prompt. The caller receives
its result and decides whether to retry, delegate more work, or proceed. A
handoff ends the current task and starts a successor. Tasks reachable from a
user entry point through keep-context transitions must remain interactive.

The shipped workflow lets a conversation delegate planning and execution.
Execution can decompose a large request or pass a focused change to an
overseer. The overseer delegates implementation, review, and verification
and feeds objections back to the implementer. See the shipped definitions
for the actual edges and the instructions each task receives.

The server does not enforce the `max_turns` setting as a runtime limit.
