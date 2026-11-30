Customize settings for an individual task

Open **Task details** in the task bar to edit settings for a draft or an existing task.

While a task is stopped, edit its restart settings in **Task details**. Changes take effect when you resume it.

Overrides are saved per task and applied when it launches. Set `sandbox.allow_privileged_task_overrides: true` where you want to allow prompt template overrides or changes that loosen sandbox restrictions. Tasks can tighten their read-only setting or host-command policy without this permission.

Commits: ba879234 3c51d862 e991cd3e 6094337f
