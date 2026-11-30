Choose whether agents can request host command access

Set `sandbox.unsandboxed_command_execution` to `no` to disable the `UnsandboxedCommand` tool, `ask` to require approval for each call, or `yes` to allow calls without a prompt. When prompted, review the agent's reason before deciding. The task type can set `unsandboxed_command_execution` as its default verdict.

Commits: 0f9d1683 9fae54b6 232610e2
