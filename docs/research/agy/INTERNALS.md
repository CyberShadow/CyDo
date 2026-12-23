# Antigravity ACP worker internals

- **Version:** Go code references from agy 1.5.23 on Linux x86-64. Steering behavior re-verified on the pinned agy 1.5.31 in task 69161.
- **Transport:** ACP protocol 1, JSON-RPC 2.0 over stdio NDJSON
- **Invocation:** `agy acp --stdio --worker`

**Observed** refers to the pinned binary with a local Cloud Code mock. **Code**
refers to Go symbols, source line mappings and instructions recovered from that
binary. Paths under `acp/` are relative to `third_party/jetski/cli/`.

## ACP surface

| Direction | Methods or updates | Evidence |
|:--|:--|:--|
| Client → worker, connection | `initialize`, `authenticate`, `logout`, `$/cancel_request` | **Code**, `acp/server/server.go:228` dispatcher and `auth_handlers.go:34,99,155`. |
| Client → worker, session lifecycle | `session/new`, `session/load`, `session/resume`, `session/fork`, `session/list`, `session/close` | **Code**, same dispatcher and `session_handlers.go:92,165,616,974,1015`. Load and resume share the load handler. |
| Client → worker, turn and settings | `session/prompt`, `session/cancel`, `session/set_model`, `session/set_mode`, `session/set_config_option` | **Code**, same dispatcher, `prompt.go:52`, `session_handlers.go:902`, `config_options.go:55,134`, `modes.go:83`. |
| Worker → client | `session/update` with `sessionId` and typed `update`; `session/request_permission` is a request with an ID | **Observed**, eight text blocker runs in task 66140, plus the permission traces in task 65925. |
| Updates | `user_message_chunk`, `agent_message_chunk`, `agent_thought_chunk`, `tool_call`, `tool_call_update`, `available_commands_update`, `usage_update`, `session_info_update`, `current_mode_update`, `config_option_update` | **Code**, step/tool projection and metadata senders in `updates.go`, `modes.go` and `config_options.go`. Disassembly (task 66140). |

**Observed**, initialize in eight text blocker runs: prompt capabilities advertise
images and embedded context, with audio false. Session capabilities advertise
load, resume, close, list, fork and additional directories. MCP advertises HTTP
and the blocker exercises stdio. Auth advertises logout and lists
`oauth-personal`, `oauth-business`, `gemini-api-key` and `agent-platform`.
Capability `_meta.antigravity` advertises tier and system-prompt append. The
mock personal-OAuth authenticate reply supplies Free tier metadata. Sixteen
guessed extension method names returned `-32601` in one prior run in task 65909.

## Turns and delivery

**Code**, `acp/server/prompt.go:132–156`, `acp/session/turn.go:132,199`.
`promptTurn` acquires a session turn lease, marks user input, sends it to the
backend at line 147, calls `FinishSteer` at line 154 on the steer path and waits
for release. `acp/jsonrpc/jsonrpc.go` (`Conn.Run`, PC `0xa6386c0`) starts
one goroutine per request at line 240. JSON-RPC IDs identify calls.

