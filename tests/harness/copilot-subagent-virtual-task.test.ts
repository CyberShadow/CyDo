import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { readBackendLog } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";

const copilotOnly = {
  only: ["copilot"] as ["copilot"],
  because: "Drives native Copilot subagents through their virtual tasks",
};

async function subagentTask(client: HarnessClient, parentTid: number) {
  const child = await client.waitForOne(
    `Copilot subagent of task ${parentTid}`,
    () =>
      [...client.tasks.values()].filter(
        (task) =>
          task.parentTid === parentTid &&
          task.resourceKind === "copilot_subagent",
      ),
  );
  assert.ok(child.tid);
  return child.tid;
}

async function responseGate(name: string, method: "GET" | "POST") {
  const response = await fetch(
    new URL(`/response-gate/${name}`, process.env.HTTPS_PROXY!),
    { method, signal: AbortSignal.timeout(30_000) },
  );
  assert.equal(response.status, 204);
}

function expectPrompt(client: HarnessClient, tid: number, prompt: string) {
  return expect(
    taskView(client, tid).locator(".user-message", { hasText: prompt }),
  ).toBeVisible();
}

function expectReply(client: HarnessClient, tid: number, reply: string) {
  return expect(assistantText(taskView(client, tid), reply)).toBeVisible();
}

const syncSpawnLog = "/tmp/cydo-copilot-sync-spawn-backend.log";

type CopilotSessionEvent = {
  sessionId: string;
  event: { type: string; agentId?: string; data: { content?: string } };
};

function readCopilotSessionEvents(): CopilotSessionEvent[] {
  const prefix = " [copilot] < ";
  return readBackendLog(syncSpawnLog)
    .split("\n")
    .filter((line) => line.includes(prefix))
    .map((line) => JSON.parse(line.slice(line.indexOf(prefix) + prefix.length)))
    .filter((rpc) => rpc.method === "session.event")
    .map((rpc) => rpc.params);
}

// Copilot exposes a synchronous native subagent as a live virtual task.
harnessTest(
  "spawns a sync subagent",
  {
    ...copilotOnly,
    backendLogPath: syncSpawnLog,
    cydoConfig: `default_agent: copilot
log_level: trace
native_titles: false
suggestions: false
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType }) => {
    const gate = "subagent-sync";
    const reply = "sync-child-ok";
    const prompt = `reply with "${reply}" copilot-response-gate=${gate}`;
    const ownerPrompt = `copilot subagent sync explore: ${prompt}`;
    const owner = await client.createTask(agentType, ownerPrompt, "blank");
    await responseGate(gate, "GET");
    let child: number;
    try {
      child = await subagentTask(client, owner);
      await client.waitFor(
        "sync child is running",
        () => client.tasks.get(child)?.isProcessing,
      );
      await expectPrompt(client, child, prompt);
    } finally {
      await responseGate(gate, "POST");
    }

    await expectReply(client, child, reply);
    await expectReply(client, owner, "spawn child done");
    await client.waitForTurnIdle(owner);
    const ownerView = taskView(client, owner);
    await expect(
      ownerView.locator(".user-message", { hasText: ownerPrompt }),
    ).toHaveCount(1);
    const nested = ownerView.locator(".tool-call .sub-agent-messages");
    await expect(ownerView.locator(".user-message")).toHaveCount(1);
    await expect(nested).toContainText(reply);

    // The title request quotes the spawn prompt in a separate Copilot session.
    const events = await client.waitFor("Copilot title session idle", () => {
      const events = readCopilotSessionEvents();
      const titleSession = events.find(
        ({ event }) =>
          event.type === "user.message" &&
          !event.agentId &&
          event.data.content?.startsWith("Generate a concise title") &&
          event.data.content.includes(ownerPrompt),
      )?.sessionId;
      return (
        titleSession !== undefined &&
        events.some(
          ({ sessionId, event }) =>
            sessionId === titleSession && event.type === "session.idle",
        ) &&
        events
      );
    });
    const launches = events.filter(
      ({ event }) => event.type === "subagent.started",
    );
    assert.equal(
      launches.length,
      1,
      "native launches across all Copilot sessions",
    );
    const { sessionId: ownerSession, event: launch } = launches[0]!;
    assert.ok(launch.agentId, "native launch has an agent ID");
    assert.deepEqual(
      events
        .filter(
          ({ sessionId, event }) =>
            sessionId === ownerSession &&
            event.agentId === launch.agentId &&
            event.type === "user.message",
        )
        .map(({ event }) => event.data.content),
      [prompt],
      "native child receives exactly the written prompt",
    );

    await endTask(client, owner);
    await client.waitForTurnIdle(owner, (task) => !task.alive);
    await client.reloadHistory(child);
    assert.equal(await subagentTask(client, owner), child);
    await expectPrompt(client, child, prompt);
    await expectReply(client, child, reply);
  },
);
