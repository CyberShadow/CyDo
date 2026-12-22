import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { readCopilotProxyLog } from "../../web/src/test-support/appendLogs";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { readBackendLog } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import { historyRecordsIfPresent } from "../lib/history";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";

const copilotOnly = {
  only: ["copilot"] as ["copilot"],
  because: "Drives native Copilot subagents through their virtual tasks",
};

// Copilot advertises its native task tool in the model request captured by the proxy.
harnessTest(
  "advertises the Copilot task tool only when the task type allows native subagents",
  {
    only: ["copilot"],
    because: "Checks Copilot's native task tool in its chat completions request",
  },
  async ({ client, agentType }) => {
    for (const [entryPoint, allowed] of [
      ["direct", false],
      ["blank", true],
    ] as const) {
      const marker = `copilot-native-tools-${entryPoint}`;
      const tid = await client.createTask(
        agentType,
        `Please reply with "${marker}"`,
        entryPoint,
      );
      await expectReply(client, tid, marker);
      await client.waitForTurnIdle(tid);

      const request = readCopilotProxyLog()
        .join("\n")
        .split("chat completions model: ")
        .find((entry) =>
          entry
            .split("\n")
            .some(
              (line) =>
                line.includes("chat completions userText=") &&
                line.includes(marker),
            ),
        );
      assert.ok(request, `Missing Copilot model request for ${entryPoint}`);
      const tools = /chat completions tools: \[(.*)\]/.exec(request)?.[1];
      assert.ok(tools, `Missing advertised tools for ${entryPoint}`);
      assert.equal(tools.split(", ").includes("task"), allowed, entryPoint);
    }
  },
);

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

async function expectPrompt(client: HarnessClient, tid: number, prompt: string) {
  return expect(
    (await taskView(client, tid)).locator(".user-message", { hasText: prompt }),
  ).toBeVisible();
}

async function expectReply(client: HarnessClient, tid: number, reply: string) {
  return expect(assistantText(await taskView(client, tid), reply)).toBeVisible();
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
    const ownerView = await taskView(client, owner);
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
        frame.correlation_id === correlation_id,
    ),
  );
  assert.ok("type" in result && result.type === "task_write_result");
  assert.equal(typeof task.actionRefusals?.send, "string");
  assert.equal(result.error, task.actionRefusals?.send);
}

