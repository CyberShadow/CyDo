import assert from "node:assert/strict";
import { resolveHistoryOrigin } from "../../web/src/conversationOutline";
import type { QuestionEventRef } from "../../web/src/generated/protocol";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { getCydoTaskResultItems } from "../../web/src/toolResultFields";
import { supportsMcpCallCorrelation, waitsForCydoCalls } from "../lib/agent";
import { waitForOutcome } from "../lib/cydo-outcome";
import { harnessTest } from "../lib/harness";
import { currentMessageList } from "../lib/rendered-fixtures";
import { waitForSettledTurnHistory } from "../lib/settled-history";

function resultItems(result: Parameters<typeof getCydoTaskResultItems>[0]) {
  return (getCydoTaskResultItems(result) ?? []) as {
    status: string;
    tid?: number;
    qid?: number;
  }[];
}

async function eventRow(
  client: HarnessClient,
  tid: number,
  ref: QuestionEventRef,
) {
  const { origin, length, appliedLength } = await client.locateQuestionEvent(tid, ref);
  assert.equal(appliedLength, length);
  assert.ok(
    origin !== null,
    `missing ${ref.event} for question ${ref.qid} in task ${tid}`,
  );
  const keys = resolveHistoryOrigin(client.tasks.get(tid)!, origin);
  assert.ok(keys, `no rendered row at origin ${origin}`);
  const key = keys.blockKey ?? keys.messageKey;
  return currentMessageList(await taskView(client, tid)).locator(
    `[data-outline-key=${JSON.stringify(key)}]`,
  );
}

function questionId(client: HarnessClient, tid: number, text: string) {
  return client.waitFor(`question delivery in task ${tid}`, () => {
    for (const frame of client.frames) {
      if (
        !("event" in frame) ||
        frame.tid !== tid ||
        frame.event.type !== "item/started" ||
        frame.event.item_type !== "user_message"
      )
        continue;
      const event = frame.event;
      const message =
        event.text ??
        event.content?.map((block) => block.text ?? "").join("") ??
        "";
      if (!message.includes(text)) continue;
      const match = /\[SYSTEM: Question from task \d+ \(qid=(\d+)\)\]/.exec(
        message,
      );
      if (match) return Number(match[1]);
    }
  });
}

harnessTest(
  "question event links resolve peer deliveries before and after restart",
  {},
  async ({ client, agentType, backend }) => {
    const asker = await client.createTask(
      agentType,
      'reply with "link-asker-ready"',
    );
    const answerer = await client.createTask(
      agentType,
      'reply with "link-answerer-ready"',
    );
    await waitForSettledTurnHistory(client, asker, agentType);
    await waitForSettledTurnHistory(client, answerer, agentType);

    const question = "Which route should I take?";
    client.sendMessage(asker, `call ask ${answerer} ${question}`);
    const qid = await questionId(client, answerer, question);

    async function checkQuestionDelivery() {
      const row = await eventRow(client, answerer, {
        qid,
        event: "question_received",
      });
      await expect(row).toContainText(question);
      await expect(
        row.locator('[data-testid="system-message-task-link"]'),
      ).toHaveAttribute(
        "href",
        `/task/${asker}?qid=${qid}&event=question_sent`,
      );
    }
    await checkQuestionDelivery();
    if (supportsMcpCallCorrelation(agentType)) {
      const ask = await eventRow(client, asker, {
        qid,
        event: "question_sent",
      });
      await expect(ask.locator(".tool-name")).toHaveText("Ask");
      await expect(ask.locator('[data-testid="tool-result"]')).toHaveCount(0);
    }

    await waitForSettledTurnHistory(client, answerer, agentType);
    client.sendMessage(answerer, `call answer ${qid} take the north route`);
    await waitForSettledTurnHistory(client, answerer, agentType);
    await waitForSettledTurnHistory(client, asker, agentType);

    for (const replay of [false, true]) {
      if (replay) {
        client.disconnect();
        await backend.restart();
        await client.reconnect();
        await Promise.all([
          client.reloadHistory(asker),
          client.reloadHistory(answerer),
        ]);
      }
      await checkQuestionDelivery();
      const ask = await eventRow(client, asker, {
        qid,
        event: "question_sent",
      });
      const received = await eventRow(client, asker, {
        qid,
        event: "answer_received",
      });
      const answer = await eventRow(client, answerer, {
        qid,
        event: "answer_sent",
      });
      await expect(ask.locator(".tool-name")).toHaveText("Ask");
      if (waitsForCydoCalls(agentType)) {
        await expect(received.locator(".tool-name")).toHaveText("Ask");
        await expect(received).toContainText("take the north route");
      } else {
        // agy's Ask returned at once, so the answer arrived as a system
        // message, which renders as a collapsed divider.
        await waitForOutcome(client, agentType, asker, "cydo:Ask", {
          status: "answered",
          qid,
          message: "take the north route",
        });
        await expect(
          received.locator('[data-testid="system-message-task-link"]'),
        ).toHaveAttribute(
          "href",
          `/task/${answerer}?qid=${qid}&event=answer_sent`,
        );
      }
      await expect(answer.locator(".tool-name")).toHaveText("Answer");
      await expect(
        answer.locator(
          `a[data-testid="cydo-task-spec-open"][href="/task/${asker}?qid=${qid}&event=answer_received"]`,
        ),
      ).toBeVisible();
    }
  },
);

// The child's question reaches agy's parent as a system message; the peer
// deliveries test above resolves that row.
harnessTest(
  "question event links resolve a carrier result",
  {
    except: ["agy"],
    because:
      "agy declares toolCallWaitUnbounded = false, so no call result carries events",
  },
  async ({ client, agentType }) => {
    const parent = await client.createTask(
      agentType,
      "call task research call ask which route?",
    );
    const question = await client.waitFor(
      "Task receives its child's question",
      () =>
        client
          .toolBlocks(parent, "cydo:Task")
          .flatMap((call) => resultItems(call.result))
          .find(
            (item) =>
              item.status === "question" && typeof item.qid === "number",
          ),
    );
    const qid = Number(question.qid);
    const carrier = await eventRow(client, parent, {
      qid,
      event: "question_received",
    });
    await expect(carrier.locator(".tool-name")).toHaveText("Task");
    await expect(
      carrier.locator(
        `a[href="/task/${question.tid}?qid=${qid}&event=question_sent"]`,
      ),
    ).toBeVisible();
  },
);

harnessTest(
  "question event links resolve a singleton Request",
  {},
  async ({ client, agentType }) => {
    const requester = await client.createTask(
      agentType,
      "call land land-test-event",
    );
    const { match: result } = await waitForOutcome(
      client,
      agentType,
      requester,
      "cydo:Request",
      { status: "answered" },
    );
    assert.equal(typeof result.tid, "number");
    assert.equal(typeof result.qid, "number");
    const integrator = Number(result.tid);
    const qid = Number(result.qid);
    assert.equal(await questionId(client, integrator, "land-test-event"), qid);
    const delivery = await eventRow(client, integrator, {
      qid,
      event: "question_received",
    });
    await expect(delivery).toContainText("land-test-event");
    if (supportsMcpCallCorrelation(agentType)) {
      const request = await eventRow(client, requester, {
        qid,
        event: "question_sent",
      });
      await expect(request.getByText("Request", { exact: true })).toBeVisible();
      await expect(
        request.locator('[data-testid="cydo-call-target-open"]'),
      ).toHaveAttribute(
        "href",
        `/task/${integrator}?qid=${qid}&event=question_received`,
      );
    }
  },
);
