import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";
import { taskView } from "../../web/src/headless/render";
import { historyBoundaryOf } from "../../web/src/historyBoundary";
import type { TaskState } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { harnessTest } from "../lib/harness";
import { lookupTaskSession } from "../lib/history";

function findReply(task: TaskState, text: string, start = 0) {
  return task.messages.slice(start).find(
    (message) =>
      message.type === "assistant" &&
      message.blockIds
        ?.map((id) => task.blocks.get(id))
        .filter((block) => block?.type === "text")
        .map((block) => block!.text)
        .join("") === text,
  );
}

// Requires Claude Code's native retry after a text-only tool_use response.
harnessTest(
  "Claude withdraws malformed tool replies and preserves retry boundaries",
  {
    only: ["claude"],
    because: "Requires Claude Code's malformed tool call retry.",
  },
  async ({ client, agentType, backend }) => {
    const bootstrap = "tool-retry-bootstrap";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${bootstrap}"`,
    );
    await client.waitForTurnIdle(
      tid,
      15_000,
      (task) => !!findReply(task, bootstrap),
    );

    const { sessionId } = lookupTaskSession(tid);
    assert.ok(sessionId);
    const projects = join(backend.env.CLAUDE_CONFIG_DIR!, "projects");
    const view = taskView(client, tid);

    for (const size of ["short", "long"]) {
      const prompt = `Reply text-only with tool_use stop (${size})`;
      const withdrawnText = "Withdrawn".repeat(size === "long" ? 8192 : 1);
      const recoveredText = "Malformed tool call retry succeeded";
      const before = client.tasks.get(tid)!.messages.length;
      const findRecovered = (task: TaskState) =>
        findReply(task, recoveredText, before);

      client.sendMessage(tid, prompt);
      await client.waitForTurnIdle(tid, 15_000, (task) => {
        const recovered = findRecovered(task);
        return (
          !!recovered && !!historyBoundaryOf(recovered, task.replacementEvents)
        );
      });

      const task = client.tasks.get(tid)!;
      const withdrawn = findReply(task, withdrawnText);
      assert.equal(
        withdrawn?.retracted,
        true,
        `Claude withdrew the ${size} reply`,
      );
      assert.ok(withdrawn?.uuid);
      const withdrawnUuid = withdrawn.uuid;
      assert.equal(
        historyBoundaryOf(withdrawn, task.replacementEvents)?.kind,
        "agent_turn",
      );
      assert.ok(task.historyOperations?.fork.agent_turn);
      assert.ok(task.historyOperations?.undo.agent_turn);
      const recovered = findRecovered(task);
      assert.ok(recovered);
      assert.equal(
        historyBoundaryOf(recovered, task.replacementEvents)?.kind,
        "agent_turn",
      );

      const user = task.messages.find(
        (message) =>
          message.type === "user" &&
          canonicalUserTextFromDisplayMessage(message) === prompt,
      );
      assert.ok(user?.uuid);
      const promptBoundary = historyBoundaryOf(user, task.replacementEvents);
      assert.equal(promptBoundary?.kind, "user");
      assert.equal(promptBoundary.anchor, user.uuid);

      const row = view.locator(".message-wrapper").filter({
        has: view.getByText(withdrawnText, { exact: true }),
      });
      assert.equal(await row.count(), 1);
      assert.equal(
        await row.locator('[title="Fork session after this point"]').count(),
        0,
      );
      assert.equal(
        await row.locator('[title^="Undo this response"]').count(),
        0,
      );

      const transcripts = readdirSync(projects, {
        recursive: true,
        encoding: "utf8",
      }).filter((name) => name.endsWith(`/${sessionId}.jsonl`));
      assert.equal(transcripts.length, 1);
      const rows = readFileSync(join(projects, transcripts[0]!), "utf8")
        .trimEnd()
        .split("\n")
        .map(
          (line) =>
            JSON.parse(line) as {
              uuid?: string;
              retractedMessageUuids?: string[];
            },
        );
      assert.ok(
        rows.some((row) => row.retractedMessageUuids?.includes(withdrawnUuid)),
      );
      assert.ok(rows.every((row) => row.uuid !== withdrawnUuid));
    }
  },
);
