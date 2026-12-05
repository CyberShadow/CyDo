Quote string values that look like numbers, booleans, or null in CyDo YAML

String settings require YAML strings. Quote values such as `0755`, `true`, or `null` if you mean the literal text. For example, use `root: "~"` to refer to your home directory. Remove custom tags from string values. Integer settings require YAML integers and reject `true` and `false`.

A null field is treated as unset. In task-type overlays, it keeps the inherited value. Use `enabled: false` to remove an entry. Supply a value for required fields and use correctly typed values for collection entries.

Config errors report the file, position, and key.
