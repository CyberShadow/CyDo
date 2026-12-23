# Usage history

CyDo records plan utilization and token usage by provider account label.
Set `provider_account_label` to the same value on agent configurations that
use the same provider account. The label defaults to the configured agent
name. Pool tasks use the label of the member that runs them. CyDo looks up
the label when it records usage, so config reloads apply to later observations.
When an agent’s label changes, connected browsers receive its updated label.
Live plan observations come from successful polls and session pushes. CyDo
groups successive observations into a run when utilization and period agree,
reset times differ by at most 120 seconds, and observations are at most an
hour apart. Pace uses the held run, including between connected runs. Its
window starts at the stored reset time minus the period, or at the last
observation before a detected early reset that kept the same reset time.
Live tokens come
from Claude turn results, Codex cumulative usage
updates, and Antigravity prompt replies. CyDo stores token totals in five-minute
buckets. Input is uncached input, cache reads and writes have their own
counters, and reasoning is part of output.

## View usage history

Click the sidebar usage banner to open the history for the active account.
Choose an account and a range of 1, 7, 30, or 90 days. The plan chart shows
observed utilization, with breaks where observations are more than an hour
apart. Projected usage shows the estimated utilization at reset if the
current pace continues. New usage messages for the selected account refresh
the history from the server. Every plan limit with data is plotted. The token
chart shows millions of tokens per bucket and can group by model or by token
kind.

On long ranges such as 90 days, several readings can share a pixel. The tooltip
shows one of those readings. Use a shorter range or open the data table to see
each reading.

When an account has more than eight limits, colours repeat with different dash
patterns. A short dashed run may be invisible, and single-reading dots from
limits that share a colour look the same. The tooltip and data table identify
each limit.

## Work per 1% of plan used

This chart shows how much work 1% of one plan limit buys, and when that
changed. Pick the limit with **Plan limit**. The first limit that is not
model-specific is selected at first. The chart always covers the whole
recorded history, independently of the range selector.

### How to read it

- **Unit.** "Average mix" weights each token by its fitted cost, scaled so that
  the average token of your history counts as one. "Raw tokens" counts every
  token as one, so a change in what you do also moves the value. Both show the
  same changes.
- **Days.** Each day is a mark whose shade covers its 80% range: strong and
  short when certain, faint and long when the plan readings moved little. A
  cross marks a day left out of the fit. The tooltip says why.
- **Level.** The step line is one value per stretch between changes, with its
  80% band. It breaks across more than 7 days without evidence.
- **Changes.** A dashed vertical line names what changed and by how much.
  "Allowance ×2.3" means 2.3 times as much work per 1%. Every other label names
  a cost: "Cache read cost ×1.8" or "Opus output cost ×0.5". The tooltip on
  the day of the change gives its 80% range and the confidence that something
  changed, never more than "over 99.9%". That confidence says how rarely noise
  alone would produce a change this large. It does not say that the name, date
  or size is right.
- **Possible changes.** A fainter line, such as "Possible change: allowance
  ×1.3, 97%", marks a change that is not certain enough to split the level: it
  has a confidence between 95% and 99%. About 3–5% of limits without any change
  show one at any time.
- **Details.** Hover a day for its value, tokens, plan points, level, live or
  imported origin, and token shares by model and kind. **View work per 1% of
  plan used data** holds the same per day, plus a cost table: MTok per 1% for
  each model and token kind. The table shows the current stretch between
  changes; once there are several, **Period** picks an earlier one, and
  hovering the plot previews the stretch under the pointer. A blank cell has
  no tokens on the days used for the fit, cannot be measured, or has a range
  spanning more than 4×; hover it, or use a screen reader, for the reason.
  When a limit cannot measure its own token kind ratios, it borrows them from
  another limit if one qualifies, which the details name.
