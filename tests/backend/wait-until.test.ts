import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { extractResultText } from "../../web/src/toolResultFields";
import { canonicalUserTextFromDisplayMessage } from "../../web/src/userText";
import { waitForUserHistoryAnchor } from "../harness/history-actions";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";
import { queryLiveBackendDb } from "../lib/history";
import { endTask } from "../lib/session-lifecycle";
import {
  assertWake,
  hasAgentReply,
  markerCommand,
  taskSnapshots,
  waitForCheck,
  waitForSleep,
  waitPrompt,
  waitUntilOptions,
} from "../lib/wait-until";

const met = "The condition you were waiting for is met: Test marker is ready";
const waitingAlias = "waiting-alias";

function waitUntilAliasConfig(
  agent: Parameters<typeof waitUntilOptions.cydoConfig>[0],
) {
  return `${waitUntilOptions.cydoConfig(agent)}
agents:
  ${agent}: {driver: ${agent}}
  ${waitingAlias}: {driver: ${agent}}
`;
}

async function reloadAlias(
  client: HarnessClient,
  agentType: Parameters<typeof waitUntilOptions.cydoConfig>[0],
  available: boolean,
) {
  const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
  const after = client.frames.length;
  writeTestConfig(
    configPath,
    available
      ? waitUntilAliasConfig(agentType)
      : waitUntilOptions.cydoConfig(agentType),
  );
  await client.waitFor(`alias availability becomes ${available}`, () =>
    client.frames
      .slice(after)
      .some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          frame.agents.some((agent) => agent.name === waitingAlias) ===
            available,
      ),
  );
}

harnessTest(
  "Restart preserves a sleeping wait and resumes its checks",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "restart-ready");
    const tid = await client.createTask(
      agentType,
      waitPrompt(markerCommand(marker), 5),
    );
    const before = await waitForCheck(client, tid, 1);
    const after = client.frames.length;
    client.disconnect();
    await backend.restart();
    await client.reconnect();
    client.subscribeHistory(tid);
    await client.waitForHistory();

    const restored = await client.waitFor(
      "first restored task snapshot",
      () => taskSnapshots(client, tid, after)[0],
    );
    assert.equal(restored.status, "sleeping");
    assert.equal(restored.alive ?? false, false);
    const restoredWait = client.tasks.get(tid)?.conditionWait;
    assert.ok(restoredWait);
    assert.equal(restoredWait.started_at, before.started_at);
    assert.ok(restoredWait.check_count >= before.check_count);
    await waitForCheck(client, tid, restoredWait.check_count + 1);
    writeFileSync(marker, "");
    await assertWake(client, tid, met);
  },
);

harnessTest(
  "Restart with no-resume-tasks pauses checks until unpaused",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "paused-ready");
    const tid = await client.createTask(
      agentType,
      waitPrompt(markerCommand(marker)),
    );
    await waitForCheck(client, tid, 1);
    const after = client.frames.length;
    client.disconnect();
    await backend.restart(["server", "--no-resume-tasks"]);
    await client.reconnect();
    client.subscribeHistory(tid);
    await client.waitForHistory();

    const restored = client.tasks.get(tid);
    assert.equal(restored?.status, "sleeping");
    assert.equal(restored?.paused, true);
    const paused = restored?.conditionWait;
    assert.ok(paused);
    writeFileSync(marker, "");
    // Observe the paused wait across three full probe intervals.
    await delay(3 * paused.interval_seconds * 1_000);
    const snapshots = taskSnapshots(client, tid, after);
    for (const task of snapshots) {
      assert.equal(task.status, "sleeping");
      assert.equal(task.alive ?? false, false);
    }
    for (const frame of client.frames.slice(after)) {
      if (!("type" in frame) || frame.type !== "task_updated" || frame.task.tid !== tid)
        continue;
      assert.equal(frame.details.condition_wait?.check_count, paused.check_count);
      assert.equal(frame.details.condition_wait?.next_check_at ?? null, null);
    }
    const observed = client.tasks.get(tid)?.conditionWait;
    assert.equal(observed?.check_count, paused.check_count);
    assert.equal(observed?.next_check_at ?? null, null);

    client.send({ type: "unpause", tid });
    await assertWake(client, tid, met);
  },
);

