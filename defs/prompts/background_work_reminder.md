You ended your turn while work you started in the background is still running:

{{background_work}}

Your task is not finished while it runs. If you are waiting for it, end your turn again: you will be woken when it reports, and will not be asked about it again. If you no longer need it, stop it now with TaskStop.

{% if shares_worktree %}While it runs, tasks that share your worktree cannot start, and you cannot call Task, Ask, Answer or Request. Questions they sent you can be answered once it finishes or you stop it.{% endif %}
