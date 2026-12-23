"""Backfill CyDo usage history from a Prometheus archive and local transcripts."""

import argparse
from bisect import bisect_right
from collections import Counter
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
import json
import os
import re
from pathlib import Path
import shutil
import sqlite3
from tempfile import TemporaryDirectory
import time
from urllib.parse import urlencode
from urllib.request import urlopen


EXPECTED_USER_VERSION = 53
TABLES = {
    "plan_usage_runs", "plan_usage_rows", "token_usage_buckets", "token_usage_watermarks",
}
STEP = 300
CHUNK = 30 * 86400
RUN_GAP = 3600
RESET_JITTER = 120
METRICS = (
    "llm_plan_used_ratio", "llm_plan_reset_timestamp_seconds", "llm_plan_window_seconds",
)
CLAUDE_COUNTS = (
    "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens",
)
CODEX_COUNTS = (
    "input_tokens", "cached_input_tokens", "cache_write_input_tokens",
    "output_tokens", "reasoning_output_tokens",
)
ZERO = (0, 0, 0, 0, 0)
STOP_SERVER = "Stop the CyDo server before importing into its database."


def build_runs(observations):
    runs = []
    for observation in observations:
        t = observation["t"]
        values = {key: value for key, value in observation.items() if key != "t"}
        if runs:
            previous = runs[-1]
            if t < previous["last"]:
                continue
            reset, previous_reset = values.get("resets_at"), previous.get("resets_at")
            same_reset = reset == previous_reset or (
                reset is not None and previous_reset is not None
                and abs(reset - previous_reset) <= RESET_JITTER
            )
            if (t - previous["last"] <= RUN_GAP and same_reset
                    and values.get("utilization") == previous.get("utilization")
                    and values.get("period_s") == previous.get("period_s")):
                previous["last"] = t
                continue
        runs.append(dict(first=t, last=t, **values))
    return runs


def account_cumulative(watermark, total, last):
    if watermark is None:
        return last
    delta = tuple(current - previous for current, previous in zip(total, watermark))
    return ZERO if min(delta) < 0 else delta


def query_range(base, metric, labels, start, end):
    selector = ",".join(f"{key}={json.dumps(labels[key])}"
                        for key in ("provider", "account", "window", "scope"))
    query = urlencode(dict(query=f"{metric}{{{selector}}}", start=start, end=end, step=STEP))
    with urlopen(f"{base.rstrip('/')}/api/v1/query_range?{query}", timeout=60) as response:
        payload = json.load(response)
    if payload["status"] != "success":
        raise ValueError(f"{metric}: {payload['error']}")
    return {
        int(t): float(value)
        for series in payload["data"]["result"]
        for t, value in series["values"]
    }


def plan_samples(base, matches, cutoff):
    end = (cutoff - 1) // STEP * STEP
    while True:
        start = end - CHUNK + STEP
        has_samples = False
        for labels in matches:
            used = query_range(base, METRICS[0], labels, start, end)
            if not used:
                continue
            has_samples = True
            resets = query_range(base, METRICS[1], labels, start, end)
            periods = query_range(base, METRICS[2], labels, start, end)
            for t, ratio in used.items():
                observation = dict(t=t, utilization=ratio * 100, period_s=int(periods[t]))
                if t in resets:
                    observation["resets_at"] = int(resets[t])
                yield observation
        if not has_samples:
            return
        end = start - STEP


def read_plan(db, config, now):
    rows = {}
    for entry in config["series"]:
        key = entry["account"], entry["row_id"]
        if key in rows:
            raise ValueError(f"Duplicate Prometheus series for account {key[0]!r}, row {key[1]!r}; use a match array")
        cutoff, = db.execute(
            "SELECT min(first_observed_at) FROM plan_usage_runs "
            "WHERE account=? AND row_id=? AND origin=0", key,
        ).fetchone()
        matches = entry["match"]
        if isinstance(matches, dict):
            matches = [matches]
        samples = {sample["t"]: sample for sample in
                   plan_samples(config["prometheus"], matches, now if cutoff is None else cutoff)}
        runs = build_runs(samples[t] for t in sorted(samples))
        rows[key] = entry, runs
    return rows


class InvalidJsonl(ValueError):
    def __init__(self, path, line):
        super().__init__(f"Invalid JSON at {path}:{line}")
        self.line = line