harnessTest(
  "A user message cancels the wait and is followed by a notice to the agent",
  {
    cydoConfig: (agent) => {
      const config = waitUntilOptions.cydoConfig(agent);
      if (agent !== "codex") return config;
      const relay = "/tmp/cydo-backend/codex-steer-relay.mjs";
      mkdirSync("/tmp/cydo-backend", { recursive: true });
      const realCodex = execFileSync("sh", ["-lc", "command -v codex"], {
        encoding: "utf8",
      }).trim();
      writeFileSync(
        relay,
        `#!${process.execPath}\n${readFileSync("codex-steer-relay.mjs", "utf8")}`,
        { mode: 0o755 },
      );
      return `${config}
agents:
  codex:
    sandbox:
      env:
        CYDO_CODEX_BIN: ${relay}
        CYDO_REAL_CODEX_BIN: ${realCodex}
        CYDO_DELAYED_START_PREFIX: '[SYSTEM: Wait ended]'
`;
    },
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(agentType, waitPrompt("exit 1"));
    await waitForSleep(client, tid);
    const after = client.frames.length;
    // The relay releases this Codex turn when it receives the Wait ended submission.
    const prompt =
      agentType === "codex"
        ? "hold turn for rejected steer"
        : 'reply with "incoming-message-received"';
    client.sendMessage(tid, prompt);

    const delivered = await client.waitFor(
      "agent confirms the incoming message",
      () =>
        client.tasks
          .get(tid)
          ?.messages.find(
            (message) =>
              message.type === "user" &&
              !message.pending &&
              canonicalUserTextFromDisplayMessage(message) === prompt,
          ),
    );
    await assertWake(
      client,
      tid,
      "Your wait was cancelled because an incoming message arrived before the condition was met: Test marker is ready",
    );
    const messages = client.tasks.get(tid)!.messages;
    const incoming = messages.indexOf(delivered);
    assert.equal(
      messages.filter(
        (message) =>
          message.type === "user" &&
          !message.pending &&
          canonicalUserTextFromDisplayMessage(message) === prompt,
      ).length,
      1,
    );
    const assertNoticeDelivery = () => {
      assert.ok(
        !client.frames.slice(after).some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "cydo/task_diagnostic",
        ),
      );
      const notices = client.systemMessages(tid, "Wait ended");
      assert.equal(notices.length, 1);
      return notices[0]!;
    };
    const deliveredNotice = assertNoticeDelivery();
    const notice = messages.indexOf(deliveredNotice);
    assert.ok(incoming >= 0 && incoming < notice);
    if (agentType === "codex") {
      await client.waitForTurnIdle(tid);
      await endTask(client, tid);
      assertNoticeDelivery();
      const [task] = queryLiveBackendDb<{ result_text: string }>(
        join(backend.workDir, "data/cydo/cydo.db"),
        `SELECT result_text FROM tasks WHERE tid = ${tid}`,
      );
      assert.equal(task?.result_text, "original steer turn completed");
    }
  },
);

harnessTest(
  "Check now wakes when the condition is met",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "check-now-ready");
    // Make the scheduled probe distinguishable from the requested check.
    const tid = await client.createTask(
      agentType,
      waitPrompt(markerCommand(marker), 3_600),
    );
    await client.waitFor("sleeping wait has a scheduled check", () => {
      const view = taskSnapshots(client, tid).at(-1)?.condition_wait;
      return view?.next_check_at ? view : undefined;
    });
    writeFileSync(marker, "");
    client.send({ type: "check_condition_wait", tid });
    await assertWake(client, tid, met);
  },
);

