Blank tasks know how to link files, commits and tasks

Blank and other task types without a role prompt now receive the system prompt master. It covers linking local files, referencing commits and tasks, suggesting replies when enabled, and using offered singletons. Agents that accept a developer prompt receive the master at launch. Codex receives it in the first message.

Customize a section by overriding its file under `system_prompts/master/`, or remove it by providing an empty file.
