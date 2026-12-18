# Pi 1.8.0 captures

The image and queue captures contain unmodified lines from both directions
of Pi 1.8.0 RPC sessions recorded against a gated loopback HTTPS provider.
The startup capture contains stdout replies from an empty profile.
For the 62465 runs, the recorder command was
`node record-pi-captures.mjs <pinned-pi> <output>`. The Pi command in
each `invocation.json` used `--mode rpc --agent-dir <profile>
--session-dir <sessions> --no-approve --no-extensions --no-mcp
--no-skills --no-prompt-templates --tools read,bash`. Each scenario
directory contains that invocation and the disposable Anthropic fixture
profile in `settings.json`, `auth.json`, and `models.json`.

| Fixture | Recorder and scenario profile |
| --- | --- |
| `rpc-image-converted.ndjson` | 62465 `provenance/rpc-image-converted/`, idle BMP conversion |
| `rpc-image-converted-queued.ndjson` | 62465 `provenance/rpc-image-converted-queued/`, BMP steer conversion |
| `rpc-image-omitted.ndjson` | 62465 `provenance/rpc-image-omitted/`, idle 4001×1 PNG |
| `rpc-image-omitted-queued.ndjson` | 62465 `provenance/rpc-image-omitted-queued/`, 4001×1 PNG steer |
| `rpc-image-mixed.ndjson` | 62465 `provenance/rpc-image-mixed/`, six mixed outcomes |
| `rpc-image-jpg-alias.ndjson` | 62465 `provenance/rpc-image-jpg-alias/`, JPEG alias normalization |
| `rpc-image-autoresize-off.ndjson` | 62465 `provenance/rpc-image-autoresize-off/`, `images.autoResize: false` |
| `rpc-image-unpadded.ndjson` | 62225 `pi-round6/unpadded/provenance/rpc-image-unpadded/`, recorded with `node record-unpadded.mjs <pinned-pi> <output>`; idle prompt and queued steer use the same unpadded 2×2 PNG, and Pi restores its padding in both echoes |
| `rpc-image-only.ndjson` | 62225 `pi-round7/recorded/provenance/rpc-image-only/`, uncaptioned small PNG prompt and large PNG steer |
| `rpc-tool-late-identity.ndjson` | 62225 `pi-round7/recorded/provenance/rpc-tool-late-identity/`, OpenAI-compatible SSE interleaves a late `read` name and a late `bash` ID |
| `rpc-auto-compaction.ndjson` | 62225 `pi-round10/recorded/provenance/rpc-auto-compaction/`, recorded with `node record-compaction.mjs <pinned-pi> <output>`; fake provider token pressure triggers one automatic compaction followed by a native entries query |
| `rpc-text-passthrough.ndjson` | 62465 `provenance/rpc-text-passthrough/`, unknown skill and template text |
| `rpc-queue-duplicate.ndjson` | 62465 `provenance/rpc-queue-duplicate/`, fresh and retained identical text |
| `rpc-queue-duplicate-hinted.ndjson` | 62465 `provenance/rpc-queue-duplicate-hinted/`, fresh prompt gains a resize hint |
| `rpc-queue-image-interleaving.ndjson` | 62465 `provenance/rpc-queue-image-interleaving-1/`, push during image normalization |
| `rpc-image-ambiguous.ndjson` | 62225 `pi-round4/ambiguous/provenance/rpc-image-ambiguous/`, recorded with `node record-ambiguous.mjs <pinned-pi> <output>` using the 62465 recorder and default resize profile |
| `rpc-queue-duplicate-race.ndjson` | 62225 `pi-round5/duplicate-rpc/provenance/rpc-queue-duplicate-race/`, task 62497 sequence recorded with `node record-duplicate-race.mjs <pinned-pi> <output>`; the new duplicate push arrives while Pi normalizes the retained 6200×6200 PNG |
| `rpc-startup-placeholder.ndjson` | 62225 `pi-round5/placeholder/invocation.json`, three unmodified stdout replies recorded with `node record-placeholder.mjs <pinned-pi> <output>` and an empty disposable Pi profile |
| `rpc-rewrite-started.ndjson` | 66739 `probe.py`, `modifier.ndjson` and `modifier.stdin.ndjson`, stock Pi 1.8.0 with `--no-session`. Includes input hook, skill and template expansions. Catalog notifications omitted and stdin prompts inserted before their replies. |
| `rpc-rewrite-steer.ndjson` | 66739 `probe.py`, `steer.ndjson` and `steer.stdin.ndjson`, stock Pi 1.8.0 with `--no-session`. Includes a rewritten steer during Bash. Catalog notifications omitted and stdin prompts inserted before their replies. |

Both round-seven captures used `node record-round7.mjs <pinned-pi> <output>`.

The following earlier fixtures are byte-for-byte copies of real Pi output from the packaging
and RPC feasibility spike (CyDo task 62059) and the behavior recheck (CyDo
task 62064). Both used the pinned Pi 1.8.0 CLI against a local provider fixture.

| Fixture | Capture |
| --- | --- |
| `branched.jsonl` | 62059 `pi-verified/history-copy.jsonl` |
| `retries.jsonl` | 62059 `pi-verified/native/2026-12-05T02-02-20-128Z_01a243f0-2060-75c1-afcd-0be6c4521039.jsonl` |
| `aborted-tool.jsonl` | 62064 `recheck/abort.exited.jsonl` |
| `rpc-main.ndjson` | 62059 `pi-verified/main.stdout.ndjson` |
| `rpc-steering.ndjson` | 62064 `recheck/steering.stdout.ndjson` |