def jsonl(path, end_bytes=None):
    with path.open("rb") as stream:
        number = 0
        while end_bytes is None or stream.tell() < end_bytes:
            line = stream.readline()
            number += 1
            if not line:
                break
            if line.strip():
                try:
                    row = json.loads(line)
                except (json.JSONDecodeError, UnicodeDecodeError) as error:
                    raise InvalidJsonl(path, number) from error
                yield row


def valid_label(value):
    return isinstance(value, str) and bool(value.strip())


def claude_agent_ranges(value):
    if valid_label(value):
        return ((None, value),)
    if not isinstance(value, list) or not value:
        raise ValueError("Expected a Claude account label or a nonempty list of ranges")
    ranges = []
    for index, entry in enumerate(value):
        keys = {"from", "label"} if index else {"label"}
        if not isinstance(entry, dict) or entry.keys() != keys or not valid_label(entry["label"]):
            raise ValueError("Expected a label and a from timestamp on every range after the first")
        start = None
        if index:
            timestamp = entry["from"]
            if not isinstance(timestamp, str) or not re.fullmatch(
                r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)", timestamp
            ):
                raise ValueError("Expected a Claude range from timestamp with a timezone")
            start = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
            if index > 1 and start <= ranges[-1][0]:
                raise ValueError("Claude range from timestamps must be strictly increasing")
        ranges.append((start, entry["label"]))
    return tuple(ranges)


def combine_claude_map(entries, key):
    combined = {}
    for entry in entries:
        for identity, account in entry[key].items():
            if key == "claude_agents":
                account = claude_agent_ranges(account)
            elif not valid_label(account):
                raise ValueError(f"Expected a Claude account label for {identity}")
            previous = combined.setdefault(identity, account)
            if previous != account:
                raise ValueError(f"Conflicting {key} labels for {identity}: {previous!r}, {account!r}")
    return combined


def claude_copied(row):
    return "requestSessionId" in row and row["requestSessionId"] != row["sessionId"]


def claude_time(row):
    return datetime.fromisoformat(row["timestamp"].replace("Z", "+00:00"))


def claude_process_starts(rows, bounds):
    """Return the start time of each process recorded in one transcript."""
    events = []
    exited = False
    for row in rows:
        if row["type"] == "cost-state":
            exited = True
        elif "timestamp" in row:
            events.append((claude_time(row), exited, row.get("version")))
            exited = False
    # A native fork can write its own enqueue before the older rows it copies.
    events.sort(key=lambda event: event[0])
    starts = []
    version = None
    for when, exited, row_version in events:
        if (not starts or exited or (version and row_version and row_version != version)
                or any(starts[-1] < bound <= when for bound in bounds)):
            starts.append(when)
            version = None
        version = row_version or version
    return starts


