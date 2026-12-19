# Copilot CLI 1.0.123 subagent captures

`control-idle-bg/{live,owner}.jsonl` comes from the control spike (CyDo task
68985). Live fixtures retain only the owner's `session.event` notifications,
with the JSON-RPC envelope removed. History fixtures retain the owner's
durable SDK event snapshots. Event order, IDs, and parent links are preserved.
Probe directories and local home paths are mapped under `/workspace`.

The reasoning tests consume the owner-scope prefix through the first owner
answer in history and through its completed ephemeral reasoning in the live
stream. The complete captures also record the later notification-driven turns.
