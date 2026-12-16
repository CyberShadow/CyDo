Override or remove individual sections of the system prompt master

The shipped `system_prompts/master.md` is now assembled from five section templates under `system_prompts/master/`: `guidance.md`, `local_files.md`, `commits.md`, `task_links.md`, and `suggestions.md`. Each file resolves through the normal prompt search path, so you can override one section in `~/.config/cydo/defs/` or `.cydo/defs/` without copying the whole master. Place an empty file to remove a section, or use `{{ default }}` inside a section override to extend the shipped text. System prompt role templates, the master, and its sections also receive `task_type` (the task type name), so an override can condition a section on the active type, for example `{% if task_type != "blank" %}{{ default }}{% endif %}`.

When a task type has no generated task or singleton guidance, the empty `## CyDo Task And Tool Guidance` heading is now omitted instead of rendered blank.
