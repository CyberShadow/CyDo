End asks the agent to tidy up before closing the session.

When you end an interactive session, CyDo checks for missing declared outputs, a worktree that switched away from its task branch, and disk usage above the cleanup threshold. It gives the agent a turn to address each finding. A new user message lets CyDo check again. End now still starts closing immediately.
