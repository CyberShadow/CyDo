import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { parseTestAgent, type AgentType } from "./agent";

export const defaultBackendDbPath = "/tmp/cydo-backend/data/cydo/cydo.db";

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
      `.timeout ${hangTimeout}`,
      "-json",
      dbPath,
      sql,
    ],
    { encoding: "utf8" },
  );
  return output === "" ? [] : JSON.parse(output);
}

function findTaskSession(tid: number, dbPath: string): {
  sessionId: string;
  projectPath: string;
  agentType: AgentType;
} | undefined {
  const [row] = queryLiveBackendDb<{
    agent_session_id: string | null;
    project_path: string;
    agent_type: string;
  }>(
    dbPath,
    `SELECT agent_session_id, project_path, agent_type FROM tasks WHERE tid = ${tid};`,
  );
  if (!row) throw new Error(`No task row found for tid ${tid}`);
  const {
    agent_session_id: sessionId,
    project_path: projectPath,
    agent_type: agentType,
  } = row;
  if (!projectPath || sessionId === "")
    throw new Error(
      `Incomplete task row for tid ${tid}: ${JSON.stringify(row)}`,
    );
  if (sessionId === null) return undefined;
  return { sessionId, projectPath, agentType: parseTestAgent(agentType) };
}

export function lookupTaskSession(tid: number, dbPath = defaultBackendDbPath) {
  const task = findTaskSession(tid, dbPath);
  if (!task) throw new Error(`Task ${tid} has no agent session ID yet`);
  return task;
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

function historyPathForSession({
  sessionId,
  projectPath,
  agentType,
}: ReturnType<typeof lookupTaskSession>): string | undefined {
  switch (agentType) {
    case "claude":
      return `/tmp/claude-test-home/projects/${projectPath.replace(/\//g, "-")}/${sessionId}.jsonl`;
    case "codex":
      return codexRolloutPath(sessionId, "/tmp/codex-test-home");
    case "copilot":
      return `/tmp/copilot-test-home/session-state/${sessionId}/events.jsonl`;
    case "pi": {
      const root = "/tmp/pi-test-home/sessions";
      return existsSync(root)
        ? (findFileRecursive(root, (candidate) =>
            candidate.endsWith(`_${sessionId}.jsonl`),
          ) ?? undefined)
        : undefined;
    }
  }
}

export function historyPathForTask(tid: number): string {
  const path = historyPathForSession(lookupTaskSession(tid));
  if (!path) throw new Error(`Could not find history file for task ${tid}`);
  return path;
}

function codexRolloutPath(sessionId: string, codexHome: string): string | undefined {
  const root = join(codexHome, "sessions");
  if (!statSync(root, { throwIfNoEntry: false })) return undefined;
  return findFileRecursive(
    root,
    (candidate) => candidate.endsWith(`${sessionId}.jsonl`),
  ) ?? undefined;
}

export function readHistoryFile(historyPath: string): string {
  if (!existsSync(historyPath))
    throw new Error(`History file does not exist: ${historyPath}`);
  return readFileSync(historyPath, "utf8");
}

/** Parse complete JSONL records, leaving an in-progress append for the next sample. */
function readHistoryRecordsIfPresent(path: string | undefined): any[] | undefined {
  if (path === undefined) return undefined;
  let raw: string;
  try {
    raw = readFileSync(path, "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined;
    throw error;
  }
  const lines = raw.split("\n");
  lines.pop();
  return lines.filter(Boolean).map((line) => JSON.parse(line));
}

export function historyRecordsIfPresent(tid: number): any[] | undefined {
  const task = findTaskSession(tid, defaultBackendDbPath);
  return task && readHistoryRecordsIfPresent(historyPathForSession(task));
}

export function codexRolloutRecordsIfPresent(
  tid: number,
  dbPath: string,
  codexHome: string,
): any[] | undefined {
  const task = findTaskSession(tid, dbPath);
  if (!task) return undefined;
  if (task.agentType !== "codex")
    throw new Error(`Task ${tid} is not a Codex task: ${task.agentType}`);
  return readHistoryRecordsIfPresent(codexRolloutPath(task.sessionId, codexHome));
}

export function codexRolloutRecords(
  tid: number,
  dbPath: string,
  codexHome: string,
): any[] {
  const records = codexRolloutRecordsIfPresent(tid, dbPath, codexHome);
  if (!records) throw new Error(`No Codex rollout found for task ${tid}`);
  return records;
}

export function piHistoryEntries(path: string): any[] {
  const records = readHistoryRecordsIfPresent(path);
  assert.ok(records, `Missing Pi history at ${path}`);
  const [header, ...entries] = records;
  assert.equal(header.type, "session");
  assert.equal(header.version, 3);
  const byId = new Map(entries.map((entry) => [entry.id, entry]));
  assert.equal(byId.size, entries.length);
  const ancestry = [];
  for (let id = entries.at(-1)?.id; id != null; ) {
    const entry = byId.get(id);
    assert.ok(entry, `Invalid Pi ancestry at ${id} in ${path}`);
    byId.delete(id);
    ancestry.push(entry);
    id = entry.parentId;
  }
  return ancestry.reverse();
}

export function expectPiProviderTools(
  request: { tools: { name: string }[] },
  expectedNames: string[],
): void {
  const names = request.tools.map(({ name }) => name);
  for (const name of expectedNames)
    assert.ok(
      names.includes(name),
      `Expected Pi tool ${name} in ${names.join(", ")}`,
    );
}
