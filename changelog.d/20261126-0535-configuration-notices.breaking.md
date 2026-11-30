Correct invalid configuration before starting or reloading CyDo

Use `trace`, `info`, `warning`, or `error` for `log_level`, or remove the setting to use the default. A workspace `default_agent` that names an unknown agent rejects the entire configuration at startup or reload, even if the workspace is unused. Remove the override or point it at a configured agent. Correct any other file or setting identified in the error before retrying. The web UI reports configuration and task-type reload errors.

Commits: 2e07f705 1ba5020e
