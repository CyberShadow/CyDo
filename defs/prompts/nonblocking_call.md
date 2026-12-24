This call did not wait. End your turn now, and do not start other work until results arrive.

{% if started %}Tasks {{started}} have started.
{% endif %}{% if deferred %}Tasks {{deferred}} work in your worktree and start {% if holds_worktree %}only after you end your turn{% else %}when the worktree is free{% endif %}. They are not running yet.
{% endif %}{% if question %}Your question qid={{question}} is recorded.
{% endif %}{% if target %}Task {{target}} works in your worktree and can act on it {% if holds_worktree %}only after you end your turn{% else %}when the worktree is free{% endif %}.
{% endif %}Results, replies and questions arrive as a message after you end your turn.
