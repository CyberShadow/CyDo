Weight agent CPU scheduling with systemd `CPUWeight`

When CyDo runs as a systemd user service, the top-level agent instance slice (`cydo_<hash>.slice`, a sibling of `app.slice`) now defaults to `CPUWeight=50` (compared to 100 for `app.slice` and other top-level slices). Under CPU contention, agents as a whole yield CPU to other top-level slices such as `app.slice` (desktop applications and CyDo itself), while still using full CPU when the machine is idle.

Configure `total_agent_limits.cpu.weight` (1–10000) to adjust the instance slice weight live (removing it resets to 50), and `sandbox.limits.cpu.weight` (globally, per agent, or per workspace) to weight individual agent scopes relative to each other within the slice. Agent scopes now also require `cpu` controller delegation on the user manager (included in the stock `user@.service`).
