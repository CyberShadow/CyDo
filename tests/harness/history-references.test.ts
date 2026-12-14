import assert from "node:assert/strict";
import { existsSync, rmSync, writeFileSync } from "node:fs";
import { HarnessClient } from "../../web/src/headless/client";
import type {
  AgnosticEvent,
  TaskEventSeqEnvelope,
  SequencedUserReceipt,
} from "../../web/src/protocol";
import { createWireReferenceChecker } from "../../web/src/testing/wireReferenceChecker";
import { harnessTest } from "../lib/harness";
import { claudeHasEnqueued } from "../lib/history";

type StoredFrame =
  | (Omit<TaskEventSeqEnvelope, "ts"> & {
      unconfirmedUserEvent?: never;
    } & Partial<Pick<SequencedUserReceipt, "browser_nonce" | "native_uuid">>)
  | (SequencedUserReceipt & { event?: never } & Partial<
        Pick<
          TaskEventSeqEnvelope,
          "anchor_base" | "launcher_base" | "row_base" | "echo_pending" | "confirmed_bases"
        >
      >);

function storedFrames(frames: readonly Record<string, unknown>[]) {
  const envelopes = frames.filter(
    (frame) =>
      frame.type === undefined &&
      ("event" in frame || "unconfirmedUserEvent" in frame),
  );
  return envelopes.filter((frame) => {
    const { seq } = frame;
    const eventType = (frame.event as AgnosticEvent | undefined)?.type;
    if (
      seq === undefined &&
      (eventType === "session/status" || eventType === "turn/working")
    ) {
      assert.ok(!Object.hasOwn(frame, "base"), `${eventType}: unexpected base`);
      assert.ok(
        !Object.hasOwn(frame, "anchor_base"),
        `${eventType}: unexpected anchor_base`,
      );
      return false;
    }
    assert.ok(
      typeof seq === "number" && Number.isSafeInteger(seq) && seq >= 0,
      `${eventType ?? "receipt"}: invalid or missing seq`,
    );
    return true;
  }) as StoredFrame[];
}

function taskWireFrames(client: HarnessClient, tid: number, cursor = 0) {
  return client.rawFrames
    .slice(cursor)
    .filter(
      (frame): frame is Record<string, unknown> =>
        typeof frame === "object" &&
        frame !== null &&
        "tid" in frame &&
        frame.tid === tid,
    );
}

function expectBrowserNonceLink(receipt: StoredFrame, echo: StoredFrame) {
  if (
    receipt.unconfirmedUserEvent &&
    receipt.browser_nonce !== undefined &&
    echo.event?.type === "item/started" &&
    echo.event.item_type === "user_message"
  ) {
    assert.equal(
      echo.event.browser_nonce,
      receipt.browser_nonce,
      `browser nonce at seq ${echo.seq}`,
    );
  }
}

function expectWireReferences(
  frames: StoredFrame[],
  driver: string | undefined,
) {
  const checker = createWireReferenceChecker(driver);
  for (const frame of frames) checker.check(frame);
}

function expectBase(
  dependent: StoredFrame | undefined,
  predecessor: StoredFrame | null,
  label: string,
) {
  assert.ok(dependent, `missing ${label}`);
  assert.equal(dependent.base, predecessor?.seq ?? null, label);
  if (predecessor) assert.ok(predecessor.seq < dependent.seq, label);
}

function expectToolReferences(frames: StoredFrame[], tool: StoredFrame) {
  assert.ok(
    tool.event?.type === "item/started" && tool.event.item_type === "tool_use",
  );
  assert.equal(tool.base, undefined);
  const itemId = tool.event.item_id;
  const mutations = frames.filter(
    ({ event }) =>
      (event?.type === "item/completed" ||
        event?.type === "item/result" ||
        event?.type === "item/delta" ||
        event?.type === "item/permission" ||
        event?.type === "item/denied" ||
        event?.type === "item/abandoned" ||
        event?.type === "cydo/item_enriched") &&
      event.item_id === itemId,
  );
  for (const type of ["item/completed", "item/result"])
    assert.ok(
      mutations.some(({ event }) => event?.type === type),
      `missing ${type} for ${itemId}`,
    );
  for (const frame of mutations) {
    // A hook can answer before the fixture's single start of this tool.
    const expected =
      frame.event?.type === "item/permission" && frame.seq < tool.seq
        ? null
        : tool;
    expectBase(frame, expected, `${frame.event?.type} for ${itemId}`);
  }
}

