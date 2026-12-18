import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { harnessTest } from "../lib/harness";
import { historyPathForTask, lookupTaskSession } from "../lib/history";

// Creates a virtual task through Claude's native subagent tool.
harnessTest(
  "viewing a finished Claude subagent keeps its activity time",
  {
    claudeProtocol: {
      expect: [
        "transcript_mirror",
        "journal/agent_metadata",
        "system/task_started",
        "system/task_notification",
      ],
    },
    only: ["claude"],
    because: "Creates a virtual task through Claude's native subagent tool.",
  },
  async ({ client, agentType, backend }) => {
    const owner = await client.createTask(
      agentType,
      'spawn task reply with "child complete"',
      "blank",
    );
    const child = await client.waitFor("finished Claude subagent", () =>
      [...client.tasks.values()].find(
        (task) =>
          task.tid !== null &&
          task.parentTid === owner &&
          task.resourceKind === "claude_subagent" &&
          !task.isProcessing,
      ),
    );
    const childTid = child.tid!;
    await client.waitForTurnIdle(owner);

    // Restart so the child's settled history is unloaded (HarnessClient
    // auto-subscribes to child tasks on live task_updated frames).
    client.disconnect();
    await backend.stop();
    await backend.start();
    await client.reconnect();

    const childLastActive = client.tasks.get(childTid)?.lastActive;
    const ownerLastActive = client.tasks.get(owner)?.lastActive;
    assert.ok(
      childLastActive !== undefined && childLastActive > 0,
      "subagent should have a recorded activity time",
    );
    assert.ok(
      ownerLastActive !== undefined && ownerLastActive > 0,
      "owner should have a recorded activity time",
    );

    await client.reloadHistory(childTid);
    await client.waitFor("child transcript rendered", () =>
      [...(client.tasks.get(childTid)?.blocks.values() ?? [])].some(
        (block) => block.type === "text" && block.text.includes("child complete"),
      ),
    );

    await client.reloadHistory(owner);
    assert.equal(
      client.tasks.get(childTid)?.lastActive,
      childLastActive,
      "viewing a finished subagent must not bump its activity time",
    );
    assert.equal(
      client.tasks.get(owner)?.lastActive,
      ownerLastActive,
      "viewing a finished subagent must not bump its owner's activity time",
    );
  },
);

// Resumes a real native Claude transcript outside CyDo to create a subagent
// first discovered during history replay.
harnessTest(
  "a subagent first discovered in history gets its transcript times",
  {
    only: ["claude"],
    because:
      "Resumes a real native Claude transcript outside CyDo to create a subagent first discovered during history replay.",
  },
  async ({ client, agentType, backend }) => {
    const owner = await client.createTask(
      agentType,
      'reply with "older task complete"',
      "blank",
    );
    await client.waitForTurnIdle(owner);

    const { sessionId, projectPath } = lookupTaskSession(owner);
    const ownerHistoryPath = historyPathForTask(owner);
    client.disconnect();
    await backend.stop();

    execFileSync(
      "claude",
      [
        "-p",
        'spawn task reply with "historical child complete"',
        "--output-format",
        "json",
        "--permission-mode",
        "acceptEdits",
        "--allowedTools",
        "Agent,Task",
        "--resume",
        sessionId,
      ],
      { cwd: projectPath },
    );

    await backend.start();
    await client.reconnect();

    const newer = await client.createTask(
      agentType,
      'reply with "newer task complete"',
      "blank",
    );
    await client.waitForTurnIdle(newer);

    const ownerLastActive = client.tasks.get(owner)?.lastActive;
    const newerLastActive = client.tasks.get(newer)?.lastActive;
    assert.ok(
      ownerLastActive !== undefined && ownerLastActive > 0,
      "owner should have a recorded activity time",
    );
    assert.ok(
      newerLastActive !== undefined && newerLastActive > 0,
      "newer task should have a recorded activity time",
    );

    await client.reloadHistory(owner);
    const child = await client.waitFor(
      "history-discovered Claude subagent",
      () =>
        [...client.tasks.values()].find(
          (task) =>
            task.tid !== null &&
            task.parentTid === owner &&
            task.resourceKind === "claude_subagent",
        ),
    );
    const childTid = child.tid!;
    const childCreatedAt = child.createdAt;
    const childLastActive = child.lastActive;

    assert.ok(
      childCreatedAt !== undefined && childCreatedAt > 0,
      "subagent should have createdAt > 0",
    );
    assert.ok(
      childLastActive !== undefined && childLastActive > 0,
      "subagent should have lastActive > 0",
    );
    assert.ok(
      childCreatedAt <= childLastActive,
      "subagent createdAt must not exceed lastActive",
    );
    assert.ok(
      childLastActive < newerLastActive,
      `subagent lastActive (${childLastActive}) must be earlier than newer task (${newerLastActive})`,
    );

    assert.ok(child.resourceId, "subagent must expose its resourceId");
    const subagentTranscript = join(
      ownerHistoryPath.replace(/\.jsonl$/, ""),
      "subagents",
      `agent-${child.resourceId}.jsonl`,
    );
    let lastWorkMs: number | undefined;
    for (const line of readFileSync(subagentTranscript, "utf8").split("\n")) {
      if (!line.trim()) continue;
      const row = JSON.parse(line) as { type?: unknown; timestamp?: unknown };
      if (
        (row.type === "user" || row.type === "assistant") &&
        typeof row.timestamp === "string"
      )
        lastWorkMs = Date.parse(row.timestamp);
    }
    assert.ok(
      lastWorkMs !== undefined,
      "subagent transcript should contain a timestamped work row",
    );
    assert.equal(
      childLastActive,
      lastWorkMs,
      "subagent lastActive must match the last work timestamp in its transcript",
    );
    assert.equal(
      client.tasks.get(owner)?.lastActive,
      ownerLastActive,
      "discovering a historical subagent must not change its owner's activity time",
    );

    client.disconnect();
    await backend.restart();
    await client.reconnect();

    assert.equal(
      client.tasks.get(childTid)?.lastActive,
      childLastActive,
      "subagent lastActive must survive a backend restart",
    );
    client.subscribeHistory(childTid);
    const restored = await client.waitForTaskDetails(childTid);
    assert.equal(
      restored.createdAt,
      childCreatedAt,
      "subagent createdAt must survive a backend restart",
    );
  },
);
