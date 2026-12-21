"""Trim rollouts from verifier 71137 and spike 71156 (Codex 0.171.0 and 0.144.1).

Usage: python trim.py INPUT_HOME OUTPUT_HOME
"""
from bisect import bisect_left
from functools import cache
import json
from pathlib import Path
import sys

META = ("id", "forked_from_id", "history_mode", "history_base", "cli_version", "timestamp")
EVENT = {
    "task_started": ("turn_id",),
    "task_complete": ("turn_id",),
    "thread_settings_applied": ("thread_id",),
    "token_count": ("info",),
}


def project(row):
    payload = row["payload"]
    match row["type"]:
        case "session_meta":
            keys = META
        case "turn_context":
            keys = ("turn_id", "model")
        case "event_msg":
            tag = payload["type"]
            if tag not in EVENT:
                return None
            keys = ("type", *EVENT[tag])
        case _:
            return None
    return {**row, "payload": {key: payload[key] for key in keys if key in payload}}


def trim(source, target):
    paths = sorted(path for directory in ("sessions", "archived_sessions")
                   for path in (source / directory).rglob("rollout-*.jsonl"))
    prefixes = {path.stem[-36:]: path for path in paths}

    @cache
    def render(path):
        original_starts, trimmed_starts, encoded = [], [], bytearray()
        with path.open("rb") as stream:
            while line := stream.readline():
                original_start = stream.tell() - len(line)
                row = project(json.loads(line))
                if row is None:
                    continue
                base = row["payload"].get("history_base")
                if base and base["thread_id"] in prefixes:
                    old_starts, new_starts, _ = render(prefixes[base["thread_id"]])
                    offset = base["end_byte_offset"]
                    base["end_byte_offset"] = new_starts[bisect_left(old_starts, offset)]
                    print(path.name, base["thread_id"], offset, "->", base["end_byte_offset"])
                original_starts.append(original_start)
                trimmed_starts.append(len(encoded))
                encoded.extend((json.dumps(row, separators=(",", ":"), ensure_ascii=False) + "\n").encode())
        trimmed_starts.append(len(encoded))
        return original_starts, trimmed_starts, encoded

    for path in paths:
        destination = target / path.relative_to(source)
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(render(path)[2])
        print(len(render(path)[2]), destination.relative_to(target))


if __name__ == "__main__":
    trim(*(Path(arg) for arg in sys.argv[1:]))
