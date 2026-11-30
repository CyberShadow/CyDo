Share task types and prompts through user and project packs

Put shared `task-types.yaml` files and prompt definitions in named directories under `~/.config/cydo/packs/` or the project's `.cydo/packs/`. Set `enabled: false` on an inherited task type or route to disable it. The `cydo dot`, `cydo dump-context`, `cydo simulate`, and `cydo export-html` commands use the same layers as the server. Pass `--project <path>` to select a project explicitly.

Commits: 8a5bcbd7 e08271ad d8667ee3 8365e60b 43eef77b