for (const mode of ["sync", "background"]) {
  // Both native Copilot execution modes can accept a steer before Interrupt.
  harnessTest(
    `interrupts a running ${mode} subagent`,
    copilotOnly,
    async ({ client, agentType }) => {
      const gate = `subagent-interrupt-${mode}`;
      const owner = await client.createTask(
        agentType,
        `copilot subagent ${mode} explore: reply with "held-child" copilot-response-gate=${gate}`,
        "blank",
      );
      await responseGate(gate, "GET");
      try {
        const child = await subagentTask(client, owner);
        await client.waitFor(
          "running child accepts input and Interrupt",
          () => {
            const task = client.tasks.get(child);
            return (
              task?.isProcessing &&
              task.actionRefusals?.send === null &&
              task.actionRefusals.interrupt === null
            );
          },
        );
        if (mode === "background") {
          await expect(
            (await taskView(client, owner)).locator(".btn-background", {
              hasText: "Background",
            }),
          ).toHaveCount(0);
        }
        const prompt = 'reply with "queued-before-interrupt"';
        const view = await taskView(client, child);
        const pending = view.locator(".user-message.pending", {
          hasText: prompt,
        });
        const promptRows = view.locator(".user-message", { hasText: prompt });
        const cursor = client.frames.length;
        const correlation = client.sendMessage(child, prompt);
        await client.waitFor("native steer accepted", () =>
          client.frames
            .slice(cursor)
            .some(
              (frame) =>
                "type" in frame &&
                frame.type === "draft_updated" &&
                frame.tid === child &&
                frame.op === "sent",
            ),
        );
        await expect(pending).toHaveCount(1);
        assert.deepEqual(childEchoes(client, child, prompt), []);

        client.interrupt(child);
        await client.waitForTurnIdle(
          child,
          (task) =>
            typeof task.actionRefusals?.interrupt === "string" &&
            typeof task.actionRefusals.send === "string",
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
        await expectReply(client, owner, "spawn child done");
        await client.waitForTurnIdle(owner, (task) => task.alive);

        const outcomes = client.frames
          .slice(cursor)
          .flatMap((frame) =>
            "event" in frame &&
            frame.tid === child &&
            frame.event.type === "user_message/consumed" &&
            frame.event.correlation_id === correlation
              ? [frame.event.consumed_as]
              : [],
          );
        assert.deepEqual(outcomes, ["cancelled"], "accepted steer settlement");
        await expect(promptRows).toHaveCount(0);

        const history = await client.reloadHistory(child);
        await expect(promptRows).toHaveCount(0);
        assert.equal(client.tasks.get(owner)?.alive, true);
        const result = history.messages
          .filter((row) => row.type === "result")
          .at(-1);
        assert.equal(result?.resultData?.endReason, "interrupted");
      } finally {
        await responseGate(gate, "POST");
      }
    },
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
      "blank",
    );
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "idle-child-ok");
    await client.waitForTurnIdle(
      child,
      (task) =>
        task.actionRefusals?.stop === null &&
        typeof task.actionRefusals?.interrupt === "string",
    );
    await expect(
      (await taskView(client, child)).locator(".btn-banner-end"),
    ).toBeVisible();
    client.closeStdin(child);
    await client.waitForTurnIdle(
      child,
      (task) =>
        typeof task.actionRefusals?.stop === "string" &&
        typeof task.actionRefusals.send === "string",
    );
    await expectSendRefused(client, child);
    await expectReply(client, owner, "spawn child done");
    await client.waitForTurnIdle(owner, (task) => task.alive);
  },
);

function waitForChildInput(client: HarnessClient, tid: number) {
  return client.waitForTurnIdle(
    tid,
    (task) => task.actionRefusals?.send === null,
  );
}

function childEchoes(client: HarnessClient, tid: number, prompt: string) {
  return client.frames.flatMap((frame) =>
    "event" in frame &&
    frame.tid === tid &&
    frame.event.type === "item/started" &&
    frame.event.item_type === "user_message" &&
    (frame.event.text === prompt ||
      frame.event.content?.some(
        (block) => block.type === "text" && block.text === prompt,
      ))
      ? [frame.event]
      : [],
  );
}

async function expectChildEcho(
  client: HarnessClient,
  tid: number,
  prompt: string,
  correlation: string,
) {
  const echo = await client.waitForOne("child prompt echo", () =>
    childEchoes(client, tid, prompt),
  );
  assert.equal(echo.correlation_id, correlation);
}

async function expectOwnerNotification(
  client: HarnessClient,
  owner: number,
  cursor: number,
) {
  await client.waitFor("owner completes its notification turn", () => {
    const events = client.frames
      .slice(cursor)
      .flatMap((frame) =>
        "event" in frame && frame.tid === owner ? [frame.event] : [],
      );
    const notification = events.findIndex(
      (event) =>
        event.type === "item/started" &&
        event.item_type === "user_message" &&
        event.is_meta &&
        event.content?.some(
          (block) =>
            block.type === "text" &&
            block.text?.includes("has finished processing and is now idle"),
        ),
    );
    return (
      notification >= 0 &&
      events
        .slice(notification + 1)
        .some((event) => event.type === "turn/result" && !event.is_error)
    );
  });
  await client.waitForTurnIdle(owner, (task) => task.alive);
}

