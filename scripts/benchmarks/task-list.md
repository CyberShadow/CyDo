# Initial task-list benchmark

Run from the root of a disposable worktree on Linux. Build the production
frontend and the release-checked backend.

```sh
nix develop -ic bash -c 'dub build --build=release-checked && npm --prefix web ci && npm --prefix web run build'
```

Create private fixtures with host `python3`. The helper uses a SQLite read-only connection and the
SQLite backup API to include committed data in the WAL. It clears statuses that
trigger startup agent resume on the private copy. Always leave the source DB
read-only and give the fixture server only a private copy. Set `PROJECT` to an existing project path
represented in the snapshot and `WORKSPACE` to its saved workspace key.

```sh
umask 077
DB="$HOME/.local/share/cydo/cydo.db"
PROJECT="$HOME/work/cydo"
WORKSPACE=cydo
mkdir -p tmp/bench/{real,large}/{data,config}/cydo
python3 scripts/benchmarks/task-list-fixture.py "$DB" tmp/bench/real/data/cydo/cydo.db
python3 scripts/benchmarks/task-list-fixture.py tmp/bench/real/data/cydo/cydo.db \
  tmp/bench/large/data/cydo/cydo.db --tasks 60000
cat > tmp/bench/real/config/cydo/config.yaml <<EOF
workspaces:
  ${WORKSPACE}:
    root: "${PROJECT}"
    sandbox:
      isolate_filesystem: false
      isolate_processes: false
      isolate_environment: false
agents:
  claude:
    usage_polling_period: never
  claude-auto:
    driver: claude
    usage_polling_period: never
  codex: {}
default_agent: codex
EOF
cp tmp/bench/real/config/cydo/config.yaml tmp/bench/large/config/cydo/config.yaml
```

If the snapshot has tasks in other workspaces that CyDo needs to resolve at
startup, include those workspace keys and their roots in the private config
for both fixtures.

Start the server in a dedicated terminal. The harness binds the fixture at a
short path inside bubblewrap, keeps the host filesystem read-only, and supplies
only Git and env on the server's executable search path. Stop the instance with Ctrl-C.
Use only a private fixture directory since it becomes writable in the sandbox.
The isolated agent profile means discovery will remove saved import offers
whose histories are absent. The scaling helper excludes those rows before
duplicating metadata. Start measurements after discovery has settled.

```sh
nix develop -ic scripts/benchmarks/task-list-server.sh tmp/bench/real 13940 \
  > tmp/bench/real/server.log 2>&1
```

Open a known deep task TID from the fixture with an appropriate DOM selector.
The application passes the route TID as the WebSocket focus. The runner
records it and verifies that the first packet includes the task when supplied.
The dev shell supplies the pinned Playwright Chromium. Set `BENCH_CHROMIUM`
through `nix develop -ic env` to override its executable. The example measures
the rendered draft of task 64166. The default selector measures a session body
once its loading element disappears. Adjust it to require a transcript row
when testing history with a suitable fixture.

```sh
selector='body:has(.sidebar-item.active[data-tid="64166"]) .welcome-prompt > .session-empty-inner'
server_log=tmp/bench/real/server.log
nix develop -ic env BENCH_SESSION_SELECTOR="$selector" BENCH_SERVER_LOG="$server_log" \
  node scripts/benchmarks/task-list.mjs \
  http://127.0.0.1:13940 /task/64166 5 > tmp/bench/real/loopback.jsonl
nix develop -ic env BENCH_SESSION_SELECTOR="$selector" BENCH_SERVER_LOG="$server_log" \
  BENCH_BANDWIDTH=50mbit BENCH_RTT=20ms node scripts/benchmarks/task-list.mjs \
  http://127.0.0.1:13940 /task/64166 5 > tmp/bench/real/throttled.jsonl
```

For the transcript case, add `--transcript-focus --fixture-home tmp/bench/real/home`
when creating the real fixture, and use the corresponding private home for the
large fixture. The script prints `transcript_focus_tid`; it writes 2,000 Claude
JSONL events by default. Pass a count after `--transcript-focus` to change it,
or pass `--transcript-focus huge` for a transcript of about 20 MB.

```sh
selector="body:has(.sidebar-item.active[data-tid=\"$TID\"]) .message.user-message"
nix develop -ic env BENCH_SESSION_SELECTOR="$selector" BENCH_SERVER_LOG="$server_log" \
  BENCH_HISTORY_LOG=1 node scripts/benchmarks/task-list.mjs \
  http://127.0.0.1:13940 "/task/$TID" 5
```