- **States.** "Calculating…" lasts until the level is ready. Bands follow. With
  under 4 days of evidence or 10 plan points, only raw daily values show, with
  "Not enough data for a level yet". Without enough comparable days, day
  ranges show the rounding of the plan readings only, and the chart says so.

The newest evidence is up to 3 hours old: it ends with the last completed
3-hour block. An open chart asks again when any account's usage updates after
the next block has closed.

### Method

The server cuts the plan readings into blocks at local midnight and every 3
hours after it, and pairs each block's rise in plan points with the tokens
recorded in it, counted 7.5 minutes after the middle of their five-minute
bucket because plan readings trail tokens. A day is left out as suspect when the
plan rose with almost no recorded tokens: an increase counts as dry when its
tokens per point are under a tenth of the limit's median, and a day is suspect
when its dry increases are at least 2 points and over 25% of its increases. A
suspect day of a limit without a model restriction applies to all such limits
of the account.

The browser fits the cost as the product of an allowance, a factor per model,
a factor per token kind, and a factor per model and kind. It then adds one
change at a time, refitting everything, while a scan test finds more than noise.

- **Scan.** For every model, kind, cell or the allowance, and every day it may
  change on, estimate how much the error would drop with a change there. The
  statistic is the largest of these drops.
- **Noise.** Redraw the errors of whole days (and, separately, what is left of
  each 3-hour block) around a fit that already has the two most promising
  changes, so that real changes do not count as noise, and scan each redraw
  again. The share of redraws that reach the observed statistic is p. The test
  also counts an error that all blocks of a day share. A fixed random seed
  keeps p from flickering.
- **Stop.** A change is added only while p is below 0.01. The first step with p
  between 0.01 and 0.05 gives the possible change, with a confidence of 1 − p
  for the step's p, if a change that can be refitted and named has its own p
  below 0.05.
- **Confidence.** The displayed confidence is 1 − p. It is the confidence that
  something changed, not that the name, date or size shown is right.
- **Name.** The best few dates of each variable are refitted. A change can stand
  for its breadth (the allowance, a model or kind, or a cell) only if its own
  drop is significant at the threshold in use, 0.01 or, for a possible change,
  0.05. The broadest breadth with such a change is taken, and in it the one
  that fits best. A narrower variable within 3 calendar days replaces it if it
  fits better and that variable, on that day, adds to it with p below 0.2. A
  narrower name is therefore a best guess: it need not be significant on its
  own.
- **Nothing to name.** A step can have p below 0.01 while no change that can be
  refitted reaches 0.01 on its own, for example when the largest drop belongs
  to a change that cannot be measured. Then the change named with 0.05 in place
  of 0.01 is shown as possible if its own p is below 0.05, with a confidence
  of 1 − p for that p, not the step's. No further change is looked for.

A stretch needs at least 4 days for an allowance change, and 3 days on which a
model, kind or cell is active (with 4 fitted days) for the others. At most 8
changes are found. **The constants of the test were tuned on simulations of the
same kind as the figures below, though with other seeds.**

Level bands come from 200 resamples of the days.

### How reliable changes are

These figures come from synthetic histories. "Day scatter" is how much a day's
plan readings scatter against its tokens. In the two-model mix, the second
model takes 0–60% of each day's tokens at random and costs 3× as much per token.
Day errors are either normal or "real-shaped": drawn from the day errors of
real limits, which have heavier tails.

**A history without any change shows one in about 1–2% of cases at 30 days, and
about 1% beyond.** By history length (30 days, 120 days, 1 year and 2 years),
with half of each cell's errors normal and half real-shaped (2,000, 1,000, 600
and 300 runs):

