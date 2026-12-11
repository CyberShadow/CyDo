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

## Claude transcript

- **The mirror follows the file.** Claude appends rows to the session file
  before emitting their `transcript_mirror` frame, frames arrive in file order
  on one stdout stream, and mirror rows are the file's rows in order minus the
  disk-only `api-request*` diagnostics. A violation rejects the history.
- **A rewind marker follows its `rewind_conversation` response** on stdout,
  and at most one rewind is in flight at a time.

## Must be handled

- Arbitrary delay between the agent writing/emitting and CyDo consuming stdout
  (CyDo busy, machine under load).
- Byte-identical rows repeating in a transcript; rows without a UUID.