Set `TID` to the printed transcript focus. Pass `BENCH_WARM_FOCUS=1` to prime
the backend before measuring. A throwaway Chromium context opens the focused
task directly on the fixture server and waits for both history replay and
catalog loading to finish. It closes before the fresh measured contexts
open through the proxy.
For cold runs, start a fresh fixture server before each navigation so CyDo
reads the transcript anew. `BENCH_HISTORY_LOG=1` includes the server's
`Replayed history for task` entries as `serverHistory`, with frames, bytes and
selection time. Each connection's `historyEnds` records replay completion times
relative to navigation and the number of catalog packets that preceded each end.

Stop the server and repeat with the `large` fixture and fresh output files.
Run only one benchmark client against the isolated server at a time so the
runner can match the new `task-list-bootstrap` log entries to that navigation.

Both benchmark runners accept `BENCH_BANDWIDTH` in decimal `mbit` and
`BENCH_RTT` in `ms`. The proxy limits each WebSocket direction independently
and adds half the round-trip time to each chunk after serialization. HTTP
assets use loopback without shaping. Compare the app socket's first-to-final task-list time to its total
list wire bytes divided by the configured rate (6,250 bytes/ms at 50 mbit/s).
Scheduling gaps, non-list messages and backpressure can increase that time.
The runner requires a complete task list on the app connection and a single
initial attention snapshot on the notification worker connection. Its task IDs
must be a subset of the tasks marked as needing attention in the complete
catalog. Opening a task can clear its attention between the two captures, or
send a live attention update after the snapshot. Only live attention updates
may follow the snapshot. The snapshot wire budget is 256 bytes for the
envelope plus 1 KiB per entry.

## Real server metrics

Each JSON line corresponds to a fresh browser context with a 1440 × 900 viewport.
The runner prints the lines only after all runs succeed.

- `wireByConnection` describes app and notification worker traffic separately.
  The list bucket timestamps are relative to navigation and measured when the
  proxy forwards bytes. Wire counts include downstream WebSocket frame headers
  and exclude the handshake and TCP/TLS overhead. The first run also estimates
  compressed sizes with default zlib level, a 15-bit window and context
  takeover. The estimate runs after measurement and excludes compression CPU.
- `dom` records DOM insertion and a two-animation-frame paint proxy for the
  sidebar shell, first task row and selected session.
- `measures` records binary-to-text decode, JSON parse and synchronous packet
  ingest per packet. Ingest may batch several packets after their decode and
  parse pairs. The i-th measure of each phase belongs to packet i.
  `processedMs` is the final completion mark relative to
  navigation. Renderer trace totals include nested work. Heap reports CDP's V8
  used, total and backing storage sizes without forced GC.
- `serverPackets` reports zero-based packet index, rows, payload bytes and
  build and serialization times in microseconds. Each packet is planned and
  built in its own event-loop turn.
- Field sizes use compact JSON re-encoding and include property names and
  colons. The difference from payload size includes the envelope, inter-entry
  commas and serializer differences.

## Synthetic catalog

Use the same normal frontend build. The loopback Vite preview supplies the
bundle and a synthetic WebSocket peer sends the handshake, workspace list and
four permessage-deflate binary snapshot packets totaling 60,000 entries across
event-loop turns.
It honors the focus query by placing the task, ancestors and direct children
in the first packet. The browser runs the
real connection, buffering, task manager, store and UI. The fixture contains
no database, agent, history or notification workload.

```sh
nix develop -ic node scripts/benchmarks/catalog.mjs tmp/bench/catalog-loopback 5
nix develop -ic env BENCH_BANDWIDTH=50mbit BENCH_RTT=20ms \
  node scripts/benchmarks/catalog.mjs tmp/bench/catalog-throttled 5
nix develop -ic node scripts/benchmarks/catalog-stats.mjs tmp/bench/catalog-loopback
```

The catalog output path must be new. After every trial and the profile
validate, the runner publishes the directory atomically. It contains
`run.json` with run metadata, timings, the heap measurement and symbols from
the served bundle, and `profile.cpuprofile` for DevTools. Statistics require
that complete pair, verify the profile’s SHA-256 against the manifest, and
exclude the profile trial from medians. Timed spans
cover decode, parse and ingest and exclude network waits, frame scheduling and
render work after publication. Use `BENCH_ROUTE=/` to benchmark the welcome
page and `BENCH_SEARCH=1` to open Search before sending the packets. Pass
these options through `nix develop -ic env` as shown above. A run count of
zero collects the profile trial and leaves the timed trial list empty.

For a paired comparison, build the baseline commit in a separate worktree.
Run the build commands from each worktree so each gets its own generated
protocol and dependencies. For Stage 0, the base is `c965694d1`.

```sh
git worktree add --detach /tmp/cydo-catalog-baseline c965694d1
(cd /tmp/cydo-catalog-baseline && nix develop -ic npm --prefix web ci &&
  nix develop -ic npm --prefix web run build)
nix develop -ic npm --prefix web ci
nix develop -ic npm --prefix web run build
for cpu in 1 4; do
  nix develop -ic env BENCH_CPU="$cpu" \
    BENCH_BASELINE_DIST=/tmp/cydo-catalog-baseline/web/dist \
    node scripts/benchmarks/catalog.mjs "tmp/bench/catalog-paired-$cpu" 5
done
```

