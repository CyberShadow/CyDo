Use CyDo-managed worktrees from Claude tasks

Claude uses CyDo-managed worktrees. Set `allow_native_subagents: false` on a task type to disable both native sub-agents and Workflow. Only the main Claude session can use CyDo’s Ask and Answer tools, and native scheduling is available in interactive sessions.

Commits: b307cd92 80a087d3 3f8fe6b8