`rpc-image-started.ndjson` and `rpc-image-queued.ndjson` preserve the
Pi 1.8.0 RPC records from the round-two verification task (62352),
`images-end/pi-live.log` and `queued-image/pi-live.log`. They contain
the original 4096×64 PNG prompt and the corresponding 2000×31 PNG
echo for an idle prompt and a queued steer.

`switch-correction.jsonl` is the Pi 1.8.0 `custom_message` row from
round-two verification (62352), `live/switch-after.jsonl`. In the unit
fixture the RPC peer binds its parent and content to the test journal
and the actual correction command.

Task 62735 recorded the following unmodified Pi 1.8.0 captures and journals
with `node record-pi-captures.mjs <pinned-pi> <output>`.

| Fixture | Capture |
| --- | --- |
| `rpc-retained-redrive.ndjson` | 62735 `captures/rpc-retained-redrive.ndjson`, clear and resend A and B after Stop |
| `rpc-retained-redrive-image.ndjson` | 62735 `captures/rpc-retained-redrive-image.ndjson`, same sequence with B's original PNG |
| `rpc-retained-fresh-abort.ndjson` | 62735 `captures/rpc-retained-fresh-abort.ndjson`, C starts before retained A and B remains queued |
| `rpc-retained-fresh-abort.session.jsonl` | 62735 `captures/rpc-retained-fresh-abort.session.jsonl`, native order run, C, A |
| `rpc-retained-redrive.session.jsonl` | 62735 `captures/rpc-retained-redrive.session.jsonl`, native order run, A, B |

## Extension UI relay captures

| Fixture | Recorder and scenario |
| --- | --- |
| `rpc-ui-dialogs.ndjson` | `python3 tests/data/pi/record-ui-dialogs.py <pinned-pi> tests/data/pi/rpc-ui-dialogs.ndjson` from the repository root. Runs stock Pi 1.8.0 with a disposable profile and session directory, the repository's loopback Anthropic mock, and an explicit `-e` for the recorder's extension. Includes both RPC directions. |
| `rpc-ui-startup.ndjson` | Task 66739's `probe.py`, `dialog-timeout.ndjson` and `dialog-timeout.stdin.ndjson`, stock Pi 1.8.0 with `--no-session`. The two original stdin lines go immediately after the startup select, before its timeout notification and the `get_state` reply. Both streams are otherwise verbatim. |

In the dialog recording, `/relay-dialogs` opens a select and confirm
concurrently. The client selects `b`, answers the two confirmations
`true` and `false`, submits an empty input, and cancels the editor.
The 500 ms select has no reply. A warning notification reports the
observed outcomes, followed by `setStatus`, `setWidget`, `setTitle`
and `set_editor_text`. An ordinary prompt follows with a catalog-style
info notification during the turn, successful settlement and a
`get_entries` exchange.

## Full-profile captures (extensions, foreign input, session changes)

| Fixture | Recorder and scenario |
| --- | --- |
| `rpc-foreign-run-handled.ndjson` | Task 66739's `probe.py`, `kick.ndjson` and `kick.stdin.ndjson`, stock Pi 1.8.0 with `--no-session`. Unawaited `sendUserMessage` from `/kick`. Catalog notification omitted and stdin prompt inserted before its reply. |
| `rpc-foreign-custom.ndjson` | Task 66739's `probe.py`, `custom.ndjson` and `custom.stdin.ndjson`, stock Pi 1.8.0 with `--no-session`. `sendMessage(..., {triggerTurn: true})` from `/custom`. Catalog notification omitted and stdin prompt inserted before its reply. |
| `rpc-foreign-steer.ndjson` | `python3 tests/data/pi/record-full-profile.py <pinned-pi> tests/data/pi`. Extension queues a steer and a follow-up during a bash sleep while CyDo also steers. |
| `rpc-foreign-compaction.ndjson` | `python3 tests/data/pi/record-full-profile.py <pinned-pi> tests/data/pi`. An extension calls `ctx.compact()` while idle and again during a bash sleep. |
| `rpc-handled-command.ndjson` | Same recorder. `/ping` notifies only, once while idle and once during an active bash turn. |
| `rpc-handled-awaited-run.ndjson` | Same recorder. `/awaited` starts a foreign run and awaits `agent_end`, so the foreign run starts before `handled` and settles after it. |
| `rpc-custom-display.ndjson`, `rpc-custom-display.session.jsonl` | Same recorder. `/custom-display` emits `custom` messages with `display: true` (`probe_note`) and `display: false` (`probe_hidden`), plus the resulting session journal. |
| `rpc-new-session.ndjson` | Same recorder. `/replace` calls `ctx.newSession()`, followed by `get_state` reporting the new `sessionId` and `sessionFile`. |
| `rpc-navigate-tree.ndjson` | Same recorder. `/rewind-tree` calls `ctx.navigateTree(first.id)`, followed by `get_state` and `get_entries(since: leaf)` no longer extending the previous leaf. |
| `rpc-extension-error.ndjson` | Same recorder. `/boom` throws in a command handler, emitting `extension_error` before `handled`. |
| `rpc-custom-opener-fresh.ndjson`, `rpc-custom-opener-fresh.session.jsonl` | Same recorder. Fresh session whose first prompt `/custom-turn` is `handled` and starts a custom-opened turn (`display: true`), creating the journal on the first assistant `message_end`. |
| `rpc-startup-foreign-queued.ndjson` | Same recorder. `session_start` calls `sendUserMessage` without awaiting it while `before_agent_start` waits on a file gate; CyDo's first prompt is queued before `agent_start`, then delivered as a steer after the foreign opener. |
