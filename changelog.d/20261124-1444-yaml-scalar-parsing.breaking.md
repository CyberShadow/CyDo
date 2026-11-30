Use `true` and `false` in boolean configuration fields

Replace YAML 1.1 boolean spellings such as `yes`, `no`, `on`, and `off` with `true` or `false` in boolean fields. String settings keep their own values. For example, `sandbox.unsandboxed_command_execution: yes` still selects the `yes` policy. Quote leading-zero values if a string field needs to preserve those zeros.

Commits: ab80f10b
