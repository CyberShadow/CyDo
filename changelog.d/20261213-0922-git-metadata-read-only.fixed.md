Sandboxed tasks get read-only Git config and hooks by default

Tasks with write access to a repository's Git directory could edit its config or hooks, which Git then used when running on the host. Under filesystem isolation, the config, hooks directory, enabled per-worktree config files, and Git pointer files are now read-only by default. A user can keep an individual path writable with an exact `sandbox.paths` entry set to `always_rw`. Existing masks stay in effect. Commits, branch creation, rebases, stashes, and worktree operations that leave repository config untouched still work.

With the default protection, run commands that write repository config, such as `git config`, `git remote add`, and `git branch -m`, on the host. This includes a first `git worktree add` with `worktree.useRelativePaths=true` when Git needs to upgrade the repository format. Install hooks on the host as well.
