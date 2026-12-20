"""Snapshot a CyDo database and optionally scale its task metadata."""
import argparse
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sqlite3
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("source", type=Path)
parser.add_argument("destination", type=Path)
parser.add_argument("--tasks", type=int)
parser.add_argument("--transcript-focus", nargs="?", const="2000", metavar="EVENTS",
                    help="write a Claude transcript for a deep task (default: 2000; or huge)")
parser.add_argument("--fixture-home", type=Path, help="private server home for the transcript")
args = parser.parse_args()
if args.transcript_focus is not None:
    if args.fixture_home is None:
        parser.error("--transcript-focus requires --fixture-home")
    huge = args.transcript_focus == "huge"
    if not huge and (not args.transcript_focus.isdecimal() or int(args.transcript_focus) < 1):
        parser.error("--transcript-focus expects a positive event count or huge")
    events = 2000 if huge else int(args.transcript_focus)
if args.destination.exists():
    parser.error("destination must be a new file")
with sqlite3.connect(args.source.resolve().as_uri() + "?mode=ro", uri=True) as source:
    with sqlite3.connect(args.destination) as target:
        source.backup(target)
        changed = target.execute("""
            UPDATE tasks SET status = 'completed'
            WHERE status IN ('active', 'alive', 'waiting')
        """).rowcount
        # Empty native profiles cause CyDo to reconcile away cached import offers.
        # Scale the rows that will actually survive that reconciliation.
        if args.tasks is not None:
            target.execute("DELETE FROM tasks WHERE status = 'importable'")
        count, largest_id = target.execute("SELECT count(*), max(tid) FROM tasks").fetchone()
        if args.tasks is not None:
            if args.tasks < count:
                parser.error("--tasks must be at least the source row count")
            columns = [row[1] for row in target.execute("PRAGMA table_info(tasks)")]
            expressions = {
                name: f"CASE WHEN {name} > 0 THEN {name} + ? ELSE {name} END"
                for name in ("tid", "parent_tid", "creator_tid", "worktree_tid")
            }
            expressions["agent_session_id"] = (
                "CASE WHEN agent_session_id IS NOT NULL "
                "THEN printf('a0000000-0000-0000-0000-%012x', tid + ?) END"
            )
            select = ", ".join(expressions.get(name, name) for name in columns)
            remaining = args.tasks - count
            offset = largest_id
            while remaining:
                batch = min(remaining, count)
                target.execute(
                    f"INSERT INTO tasks ({', '.join(columns)}) SELECT {select} FROM tasks "
                    "WHERE tid <= ? ORDER BY tid LIMIT ?",
                    (offset,) * len(expressions) + (largest_id, batch),
                )
                offset += largest_id
                remaining -= batch
        if args.transcript_focus is not None:
            focus = target.execute("""
                SELECT child.tid, child.agent_session_id, child.project_path
                FROM tasks AS child
                JOIN tasks AS parent ON child.parent_tid = parent.tid
                WHERE parent.parent_tid > 0 AND child.status = 'completed'
                    AND child.agent_type = 'claude' AND child.archived = 0
                    AND child.agent_session_id IS NOT NULL AND child.agent_session_id != ''
                ORDER BY child.tid DESC LIMIT 1
            """).fetchone()
            if focus is None:
                parser.error("no completed deep Claude task with a session ID")
            tid, session_id, cwd = focus
            projects = args.fixture_home / ".claude" / "projects" / "-cydo-benchmark"
            projects.mkdir(parents=True, exist_ok=True)
            parent_uuid = None
            start = datetime(2026, 1, 1, tzinfo=timezone.utc)
            with (projects / f"{session_id}.jsonl").open("x", encoding="utf-8") as transcript:
                for index in range(events):
                    event_uuid = str(uuid.uuid4())
                    text = f"CyDo benchmark transcript message {index + 1}"
                    if huge:
                        text += " x" * 5000
                    timestamp = (start + timedelta(seconds=index)).isoformat(timespec="milliseconds")
                    row = {
                        "type": "user", "uuid": event_uuid, "parentUuid": parent_uuid,
                        "sessionId": session_id, "cwd": cwd,
                        "timestamp": timestamp.replace("+00:00", "Z"),
                        "message": {"role": "user", "content": [{"type": "text", "text": text}]},
                    }
                    print(json.dumps(row), file=transcript)
                    parent_uuid = event_uuid
            print(f"transcript_focus_tid={tid}")
        print(f"rows={target.execute('SELECT count(*) FROM tasks').fetchone()[0]} "
              f"startup_resume_statuses_reset={changed}")