def claude_copy_bounds(db):
    """Map each CyDo copy's session to the creation times of the copy and its copy ancestors."""
    copies = {
        tid: (parent, session, created_at) for tid, parent, session, created_at in db.execute(
            "SELECT tid, parent_tid, agent_session_id, created_at FROM tasks "
            "WHERE relation_type IN ('fork', 'undo-backup')"
        )
    }
    bounds = {}
    for tid, (_, session, _) in copies.items():
        times = bounds.setdefault(session, set())
        while tid in copies:
            tid, _, created_at = copies[tid]
            if created_at:
                # D StdTime counts 100 ns ticks since year 1. Round up so the
                # boundary never classifies an earlier row as new.
                times.add(datetime(1, 1, 1, tzinfo=timezone.utc) + timedelta(microseconds=(created_at + 9) // 10))
    return bounds


def claude_native_bound(rows):
    """Return the time that separates a native fork's copied rows from its own."""
    last_copy = max((claude_time(row) for row in rows
                     if row["type"] == "assistant" and claude_copied(row)), default=None)
    if last_copy is None:
        return set()
    first = next(claude_time(row) for row in rows if "timestamp" in row)
    return {max(first, last_copy + timedelta(microseconds=1))}


def claude_tokens(db, entries, agent_accounts, owner_accounts, skipped_files):
    tasks = {}
    for session, agent in db.execute(
        "SELECT agent_session_id, agent_type FROM tasks WHERE agent_session_id IS NOT NULL"
    ):
        tasks.setdefault(session, set()).add(agent)
    copy_bounds = claude_copy_bounds(db)

    messages = {}
    message_sources = {}
    session_owners = {}
    process_starts = {}
    child_starts = {}
    for entry in entries:
        projects = Path(entry["claude_config_dir"]).expanduser() / "projects"
        for path in sorted(projects.rglob("*.jsonl")):
            parts = path.relative_to(projects).parts
            subagent = "subagents" in parts[2:-1]
            session = parts[parts.index("subagents", 2) - 1] if subagent else path.stem
            try:
                rows = list(jsonl(path))
            except InvalidJsonl as error:
                skipped_files[path] = error.line
                continue
            owners = session_owners.setdefault(session, set())
            starts = process_starts.setdefault(session, set())
            bounds = set()
            if subagent:
                first = min((claude_time(row) for row in rows if "timestamp" in row), default=None)
                if first is not None:
                    child_starts[session] = min(child_starts.get(session, first), first)
            else:
                bounds = copy_bounds.get(session, set()) | claude_native_bound(rows)
                starts.update(claude_process_starts(rows, bounds))
            own_from = max(bounds, default=None)
            for row in rows:
                if row["type"] == "session-owner":
                    owners.add(row["accountUuid"])
                if row["type"] != "assistant":
                    continue
                message = row["message"]
                if message["model"] == "<synthetic>":
                    continue
                usage = message["usage"]
                counts = tuple(usage.get(key, 0) for key in CLAUDE_COUNTS)
                thinking = usage.get("output_tokens_details", {}).get("thinking_tokens", 0)
                message_id = message["id"]
                messages[message_id] = row["timestamp"], message["model"], (*counts, thinking)
                when = claude_time(row)
                message_sources.setdefault(message_id, set()).add(
                    (session, when, own_from is not None and when < own_from)
                )

    timelines = {session: sorted(starts) for session, starts in process_starts.items() if starts}
    for session, first in child_starts.items():
        timelines.setdefault(session, [first])

    def attribution(session, when):
        starts = timelines[session]
        started = starts[max(0, bisect_right(starts, when) - 1)]
        accounts = {
            next(label for start, label in reversed(agent_accounts[agent]) if start is None or start <= started)
            for agent in tasks.get(session, ()) if agent in agent_accounts
        }
        if accounts:
            return 2, started, accounts
        accounts = {owner_accounts[owner] for owner in session_owners[session] if owner in owner_accounts}
        return 1, started, accounts

    for message_id, observation in messages.items():
        sources = message_sources[message_id]
        ranked = {}
        for session, when, inherited in sources:
            priority, started, accounts = attribution(session, when)
            if accounts:
                rank = not inherited, priority, started if inherited else None
                ranked.setdefault(rank, {}).setdefault(session, set()).update(accounts)
        if ranked:
            best = max(ranked)
            winners = ranked[best]
            for session, accounts in sorted(winners.items()):
                if len(accounts) > 1:
                    kind = "task" if best[1] == 2 else "owner"
                    raise ValueError(f"Conflicting Claude {kind} accounts for session {session}: {sorted(accounts)}")
            accounts = set().union(*winners.values())
            if len(accounts) > 1:
                raise ValueError(f"Conflicting Claude accounts for message {message_id}: {sorted(accounts)}")
            yield True, next(iter(accounts)), observation
        else:
            task_agents = {agent for session, *_ in sources for agent in tasks.get(session, ())}
            yield False, ", ".join(sorted(task_agents)) or "no task", observation


def codex_vector(usage):
    return tuple(usage.get(key, 0) for key in CODEX_COUNTS)


def codex_usage(row):
    if row["type"] == "event_msg" and row["payload"]["type"] == "token_count":
        return row["payload"]["info"]
    return None


def prefix_seed(paths, base, missing):
    while base is not None:
        prefix = base["thread_id"]
        if prefix not in paths or paths[prefix].stat().st_size < base["end_byte_offset"]:
            missing.add(prefix)
            return None
        parent, watermark = None, None
        for row in jsonl(paths[prefix], base["end_byte_offset"]):
            if row["type"] == "session_meta":
                parent = row["payload"].get("history_base")
            info = codex_usage(row)
            if info is not None:
                watermark = codex_vector(info["total_token_usage"])
        if watermark is not None:
            return watermark
        base = parent
    return None


def codex_tokens(homes, missing_prefixes, missing_parents, skipped_files):
    rollouts = []
    rollout_paths = (
        path for home in homes for root in ("sessions", "archived_sessions")
        for path in (home / root).rglob("rollout-*.jsonl")
    )
    for path in rollout_paths:
        try:
            with closing(jsonl(path)) as rows:
                first = next(rows, None)
                # Validate the entire file before indexing it as a possible fork prefix.
                for _ in rows:
                    pass
        except InvalidJsonl as error:
            skipped_files[path] = error.line
            continue
        if first is None or first["type"] != "session_meta":
            raise ValueError(f"{path}: first row must be session_meta")
        header = first["payload"]
        created = datetime.fromisoformat(header["timestamp"].replace("Z", "+00:00"))
        rollouts.append((created, path.stat().st_size, path, header))
    rollouts.sort(key=lambda rollout: rollout[:2])
    paths = {path.stem[-36:]: path for _, _, path, _ in rollouts}
    seen, own_ids, fork_parents = set(), set(), set()
    for _, _, path, header in rollouts:
        rows = jsonl(path)
        next(rows)
        own_ids.add(header["id"])
        base = header.get("history_base")
        parent = header.get("forked_from_id")
        if parent is not None and base is None:
            fork_parents.add(parent)
        watermark = prefix_seed(paths, base, missing_prefixes)
        model, turn = "", None
        for row in rows:
            if row["type"] == "turn_context":
                model = row["payload"]["model"]
            if row["type"] == "event_msg" and row["payload"]["type"] == "task_started":
                turn = row["payload"]["turn_id"]
            info = codex_usage(row)
            if info is None:
                continue
            total = codex_vector(info["total_token_usage"])
            counts = account_cumulative(watermark, total, codex_vector(info["last_token_usage"]))
            watermark = total
            # Legacy forks keep the turn and total. Turnless copies retain their thread and timestamp.
            identity = (turn, total) if turn is not None else (header["id"], row["timestamp"], total)
            if identity in seen:
                continue
            seen.add(identity)
            input_, read, write, output, reasoning = counts
            if input_ >= read + write and counts != ZERO:
                yield row["timestamp"], model, (input_ - read - write, read, write, output, reasoning)

    missing_parents.update(fork_parents - own_ids)


def read_tokens(db, entries, now, missing_prefixes, missing_parents, skipped_files):
    claude_entries = [entry for entry in entries if "claude_config_dir" in entry]
    codex_entries = [entry for entry in entries if "claude_config_dir" not in entry]
    agent_accounts = combine_claude_map(claude_entries, "claude_agents")
    owner_accounts = combine_claude_map(claude_entries, "claude_session_owner")
    codex_homes = {}
    for entry in codex_entries:
        codex_homes.setdefault(entry["account"], []).append(Path(entry["codex_home"]).expanduser())
    accounts = set(codex_homes)
    accounts.update(label for ranges in agent_accounts.values() for _, label in ranges)
    accounts.update(owner_accounts.values())

    cutoffs = {
        account: bucket for account, bucket in db.execute(
            "SELECT account, min(bucket) FROM token_usage_buckets WHERE origin=0 GROUP BY account"
        )
    }
    buckets = {account: {} for account in accounts}
    skipped = {}

    def add(account, observation):
        timestamp, model, counts = observation
        seconds = datetime.fromisoformat(timestamp.replace("Z", "+00:00")).timestamp()
        bucket = int(seconds // STEP) * STEP
        if bucket < cutoffs.get(account, now):
            key = model, bucket
            totals = buckets[account]
            totals[key] = tuple(a + b for a, b in zip(totals.get(key, ZERO), counts))

    for attributed, account, observation in claude_tokens(db, claude_entries, agent_accounts, owner_accounts, skipped_files):
        if attributed:
            add(account, observation)
        else:
            skipped[account] = tuple(a + b for a, b in zip(skipped.get(account, ZERO), observation[2]))
    for account, homes in codex_homes.items():
        for observation in codex_tokens(homes, missing_prefixes, missing_parents, skipped_files):
            add(account, observation)
    return buckets, skipped


def write_history(db, plan, tokens):
    db.execute("BEGIN IMMEDIATE")
    for (account, row_id), (entry, runs) in plan.items():
        db.execute(
            "DELETE FROM plan_usage_runs WHERE account=? AND row_id=? AND origin=1", (account, row_id),
        )
        if runs:
            models = json.dumps(entry["models"]) if "models" in entry else None
            db.execute(
                "INSERT INTO plan_usage_rows SELECT ?, ?, ?, ?, 'percent', ? "
                "WHERE NOT EXISTS (SELECT 1 FROM plan_usage_runs "
                "WHERE account=? AND row_id=? AND origin=0) "
                "ON CONFLICT(account, row_id) DO UPDATE SET "
                "label=excluded.label, models=excluded.models, period_s=excluded.period_s",
                (account, row_id, entry["label"], models, runs[-1].get("period_s"), account, row_id),
            )
        else:
            db.execute(
                "DELETE FROM plan_usage_rows WHERE account=? AND row_id=? "
                "AND NOT EXISTS (SELECT 1 FROM plan_usage_runs "
                "WHERE account=? AND row_id=? AND origin=0)",
                (account, row_id, account, row_id),
            )
        db.executemany(
            "INSERT INTO plan_usage_runs (account, row_id, origin, first_observed_at, "
            "last_observed_at, utilization, resets_at, period_s) VALUES (?, ?, 1, ?, ?, ?, ?, ?)",
            ((account, row_id, run["first"], run["last"], run.get("utilization"),
              run.get("resets_at"), run.get("period_s")) for run in runs),
        )
    for account, buckets in tokens.items():
        db.execute("DELETE FROM token_usage_buckets WHERE account=? AND origin=1", (account,))
        db.executemany(
            "INSERT INTO token_usage_buckets VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?)",
            ((account, model, bucket, *counts) for (model, bucket), counts in buckets.items()),
        )
    db.commit()


def verify_schema(db):
    version, = db.execute("PRAGMA user_version").fetchone()
    if version != EXPECTED_USER_VERSION:
        raise ValueError(f"user_version={version}, expected {EXPECTED_USER_VERSION}")
    missing = TABLES - {name for name, in db.execute("SELECT name FROM sqlite_schema WHERE type='table'")}
    if missing:
        raise ValueError("Missing usage history tables: " + ", ".join(sorted(missing)))


@contextmanager
def database(path, dry_run):
    path = path.resolve()
    if not dry_run:
        with closing(sqlite3.connect(f"{path.as_uri()}?mode=rw", uri=True, timeout=0)) as db:
            yield db
        return

    wal = path.with_name(path.name + "-wal")
    if not wal.exists():
        with closing(sqlite3.connect(f"{path.as_uri()}?immutable=1", uri=True, timeout=0)) as db:
            yield db
        return

    # Let SQLite reconstruct the WAL index beside a private copy. The server
    # must be stopped so the two copied files are a consistent pair.
    with TemporaryDirectory() as directory:
        copy = Path(directory) / path.name
        shutil.copyfile(path, copy)
        shutil.copyfile(wal, copy.with_name(wal.name))
        with closing(sqlite3.connect(f"{copy.as_uri()}?mode=ro", uri=True, timeout=0)) as db:
            yield db


def main():
    parser = argparse.ArgumentParser(description=STOP_SERVER)
    data_home = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    parser.add_argument("--db", type=Path, default=data_home / "cydo/cydo.db")
    parser.add_argument("--mapping", type=Path, required=True)
    parser.add_argument("--only", choices=("tokens", "plan"))
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    print(STOP_SERVER, flush=True)
    try:
        with database(args.db, args.dry_run) as db:
            verify_schema(db)
            mapping = json.loads(args.mapping.read_text(encoding="utf-8"))
            now = int(time.time())
            missing_prefixes, missing_parents, skipped_files = set(), set(), {}
            plan = read_plan(db, mapping["plan"], now) if args.only != "tokens" else {}
            tokens, skipped = (read_tokens(db, mapping["tokens"], now, missing_prefixes, missing_parents, skipped_files)
                      if args.only != "plan" else ({}, {}))
            if not args.dry_run:
                write_history(db, plan, tokens)
            for (account, row_id), (_, runs) in sorted(plan.items()):
                print(f"plan   {account} {row_id}: {len(runs)} runs")
            for account, buckets in sorted(tokens.items()):
                models = Counter(model for model, _ in buckets)
                for model, count in sorted(models.items()):
                    print(f"tokens {account} {model or '(unknown)'}: {count} buckets")
            for path, number in sorted(skipped_files.items()):
                print(f"Skipped corrupt transcript {path}:{number}")
            if args.dry_run:
                for agent, (input_tokens, read, write, output, reasoning) in sorted(skipped.items()):
                    print(f"Skipped Claude tokens ({agent}): input={input_tokens} cache_read={read} "
                          f"cache_write={write} output={output} reasoning={reasoning}")
                for prefix in sorted(missing_prefixes):
                    print(f"Missing Codex history_base prefix {prefix}; counting the first last vector.")
                for parent in sorted(missing_parents):
                    print(f"Missing Codex fork parent {parent}; its copied usage is counted at the fork's time.")
    except (OSError, sqlite3.Error, ValueError, KeyError) as error:
        parser.exit(1, f"Usage import failed: {error}\n")


if __name__ == "__main__":
    main()
