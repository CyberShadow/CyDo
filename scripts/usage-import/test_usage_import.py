"""Acceptance tests for the standalone importer, using a migrated CyDo seed."""

from contextlib import closing, contextmanager
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from threading import Thread
import time
import unittest
from urllib.parse import parse_qs, urlsplit

from usage_import import account_cumulative, build_runs, codex_tokens


HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "usage_import.py"
VECTORS = HERE.parents[1] / "tests/data/usage-history/vectors.json"
FIXTURE = HERE / "prometheus-query-range.json"
CODEX_FIXTURES = HERE / "fixtures/codex"
DAY = 86400
TOKEN_BUCKET = 1764000000
PREFIX = "00000000-0000-4000-8000-000000000001"
OWNER = "00000000-0000-4000-8000-000000000010"
OTHER_OWNER = "00000000-0000-4000-8000-000000000011"
ORGANIZATION = "00000000-0000-4000-8000-000000000012"
UNMAPPED_OWNER = "00000000-0000-4000-8000-000000000014"
OTHER_SESSION = "00000000-0000-4000-8000-000000000013"
MISSING_PREFIX = "00000000-0000-4000-8000-000000000099"
LEGACY_PARENT = "01a29a0a-33c9-7e82-bec6-68837fa6e45b"
UNDO_PREFIX = "01a29a01-7d43-7e02-be80-a2d50c09a39e"
COMPONENTS = (
    "inputTokens", "cachedInputTokens", "cacheWriteInputTokens",
    "outputTokens", "reasoningOutputTokens",
)


def vector(counts):
    return tuple(counts[name] for name in COMPONENTS)


def timestamp(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat().replace("+00:00", "Z")


def write_jsonl(path, *rows):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    return path.stat().st_size


def copy_claude_prefix(rows, session, line_count):
    source = rows[0]["sessionId"]
    copied = []
    for row in rows[:line_count]:
        line = json.dumps(row, separators=(",", ":"))
        for key in ("sessionId", "session_id"):
            line = line.replace(f'"{key}":"{source}"', f'"{key}":"{session}"')
        copied.append(json.loads(line))
    return copied


def claude_owner(session, account=OWNER):
    return {
        "type": "session-owner",
        "accountUuid": account,
        "organizationUuid": ORGANIZATION,
        "sessionId": session,
    }


def claude_message(seconds, message_id, model="claude-test", output=17):
    return {
        "timestamp": timestamp(seconds),
        "type": "assistant",
        "message": {
            "id": message_id,
            "model": model,
            "usage": {
                "input_tokens": 10,
                "cache_read_input_tokens": 4,
                "cache_creation_input_tokens": 2,
                "output_tokens": output,
                "output_tokens_details": {"thinking_tokens": 3},
            },
        },
    }


def codex_context(seconds, model):
    return {
        "timestamp": timestamp(seconds),
        "type": "turn_context",
        "payload": {"model": model},
    }


def codex_header(thread_id, seconds=TOKEN_BUCKET):
    created = timestamp(seconds)
    return {
        "timestamp": created,
        "type": "session_meta",
        "payload": {"id": thread_id, "timestamp": created},
    }


def codex_started(seconds, turn_id):
    return {
        "timestamp": timestamp(seconds),
        "type": "event_msg",
        "payload": {"type": "task_started", "turn_id": turn_id},
    }


def codex_count(seconds, totals, last):
    def usage(counts):
        input_, cache_read, output, reasoning = counts
        return {
            "input_tokens": input_,
            "cached_input_tokens": cache_read,
            "output_tokens": output,
            "reasoning_output_tokens": reasoning,
            "total_tokens": input_ + output,
        }

    return {
        "timestamp": timestamp(seconds),
        "type": "event_msg",
        "payload": {
            "type": "token_count",
            "info": {"total_token_usage": usage(totals), "last_token_usage": usage(last)},
        },
    }


def codex_base(thread_id, prefix, ordinal, offset, seconds):
    header = codex_header(thread_id, seconds)
    header["payload"]["history_base"] = {
        "thread_id": prefix,
        "end_ordinal_exclusive": ordinal,
        "end_byte_offset": offset,
    }
    return header


@contextmanager
def prometheus(anchor):
    # Synthesized in the Prometheus response format with relative sample times.
    fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
    queries = []

    class QueryRange(BaseHTTPRequestHandler):
        def do_GET(self):
            url = urlsplit(self.path)
            if url.path != "/api/v1/query_range":
                self.send_error(404)
                return
            params = parse_qs(url.query)
            query = params["query"][0]
            metric = query.split("{", 1)[0].strip()
            labels = dict(re.findall(r'(\w+)\s*=\s*"([^"]*)"', query))
            start, end, step = (float(params[key][0]) for key in ("start", "end", "step"))
            queries.append((metric, start, end, step))
            result = []
            for series in fixture[metric]["data"]["result"]:
                if any(series["metric"].get(key, "") != value for key, value in labels.items()):
                    continue
                values = [
                    [anchor + offset, str(anchor + int(value))
                     if metric == "llm_plan_reset_timestamp_seconds" else value]
                    for offset, value in series["values"]
                    if start <= anchor + offset <= end
                ]
                if values:
                    result.append({"metric": series["metric"], "values": values})
            body = json.dumps({
                "status": "success",
                "data": {"resultType": "matrix", "result": result},
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), QueryRange) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02})
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", queries
        finally:
            server.shutdown()
            thread.join()


