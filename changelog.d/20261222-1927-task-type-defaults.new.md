Set defaults for all task types at once

Add a `task_type_defaults` block to a user or project `task-types.yaml`, or to a pack, to set `disk_cleanup`, `allow_wait_until`, `status_file` or `memory` for every task type. A value on a task type takes precedence. For example, `task_type_defaults: {disk_cleanup: {on_exit: false}}` turns off automatic disk checks on exit and End everywhere.