// Copilot wakes the owner with a notification after a background child follow-up.
harnessTest(
  "sends a follow-up to an idle background subagent",
  copilotOnly,
  async ({ client, agentType }) => {
    const gate = "subagent-background-followup";
    const owner = await client.createTask(
      agentType,
      `copilot subagent background explore: reply with "background-child-ok" copilot-response-gate=${gate}`,
      "blank",
    );
    await responseGate(gate, "GET");
    try {
      await expectReply(client, owner, "spawn child done");
    } finally {
      await responseGate(gate, "POST");
    }
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "background-child-ok");
    await waitForChildInput(client, child);
    await client.waitForTurnIdle(owner);

    const prompt = '  reply with "followup-ok"  \n';
    const cursor = client.frames.length;
    const correlation = client.sendMessage(child, prompt);
    await expectReply(client, child, "followup-ok");
    await waitForChildInput(client, child);
    await expectOwnerNotification(client, owner, cursor);

    const events = client.frames
      .slice(cursor)
      .flatMap((frame) =>
        "event" in frame && frame.tid === child ? [frame.event] : [],
      );
    assert.ok(
      !events.some(
        (event) =>
          event.type === "user_message/consumed" &&
          event.correlation_id === correlation &&
          event.consumed_as === "cancelled",
      ),
    );
    const row = client.tasks
      .get(child)!
      .messages.find(
        (message) =>
          message.type === "user" && message.correlationId === correlation,
      );
    assert.ok(row);
    assert.ok(!row.pending);
    assert.equal(canonicalUserTextFromDisplayMessage(row), prompt);
  },
);

// Copilot accepts a running subagent steer and echoes it at the next boundary.
harnessTest(
  "steers a running subagent at its next turn boundary",
  copilotOnly,
  async ({ client, agentType }) => {
    const gate = "subagent-steer";
    const initialPrompt = `reply with "before-steer" copilot-response-gate=${gate}`;
    const owner = await client.createTask(
      agentType,
      `copilot subagent sync explore: ${initialPrompt}`,
      "blank",
    );
    const prompt = 'reply with "after-steer"';
    await responseGate(gate, "GET");
    let child: number;
    let correlation: string;
    try {
      child = await subagentTask(client, owner);
      await client.waitFor("running child accepts input", () => {
        const task = client.tasks.get(child);
        return task?.isProcessing && task.actionRefusals?.send === null;
      });
      const cursor = client.frames.length;
      correlation = client.sendMessage(child, prompt);
      await client.waitFor("native steer accepted", () =>
        client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "draft_updated" &&
              frame.tid === child &&
              frame.op === "sent",
          ),
      );
      assert.deepEqual(childEchoes(client, child, prompt), []);
    } finally {
      await responseGate(gate, "POST");
    }
    await expectChildEcho(client, child, prompt, correlation);
    await expectPrompt(client, child, initialPrompt);
    await expectReply(client, child, "before-steer");
    await expectPrompt(client, child, prompt);
    await expectReply(client, child, "after-steer");
  },
);

// Copilot can send to a completed sync subagent while its owner process lives.
harnessTest(
  "sends to a completed sync subagent",
  copilotOnly,
  async ({ client, agentType }) => {
    const owner = await client.createTask(
      agentType,
      'copilot subagent sync explore: reply with "sync-initial-ok"',
      "blank",
    );
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "sync-initial-ok");
    await expectReply(client, owner, "spawn child done");
    await waitForChildInput(client, child);

    const prompt = 'reply with "sync-followup-ok"';
    const correlation = client.sendMessage(child, prompt);
    await expectChildEcho(client, child, prompt, correlation);
    await expectReply(client, child, "sync-followup-ok");
  },
);

// A resumed Copilot owner has no live routes for its previous process's children.
harnessTest(
  "refuses subagent input after the owner resumes",
  copilotOnly,
  async ({ client, agentType }) => {
    const owner = await client.createTask(
      agentType,
      'copilot subagent sync explore: reply with "before-owner-restart"',
      "blank",
    );
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "before-owner-restart");
    await expectReply(client, owner, "spawn child done");
    await waitForChildInput(client, child);
    await client.waitForTurnIdle(owner);
    await endTask(client, owner);
    await client.waitForTurnIdle(owner, (task) => !task.alive);

    client.sendMessage(owner, 'reply with "resumed-owner-ok"');
    await expectReply(client, owner, "resumed-owner-ok");
    await client.waitForTurnIdle(owner, (task) => task.alive);
    const history = await client.reloadHistory(child);
    assert.equal(typeof history.actionRefusals?.send, "string");
    await expectReply(client, child, "before-owner-restart");
    await expectSendRefused(client, child);
  },
);