for (const [action, status] of [
  ["End", "completed"],
  ["Kill", "failed"],
] as const) {
  harnessTest(
    `${action} terminates a sleeping task without waking the agent`,
    waitUntilOptions,
    async ({ client, agentType }) => {
      const tid = await client.createTask(agentType, waitPrompt("exit 1"));
      await waitForSleep(client, tid);
      const after = client.frames.length;
      if (action === "End") client.closeStdin(tid);
      else client.killTask(tid, "task");

      const terminal = await client.waitFor(`task becomes ${status}`, () => {
        const task = taskSnapshots(client, tid, after).at(-1);
        return task?.status === status ? task : undefined;
      });
      assert.equal(terminal.alive ?? false, false);
      assert.equal(terminal.condition_wait ?? null, null);
      assert.ok(taskSnapshots(client, tid, after).every((task) => !task.alive));
      assert.ok(
        !client.frames
          .slice(after)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/working",
          ),
      );
      if (action === "End") {
        // The replay follows everything End sent, live or retained.
        const history = await client.reloadHistory(tid);
        assert.ok(
          history.messages.some(
            (message) =>
              message.type === "user" &&
              canonicalUserTextFromDisplayMessage(message).includes(
                "call waituntil",
              ),
          ),
        );
        assert.ok(
          !client.frames
            .slice(after)
            .some(
              (frame) =>
                "event" in frame &&
                frame.tid === tid &&
                frame.event.type === "cydo/task_diagnostic",
            ),
        );
      }
    },
  );

  for (const scenario of ["paused on restart", "with an unavailable alias"]) {
    const unavailableAlias = scenario === "with an unavailable alias";
    harnessTest(
      `${action} terminates a sleeping task ${scenario}`,
      unavailableAlias
        ? { cydoConfig: waitUntilAliasConfig }
        : waitUntilOptions,
      async ({ client, agentType, backend }) => {
        const tid = await client.createTask(
          unavailableAlias ? waitingAlias : agentType,
          waitPrompt("exit 1", 3_600),
        );
        await waitForSleep(client, tid);

        if (unavailableAlias) {
          await reloadAlias(client, agentType, false);
          const sleeping = taskSnapshots(client, tid).at(-1);
          assert.equal(sleeping?.paused ?? false, false);
          assert.equal(sleeping?.status, "sleeping");
          assert.ok(sleeping?.condition_wait);
        } else {
          const after = client.frames.length;
          client.disconnect();
          await backend.restart(["server", "--no-resume-tasks"]);
          await client.reconnect();
          const paused = await client.waitFor(
            "restored task snapshot",
            () => taskSnapshots(client, tid, after)[0],
          );
          assert.equal(paused.status, "sleeping");
          assert.equal(paused.paused, true);
          await client.reloadHistory(tid);
          assert.ok(client.tasks.get(tid)?.conditionWait);
        }

        const after = client.frames.length;
        if (action === "End") client.closeStdin(tid);
        else client.killTask(tid, "task");

        const terminal = await client.waitFor(`task becomes ${status}`, () =>
          taskSnapshots(client, tid, after).find(
            (task) => task.status === status,
          ),
        );
        assert.equal(terminal.alive ?? false, false);
        assert.equal(terminal.condition_wait ?? null, null);

        const beforeRestart = client.frames.length;
        client.disconnect();
        await backend.restart();
        await client.reconnect();
        const restored = await client.waitFor(
          "restored terminal task snapshot",
          () => taskSnapshots(client, tid, beforeRestart)[0],
        );
        assert.equal(restored.status, status);
        assert.equal(restored.alive ?? false, false);
        await client.reloadHistory(tid);
        assert.equal(client.tasks.get(tid)?.conditionWait ?? null, null);
      },
    );
  }
}

