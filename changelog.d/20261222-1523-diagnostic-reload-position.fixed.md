Old task warnings and errors no longer reappear at the bottom of a task after it ends

Reloading a task's history, for example after `End`, moved earlier task errors and warnings, such as a Codex agent error or a failure to resume, below the newest messages, sometimes repeating what the agent's own history already shows.

One that the agent's history does not record now stays after a reload only while no later prompt or agent reply follows it. Those the history does record appear once, in their original place.

Transient notices, such as retry, deprecation and configuration warnings, are no longer kept after a reload, even when they are the last thing in the task.
