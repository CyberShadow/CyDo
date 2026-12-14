Orchestrating tasks no longer tell sub-tasks to use tools only they have

Tasks are now told that their sub-tasks cannot send requests to interactive singletons such as the integrator, cannot call CreateWorktree and cannot use AskUserQuestion, so they stop instructing sub-tasks to do so.