harnessTest(
  "History mutations and archive are refused while sleeping",
  waitUntilOptions,
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, 'reply with "wait-started"');
    await client.waitFor("initial agent reply", () =>
      hasAgentReply(client, tid, "wait-started"),
    );
    await client.waitForTurnIdle(tid);
    const prompt = 'reply with "undo-target"';
    const correlation = client.sendMessage(tid, prompt);
    const anchor = await waitForUserHistoryAnchor(client, tid, prompt, {
      canonicalFor: correlation,
    });
    await client.waitFor("undo target finishes", () =>
      hasAgentReply(client, tid, "undo-target"),
    );
    await client.waitForTurnIdle(tid);
    client.sendMessage(tid, waitPrompt("exit 1"));
    const before = await waitForSleep(client, tid);
    const history = await client.reloadHistory(tid);
    const target = [...history.replacementEvents.entries()].find(
      ([, event]) =>
        event.type === "item/started" &&
        event.item_type === "user_message" &&
        event.history_boundary?.anchor === anchor,
    );
    assert.ok(target, "Completed user turn remains in sleeping task history");
    const [seq] = target;

    const archiveRefusal = history.actionRefusals?.archive;
    assert.equal(archiveRefusal, `Cannot archive: task ${tid} is still running`);
    await client.archiveTask(tid, archiveRefusal);
    const undo = client.expectServerError(tid, [
      "Wake or end the wait before undoing",
      "This agent does not support undo",
    ]);
    client.undoTask(tid, anchor, false, true, false);
    await undo;
    const edit = client.expectServerError(tid, [
      "Wake or end the wait before editing",
      "This agent does not support editing messages",
    ]);
    client.editMessage(tid, anchor, "edited wait prompt");
    await edit;
    const editRaw = client.expectServerError(tid, [
      "Wake or end the wait before editing",
      "This agent does not support editing raw events",
    ]);
    client.send({ type: "edit_raw_event", tid, seq, content: "{}" });
    await editRaw;
    assert.equal(
      (await waitForSleep(client, tid)).started_at,
      before.started_at,
    );
  },
);

harnessTest(
  "A sleeping child keeps its parent waiting until the child wakes and finishes",
  {
    cydoConfig(agentType) {
      const config = "/tmp/cydo-test-workspace/.cydo";
      mkdirSync(config, { recursive: true });
      writeFileSync(
        join(config, "task-types.yaml"),
        "task_types:\n  research:\n    allow_wait_until: true\n",
      );
      return waitUntilOptions.cydoConfig(agentType);
    },
  },
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "child-ready");
    const parent = await client.createTask(
      agentType,
      `call task research ${waitPrompt(markerCommand(marker))}`,
    );
    const child = await client.waitFor(
      "child started",
      () => client.childTids(parent, "subtask")[0],
    );
    await waitForSleep(client, child);
    await waitForCheck(client, child, 1);
    await client.waitFor("parent lists the sleeping child as running", () => {
      const waiting = client.frames
        .flatMap((frame) =>
          "event" in frame &&
          frame.tid === parent &&
          frame.event.type === "cydo/item_enriched" &&
          frame.event.waiting
            ? [frame.event.waiting]
            : [],
        )
        .at(-1);
      return (
        client.tasks.get(parent)?.status === "waiting" &&
        waiting?.batches.some((batch) => batch.running.includes(child)) === true
      );
    });
    const pending = client.toolBlocks(parent, "cydo:Task");
    assert.ok(pending.length > 0 && pending.every((block) => !block.result));

    writeFileSync(marker, "");
    await client.waitFor(
      "child completes after wake",
      () => client.tasks.get(child)?.status === "completed",
    );
    const result = await client.waitFor(
      "parent receives the child result",
      () =>
        client.toolBlocks(parent, "cydo:Task").find((block) => block.result)
          ?.result,
    );
    assert.ok(
      (extractResultText(result.content) ?? "").includes(`woke: ${met}`),
    );
  },
);