| Day scatter | Claude-like mix | Codex-like mix | Two models |
| --- | --- | --- | --- |
| 6% | 0.8 / 0.8 / 0.8 / 0.3% | 1.9 / 0.8 / 1.0 / 1.0% | 1.8 / 0.7 / 0.8 / 0.7% |
| 13% | 0.8 / 1.3 / 1.3 / 0.3% | 2.2 / 1.8 / 1.0 / 1.3% | 1.9 / 1.2 / 0.8 / 1.0% |
| 20% | 0.7 / 1.0 / 0.7 / 1.0% | 1.9 / 1.6 / 1.5 / 0.3% | 1.4 / 1.0 / 0.5 / 1.3% |
| 27% | 1.1 / 1.8 / 1.2 / 1.0% | 1.9 / 1.9 / 1.7 / 1.0% | 2.0 / 1.0 / 1.5 / 0.3% |

- Pooled over mixes and scatters, the rate at the four lengths is 1.2, 1.0, 1.0
  and 0.4% with normal errors, and 1.9, 1.5, 1.1 and 1.2% with real-shaped ones.
- Looking again as data arrives adds up: while an unchanged history grows from
  30 to 120 days, checked every 4 days, a false change shows at some point in
  12–13% of histories with real-shaped errors (Claude-like mix, 6% and 13%
  scatter, 1,000 runs each), and in 4–6% with normal ones (400 runs each).
- False changes are rare but not always small: their median size is ×1.6, and
  ×1.3–2.3 by mix and scatter. Check the tooltip's range before trusting a
  change.

How often a doubled allowance is found within 2 days of its date, by days with
evidence since the change (one model, normal errors, 100 runs each). At 6% day
scatter:

| History | 4 days | 6 | 10 | 14 | 20 |
| --- | --- | --- | --- | --- | --- |
| 30 days | 100% | 100% | 100% | 100% | 100% |
| 60 days | 100% | 100% | 100% | 100% | 100% |
| 120 days | 100% | 100% | 100% | 100% | 100% |
| 1 year | 100% | 100% | 100% | 100% | 100% |
| 2 years | 100% | 100% | 100% | 100% | 100% |

At 13% scatter it is found in 99–100% of runs in every cell. At 27%:

| History | 4 days | 6 | 10 | 14 | 20 |
| --- | --- | --- | --- | --- | --- |
| 30 days | 71% | 88% | 96% | 94% | 93% |
| 120 days | 58% | 80% | 93% | 93% | 95% |
| 1 year | 37% | 55% | 90% | 91% | 98% |
| 2 years | 43% | 38% | 94% | 90% | 94% |

A found allowance change is named correctly in all but 0–1% of these runs. At
27% scatter, 1 and 2 year histories also show a second, false change in up to
16% of runs.

A temporary change needs both of its edges found. For a doubled allowance at 6%
scatter (real-shaped errors, 100 runs each):

| Length | 60-day history | 120 days | 1 year |
| --- | --- | --- | --- |
| 7 days | 97% | 82% | 14% |
| 14 days | 100% | 100% | 99% |
| 30 days | 100% | 100% | 100% |

**A one-week change in a long history is mostly missed.**

Changes of a single cost are harder than changes of the allowance, the more so
the noisier the data. At 13% scatter, a halved output cost is found in 34–54%
of histories, and a halved cache write cost of the main model alone in 8% or
fewer (30-day histories 15 days after the change, and 120-day, 1-year and
2-year ones 20 days after; 100 runs up to 120 days, 50 beyond; real-shaped
errors). These mixes let token kinds vary independently. Real kinds rise and fall
together, so naming is worse in practice.

### Correlated days

The test treats days as independent. If neighbouring days err together, it
reports more false changes than its threshold says. At 13% scatter (Claude-like
mix, real-shaped errors; 2,000 runs, 1,000 at 1 year), where uncorrelated days
give about 1%:

| Correlation of neighbouring days | 30 days | 120 days | 1 year |
| --- | --- | --- | --- |
| 0.15 | 2% | 2% | 2% |
| 0.3 | 6% | 8% | 7% |
| 0.5 | 18% | 27% | 28% |

