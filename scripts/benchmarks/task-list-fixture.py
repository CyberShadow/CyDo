"""Snapshot a CyDo database and optionally scale its task metadata."""
import argparse
from pathlib import Path
import sqlite3

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("source", type=Path)
parser.add_argument("destination", type=Path)
parser.add_argument("--tasks", type=int)
args = parser.parse_args()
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
        print(f"rows={target.execute('SELECT count(*) FROM tasks').fetchone()[0]} "
              f"startup_resume_statuses_reset={changed}")