async function checkReplay(client: HarnessClient, tid: number) {
  await client.waitForHistory();
  const cursor = client.rawFrames.length;
  await client.reloadHistory(tid);
  const frames = taskWireFrames(client, tid, cursor);
  const start = frames.findIndex(
    (frame) => frame.type === "task_history_start",
  );
  const end = frames.findIndex((frame) => frame.type === "task_history_end");
  assert.ok(start >= 0 && end > start, "history replay markers");
  assert.ok(end > start + 1, "history replay includes task state");
  assert.equal(frames[end - 1]!.type, "task_state");
  const rows = frames.slice(start + 1, end - 1);
  const events = storedFrames(rows);
  assert.equal(events.length, rows.length, "only sequenced rows precede task state");
  assert.equal(events.length, frames[start]!.total);
  assert.equal(events.length, frames[start]!.history_length);
  assert.deepEqual(
    events.map(({ seq }) => seq),
    events.map((_, seq) => seq),
  );
  assert.ok(
    events.some(
      ({ event }) =>
        event?.type === "item/started" && event.item_type === "tool_use",
    ),
    "replayed tool call",
  );
  // Omitted buffered frames arrive live after the replay terminator. Their
  // predecessors may be in the replay prefix.
  const tail = storedFrames(frames.slice(end + 1));
  expectWireReferences([...events, ...tail], client.tasks.get(tid)?.driver);
  return events;
}

function userHasText(event: AgnosticEvent | undefined, text: string) {
  return (
    event?.type === "item/started" &&
    event.item_type === "user_message" &&
    event.content?.some(
      (block) => block.type === "text" && block.text?.includes(text),
    )
  );
}

function expectReceiptEcho(frames: StoredFrame[], prompt: string) {
  const receipt = frames.find(({ unconfirmedUserEvent }) =>
    userHasText(unconfirmedUserEvent, prompt),
  );
  assert.ok(receipt, `missing receipt for ${prompt}`);
  const echo = frames.find(
    ({ event }) =>
      event?.type === "item/started" &&
      !event.pending &&
      userHasText(event, prompt),
  );
  assert.ok(echo, `missing echo for ${prompt}`);
  expectBrowserNonceLink(receipt, echo);
  if (receipt.seq < echo.seq) {
    expectBase(receipt, null, `receipt for ${prompt}`);
    expectBase(echo, receipt, `echo for ${prompt}`);
  } else {
    expectBase(echo, null, `echo for ${prompt}`);
    expectBase(receipt, echo, `receipt for ${prompt}`);
  }
}

// These fixtures exercise one foreground scope without abandoned blocks.
function expectForegroundRowReferences(frames: StoredFrame[]) {
  let openRow: number | null = null;
  let closedRow = false;
  for (const { event, seq, row_base } of frames) {
    const label = `${event?.type} at seq ${seq}`;
    switch (event?.type) {
      case "item/started":
        if (event.parent_tool_use_id) break;
        if (event.item_type === "user_message") {
          assert.equal(
            row_base,
            event.is_meta ? undefined : (openRow ?? undefined),
            label,
          );
        } else {
          openRow ??= seq;
          assert.equal(row_base, openRow, label);
        }
        break;
      case "turn/stop":
        if (event.parent_tool_use_id) break;
        assert.equal(row_base, openRow, label);
        closedRow ||= openRow !== null;
        openRow = null;
        break;
      case "turn/result":
        assert.equal(row_base, openRow, label);
        closedRow ||= openRow !== null;
        openRow = null;
        break;
    }
  }
  assert.ok(closedRow, "a stop or result names a foreground row");
}

function expectBaseline(frames: StoredFrame[]) {
  const tools = frames.filter(
    ({ event }) =>
      event?.type === "item/started" && event.item_type === "tool_use",
  );
  assert.equal(tools.length, 1, "the baseline has one tool start");
  expectToolReferences(frames, tools[0]!);
  expectForegroundRowReferences(frames);
  expectReceiptEcho(frames, "run command echo reference-tool");
}

