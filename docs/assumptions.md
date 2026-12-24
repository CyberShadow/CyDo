# Operating assumptions

These bound what CyDo must handle. A case that violates them is out of scope:
detect it and fail fast where cheap, never add machinery to recover from it.
Cases listed under "Must be handled" are real and in scope.

## General

- **External input never crashes the backend.** Agent output, session files,
  configuration and requests the frontend sends may be rejected, but only
  cleanly and in isolation (e.g. a task's "Failed to load session history"
  diagnostic, or refusing to start on invalid configuration). Only a broken
  internal invariant, i.e. a CyDo bug, may crash the backend.
- **The frontend is trusted, the security boundary is not.** The backend does
  not check each request for frames or values that CyDo's frontend never
  sends, and such requests are out of scope. Some limits still hold for every
  client:
  - **User actions never crash the backend.** Nothing a user does in the
    frontend (typing, clicking, uploading, reloading, switching tabs) crashes
    it. The crash rule above applies.
  - **Unauthenticated clients get only static data.** Without a session they
    reach the static frontend assets and the sign-in flow, nothing else.
  - **No client exceeds the security model.** Not even an authenticated
    client sending hand-crafted requests. For example, if every agent
    definition is sandboxed and `unsandboxed_command_execution` is off, no
    request runs a command outside a sandbox.
- **The WebSocket protocol is internal.** Only the frontend served by the same
  backend speaks it, and it changes freely, without compatibility or changelog
  entries. The protocol fingerprint check rejects a mismatched frontend.
- **Only CyDo writes its database.** A hand-edited database is out of scope.
- **Only CyDo's frontend writes its browser storage.** Hand-edited cache
  records are out of scope.
- **One origin serves one CyDo instance.** Two instances behind the same
  scheme, host and port would share one browser cache.
- **Typed prompts never imitate CyDo framing.** CyDo assumes the user never
  manually types a message that looks like a CyDo-framed system message (e.g.
  `[SYSTEM: Question from task 1 (qid=1)] …`). CyDo treats such text as the
  system message it imitates, including task chips and question-event links.
- **One user at a time.** At most one person is acting on a given task at a
  time. Concurrent conflicting actions from several tabs/clients on the same
  task (e.g. two tabs clicking Undo simultaneously) are out of scope.

## Agent processes (all agents)

- **An agent definition is one account.** Use separate agent definitions for
  separate accounts.
- **CyDo owns the session.** While CyDo runs an agent process for a session,
  only that process writes the agent's session files. CyDo itself rewrites
  them only when no process owns them. Another writer (e.g. a user running the
  agent CLI by hand on the same session) is unsupported.
