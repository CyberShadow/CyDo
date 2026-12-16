Agent memory limits moved under `limits` keys

Per-agent memory and swap settings moved from `sandbox.memory` to `sandbox.limits.memory` and `sandbox.limits.swap` (also under `agents.<name>.sandbox` and `workspaces.<name>.sandbox`), with `swap_max` renamed to `swap.max`. Aggregate settings moved from `total_agent_memory` to `total_agent_limits.memory` and `total_agent_limits.swap`.

CyDo refuses to start, or rejects a live reload, while the old keys remain in `config.yaml`. Update your configuration before restarting:

```yaml
# Before
sandbox:
  memory: {max: 8G, high: 4G, swap_max: 0}
total_agent_memory: {max: 24G, high: 20G, swap_max: 0}

# After
sandbox:
  limits:
    memory: {max: 8G, high: 4G}
    swap: {max: 0}
total_agent_limits:
  memory: {max: 24G, high: 20G}
  swap: {max: 0}
```
