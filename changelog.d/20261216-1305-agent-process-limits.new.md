Limit how many processes each agent task can start

When CyDo runs as a systemd user service, each scoped agent now receives a default `TasksMax=8192` cap (counting both processes and threads) to contain runaway fork floods without affecting the rest of the session.

Override the per-task cap with `sandbox.limits.processes.max` (globally, per agent, or per workspace) using a count from 1 to 4194304, or `infinity` to disable the cap. Set `total_agent_limits.processes.max` for an optional aggregate cap on the instance slice. Agent scopes now also require `pids` controller delegation on the user manager (included in the stock `user@.service`).
