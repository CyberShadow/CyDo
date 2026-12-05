Agents now commit with the user's Git identity

Agents with filesystem isolation previously used the identity supplied by their driver. They now use the identity from your host Git config by default. To restore the driver identity, set `agent_identity: true` under `sandbox.git` globally or in the agent's configuration.

Sandboxed Git reads its global settings through `GIT_CONFIG_GLOBAL`, which includes the original config files. A mounted `~/.gitconfig` and a custom `XDG_CONFIG_HOME` now respect CyDo’s overrides. This requires Git 2.32 or newer. Inside the sandbox, `git config --global` writes fail because the overlay is read-only. A `sandbox.paths` mask keeps Git config hidden. If you use `~: tmpfs`, add `~/.gitconfig: ro` to expose that file explicitly.

The overlay uses one level of Git’s 10-level include limit. Use `--includes` with `git config --global --get` to read host settings. Unscoped reads include host settings automatically.

Files included by the host configs must be visible in the sandbox. CyDo rejects `..` path components and `//` in `HOME`, `XDG_CONFIG_HOME`, and `GIT_CONFIG_GLOBAL`. With shared `/tmp`, changing the host target of a Git config symlink under `/tmp` causes a bubblewrap symlink error on the next launch.
