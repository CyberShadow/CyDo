Writable sub-tasks can no longer run in the main checkout

CyDo refuses to create a writable child in the main checkout, including successors created by Handoff or an on-yield continuation. If your task-type overlay delegates work there, remove the edge or set its worktree mode to `require` or `fork`. A top-level task in a Git checkout can also call `CreateWorktree` before delegating via `inherit` if its workflow can reach a `require` edge. The shipped `write_mode` no longer delegates to `work`.
