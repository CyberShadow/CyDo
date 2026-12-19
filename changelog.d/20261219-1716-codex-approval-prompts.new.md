Prompt for Codex command and patch approvals

Set `permissions.approval_policy` to `untrusted` and `permissions.policy` to `ask` or a policy template to prompt for Codex commands and patches. With `on_request`, the default policy prompts in interactive tasks when Codex flags a command and denies it elsewhere. The default approval policy remains `never`. Prompts appear in the pane of the task that made the request, including attached native child tasks.
