Name large untracked paths in the disk cleanup check

The cleanup request lists large untracked paths such as `node_modules` inside the task worktree. It leaves out files tracked in the current Git index and directories that contain them. Review the listed paths for large leftovers that are no longer needed.

The request also summarizes how many smaller untracked files are spread elsewhere and how many apparent bytes they account for.
