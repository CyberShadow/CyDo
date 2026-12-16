import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { parseTestAgent, type AgentType } from "./agent";

// CyDo passes --system-prompt-snapshot off when it appends a developer prompt.
export function enableClaudePromptSnapshots(): () => void {
  const dir = "/tmp/cydo-test-workspace/.cydo/defs/system_prompts";
  const master = join(dir, "master.md");
  mkdirSync(dir, { recursive: true });
  writeFileSync(master, "", { flag: "wx" });
  return () => rmSync(master);
}

export const defaultBackendDbPath = "/tmp/cydo-backend/data/cydo/cydo.db";

/**
 * Read a DB that a running backend may be writing. Rollback-journal commits
 * take PENDING and EXCLUSIVE locks, and the CLI defaults to no busy wait.
 * The timeout bounds the lock wait while execFileSync blocks the worker.
 */
export function queryLiveBackendDb<Row>(dbPath: string, sql: string): Row[] {
  const output = execFileSync(
    "sqlite3",
    ["-readonly", "-cmd", `.timeout ${hangTimeout}`, "-json", dbPath, sql],
    { encoding: "utf8" },
  );
  return output === "" ? [] : JSON.parse(output);
}

export function findTaskSession(
  tid: number,
  dbPath: string,
):
  | {
      sessionId: string;
      projectPath: string;
      agentType: AgentType;
    }
  | undefined {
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
    case "opencode":
      return undefined;
    case "agy": {
      const full = `/tmp/agy-test-home/brain/${sessionId}/.system_generated/logs/transcript_full.jsonl`;
      return existsSync(full)
        ? full
        : `/tmp/agy-test-home/brain/${sessionId}/.system_generated/logs/transcript.jsonl`;
    }
  }
}

export function historyPathForTask(tid: number): string {
  const path = historyPathForSession(lookupTaskSession(tid));
  if (!path) throw new Error(`Could not find history file for task ${tid}`);
  return path;
}

function codexRolloutPath(
  sessionId: string,
  codexHome: string,
): string | undefined {
  const root = join(codexHome, "sessions");
  if (!statSync(root, { throwIfNoEntry: false })) return undefined;
  return (
    findFileRecursive(root, (candidate) =>
      candidate.endsWith(`${sessionId}.jsonl`),
    ) ?? undefined
  );
}

export function readHistoryFile(historyPath: string): string {
  if (!existsSync(historyPath))
    throw new Error(`History file does not exist: ${historyPath}`);
  return readFileSync(historyPath, "utf8");
}

/** Parse complete JSONL records, leaving an in-progress append for the next sample. */
function readHistoryRecordsIfPresent(
  path: string | undefined,
): any[] | undefined {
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

export function opencodeAssistantRecords(tid: number) {
  const task = findTaskSession(tid, defaultBackendDbPath);
  if (!task) return undefined;
  assert.equal(task.agentType, "opencode");
  assert.match(task.sessionId, /^ses_[a-zA-Z0-9]+$/);
  const data = process.env.XDG_DATA_HOME;
  assert.ok(data, "The OpenCode cell must configure XDG_DATA_HOME");
  const db = join(data, "opencode", "opencode.db");
  if (!existsSync(db)) return undefined;
  const rows = queryLiveBackendDb<{ finish: string | null; content: string }>(
    db,
    `SELECT json_extract(message.data, '$.finish') AS finish,
      (SELECT json_group_array(json(part.data) ORDER BY part.ordinal)
        FROM session_part part WHERE part.message_id = message.id) AS content
      FROM session_message message
      WHERE message.session_id = '${task.sessionId}' AND message.type = 'assistant'
      ORDER BY message.seq;`,
  );
  return rows.map(({ finish, content }) => ({
    finish,
    content: JSON.parse(content) as Array<{ type: string; text?: string }>,
  }));
}

export function historyRecordsIfPresent(tid: number): any[] | undefined {
  const task = findTaskSession(tid, defaultBackendDbPath);
  return task && readHistoryRecordsIfPresent(historyPathForSession(task));
}

export function claudeHasEnqueued(tid: number, ...prompts: string[]) {
  const rows = historyRecordsIfPresent(tid);
  return prompts.every((prompt) =>
    rows?.some(
      (row) =>
        row.type === "queue-operation" &&
        row.operation === "enqueue" &&
        row.content === prompt,
    ),
  );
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
  return readHistoryRecordsIfPresent(
    codexRolloutPath(task.sessionId, codexHome),
  );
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

export function assertPiContinuationHistory(
  path: string,
  tool: "SwitchMode" | "Handoff",
) {
  const entries = piHistoryEntries(path);
  const calls = entries
    .filter(
      (entry) => entry.type === "message" && entry.message.role === "assistant",
    )
    .flatMap((entry) => entry.message.content)
    .filter(
      (block) =>
        block.type === "toolCall" && block.name === `mcp__cydo__${tool}`,
    );
  assert.equal(calls.length, 1, `Expected one native Pi ${tool} call`);
  const [{ id: toolCallId }] = calls;
  assert.ok(toolCallId, `Pi ${tool} call has a native ID`);

  const resultIndex = entries.findIndex(
    (entry) =>
      entry.type === "message" &&
      entry.message.role === "toolResult" &&
      entry.message.toolCallId === toolCallId,
  );
  assert.ok(resultIndex >= 0, `Pi keeps the interrupted ${tool} result`);
  const result = entries[resultIndex].message;
  assert.equal(result.isError, true, `Pi ${tool} abort is an error result`);
  assert.equal(result.content.length, 1);
  const [abort] = result.content;
  assert.equal(abort.type, "text");
  assert.match(abort.text, /^(The|This) operation was aborted$/);

  const acceptance = `Your \`${tool}\` call was reported to you as aborted, but it was accepted and took effect.`;
  const corrected = entries
    .slice(resultIndex + 1)
    .some(
      (entry) =>
        entry.type === "custom_message" &&
        entry.customType === "cydo" &&
        typeof entry.content === "string" &&
        entry.content.startsWith(acceptance),
    );
  assert.equal(corrected, tool === "SwitchMode", `Pi ${tool} correction`);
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
