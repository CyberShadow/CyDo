{% if trigger == "manual" -%}
The user asked you to review this task’s disk usage.
{%- elif trigger == "scheduled" -%}
CyDo’s daily disk usage check found files to review.
{%- else -%}
Please review this task’s disk usage.
{%- endif %}

Task directory {{task_dir}}: {{task_bytes}} bytes
{%- if temporary_bytes != "0" or temporary_has_paths %}
Temporary directory {{temporary_dir}}: {{temporary_bytes}} bytes
{%- endif %}
{%- if shared_tmp_bytes != "0" or shared_tmp_has_paths %}
Shared temporary directory {{shared_tmp_dir}}: {{shared_tmp_bytes}} bytes
{%- endif %}
Signed total: {{total_bytes}} bytes
{%- if top_paths or remaining_file_count %}

Largest paths to review for cleanup:
{%- if top_paths %}
{{top_paths}}
{%- endif %}
{%- if remaining_file_count %}
Smaller untracked files elsewhere: {{remaining_file_count}}, holding {{remaining_file_bytes}} apparent bytes in total. Look for patterns such as `*.o`.
{%- endif %}
{%- endif %}
{%- if unmeasured_paths %}

Paths whose size could not be measured (for example, due to a permission error):
{{unmeasured_paths}}

For leftover scratch paths you can remove, restore permissions if needed
(for example, with `chmod -R u+rwx`) and remove them.
{%- endif %}
{%- if shared_tmp_bytes != "0" or shared_tmp_has_paths %}

The shared temporary total counts entries created since this task started.
{%- if shared_tmp_attribution == "own" %}
These entries appeared in the shared temporary directory while this task
was the only one running in its task tree, so this task created them.
{%- elif shared_tmp_attribution == "own_and_subtasks" %}
These entries appeared in the shared temporary directory while only this
task and its sub-tasks were running. They are leftovers from this task or
its sub-tasks, including outputs the sub-tasks handed over. This task is
responsible for removing what is no longer needed.
{%- else %}
Other tasks in this tree may have created some of them, so remove only files
you created in the shared directory.
{%- endif %}
{%- endif %}
{%- if nix_closures %}

{{nix_closures}}
{%- endif %}
{%- if not top_paths and not remaining_file_count and not unmeasured_paths and not nix_closures %}

No untracked files, unmeasured paths or Nix store links were found in these
directories. Check for other scratch output this task created, if any.
{%- endif %}

{% if has_fork_worktree -%}
Inside this task's fork worktree, bytes are current apparent size minus the
fork-base blob size. Elsewhere the full apparent size is counted. Deleted
tracked files count negatively.
CyDo manages this worktree directory, so leave it in place and clean up only stray files inside it.
{% endif -%}
Apparent size overstates physical use of sparse files.

Please remove files that are neither deliverables nor needed for further work
toward the end goal. Retain required outputs, shared inputs, and needed build
outputs. This request asks for your judgment; it does not demand deletion.
{%- if trigger == "pre_yield" %}
Other independent requirements, such as missing outputs, still apply.
{%- endif %}
{%- if nix_closures %}

Removing a Nix store link does not guarantee reclamation: closures can overlap
and other roots may pin them.
{%- endif %}

{% if trigger == "pre_yield" -%}
Your earlier final message stays your result. End this turn with a one-line
note about what you did in response to this check.
{%- elif trigger == "scheduled" -%}
Briefly note what you removed or kept, then continue as you were.
{%- else -%}
This request does not change your task’s result or instructions. When you are
done, end this turn with a one-line note about what you removed or kept, then
continue as you were.
{%- endif -%}