- **Only CyDo's machinery drives the agent.** CyDo does not pass through
  arbitrary slash commands or control requests. Every control request the
  agent receives comes from CyDo's own code, so every state change it causes
  (e.g. a rewind) is one CyDo asked for. An unsolicited one is an error.
  For Pi, extension commands the user types, and runs and custom messages
  that extensions start, are user-caused and supported. Session replacement
  and tree navigation end the session. Turns that Antigravity starts for its
  own background work are expected, and supported within the limits in
  [`AGY.md`](AGY.md#turns-antigravity-starts-by-itself).
- **Exit is a barrier.** After the process exits and its stdout is drained, no
  more frames arrive; the session files are final.

### Worktree coordination with coverage limits

CyDo admits worktree writers before starting workflow work, delivering inbox events, or allowing a native tool through a supported permission gate. The main checkout is exempt. User actions can start an unadmitted turn. CyDo acquires the worktree before running final checks or sending background-work, unanswered-question and cycle-breaking reminders.

- Native starts on Claude, Codex, Antigravity and Pi lack a host gate. Copilot requests resolved by hooks, OpenCode tools without permission assertions and permission plugins, hooks, compaction, and native agent-to-agent work can bypass admission.
- A worktree probe in an unadmitted WaitUntil turn can write. UnsandboxedCommand can write from an unadmitted turn or alongside a waiting CyDo call in a concurrent Copilot or OpenCode tool batch.
- Subprocesses can outlive their tool calls. On harnesses where CyDo cannot observe background work, jobs must stop writing before the task waits or ends its turn. A background snapshot can arrive after the tool result.
- The sandbox can expose more than the logical worktree key. If a gate-free harness runs native siblings concurrently, these can overlap a waiting CyDo call. The pinned gate-free harnesses serialize such batches.
- An interrupted turn starts no new tool call. A harness that continues while a CyDo call waits does so in a later model step, after a step boundary it reports.
- A gated native tool that is already running holds its grant until it settles. If it waits for output from a task queued for its worktree, it can wait until the tool times out or the user interrupts (L6).

See [Worktree lock](worktree-lock.md) for admission rules and other waits.

## Harness versions and historical data

- **Live communication targets the pinned harness only.** The pin tracks the
  latest release. The stdin/stdout protocol, control requests, mirror frames
  and other live behaviour of other versions are unsupported.
- **Anything a released harness wrote loads and resumes.** A transcript or
  other persisted session file written by any real release loads in CyDo and
  resumes with the pinned harness.
- **Other features on old data are best effort.** Fork, undo, exact rendering
  and similar support for old sessions are worth adding only when cheap.
- **Failed-turn output depends on the harness.** OpenCode and Antigravity can
  report a terminal failure without an output summary for text already shown
  in the transcript. Claude API-error turns report no output.
- **Data no harness version writes is out of scope.** For example, hand-built
  rows with field types or combinations no release emits. Only the crash rule
  under General applies to it.

## Task paths

- **Path inputs stay put under live tasks.** A task's directory, worktree and
  launch directory are derived on demand from its row, its worktree owner's
  row and the current configuration (workspace roots, `task_dir` and any file
  it reads, task types and entry points), plus the Git repository root CyDo
  probed when the project path first entered CyDo (the first result is kept
  for the rest of the server run). Changing any of these, or moving checkouts
  and symlinks, while tasks have sessions may relocate a task when it next
  starts.
  Disabling a checkout entry point or its target task type can move a task
  back to its project directory. Fixing up the affected agent sessions is
  the user's responsibility. CyDo does not record or restore earlier
  locations.

## Task audience

- A task's audience (user-facing, singleton, agentic) is derived from its
  row and the current task types, entry points and singletons. Changing
  those while tasks have sessions can reclassify a task when it next
  starts. Codex keeps the base instructions a thread started with unless
  CyDo sends new ones.

## Agent configuration

- **Agent alias drivers stay put once tasks have history.** Changing an
  alias's driver or removing the alias while tasks that use it have history
  is unsupported. Affected task views may fail fast until their history
  reloads on session stop or server restart.

## Prompt templates

- **Existing prompt template files are readable.** An I/O error while reading
  one during history replay is out of scope and fails the affected request.

## Claude transcript

- **The mirror follows the file.** Claude appends rows to the session file
  before emitting their `transcript_mirror` frames, which arrive in file order
  on one stdout stream. Claude may delete withdrawn rows, including rows it
  already mirrored, by truncating at the row and rewriting what follows or by
  rewriting the whole file in place on the same inode. It emits no removal
  frame and may skip deletion for large files. Starting or resuming a process
  leaves the rows already in the file unchanged. From launch on, the mirror
  carries every row the process appends, in file order and with the file's
  bytes, including frames before `system/init`, minus UUID-less disk-only
  bookkeeping (`api-request*` diagnostics and startup metadata such as
  `atis-latch`), plus any rows later withdrawn. The live feed is the file as
  read before launch followed by the mirror; replay and exit reconciliation
  classify the file itself. When Claude announces a withdrawal, it does so in a later
  UUID-bearing row carrying `retractedMessageUuids`. Byte offsets and row positions can
  change during a live session. Claude changes its transcript in place only
  while its process runs, so CyDo trusts a byte offset into it only when no
  process has owned it since the offset was read. A violation rejects the
  history.
- **A rewind marker follows its `rewind_conversation` response** on stdout,
  and at most one rewind is in flight at a time. A marker with no CyDo rewind
  waiting for it is unsolicited and rejects the history.

## Pi

- **Nothing rewrites CyDo's messages.** Pi echoes and queues every message
  CyDo sends verbatim, apart from its own image notes. Pi's `/skill:` and
  prompt-template expansion of a CyDo-sent message, and extension `input`
  hooks that transform it, are unsupported. The driver ends the session with
  an explanatory error when it sees one.
- **Extensions don't queue user messages into a run.** An extension that
  queues a user message while Pi is running (`sendUserMessage` with
  `deliverAs`) is unsupported until CyDo's server-side outbox owns queued
  messages. CyDo records an explanatory diagnostic and ends the session.
  Starting an extension run while CyDo resends queued messages after an
  Interrupt and overlapping compactions also end the session. Messages Pi
  had accepted but had yet to deliver are lost.
- **No asynchronous or settle-hook session changes.** Replacing the session
  through a saved command context inside an `agent_settled` hook is
  unsupported. Pi never writes that settlement, so the task stays working
  until Kill, a terminating End, or the next message, which ends the session.
  Replacement or tree navigation outside a command or run boundary is
  detected at the next run or command. A message sent before then can land
  in the replaced session or on the new branch.
- **Foreign runs reach `agent_start`.** A run an extension starts that fails
  during preparation, after Pi queued a CyDo message into it, is excluded.
  CyDo's next message ends the session.

## Codex

- **Native start-or-steer.** CyDo sends ordinary input with `turn/start`.
  Codex steers an active regular turn or opens a new turn if it has ended.
  A root turn starts only after the previous root turn ends. Each root turn
  emits `turn/completed` while the app-server lives, although a successor's
  start notification can arrive before the carrier's completion notification.
  An empty turn ID in `turn/interrupt` targets whichever turn is active.

- **Thread release happens before `thread/closed`.** Codex releases a
  thread's writer lock before emitting `thread/closed`.
- **App-server exit releases all locks.** Once `codex app-server` exits, all
  writer locks held by that process are free.
- **Omitted `thread/closed` waits for process exit.** Codex may omit
  `thread/closed` when an unload fails; CyDo waits for app-server exit
  rather than timing out.

## Must be handled

- Arbitrary delay between the agent writing/emitting and CyDo consuming stdout
  (CyDo busy, machine under load).
- Byte-identical rows repeating in a transcript; rows without a UUID.
- Claude removing withdrawn rows from its live transcript (the file can shrink,
  regrow past its old size, or change in the middle).
