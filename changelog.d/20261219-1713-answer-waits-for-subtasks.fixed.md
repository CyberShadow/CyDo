Answer waits again for outstanding sub-tasks even when the task owes its parent a reply

After answering a sub-task's question, a task that is still waiting for sub-tasks or its own questions now waits again even if it owes another task, such as its parent, an answer. Previously it resumed at once and kept working alongside the sub-task. Answer still returns immediately when another of its calls is already waiting, or when a task it is waiting on needs another of its answers.