How much real days correlate is not yet known: the data is too short to tell it
from zero. Redrawing runs of days would tolerate correlation better, but finds
temporary changes less often.

### Follow-ups

1. Keep stretches that cannot be fitted out of the days that are redrawn, then
   re-run the calibration. See the stretch without plan rise below.
2. Measure the correlation of day errors again once a limit has about 100 days
   with evidence.
3. Build the matrices of a gain and its residual moments from one predicted
   rise. The matrices use the rise the weights were built from, the moments
   that of the current fit, so a gain is an approximation. p stays calibrated
   because observed and simulated residuals take the same path.

### Limits of the chart

- It describes recorded work. Use outside CyDo lowers it, and only the clearest
  cases are marked suspect. Tokens credited to the wrong account are not
  detected.
- A label names the broadest variable that fits, and is not proof of cause;
  another may fit about as well. A true date can lose to a neighbouring one.
- When the plan percentage does not move for several days despite usage, the
  test may miss that stretch, and other changes of the same limit with it: the
  days without rise stay in the noise and widen it. In a synthetic design (30
  days, days 11–15 with usage but no rise, a changed cache read cost after
  them, 3% day scatter, 20 seeds), the stretch was told apart in 12 runs, and no
  change was reported in 4, 2 of them without a possible change either. A real
  limit has had such a stretch. Such days are not left out as suspect, which
  only concerns a rise without tokens.
- The test takes borrowed token kind ratios as exact. Slow drifts, and changes
  in both directions at once, have not been simulated.
- Level bands keep change dates fixed and treat days as independent, so they
  are probably too narrow. A blank near the 4× cutoff depends on the random
  resamples.
- If two token kinds keep an exact fixed ratio, one is held at the reference
  cost and the other then counts as measured.
- Past values shift slightly as data arrives, and the stretch just before the
  last completed block can still change until the next block closes. Blocks,
  and so the fit, depend slightly on your time zone.
- Live Claude tokens are stamped at the end of a turn, so live days scatter
  more than imported ones.
- Antigravity limits show a level only once live tokens accumulate.
- A day with a very uncertain value can reach beyond the scale. A day lying
  wholly above it shows as a point on the top edge.

## Backfill from existing history

The development importer reads plan observations from Prometheus and tokens
from local Claude transcripts and Codex rollouts. It uses
`llm_plan_used_ratio`, `llm_plan_reset_timestamp_seconds`, and
`llm_plan_window_seconds` at a five-minute step. Claude messages are
deduplicated by message ID across projects, forks and subagents. The importer
assigns Claude tokens using the first available mapping in this order.

1. Match the session ID to a CyDo task and look up its configured agent name
   in `claude_agents`. For files anywhere under a session's `subagents`
   directory, the session ID comes from the directory above `subagents`.
   This lookup works even when the parent transcript is missing.
2. Look up the session's `session-owner` row's `accountUuid` in
   `claude_session_owner`. Subagent transcripts share their parent session's
   owner. Multiple UUIDs can supply the same label. Different mapped labels
   conflict when the task lookup supplies no label.
3. Skip the message. The dry run reports skipped token totals grouped by task
   agent name when any copy has a known task agent, or by “no task” otherwise.

The importer uses the last copy's token values. When several transcripts hold a
message, the importer prefers the one whose own process wrote it. Otherwise
it uses the copies, preferring task labels over owner labels and then the
copy showing the latest process start. Remaining label conflicts stop the
import. Claude Code 2.1.354 reports only `tokenSource` and `apiProvider` in
its initialize reply's account object when using `CLAUDE_CODE_OAUTH_TOKEN`.
The `session-owner` rows are available for sessions with a stored login.

