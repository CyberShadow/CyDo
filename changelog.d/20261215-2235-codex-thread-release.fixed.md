Codex tasks no longer fail to resume with an active writer error after a stop, mode switch, undo or fork

CyDo now waits until Codex has actually released a thread before treating its session as ended or a fork as ready. Previously, follow-ups that resumed the thread right away could fail with `thread ... already has an active writer` or `thread ... is closing`. Examples are a subtask's pre-yield check, a mode switch, an undo of a running task, forking, or a queued follow-up message. A Codex task can now take a moment longer to show as stopped.
