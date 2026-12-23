# Copilot CLI subagent captures

`control-idle-bg/{live,owner}.jsonl` comes from the control spike (CyDo task
68985). Live fixtures retain only the owner's `session.event` notifications,
with the JSON-RPC envelope removed. History fixtures retain the owner's
durable SDK event snapshots. Event order, IDs, and parent links are preserved.
Probe directories and local home paths are mapped under `/workspace`.

The reasoning tests consume the owner-scope prefix through the first owner
answer in history and through its completed ephemeral reasoning in the live
stream. The complete captures also record the later notification-driven turns.

`clean-history`, `nest`, `abort`, `cancel`, `model-fail`,
`interaction-durable` and `final-history` come from the native-subagent probe
(CyDo task 68949). The restart failure is in
`interaction-durable/after-restart.disk.events.jsonl`, the on-disk journal
after resuming the owner. The first owner response in `clean-history` is
also available in the live notification capture, which continues into an
additional prompt. `control-steer-sync` and `control-cancel-running-sync`
come from the control spike (CyDo task 68985).

`1.0.9/{nested-final,custom}-persisted.jsonl` comes from Copilot CLI 1.0.9
(CyDo task 54858). These are the persisted owner journals, with the probe
workspace path rewritten to `/workspace`. Child rows carry
`data.parentToolCallId` and no top-level `agentId`.

`control-promote/{live,owner}.jsonl` also comes from task 68985. In
`control-idle-bg/live.jsonl`, the initial owner answer is followed by
`assistant.idle` while the child is active. The first `session.idle` comes
after the first notification and its answer. The second notification opens
the next live run. The durable snapshot has neither `session.idle`.

`crash-promoted` and `crash-background` come from the crash-recovery verifier
(CyDo task 70503), using Copilot CLI 1.0.123 with the mock API. The owner
snapshots are the `sessions.readPersistedEvents` results in
`card-owner-recovery.log` at lines 824 and 793, respectively. The live
captures are the corresponding owner pushes starting at `session.resume`.
The background cancellation is present in the shutdown journal snapshot.

`background-interrupt-idle-first-live.jsonl` comes from a failed run of the
Copilot harness test that interrupts a background subagent (CyDo task 71931,
`copilot-interrupt-fail.log` lines 86 to 182), using Copilot CLI 1.0.123 with
the mock API. It keeps the owner session's complete durable chain from the user
message, the child's cancelled `model.call_finished` and the root
`session.idle`, in delivery order. The idle arrived before the
`subagent.completed` it names as its parent. The `data` of `system.message`,
`instruction.update` and `session.usage_checkpoint` is emptied. All other
events are verbatim apart from the removed JSON-RPC envelope.
