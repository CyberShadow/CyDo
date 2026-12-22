Disk cleanup thresholds move to `task-types.yaml`

Remove `disk_cleanup_threshold_bytes` from `config.yaml`. CyDo now rejects it as an unknown key. To keep a custom threshold, set it for all task types in `~/.config/cydo/task-types.yaml`:

```yaml
task_type_defaults:
  disk_cleanup:
    threshold_bytes: 20971520
```

A task type's own `disk_cleanup.threshold_bytes` takes precedence. The default is still 10 MiB. The task panel can still request manual cleanup at any size.
