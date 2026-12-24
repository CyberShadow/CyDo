import assert from "node:assert/strict";
import type { HarnessClient } from "../../web/src/headless/client";
import { getCydoTaskResultItems } from "../../web/src/toolResultFields";
import type {
  CydoMeta,
  DisplayMessage,
  ToolResultContent,
} from "../../web/src/types";
import { type AgentType, waitsForCydoCalls } from "./agent";

export type CydoTool =
  | "cydo:Task"
  | "cydo:Ask"
  | "cydo:Answer"
  | "cydo:Request";
export type ResultItem = {
  status: string;
  tid?: number;
  qid?: number;
  message?: string;
  summary?: string;
  note?: string;
  error?: string;
};

function matches(item: ResultItem, expected: Partial<ResultItem>) {
  return Object.entries(expected).every(
    ([key, value]) => item[key as keyof ResultItem] === value,
  );
}

function resultText(content: ToolResultContent | undefined) {
  if (typeof content === "string") return content;
  return (content ?? [])
    .map((block) => (block.type === "text" ? (block.text ?? "") : ""))
    .join("");
}

/**
 * The call outcomes that a system message carries. `content` is the message's
 * text; a bundled delivery frames each part in its own metadata entry.
 */
export function systemMessageOutcomes(
  meta: CydoMeta,
  content: string,
): ResultItem[] {
  const text = meta.text ?? content;
  if (meta.label === "Question from task")
    return [
      {
        status: "question",
        tid: meta.tid,
        qid: meta.source_event?.qid,
        message: meta.vars?.message,
      },
    ];
  if (meta.label === "Sub-task results") {
    const batch = /<task_results>\n(.*)\n<\/task_results>/s.exec(text);
    return batch ? (JSON.parse(batch[1]!) as ResultItem[]) : [];
  }
  if (meta.label.startsWith("Answer to your question")) {
    const answer = /^\{"status":"answered".*\}$/m.exec(text);
    assert.ok(answer, `Unreadable answer message: ${text}`);
    return [JSON.parse(answer[0]) as ResultItem];
  }
  return [];
}

function deliveredOutcomes(messages: DisplayMessage[]) {
  return messages.flatMap((message, index) =>
    (message.type === "user" ? (message.cydoMetas ?? []) : []).flatMap(
      (meta) => {
        const items = systemMessageOutcomes(
          meta,
          message.content
            .map((block) => (block.type === "text" ? block.text : ""))
            .join(""),
        );
        return items.map((item) => ({ item, items, index }));
      },
    ),
  );
}

/**
 * Wait for the call's immediate `in_progress` result, or `complete` for an
 * Answer, with the note telling the model to end its turn.
 */
export function waitForNonblockingReturn(
  client: HarnessClient,
  tid: number,
  tool: CydoTool,
) {
  return client.waitFor(`task ${tid} ${tool} returns without waiting`, () => {
    for (const block of client.toolBlocks(tid, tool)) {
      if (!block.result) continue;
      const text = resultText(block.result.content);
      if (!text.startsWith("{")) continue;
      const outcome = (JSON.parse(text) as { result?: ResultItem }).result;
      if (
        outcome?.status ===
          (tool === "cydo:Answer" ? "complete" : "in_progress") &&
        outcome.note?.startsWith("This call did not wait. End your turn now")
      )
        return outcome;
    }
  });
}

/** Wait for an item in the call's own result. */
export function waitForItem(
  client: HarnessClient,
  tid: number,
  tool: CydoTool,
  expected: Partial<ResultItem>,
) {
  // master ask-answer.spec.ts:297
  return client.waitFor(
    `task ${tid} ${tool} result ${JSON.stringify(expected)}`,
    () => {
      for (const block of client.toolBlocks(tid, tool)) {
        const result = (getCydoTaskResultItems(block.result) ??
          []) as ResultItem[];
        const match = result.find((item) => matches(item, expected));
        if (match) return { match, result, raw: block.result };
      }
    },
  );
}

/**
 * Wait for a call's outcome: from the call's own result on harnesses that wait,
 * and from a later system message on agy, where it must arrive exactly once.
 */
export async function waitForOutcome(
  client: HarnessClient,
  agentType: AgentType,
  tid: number,
  tool: CydoTool,
  expected: Partial<ResultItem>,
) {
  const label = `task ${tid} ${tool} result ${JSON.stringify(expected)}`;
  if (waitsForCydoCalls(agentType))
    return waitForItem(client, tid, tool, expected);
  await waitForNonblockingReturn(client, tid, tool);
  return client.waitFor(label, () => {
    const messages = client.tasks.get(tid)?.messages ?? [];
    const found = deliveredOutcomes(messages).filter(({ item }) =>
      matches(item, expected),
    );
    assert.ok(found.length <= 1, `${label} was delivered more than once`);
    const [delivery] = found;
    if (
      delivery &&
      messages
        .slice(delivery.index + 1)
        .some((message) => message.type === "assistant")
    )
      return { match: delivery.item, result: delivery.items, raw: undefined };
  });
}