harnessTest(
  "requires subscription before sending and replays before the atomic first receipt",
  {},
  async ({ client, agentType }) => {
    const prompt = 'Please reply with "subscription-ready"';
    const correlation_id = crypto.randomUUID();
    client["send"]({
      type: "create_task",
      agent_name: agentType,
      entry_point: "agentic",
      workspace: "local",
      project_path: "/tmp/cydo-test-workspace",
      correlation_id,
      content: [{ type: "text", text: prompt }],
    });
    const tid = await client.waitFor("legacy atomic task creation", () => {
      for (const frame of client.frames)
        if (
          "type" in frame &&
          frame.type === "task_created" &&
          frame.correlation_id === correlation_id
        )
          return frame.tid;
      return undefined;
    });
    const originFrames = () => taskWireFrames(client, tid);
    await client.waitFor("first receipt", () =>
      originFrames().find((frame) => "unconfirmedUserEvent" in frame),
    );
    const opening = originFrames();
    const start = opening.findIndex(
      ({ type }) => type === "task_history_start",
    );
    const end = opening.findIndex(({ type }) => type === "task_history_end");
    const receipt = opening.findIndex(
      (frame) => "unconfirmedUserEvent" in frame,
    );
    assert.ok(start >= 0 && start < end && end < receipt);
    assert.equal(
      client.sentFrames.some(({ type }) => type === "request_history"),
      false,
    );

    const other = new HarnessClient();
    try {
      await other.waitForTaskList();
      const rejectedText = "Unsubscribed message must never be stored";
      const nonce = crypto.randomUUID();
      other["send"]({
        type: "message",
        tid,
        correlation_id: nonce,
        content: [{ type: "text", text: rejectedText }],
      });
      const rejection = await other.waitForOne("unsubscribed rejection", () =>
        taskWireFrames(other, tid).filter(
          (frame) =>
            frame.type === "cydo/submission_rejected" &&
            frame.correlation_id === nonce,
        ),
      );
      assert.equal(
        rejection.reason,
        "Request task history before sending a message",
      );

      const cursor = other.rawFrames.length;
      await other.reloadHistory(tid);
      const frames = storedFrames(taskWireFrames(other, tid, cursor));
      assert.ok(
        frames.some(({ unconfirmedUserEvent }) =>
          userHasText(unconfirmedUserEvent, prompt),
        ),
      );
      assert.ok(
        frames.every(
          ({ event, unconfirmedUserEvent, browser_nonce }) =>
            browser_nonce !== nonce &&
            !userHasText(event ?? unconfirmedUserEvent, rejectedText),
        ),
      );
      other.assertHealthy();
    } finally {
      other.close();
    }
  },
);

harnessTest(
  "tool events name their bases live and in a full replay",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(
      agentType,
      "run command echo reference-tool",
    );
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((row) => row.type === "assistant"),
    );

    if (agentType === "claude") {
      await client.waitFor("Claude publishes a sequenced boundary patch", () =>
        storedFrames(taskWireFrames(client, tid)).find(
          ({ event }) => event?.type === "cydo/boundary_patch",
        ),
      );
    }
    const live = storedFrames(taskWireFrames(client, tid));
    expectWireReferences(live, agentType);
    expectBaseline(live);
    expectBaseline(await checkReplay(client, tid));
  },
);