// Copilot's general-purpose agent can spawn a native child of its own.
harnessTest(
  "nests a grandchild beneath its native parent",
  copilotOnly,
  async ({ client, agentType }) => {
    const prompt = 'reply with "grandchild-ok"';
    const childPrompt = `copilot subagent sync explore: ${prompt}`;
    const owner = await client.createTask(
      agentType,
      `copilot subagent sync general-purpose: ${childPrompt}`,
      "blank",
    );
    const child = await subagentTask(client, owner);
    const grandchild = await subagentTask(client, child);
    await expectPrompt(client, child, childPrompt);
    await expectPrompt(client, grandchild, prompt);
    await expectReply(client, grandchild, "grandchild-ok");
    await expectReply(client, owner, "spawn child done");
    await client.waitForTurnIdle(owner);
    // Copilot 1.0.123 lists the idle grandchild in the owner's tasks.list.
    await waitForChildInput(client, grandchild);
    assert.equal(await subagentTask(client, owner), child);
  },
);

// A running Copilot sync subagent can move to the background from the owner.
harnessTest(
  "moves a running sync subagent to the background",
  copilotOnly,
  async ({ client, agentType }) => {
    const gate = "subagent-promote";
    const owner = await client.createTask(
      agentType,
      `copilot subagent sync explore: reply with "promoted-child-ok" copilot-response-gate=${gate}`,
      "blank",
    );
    await responseGate(gate, "GET");
    async function card(viewClient: HarnessClient, itemId: string) {
      return (await taskView(viewClient, owner)).locator(
        `.tool-call[id=${JSON.stringify(`tool-${itemId}`)}]`,
      );
    }

    async function expectCompleted(itemId: string) {
      const completed = await client.waitFor(
        "owner card reports completion",
        () =>
          client
            .toolBlocks(owner, "copilot/task")
            .find(
              (block) =>
                block.itemId === itemId &&
                block.nativeTask?.status === "completed",
            ),
      );
      assert.equal(completed.nativeTask?.foreground, false);
      const icon = (await card(client, itemId)).locator(
        ".tool-header .tool-icon > .action-icon",
      );
      await expect(icon).toHaveAttribute("title", "Task completed");
    }

    let child: number;
    let itemId: string;
    try {
      child = await subagentTask(client, owner);
      await client.waitFor(
        "foreground child is running",
        () => client.tasks.get(child)?.isProcessing,
      );
      const call = await client.waitForOne("owner's task call", () =>
        client.toolBlocks(owner, "copilot/task"),
      );
      itemId = call.itemId;
      assert.equal(call.result, undefined);
      const ownerCard = await card(client, itemId);
      const button = ownerCard.locator(".btn-background", {
        hasText: "Background",
      });
      await expect(button).toBeVisible();

      client.backgroundToolCall(owner, itemId);
      await client.waitFor("owner wrapper completes", () =>
        client
          .toolBlocks(owner, "copilot/task")
          .find((block) => block.itemId === itemId && block.result),
      );
      await expectReply(client, owner, "spawn child done");
      assert.equal(client.tasks.get(child)?.isProcessing, true);
      const backgrounded = client
        .toolBlocks(owner, "copilot/task")
        .find((block) => block.itemId === itemId);
      assert.equal(backgrounded?.nativeTask?.foreground, false);
      assert.equal(backgrounded?.nativeTask?.status, "running");
      await expect(button).toHaveCount(0);
      // The card's sole status icon is the background clock while the child is gated.
      const icon = ownerCard.locator(".tool-header .tool-icon > .action-icon");
      await expect(icon).toHaveCount(1);
      await expect(icon).toHaveAttribute("title", "Running in background");
    } finally {
      await responseGate(gate, "POST");
    }
    await expectReply(client, child, "promoted-child-ok");
    await expectCompleted(itemId);
    await waitForChildInput(client, child);
    const prompt = 'reply with "promoted-followup-ok"';
    const correlation = client.sendMessage(child, prompt);
    await expectChildEcho(client, child, prompt, correlation);
    await expectReply(client, child, "promoted-followup-ok");

    await endTask(client, owner);
    await client.waitForTurnIdle(owner, (task) => !task.alive);
    await client.reloadHistory(owner);
    await expectCompleted(itemId);
  },
);

