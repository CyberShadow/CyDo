Count hosted worktrees by their changes in the disk cleanup check

When a task hosts a worktree used by its subtasks, the cleanup check counts tracked files against their fork base. Untracked files still count at full size. The cleanup prompt asks agents to leave the CyDo-managed worktree in place and clean up only stray files inside it.
