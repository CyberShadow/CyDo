OpenCode is available as an experimental agent

CyDo can run OpenCode v2 through its native server. Install OpenCode 2.5.1 with `npm i -g @opencode/cli@2.5.1`, run `opencode auth login --standalone`, and select OpenCode in the agent picker. See the [OpenCode guide](https://github.com/CyberShadow/CyDo/blob/master/docs/OPENCODE.md) for setup, configuration and supported features.

OpenCode tasks can fork and undo from conversation history, including native child tasks while their owner runs. Undo first creates a `(pre-undo)` backup task and can also revert files in Git workspaces. See the [OpenCode known limits](https://github.com/CyberShadow/CyDo/blob/master/docs/OPENCODE.md#known-limits) for which messages support these operations.
