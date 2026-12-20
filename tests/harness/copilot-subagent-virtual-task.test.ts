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
          task.resourceKind === "copilot_subagent"
      )
  );
  assert.ok(child.tid);
  return child.tid;
}

async function responseGate(name: string, method: "GET" | "POST") {
  const response = await fetch(
    new URL(`/response-gate/${name}`, process.env.HTTPS_PROXY!),
    { method, signal: AbortSignal.timeout(30_000) }
  );
  assert.equal(response.status, 204);
}

function expectPrompt(client: HarnessClient, tid: number, prompt: string) {
  return expect(
    taskView(client, tid).locator(".user-message", { hasText: prompt })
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
        () => client.tasks.get(child)?.isProcessing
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
      ownerView.locator(".user-message", { hasText: ownerPrompt })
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
  }
);

async function expectSendRefused(client: HarnessClient, tid: number) {
  const task = client.tasks.get(tid);
  assert.ok(task);
  const correlation_id = crypto.randomUUID();
  client.send({
    type: "seal_draft",
    tid,
    base_rev: task.draftRev,
    item_id: crypto.randomUUID(),
    text: 'reply with "refused-child-send"',
    image_ids: [],
    composer: "",
    correlation_id,
  });
  const result = await client.waitFor("child send refusal", () =>
    client.frames.find(
      (frame) =>
        "type" in frame &&
        frame.type === "task_write_result" &&
        frame.tid === tid &&
        frame.correlation_id === correlation_id
    )
  );
  assert.ok("type" in result && result.type === "task_write_result");
  assert.equal(result.error, "This task does not support seal_draft");
}

// Running Copilot subagents can be cancelled from their virtual tasks.
for (const mode of ["sync", "background"]) {
  // Copilot exposes the same interrupt for both native execution modes.
  harnessTest(
    `interrupts a running ${mode} subagent`,
    copilotOnly,
    async ({ client, agentType }) => {
      const gate = `subagent-interrupt-${mode}`;
      const owner = await client.createTask(
        agentType,
        `copilot subagent ${mode} explore: reply with "held-child" copilot-response-gate=${gate}`,
        "blank"
      );
      await responseGate(gate, "GET");
      try {
        const child = await subagentTask(client, owner);
        await client.waitFor("running child is interruptible", () => {
          const task = client.tasks.get(child);
          return task?.isProcessing && task.capabilities?.interrupt;
        });
        client.interrupt(child);
        await client.waitForTurnIdle(
          child,
          (task) =>
            task.capabilities?.interrupt === false &&
            task.capabilities.send === false
        );
        await client.waitFor("interrupted subagent result", () =>
          client.frames.some(
            (frame) =>
              "event" in frame &&
              frame.tid === child &&
              frame.event.type === "turn/result" &&
              frame.event.end_reason === "interrupted",
          ),
        );
        const history = await client.reloadHistory(child);
        const result = history.messages
          .filter((row) => row.type === "result")
          .at(-1);
        assert.equal(result?.resultData?.endReason, "interrupted");
      } finally {
        await responseGate(gate, "POST");
      }
      await expectReply(client, owner, "spawn child done");
      await client.waitForTurnIdle(owner, (task) => task.alive);
    }
  );
}

// An idle Copilot background subagent can be ended without ending the owner.
harnessTest(
  "ends an idle background subagent",
  copilotOnly,
  async ({ client, agentType }) => {
    const owner = await client.createTask(
      agentType,
      'copilot subagent background explore: reply with "idle-child-ok"',
      "blank"
    );
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "idle-child-ok");
    await client.waitForTurnIdle(
      child,
      (task) =>
        task.capabilities?.stop === true &&
        task.capabilities.interrupt === false
    );
    await expect(
      taskView(client, child).locator(".btn-banner-end")
    ).toBeVisible();
    client.closeStdin(child);
    await client.waitForTurnIdle(
      child,
      (task) =>
        task.capabilities?.stop === false && task.capabilities.send === false
    );
    await expectSendRefused(client, child);
    await expectReply(client, owner, "spawn child done");
    await client.waitForTurnIdle(owner, (task) => task.alive);
  }
);