class SharedVectors(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.vectors = json.loads(VECTORS.read_text(encoding="utf-8"))

    def test_build_runs(self):
        for case in self.vectors["plan_runs"]:
            with self.subTest(case=case["name"]):
                observations = [
                    {key: value for key, value in sample.items() if key != "agent"}
                    for sample in case["observations"]
                ]
                self.assertEqual(build_runs(observations), case["runs"])

    def test_account_cumulative(self):
        for case in self.vectors["accountCumulative"]:
            watermark = vector(case["watermark"]) if "watermark" in case else None
            for index, step in enumerate(case["steps"]):
                with self.subTest(case=case["name"], step=index):
                    total = vector(step["total"])
                    self.assertEqual(
                        account_cumulative(watermark, total, vector(step["last"])),
                        vector(step["expectedRaw"]),
                    )
                    watermark = total


class Importer(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        db_dir = self.root / "db"
        db_dir.mkdir()
        self.db = db_dir / "cydo.db"
        shutil.copyfile(os.environ["CYDO_USAGE_IMPORT_TEST_DB"], self.db)
        self.mapping = self.root / "mapping.json"
        self.claude = self.root / "claude"
        self.codex = self.root / "codex"
        self.anchor = (int(time.time()) // 300) * 300

    def sql(self, statement, params=()):
        with closing(sqlite3.connect(self.db)) as db, db:
            return db.execute(statement, params).fetchall()

    def dump(self):
        with closing(sqlite3.connect(self.db)) as db:
            return db.execute("PRAGMA user_version").fetchone(), tuple(db.iterdump())

    def database_files(self):
        return {path.name: path.read_bytes() for path in self.db.parent.iterdir()}

    def assert_database_files_unchanged(self, before):
        after = self.database_files()
        self.assertEqual(after.keys(), before.keys())
        for name in before:
            self.assertTrue(after[name] == before[name], f"{name} changed during dry-run")

    def run_import(self, mapping, *args, succeeds=True, timeout=10):
        self.mapping.write_text(json.dumps(mapping), encoding="utf-8")
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--db", str(self.db),
             "--mapping", str(self.mapping), *args],
            capture_output=True, text=True, timeout=timeout,
        )
        output = result.stdout + result.stderr
        if succeeds:
            self.assertEqual(result.returncode, 0, output)
        else:
            self.assertNotEqual(result.returncode, 0, output)
        return output

    def token_mapping(self):
        return [
            self.claude_mapping(self.claude, agents={"claude-worker": "anthropic-account"},
                                owners={OWNER: "anthropic-account"}),
            {"account": "openai-account", "codex_home": str(self.codex)},
        ]

    def claude_mapping(self, home, *, agents=None, owners=None):
        return {
            "claude_config_dir": str(home),
            "claude_agents": agents or {},
            "claude_session_owner": owners or {},
        }

    def task_session(self, session, agent):
        self.sql("INSERT INTO tasks (workspace, project_path, agent_session_id, agent_type) "
                 "VALUES ('', '', ?, ?)", (session, agent))

    def fixture_home(self, case):
        home = shutil.copytree(CODEX_FIXTURES / case, self.codex / case)
        for directory in home.rglob("*"):
            if directory.is_dir():
                directory.chmod(0o700)
        return home

    def assert_codex_records(self, home, expected, missing_prefixes=(), missing_parents=()):
        prefixes, parents = set(), set()
        records = list(codex_tokens([home], prefixes, parents, {}))
        self.assertEqual(records, [
            (f"2026-12-21T{time_of_day}Z", "codex-mini-latest", (10, 0, 0, output, 0))
            for time_of_day, output in expected
        ])
        self.assertEqual(prefixes, set(missing_prefixes))
        self.assertEqual(parents, set(missing_parents))

    def plan_mapping(self, url):
        five_hour = {"provider": "anthropic", "window": "5h", "scope": "all"}
        return {
            "prometheus": url,
            "series": [
                {"match": [five_hour | {"account": ""}, five_hour | {"account": "1"}],
                 "account": "anthropic-account", "row_id": "five_hour", "label": "Imported five hour"},
                {"match": {"provider": "anthropic", "account": "1", "window": "7d",
                           "scope": "fable"},
                 "account": "anthropic-account", "row_id": "model_scoped:Fable", "label": "Fable week",
                 "models": ["fable"]},
                {"match": {"provider": "openai", "account": "", "window": "7d",
                           "scope": "all"},
                 "account": "unseen", "row_id": "codex:primary", "label": "Empty"},
            ],
        }

    def write_claude_fixture(self):
        first = claude_message(TOKEN_BUCKET + 1, "msg_first")
        final = claude_message(TOKEN_BUCKET + 1, "msg_first", output=19)
        project = self.claude / "projects" / "-fixture"
        write_jsonl(
            project / f"{PREFIX}.jsonl",
            claude_owner(PREFIX), first, final,
            claude_message(TOKEN_BUCKET + 2, "msg_synthetic", "<synthetic>"),
            claude_message(TOKEN_BUCKET + 300, "msg_at_cutoff"),
            claude_message(TOKEN_BUCKET + 601, "msg_after_cutoff"),
        )
        write_jsonl(project / "b-fork.jsonl", final)
        self.task_session(PREFIX, "claude-worker")
        child = claude_message(TOKEN_BUCKET + 20, "msg_child", "claude-child")
        del child["message"]["usage"]["output_tokens_details"]
        write_jsonl(project / PREFIX / "subagents/agent-child.jsonl", final, child)

    def test_claude_attribution_prefers_task_account_and_counts_last_copy_once(self):
        second = self.root / "other-claude"
        project = self.claude / "projects/-fixture"
        copy = second / "projects/-fixture"
        self.task_session(PREFIX, "claude-worker")
        self.task_session(OTHER_SESSION, "unmapped-worker")
        write_jsonl(project / f"{PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_db", output=17))
        write_jsonl(project / PREFIX / "subagents/agent-child.jsonl",
                    claude_message(TOKEN_BUCKET + 2, "msg_child", output=4))
        write_jsonl(copy / f"{OTHER_SESSION}.jsonl", claude_owner(OTHER_SESSION),
                    claude_message(TOKEN_BUCKET + 1, "msg_db", output=19),
                    claude_message(TOKEN_BUCKET + 3, "msg_owner", output=11))
        write_jsonl(copy / f"{PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 2, "msg_child", output=5))
        mapping = {"tokens": [
            self.claude_mapping(self.claude, owners={OWNER: "owner-account"}),
            self.claude_mapping(second, agents={"claude-worker": "db-account"}),
        ]}
        preview = self.run_import(mapping, "--only", "tokens", "--dry-run")
        self.assertNotIn("Skipped Claude tokens", preview)
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets ORDER BY account"), [
            ("db-account", "claude-test", TOKEN_BUCKET, 1, 20, 8, 4, 24, 6),
            ("owner-account", "claude-test", TOKEN_BUCKET, 1, 10, 4, 2, 11, 3),
        ])

    def claude_transcript(self, name):
        fixture = HERE / f"fixtures/claude-{name}.jsonl"
        return [json.loads(line) for line in fixture.read_text(encoding="utf-8").splitlines()]

    def cydo_claude_capture(self, name, agents):
        fixture = HERE / f"fixtures/cydo-claude-{name}.json"
        capture = json.loads(fixture.read_text(encoding="utf-8"))
        for task, agent in zip(capture["tasks"], agents, strict=True):
            self.sql(
                "INSERT INTO tasks (tid, parent_tid, relation_type, agent_session_id, "
                "created_at, agent_type, workspace, project_path) VALUES (?, ?, ?, ?, ?, ?, '', '')",
                (task["tid"], task["parent_tid"], task["relation_type"], task["agent_session_id"],
                 int(task["created_at"]), agent),
            )
        return capture

    def assert_claude_range_totals(self, switches, expected):
        ranges = [{"label": "old-account"}]
        ranges.extend({"from": start, "label": label} for start, label in switches)
        self.assert_claude_totals({"claude-worker": ranges}, expected)

    def assert_claude_totals(self, agents, expected):
        mapping = {"tokens": [
            self.claude_mapping(self.claude, agents=agents),
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql(
            "SELECT account, model, sum(input), sum(output) FROM token_usage_buckets "
            "GROUP BY account, model ORDER BY account, model"
        ), expected)

    def test_claude_account_ranges_follow_process_enqueue_across_resume(self):
        rows = self.claude_transcript("resume")
        session = rows[0]["sessionId"]
        project = self.claude / "projects/-fixture"
        self.task_session(session, "claude-worker")

        # Both switches fall between a process's first enqueue and its first user row.
        switches = [
            ("2026-12-22T09:36:57.160Z", "resumed-account"),
            ("2026-12-22T09:36:57.800Z", "later-account"),
        ]
        for duplicate_exit in (False, True):
            with self.subTest(duplicate_exit=duplicate_exit):
                transcript = []
                for row in rows:
                    transcript.append(row)
                    if duplicate_exit and row["type"] == "cost-state":
                        transcript.append(row)
                write_jsonl(project / f"{session}.jsonl", *transcript)
                self.assert_claude_range_totals(switches, [
                    ("old-account", "claude-opus-5-5", 30, 61),
                    ("resumed-account", "claude-opus-5-5", 20, 51),
                ])

    def test_claude_subagents_follow_parent_process_across_resume(self):
        rows = self.claude_transcript("resume")
        session = rows[0]["sessionId"]
        project = self.claude / "projects/-fixture"
        self.task_session(session, "claude-worker")
        write_jsonl(project / f"{session}.jsonl", *rows)
        for name, when, output in (
            ("before-resume", "2026-12-22T09:36:57.500Z", 17),
            ("after-resume", "2026-12-22T09:36:57.980Z", 23),
        ):
            child = claude_message(TOKEN_BUCKET, f"msg_{name}", "claude-child", output=output)
            child.update(timestamp=when, sessionId=session, version="2.1.348")
            write_jsonl(project / session / f"subagents/agent-{name}.jsonl", child)

        self.assert_claude_range_totals([
            ("2026-12-22T09:36:57.400Z", "resumed-account"),
            ("2026-12-22T09:36:57.975Z", "later-account"),
        ], [
            ("old-account", "claude-child", 10, 17),
            ("old-account", "claude-opus-5-5", 30, 61),
            ("resumed-account", "claude-child", 10, 23),
            ("resumed-account", "claude-opus-5-5", 20, 51),
        ])

    def test_claude_version_change_starts_process_without_cost_state(self):
        rows = self.claude_transcript("resume")
        session = rows[0]["sessionId"]
        self.task_session(session, "claude-worker")
        transcript = [row for row in rows if row["type"] != "cost-state"]
        for row in transcript:
            if "version" in row and row["timestamp"] >= "2026-12-22T09:36:57.808Z":
                row["version"] = "2.1.349"
        write_jsonl(self.claude / f"projects/-fixture/{session}.jsonl", *transcript)

        self.assert_claude_range_totals([
            ("2026-12-22T09:36:57.400Z", "resumed-account"),
            ("2026-12-22T09:36:57.808Z", "upgraded-account"),
            ("2026-12-22T09:36:57.840Z", "later-account"),
        ], [
            ("old-account", "claude-opus-5-5", 30, 61),
            ("upgraded-account", "claude-opus-5-5", 20, 51),
        ])

    def test_claude_fork_uses_original_process_for_copies_in_both_file_orders(self):
        original, fork = (self.claude_transcript(name) for name in ("resume", "fork"))
        original_id, fork_id = original[0]["sessionId"], fork[0]["sessionId"]
        self.task_session(original_id, "claude-worker")
        self.task_session(fork_id, "claude-worker")
        projects = self.claude / "projects"
        for first, second in ((original, fork), (fork, original)):
            with self.subTest(first=first[0]["sessionId"]):
                for directory, rows in (("-a", first), ("-b", second)):
                    write_jsonl(projects / directory / f"{rows[0]['sessionId']}.jsonl", *rows)
                self.assert_claude_range_totals([
                    ("2026-12-22T09:36:57.400Z", "resumed-account"),
                    ("2026-12-22T09:36:58.200Z", "fork-account"),
                    ("2026-12-22T09:36:58.280Z", "later-account"),
                ], [
                    ("fork-account", "claude-opus-5-5", 10, 26),
                    ("old-account", "claude-opus-5-5", 30, 61),
                    ("resumed-account", "claude-opus-5-5", 20, 51),
                ])
            shutil.rmtree(projects)

    def test_cydo_claude_fork_uses_own_process_start_in_both_file_orders(self):
        capture = self.cydo_claude_capture("fork", ("claude-worker", "claude-worker"))
        projects = self.claude / "projects"
        for order in (("parent", "child"), ("child", "parent")):
            with self.subTest(first=order[0]):
                for directory, name in zip(("-a", "-b"), order):
                    rows = capture[name]
                    write_jsonl(projects / directory / f"{rows[0]['sessionId']}.jsonl", *rows)
                # The second switch falls after task creation and before the child's first enqueue.
                self.assert_claude_range_totals([
                    (capture["firstSwitch"], "middle-account"),
                    (capture["switchAt"], "new-account"),
                ], [
                    ("middle-account", "claude-opus-5-5", 10, 22),
                    ("new-account", "claude-opus-5-5", 10, 16),
                    ("old-account", "claude-opus-5-5", 10, 14),
                ])
            shutil.rmtree(projects)

    def test_cydo_claude_fork_preserves_inherited_processes_without_parent_log(self):
        capture = self.cydo_claude_capture("fork", ("claude-worker", "claude-worker"))
        rows = capture["child"]
        write_jsonl(self.claude / f"projects/-fixture/{rows[0]['sessionId']}.jsonl", *rows)

        # The copy kept the first process's exit marker and dropped the resumed process's.
        self.assert_claude_range_totals([
            (capture["firstSwitch"], "middle-account"),
            (capture["switchAt"], "new-account"),
        ], [
            ("middle-account", "claude-opus-5-5", 10, 22),
            ("new-account", "claude-opus-5-5", 10, 16),
            ("old-account", "claude-opus-5-5", 10, 14),
        ])

    def test_cydo_claude_undo_backup_attributes_removed_turns_to_inherited_start(self):
        capture = self.cydo_claude_capture("undo", ("claude-worker", "claude-backup"))
        for name in ("source", "backup"):
            rows = capture[name]
            write_jsonl(self.claude / f"projects/-fixture/{rows[0]['sessionId']}.jsonl", *rows)

        # The switch comes after the inherited process starts and before either removed turn.
        self.assert_claude_totals({
            "claude-worker": "source-account",
            "claude-backup": [
                {"label": "inherited-account"},
                {"from": "2026-12-22T09:57:53.000Z", "label": "later-account"},
            ],
        }, [
            ("inherited-account", "claude-opus-5-5", 20, 37),
            ("source-account", "claude-opus-5-5", 10, 21),
        ])

    def test_claude_copied_history_attribution_in_both_file_orders(self):
        capture = self.cydo_claude_capture("fork", ("claude-worker", "claude-worker"))
        root, fork = capture["parent"], capture["child"]
        original, native = (self.claude_transcript(name) for name in ("resume", "fork"))
        root_tid, fork_tid = (task["tid"] for task in capture["tasks"])

        def add_copy(tid, parent, relation, session, created):
            epoch = datetime(1, 1, 1, tzinfo=timezone.utc)
            elapsed = datetime.fromisoformat(created) - epoch
            ticks = (elapsed.days * DAY + elapsed.seconds) * 10_000_000 + elapsed.microseconds * 10
            self.sql(
                "INSERT INTO tasks (tid, parent_tid, relation_type, agent_session_id, "
                "created_at, agent_type, workspace, project_path) "
                "VALUES (?, ?, ?, ?, ?, 'claude-worker', '', '')",
                (tid, parent, relation, session, ticks),
            )

        backup_id = "00000000-0000-4000-8000-000000000101"
        deep_fork_id = "00000000-0000-4000-8000-000000000102"
        original_backup_id = "00000000-0000-4000-8000-000000000103"
        native_backup_id = "00000000-0000-4000-8000-000000000104"
        shared_id = "00000000-0000-4000-8000-000000000105"
        self.task_session(original[0]["sessionId"], "claude-worker")
        self.task_session(native[0]["sessionId"], "claude-worker")
        original_tid, native_tid = (
            self.sql("SELECT tid FROM tasks WHERE agent_session_id = ?", (rows[0]["sessionId"],))[0][0]
            for rows in (original, native)
        )

        # Undo removes the fork's last prompt, leaving its turn only in the backup.
        last_prompt = max(i for i, row in enumerate(fork) if row["type"] == "user")
        cut_fork = fork[:last_prompt]
        backup = copy_claude_prefix(fork, backup_id, len(fork) - 1)
        add_copy(101, fork_tid, "undo-backup", backup_id, "2026-12-22T09:56:39Z")

        # Append a shifted copy of the fork's own process to represent resuming
        # the backup. The copied prefix has no final exit row.
        resumed_backup = backup.copy()
        for row in backup[len(cut_fork):]:
            launch_row = row | {"timestamp": timestamp(
                datetime.fromisoformat(row["timestamp"]).timestamp() + 5
            )}
            if row["type"] == "assistant":
                launch_row["message"] = row["message"] | {"id": "msg_resumed_backup"}
            resumed_backup.append(launch_row)
        deep_fork = copy_claude_prefix(resumed_backup, deep_fork_id, len(resumed_backup))
        add_copy(102, 101, "fork", deep_fork_id, "2026-12-22T09:56:44Z")

        native_version_change = [
            row | {"version": "2.1.349"}
            if "version" in row and row["timestamp"] >= "2026-12-22T09:36:57.808Z" else row
            for row in native
        ]
        # Drop the last copied assistant, leaving its user prompt in the prefix.
        native_trailing_user = native[:21] + native[22:]
        original_backup = copy_claude_prefix(original, original_backup_id, len(original))
        native_backup = copy_claude_prefix(native, native_backup_id, len(native))
        add_copy(103, original_tid, "undo-backup", original_backup_id, "2026-12-22T09:36:59Z")
        add_copy(104, native_tid, "undo-backup", native_backup_id, "2026-12-22T09:36:59Z")

        shared_session = copy_claude_prefix(fork, shared_id, len(fork))

        cydo_switches = [
            (capture["firstSwitch"], "resumed-account"),
            (capture["switchAt"], "fork-account"),
        ]
        cydo_split = [("fork-account", 10, 16), ("old-account", 10, 14), ("resumed-account", 10, 22)]
        native_switches = [
            ("2026-12-22T09:36:58.200Z", "fork-account"),
            ("2026-12-22T09:36:58.280Z", "late-account"),
        ]
        native_resume = [("2026-12-22T09:36:57.400Z", "resumed-account"), *native_switches]
        native_split = [("fork-account", 10, 26), ("old-account", 30, 61), ("resumed-account", 20, 51)]
        native_single_prefix = [("fork-account", 10, 26), ("old-account", 50, 112)]

        cases = [
            ("backup of a cut fork", [root, cut_fork, backup], cydo_switches, cydo_split),
            ("backup without its ancestors", [backup], cydo_switches, cydo_split),
            ("fork of a resumed backup without its ancestors", [deep_fork],
             [*cydo_switches, ("2026-12-22T09:56:42.363Z", "backup-account")],
             [("backup-account", 10, 16), *cydo_split]),
            ("native fork alone", [native], native_switches, native_single_prefix),
            ("version change in the native prefix", [native_version_change], native_resume, native_split),
            ("native prefix ending with a copied prompt", [native_trailing_user],
             [("2026-12-22T09:36:57.900Z", "gap-account"), *native_switches],
             [("fork-account", 10, 26), ("old-account", 40, 88)]),
            ("native fork and backup of an undone original", [original[:18], native, original_backup],
             native_resume, native_split),
            ("backup of a native fork with the original", [original, native_backup],
             native_resume, native_split),
            ("backup of a native fork without the original", [native_backup],
             native_switches, native_single_prefix),
            ("copy tasks sharing a session", [shared_session], cydo_switches, cydo_split),
        ]
        projects = self.claude / "projects"
        for name, transcripts, switches, expected in cases:
            if name == "copy tasks sharing a session":
                add_copy(105, root_tid, "fork", shared_id, "2026-12-22T09:56:38.244Z")
                add_copy(106, root_tid, "undo-backup", shared_id, "2026-12-22T09:56:39Z")
            for reverse in (False, True):
                with self.subTest(case=name, reverse=reverse):
                    self.sql("DELETE FROM token_usage_buckets")
                    ordered = reversed(transcripts) if reverse else transcripts
                    for index, rows in enumerate(ordered):
                        filename = f"{rows[0]['sessionId']}.jsonl"
                        write_jsonl(projects / str(index) / filename, *rows)
                    try:
                        self.assert_claude_range_totals(switches, [
                            (account, "claude-opus-5-5", input_, output)
                            for account, input_, output in expected
                        ])
                    finally:
                        shutil.rmtree(projects)

    def test_claude_account_ranges_reject_invalid_mappings(self):
        first = {"label": "old-account"}
        start = "2026-12-09T07:15:00Z"
        second = {"from": start, "label": "new-account"}
        invalid_ranges = {
            "empty list": [],
            "first has a start": [second],
            "first has no label": [{}],
            "first has an extra key": [first | {"extra": True}, second],
            "later entry has no start": [first, first],
            "later entry has no label": [first, {"from": start}],
            "later entry has an extra key": [first, second | {"extra": True}],
            "non-string label": [first, second | {"label": 3}],
            "invalid timestamp": [first, second | {"from": "yesterday"}],
            "timestamp has no timezone": [first, second | {"from": "2026-12-09T07:15:00"}],
            "same instant with another offset": [
                first, second, second | {"from": "2026-12-09T08:15:00+01:00"},
            ],
            "start times descend": [
                first, second, second | {"from": "2026-12-09T06:15:00Z"},
            ],
            "timestamp has more than six fractional digits": [
                first, second | {"from": "2026-12-09T07:15:00.1234567Z"},
            ],
        }
        write_jsonl(self.claude / f"projects/-fixture/{PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_valid"))
        self.task_session(PREFIX, "claude-worker")
        before = self.dump()
        for case, ranges in invalid_ranges.items():
            with self.subTest(case=case):
                mapping = {"tokens": [self.claude_mapping(
                    self.claude, agents={"claude-worker": ranges},
                )]}
                output = self.run_import(mapping, "--only", "tokens", succeeds=False)
                self.assertIn("Usage import failed", output)
                self.assertEqual(self.dump(), before)

    def test_claude_skips_corrupt_transcript_and_reports_first_bad_physical_line(self):
        project = self.claude / "projects/-fixture"
        corrupt = project / f"{PREFIX}.jsonl"
        write_jsonl(corrupt, claude_owner(PREFIX),
                    claude_message(TOKEN_BUCKET + 1, "msg_corrupt", "claude-corrupt"))
        with corrupt.open("ab") as stream:
            stream.write(b'\n{"type":\n"assistant"}\n')
        write_jsonl(project / f"{OTHER_SESSION}.jsonl", claude_owner(OTHER_SESSION),
                    claude_message(TOKEN_BUCKET + 2, "msg_healthy"))
        mapping = {"tokens": self.token_mapping()[:1]}
        before = self.dump()
        for mode in (("--dry-run",), ()):
            with self.subTest(mode=mode):
                output = self.run_import(mapping, "--only", "tokens", *mode)
                self.assertEqual(
                    [line for line in output.splitlines() if line.startswith("Skipped corrupt transcript ")],
                    [f"Skipped corrupt transcript {corrupt}:4"],
                )
                if mode:
                    self.assertIn("tokens anthropic-account claude-test: 1 buckets", output)
                    self.assertNotIn("claude-corrupt", output)
                    self.assertEqual(self.dump(), before)
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"), [
            ("anthropic-account", "claude-test", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3),
        ])

    def test_claude_subagents_inherit_owner_from_parent_in_another_copy(self):
        second = self.root / "other-claude"
        project = self.claude / "projects/-fixture"
        children = project / PREFIX / "subagents"
        write_jsonl(children / "agent-a1b2c3.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_child", "claude-child"))
        write_jsonl(children / "workflows/wf_a1b2c3/agent-d4e5f6.jsonl",
                    claude_message(TOKEN_BUCKET + 2, "msg_workflow", "claude-workflow"))
        write_jsonl(second / f"projects/-copy/{PREFIX}.jsonl", claude_owner(PREFIX))
        mapping = {"tokens": [
            self.claude_mapping(self.claude, owners={OWNER: "owner-account"}),
            self.claude_mapping(second),
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets ORDER BY model"), [
            ("owner-account", "claude-child", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3),
            ("owner-account", "claude-workflow", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3),
        ])

    def test_claude_subagents_use_task_account_without_parent_transcript(self):
        self.task_session(PREFIX, "claude-worker")
        children = self.claude / "projects/-fixture" / PREFIX / "subagents"
        write_jsonl(children / "agent-a1b2c3.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_child", "claude-child"))
        write_jsonl(children / "workflows/wf_a1b2c3/agent-d4e5f6.jsonl",
                    claude_message(TOKEN_BUCKET + 2, "msg_workflow", "claude-workflow"))
        mapping = {"tokens": [self.claude_mapping(self.claude, agents={"claude-worker": "db-account"})]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets ORDER BY model"), [
            ("db-account", "claude-child", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3),
            ("db-account", "claude-workflow", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3),
        ])

    def test_claude_skipped_tokens_are_grouped_by_task_agent_or_no_task(self):
        self.task_session(PREFIX, "unmapped-worker")
        project = self.claude / "projects/-fixture"
        write_jsonl(project / f"{PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_unmapped", output=13),
                    claude_message(TOKEN_BUCKET + 2, "msg_unmapped_second", output=14))
        write_jsonl(project / f"{MISSING_PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 3, "msg_no_task", output=9))
        before = self.dump()
        output = self.run_import({"tokens": [self.claude_mapping(self.claude)]},
                                 "--only", "tokens", "--dry-run")
        self.assertIn("Skipped Claude tokens (unmapped-worker): "
                      "input=20 cache_read=8 cache_write=4 output=27 reasoning=6", output)
        self.assertIn("Skipped Claude tokens (no task): "
                      "input=10 cache_read=4 cache_write=2 output=9 reasoning=3", output)
        self.assertEqual(self.dump(), before)

    def test_claude_skipped_copies_prefer_known_task_agent_in_either_order(self):
        second = self.root / "other-claude"
        self.task_session(PREFIX, "unmapped-worker")
        for home, session in ((self.claude, PREFIX), (second, OTHER_SESSION)):
            write_jsonl(home / f"projects/-fixture/{session}.jsonl",
                        claude_message(TOKEN_BUCKET + 1, "msg_skipped"))
        for homes in ((self.claude, second), (second, self.claude)):
            with self.subTest(homes=homes):
                mapping = {"tokens": [self.claude_mapping(home) for home in homes]}
                output = self.run_import(mapping, "--only", "tokens", "--dry-run")
                self.assertIn("Skipped Claude tokens (unmapped-worker): "
                              "input=10 cache_read=4 cache_write=2 output=17 reasoning=3", output)
                self.assertNotIn("Skipped Claude tokens (no task)", output)

    def test_claude_conflicting_global_map_labels_fail(self):
        second = self.root / "other-claude"
        before = self.dump()
        for argument, key, identity in (
            ("agents", "claude_agents", "claude-worker"),
            ("owners", "claude_session_owner", OWNER),
        ):
            with self.subTest(key=key):
                mapping = {"tokens": [
                    self.claude_mapping(self.claude, **{argument: {identity: "first-account"}}),
                    self.claude_mapping(second, **{argument: {identity: "second-account"}}),
                ]}
                output = self.run_import(mapping, "--only", "tokens", succeeds=False)
                self.assertIn(f"Conflicting {key} labels for {identity}", output)
                self.assertEqual(self.dump(), before)

    def test_claude_session_owners_can_share_an_account(self):
        write_jsonl(self.claude / f"projects/-fixture/{PREFIX}.jsonl",
                    claude_owner(PREFIX, OWNER), claude_owner(PREFIX, OTHER_OWNER),
                    claude_owner(PREFIX, UNMAPPED_OWNER),
                    claude_message(TOKEN_BUCKET + 1, "msg_shared"))
        mapping = {"tokens": [self.claude_mapping(
            self.claude, owners={OWNER: "shared-account", OTHER_OWNER: "shared-account"})]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"),
                         [("shared-account", "claude-test", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3)])

    def test_claude_session_copies_with_conflicting_owner_labels_fail(self):
        second = self.root / "other-claude"
        for home, owner in ((self.claude, OWNER), (second, OTHER_OWNER)):
            write_jsonl(home / f"projects/-fixture/{PREFIX}.jsonl", claude_owner(PREFIX, owner),
                        claude_message(TOKEN_BUCKET + 1, "msg_session_conflict"))
        mapping = {"tokens": [
            self.claude_mapping(self.claude, owners={OWNER: "first-account"}),
            self.claude_mapping(second, owners={OTHER_OWNER: "second-account"}),
        ]}
        before = self.dump()
        output = self.run_import(mapping, "--only", "tokens", succeeds=False)
        self.assertIn(f"Conflicting Claude owner accounts for session {PREFIX}", output)
        self.assertIn("first-account", output)
        self.assertIn("second-account", output)
        self.assertEqual(self.dump(), before)

    def test_claude_task_account_overrides_conflicting_owner_labels(self):
        self.task_session(PREFIX, "claude-worker")
        write_jsonl(self.claude / f"projects/-fixture/{PREFIX}.jsonl",
                    claude_owner(PREFIX, OWNER), claude_owner(PREFIX, OTHER_OWNER),
                    claude_message(TOKEN_BUCKET + 1, "msg_task"))
        mapping = {"tokens": [self.claude_mapping(
            self.claude, agents={"claude-worker": "task-account"},
            owners={OWNER: "first-account", OTHER_OWNER: "second-account"})]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"),
                         [("task-account", "claude-test", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3)])

    def test_claude_task_account_overrides_conflicting_owner_labels_across_sessions(self):
        original = self.claude_transcript("resume")[:15]
        self.task_session(original[0]["sessionId"], "claude-worker")
        first_copy = copy_claude_prefix(original, PREFIX, len(original))
        second_copy = copy_claude_prefix(original, OTHER_SESSION, len(original))
        transcripts = [
            original,
            [claude_owner(PREFIX, OWNER), *first_copy],
            [claude_owner(OTHER_SESSION, OTHER_OWNER), *second_copy],
        ]
        for reverse in (False, True):
            with self.subTest(reverse=reverse):
                ordered = reversed(transcripts) if reverse else transcripts
                projects = self.claude / "projects"
                for index, rows in enumerate(ordered):
                    write_jsonl(projects / str(index) / f"{rows[0]['sessionId']}.jsonl", *rows)
                try:
                    self.run_import({"tokens": [self.claude_mapping(
                        self.claude, agents={"claude-worker": "task-account"},
                        owners={OWNER: "first-account", OTHER_OWNER: "second-account"},
                    )]}, "--only", "tokens")
                    self.assertEqual(self.sql(
                        "SELECT account, model, input, output FROM token_usage_buckets"
                    ), [("task-account", "claude-opus-5-5", 10, 14)])
                finally:
                    shutil.rmtree(projects)

    def test_claude_message_copies_with_conflicting_owner_labels_fail(self):
        second = self.root / "other-claude"
        for home, session, owner in ((self.claude, PREFIX, OWNER), (second, OTHER_SESSION, OTHER_OWNER)):
            write_jsonl(home / f"projects/-fixture/{session}.jsonl", claude_owner(session, owner),
                        claude_message(TOKEN_BUCKET + 1, "msg_conflict"))
        mapping = {"tokens": [
            self.claude_mapping(self.claude, owners={OWNER: "first-account"}),
            self.claude_mapping(second, owners={OTHER_OWNER: "second-account"}),
        ]}
        before = self.dump()
        output = self.run_import(mapping, "--only", "tokens", succeeds=False)
        self.assertIn("Conflicting Claude accounts for message msg_conflict", output)
        self.assertEqual(self.dump(), before)

    def test_duplicate_claude_task_sessions_with_conflicting_labels_fail(self):
        self.task_session(PREFIX, "first-worker")
        self.task_session(PREFIX, "second-worker")
        write_jsonl(self.claude / f"projects/-fixture/{PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_conflict"))
        mapping = {"tokens": [
            self.claude_mapping(self.claude, agents={"first-worker": "first-account"}),
            self.claude_mapping(self.root / "other-claude", agents={"second-worker": "second-account"}),
        ]}
        before = self.dump()
        output = self.run_import(mapping, "--only", "tokens", succeeds=False)
        self.assertIn(f"Conflicting Claude task accounts for session {PREFIX}", output)
        self.assertEqual(self.dump(), before)

    def test_token_import_replaces_even_empty_mapped_accounts(self):
        self.sql("INSERT INTO token_usage_buckets VALUES "
                 "('db-account', 'stale', ?, 1, 1, 0, 0, 2, 0), "
                 "('owner-account', 'stale', ?, 1, 1, 0, 0, 2, 0), "
                 "('owner-account', 'live', ?, 0, 1, 0, 0, 2, 0), "
                 "('other-account', 'imported', ?, 1, 1, 0, 0, 2, 0)",
                 (TOKEN_BUCKET,) * 4)
        mapping = {"tokens": [self.claude_mapping(
            self.claude, agents={"unused-worker": "db-account"}, owners={OWNER: "owner-account"})]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets ORDER BY account"), [
            ("other-account", "imported", TOKEN_BUCKET, 1, 1, 0, 0, 2, 0),
            ("owner-account", "live", TOKEN_BUCKET, 0, 1, 0, 0, 2, 0),
        ])

    def test_claude_entries_accumulate_under_the_same_account(self):
        second = self.root / "other-claude"
        for home, message_id, output in [(self.claude, "msg_first", 17), (second, "msg_second", 11)]:
            write_jsonl(home / f"projects/-fixture/{PREFIX}.jsonl", claude_owner(PREFIX),
                        claude_message(TOKEN_BUCKET + 1, message_id, output=output))
        mapping = {"tokens": [
            self.claude_mapping(home, owners={OWNER: "shared-account"})
            for home in (self.claude, second)
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"),
                         [("shared-account", "claude-test", TOKEN_BUCKET, 1, 20, 8, 4, 28, 6)])

    def test_duplicate_claude_task_sessions_can_share_an_account(self):
        self.task_session(PREFIX, "first-worker")
        self.task_session(PREFIX, "second-worker")
        write_jsonl(self.claude / f"projects/-fixture/{PREFIX}.jsonl",
                    claude_message(TOKEN_BUCKET + 1, "msg_shared"))
        mapping = {"tokens": [
            self.claude_mapping(self.claude, agents={"first-worker": "shared-account"}),
            self.claude_mapping(self.root / "other-claude",
                                agents={"first-worker": "shared-account", "second-worker": "shared-account"}),
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"),
                         [("shared-account", "claude-test", TOKEN_BUCKET, 1, 10, 4, 2, 17, 3)])

    def test_wrong_version_leaves_db_untouched(self):
        self.write_claude_fixture()
        self.sql("PRAGMA user_version = 53")
        before = self.dump()
        output = self.run_import({"tokens": self.token_mapping()[:1]}, "--only", "tokens",
                                 succeeds=False)
        self.assertIn("user_version", output)
        self.assertEqual(self.dump(), before)

    def test_missing_table_leaves_db_untouched(self):
        self.write_claude_fixture()
        self.sql("DROP TABLE token_usage_watermarks")
        before = self.dump()
        output = self.run_import({"tokens": self.token_mapping()[:1]}, "--only", "tokens",
                                 succeeds=False)
        self.assertIn("token_usage_watermarks", output)
        self.assertEqual(self.dump(), before)

    def test_held_write_lock_fails_without_waiting(self):
        self.write_claude_fixture()
        before = self.dump()
        with closing(sqlite3.connect(self.db)) as lock:
            lock.execute("BEGIN IMMEDIATE")
            output = self.run_import({"tokens": self.token_mapping()[:1]}, "--only", "tokens",
                                     succeeds=False, timeout=2)
            self.assertIn("locked", output.lower())
            self.assertEqual(self.dump(), before)

    def test_write_failure_rolls_back_replacement(self):
        self.write_claude_fixture()
        self.sql("INSERT INTO token_usage_buckets VALUES "
                 "('anthropic-account', 'old-import', ?, 1, 6, 5, 4, 3, 2)", (TOKEN_BUCKET,))
        self.sql(
            "CREATE TRIGGER reject_test_bucket BEFORE INSERT ON token_usage_buckets "
            "WHEN NEW.model = 'claude-test' "
            "BEGIN SELECT RAISE(ABORT, 'fixture write rejected'); END"
        )
        before = self.dump()
        output = self.run_import({"tokens": self.token_mapping()[:1]}, "--only", "tokens",
                                 succeeds=False)
        self.assertIn("fixture write rejected", output)
        self.assertEqual(self.dump(), before)

    def test_plan_merges_series_splits_gap_and_preserves_live_history(self):
        self.write_claude_fixture()
        self.sql(
            "INSERT INTO plan_usage_runs VALUES (9101, 'anthropic-account', 'five_hour', 0, ?, ?, 80, ?, 18000)",
            (self.anchor, self.anchor + 300, self.anchor + 15000),
        )
        self.sql(
            "INSERT INTO plan_usage_rows VALUES ('anthropic-account', 'five_hour', 'Live label', "
            """'["live-model"]', 'percent', 18000)"""
        )
        self.sql(
            "INSERT INTO plan_usage_runs VALUES (9102, 'other', 'five_hour', 1, 200, 200, 7, NULL, 18000)"
        )
        with prometheus(self.anchor) as (url, _):
            mapping = {"plan": self.plan_mapping(url), "tokens": self.token_mapping()[:1]}
            self.run_import(mapping, "--only", "plan")
            runs_query = (
                "SELECT account, row_id, origin, first_observed_at, last_observed_at, "
                "utilization, resets_at, period_s FROM plan_usage_runs "
                "ORDER BY account, row_id, first_observed_at"
            )
            runs = self.sql(runs_query)
            self.assertEqual(
                runs,
                [
                    ("anthropic-account", "five_hour", 1, self.anchor - 8100, self.anchor - 7800,
                     25.0, self.anchor + 900, 18000),
                    ("anthropic-account", "five_hour", 1, self.anchor - 600, self.anchor - 600,
                     25.0, self.anchor + 900, 18000),
                    ("anthropic-account", "five_hour", 0, self.anchor, self.anchor + 300,
                     80.0, self.anchor + 15000, 18000),
                    ("anthropic-account", "model_scoped:Fable", 1, self.anchor - 600, self.anchor - 600,
                     50.0, None, 604800),
                    ("other", "five_hour", 1, 200, 200, 7.0, None, 18000),
                ],
            )
            self.assertEqual(
                self.sql("SELECT label, models, period_s FROM plan_usage_rows "
                         "WHERE account = 'anthropic-account' AND row_id = 'five_hour'"),
                [("Live label", '["live-model"]', 18000)],
            )
            [(label, models, period)] = self.sql(
                "SELECT label, models, period_s FROM plan_usage_rows WHERE row_id = 'model_scoped:Fable'"
            )
            self.assertEqual((label, json.loads(models), period), ("Fable week", ["fable"], 604800))
            self.assertEqual(self.sql("SELECT id FROM plan_usage_runs WHERE origin = 0"), [(9101,)])
            self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"), [])
            metadata = self.sql("SELECT * FROM plan_usage_rows ORDER BY account, row_id")
            self.run_import(mapping, "--only", "plan")
            self.assertEqual(self.sql(runs_query), runs)
            self.assertEqual(self.sql("SELECT * FROM plan_usage_rows ORDER BY account, row_id"), metadata)
            self.assertEqual(self.sql("SELECT id FROM plan_usage_runs WHERE origin = 0"), [(9101,)])

    def test_plan_stops_at_first_empty_chunk_and_reports_empty_series(self):
        self.sql(
            "INSERT INTO plan_usage_runs VALUES (9101, 'anthropic-account', 'five_hour', 0, ?, ?, 80, NULL, 18000)",
            (self.anchor, self.anchor),
        )
        with prometheus(self.anchor) as (url, queries):
            before = self.dump()
            output = self.run_import({"plan": self.plan_mapping(url)}, "--only", "plan", "--dry-run")
            ranges = {(start, end) for metric, start, end, step in queries
                      if metric == "llm_plan_used_ratio"}
            self.assertTrue(ranges)
            self.assertTrue(all(step == 300 for _, _, _, step in queries), queries)
            self.assertTrue(all(30 * DAY - 300 <= end - start <= 30 * DAY
                                for start, end in ranges), queries)
            self.assertTrue(any(start <= self.anchor - 30 * DAY for start, _ in ranges), queries)
            self.assertTrue(all(start > self.anchor - 60 * DAY - 300 for start, _ in ranges), queries)
            self.assertRegex(output, r"(?m)^[^\n]*unseen[^\n]*codex:primary[^\n]*\b0\b")
            self.assertEqual(self.dump(), before)

    def test_duplicate_prometheus_account_and_row_suggest_match_array(self):
        before = self.dump()
        with prometheus(self.anchor) as (url, _):
            plan = self.plan_mapping(url)
            series = plan["series"][0]
            plan["series"] = [series | {"match": match} for match in series["match"]]
            output = self.run_import({"plan": plan}, "--only", "plan", succeeds=False)
        self.assertIn("Duplicate Prometheus series for account 'anthropic-account', row 'five_hour'", output)
        self.assertIn("use a match array", output)
        self.assertEqual(self.dump(), before)

    def test_plan_walks_back_across_account_label_transition(self):
        self.sql(
            "INSERT INTO plan_usage_runs VALUES "
            "(9101, 'anthropic-account', 'transition', 0, ?, ?, 80, NULL, 18000)",
            (self.anchor, self.anchor),
        )
        with prometheus(self.anchor) as (url, _):
            labels = {"provider": "anthropic", "window": "5h", "scope": "transition"}
            self.run_import({"plan": {"prometheus": url, "series": [{
                "match": [labels | {"account": ""}, labels | {"account": "1"}],
                "account": "anthropic-account", "row_id": "transition", "label": "Account transition",
            }]}}, "--only", "plan")
        self.assertEqual(
            self.sql("SELECT first_observed_at, last_observed_at, utilization, period_s "
                     "FROM plan_usage_runs WHERE row_id = 'transition' AND origin = 1"),
            [(self.anchor - 30 * DAY - 300, self.anchor - 30 * DAY, 25.0, 18000)],
        )

    def test_plan_updates_mapping_metadata_until_live_history_exists(self):
        metadata_query = (
            "SELECT label, models, measure_kind, period_s FROM plan_usage_rows "
            "WHERE account = 'anthropic-account' AND row_id = 'model_scoped:Fable'"
        )
        with prometheus(self.anchor) as (url, _):
            mapping = self.plan_mapping(url)
            entry = mapping["series"][1]
            original_match = entry["match"]
            entry["match"] = mapping["series"][0]["match"]
            mapping["series"] = [entry]
            self.run_import({"plan": mapping}, "--only", "plan")
            entry.update(match=original_match, label="Corrected label", models=["corrected-model"])
            self.run_import({"plan": mapping}, "--only", "plan")
            corrected = [("Corrected label", '["corrected-model"]', "percent", 604800)]
            self.assertEqual(self.sql(metadata_query), corrected)

            entry["match"] = original_match | {"scope": "absent"}
            self.run_import({"plan": mapping}, "--only", "plan")
            self.assertEqual(self.sql(metadata_query), [])
            self.assertEqual(self.sql("SELECT * FROM plan_usage_runs"), [])

            entry["match"] = original_match
            self.run_import({"plan": mapping}, "--only", "plan")
            self.sql(
                "INSERT INTO plan_usage_runs VALUES "
                "(9101, 'anthropic-account', 'model_scoped:Fable', 0, ?, ?, 80, NULL, 604800)",
                (self.anchor, self.anchor),
            )
            entry.update(label="Another label", models=["another-model"])
            self.run_import({"plan": mapping}, "--only", "plan")
            self.assertEqual(self.sql(metadata_query), corrected)
            entry["match"] = original_match | {"scope": "absent"}
            self.run_import({"plan": mapping}, "--only", "plan")
            self.assertEqual(self.sql(metadata_query), corrected)

    def test_codex_legacy_forks_keep_original_times_and_child_deltas(self):
        cases = {
            "fork-0.171.0": [
                ("19:18:09.689", 23), ("19:18:09.762", 24), ("19:18:09.849", 15),
                ("19:18:09.945", 15), ("19:18:10.044", 15),
            ],
            "fork-0.144.1": [
                ("19:18:10.814", 23), ("19:18:10.882", 24), ("19:18:10.997", 15),
            ],
            "nested-0.171.0": [
                ("19:25:29.482", 21), ("19:25:29.657", 22), ("19:25:30.240", 21),
                ("19:25:29.903", 14), ("19:25:30.115", 19),
            ],
            "nested-0.144.1": [
                ("19:25:29.429", 21), ("19:25:29.533", 22), ("19:25:30.336", 21),
                ("19:25:29.839", 14), ("19:25:30.161", 19),
            ],
        }
        for case, expected in cases.items():
            with self.subTest(case=case):
                self.assert_codex_records(self.fixture_home(case), expected)

    def test_codex_legacy_fork_preserves_parent_bucket_across_local_time_change(self):
        project = self.codex / "sessions/2025/11/24"
        child = "00000000-0000-4000-8000-000000000002"
        fork_time = TOKEN_BUCKET + 600
        usage = (10, 4, 17, 3)
        parent_header = codex_header(PREFIX)
        write_jsonl(
            project / f"rollout-2025-11-24T16-00-00-{PREFIX}.jsonl",
            parent_header, codex_started(TOKEN_BUCKET + 1, "first"),
            codex_context(TOKEN_BUCKET + 2, "codex-test"),
            codex_count(TOKEN_BUCKET + 10, usage, usage),
        )
        fork_header = codex_header(child, fork_time)
        fork_header["payload"].update(forked_from_id=PREFIX, history_mode="legacy")
        # A westward time zone change makes the later fork's local filename sort first.
        write_jsonl(
            project / f"rollout-2025-11-24T15-10-00-{child}.jsonl",
            fork_header, parent_header | {"timestamp": timestamp(fork_time)},
            codex_started(fork_time, "first"), codex_context(fork_time, "codex-test"),
            codex_count(fork_time + 1, usage, usage),
        )
        mapping = {"tokens": self.token_mapping()[1:]}
        expected = [("openai-account", "codex-test", TOKEN_BUCKET, 1, 6, 4, 0, 17, 3)]
        for cutoff in (None, TOKEN_BUCKET + 300):
            with self.subTest(cutoff=cutoff):
                if cutoff is not None:
                    self.sql("INSERT INTO token_usage_buckets VALUES "
                             "('openai-account', 'live', ?, 0, 98, 3, 4, 6, 2)", (cutoff,))
                self.run_import(mapping, "--only", "tokens")
                self.assertEqual(self.sql("SELECT * FROM token_usage_buckets WHERE origin = 1"),
                                 expected)

    def test_codex_native_undo_and_paginated_fork(self):
        home = self.fixture_home("native-undo")
        prefix = [("19:08:38.705", 13), ("19:08:38.778", 16)]
        branches = [("19:08:38.890", 20), ("19:08:38.989", 23)]
        self.assert_codex_records(home, prefix + branches)
        next(home.rglob(f"rollout-*-{UNDO_PREFIX}.jsonl")).unlink()
        self.assert_codex_records(home, branches, missing_prefixes=(UNDO_PREFIX,))

    def test_codex_skips_corrupt_rollout_and_treats_its_prefix_as_missing(self):
        home = self.fixture_home("native-undo")
        corrupt = next(home.rglob(f"rollout-*-{UNDO_PREFIX}.jsonl"))
        corrupt.chmod(0o600)
        with corrupt.open("ab+") as stream:
            stream.seek(0)
            line_count = len(stream.readlines())
            stream.write(b'\n{"type":\n"event_msg"}\n')
        mapping = {"tokens": [{"account": "openai-account", "codex_home": str(home)}]}
        before = self.dump()
        for mode in (("--dry-run",), ()):
            with self.subTest(mode=mode):
                output = self.run_import(mapping, "--only", "tokens", *mode)
                self.assertEqual(
                    [line for line in output.splitlines() if line.startswith("Skipped corrupt transcript ")],
                    [f"Skipped corrupt transcript {corrupt}:{line_count + 2}"],
                )
                if mode:
                    self.assertIn(f"Missing Codex history_base prefix {UNDO_PREFIX}", output)
                    self.assertEqual(self.dump(), before)
        self.assertEqual(
            self.sql("SELECT account, model, sum(input), sum(output) FROM token_usage_buckets "
                     "GROUP BY account, model"),
            [("openai-account", "codex-mini-latest", 20, 43)],
        )

    def test_codex_copied_header_does_not_make_missing_parent_present(self):
        home = self.fixture_home("nested-0.171.0")
        parent = "01a29a10-eb12-7ff0-ba49-ceeb8070aac8"
        next(home.rglob(f"rollout-*-{parent}.jsonl")).unlink()
        prefixes, parents = set(), set()
        list(codex_tokens([home], prefixes, parents, {}))
        self.assertEqual(prefixes, set())
        self.assertEqual(parents, {parent})

    def test_codex_missing_legacy_parent_keeps_first_copy_and_reports_it(self):
        home = self.fixture_home("fork-0.171.0")
        mapping = {"tokens": [{"account": "openai-account", "codex_home": str(home)}]}
        before = self.dump()
        output = self.run_import(mapping, "--dry-run", "--only", "tokens")
        self.assertNotIn("Missing Codex fork parent", output)
        self.assertEqual(self.dump(), before)

        next(home.rglob(f"rollout-*-{LEGACY_PARENT}.jsonl")).unlink()
        output = self.run_import(mapping, "--dry-run", "--only", "tokens")
        self.assertIn(
            f"Missing Codex fork parent {LEGACY_PARENT}; "
            "its copied usage is counted at the fork's time.",
            output,
        )
        self.assertEqual(self.dump(), before)
        self.assert_codex_records(home, [
            ("19:18:09.789", 23), ("19:18:09.849", 15), ("19:18:09.945", 15),
            ("19:18:09.976", 24), ("19:18:10.044", 15),
        ], missing_parents=(LEGACY_PARENT,))

    def test_codex_rollout_copies_count_once_for_one_account(self):
        home = self.fixture_home("fork-0.171.0")
        copy = shutil.copytree(home, self.root / "codex-copy")
        mapping = {"tokens": [
            {"account": "openai-account", "codex_home": str(path)} for path in (home, copy)
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT account, sum(input), sum(output) "
                                  "FROM token_usage_buckets GROUP BY account"),
                         [("openai-account", 50, 92)])

    def assert_codex_truncated_copy_matches_complete(self, home, rollout):
        def import_buckets(*homes):
            mapping = {"tokens": [
                {"account": "openai-account", "codex_home": str(path)} for path in homes
            ]}
            self.run_import(mapping, "--only", "tokens")
            return self.sql("SELECT * FROM token_usage_buckets ORDER BY account, model, bucket")

        shorter_home = self.root / "codex-shorter"
        shorter = shorter_home / rollout.relative_to(home)
        shorter.parent.mkdir(parents=True)
        # Keep the first token count and omit the rest at a JSONL row boundary.
        with rollout.open("rb") as source, shorter.open("wb") as target:
            for line in source:
                target.write(line)
                if json.loads(line)["payload"].get("type") == "token_count":
                    break

        complete = import_buckets(home)
        self.assertNotEqual(import_buckets(shorter_home), complete)
        for homes in ((home, shorter_home), (shorter_home, home)):
            with self.subTest(homes=[path.name for path in homes]):
                self.assertEqual(import_buckets(*homes), complete)
        return shorter_home

    def test_codex_truncated_copy_preserves_native_undo_usage(self):
        home = self.fixture_home("native-undo")
        prefix = next(home.rglob(f"rollout-*-{UNDO_PREFIX}.jsonl"))
        shorter_home = self.assert_codex_truncated_copy_matches_complete(home, prefix)
        for homes in ((home, shorter_home), (shorter_home, home)):
            with self.subTest(homes=[path.name for path in homes]):
                mapping = {"tokens": [
                    {"account": "openai-account", "codex_home": str(path)} for path in homes
                ]}
                output = self.run_import(mapping, "--only", "tokens", "--dry-run")
                self.assertNotIn("Missing Codex history_base prefix", output)

        (shorter_home / prefix.relative_to(home)).replace(prefix)
        mapping = {"tokens": [{"account": "openai-account", "codex_home": str(home)}]}
        output = self.run_import(mapping, "--only", "tokens", "--dry-run")
        self.assertIn(f"Missing Codex history_base prefix {UNDO_PREFIX}", output)

    def test_codex_truncated_copy_preserves_plain_rollout_usage(self):
        home = self.root / "plain"
        parent = next((CODEX_FIXTURES / "fork-0.171.0").rglob(f"rollout-*-{LEGACY_PARENT}.jsonl"))
        rollout = home / "sessions" / parent.name
        rollout.parent.mkdir(parents=True)
        shutil.copyfile(parent, rollout)
        self.assert_codex_truncated_copy_matches_complete(home, rollout)

    def test_codex_rollout_copies_count_independently_for_distinct_accounts(self):
        home = self.fixture_home("fork-0.171.0")
        copy = shutil.copytree(home, self.root / "codex-copy")
        mapping = {"tokens": [
            {"account": "first-account", "codex_home": str(home)},
            {"account": "second-account", "codex_home": str(copy)},
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT account, sum(input), sum(output) "
                                  "FROM token_usage_buckets GROUP BY account ORDER BY account"),
                         [("first-account", 50, 92), ("second-account", 50, 92)])

    def test_codex_forks_resolve_parents_in_another_home(self):
        for case, parent_id, expected in (
            ("fork-0.171.0", LEGACY_PARENT, (50, 92)),
            ("native-undo", UNDO_PREFIX, (40, 72)),
        ):
            with self.subTest(case=case):
                home = self.fixture_home(case)
                parent = next(home.rglob(f"rollout-*-{parent_id}.jsonl"))
                other_home = self.root / case
                archive = other_home / "archived_sessions"
                archive.mkdir(parents=True)
                parent.rename(archive / parent.name)
                mapping = {"tokens": [
                    {"account": "openai-account", "codex_home": str(path)}
                    for path in (home, other_home)
                ]}
                output = self.run_import(mapping, "--only", "tokens", "--dry-run")
                self.assertNotIn("Missing Codex", output)
                self.run_import(mapping, "--only", "tokens")
                self.assertEqual(self.sql("SELECT sum(input), sum(output) FROM token_usage_buckets"),
                                 [expected])

    def test_codex_turnless_rollout_copies_count_once_for_one_account(self):
        home = self.root / "codex-copy"
        rollout = f"sessions/rollout-2025-11-24T00-00-01-{PREFIX}.jsonl"
        write_jsonl(self.codex / rollout,
                    codex_header(PREFIX), codex_context(TOKEN_BUCKET + 1, "turnless"),
                    codex_count(TOKEN_BUCKET + 10, (10, 4, 17, 3), (10, 4, 17, 3)))
        shutil.copytree(self.codex, home)
        mapping = {"tokens": [
            {"account": "openai-account", "codex_home": str(path)} for path in (self.codex, home)
        ]}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.sql("SELECT * FROM token_usage_buckets"),
                         [("openai-account", "turnless", TOKEN_BUCKET, 1, 6, 4, 0, 17, 3)])

    def test_codex_turnless_rollouts_count_identical_rows_for_distinct_threads(self):
        count = codex_count(TOKEN_BUCKET + 10, (10, 4, 17, 3), (10, 4, 17, 3))
        for suffix in (1, 2):
            thread_id = f"00000000-0000-4000-8000-{suffix:012d}"
            write_jsonl(
                self.codex / f"sessions/rollout-2025-11-24T00-00-0{suffix}-{thread_id}.jsonl",
                codex_header(thread_id), codex_context(TOKEN_BUCKET + 1, "turnless"), count,
            )
        prefixes, parents = set(), set()
        self.assertEqual(list(codex_tokens([self.codex], prefixes, parents, {})),
                         [(timestamp(TOKEN_BUCKET + 10), "turnless", (6, 4, 0, 17, 3))] * 2)

    def test_codex_rejects_rollout_without_own_header_first(self):
        path = self.codex / f"sessions/rollout-2025-11-24T00-00-00-{PREFIX}.jsonl"
        before = self.dump()
        context = codex_context(TOKEN_BUCKET + 1, "invalid")
        incomplete_header = codex_header(PREFIX)
        del incomplete_header["payload"]["id"]
        for case, rows in {
            "header comes later": (context, codex_header(PREFIX)),
            "first header has no id": (incomplete_header, context),
        }.items():
            with self.subTest(case=case):
                write_jsonl(path, *rows,
                            codex_count(TOKEN_BUCKET + 10, (10, 4, 17, 3), (10, 4, 17, 3)))
                output = self.run_import({"tokens": self.token_mapping()[1:]},
                                         "--only", "tokens", succeeds=False)
                self.assertIn("Usage import failed", output)
                self.assertEqual(self.dump(), before)

    def test_tokens_deduplicate_normalize_and_preserve_live_buckets(self):
        self.write_claude_fixture()
        project = self.codex / "sessions/2025/11/24"
        first = codex_count(TOKEN_BUCKET + 10, (10, 4, 17, 3), (10, 4, 17, 3))
        second = codex_count(TOKEN_BUCKET + 20, (30, 10, 30, 5), (20, 6, 13, 2))
        context = codex_context(TOKEN_BUCKET + 1, "codex-first")
        write_jsonl(
            project / f"rollout-2025-11-24T00-00-00-{PREFIX}.jsonl",
            codex_header(PREFIX), context, codex_started(TOKEN_BUCKET + 2, "first"), first,
            codex_context(TOKEN_BUCKET + 15, "codex-second"),
            codex_started(TOKEN_BUCKET + 16, "second"), second,
            codex_count(TOKEN_BUCKET + 300, (40, 10, 40, 5), (10, 0, 10, 0)),
            codex_count(TOKEN_BUCKET + 600, (50, 10, 50, 5), (10, 0, 10, 0)),
            codex_count(TOKEN_BUCKET + 901, (60, 10, 60, 5), (10, 0, 10, 0)),
        )
        child = "00000000-0000-4000-8000-000000000002"
        write_jsonl(
            self.codex / f"archived_sessions/rollout-2025-11-24T00-00-01-{child}.jsonl",
            codex_header(child, TOKEN_BUCKET + 30), codex_context(TOKEN_BUCKET + 31, "codex-first"),
            codex_started(TOKEN_BUCKET + 32, "first"),
            codex_count(TOKEN_BUCKET + 40, (10, 4, 17, 3), (10, 4, 17, 3)),
            codex_context(TOKEN_BUCKET + 45, "codex-second"),
            codex_started(TOKEN_BUCKET + 46, "second"),
            codex_count(TOKEN_BUCKET + 50, (30, 10, 30, 5), (20, 6, 13, 2)),
            codex_started(TOKEN_BUCKET + 59, "child"),
            codex_count(TOKEN_BUCKET + 60, (40, 12, 39, 6), (10, 2, 9, 1)),
        )
        self.sql("INSERT INTO token_usage_buckets VALUES "
                 "('anthropic-account', 'live', ?, 0, 99, 2, 3, 5, 1), "
                 "('openai-account', 'live', ?, 0, 98, 3, 4, 6, 2), "
                 "('other', 'imported', ?, 1, 97, 4, 5, 7, 3)",
                 (TOKEN_BUCKET + 300, TOKEN_BUCKET + 600, TOKEN_BUCKET))
        self.sql("INSERT INTO token_usage_watermarks VALUES ('codex:live', 6, 5, 4, 3, 2)")
        mapping = {"tokens": self.token_mapping(),
                   "plan": self.plan_mapping("http://127.0.0.1:0")}
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(
            self.sql("SELECT * FROM token_usage_buckets ORDER BY account, model, bucket"),
            [
                ("anthropic-account", "claude-child", TOKEN_BUCKET, 1, 10, 4, 2, 17, 0),
                ("anthropic-account", "claude-test", TOKEN_BUCKET, 1, 10, 4, 2, 19, 3),
                ("anthropic-account", "live", TOKEN_BUCKET + 300, 0, 99, 2, 3, 5, 1),
                ("openai-account", "codex-first", TOKEN_BUCKET, 1, 6, 4, 0, 17, 3),
                ("openai-account", "codex-second", TOKEN_BUCKET, 1, 22, 8, 0, 22, 3),
                ("openai-account", "codex-second", TOKEN_BUCKET + 300, 1, 10, 0, 0, 10, 0),
                ("openai-account", "live", TOKEN_BUCKET + 600, 0, 98, 3, 4, 6, 2),
                ("other", "imported", TOKEN_BUCKET, 1, 97, 4, 5, 7, 3),
            ],
        )
        self.assertEqual(self.sql("SELECT * FROM token_usage_watermarks"),
                         [("codex:live", 6, 5, 4, 3, 2)])
        before = self.dump()
        self.run_import(mapping, "--only", "tokens")
        self.assertEqual(self.dump(), before)

    def test_codex_undo_seeds_from_kept_prefix(self):
        project = self.codex / "sessions/2025/11/24"
        original = project / f"rollout-2025-11-24T00-00-00-{PREFIX}.jsonl"
        context = codex_context(TOKEN_BUCKET + 1, "original")
        kept = codex_count(TOKEN_BUCKET + 10, (10, 4, 17, 3), (10, 4, 17, 3))
        header = codex_header(PREFIX)
        offset = write_jsonl(original, header, context, kept)
        write_jsonl(
            original, header, context, kept,
            codex_count(TOKEN_BUCKET + 20, (30, 10, 30, 5), (20, 6, 13, 2)),
            codex_count(TOKEN_BUCKET + 30, (40, 12, 39, 6), (10, 2, 9, 1)),
        )
        replacement = "00000000-0000-4000-8000-000000000002"
        write_jsonl(
            project / f"rollout-2025-11-24T00-00-01-{replacement}.jsonl",
            codex_base(replacement, PREFIX, 3, offset, TOKEN_BUCKET + 34),
            codex_context(TOKEN_BUCKET + 35, "replacement"),
            codex_count(TOKEN_BUCKET + 40, (10, 4, 17, 3), (10, 4, 17, 3)),
            codex_count(TOKEN_BUCKET + 50, (25, 6, 25, 4), (15, 2, 8, 1)),
        )
        # A second branch has no restored repeat to resync an incorrect seed.
        direct = "00000000-0000-4000-8000-000000000003"
        write_jsonl(
            project / f"rollout-2025-11-24T00-00-02-{direct}.jsonl",
            codex_base(direct, PREFIX, 3, offset, TOKEN_BUCKET + 54),
            codex_context(TOKEN_BUCKET + 55, "direct"),
            codex_count(TOKEN_BUCKET + 60, (20, 6, 23, 4), (10, 2, 6, 1)),
        )
        self.run_import({"tokens": self.token_mapping()[1:]}, "--only", "tokens")
        self.assertEqual(
            self.sql("SELECT * FROM token_usage_buckets ORDER BY model"),
            [
                ("openai-account", "direct", TOKEN_BUCKET, 1, 8, 2, 0, 6, 1),
                ("openai-account", "original", TOKEN_BUCKET, 1, 28, 12, 0, 39, 6),
                ("openai-account", "replacement", TOKEN_BUCKET, 1, 13, 2, 0, 8, 1),
            ],
        )

    def test_dry_run_counts_both_sources_and_reports_missing_prefix(self):
        self.write_claude_fixture()
        orphan = "00000000-0000-4000-8000-000000000002"
        write_jsonl(
            self.codex / f"sessions/rollout-2025-11-24T00-00-01-{orphan}.jsonl",
            codex_base(orphan, MISSING_PREFIX, 2, 350, TOKEN_BUCKET),
            codex_context(TOKEN_BUCKET + 1, "orphan"),
            codex_count(TOKEN_BUCKET + 10, (50, 12, 39, 6), (10, 2, 9, 1)),
        )
        with prometheus(self.anchor) as (url, _):
            mapping = {"tokens": self.token_mapping(), "plan": self.plan_mapping(url)}
            before = self.dump()
            output = self.run_import(mapping, "--dry-run")
            self.assertIn(MISSING_PREFIX, output)
            self.assertRegex(output, r"(?m)^[^\n]*openai-account[^\n]*orphan[^\n]*\b1\b")
            self.assertRegex(output, r"(?m)^[^\n]*anthropic-account[^\n]*claude-child[^\n]*\b1\b")
            self.assertRegex(output, r"(?m)^[^\n]*anthropic-account[^\n]*model_scoped:Fable[^\n]*\b1\b")
            self.assertEqual(self.dump(), before)
            self.run_import(mapping, "--only", "tokens")
            self.assertEqual(
                self.sql("SELECT * FROM token_usage_buckets WHERE account = 'openai-account'"),
                [("openai-account", "orphan", TOKEN_BUCKET, 1, 8, 2, 0, 9, 1)],
            )

    def test_dry_run_leaves_checkpointed_wal_database_directory_untouched(self):
        self.write_claude_fixture()
        self.assertEqual(self.sql("PRAGMA journal_mode = WAL"), [("wal",)])
        before = self.database_files()
        self.assertEqual(set(before), {self.db.name})
        output = self.run_import({"tokens": self.token_mapping()[:1]},
                                 "--dry-run", "--only", "tokens")
        self.assertIn("tokens anthropic-account claude-test: 3 buckets", output)
        self.assert_database_files_unchanged(before)

    def test_dry_run_reads_committed_wal_without_changing_database_files(self):
        self.write_claude_fixture()
        with closing(sqlite3.connect(self.db)) as writer:
            self.assertEqual(writer.execute("PRAGMA journal_mode = WAL").fetchone(), ("wal",))
            writer.execute("PRAGMA wal_autocheckpoint = 0")
            with writer:
                writer.execute(
                    "INSERT INTO token_usage_buckets VALUES "
                    "('anthropic-account', 'live', ?, 0, 99, 2, 3, 5, 1)",
                    (TOKEN_BUCKET + 300,),
                )
            # Capture the committed WAL before the last connection checkpoints it.
            before = self.database_files()
        self.assertEqual(set(before), {self.db.name, self.db.name + "-wal", self.db.name + "-shm"})
        for name, content in before.items():
            (self.db.parent / name).write_bytes(content)
        with closing(sqlite3.connect(self.db.as_uri() + "?immutable=1", uri=True)) as db:
            self.assertEqual(db.execute("SELECT * FROM token_usage_buckets").fetchall(), [])
        output = self.run_import({"tokens": self.token_mapping()[:1]},
                                 "--dry-run", "--only", "tokens")
        self.assertIn("tokens anthropic-account claude-test: 1 buckets", output)
        self.assert_database_files_unchanged(before)


if __name__ == "__main__":
    unittest.main()
