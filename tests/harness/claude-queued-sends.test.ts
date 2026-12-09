import assert from "node:assert/strict";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { claudeHasEnqueued } from "../lib/history";
import { assistantText } from "../lib/rendered-fixtures";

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
  for (const prompt of prompts) client.sendMessage(tid, prompt);
  // Wait for Claude to read the sends before releasing the held turn.
  await client.waitFor("Claude enqueues all three sends", () =>
    claudeHasEnqueued(tid, ...prompts),
  );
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