for (const mode of ["promoted", "background"]) {
  // Copilot journals cancellation at different points for promoted and
  // directly backgrounded native children after their owner crashes.
  harnessTest(
    `keeps the owner card in step with the journal across a crash (${mode})`,
    copilotOnly,
    async ({ client, agentType, backend }) => {
      const gate = `subagent-crash-${mode}`;
      const execution = mode === "promoted" ? "sync" : mode;
      const owner = await client.createTask(
        agentType,
        `copilot subagent ${execution} explore: reply with "held-crash-child" copilot-response-gate=${gate}`,
        "blank",
      );
      try {
        await responseGate(gate, "GET");
        const child = await subagentTask(client, owner);
        await client.waitFor(
          "running child is interruptible",
          () => client.tasks.get(child)?.actionRefusals?.interrupt === null,
        );
        const { itemId } = await client.waitForOne("owner's task call", () =>
          client.toolBlocks(owner, "copilot/task"),
        );
        const nativeTask = () =>
          client
            .toolBlocks(owner, "copilot/task")
            .find((block) => block.itemId === itemId)?.nativeTask;
        const clock = (await taskView(client, owner)).locator(
          '[title="Running in background"]',
        );

        if (mode === "promoted") {
          await expect(
            (await taskView(client, owner)).locator(".btn-background", {
              hasText: "Background",
            }),
          ).toBeVisible();
          client.backgroundToolCall(owner, itemId);
        }
        await client.waitFor(
          "owner card shows the running background child",
          () =>
            nativeTask()?.foreground === false &&
            nativeTask()?.status === "running",
        );
        await expectReply(client, owner, "spawn child done");

        client.disconnect();
        await backend.crash();
        await backend.start();
        await client.reconnect();
        const childHistory = await client.reloadHistory(child);
        assert.equal(typeof childHistory.actionRefusals?.interrupt, "string");
        assert.equal(typeof childHistory.actionRefusals?.send, "string");
        await client.reloadHistory(owner);
        await client.waitForTurnIdle(
          owner,
          (task) =>
            task.alive && task.historyOperations?.compact?.ready === true,
        );

        if (mode === "promoted") {
          assert.equal(nativeTask()?.status, "killed", "mounted owner card");
          await expect(clock).toHaveCount(0);

          const cursor = client.frames.length;
          await client.reloadHistory(owner);
          assert.equal(
            nativeTask()?.status,
            "killed",
            "reloaded live owner card",
          );
          const terminals = client.frames
            .slice(cursor)
            .flatMap((frame) =>
              "event" in frame &&
              frame.tid === owner &&
              frame.event.type === "task/notification" &&
              frame.event.tool_use_id === itemId
                ? [frame.event.status]
                : [],
            );
          assert.deepEqual(terminals, ["killed"]);
        } else {
          const journal = historyRecordsIfPresent(owner);
          assert.ok(journal);
          const launch = journal.find(
            (event) =>
              event.type === "subagent.started" &&
              event.data.toolCallId === itemId,
          );
          assert.ok(launch?.agentId);
          const cancelled = journal.some(
            (event) =>
              event.agentId === launch.agentId &&
              event.type === "subagent.completed" &&
              event.data.cancelled === true,
          );
          const expected = cancelled ? "killed" : "running";
          console.log(`Direct background child before owner End: ${expected}`);
          assert.equal(nativeTask()?.status, expected, "mounted owner card");
          assert.equal(nativeTask()?.foreground, false);
          await expect(clock).toHaveCount(cancelled ? 0 : 1);
          await client.reloadHistory(owner);
          assert.equal(nativeTask()?.status, expected, "reloaded owner card");
          assert.equal(nativeTask()?.foreground, false);
          await expect(clock).toHaveCount(cancelled ? 0 : 1);
        }

        await endTask(client, owner);
        await client.waitForTurnIdle(owner, (task) => !task.alive);
        await client.reloadHistory(owner);
        assert.equal(nativeTask()?.status, "killed", "cold owner card");
      } finally {
        await responseGate(gate, "POST");
      }
    },
  );
}

