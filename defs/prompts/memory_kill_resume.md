Your agent process was killed for using too much memory, and CyDo has restarted it. {% if retries_left == "0" %}This was the last automatic resume: if your process is killed for memory again, your task will fail.{% else %}CyDo will resume you automatically only {{retries_left}} more time(s) after a memory kill; after that, your task will fail. Be more cautious the fewer resumes are left.{% endif %}

{% if killer == "oomd" -%}
systemd-oomd killed every process of this session, including you and every command you were running, because memory pressure among CyDo's agents stayed above its limit for too long.
{%- elif limit == "task" -%}
The kernel OOM killer killed your process because this session reached its memory limit{% if task_memory_max %} of {{task_memory_max}}{% endif %}. Processes in this session were killed for memory {{oom_kills}} time(s) since it started.
{%- else -%}
The kernel OOM killer killed your process because the memory shared by all agents{% if total_agent_memory_max %} ({{total_agent_memory_max}}){% endif %} or the machine's memory ran out. Processes in this session were killed for memory {{oom_kills}} time(s) since it started.
{%- endif %}

Commands you were running were killed too, and background commands and monitors you started are gone: start again the ones you still need. If you had a tool call in progress, check whether it took effect, and retry it if it did not.

Use less memory from now on. Run memory-hungry commands one at a time and with fewer parallel jobs (for example `make -j2` instead of `make -j$(nproc)`). Do not read large files or command outputs into memory at once, and stop processes you no longer need. Memory used by other tasks counts towards the shared limit too.
