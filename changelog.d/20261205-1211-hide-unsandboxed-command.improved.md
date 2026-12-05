Hide the host command tool when task isolation is off

CyDo omits `UnsandboxedCommand` and rejects calls to it when both filesystem and process isolation are disabled for the task. The `cydo dump-context` preview uses the same policy and accepts `--workspace` and `--agent` to preview specific settings.