The importer identifies Codex usage records by turn ID and cumulative token
counters across current and archived rollouts. Homes mapped to the same
account share deduplication and fork history. When several homes contain
the same rollout, prefix lookup uses its longest copy. For records without
a turn ID, the importer uses the thread ID, timestamp, and cumulative counters.
The importer processes rollouts in their recorded UTC creation order.
A legacy fork copies its parent's records with new timestamps. The importer counts each copied
record once at the parent's timestamp and continues the fork's own counting
from the last copied record. After a Codex Undo or paginated fork,
the importer starts with the latest usage record in the referenced
`history_base` prefix. It still counts usage from removed turns in the
original rollout.

If a Claude transcript or Codex rollout contains an invalid JSON line, the
importer skips the entire file. Both import modes report its path and first
invalid line number. A skipped Codex rollout is unavailable for fork prefix
lookups. Schema and mapping errors still stop the import.

**Stop the CyDo server before importing into its database.** The importer
fails immediately if a writer holds the database lock. A server between
writes may hold no lock, so the lock check cannot detect every running server.
For a trial import, use a database copy.

Run the following commands from the repository. Set the source database
path, stop the server using that database, then make a private copy and
set up a minimal configuration for the migration.

```sh
source_db=/absolute/path/to/production/cydo.db
trial_dir=$(mktemp -d)
db_copy="$trial_dir/home/.local/share/cydo/cydo.db"
mkdir -p "$trial_dir/home/.config/cydo" "$(dirname "$db_copy")" "$trial_dir/run" "$trial_dir/tmp"
mkdir -m 700 "$trial_dir/runtime"
nix develop -ic sqlite3 -readonly "$source_db" ".backup '$db_copy'"
printf 'workspaces: {}\n' > "$trial_dir/home/.config/cydo/config.yaml"
cydo_build=$(nix build --no-link --print-out-paths .#cydoDebug)
(
  cd "$trial_dir/run"
  env -i PATH="$PATH" HOME="$trial_dir/home" \
    XDG_CONFIG_HOME="$trial_dir/home/.config" XDG_DATA_HOME="$trial_dir/home/.local/share" \
    XDG_RUNTIME_DIR="$trial_dir/runtime" TMPDIR="$trial_dir/tmp" \
    CYDO_LISTEN_ADDRESS=127.0.0.1 CYDO_LISTEN_PORT=3951 \
    sh -ec 'printf "temporary-import-password\n" | "$1" passwd; exec "$1" server --no-resume-tasks' \
    sh "$cydo_build/bin/cydo"
)
```

The server migrates the database and pauses eligible in-flight tasks on the
copy. Wait for the backend to start listening, then stop it with Ctrl+C.
Save the mapping template below as `$trial_dir/mapping.json` and fill in the
placeholders. Run the preview and review its counts before starting the
write on the copy.

```sh
nix develop -ic sh -c 'exec "$CYDO_TEST_PYTHON" "$@"' sh scripts/usage-import/usage_import.py --db "$db_copy" --mapping "$trial_dir/mapping.json" --dry-run
nix develop -ic sh -c 'exec "$CYDO_TEST_PYTHON" "$@"' sh scripts/usage-import/usage_import.py --db "$db_copy" --mapping "$trial_dir/mapping.json"
```

With `--dry-run`, the script reports run counts by account and row ID and
bucket counts by account and model. Use `--only plan` or `--only tokens` to
import one source. The default database is `$XDG_DATA_HOME/cydo/cydo.db`, or
`~/.local/share/cydo/cydo.db` when `XDG_DATA_HOME` is unset. Pass `--db`
explicitly for the legacy `data/cydo.db` path. Start and stop the matching
CyDo backend on the target database first if it needs migration. The
importer requires schema version 53 and checks for the four usage tables.

The importer replaces existing imported history for the mapped rows and
accounts in one transaction. Each plan row is imported up to, but excluding,
its first live observation. Each account's token import stops before its first
live bucket. In the absence of live history the cutoff is the current time.
The mapping supplies metadata for imported rows. An empty import removes
the previous metadata for that row. When a row has a live run, the
importer preserves its live metadata.

