import assert from "node:assert/strict";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { TaskState } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { claudeHasEnqueued } from "../lib/history";
import { projection } from "../lib/history-projection";
import { assistantText } from "../lib/rendered-fixtures";
import { waitForSettledTurnHistory } from "../lib/settled-history";

type CapturedBlock = {
  type: string;
  text?: string;
  id?: string;
  tool_use_id?: string;
};
type CapturedRequest = {
  stream: boolean;
  messages: { role: string; content: CapturedBlock[] }[];
  lastUserTextBlocks: string[];
  priorUserTextBlocks: string[];
};

const replies = ["queue-reply-1", "queue-reply-2", "queue-reply-3"];
const prompts = replies.map((reply) => `reply with "${reply}"`);

function conversationCapture(initialPrompt: string) {
  const path = process.env.MOCK_ANTHROPIC_CAPTURE;
  assert.ok(path, "MOCK_ANTHROPIC_CAPTURE is unset");
  return (): CapturedRequest[] =>
    existsSync(path)
      ? readFileSync(path, "utf8")
          .split("\n")
          .slice(0, -1)
          .map((line): CapturedRequest => JSON.parse(line))
          .filter(
            (request) =>
              request.stream &&
              [
                ...request.lastUserTextBlocks,
                ...request.priorUserTextBlocks,
              ].some(
                (block) =>
                  block.startsWith("[SYSTEM: Session start:") &&
                  block.includes(initialPrompt),
              ),
          )
      : [];
}

function queuedPrompts(request: CapturedRequest) {
  return request.lastUserTextBlocks.flatMap((block) =>
    prompts.filter((prompt) => block.includes(prompt)),
  );
}

async function queueThree(client: HarnessClient, tid: number) {
  const items = prompts.map((prompt) => client.sendMessage(tid, prompt));
  // Wait for Claude to read the sends before releasing the held turn.
  await client.waitFor("Claude enqueues all three sends", () =>
    claudeHasEnqueued(tid, ...prompts),
  );
  return items;
}

// Claude drains its native message queue alongside a foreground tool result.
harnessTest(
  "Claude includes all three queued sends with the tool result in one request",
  { only: ["claude"], because: "Checks the native Claude tool-turn queue" },
  async ({ client, agentType, backend }) => {
    const release = join(backend.wsDir, "queued-sends-tool.release");
    const initialPrompt = `run command while [ ! -f ${release} ]; do sleep 0.1; done; echo queued-tool-done`;
    const capture = conversationCapture(initialPrompt);
    const tid = await client.createTask(agentType, initialPrompt);
    const view = taskView(client, tid);

    try {
      await expect(
        view.locator(".tool-call", { hasText: "queued-tool-done" }),
      ).toBeVisible();
      await queueThree(client, tid);
      assert.deepEqual(capture().flatMap(queuedPrompts), []);

      writeFileSync(release, "");
      await expect(assistantText(view, replies[0]!)).toBeVisible();
      await client.waitForTurnIdle(tid);

      const [, followUp, ...extra] = capture();
      assert.ok(
        followUp,
        "expected the request immediately after the Bash call",
      );
      assert.deepEqual(queuedPrompts(followUp), prompts);
      const [toolCall, toolResult] = followUp.messages.slice(-2);
      assert.equal(toolCall?.role, "assistant");
      const call = toolCall?.content.find((block) => block.type === "tool_use");
      assert.ok(
        call?.id,
        "expected the Bash call immediately before the result",
      );
      assert.equal(toolResult?.role, "user");
      assert.ok(
        toolResult?.content.some(
          (block) =>
            block.type === "tool_result" && block.tool_use_id === call.id,
        ),
        "expected the Bash result in the same request as the three sends",
      );
      assert.deepEqual(extra.flatMap(queuedPrompts), []);
    } finally {
      rmSync(release, { force: true });
    }
  },
);

// Claude opens native turns one at a time after a text-only response.
harnessTest(
  "Claude answers three sends queued behind a text reply in successive turns",
  { only: ["claude"], because: "Uses the gated Claude text-response fixture" },
  async ({ client, agentType }) => {
    const release = "/tmp/cydo-test-workspace/joined-undo-reply.release";
    const initialPrompt = 'reply with "queue-bootstrap"';
    const gatedPrompt = "Claude joined Undo fixture";
    const capture = conversationCapture(initialPrompt);
    const tid = await client.createTask(agentType, initialPrompt);
    const view = taskView(client, tid);

    await expect(assistantText(view, "queue-bootstrap")).toBeVisible();
    await client.waitForTurnIdle(tid);
    client.sendMessage(tid, gatedPrompt);

    try {
      await client.waitFor("Claude starts the gated text request", () =>
        capture().some((request) =>
          request.lastUserTextBlocks.includes(gatedPrompt),
        ),
      );
      await queueThree(client, tid);
      assert.deepEqual(capture().flatMap(queuedPrompts), []);

      writeFileSync(release, "");
      await expect(assistantText(view, "joined-undo-last")).toBeVisible();
      for (const reply of replies)
        await expect(assistantText(view, reply)).toBeVisible();
      await client.waitForTurnIdle(tid);

      const [, , ...followUps] = capture();
      assert.deepEqual(
        followUps.map(queuedPrompts),
        prompts.map((prompt) => [prompt]),
      );
      const precedingReplies = ["joined-undo-last", ...replies.slice(0, -1)];
      for (const [index, request] of followUps.entries()) {
        const [assistant, user] = request.messages.slice(-2);
        assert.equal(user?.role, "user");
        assert.equal(assistant?.role, "assistant");
        assert.ok(
          assistant?.content.some(
            (block) =>
              block.type === "text" &&
              block.text?.includes(precedingReplies[index]!),
          ),
          `expected the preceding model reply before ${prompts[index]}`,
        );
      }
    } finally {
      rmSync(release, { force: true });
    }
  },
);

