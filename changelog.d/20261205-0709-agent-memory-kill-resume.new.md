Tasks whose agent is killed for memory resume automatically

With agent memory limits enabled, CyDo can resume tasks after the kernel OOM killer acts at the task or shared memory limit, or after systemd-oomd kills the agent. Each task gets up to three automatic resumes, and an accepted user message resets that budget. If another memory kill occurs after the budget is used, the task fails and reports the reason. Override the agent's resume message in `prompts/memory_kill_resume.md`.