harnessTest(
  "A queued Ask survives a refused wake of a sleeping task",
  { cydoConfig: waitUntilAliasConfig },
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "ask-ready");
    const target = await client.createTask(
      waitingAlias,
      waitPrompt(markerCommand(marker)),
    );
    const before = await waitForSleep(client, target);
    client.send({ type: "pause", tid: target });
    await client.waitFor(
      "sleeping target is paused",
      () => taskSnapshots(client, target).at(-1)?.paused,
    );

    const question = "Will the queued question survive?";
    const asker = await client.createTask(
      agentType,
      `call ask ${target} ${question}`,
    );
    const askPending = () =>
      taskSnapshots(client, asker).at(-1)?.status === "waiting" &&
      client.toolBlocks(asker, "cydo:Ask").some((block) => !block.result);
    await client.waitFor(
      "Ask is queued while the target is paused",
      askPending,
    );

    await reloadAlias(client, agentType, false);
    const after = client.frames.length;
    client.send({ type: "unpause", tid: target });
    await client.waitFor("queued Ask attempts to resume the target", () =>
      client.frames
        .slice(after)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === target &&
            frame.event.type === "cydo/task_diagnostic" &&
            frame.event.subject === "Failed to resume session",
        ),
    );
    assert.deepEqual(await client.setTaskTitle(asker, "Pending question"), {
      error: undefined,
    });
    const refused = taskSnapshots(client, target).at(-1);
    assert.equal(refused?.paused ?? false, false);
    assert.equal(refused?.status, "sleeping");
    assert.equal(refused?.alive ?? false, false);
    assert.equal(refused?.condition_wait?.started_at, before.started_at);
    assert.ok(askPending(), "Ask remains outstanding after the refusal");

    await reloadAlias(client, agentType, true);
    writeFileSync(marker, "");
    await assertWake(client, target, met);
    const deliveries = () =>
      client.frames.slice(after).filter((frame) => {
        if (
          !("event" in frame) ||
          frame.tid !== target ||
          frame.event.type !== "item/started" ||
          frame.event.item_type !== "user_message"
        )
          return false;
        const text =
          frame.event.text ??
          frame.event.content
            ?.filter((block) => block.type === "text")
            .map((block) => block.text)
            .join("") ??
          "";
        const [header, , body] = text.split("\n");
        return (
          header?.startsWith(`[SYSTEM: Question from task ${asker} (qid=`) &&
          body === question
        );
      });
    const delivery = await client.waitFor(
      "target receives the queued question",
      () => deliveries()[0],
    );
    await client.waitFor(
      "target settles its question turn",
      () =>
        client.tasks.get(target)?.isProcessing === false &&
        client.frames
          .slice(client.frames.indexOf(delivery) + 1)
          .some(
            (frame) =>
              "event" in frame &&
              frame.tid === target &&
              frame.event.type === "turn/result",
          ),
    );
    assert.equal(deliveries().length, 1);
  },
);

harnessTest(
  "A failed condition check appears in the sleeping task panel",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "panel-probe-error");
    const tid = await client.createTask(
      agentType,
      waitPrompt(`if test -e '${marker}'; then exit 2; fi; exit 1`, 3_600),
    );
    await waitForSleep(client, tid);
    writeFileSync(marker, "");
    client.send({ type: "check_condition_wait", tid });
    await client.waitFor(
      "condition check reports an error",
      () =>
        taskSnapshots(client, tid).at(-1)?.condition_wait?.last_check
          ?.outcome === "error",
    );

    const panel = (await taskView(client, tid)).locator(
      '[data-testid="condition-wait"]',
    );
    await expect(panel).toBeVisible();
    await expect(panel).toContainText("Test marker is ready");
    await expect(panel).toContainText("every");
    await expect(
      panel.locator('[data-testid="condition-wait-last-check"]'),
    ).toBeVisible();
    await expect(
      panel.locator('[data-testid="condition-wait-error"]'),
    ).toBeVisible();
  },
);

