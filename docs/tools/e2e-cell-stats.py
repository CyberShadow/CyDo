#!/usr/bin/env python3
"""
Aggregate per-cell CPU usage of normal e2e check derivations.

Every e2e cell (see mkIntegrationTest in flake.nix) prints one line
  CYDO_CELL_STATS user=<s> sys=<s> wall=<s> maxrss_kb=<n>
so each `nix flake check` leaves it in /nix/var/log/nix/drvs. This script scans
those build logs and ranks specs and agents by CPU time (user+sys; wall time is
unreliable on a loaded machine).

Usage:
  ./docs/tools/e2e-cell-stats.py                          # last 24h
  ./docs/tools/e2e-cell-stats.py --since 2026-11-20 --until "2026-11-21 12:00"
  ./docs/tools/e2e-cell-stats.py --since 6h --top 30      # relative: Ns/Nm/Nh/Nd

Only normal check logs are counted. Opt-in e2eProfile builds use a distinct
derivation name. If a check was built several times, its latest log is used.
"""

import argparse
import glob
import os
import re
import sys
from collections import defaultdict
from datetime import datetime, timedelta

LOG_GLOB = "/nix/var/log/nix/drvs/*/*-cydo-integration-*"
TAIL_BYTES = 64 * 1024  # the stats line is printed right before the build ends

AGENTS = {"claude", "codex", "copilot", "pi", "opencode"}
KIND_AGENTS = {
    "harness-ui": AGENTS,
    "ui": AGENTS,
    "failure": {"failure"},
}
NAME_RE = re.compile(
    r"-cydo-integration-(harness-ui|ui|failure)-([^-]+)-(.+)-L(\d+)-[^-]+\.drv$"
)
STATS_RE = re.compile(
    rb"CYDO_CELL_STATS user=([\d.]+) sys=([\d.]+) wall=([\d.]+) maxrss_kb=(\d+)"
)


def parse_time(text):
    m = re.fullmatch(r"(\d+)([smhd])", text)
    if m:
        unit = {"s": "seconds", "m": "minutes", "h": "hours", "d": "days"}[m[2]]
        return (datetime.now() - timedelta(**{unit: int(m[1])})).timestamp()
    return datetime.fromisoformat(text).timestamp()


def read_tail(path):
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        f.seek(max(0, f.tell() - TAIL_BYTES))
        return f.read()


def collect(since, until):
    """Return {(kind, agent, spec, line): (mtime, cpu, wall, rss_kb)}."""
    cells = {}
    for path in glob.iglob(LOG_GLOB):
        m = NAME_RE.search(path)
        if not m or m[2] not in KIND_AGENTS[m[1]]:
            continue
        mtime = os.stat(path).st_mtime
        if not since <= mtime <= until:
            continue
        name = (m[1], m[2], m[3], int(m[4]))
        if name in cells and cells[name][0] >= mtime:
            continue
        stats = STATS_RE.findall(read_tail(path))
        if not stats:
            continue  # built before the stats line existed, or killed early
        user, sys_, wall, rss = stats[-1]
        cells[name] = (mtime, float(user) + float(sys_), float(wall), int(rss))
    return cells


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--since", default="24h", help="ISO date/time or relative (e.g. 6h, 2d); default 24h")
    ap.add_argument("--until", default=None, help="ISO date/time or relative; default now")
    ap.add_argument("--top", type=int, default=20, help="rows in the top-N tables (default 20)")
    args = ap.parse_args()

    since = parse_time(args.since)
    until = parse_time(args.until) if args.until else datetime.now().timestamp()
    cells = collect(since, until)
    if not cells:
        sys.exit("no cells with CYDO_CELL_STATS found in the window")

    fmt = lambda t: datetime.fromtimestamp(t).strftime("%Y-%m-%d %H:%M")
    total = sum(c[1] for c in cells.values())
    print(f"Window: {fmt(since)} .. {fmt(until)}")
    print(f"Total: {len(cells)} cells, {total / 3600:.2f} CPU hours\n")

    agents = sorted({k[1] for k in cells})
    by_kind_agent = defaultdict(list)
    by_spec = defaultdict(lambda: defaultdict(float))
    spec_cells = defaultdict(int)
    for (kind, agent, spec, _), (_, cpu, _, _) in cells.items():
        by_kind_agent[kind, agent].append(cpu)
        by_spec[kind, spec][agent] += cpu
        spec_cells[kind, spec] += 1

    print("Per kind and agent:")
    print(f"  {'kind':<12} {'agent':<10} {'cells':>6} {'cpu-h':>8} {'mean cpu-s':>11}")
    for (kind, agent), v in sorted(by_kind_agent.items()):
        print(f"  {kind:<12} {agent:<10} {len(v):>6} {sum(v) / 3600:>8.2f} {sum(v) / len(v):>11.1f}")

    print(f"\nTop {args.top} specs by total CPU (cpu-s):")
    print(f"  {'spec':<44} {'cells':>5} {'total':>8} " + " ".join(f"{p:>8}" for p in agents))
    ranked = sorted(by_spec.items(), key=lambda kv: -sum(kv[1].values()))
    for (kind, spec), per in ranked[: args.top]:
        print(f"  {f'{kind}/{spec}':<44} {spec_cells[kind, spec]:>5} {sum(per.values()):>8.0f} "
              + " ".join(f"{per.get(p, 0):>8.0f}" for p in agents))

    print(f"\nTop {args.top} cells by CPU:")
    print(f"  {'cell':<60} {'cpu-s':>7} {'wall-s':>7} {'rss-MB':>7}")
    for (kind, agent, spec, line), (_, cpu, wall, rss) in sorted(cells.items(), key=lambda kv: -kv[1][1])[: args.top]:
        print(f"  {f'{kind}/{agent}/{spec}:L{line}':<60} {cpu:>7.1f} {wall:>7.1f} {rss / 1024:>7.0f}")


if __name__ == "__main__":
    main()
