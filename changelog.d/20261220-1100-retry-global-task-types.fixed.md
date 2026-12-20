Retry rejected global task types after an agent is added

If a global task type was rejected because it referenced an unknown agent alias, adding that alias to `config.yaml` now reloads the task type and clears the notice once it validates.