function taskEventsSince(client: HarnessClient, tid: number, offset: number) {
  return client.frames
    .slice(offset)
    .flatMap((frame) =>
      "event" in frame && frame.tid === tid ? [frame.event] : [],
    );
}

function assertDeliveredRows(task: TaskState) {
  assert.ok(task.messages.every((row) => !row.isProvisional));
  assert.deepEqual(
    task.messages
      .filter((row) => row.type === "user")
      .map(canonicalUserTextFromDisplayMessage)
      .filter((text) => prompts.includes(text)),
    prompts,
  );
}

async function assertQueueDelivery(
  client: HarnessClient,
  tid: number,
  offset: number,
  capture: ReturnType<typeof conversationCapture>,
  requestOffset: number,
) {
  const view = taskView(client, tid);
  for (const reply of replies)
    await expect(assistantText(view, reply)).toBeVisible();
  await client.waitForTurnIdle(tid);

  const events = taskEventsSince(client, tid, offset);
  const interrupted = events.findIndex(
    (event) =>
      event.type === "turn/result" && event.end_reason === "interrupted",
  );
  const firstReply = events.findIndex(
    (event) =>
      event.type === "item/delta" && event.content?.includes(replies[0]!),
  );
  assert.ok(
    interrupted >= 0 && firstReply > interrupted,
    "the interrupted turn ends before the first queued reply",
  );
  assert.deepEqual(
    capture().slice(requestOffset).map(queuedPrompts),
    prompts.map((prompt) => [prompt]),
  );
  assertDeliveredRows(client.tasks.get(tid)!);
}

async function assertReloadParity(client: HarnessClient, tid: number) {
  await waitForSettledTurnHistory(client, tid, "claude");
  const live = projection(client.tasks.get(tid)!);
  const fresh = new HarnessClient();
  try {
    await fresh.waitForTaskList();
    const reloaded = await fresh.reloadHistory(tid);
    assertDeliveredRows(reloaded);
    assert.ok(
      taskEventsSince(fresh, tid, 0).some(
        (event) =>
          event.type === "turn/result" && event.end_reason === "interrupted",
      ),
      "replay includes the interrupted turn result",
    );
    assert.deepEqual(projection(reloaded), live);
  } finally {
    fresh.close();
  }
}

// Send now targets Claude's native queue while its text response is streaming.
harnessTest(
  "Send now aborts a streaming reply and delivers the queue in order",
  {
    only: ["claude"],
    because: "Uses Claude's native queue and streaming abort",
  },
  async ({ client, agentType, backend }) => {
    const release = join(backend.wsDir, "send-now-stream.release");
    const initialPrompt = "send-now streaming hold";
    const prefix = "send-now-streaming-prefix";
    const capture = conversationCapture(initialPrompt);
    // The held-response fixture matches prompts from the blank task type.
    const tid = await client.createTask(agentType, initialPrompt, "blank");
    const view = taskView(client, tid);

    try {
      await expect(assistantText(view, prefix)).toBeVisible();
      const items = await queueThree(client, tid);
      await expect(view.locator(".send-now-btn")).toHaveCount(3);
      const requests = capture();
      assert.deepEqual(requests.flatMap(queuedPrompts), []);

      const offset = client.frames.length;
      const result = await client.sendNow(tid, items[2]!);
      assert.equal(result.error, undefined);
      assert.equal(result.notice, undefined);

      await assertQueueDelivery(client, tid, offset, capture, requests.length);
      await expect(assistantText(view, prefix)).toBeVisible();
      await assertReloadParity(client, tid);
    } finally {
      writeFileSync(release, "");
    }
  },
);

// Send now interrupts Claude while it waits on a native Bash permission prompt.
harnessTest(
  "Send now withdraws a pending permission and delivers the queue in order",
  {
    only: ["claude"],
    because: "Uses Claude's native queue and Bash permission prompt",
    cydoConfig: `default_agent: claude
workspaces:
  local:
    root: /tmp/cydo-test-workspace
    permissions: {policy: ask, prompt_timeout: 3600}
agents:
  claude: {driver: claude}
`,
  },
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "send-now-permission-marker");
    const initialPrompt = 'reply with "send-now-permission-warmup"';
    const capture = conversationCapture(initialPrompt);
    const tid = await client.createTask(agentType, initialPrompt);
    const view = taskView(client, tid);
    await expect(
      assistantText(view, "send-now-permission-warmup"),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);

    client.sendMessage(tid, `run command echo allowed > ${marker}`);
    const permission = await client.waitFor(
      "Claude's pending Bash permission",
      () => client.tasks.get(tid)?.pendingPermission ?? undefined,
    );
    assert.equal(existsSync(marker), false);
    const items = await queueThree(client, tid);
    const requests = capture();
    assert.deepEqual(requests.flatMap(queuedPrompts), []);

    const offset = client.frames.length;
    const result = await client.sendNow(tid, items[2]!);
    assert.equal(result.error, undefined);
    assert.equal(result.notice, undefined);

    await client.waitFor(
      "Claude withdraws the Bash permission prompt",
      () => client.tasks.get(tid)?.pendingPermission === null,
    );
    await assertQueueDelivery(client, tid, offset, capture, requests.length);
    assert.equal(existsSync(marker), false);
    const tool = client
      .toolBlocks(tid, "claude/Bash")
      .find((block) => block.itemId === permission.toolUseId);
    assert.equal(tool?.result?.isError, true);
    await assertReloadParity(client, tid);
  },
);
