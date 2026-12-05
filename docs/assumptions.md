# Operating assumptions

These bound what CyDo must handle. A case that violates them is out of scope:
detect it and fail fast where cheap, never add machinery to recover from it.
Cases listed under "Must be handled" are real and in scope.

## General

- **One user at a time.** At most one person is acting on a given task at a
  time. Concurrent conflicting actions from several tabs/clients on the same
  task (e.g. two tabs clicking Undo simultaneously) are out of scope.

## Agent processes (all agents)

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