async function ownerUndoPreview(
  client: HarnessClient,
  owner: number,
  prompt: string,
) {
  const history = await client.reloadHistory(owner);
  const row = [...history.replacementEvents.values()].find(
    (event) =>
      event.type === "item/started" &&
      event.history_boundary?.kind === "user" &&
      event.content?.some((block) => block.text === prompt),
  );
  assert.ok(row?.type === "item/started" && row.history_boundary);
  const anchor = row.history_boundary.anchor;
  const previewId = crypto.randomUUID();
  client.undoTask(owner, anchor, true, false, false, undefined, previewId);
  const preview = await client.waitFor("owner Undo scope", () =>
    client.frames.find(
      (frame) =>
        "type" in frame &&
        frame.type === "undo_preview" &&
        frame.correlation_id === previewId,
    ),
  );
  assert.ok(
    "type" in preview && preview.type === "undo_preview" && preview.scope,
  );
  return { anchor, scope: preview.scope };
}

// Copilot truncates subagent history when the owner undoes a turn.
harnessTest(
  "reloads surviving and removed child histories after owner Undo",
  copilotOnly,
  async ({ client, agentType }) => {
    const initialPrompt = 'reply with "kept-child-initial"';
    const owner = await client.createTask(
      agentType,
      `copilot subagent sync explore: ${initialPrompt}`,
      "blank",
    );
    const kept = await subagentTask(client, owner);
    await expectReply(client, kept, "kept-child-initial");
    await waitForChildInput(client, kept);
    await client.waitForTurnIdle(owner);

    const second = 'copilot subagent sync explore: reply with "removed-child"';
    client.sendMessage(owner, second);
    const removed = await client.waitFor(
      "second child identity",
      () =>
        [...client.tasks.values()].find(
          (task) =>
            task.parentTid === owner &&
            task.resourceKind === "copilot_subagent" &&
            task.tid !== kept,
        )?.tid,
    );
    assert.ok(removed !== null);
    await expectReply(client, removed, "removed-child");
    await waitForChildInput(client, removed);
    await client.waitForTurnIdle(owner);

    const followup = 'reply with "kept-child-cut"';
    const correlation = client.sendMessage(kept, followup);
    await expectChildEcho(client, kept, followup, correlation);
    await expectReply(client, kept, "kept-child-cut");
    await waitForChildInput(client, kept);
    await client.waitForTurnIdle(
      owner,
      (task) => task.historyOperations?.compact?.ready === true,
    );

    const { anchor, scope } = await ownerUndoPreview(client, owner, second);
    const cursor = client.frames.length;
    client.undoTask(
      owner,
      anchor,
      false,
      true,
      false,
      scope,
      crypto.randomUUID(),
    );
    await client.waitFor("owner Undo reload", () =>
      client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_reload" &&
            frame.tid === owner,
        ),
    );
    assert.equal(client.tasks.get(owner)?.alive, true);

    assert.equal((await client.reloadHistory(removed)).resourceMissing, true);
    await expect(
      assistantText(await taskView(client, removed), "removed-child"),
    ).toHaveCount(0);
    assert.equal((await client.reloadHistory(kept)).resourceMissing, false);
    await expectPrompt(client, kept, initialPrompt);
    await expectReply(client, kept, "kept-child-initial");
    const keptView = await taskView(client, kept);
    await expect(
      keptView.locator(".user-message", { hasText: followup }),
    ).toHaveCount(0);
    await expect(assistantText(keptView, "kept-child-cut")).toHaveCount(0);
  },
);