`BENCH_CPU` sets page CPU throttling via CDP and defaults to 1. Both builds
use the same 60K fixture, connection options and protocol fingerprint. On
odd-numbered rounds the baseline runs first, and on even-numbered rounds
the variant runs first. The runner opens a fresh browser context for each
trial. In `run.json`, `trials` and `baselineTrials` use the same round order.
Each trial records host load averages before send and after completion,
elapsed milliseconds from the first packet send to the complete mark,
and the time to the first renderer paint after a sidebar row appears in
the DOM. The paint metric applies to sidebar routes. Compare paired
ingest, elapsed and paint times from the raw trials. The extra CPU profile
uses only the variant build and is separate from the timed rounds.

## Before and after each change

Record medians of five cold contexts for each fixture in both network modes.
Keep the saved DB snapshot, selected task, viewport, build type, browser
version, hardware and throttle settings fixed. Recreate private server copies
from that snapshot if a run can mutate fixture state. Save the raw JSON and
record first list byte, first-row and selected-session paint proxies, summed
decode/parse/ingest, final completion, per-packet server build and JSON times
and bytes, and worker wire bytes. For the synthetic fixture record parse and
ingest medians.

## Reconnect

Use `BENCH_RECONNECT=1` with the synthetic runner to pair a cold 60,000-task
load with each reconnect scenario. It reports compressed WebSocket bytes
including frame headers and synchronous browser ingest in milliseconds.
The scenarios cover an empty delta, 50 changed rows, 50 changed plus 500
deleted, and an epoch mismatch that forces the full list. Results are in
`reconnect.json` in the output directory.

```sh
nix develop -ic env BENCH_RECONNECT=1 BENCH_CPU=1 \
  node scripts/benchmarks/catalog.mjs tmp/bench/catalog-reconnect 5
```

With the real-server runner, `BENCH_RECONNECT=1` drops the proxied app socket
after the cold catalog is loaded. It records the next catalog's wire bytes
and ingest time, and matches the reply against the server's
`task-list-resume` log line.

## Warm load

A warm load is a new page whose browser profile already holds the encrypted
catalog cache. Both runners keep the profile on disk, turn the HTTP cache off
and time from navigation, so a warm and a cold load differ only in the
database. CPU throttling slows the page's main thread only, not WebCrypto,
gzip or the cache worker.

Each result has, in milliseconds:

- `cacheReadMs`, from opening the database to the end of the read;
- `rootsMs`, without a focused task only, decrypting and unpacking the roots
  record and the journal before the top-level tasks are shown;
- `decodeMs`, decrypting, unpacking and folding the snapshot and journal;
- `heldMs`, how long live frames waited for the cache;
- `ingestMs`, the synchronous catalog ingest;
- `firstRowPaintMs`, `completeMs` and `completePaintMs`, from navigation to the
  first sidebar row, the complete mark and two frames after it.

`wireBytes` counts the task-list frames.

Without a focused task the first sidebar row is a top-level task from the roots
record, painted before the snapshot is decoded. With one it is the focus group.
Run the synthetic runner with and without a task in `BENCH_ROUTE`, such as
`/platform/frontend` and `/platform/frontend/task/120`, to time both.

```sh
nix develop -ic env BENCH_WARM=1 BENCH_CPU=4 \
  node scripts/benchmarks/catalog.mjs tmp/bench/catalog-warm-4 5
```

The synthetic runner seeds one profile with a snapshot and another with a full
journal behind it: 63 entries of 10 rows, because the 64th compacts it. Each
trial loads a copy. The scenarios are a cold load, an empty delta, 50 changed
rows, 50 changed plus 500 deleted, the journal, and a base the server refuses.
Each resume is followed by one live update. Set `BENCH_BASELINE_DIST` to add a
cold load of another build to every round. Results are in `warm.json`.

With the real server, `BENCH_WARM_CACHE=1` pairs a cold load in an empty profile
with a warm one in a seeded copy, and adds `sessionPaintMs`, the paint of
`BENCH_SESSION_SELECTOR`. Use the transcript fixture above to time the focused
task's transcript. Seeding primes the server, so both sides read a cached
transcript.

```sh
selector="body:has(.sidebar-item.active[data-tid=\"$TID\"]) .message.user-message"
nix develop -ic env BENCH_WARM_CACHE=1 BENCH_CPU=1 \
  BENCH_SESSION_SELECTOR="$selector" BENCH_SERVER_LOG="$server_log" \
  node scripts/benchmarks/task-list.mjs http://127.0.0.1:13940 "/task/$TID" 5
```
