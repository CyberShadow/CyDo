Set defaults for all task types at once

Add a `task_type_defaults` block to a user or project `task-types.yaml`, or to a pack, to set `allow_wait_until`, `status_file` or `memory` for every task type. A value on a task type takes precedence. For example, `task_type_defaults: {allow_wait_until: false}` turns off the WaitUntil tool for every task type that does not set it.
