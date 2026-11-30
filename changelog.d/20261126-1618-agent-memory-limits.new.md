Limit memory usage for individual tasks and all agents

These limits are available when CyDo runs as a systemd user service.

Configure `sandbox.memory` and `total_agent_memory` on a host with systemd 254 or newer, cgroup v2, and memory-controller delegation. systemd stops supervised agents when the service exits.

Commits: c0622161..7e50d086
