Archiving a fork or subtask while its parent is being unarchived no longer brings its worktree back

Archive and unarchive requests for tasks in the same task tree now run one at a time in the order they were made, while different trees still run in parallel. Previously, archiving a fork while its parent was being unarchived could finish first, and the parent's restore then recreated the fork's worktree even though the fork showed as archived. A request that has to wait shows the archiving spinner until its turn comes.