// A Copilot follow-up can run while the owner is idle and has an Undo scope.
harnessTest(
  "refuses owner Undo while a subagent runs",
  copilotOnly,
  async ({ client, agentType }) => {
    const owner = await client.createTask(
      agentType,
      'copilot subagent sync explore: reply with "history-guard-ready"',
      "blank",
    );
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "history-guard-ready");
    await expectReply(client, owner, "spawn child done");
    await waitForChildInput(client, child);
    await client.waitForTurnIdle(owner);
    const prompt = 'reply with "root-mutation-anchor"';
    client.sendMessage(owner, prompt);
    await expectReply(client, owner, "root-mutation-anchor");
    await client.waitForTurnIdle(
      owner,
      (task) => task.historyOperations?.compact?.ready === true,
    );
    const { anchor, scope } = await ownerUndoPreview(client, owner, prompt);

    const gate = "subagent-history-guard";
    client.sendMessage(
      child,
      `reply with "guarded-followup" copilot-response-gate=${gate}`,
    );
    try {
      await responseGate(gate, "GET");
      await client.waitFor(
        "running child disables owner history operations",
        () =>
          client.tasks.get(child)?.actionRefusals?.interrupt === null &&
          client.tasks.get(owner)?.historyOperations?.compact?.ready !== true,
      );
      const reason =
        "Copilot history cannot be changed while a subagent may be running";
      const dryRunRefused = client.expectServerError(
        owner,
        reason,
        "undo_preview",
      );
      client.undoTask(
        owner,
        anchor,
        true,
        false,
        false,
        undefined,
        crypto.randomUUID(),
      );
      await dryRunRefused;
      const confirmRefused = client.expectServerError(owner, reason, "undo");
      client.undoTask(
        owner,
        anchor,
        false,
        true,
        false,
        scope,
        crypto.randomUUID(),
      );
      await confirmRefused;
      assert.equal(client.tasks.get(owner)?.alive, true);
      assert.equal(client.tasks.get(child)?.isProcessing, true);
      assert.equal(client.childTids(owner, "undo-backup").length, 0);
    } finally {
      await responseGate(gate, "POST");
    }
    await expectReply(client, child, "guarded-followup");
    await client.waitForTurnIdle(
      owner,
      (task) => task.historyOperations?.compact?.ready === true,
    );
    await client.waitFor("owner Fork and Undo become available again", () => {
      const actionRefusals = client.tasks.get(owner)?.actionRefusals;
      return actionRefusals?.fork === null && actionRefusals.undo === null;
    });
    await expectReply(client, owner, "root-mutation-anchor");
  },
);

// A Copilot background spawn updates the native task card after settlement.
harnessTest(
  "clears the background clock live and after owner reload",
  copilotOnly,
  async ({ client, agentType }) => {
    const gate = "subagent-background-clock";
    const owner = await client.createTask(
      agentType,
      `copilot subagent background explore: reply with "background-clock-child" copilot-response-gate=${gate}`,
      "blank",
    );
    const running = (await taskView(client, owner)).locator(
      '[title="Running in background"]',
    );
    try {
      await responseGate(gate, "GET");
      await expect(running).toBeVisible();
    } finally {
      await responseGate(gate, "POST");
    }
    const child = await subagentTask(client, owner);
    await expectReply(client, child, "background-clock-child");
    await expect(running).toHaveCount(0);
    await client.waitForTurnIdle(owner);
    await endTask(client, owner);
    await client.waitForTurnIdle(owner, (task) => !task.alive);
    await client.reloadHistory(owner);
    await expect(running).toHaveCount(0);
  },
);
