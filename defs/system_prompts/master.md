{{ sections(
    role_prompt,
    include_prompt("system_prompts/master/guidance.md"),
    include_prompt("system_prompts/master/local_files.md"),
    include_prompt("system_prompts/master/commits.md"),
    include_prompt("system_prompts/master/task_links.md"),
    include_prompt("system_prompts/master/suggestions.md"),
    include_prompt("system_prompts/master/status_file.md"),
    include_prompt("system_prompts/master/singleton.md")
) }}
