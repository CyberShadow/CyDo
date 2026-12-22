Schedule daily disk usage checks per task type

Set `disk_cleanup.daily` to a local time such as `"03:00"` to check live top-level tasks and singletons daily, including while they are working. Set `disk_cleanup.on_exit` to `false` to disable automatic checks on exit and End. Both automatic checks use the task type’s `disk_cleanup.threshold_bytes`. The task panel still offers manual cleanup at any size. Put either setting under `task_type_defaults` to apply it to every task type that does not set its own.
