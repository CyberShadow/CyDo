CyDo uses less memory and does less background work when many tasks are open

CyDo aims to keep four opened tasks rendered. After two seconds without keyboard or mouse input, it can unrender tasks you last viewed at least five minutes ago. Their history and drafts stay loaded. The active task, tasks scrolled up, and tasks with an open editor stay rendered, so the count can exceed the target. Switching back to an unrendered task briefly shows the loading state and then opens the transcript at the bottom with default expansion.

Tune this behavior under `ui.performance.rendered_tasks` in `config.yaml`. Set `target` to a positive integer and use positive duration mappings for `unrender_after` and `idle_delay`, such as `{minutes: 5}` and `{seconds: 2}`. Keeping more tasks rendered makes switching faster and uses more memory and background processing. Changes apply to open pages when CyDo reloads the config.
