import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import {
  existsSync,
  readFileSync,
  readdirSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import type { AgnosticEvent, ContentBlock } from "../../web/src/protocol";
import {
  extractResultText,
  getCydoTaskResultItems,
} from "../../web/src/toolResultFields";
import type { TaskState } from "../../web/src/types";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import type { TestBackend } from "../lib/backend";
import { harnessTest } from "../lib/harness";
import {
  expectPiProviderTools,
  historyPathForTask,
  lookupTaskSession,
  piHistoryEntries,
} from "../lib/history";
import { endTask } from "../lib/session-lifecycle";

const piHome = "/tmp/pi-test-home";
const altHome = "/tmp/pi-alt-home";
const png =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==";

type PiRequest = {
  userText: string | null;
  model: string;
  effort: string | null;
  tools: { name: string }[];
};

function providerRequests(prompt: string) {
  return readMockCapture<PiRequest>("anthropic").filter(
    (request) =>
      request.tools.length > 0 &&
      request.userText
        ?.replace(/\n+\[\/SYSTEM\]\s*$/, "")
        .trimEnd()
        .endsWith(prompt),
  );
}

function providerRequest(client: HarnessClient, prompt: string) {
  return client.waitFor(
    `Pi provider request for ${prompt}`,
    () => providerRequests(prompt)[0],
  );
}

function release(backend: TestBackend, label: string) {
  writeFileSync(join(backend.wsDir, `pi-${label}.release`), "");
}

function liveFrameEntries(
  client: HarnessClient,
  tid: number,
  from = 0,
  to = client.frames.length,
) {
  let replaying = true;
  const entries: { index: number; frame: (typeof client.frames)[number] }[] =
    [];
  // A requested slice can begin inside a history response. Scan its prefix
  // to establish the replay state before retaining any frames.
  for (let index = 0; index < to; index++) {
    const frame = client.frames[index]!;
    if (
      "type" in frame &&
      (frame.type === "task_history_start" ||
        frame.type === "task_history_end") &&
      frame.tid === tid
    ) {
      replaying = frame.type === "task_history_start";
      continue;
    }
    if (replaying || index < from) continue;
    if (
      !("type" in frame) &&
      "is_replay" in frame.event &&
      frame.event.is_replay
    )
      continue;
    entries.push({ index, frame });
  }
  return entries;
}

function liveFrames<K extends AgnosticEvent["type"]>(
  client: HarnessClient,
  tid: number,
  type: K,
  from = 0,
  to = client.frames.length,
) {
  return liveFrameEntries(client, tid, from, to).flatMap(({ index, frame }) =>
    !("type" in frame) && frame.tid === tid && frame.event.type === type
      ? [{ index, event: frame.event as Extract<AgnosticEvent, { type: K }> }]
      : [],
  );
}

function events<K extends AgnosticEvent["type"]>(
  client: HarnessClient,
  tid: number,
  type: K,
  cursor = 0,
) {
  return liveFrames(client, tid, type, cursor).map(({ event }) => event);
}

function normalizeUserText(text: string) {
  const prompt =
    /^\[SYSTEM: (?:Session start|Task prompt):[^\n]*\]\n[\s\S]*?\n-{80}\n\n([\s\S]*?)\n+\[\/SYSTEM\]$/.exec(
      text,
    );
  return prompt?.[1] ?? text;
}

function expectLiveSequence(
  client: HarnessClient,
  tid: number,
  from: number,
  to: number,
  expected: string[],
) {
  const startedItems = new Map<string, string>();
  const sequence: string[] = [];
  for (const { frame } of liveFrameEntries(client, tid, from, to)) {
    if ("type" in frame || frame.tid !== tid) continue;
    const event = frame.event;
    if (event.type === "item/started") {
      startedItems.set(event.item_id, event.item_type);
      if (event.item_type === "user_message")
        sequence.push(`user start: ${normalizeUserText(event.text ?? "")}`);
    } else if (event.type === "item/completed") {
      const kind = startedItems.get(event.item_id);
      if (kind === "user_message")
        sequence.push(`user complete: ${normalizeUserText(event.text ?? "")}`);
      else if (kind === "text") sequence.push(`assistant: ${event.text ?? ""}`);
      else if (kind !== "tool_use" && kind !== "thinking")
        sequence.push(
          `unclassified completion: ${kind ?? "no live start"}: ${event.text ?? ""}`,
        );
    } else if (event.type === "turn/stop") sequence.push("turn stop");
    else if (event.type === "turn/result")
      sequence.push(`result: ${event.end_reason ?? "unspecified"}`);
  }
  assert.deepEqual(
    sequence,
    expected,
    `complete live sequence for task ${tid}`,
  );
}

function echoes(client: HarnessClient, tid: number, correlation: string) {
  return liveFrames(client, tid, "item/started").filter(
    ({ event }) =>
      event.item_type === "user_message" &&
      event.correlation_id === correlation,
  );
}

function single<T>(items: T[], label: string): T {
  assert.equal(items.length, 1, label);
  return items[0]!;
}

function assistantReplies(client: HarnessClient, tid: number, text: string) {
  const starts = new Map(
    liveFrames(client, tid, "item/started").map(
      ({ index, event }) =>
        [event.item_id, { index, kind: event.item_type }] as const,
    ),
  );
  return liveFrames(client, tid, "item/completed").filter(
    ({ index, event }) => {
      const start = starts.get(event.item_id);
      return (
        start?.kind === "text" && start.index < index && event.text === text
      );
    },
  );
}

function replyAt(client: HarnessClient, tid: number, text: string) {
  return single(assistantReplies(client, tid, text), `one live reply: ${text}`)
    .index;
}

async function releasedAt(client: HarnessClient, tid: number, label: string) {
  const text = `Released ${label}`;
  await client.waitFor(
    text,
    () => assistantReplies(client, tid, text).length > 0,
  );
  return replyAt(client, tid, text);
}

function interruptedAt(
  client: HarnessClient,
  tid: number,
  from: number,
  to = client.frames.length,
) {
  const results = liveFrames(client, tid, "turn/result", from, to);
  assert.deepEqual(
    results.map(({ event }) => event.end_reason),
    ["interrupted"],
    "exactly one interrupted settlement",
  );
  return results[0]!.index;
}

function closedAt(client: HarnessClient, tid: number, from: number) {
  return (
    liveFrameEntries(client, tid, from).find(
      ({ frame }) =>
        "type" in frame &&
        (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
        frame.task.tid === tid &&
        !frame.task.alive,
    )?.index ?? -1
  );
}

async function waitForClosure(
  client: HarnessClient,
  tid: number,
  from: number,
) {
  return client.waitFor(`live closure of task ${tid}`, () => {
    const index = closedAt(client, tid, from);
    return index >= 0 ? index : undefined;
  });
}

async function endAndWaitForClosure(client: HarnessClient, tid: number) {
  const beforeEnd = client.frames.length;
  await endTask(client, tid);
  return waitForClosure(client, tid, beforeEnd);
}

async function settled(client: HarnessClient, tid: number, cursor: number) {
  await client.waitFor(
    `task ${tid} produces a result`,
    () => events(client, tid, "turn/result", cursor)[0],
  );
  await client.waitForTurnIdle(tid);
  const results = events(client, tid, "turn/result", cursor);
  assert.equal(results.length, 1, `results for task ${tid}`);
  return results[0]!;
}

function assertSessionSurvived(
  client: HarnessClient,
  tid: number,
  cursor: number,
) {
  assert.equal(client.tasks.get(tid)?.alive, true);
  assert.deepEqual(events(client, tid, "session/init", cursor), []);
  assert.equal(
    closedAt(client, tid, cursor),
    -1,
    "CyDo never reported the session stopped",
  );
}

function transcript(task: TaskState) {
  return task.messages.flatMap((message) => {
    if (message.type === "user" && !message.ackState && !message.removed)
      return [
        { role: "user", text: canonicalUserTextFromDisplayMessage(message) },
      ];
    if (message.type !== "assistant") return [];
    const text = (message.blockIds ?? [])
      .map((id) => task.blocks.get(id))
      .filter((block) => block?.type === "text")
      .map((block) => block!.text)
      .join("");
    return text ? [{ role: "assistant", text }] : [];
  });
}

function userPrompts(task: TaskState) {
  return transcript(task)
    .filter(({ role }) => role === "user")
    .map(({ text }) => text);
}

function expectPrompts(task: TaskState, first: string, ...rest: string[]) {
  const [initial, ...following] = userPrompts(task);
  assert.ok(
    initial?.endsWith(first),
    `Expected initial prompt ${first}, got ${initial}`,
  );
  assert.deepEqual(following, rest);
}

async function waitForSubscription(client: HarnessClient, tid: number) {
  await client.waitFor(`history subscription for task ${tid}`, () =>
    client.frames.some(
      (frame) =>
        "type" in frame &&
        frame.type === "task_history_end" &&
        frame.tid === tid,
    ),
  );
}

async function startPiTask(
  client: HarnessClient,
  agent: string,
  prompt: string,
) {
  const tid = await client.createTask(agent);
  await waitForSubscription(client, tid);
  client.sendMessage(tid, prompt);
  return tid;
}

async function startPiParent(
  client: HarnessClient,
  backend: TestBackend,
  prompt: string,
) {
  const parent = await client.createTask("pi");
  await waitForSubscription(client, parent);
  const gate = join(backend.wsDir, "pi-child-subscription");
  writeFileSync(gate, `${parent}\n`);
  try {
    client.sendMessage(parent, prompt);
    const child = await client.waitFor(
      "Pi subtask is created",
      () => client.childTids(parent, "subtask")[0],
    );
    await waitForSubscription(client, child);
    return { parent, child };
  } finally {
    unlinkSync(gate);
  }
}

async function heldTask(client: HarnessClient, label: string) {
  const prompt = `pi hold ${label}`;
  const tid = await startPiTask(client, "pi", prompt);
  await providerRequest(client, prompt);
  await client.waitFor(`task ${tid} is working with a confirmed prompt`, () => {
    const task = client.tasks.get(tid)!;
    return (
      task.turnWorking &&
      userPrompts(task).some((text) => text.endsWith(prompt))
    );
  });
  return tid;
}

async function acceptedSteer(
  client: HarnessClient,
  tid: number,
  prompt: string,
  attachments?: ContentBlock[],
) {
  const correlation = client.sendMessage(tid, prompt, attachments);
  await client.waitFor(`agent acceptance of ${prompt}`, () =>
    client.rawFrames.some(
      (frame) =>
        typeof frame === "object" &&
        frame !== null &&
        "correlation_id" in frame &&
        frame.correlation_id === correlation &&
        "agent_acked" in frame &&
        frame.agent_acked === true,
    ),
  );
  return correlation;
}

async function reply(client: HarnessClient, tid: number, text: string) {
  const cursor = client.frames.length;
  const correlation = client.sendMessage(tid, `reply with "${text}"`);
  assert.equal((await settled(client, tid, cursor)).is_error, false);
  await expectReply(client, tid, text);
  expectLiveSequence(client, tid, cursor, client.frames.length, [
    `user start: reply with "${text}"`,
    `assistant: ${text}`,
    "turn stop",
    "result: completed",
  ]);
  single(
    echoes(client, tid, correlation),
    "one live echo with the follow-up correlation",
  );
}

async function expectReply(client: HarnessClient, tid: number, text: string) {
  await expect(
    (await messageListView(client, tid))
      .locator('[data-testid="assistant-text"]')
      .getByText(text, { exact: true }),
  ).toBeVisible();
}

async function restartedHistory(
  client: HarnessClient,
  backend: TestBackend,
  tid: number,
) {
  client.disconnect();
  await backend.restart();
  await client.reconnect();
  return client.reloadHistory(tid);
}

function cydoItems(
  client: HarnessClient,
  tid: number,
  tool: "Task" | "Ask" | "Answer",
) {
  return client.toolBlocks(tid, `cydo:${tool}`).flatMap((block) =>
    (
      (getCydoTaskResultItems(block.result) ?? []) as {
        status: string;
        tid?: number;
        qid?: number;
        message?: string;
      }[]
    ).map((item) => ({ block, item })),
  );
}

// Pi exposes RPC acceptance separately and echoes the steer before closing its active row.
harnessTest(
  "Pi accepts steering before the run settles",
  { only: ["pi"], because: "Exercises Pi RPC queued receipts and settlement." },
  async ({ client, backend }) => {
    const label = "acceptance";
    const tid = await heldTask(client, label);
    const steer = 'reply with "steer-consumed"';
    const correlation = await acceptedSteer(client, tid, steer);
    release(backend, label);
    const released = await releasedAt(client, tid, label);
    await expectReply(client, tid, "steer-consumed");
    await client.waitForTurnIdle(tid);
    const echo = single(
      echoes(client, tid, correlation),
      "one live steer echo",
    );
    assert.ok(echo.index > released, "steer echoes after release");
    assert.equal(echo.event.is_steering, true);
    const opening = single(
      liveFrames(client, tid, "item/started").filter(
        ({ event, index }) =>
          event.item_type !== "user_message" && index < echo.index,
      ),
      "one assistant row opens before the steering echo",
    );
    const openingFrame = client.frames[opening.index]!;
    const echoFrame = client.frames[echo.index]!;
    assert.ok("seq" in openingFrame && typeof openingFrame.seq === "number");
    assert.ok("seq" in echoFrame && typeof echoFrame.seq === "number");
    const wireEcho = single(
      client.rawFrames.filter(
        (frame): frame is Record<string, unknown> =>
          typeof frame === "object" &&
          frame !== null &&
          "tid" in frame &&
          frame.tid === tid &&
          "seq" in frame &&
          frame.seq === echoFrame.seq &&
          "event" in frame,
      ),
      "one stored steering echo",
    );
    assert.equal(wireEcho.row_base, openingFrame.seq);
    const messages = client.tasks.get(tid)!.messages;
    const userIndex = messages.findIndex(
      (row) => row.type === "user" && row.originSeq === echoFrame.seq,
    );
    const assistantIndex = messages.findIndex(
      (row) => row.type === "assistant" && row.originSeq === openingFrame.seq,
    );
    assert.ok(
      userIndex >= 0 && userIndex < assistantIndex,
      "steering echo precedes the open row",
    );
    const reply = replyAt(client, tid, "steer-consumed");
    assert.ok(reply > echo.index, "reply follows the steer echo");
    expectLiveSequence(client, tid, 0, client.frames.length, [
      `user start: pi hold ${label}`,
      `assistant: Released ${label}`,
      `user start: ${steer}`,
      "assistant: steer-consumed",
      "turn stop",
      "result: completed",
    ]);
    assert.equal(events(client, tid, "turn/result")[0]!.is_error, false);
    expectPrompts(await client.reloadHistory(tid), `pi hold ${label}`, steer);
    await expectReply(client, tid, "steer-consumed");
  },
);

// Pi emits retry notices from its own provider retry loop.
harnessTest(
  "Pi retries a single HTTP 500 and settles successfully",
  { only: ["pi"], because: "Exercises Pi RPC auto_retry notices." },
  async ({ client }) => {
    const tid = await startPiTask(client, "pi", "pi retry once");
    assert.equal((await settled(client, tid, 0)).is_error, false);
    const notice = single(
      liveFrames(client, tid, "agent/notice").filter(
        ({ event }) =>
          event.severity === "warning" && event.subject === "Pi is retrying",
      ),
      "one retry warning",
    );
    assert.ok(
      notice.index <
        single(liveFrames(client, tid, "turn/result"), "one result").index,
      "retry notice precedes settlement",
    );
    assert.equal(providerRequests("pi retry once").length, 2);
    expectLiveSequence(client, tid, 0, client.frames.length, [
      "user start: pi retry once",
      "assistant: Pi retry succeeded",
      "turn stop",
      "result: completed",
    ]);
    await expectReply(client, tid, "Pi retry succeeded");
  },
);

// Pi reports a terminal provider error after its retry budget is exhausted.
harnessTest(
  "Pi settles after repeated HTTP 429 and accepts another prompt",
  {
    only: ["pi"],
    because: "Exercises Pi RPC terminal provider error mapping.",
  },
  async ({ client }) => {
    const tid = await startPiTask(client, "pi", "pi rate limit");
    const result = await settled(client, tid, 0);
    assert.equal(result.is_error, true);
    assert.match(result.errors?.join("\n") ?? "", /\b429\b/);
    assert.equal(providerRequests("pi rate limit").length, 2);
    const settledAt = single(
      liveFrames(client, tid, "turn/result"),
      "one error result",
    ).index;
    for (const subject of ["Pi is retrying", "Pi retries failed"]) {
      const notice = single(
        liveFrames(client, tid, "agent/notice").filter(
          ({ event }) => event.subject === subject,
        ),
        subject,
      );
      assert.ok(notice.index < settledAt, `${subject} precedes settlement`);
    }
    assert.equal(client.tasks.get(tid)?.alive, true);
    expectLiveSequence(client, tid, 0, client.frames.length, [
      "user start: pi rate limit",
      "turn stop",
      "result: unspecified",
    ]);
    await reply(client, tid, "after-rate-limit");
    assert.equal(events(client, tid, "session/init").length, 1);
  },
);

// Pi maps an RPC abort to an interrupted result and keeps the RPC session usable.
harnessTest(
  "Pi stops a held provider reply",
  { only: ["pi"], because: "Exercises Pi RPC abort and subsequent prompt." },
  async ({ client }) => {
    const tid = await heldTask(client, "stop");
    const cursor = client.frames.length;
    client.interrupt(tid);
    assert.equal((await settled(client, tid, 0)).end_reason, "interrupted");
    assertSessionSurvived(client, tid, cursor);
    expectLiveSequence(client, tid, 0, client.frames.length, [
      "user start: pi hold stop",
      "turn stop",
      "result: interrupted",
    ]);
    const followup = client.frames.length;
    await reply(client, tid, "after-stop");
    const result = single(
      liveFrames(client, tid, "turn/result", followup),
      "one follow-up result",
    );
    assert.equal(result.event.end_reason, "completed");
    assert.ok(
      result.index > replyAt(client, tid, "after-stop"),
      "follow-up settles after the live reply",
    );
    assert.ok(
      replyAt(client, tid, "after-stop") >
        interruptedAt(client, tid, cursor, followup),
    );
    assertSessionSurvived(client, tid, cursor);
  },
);

// Pi's extension cancels an in-flight Ask on Stop. CyDo retires the question when the child ends.
harnessTest(
  "Pi stops an in-flight Ask and resumes the child",
  {
    only: ["pi"],
    because: "Exercises Pi extension cancellation and native tool history.",
  },
  async ({ client, backend }) => {
    const { parent, child } = await startPiParent(
      client,
      backend,
      "call task research call ask pi-stop-question",
    );
    const question = await client.waitFor(
      "parent receives the pending Ask",
      () =>
        cydoItems(client, parent, "Task").find(
          ({ item }) => item.status === "question",
        ),
    );
    assert.equal(question.item.tid, child);
    const qid = question.item.qid;
    assert.ok(child && qid);
    const ask = await client.waitFor(
      "child's Ask item",
      () => client.toolBlocks(child, "cydo:Ask")[0],
    );
    const original = single(
      events(client, child, "session/init"),
      "one initial Pi session",
    );
    await client.waitForTurnIdle(parent);
    expectLiveSequence(client, parent, 0, client.frames.length, [
      "user start: call task research call ask pi-stop-question",
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    const beforeStop = client.frames.length;
    client.interrupt(child);
    await client.waitFor("CyDo publishes the interrupted result", () =>
      events(client, child, "turn/result", beforeStop).some(
        (result) => result.end_reason === "interrupted",
      ),
    );

    const nativeResult = piHistoryEntries(historyPathForTask(child)).find(
      (entry) =>
        entry.type === "message" &&
        entry.message.role === "toolResult" &&
        entry.message.toolCallId === ask.itemId,
    );
    assert.ok(nativeResult?.type === "message");
    assert.equal(nativeResult.message.isError, true);
    const closed = await waitForClosure(client, child, beforeStop);
    expectLiveSequence(client, child, 0, closed, [
      "user start: call ask pi-stop-question",
      "turn stop",
      "result: interrupted",
    ]);
    const interrupted = interruptedAt(client, child, beforeStop, closed);
    const failedAsk = single(
      liveFrames(client, child, "item/result", beforeStop, interrupted).filter(
        ({ event }) => event.item_id === ask.itemId && event.is_error,
      ),
      "one live Ask error result",
    );
    assert.ok(
      failedAsk.index < interrupted,
      "Ask error precedes interrupted result",
    );
    assert.ok(
      closed > interrupted,
      "session closes after the interrupted result",
    );
    await client.waitForHistory();
    await client.waitFor(
      "parent receives the closed child's batch results",
      () =>
        liveFrames(client, parent, "item/started", beforeStop).some(
          ({ event }) =>
            event.item_type === "user_message" &&
            event.text?.startsWith("[SYSTEM: Sub-task results]"),
        ),
    );
    await settled(client, parent, beforeStop);
    const batch = [
      "[SYSTEM: Sub-task results]",
      "",
      "A Task batch completed. Its results are below.",
      "",
      "<task_results>",
      JSON.stringify([
        {
          summary: null,
          note: "Read the output file for findings.",
          tid: child,
          status: "success",
        },
      ]),
      "</task_results>",
      "",
      "Continue your work using these results, as you would with a Task tool result.",
      "",
      "[/SYSTEM]",
    ].join("\n");
    expectLiveSequence(client, parent, beforeStop, client.frames.length, [
      `user start: ${batch}`,
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    const beforeAnswer = client.frames.length;
    const answerCorrelation = client.sendMessage(
      parent,
      `call answer ${qid} late-answer-after-stop expect-tool-error`,
    );
    await client.waitFor("terminal cleanup cancels the child's question", () =>
      client
        .toolBlocks(parent, "cydo:Answer")
        .some((block) =>
          extractResultText(block.result?.content)?.includes(
            `Question ${qid} was cancelled`,
          ),
        ),
    );
    await client.waitForTurnIdle(parent);
    expectLiveSequence(client, parent, beforeAnswer, client.frames.length, [
      `user start: call answer ${qid} late-answer-after-stop expect-tool-error`,
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    single(
      echoes(client, parent, answerCorrelation),
      "one live Answer echo with the submitted correlation",
    );
    const cursor = client.frames.length;
    client.resumeTask(child);
    const resumed = await client.waitFor(
      "child resumes its Pi session",
      () => events(client, child, "session/init", cursor)[0],
    );
    assert.equal(resumed.session_id, original.session_id);
    const followup = client.frames.length;
    await reply(client, child, "after-ask-stop");
    expectLiveSequence(client, child, cursor, client.frames.length, [
      'user start: reply with "after-ask-stop"',
      "assistant: after-ask-stop",
      "turn stop",
      "result: completed",
    ]);
    const result = single(
      liveFrames(client, child, "turn/result", followup),
      "one follow-up result",
    );
    assert.equal(result.event.end_reason, "completed");
    assert.ok(
      result.index > replyAt(client, child, "after-ask-stop"),
      "follow-up settles after the live reply",
    );
    assert.equal(events(client, child, "session/init", cursor).length, 1);
  },
);

// Pi resumes the exact existing JSONL session and replays its transcript after restart.
harnessTest(
  "Pi resumes in place and replays the live transcript after restart",
  {
    only: ["pi"],
    because:
      "Exercises Pi exact-path resume and JSONL replay through the reducer.",
  },
  async ({ client, backend }) => {
    const tid = await startPiTask(
      client,
      "pi",
      'reply with "before-pi-resume"',
    );
    assert.equal((await settled(client, tid, 0)).is_error, false);
    const path = historyPathForTask(tid);
    const before = piHistoryEntries(path).length;
    const { sessionId } = lookupTaskSession(tid);
    const closed = await endAndWaitForClosure(client, tid);
    expectLiveSequence(client, tid, 0, closed, [
      'user start: reply with "before-pi-resume"',
      "assistant: before-pi-resume",
      "turn stop",
      "result: completed",
    ]);
    await client.waitForHistory();

    const cursor = client.frames.length;
    client.resumeTask(tid);
    const init = await client.waitFor(
      "Pi session/init after resume",
      () => events(client, tid, "session/init", cursor)[0],
    );
    assert.equal(init.session_id, sessionId);
    await reply(client, tid, "after-pi-resume");
    assert.equal(events(client, tid, "session/init", cursor).length, 1);
    assert.equal(historyPathForTask(tid), path);
    assert.ok(piHistoryEntries(path).length > before);

    const live = transcript(client.tasks.get(tid)!);
    assert.deepEqual(
      live.map(({ role }) => role),
      ["user", "assistant", "user", "assistant"],
    );
    const resumedClosed = await endAndWaitForClosure(client, tid);
    expectLiveSequence(client, tid, cursor, resumedClosed, [
      'user start: reply with "after-pi-resume"',
      "assistant: after-pi-resume",
      "turn stop",
      "result: completed",
    ]);
    assert.deepEqual(
      transcript(await restartedHistory(client, backend, tid)),
      live,
    );
  },
);

function sessionFiles(root: string) {
  const sessions = join(root, "sessions");
  if (!existsSync(sessions)) return [];
  return readdirSync(sessions, { recursive: true, encoding: "utf8" })
    .filter((path) => path.endsWith(".jsonl"))
    .sort();
}

// Pi locates native history in each configured PI_CODING_AGENT_DIR.
harnessTest(
  "Pi keeps configured profiles separate",
  {
    only: ["pi"],
    because: "Exercises Pi profile resolution and same-profile resume gating.",
  },
  async ({ client, backend }) => {
    const altBefore = sessionFiles(altHome);
    const altBytes = altBefore.map((file) =>
      readFileSync(join(altHome, "sessions", file)),
    );
    const main = await startPiTask(client, "pi", 'reply with "main-profile"');
    assert.equal((await settled(client, main, 0)).is_error, false);
    assert.ok(
      historyPathForTask(main).startsWith(join(piHome, "sessions") + "/"),
    );
    assert.deepEqual(sessionFiles(altHome), altBefore);
    assert.deepEqual(
      altBefore.map((file) => readFileSync(join(altHome, "sessions", file))),
      altBytes,
      "turn preserves alternate journal bytes",
    );

    const mainBefore = sessionFiles(piHome);
    const mainBytes = mainBefore.map((file) =>
      readFileSync(join(piHome, "sessions", file)),
    );
    const alt = await startPiTask(
      client,
      "pi-alt",
      'reply with "alternate-profile"',
    );
    assert.equal((await settled(client, alt, 0)).is_error, false);
    const init = events(client, alt, "session/init")[0];
    assert.ok(init);
    const sessionId = init.session_id;
    const altPaths = sessionFiles(altHome);
    assert.equal(altPaths.length, altBefore.length + 1);
    assert.equal(
      altPaths.filter((path) => path.endsWith(`_${sessionId}.jsonl`)).length,
      1,
    );
    assert.deepEqual(sessionFiles(piHome), mainBefore);
    assert.deepEqual(
      mainBefore.map((file) => readFileSync(join(piHome, "sessions", file))),
      mainBytes,
      "turn preserves main journal bytes",
    );

    const altClosed = await endAndWaitForClosure(client, alt);
    expectLiveSequence(client, alt, 0, altClosed, [
      'user start: reply with "alternate-profile"',
      "assistant: alternate-profile",
      "turn stop",
      "result: completed",
    ]);
    const finalAltBytes = altPaths.map((file) =>
      readFileSync(join(altHome, "sessions", file)),
    );
    await reply(client, main, "second-main-profile-turn");
    assert.deepEqual(sessionFiles(altHome), altPaths);
    assert.deepEqual(
      altPaths.map((file) => readFileSync(join(altHome, "sessions", file))),
      finalAltBytes,
      "main turn preserves existing alternate journal bytes",
    );
    const mainClosed = await endAndWaitForClosure(client, main);
    expectLiveSequence(client, main, 0, mainClosed, [
      'user start: reply with "main-profile"',
      "assistant: main-profile",
      "turn stop",
      "result: completed",
      'user start: reply with "second-main-profile-turn"',
      "assistant: second-main-profile-turn",
      "turn stop",
      "result: completed",
    ]);
    const correlation = client.setAgentName(main, "pi-alt");
    const rejection = await client.waitFor(
      "cross-profile agent change rejected",
      () =>
        client.frames.find(
          (frame) =>
            "type" in frame &&
            frame.type === "task_write_result" &&
            frame.correlation_id === correlation,
        ),
    );
    assert.ok("type" in rejection && rejection.type === "task_write_result");
    assert.match(
      rejection.error ?? "",
      /native history in a different location/,
    );
    assert.equal((await client.waitForTaskDetails(main)).agentName, "pi");

    const altHistory = await restartedHistory(client, backend, alt);
    const rows = transcript(altHistory);
    assert.deepEqual(
      rows.map(({ role }) => role),
      ["user", "assistant"],
      "the alternate profile's cold replay contains the prompt and reply",
    );
    assert.ok(rows[0]!.text.endsWith('reply with "alternate-profile"'));
    assert.equal(rows[1]!.text, "alternate-profile");
  },
);

// Pi encodes the task worktree into its native session directory.
harnessTest(
  "Pi runs Bash and stores its history in the task worktree context",
  {
    only: ["pi"],
    because: "Exercises Pi Bash and worktree-specific session placement.",
  },
  async ({ client, backend }) => {
    const { parent, child } = await startPiParent(
      client,
      backend,
      "call task spike run command pwd",
    );
    const tid = child;
    assert.equal(client.tasks.get(tid)!.taskType, "spike");
    assert.equal((await settled(client, tid, 0)).is_error, false);
    expectLiveSequence(client, tid, 0, client.frames.length, [
      "user start: run command pwd",
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    const init = events(client, tid, "session/init")[0]!;
    const cwd = init.cwd;
    assert.notEqual(cwd, backend.wsDir);
    assert.ok(existsSync(join(cwd, ".git")), `Expected Git worktree at ${cwd}`);
    assert.equal(
      extractResultText(
        client.toolBlocks(tid, "pi/bash")[0]?.result?.content,
      )?.trim(),
      cwd,
    );
    const path = historyPathForTask(tid);
    assert.equal(
      dirname(path),
      join(piHome, "sessions", `--${cwd.slice(1).replace(/[/\\:]/g, "-")}--`),
    );
    await client.waitForTurnIdle(parent);
    expectLiveSequence(client, parent, 0, client.frames.length, [
      "user start: call task spike run command pwd",
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    const header = JSON.parse(readFileSync(path, "utf8").split("\n", 1)[0]!);
    assert.equal(header.cwd, cwd);
  },
);

// Pi's extension must register CyDo calls with Pi's native tool identifier.
harnessTest(
  "Pi completes Task, Ask and Answer with the native tool call ID",
  {
    only: ["pi"],
    because:
      "Exercises Pi extension _meta.callId forwarding through CyDo's MCP bridge.",
  },
  async ({ client, backend }) => {
    const { parent, child } = await startPiParent(
      client,
      backend,
      "call task research call ask pi-round-trip-question",
    );
    const { block, item } = await client.waitFor(
      "Task returns the child's question",
      () =>
        cydoItems(client, parent, "Task").find(
          ({ item }) =>
            item.status === "question" &&
            item.message === "pi-round-trip-question",
        ),
    );
    assert.equal(item.tid, child);
    assert.ok(child && item.qid);
    const spawn = single(
      liveFrames(client, parent, "cydo/item_enriched").filter(
        ({ event }) =>
          event.item_id === block.itemId &&
          event.spawned_child?.child_tid === child,
      ),
      "Task enrichment uses the live Task item ID",
    );
    await client.waitForTurnIdle(parent);
    assert.ok(
      spawn.index <
        single(liveFrames(client, parent, "turn/result"), "parent Task result")
          .index,
      "Task enrichment precedes settlement",
    );
    expectLiveSequence(client, parent, 0, client.frames.length, [
      "user start: call task research call ask pi-round-trip-question",
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    const ask = single(client.toolBlocks(child, "cydo:Ask"), "one Ask item");
    await client.waitFor("Ask enrichment uses the live Ask item ID", () =>
      liveFrames(client, child, "cydo/item_enriched").some(
        ({ event }) =>
          event.item_id === ask.itemId && event.target_tid === parent,
      ),
    );
    const result = piHistoryEntries(historyPathForTask(parent)).find(
      (entry) =>
        entry.type === "message" &&
        entry.message.role === "toolResult" &&
        entry.message.toolCallId === block.itemId,
    );
    assert.ok(result, "Pi persisted the Task tool result under CyDo's item ID");
    const beforeAnswer = client.frames.length;
    const answerCorrelation = client.sendMessage(
      parent,
      `call answer ${item.qid} pi-round-trip-answer`,
    );
    await client.waitFor("Answer enrichment uses the live Answer item ID", () =>
      liveFrames(client, parent, "cydo/item_enriched").some(
        ({ event }) =>
          event.target_tid === child &&
          client
            .toolBlocks(parent, "cydo:Answer")
            .some((answer) => answer.itemId === event.item_id),
      ),
    );
    await client.waitFor("child receives the answer", () =>
      cydoItems(client, child, "Ask").some(
        ({ item }) =>
          item.status === "answered" &&
          item.message?.includes("pi-round-trip-answer"),
      ),
    );
    await client.waitFor(
      "child completes",
      () => client.tasks.get(child)?.status === "completed",
    );
    await client.waitForTurnIdle(parent);
    expectLiveSequence(client, parent, beforeAnswer, client.frames.length, [
      `user start: call answer ${item.qid} pi-round-trip-answer`,
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
    single(
      echoes(client, parent, answerCorrelation),
      "one live Answer echo with the submitted correlation",
    );
    expectLiveSequence(client, child, 0, client.frames.length, [
      "user start: call ask pi-round-trip-question",
      "assistant: Done.",
      "turn stop",
      "result: completed",
    ]);
  },
);

// Pi's history capabilities and thinking levels differ from the other drivers.
harnessTest(
  "Pi gates history mutations and applies its model alias and effort",
  {
    only: ["pi"],
    because:
      "Exercises Pi history capabilities and RPC thinking-level clamping.",
  },
  async ({ client }) => {
    const tid = await startPiTask(client, "pi", 'reply with "pi-model-probe"');
    const capture = await providerRequest(
      client,
      'reply with "pi-model-probe"',
    );
    assert.equal(capture.model, "claude-opus-4-6");
    expectPiProviderTools(capture, [
      "bash",
      "read",
      "edit",
      "write",
      "mcp__cydo__Task",
    ]);
    assert.equal((await settled(client, tid, 0)).is_error, false);
    expectLiveSequence(client, tid, 0, client.frames.length, [
      'user start: reply with "pi-model-probe"',
      "assistant: pi-model-probe",
      "turn stop",
      "result: completed",
    ]);
    const capabilities = client.frames.flatMap((frame) =>
      "type" in frame &&
      frame.type === "history_operations" &&
      frame.tid === tid
        ? [frame.history_operations]
        : [],
    );
    assert.ok(capabilities.length > 0, "Pi advertises history capabilities");
    for (const operations of capabilities) {
      assert.deepEqual(operations.fork, {});
      assert.deepEqual(operations.undo, {});
    }
    const refusals = client.tasks.get(tid)?.actionRefusals;
    assert.equal(
      refusals?.edit_message,
      "This agent does not support editing messages",
    );
    assert.equal(
      refusals?.edit_raw_event,
      "This agent does not support editing raw events",
    );
    assert.equal(capture.effort, "max");
    for (const task of [
      client.tasks.get(tid),
      await client.reloadHistory(tid),
    ]) {
      assert.equal(task?.liveModel?.status, "synced");
      assert.equal(task.liveModel.model, "anthropic/claude-opus-4-6");
      assert.equal(task.liveModel.effort, "max");
    }
    assert.ok(
      events(client, tid, "agent/notice").some(
        (notice) =>
          notice.subject === "Pi applied a different thinking level" &&
          notice.body.includes("thinking level max") &&
          notice.body.includes("requested xhigh"),
      ),
    );
  },
);

// Pi retains queued steers across abort; CyDo redelivers them with attachments.
harnessTest(
  "Pi redelivers queued steers in order with the original image after Stop",
  {
    only: ["pi"],
    because: "Exercises Pi RPC queue clearing and image redelivery.",
  },
  async ({ client, backend }) => {
    const tid = await heldTask(client, "stop-image");
    const first = "pi hold redriven-image";
    const second = 'reply with "after-redriven-image"';
    const id = crypto.randomUUID();
    await client.uploadDraftImage(
      tid,
      id,
      "redrive.png",
      "image/png",
      Uint8Array.from(Buffer.from(png, "base64")),
    );
    const c1 = await acceptedSteer(client, tid, first, [
      { type: "draft_image", id },
    ]);
    const c2 = await acceptedSteer(client, tid, second);
    const cursor = client.frames.length;
    client.interrupt(tid);
    await providerRequest(client, first);
    await client.waitFor(
      "CyDo publishes the interrupted result and redriven turn",
      () =>
        events(client, tid, "turn/result").length > 0 &&
        events(client, tid, "turn/working").length >= 2 &&
        echoes(client, tid, c1).length > 0,
    );
    const interrupted = interruptedAt(client, tid, cursor);
    const echo = single(echoes(client, tid, c1), "one first redriven echo");
    assert.ok(echo.index > interrupted, "first steer echoes after Stop");
    assert.equal(
      echoes(client, tid, c2).length,
      0,
      "second steer waits for release",
    );
    const image = echo.event.content?.find((part) => part.type === "image");
    assert.ok(image);
    assert.equal(image.data, png);
    assert.equal(image.media_type, "image/png");
    assert.equal(client.tasks.get(tid)!.turnWorking, true);
    assert.equal(events(client, tid, "turn/working").length, 2);
    release(backend, "redriven-image");
    await expectReply(client, tid, "after-redriven-image");
    await client.waitForTurnIdle(tid);
    const released = await releasedAt(client, tid, "redriven-image");
    assert.equal(
      single(echoes(client, tid, c1), "one first redriven echo").index,
      echo.index,
    );
    assert.ok(
      single(echoes(client, tid, c2), "one second redriven echo").index >
        released,
      "second steer echoes after release",
    );
    const results = liveFrames(client, tid, "turn/result");
    assert.deepEqual(
      results.map(({ event }) => event.end_reason),
      ["interrupted", "completed"],
    );
    const completed = results[1]!;
    assert.equal(completed.event.is_error, false);
    assert.ok(
      completed.index > replyAt(client, tid, "after-redriven-image"),
      "redriven turn settles after the final live reply",
    );

    expectLiveSequence(client, tid, 0, client.frames.length, [
      "user start: pi hold stop-image",
      "turn stop",
      "result: interrupted",
      `user start: ${first}`,
      "assistant: Released redriven-image",
      `user start: ${second}`,
      "assistant: after-redriven-image",
      "turn stop",
      "result: completed",
    ]);
    assertSessionSurvived(client, tid, cursor);
    expectPrompts(client.tasks.get(tid)!, "pi hold stop-image", first, second);
    expectPrompts(
      await client.reloadHistory(tid),
      "pi hold stop-image",
      first,
      second,
    );

    const images = piHistoryEntries(historyPathForTask(tid)).flatMap((entry) =>
      entry.type === "message" &&
      entry.message.role === "user" &&
      Array.isArray(entry.message.content)
        ? entry.message.content.filter(
            (block: { type: string }) => block.type === "image",
          )
        : [],
    );
    assert.deepEqual(images, [
      { type: "image", data: png, mimeType: "image/png" },
    ]);
  },
);

// Pi's graceful End waits for the run that redelivers accepted steers after Stop.
harnessTest(
  "Pi finishes redriven work before honoring End after Stop",
  {
    only: ["pi"],
    because: "Exercises Pi finishTurn after an aborted run with queued input.",
  },
  async ({ client, backend }) => {
    const gate = join(backend.wsDir, "pi-clear-queue");
    writeFileSync(gate, "");
    const tid = await heldTask(client, "stop-end");
    const steer = "pi hold before-end";
    const correlation = await acceptedSteer(client, tid, steer);
    const cursor = client.frames.length;
    try {
      client.interrupt(tid);
      await client.waitFor("Pi replies to clear_queue", () =>
        existsSync(`${gate}.ready`),
      );
      client.closeStdin(tid);
      await client.waitFor(
        "CyDo records End",
        () => client.tasks.get(tid)?.endRequested === true,
      );
      // A repeated End starts closing if the first is waiting for a turn.
      if (!client.tasks.get(tid)!.ending) client.closeStdin(tid);
      await client.waitFor(
        "Pi enters finishTurn before receiving the clear_queue reply",
        () => client.tasks.get(tid)?.ending === true,
      );
    } finally {
      unlinkSync(gate);
    }
    await providerRequest(client, steer);
    await client.waitFor(
      "End is pending while Pi redrives the steer",
      () =>
        client.tasks.get(tid)?.alive === true &&
        client.tasks.get(tid)?.endRequested === true &&
        echoes(client, tid, correlation).length > 0,
    );
    const interrupted = interruptedAt(client, tid, cursor);
    const echo = single(echoes(client, tid, correlation), "one redriven echo");
    assert.ok(echo.index > interrupted, "steer echoes after Stop");
    assertSessionSurvived(client, tid, cursor);
    release(backend, "before-end");
    const released = await releasedAt(client, tid, "before-end");
    assert.ok(echo.index < released, "steer echo precedes released reply");
    const boundary = await waitForClosure(client, tid, cursor);
    const results = liveFrames(client, tid, "turn/result", cursor, boundary);
    assert.deepEqual(
      results.map(({ event }) => event.end_reason),
      ["interrupted", "completed"],
    );
    assert.equal(results[1]!.event.is_error, false);
    assert.ok(
      released < results[1]!.index,
      "live reply precedes completed result",
    );
    assert.deepEqual(events(client, tid, "session/init", cursor), []);
    expectLiveSequence(client, tid, 0, boundary, [
      "user start: pi hold stop-end",
      "turn stop",
      "result: interrupted",
      `user start: ${steer}`,
      "assistant: Released before-end",
      "turn stop",
      "result: completed",
    ]);
    const history = await client.reloadHistory(tid);
    expectPrompts(history, "pi hold stop-end", steer);
    await expectReply(client, tid, "Released before-end");
  },
);

// Pi's history must preserve every consumed steer in RPC queue order.
harnessTest(
  "Pi reload shows every queued steer once and in order",
  {
    only: ["pi"],
    because: "Exercises Pi queue delivery order across native JSONL replay.",
  },
  async ({ client, backend }) => {
    const tid = await heldTask(client, "reload-order");
    const steers = [
      "pi-steer-alpha",
      "pi-steer-bravo",
      'reply with "pi-steer-charlie"',
    ];
    const correlations: string[] = [];
    for (const steer of steers)
      correlations.push(await acceptedSteer(client, tid, steer));
    release(backend, "reload-order");
    let previous = await releasedAt(client, tid, "reload-order");
    await expectReply(client, tid, "pi-steer-charlie");
    await client.waitForTurnIdle(tid);
    for (const correlation of correlations) {
      const echo = single(
        echoes(client, tid, correlation),
        "one live echo per steer",
      );
      assert.ok(echo.index > previous, "steer echoes in order after release");
      previous = echo.index;
    }
    assert.ok(replyAt(client, tid, "pi-steer-charlie") > previous);
    expectLiveSequence(client, tid, 0, client.frames.length, [
      "user start: pi hold reload-order",
      "assistant: Released reload-order",
      "user start: pi-steer-alpha",
      "assistant: pi-steer-alpha",
      "user start: pi-steer-bravo",
      "assistant: pi-steer-bravo",
      'user start: reply with "pi-steer-charlie"',
      "assistant: pi-steer-charlie",
      "turn stop",
      "result: completed",
    ]);
    expectPrompts(
      await client.reloadHistory(tid),
      "pi hold reload-order",
      ...steers,
    );
    for (const prompt of steers) {
      await expect(
        (await messageListView(client, tid)).locator(".user-message", {
          hasText: prompt,
        }),
      ).toBeVisible();
    }
  },
);

// Kill recovers Pi's accepted but unconsumed steering as an input draft.
harnessTest(
  "Pi Kill restores undelivered steering to the composer",
  {
    only: ["pi"],
    because:
      "Exercises correlation-based draft recovery for Pi's unconsumed queue.",
  },
  async ({ client, backend }) => {
    const tid = await heldTask(client, "kill-draft");
    const steer = "pi-undelivered-draft";
    const correlation = await acceptedSteer(client, tid, steer);
    const beforeKill = client.frames.length;
    client.killTask(tid, "task");
    const history = await client.waitFor(
      "Kill reload restores the queued draft",
      () => {
        const task = client.tasks.get(tid)!;
        return (
          !task.alive &&
          task.recoveredDrafts.some(({ text }) => text === steer) &&
          task
        );
      },
    );
    assert.equal(
      echoes(client, tid, correlation).length,
      0,
      "Kill never echoes the queued steer",
    );
    const closed = await waitForClosure(client, tid, beforeKill);
    expectLiveSequence(client, tid, 0, closed, [
      "user start: pi hold kill-draft",
    ]);
    const reloaded = await restartedHistory(client, backend, tid);
    for (const state of [history, reloaded]) {
      expectPrompts(state, "pi hold kill-draft");
      assert.ok(
        !state.messages.some(
          (message) =>
            message.type === "user" &&
            canonicalUserTextFromDisplayMessage(message) === steer,
        ),
        "The undelivered steer belongs in the composer only",
      );
    }
  },
);