**Code**, for a running executor, `oneharness/internal/agentexecutor/convertinputs.go`
routes `handleInput` at line 66 into `scheduleUserCascadeMessageRequest`.
The running path queues a step through `queueStep` and `Client.SendStep` at
line 308. `cortex/messages/hub.go:205–217` assigns a message UUID and a hub
timestamp before storage. `Hub.nextTimestamp` holds a mutex, reads `time.Now()`
and advances the previous timestamp by at least 1 ns when necessary. It stores
the timestamp as protobuf seconds and nanoseconds (`hub.go:188–196`, task
66140's hub disassembly). `FileStore.LoadUndelivered` sorts ascending by
timestamp (`cortex/messages/store.go:193–194`). The internal pre-invocation
message delivery hook (`cortex/core/prehooks/message_delivery_hook.go:24`)
calls `DeliverMessages` (`cortex/utils/message_delivery.go:24`) to receive the
pending batch and supply steps to the invocation. This internal hook is
distinct from the customizable command named `PreInvocation`.

**Observed**, a second same-session prompt steers an outstanding turn. The
predecessor can reply `end_turn` while the MCP operation is still blocked or a
previous model request is in flight. One held-model and one held-tool run show
that the steer joins the next request after the previous assistant output or
tool result. A normal completion racing with a new prompt also yields
`end_turn`, and usage alone does not distinguish it from handoff. Two fresh
three-steer bursts consumed input in queue timestamp order and both reordered
it relative to stdin. Eight prior native bursts reordered in five runs. Handler
scheduling and backend queue insertion determine the observed order.
Task 65909 recorded the handoff, task 65925 captured completion races, and
tasks 66105 and 66140 recorded the reordered bursts.

**Code**, the stream callback calls `MarkOwnInput` at `prompt.go:257`;
`sendStepUpdatesForGen` tests `IsOwnInput` at `updates.go:286` before
emitting user text. A steer can still be echoed live, because agy hands it to
the backend before `FinishSteer` raises the count of expected own inputs
(`prompt.go:152,160`, `turn.go:262,268`, `updates.go:290`). The echo has no ID
and can come before or after the predecessor's reply (tasks 71693 and 71694).
Eight successful text blocker steers produced zero live user echoes, but each
of those runs held a tool open. That gives agy time to record the steer as its
own input, so an echo is unlikely there. **Observed** in task
71760, an echo repeats the text verbatim, with one chunk per non-empty text
block and nothing for images. In seven message-ID trials, neither
`params.messageId` nor `params._meta.messageId` propagated to received
frames, provider contents or brain transcripts. The queue store's UUID is
worker-generated (task 66131).

The predecessor's reply means either a handoff or a natural end, and the
protocol does not say which. A handoff reply follows backend queue
insertion, so waiting for each one preserves send order: in task 69161 all
five sequential B, C, D runs preserved it at the provider and in native
replay. After a natural end, the waiting prompts compete for the free turn
without order. `AcquireTurn` (`turn.go:136-166`) wakes its waiters and makes
them retry, with no queue. **Observed** in task 71835 on 1.5.31, pinned to
one CPU, with an owner prompt, a steer at its first text and a third prompt
after the owner's reply:

| Third prompt sent | Runs | Third answered before second |
|:--|--:|--:|
| At once | 302 | 200 |
| After the next output | 219 | 0 |
| At once, with a daemon command open | 65 | 25 |

CyDo therefore writes the next prompt at once after a handoff reply only if a
root tool that started in the current turn is still running, because the turn
cannot have completed then. A daemon command or daemon cron job does not
count, and neither does a tool that a bare failed update has already closed.
Otherwise CyDo waits for new current-turn output, and a later update from such
a daemon or closed tool does not count as that output.

**Observed** in task 71835, an ordinary command moved to the background
(`WaitMsBeforeAsync`) holds the turn: `end_turn` came 7 ms after the
follow-up output, once the command had finished. A daemon command
(`IsDaemon: true` in the tool input) does not hold it: `end_turn` came 5 ms
after the text, about 3.5 s before the command finished. A daemon cron job
(`schedule` with `IsDaemon: true`) does not hold it either: `end_turn` arrived
while the job was still open (task 71971). When a daemon finishes while agy is
idle, agy [starts a turn by itself](#turns-agy-starts-by-itself).

agy 1.5.31 supplied worker-generated `step-N` assistant
message IDs. Initialize advertised `turnUsage`, and sampled usage updates
reported it at `update._meta.antigravity.turnUsage`. The updated mock routed
MCP calls through `call_mcp_tool` with kind `execute`. The old flat tool name
`mcp_probe_block` failed tool validation on 1.5.31.

## Turns agy starts by itself

**Observed** on 1.5.31 over ACP (tasks 71971 and 72002). agy runs a full model
turn without a `session/prompt`, with several passes, tool calls and permission
requests, after:

- a daemon `run_command` finishes while agy is idle;
- a `schedule` cron job with `IsDaemon: true` fires while agy is idle;
- a daemon inside a subagent finishes while the root is idle. No root tool
  completion precedes this turn.

A daemon that finishes during a prompt that is running a tool is absorbed into
that turn. A one-shot `schedule` timer and a subagent running an ordinary
command start no such turn, because agy holds the prompt open.

The turn has no prompt response, stop reason or other end marker.
`usage_update` cannot stand in for one. It also follows intermediate passes,
before their tool calls, it can precede the text, and it was missing after a
cron turn, after the second of two back-to-back turns and after a provider
error. ACP v2 defines `state_update` to report agent-initiated work, and agy
1.5.31 does not send it. agy does add an `executor_metadata` row per finished
turn to `conversations/<id>.db`. CyDo deliberately does not read that private
database (owner ruling).

Requests sent during the turn:

| Request | Observed |
|:--|:--|
| `session/prompt` while text streams | Answered after the turn's own text, with one reply |
| `session/prompt` while a tool runs or a permission is open | Joins the running turn, with one reply |
| `session/cancel` | Stops the turn without an acknowledgement |
| `session/close` | Stops the turn |
| `session/fork` | Succeeds |
| `model` and `thought_level` changes | Accepted, and the turn finishes |

A prompt sent right after `session/cancel` can be cancelled too. agy then
replies `stopReason: cancelled` and echoes the message late:

| Prompt sent | Lost |
|:--|--:|
| Right after cancel, permission open | 3 of 46 |
| 50 ms after cancel, permission open | 0 of 44 |
| After agy's failed tool update | 0 of 92 |
| Permission answered `cancelled`, no `session/cancel` | 0 of 46 |
| Right after cancel, text streaming | 1 of 46 |
| 10, 50 or 200 ms after cancel, text streaming | 0 of 111 |

Through CyDo, with a message already waiting on a permission, 2 of 3 runs lost
it.

The end of the turn's own text can confirm the first of two quick prompts, so
CyDo may send the second early. 625 raw trials, about half pinned to one CPU,
showed no reordering. A positive control reproduced the task 71835 race.

## Handoff timing

| Version | Operation | Observed time | Evidence |
|:--|:--|:--|:--|
| 1.5.23 | Steer write to handoff | 1.3–2.4 ms | Held-tool timeline, task 66140 |
| 1.5.31 | Single steer write to handoff | 3.8–10.7 ms | Five blocked MCP runs, task 69161 |
| 1.5.31 | Sequential steer write to handoff | 3.1–18.2 ms | Five B, C, D runs, task 69161 |
| 1.5.31 | Steer write to permission refusal | 0.3–0.9 ms | Five permission runs, task 69161 |
| 1.5.31 | Cancel to cancelled reply | 5.5–17.4 ms | Post-handoff cancellation runs, task 69161 |

## Permissions and cancellation

**Code**, `AcquireTurn` in `acp/session/turn.go:132` checks session turn and
interaction state. `session/cancel` goes through `handleSessionCancel`
in `session_handlers.go:902`. **Observed**, twelve permission-held steers
failed with `-32603` and left the original permission usable. A retry in the
same write after Allow succeeded in three runs and failed in nine (task 65925).

**Observed** in task 69664, a root `tool_call` can precede
`session/request_permission` while agy is already waiting for permission.
A steer written in that gap can receive `-32603`. CyDo returns the text to
the composer, as it does when agy refuses a steer while waiting for an
internal question. After answering a root permission, CyDo waits for
current-turn output before sending another steer.

**Observed**, stopping immediately after writing a steer yielded two outcomes
in ten runs. Eight steers settled with cancellation and a late user echo.
Two were rejected while the original prompt cancelled. The blocked tool
received MCP cancellation. Stopping after handoff produced clean cancellation
replies in twelve follow-up runs. In one new held-tool run the cancelled
steer's pending marker survived and a later prompt drained it into a new model
request. Cancellation timing affects when persistence and projection occur.
Task 65925 recorded Stop timing and task 66140 captured the retained queue.

**Observed**, the first prompt after Stop can emit a live user echo. Both
native text-plus-PNG ID trials echoed only the text. One CyDo stress capture
showed a `tool_call_update` after the cancelled reply. Its frequency and
dependence on steering are unknown (image controls in task 66131, late tool
update in task 66105). In task 69161, all 15 post-handoff
cancel runs produced exactly one live text-only user chunk before the reply
to the next prompt, including text plus PNG. None produced a tool update
after the cancelled reply.

The accepted steer's user row keeps the sent `session/prompt` request and
the handoff reply as its raw source. CyDo folds a live user chunk that matches
the next unechoed text of an outstanding prompt into the source of the next
prompt row, between its request and reply, or else into the source of the turn
result. Any other live user chunk during a turn becomes its own user row.

A hard Kill after handoff can lose a steer before the model consumes it.
In the continuation test in task 69188, agy acknowledged the handoff,
then the worker was killed while the tool was still running. Neither native
reload nor the next prompt recovered the steer.

## Storage and replay

**Observed**, each of the eight text blocker profiles stored a conversation
database at `conversations/<session-id>.db`. Under
`brain/<session-id>/.system_generated/`, `logs/transcript.jsonl` and
`logs/transcript_full.jsonl` contain trajectory steps, with a `logs/chunks/`
directory. The user step has `step_index`, `source`, `type`, `status`,
`created_at`, and `content`, with media in the prior image run. Model-bound
input includes `<USER_REQUEST>` and `<ADDITIONAL_METADATA>` wrappers.
The queue stores `messages/<uuid>.json` with a base64 step payload, plus
`messages/undelivered/` and `messages/read.json`. In six queue
traces (text, resource, two bursts, two Stop controls including later
delivery), pending files exposed queue state in the scratch profile (task 66140).

**Code**, `cortex/trajectory/decorators/transcript_log.go:54,63` logs
trajectory appends. **Observed**, all three dedicated fresh-worker
`session/load` traces in 65925 replay turn content before the load reply,
then command, usage and session-info metadata. Replay puts the steer after
the preceding tool result or assistant text. It strips the user-text wrappers
and represents the completed tool call and result together, without a separate
live-style tool update.

## Native fork and undo

**Observed** on agy 1.5.31 in tasks 71420 and 71442. The cut is
`params._meta.jetbrains.air.fork.messageId` on `session/fork`, with a value
such as `step-1`. The cut keeps the entire user turn containing that step,
including tools that ran later in the same segment. An omitted or empty
`messageId` forks the full conversation. An unknown ID returns `-32602`.
Only assistant text and thought chunks carry message IDs. The observed IDs
matched in live output, replay, restart and a fork of a fork.

A worker already serving a session refuses `session/fork`. A separate
worker can cut while the source is loaded, including with a prompt still
outstanding. In three rounds of the concurrent probe, both cuts worked and
the source stayed intact. The forked session is durable at the reply and
needs no `session/close` to persist. A fork that does not receive a new
prompt can be listed by the worker, but CyDo's native import scanner needs
the brain transcripts that the first new prompt writes.

Partial assistant text retained the same ID after cancel and SIGKILL and
could be used as a cut. In three runs with text, a tool call, cancellation and
a new prompt, cutting at the text retained the failed tool and dropped the
new prompt. Replay supplies no steer marker. Both text followed by a user
chunk and a tool followed by a user chunk can represent a steer or another
turn. Cuts at the preceding assistant ID worked in every shape probed.

A cut that shortens history while keeping an `invoke_subagent` is refused.
A cut before the first invocation succeeds. Full forks can retain root
history with subagent tool rows, but subagent descriptors and transcripts
stay under the original conversation. CyDo gives that original session to
the pre-undo backup and binds the shortened fork to the source task.

Forks do not inherit the system-prompt overlay. CyDo reapplies it when
binding the fork with its regular `session/load` launch.

## Command hooks and probing

**Observed**, the Cloud Code experiment `enable-customization-kind-hooks`
gates command hooks in mock OAuth. The enabled blocker fixture in 65910
exercised `SessionStart`, `PreInvocation`, `PostInvocation`, `PreToolUse`,
`PostToolUse`, and `Stop`. A `PreInvocation` hook can return
`injectSteps` and cause a model-visible user step with a live ACP echo,
which CyDo shows as its own row. **Observed** in task 71835, forks split
around that step as they do around a steer.
A private `--add-dir` workspace with `.agents/hooks.json` can carry the
hook while retaining the profile. In two new runs the second command hook
saw the original prompt in `lastUserInput` and only that user input in the
transcript, then the model received the native steer. An otherwise matching
gate-off run produced no hook log. Task 65910 recorded hook discovery and
injection. Task 66140 recorded when the steer reached the model.

Run the pinned binary from the Nix store with private HOME and app-data
directories, fixture OAuth, a loopback Cloud Code mock and a blocking stdio MCP
peer. Compare `acp.jsonl`, `mcp.jsonl`, `requests.jsonl`, the pending queue
and both transcript variants. The Go function table decoder resolves
text-relative entries and source line tables and annotates `objdump` calls.
Task 66140 recorded the comparison, task 65909 mapped the dispatcher, and
task 65965 recovered the Go symbol and line tables.