## Map the sources to provider account labels

Use this JSON template with the account labels from your CyDo configuration.
In the Claude entries, list Claude agent names and their effective labels in
`claude_agents` and any known stored-login UUIDs in `claude_session_owner`.
The importer combines each map across all Claude entries. Give each agent
name one mapping and each UUID one label across the file. An agent mapping can
be a single label or a list of ranges. Include only `label` in the first
entry. Each later entry must contain `label` and an ISO 8601 `from` timestamp
with a timezone and up to six fractional digits. List the start times in
strictly increasing order. Each label applies from its start time through the
next switch, with the switch instant itself assigned to the new label.

The importer chooses the label at the start of each Claude process. The
first process starts at the transcript's first timestamped row. The next
process starts at the first timestamped row after a `cost-state` exit record,
or when the recorded CLI version changes. A same-version resume after a
process kill or an undo that truncates its exit record can keep the previous
process's label.

Subagents inherit the parent process active at the time of each message.
If the parent transcript is missing or skipped, the earliest timestamped
subagent row supplies the start time for all its children.

Copied history follows the same rule. In a CyDo fork or pre-undo backup, a
process also starts at the first timestamped row at or after the creation
of that task or of any fork or backup it was copied from. Copy tasks with
no creation time (NULL or zero) add no boundary, so a same-version copy
can keep its source process's label.

A native Claude Code fork is recognized by assistant rows whose
`requestSessionId` names another session. Its own process starts at its
leading enqueue row, or after the last such assistant row if it has none.
Native forks do not copy exit records. If the original is unavailable,
only version changes separate the processes in the copied history.

Each supplied label's imported token buckets are replaced, including when
there are no matching messages. Replace angle-bracketed placeholders and adapt the series to the
accounts and rows in your archive. Each token entry specifies one Claude config directory or one
Codex home. Use an empty list for a source with no entries. A missing
Prometheus label matches an empty string. Use an array of match objects to
merge old and new series for the same row, as in the Anthropic example below.
The importer rejects duplicate entries for an account and row ID.
The optional `models` field associates a row with specific models.

```json
{
  "tokens": [
    {
      "claude_config_dir": "/path/to/claude-config-dir",
      "claude_agents": {
        "claude-1": "claude-personal",
        "claude-auto-1": [
          {"label": "claude-personal"},
          {"from": "2026-12-09T07:15:00Z", "label": "claude-work"}
        ]
      },
      "claude_session_owner": {"00000000-0000-4000-8000-000000000001": "claude-personal"}
    },
    {"account": "<codex-account-label>", "codex_home": "/path/to/codex-home"}
  ],
  "plan": {
    "prometheus": "<prometheus-base-url>",
    "series": [
      {
        "match": [
          {"provider": "anthropic", "account": "", "window": "5h", "scope": "all"},
          {"provider": "anthropic", "account": "1", "window": "5h", "scope": "all"}
        ],
        "account": "claude-personal", "row_id": "five_hour", "label": "5h"
      },
      {
        "match": {"provider": "anthropic", "account": "1", "window": "7d", "scope": "fable"},
        "account": "claude-personal", "row_id": "model_scoped:Fable", "label": "Fable week", "models": ["fable"]
      },
      {
        "match": {"provider": "openai", "account": "", "window": "7d", "scope": "all"},
        "account": "<codex-account-label>", "row_id": "codex:primary", "label": "Week"
      },
      {
        "match": {"provider": "google", "account": "", "window": "5h", "scope": "gemini"},
        "account": "<agy-account-label>", "row_id": "model:gemini-5h", "label": "Gemini 5h", "models": ["gemini"]
      },
      {
        "match": {"provider": "google", "account": "", "window": "5h", "scope": "3p"},
        "account": "<agy-account-label>", "row_id": "model:3p-5h", "label": "Third-party 5h", "models": ["3p"]
      }
    ]
  }
}
```

