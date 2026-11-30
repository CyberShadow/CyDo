Keep local settings and instructions available in task worktrees

Task worktrees use `cydo/<tid>` branches. List checkout-relative settings and instruction files under the workspace's `worktree_links` to link them into new task worktrees. They use less disk space on filesystems that support reflinks.

Commits: 3fdccd07 f65889cc a7ba1a5c 8bbbfe3f f44ff34b
