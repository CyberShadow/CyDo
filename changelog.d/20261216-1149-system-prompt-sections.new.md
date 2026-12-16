Override or remove individual sections of the system prompt master

The shipped `system_prompts/master.md` is now assembled from five section templates under `system_prompts/master/`: `guidance.md`, `local_files.md`, `commits.md`, `task_links.md`, and `suggestions.md`. Each file resolves through the normal prompt search path, so you can override one section in `~/.config/cydo/defs/` or `.cydo/defs/` without copying the whole master. Place an empty file to remove a section, or use `{{ default }}` inside a section override to extend the shipped text.

When a task type has no generated task or singleton guidance, the empty `## CyDo Task And Tool Guidance` heading is now omitted instead of rendered blank.