| Driver | Row IDs | Mapping details |
| --- | --- | --- |
| Claude | `five_hour`, `seven_day`, `seven_day_opus`, `seven_day_sonnet`, `model_scoped:<display name>` | Restore the display-name casing for model-scoped rows. [Standard windows](../source/cydo/domain/usage/claude_usage.d#L53) · [Model-scoped IDs](../source/cydo/domain/usage/claude_usage.d#L166) |
| Codex | `<limitId>:primary`, `<limitId>:secondary` | Map by plan and limit ID. For example, a Pro plan has one seven-day primary window. [ID construction](../source/cydo/domain/usage/codex_usage.d#L81) · [Primary and secondary slots](../source/cydo/domain/usage/codex_usage.d#L104) |
| Antigravity | `model:<scope>-<5h\|weekly>` | Use the bucket ID with the `model:` prefix. A Prometheus `7d` window maps to the `weekly` suffix. [Bucket IDs](../source/cydo/agent/drivers/agy.d#L3691) |

## Accepted limits

- An undo that removes a process start can leave subagent transcripts under
  the source session. Messages in those transcripts use the preceding process.
- A native Claude fork whose original transcript is unavailable cannot recover
  same-version resumes or CyDo copy creation boundaries in the copied prefix.
  Without a leading enqueue, trailing copied rows can make the fork's own
  start appear earlier. Older native forks without `requestSessionId` are
  treated as ordinary transcripts.
- Changing the provider account label starts recording under the new label.
  When the agent name supplies the label, renaming the agent has the same
  effect. Use distinct labels for distinct provider accounts.
- Live recording starts when the feature is deployed. Earlier history depends
  on the import sources. Antigravity has no on-disk token source for the
  importer. Copilot, Pi, and OpenCode usage are outside recording coverage.
- The Prometheus collector and CyDo poll separately, so imported and live
  percentages can differ in rounding. The importer walks back in 30-day
  chunks for each mapped row and stops at the first chunk with no samples
  from any of its selectors. A gap of 30 days or more in the row that leaves
  an empty chunk can exclude earlier history.
- Claude tokens are stamped at result time in live recording. A turn killed
  before its result loses its live token record.
- A Codex thread first resumed from before token recording was deployed may
  count a replayed `last` vector once. The same applies to a fork whose first
  push repeats a prior snapshot. The first reply after a live Undo can be
  undercounted.
- Codex child threads whose spawn model was unseen have an unknown live
  model. Within a turn, live usage after a `model/rerouted` notice is credited
  to the rerouted model. The importer uses the latest preceding
  `turn_context.model`.
- When a Codex thread switches to a model with a smaller context window, Codex
  may first compact the history with the previous model inside the newly
  accepted turn. Usage pushes carry no model, so those compaction tokens are
  credited to the new model. Totals are unaffected.
- The importer reads uncompressed Codex JSONL. Compressed `.jsonl.zst`
  rollouts are outside its coverage. If a `history_base` prefix is missing or
  the longest available copy is too short,
  the importer starts without a watermark, counts the first `last` vector
  and reports the missing prefix in dry-run output. If a legacy fork's
  parent rollout is missing, the importer counts copied usage once at the
  fork's timestamp and reports the missing parent in dry-run output. The live
  cutoff still applies to that copied usage. A turnless legacy fork with a
  different thread ID can count usage copied from its parent twice.
- Antigravity fixtures confirm that input excludes cache reads and output
  includes thought tokens. Subagent usage is unverified, and usage after the
  last prompt reply is lost. [Cache fixture](../tests/data/usage-history/agy-nonzero-cache-reply.json) · [Thought fixture](../tests/data/usage-history/agy-nonzero-thought-reply.json)
- A plan polling period over an hour makes every interval a gap. Late
  observations are dropped. A change that reverses between polls can be
  missed. Usage history is retained indefinitely.
