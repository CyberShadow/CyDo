# Operating assumptions

These bound what CyDo must handle. A case that violates them is out of scope:
detect it and fail fast where cheap, never add machinery to recover from it.
Cases listed under "Must be handled" are real and in scope.

## General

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
- **Exit is a barrier.** After the process exits and its stdout is drained, no
  more frames arrive; the session files are final.
- **The pinned CLI version defines live behaviour.** Older transcripts need
  only replay correctly.

## Task paths

- **Path inputs stay put under live tasks.** A task's directory, worktree and
  launch directory are derived on demand from its row, its worktree owner's
  row and the current configuration (workspace roots, `task_dir` and any file
  it reads, task types and entry points), plus the Git repository root CyDo
  probed for the project. Changing any of these, or moving checkouts and
  symlinks, while tasks have sessions may relocate a task when it next starts.
  Disabling a checkout entry point or its target task type can move a task
  back to its project directory. Fixing up the affected agent sessions is
  the user's responsibility. CyDo does not record or restore earlier
  locations.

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
  frame and may skip deletion for large files. The mirror contains the file's
  rows in order, minus disk-only `api-request*` diagnostics, plus any rows
  later withdrawn. When Claude announces a withdrawal, it does so in a later
  row carrying `retractedMessageUuids`. Byte offsets and row positions can
  change during a live session. Claude changes its transcript in place only
  while its process runs, so CyDo trusts a byte offset into it only when no
  process has owned it since the offset was read. A violation rejects the
  history.
- **A rewind marker follows its `rewind_conversation` response** on stdout,
  and at most one rewind is in flight at a time.

## Pi

**Nothing rewrites CyDo's messages.** Pi echoes and queues every message
CyDo sends verbatim, apart from its own image notes. Pi's `/skill:` and
prompt-template expansion of a CyDo-sent message, and extension `input`
hooks that transform it, are unsupported. The driver ends the session with
an explanatory error when it sees one.

## Codex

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