// Claude drains queued prompts after the API message and tool batch finish.
// Codex drains steering between model requests, after token usage closes the row.
// Copilot and agy queue submissions until idle. Pi has its own live steering cell.
harnessTest(
  "background and busy-turn submissions name their history bases",
  {
    only: ["claude", "codex"],
    because: "Exercises detached Bash and quick-yield command lifecycles.",
  },
  async ({ client, agentType }) => {
    const release = `/tmp/cydo-references-${crypto.randomUUID()}`;
    const foregroundRelease = `${release}-foreground`;
    const background =
      agentType === "claude"
        ? "run detached command"
        : "run quick-yield command";
    const backgroundPrompt = `${background} mkfifo ${release} && read line < ${release} && echo reference-background`;
    const tid = await client.createTask(agentType, backgroundPrompt);
    const live = () => storedFrames(taskWireFrames(client, tid));
    try {
      await client.waitFor("background command ready", () =>
        existsSync(release),
      );
      const launcher = await client.waitFor("background tool published", () =>
        live().find(
          ({ event }) =>
            event?.type === "item/started" && event.item_type === "tool_use",
        ),
      );
      assert.ok(launcher.event?.type === "item/started");
      const launcherId = launcher.event.item_id;
      if (agentType === "codex") {
        await client.waitFor("quick-yield turn result", () =>
          live().find(({ event }) => event?.type === "turn/result"),
        );
        await client.waitForTurnIdle(tid);
        assert.ok(
          !live().some(
            ({ event }) =>
              event?.type === "item/completed" && event.item_id === launcherId,
          ),
          "the quick-yield command is still blocked after its turn",
        );
      }
      writeFileSync(release, "release\n");
      if (agentType === "claude") {
        const started = await client.waitFor("detached run start", () =>
          live().find(
            ({ event }) =>
              event?.type === "task/started" &&
              event.tool_use_id === launcherId,
          ),
        );
        assert.ok(started.event?.type === "task/started");
        expectBase(started, launcher, "detached run start");
        const { task_id: taskId, run_id: runId } = started.event;
        const notification = await client.waitFor(
          "detached run notification",
          () =>
            live().find(
              ({ event }) =>
                event?.type === "task/notification" &&
                event.task_id === taskId &&
                event.run_id === runId,
            ),
        );
        expectBase(
          notification,
          null,
          "detached run notification standalone start",
        );
        assert.equal(notification.launcher_base, launcher.seq);
        const updated = live().find(
          ({ event }) =>
            event?.type === "task/updated" &&
            event.task_id === taskId &&
            event.run_id === runId,
        );
        expectBase(updated, launcher, "detached run update");
      } else {
        const completion = await client.waitFor(
          "quick-yield command completed",
          () =>
            live().find(
              ({ event }) =>
                event?.type === "item/completed" &&
                event.item_id === launcherId &&
                event.output?.includes("reference-background"),
            ),
        );
        expectBase(completion, launcher, "quick-yield completion");
      }
      await client.waitForTurnIdle(tid);

      const steer = 'reply with "reference-steered"';
      const queued = 'reply with "reference-queued"';
      async function sendWhileBlocked(prompt: string) {
        const cursor = client.rawFrames.length;
        const frames = () => storedFrames(taskWireFrames(client, tid, cursor));
        client.sendMessage(
          tid,
          `run command while [ ! -f ${foregroundRelease} ]; do sleep 0.1; done`,
        );
        const tool = await client.waitFor("foreground tool published", () =>
          frames().find(
            ({ event }) =>
              event?.type === "item/started" && event.item_type === "tool_use",
          ),
        );
        client.sendMessage(tid, prompt);
        const receipt = await client.waitFor(`receipt for ${prompt}`, () =>
          frames().find(({ unconfirmedUserEvent }) =>
            userHasText(unconfirmedUserEvent, prompt),
          ),
        );
        if (agentType === "claude")
          await client.waitFor(`Claude enqueues ${prompt}`, () =>
            claudeHasEnqueued(tid, prompt),
          );
        return { receipt, frames, tool };
      }

      const steering = await sendWhileBlocked(steer);
      writeFileSync(foregroundRelease, "");
      const steered = await client.waitFor("steering echo", () =>
        steering.frames().find(({ event }) => userHasText(event, steer)),
      );
      assert.ok(
        steered.event?.type === "item/started" && !steered.event.pending,
      );
      expectBase(steered, steering.receipt, "live steering echo");
      if (agentType === "claude") assert.equal(steered.event.is_steering, true);
      const close = steering.frames().find(
        ({ event, seq }) =>
          event?.type === "turn/stop" &&
          !event.parent_tool_use_id &&
          steering.tool.seq < seq &&
          seq < steered.seq,
      );
      assert.ok(close, "the tool row closes before the steering echo");
      assert.equal(close.row_base, steering.tool.row_base);
      assert.equal(steered.row_base, undefined, "steering echo appends");
      const precedingRows = client.tasks.get(tid)!.messages.filter(
        (row) => row.originSeq !== undefined && row.originSeq <= steered.seq,
      );
      const last = precedingRows.at(-1);
      assert.ok(last?.type === "user" && last.originSeq === steered.seq);

      await client.waitFor("steered turn result", () =>
        steering
          .frames()
          .find(
            ({ event, seq }) =>
              event?.type === "turn/result" && seq > steered.seq,
          ),
      );
      await client.waitForTurnIdle(tid);

      if (agentType === "claude") {
        // Interrupt rather than finish the tool so the native queue opens a
        // new turn instead of absorbing this prompt into the current one.
        rmSync(foregroundRelease);
        const queue = await sendWhileBlocked(queued);
        client.interrupt(tid);
        const opener = await client.waitFor("queued turn opener", () =>
          queue.frames().find(({ event }) => userHasText(event, queued)),
        );
        const interrupted = queue
          .frames()
          .find(
            ({ event, seq }) =>
              event?.type === "turn/result" &&
              event.end_reason === "interrupted" &&
              seq > queue.receipt.seq &&
              seq < opener.seq,
          );
        assert.ok(
          interrupted,
          "queued turn opens after interrupting the tool turn",
        );
        assert.ok(
          opener.event?.type === "item/started" && !opener.event.pending,
        );
        assert.ok(!opener.event.is_steering);
        expectBase(opener, queue.receipt, "live queued turn opener");
        assert.equal(opener.event.is_replay, true, "queued replay opener");
        assert.equal(opener.echo_pending, true, "queued replay echo");
        const assistant = await client.waitFor("queued turn assistant start", () =>
          queue.frames().find(
            ({ event, seq }) =>
              seq > opener.seq &&
              event?.type === "item/started" &&
              !event.parent_tool_use_id &&
              !event.is_sidechain &&
              ["text", "thinking", "tool_use"].includes(event.item_type),
          ),
        );
        assert.deepEqual(assistant.confirmed_bases, [opener.seq]);
        await client.waitFor("queued turn result", () =>
          queue
            .frames()
            .find(
              ({ event, seq }) =>
                event?.type === "turn/result" && seq > opener.seq,
            ),
        );
        await client.waitForTurnIdle(tid);
        expectToolReferences(queue.frames(), queue.tool);
      }

      expectWireReferences(live(), agentType);
      expectReceiptEcho(live(), backgroundPrompt);
      expectToolReferences(live(), launcher);
      expectToolReferences(steering.frames(), steering.tool);
      expectForegroundRowReferences(steering.frames());
      if (agentType === "claude") {
        client.killTask(tid, "task");
        await client.waitFor(
          "native session exit",
          () => !client.tasks.get(tid)?.alive,
        );
      }
      const replay = await checkReplay(client, tid);
      if (agentType === "codex") {
        expectReceiptEcho(replay, backgroundPrompt);
        expectReceiptEcho(replay, steer);
        expectToolReferences(replay, replay[launcher.seq]!);
        expectToolReferences(replay, replay[steering.tool.seq]!);
      } else {
        const toolStarts = replay.filter(
          ({ event }) =>
            event?.type === "item/started" && event.item_type === "tool_use",
        );
        // Native Claude replay rebuilds the launcher and the two foreground
        // tools. The detached run lifecycle frames are live-only.
        assert.equal(toolStarts.length, 3);
        for (const tool of toolStarts) expectToolReferences(replay, tool);
        assert.ok(
          !replay.some(
            ({ event }) =>
              event?.type === "task/started" ||
              event?.type === "task/updated" ||
              event?.type === "task/notification",
          ),
        );
        for (const [prompt, outcome] of [
          [steer, "steering"],
          [queued, "turn_start"],
        ] as const) {
          const pending = replay.find(
            ({ event }) =>
              event?.type === "item/started" &&
              event.pending &&
              userHasText(event, prompt),
          );
          assert.ok(
            pending?.event?.type === "item/started" && pending.event.uuid,
            prompt,
          );
          const uuid = pending.event.uuid;
          const confirmation = replay.find(
            ({ event }) =>
              event?.type === "user_message/consumed" &&
              event.uuid === uuid &&
              event.consumed_as === outcome,
          );
          assert.ok(
            confirmation,
            `missing ${outcome} confirmation for ${prompt}`,
          );
          expectBase(
            confirmation,
            pending,
            `replayed ${outcome} for ${prompt}`,
          );
          if (outcome === "turn_start") {
            assert.ok(confirmation.event?.type === "user_message/consumed");
            const echo = replay.find(
              ({ event }) =>
                event?.type === "item/started" &&
                !event.pending &&
                userHasText(event, prompt),
            );
            assert.ok(echo?.event?.type === "item/started");
            assert.equal(echo.event.uuid, confirmation.event.native_uuid);
            expectBase(
              echo,
              null,
              "queued turn opener after removal of its pending row",
            );
          }
        }
      }
    } finally {
      rmSync(release, { force: true });
      rmSync(foregroundRelease, { force: true });
    }
  },
);