harnessTest(
  "Failed condition checks keep retrying and request attention on the third error",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "probe-error");
    const tid = await client.createTask(
      agentType,
      waitPrompt(
        `if test -e '${marker}'; then echo wait-probe-broken >&2; exit 2; fi; exit 1`,
      ),
    );
    await waitForSleep(client, tid);
    writeFileSync(marker, "");

    const third = await client.waitFor("third error requests attention", () =>
      taskSnapshots(client, tid).find(
        (task) =>
          task.condition_wait?.consecutive_errors === 3 && task.needsAttention,
      ),
    );
    assert.equal(third.status, "sleeping");
    assert.equal(third.alive ?? false, false);
    assert.equal(third.condition_wait?.last_check?.outcome, "error");
    assert.equal(third.condition_wait?.last_check?.exit_code, 2);
    assert.match(
      third.condition_wait?.last_check?.output ?? "",
      /wait-probe-broken/,
    );
    const prior = taskSnapshots(client, tid).filter((task) =>
      [1, 2].includes(task.condition_wait?.consecutive_errors ?? 0),
    );
    assert.ok(
      prior.some((task) => task.condition_wait?.consecutive_errors === 1),
    );
    assert.ok(
      prior.some((task) => task.condition_wait?.consecutive_errors === 2),
    );
    assert.ok(prior.every((task) => !task.needsAttention));
    const next = await waitForCheck(
      client,
      tid,
      third.condition_wait!.check_count + 1,
    );
    assert.ok(next.consecutive_errors >= 4);
  },
);

harnessTest(
  "A blocking command wakes the task",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "blocking-ready");
    // With a one-hour interval, only the running command can notice the marker.
    const tid = await client.createTask(
      agentType,
      waitPrompt(
        `until test -e '${marker}'; do sleep 0.1; done; echo wait-marker-ready`,
        3_600,
        true,
      ),
    );
    await client.waitFor("blocking command is running", () => {
      const wait = taskSnapshots(client, tid).at(-1)?.condition_wait;
      return wait?.blocking && wait.checking_since ? wait : undefined;
    });
    writeFileSync(marker, "");
    await assertWake(client, tid, met);
  },
);

harnessTest(
  "A blocking command starts again after a crash",
  waitUntilOptions,
  async ({ client, agentType, backend }) => {
    const marker = join(backend.wsDir, "blocking-crash-ready");
    const starts = join(backend.wsDir, "blocking-crash-starts");
    const startCount = () =>
      existsSync(starts)
        ? readFileSync(starts, "utf8").split("\n").length - 1
        : 0;
    const tid = await client.createTask(
      agentType,
      // The grace-period run arms the wait and the next run fails, so that
      // there are counts to keep. The short interval also bounds the startup
      // jitter after the restart.
      waitPrompt(
        `echo start >> '${starts}'; case $(wc -l < '${starts}') in 1) exit 1;; 2) exit 2;; esac; ` +
          `until test -e '${marker}'; do sleep 0.1; done`,
        1,
        true,
      ),
    );
    await client.waitFor("command starts after the failed run", () =>
      startCount() >= 3 ? true : undefined,
    );
    const before = await client.waitFor("command is running", () => {
      const wait = taskSnapshots(client, tid).at(-1)?.condition_wait;
      return wait?.checking_since ? wait : undefined;
    });
    assert.equal(before.check_count, 1);
    assert.equal(before.consecutive_errors, 1);
    const startsBefore = startCount();
    client.disconnect();
    await backend.crash();
    await backend.restart();
    await client.reconnect();
    client.subscribeHistory(tid);
    await client.waitForHistory();

    const restored = await client.waitFor(
      "command starts again",
      () =>
        startCount() > startsBefore
          ? client.tasks.get(tid)?.conditionWait
          : undefined,
    );
    assert.equal(restored.check_count, before.check_count);
    assert.equal(restored.consecutive_errors, before.consecutive_errors);
    writeFileSync(marker, "");
    await assertWake(client, tid, met);
  },
);
