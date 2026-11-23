import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { type AgentType } from "./agent";

export const defaultBackendDbPath = "/tmp/cydo-backend/data/cydo/cydo.db";

// Allow for commits stretched by host load. The bound detects a stuck lock.
const liveBackendDbBusyTimeoutMs = 60_000;

/**
 * Read a DB that a running backend may be writing. Rollback-journal commits
 * take PENDING and EXCLUSIVE locks, and the CLI defaults to no busy wait.
 * The timeout bounds the lock wait while execFileSync blocks the worker.
 */
export function queryLiveBackendDb<Row>(dbPath: string, sql: string): Row[] {
  const output = execFileSync(
    "sqlite3",
    [
      "-readonly",
      "-cmd",
      `.timeout ${liveBackendDbBusyTimeoutMs}`,
      "-json",
      dbPath,
      sql,
    ],
    { encoding: "utf8" },
  );
  return output === "" ? [] : JSON.parse(output);
}

export function lookupTaskSession(tid: number): {
  sessionId: string;
  projectPath: string;
  agentType: AgentType;
} {
  const [row] = queryLiveBackendDb<{
    agent_session_id: string | null;
    project_path: string;
    agent_type: string;
  }>(
    defaultBackendDbPath,
    `SELECT agent_session_id, project_path, agent_type FROM tasks WHERE tid = ${tid};`,
  );
  if (!row) throw new Error(`No task row found for tid ${tid}`);
  const {
    agent_session_id: sessionId,
    project_path: projectPath,
    agent_type: agentType,
  } = row;
  if (
    agentType !== "claude" &&
    agentType !== "codex" &&
    agentType !== "copilot"
  )
    throw new Error(`Unexpected agent type ${agentType} for tid ${tid}`);
  if (sessionId === null)
    throw new Error(`Task ${tid} (${agentType}) has no agent session ID yet`);
  if (!sessionId || !projectPath)
    throw new Error(`Incomplete task row for tid ${tid}: ${JSON.stringify(row)}`);
  return { sessionId, projectPath, agentType };
}

export function findFileRecursive(
  root: string,
  predicate: (path: string) => boolean,
): string | null {
  for (const entry of readdirSync(root)) {
    const fullPath = join(root, entry);
    const stat = statSync(fullPath);
    if (stat.isDirectory()) {
      const nested = findFileRecursive(fullPath, predicate);
      if (nested) return nested;
      continue;
    }
    if (predicate(fullPath)) return fullPath;
  }
  return null;
}

export function historyPathForTask(tid: number): string {
  const { sessionId, projectPath, agentType } = lookupTaskSession(tid);
  switch (agentType) {
    case "claude":
      return `/tmp/claude-test-home/projects/${projectPath.replace(/\//g, "-")}/${sessionId}.jsonl`;
    case "codex": {
      const path = findFileRecursive(
        "/tmp/codex-test-home/sessions",
        (candidate) =>
          candidate.endsWith(".jsonl") &&
          candidate.endsWith(`${sessionId}.jsonl`),
      );
      if (!path)
        throw new Error(`Could not find Codex history file for ${sessionId}`);
      return path;
    }
    case "copilot":
      return `/tmp/copilot-test-home/session-state/${sessionId}/events.jsonl`;
  }
}

export function readHistoryFile(historyPath: string): string {
  if (!existsSync(historyPath))
    throw new Error(`History file does not exist: ${historyPath}`);
  return readFileSync(historyPath, "utf8");
}

/** Read and parse every record from the Codex rollout JSONL for the given task. */
export function codexRolloutRecords(tid: number): any[] {
  const task = lookupTaskSession(tid);
  if (task.agentType !== "codex")
    throw new Error(`Task ${tid} is not a Codex task: ${task.agentType}`);
  const raw = readHistoryFile(historyPathForTask(tid));
  const lines = raw.split("\n");
  // Codex may be mid-append; a file not ending in a newline has a torn final
  // line that would fail JSON.parse, so drop it rather than parse garbage.
  if (!raw.endsWith("\n")) lines.pop();
  return lines
    .filter((line) => line.length > 0)
    .map((line) => JSON.parse(line));
}
