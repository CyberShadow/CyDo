import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  HarnessClient,
  WaitTimeoutError,
} from "../../web/src/headless/client";
import { expect, type ProbeView } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import { liveEventPatches } from "../lib/history-wire";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";
import {
  assistantUndoAnchor,
  confirmConversationUndo,
  previewUndo,
  replayPayload,
  taskFrames,
  waitForReplyBoundary,
  waitForUserHistoryAnchor,
} from "./history-actions";

// Retry the same assertions as Playwright's toPass, retaining the last
// AssertionError only when the outer waitFor hits its hang deadline.
async function waitForSocketAssertion(
  client: HarnessClient,
  label: string,
  check: () => void | Promise<void>,
) {
  let lastFailure: assert.AssertionError | undefined;
  let callbackError: unknown;
  let hasCallbackError = false;
  try {
    await client.waitFor(label, async () => {
      try {
        await check();
        return true;
      } catch (error) {
        if (error instanceof assert.AssertionError) {
          lastFailure = error;
          return undefined;
        }
        callbackError = error;
        hasCallbackError = true;
        throw error;
      }
    });
  } catch (error) {
    if (
      error instanceof WaitTimeoutError &&
      !(hasCallbackError && Object.is(error, callbackError)) &&
      lastFailure
    )
      throw lastFailure;
    throw error;
  }
}

function userPrompt(turn: string) {
  return `Please reply with "${turn}"`;
}

// Pi does not support conversation undo.
harnessTest(
  "all agents publish canonical boundary patches without duplicate transcript messages",
  { except: ["pi"], because: "Pi does not support conversation undo." },
  async ({ client, agentType }) => {
    const bootstrap = "boundary-bootstrap";
    // master undo-claude-live-middle.spec.ts:197
    // master undo-claude-live-middle.spec.ts:199
    const tid = await client.createTask(agentType, userPrompt(bootstrap));
    let view = await taskView(client, tid);
    // master undo-claude-live-middle.spec.ts:200
    await expect(assistantText(view, bootstrap)).toBeVisible();
    // The bootstrap reply anchors the turn before sending again.
    await client.waitForTurnIdle(tid);

    const turn = "boundary-cross-driver";
    const targetPrompt = userPrompt(turn);
    // master undo-claude-live-middle.spec.ts:205
    client.sendMessage(tid, targetPrompt);
    // master undo-claude-live-middle.spec.ts:206
    await expect(assistantText(view, turn)).toBeVisible();
    if (agentType === "opencode" || agentType === "agy") await client.waitForTurnIdle(tid);
    if (agentType === "claude") {
      const liveUser = await waitForUserHistoryAnchor(client, tid, turn);
      const liveReply = await assistantUndoAnchor(client, tid, view, turn);
      const replay = new HarnessClient();
      try {
        await replay.waitForTaskList();
        await replay.reloadHistory(tid);
        assert.equal(
          await waitForUserHistoryAnchor(replay, tid, turn),
          liveUser,
        );
        assert.equal(
          await assistantUndoAnchor(replay, tid, await taskView(replay, tid), turn),
          liveReply,
        );
        replay.assertHealthy();
      } finally {
        replay.close();
      }
    }
    const frames = client.rawFrames as readonly any[];
    // Codex, Copilot, and Antigravity publish user boundaries with the row.
    // End can replay the same message in a new history generation.
    const userBoundaryAtEmission =
      agentType === "codex" || agentType === "copilot" || agentType === "agy";
    const liveFrames = userBoundaryAtEmission ? frames.slice() : null;
    // master undo-claude-live-middle.spec.ts:213
    await endTask(client, tid);

    // master undo-claude-live-middle.spec.ts:214
    await waitForSocketAssertion(
      client,
      "canonical boundary patches",
      function assertCanonicalBoundaries() {
        const replacements = liveEventPatches(frames).filter(
          ({ patch }) =>
            patch.tid === tid &&
            typeof patch.event.boundary?.anchor === "string",
        );
        // master undo-claude-live-middle.spec.ts:221
        if (agentType !== "agy") assert.ok(replacements.length > 0);
        // master undo-claude-live-middle.spec.ts:222
        assert.equal(
          new Set(replacements.map(({ patch }) => patch.base)).size,
          replacements.length,
        );
        // master undo-claude-live-middle.spec.ts:230
        assert.deepEqual(
          new Set(
            replacements.map(({ patch }) => patch.event.boundary?.kind),
          ),
          new Set(
            agentType === "agy"
              ? []
              : userBoundaryAtEmission
                ? ["agent_turn"]
                : ["user", "agent_turn"],
          ),
        );
        const targetUsers = (liveFrames ?? frames).filter(
          (frame) =>
            frame?.event?.type === "item/started" &&
            frame?.event?.item_type === "user_message" &&
            !frame?.event?.is_meta &&
            !frame?.event?.is_synthetic &&
            !frame?.event?.pending &&
            (frame?.event?.history_boundary?.kind === "user") ===
              userBoundaryAtEmission &&
            frame?.event?.content?.length === 1 &&
            frame.event.content[0]?.text === targetPrompt,
        );
        // master undo-claude-live-middle.spec.ts:248
        assert.equal(targetUsers.length, 1);
        // master undo-claude-live-middle.spec.ts:250
        assert.equal(
          replacements.filter(
            ({ patch, target }) =>
              target === targetUsers[0] &&
              patch.event.boundary?.kind === "user",
          ).length,
          userBoundaryAtEmission ? 0 : 1,
        );
        for (const { patch, target } of replacements) {
          // master undo-claude-live-middle.spec.ts:258
          assert.ok(target && patch.base < patch.seq);
          assert.ok(target.event);
          assert.ok(
            !("history_boundary" in target.event) ||
              !target.event.history_boundary,
          );
        }
      },
    );

    const liveReplyAnchor =
      agentType === "agy"
        ? liveFrames
            ?.filter(
              (frame) =>
                frame.event?.type === "turn/stop" &&
                frame.event.history_boundary?.kind === "agent_turn",
            )
            .pop()?.event.history_boundary.anchor
        : undefined;
    if (agentType === "agy") assert.ok(liveReplyAnchor);

    const reconnectStart = frames.length;
    client.disconnect();
    await client.reconnect();
    await client.waitForHistory();
    const replayStart = client.frames.length;
    await client.reloadHistory(tid);
    view = await taskView(client, tid);
    // master undo-claude-live-middle.spec.ts:280
    await expect(assistantText(view, turn)).toBeVisible();
    // master undo-claude-live-middle.spec.ts:283
    await expect(assistantText(view, turn)).toHaveCount(1);
    // master undo-claude-live-middle.spec.ts:284
    await expect(
      view.locator(
        ".message.user-message:not(.pending):not(.meta-message):visible",
        { hasText: targetPrompt },
      ),
    ).toHaveCount(1);
    // master undo-claude-live-middle.spec.ts:292
    await client.waitFor("history end on reconnected socket", () => {
      const replayFrames = frames.slice(reconnectStart);
      // master undo-claude-live-middle.spec.ts:293
      return replayFrames.some((frame) => frame?.type === "task_history_end");
    });
    // strengthen: S3 master undo-claude-live-middle.spec.ts:292
    assert.ok(replayPayload(taskFrames(client, tid, replayStart), -1));
    if (agentType === "agy") {
      assert.equal(await waitForReplyBoundary(client, tid, view, turn), liveReplyAnchor);
      assert.equal(
        await waitForUserHistoryAnchor(client, tid, turn),
        liveFrames!.find((frame) =>
          frame.event?.history_boundary?.kind === "user" &&
          frame.event.content?.[0]?.text === targetPrompt,
        )?.event.history_boundary.anchor,
      );
    }
  },
);

function uniqueNormalized(texts: string[]) {
  return Array.from(
    new Set(texts.map((text) => text.replace(/\s+/g, " ").trim())),
  );
}

async function readVisibleTurnTexts(view: ProbeView) {
  // master undo-claude-live-middle.spec.ts:60
  const userTexts = uniqueNormalized(
    await view
      .locator(".message.user-message:visible:not(.pending):not(.meta-message)")
      .allTextContents(),
  );
  // master undo-claude-live-middle.spec.ts:65
  const assistantTexts = uniqueNormalized(
    await view
      .locator('[data-testid="assistant-text"]:visible')
      .allTextContents(),
  );
  return { userTexts, assistantTexts };
}

async function assertTurnPresence(
  view: ProbeView,
  turns: string[],
  visible: boolean,
) {
  const { userTexts, assistantTexts } = await readVisibleTurnTexts(view);
  for (const turn of turns) {
    const userFound = userTexts.some(
      (text) => text.includes(userPrompt(turn)) || text.includes(turn),
    );
    const assistantFound = assistantTexts.includes(turn);
    if (visible) {
      // master undo-claude-live-middle.spec.ts:88
      assert.equal(
        userFound,
        true,
        `Expected visible user turn for ${turn}. Saw: ${userTexts.join(" | ")}`,
      );
      // master undo-claude-live-middle.spec.ts:92
      assert.equal(
        assistantFound,
        true,
        `Expected visible assistant turn for ${turn}. Saw: ${assistantTexts.join(" | ")}`,
      );
    } else {
      // master undo-claude-live-middle.spec.ts:97
      assert.equal(
        userFound,
        false,
        `Unexpected visible user turn for ${turn}. Saw: ${userTexts.join(" | ")}`,
      );
      // master undo-claude-live-middle.spec.ts:101
      assert.equal(
        assistantFound,
        false,
        `Unexpected visible assistant turn for ${turn}. Saw: ${assistantTexts.join(" | ")}`,
      );
    }
  }
}

// Codex does not support undo at an assistant boundary (40647c8e).
// Pi does not support conversation undo.
harnessTest(
  "non-Codex live idle undo removes selected user or assistant history",
  {
    except: ["codex", "pi", "agy"],
    because:
      "Requires live assistant-boundary undo, which Codex, Pi, and Antigravity lack.",
  },
  async ({ client, agentType }) => {
    const turns = [
      "live-one",
      "live-two",
      "live-three",
      "live-four",
      "live-five",
    ];
    // master undo-claude-live-middle.spec.ts:379
    const tid = await client.createTask(agentType, userPrompt(turns[0]!));
    const view = await messageListView(client, tid);
    for (const [index, turn] of turns.entries()) {
      // master undo-claude-live-middle.spec.ts:381
      if (index > 0) {
        await client.waitForTurnIdle(tid);
        client.sendMessage(tid, userPrompt(turn));
      }
      // master undo-claude-live-middle.spec.ts:382
      await expect(assistantText(view, turn)).toBeVisible();
    }
    await waitForReplyBoundary(client, tid, view, "live-five");
    const anchor = await waitForUserHistoryAnchor(client, tid, "live-three");
    const preview = await previewUndo(client, tid, anchor);
    await confirmConversationUndo(client, tid, preview);

    // master undo-claude-live-middle.spec.ts:390
    await waitForSocketAssertion(
      client,
      "retained user-undo turns",
      async () => {
        const { userTexts, assistantTexts } = await readVisibleTurnTexts(view);
        const survivingUserTurns = turns.filter((turn) =>
          userTexts.some(
            (text) => text.includes(userPrompt(turn)) || text.includes(turn),
          ),
        );
        const survivingAssistantTurns = turns.filter((turn) =>
          assistantTexts.includes(turn),
        );
        // master undo-claude-live-middle.spec.ts:400
        assert.equal(survivingUserTurns.length, 2);
        // master undo-claude-live-middle.spec.ts:401
        assert.equal(survivingAssistantTurns.length, 2);
        await assertTurnPresence(view, ["live-one", "live-two"], true);
        await assertTurnPresence(
          view,
          ["live-three", "live-four", "live-five"],
          false,
        );
      },
    );

    // master undo-claude-live-middle.spec.ts:414
    client.sendMessage(tid, 'Please reply with "live-six"');
    // master undo-claude-live-middle.spec.ts:415
    await expect(assistantText(view, "live-six")).toBeVisible();

    // master undo-claude-live-middle.spec.ts:417
    // master undo-claude-live-middle.spec.ts:418
    const assistantTid = await client.createTask(
      agentType,
      'Please reply with "assistant-undo-prefix"',
    );
    const assistantView = await messageListView(client, assistantTid);
    // master undo-claude-live-middle.spec.ts:419
    await expect(
      assistantText(assistantView, "assistant-undo-prefix"),
    ).toBeVisible();
    await client.waitForTurnIdle(assistantTid);
    // master undo-claude-live-middle.spec.ts:422
    client.sendMessage(
      assistantTid,
      'Please reply with "assistant-undo-selected"',
    );
    // master undo-claude-live-middle.spec.ts:423
    await expect(
      assistantText(assistantView, "assistant-undo-selected"),
    ).toBeVisible();
    await client.waitForTurnIdle(assistantTid);
    // master undo-claude-live-middle.spec.ts:426
    client.sendMessage(
      assistantTid,
      'Please reply with "assistant-undo-later"',
    );
    // master undo-claude-live-middle.spec.ts:427
    await expect(
      assistantText(assistantView, "assistant-undo-later"),
    ).toBeVisible();

    const selected = await assistantUndoAnchor(
      client,
      assistantTid,
      assistantView,
      "assistant-undo-selected",
    );
    await waitForReplyBoundary(
      client,
      assistantTid,
      assistantView,
      "assistant-undo-later",
    );
    const assistantPreview = await previewUndo(client, assistantTid, selected);
    await confirmConversationUndo(client, assistantTid, assistantPreview);
    // master undo-claude-live-middle.spec.ts:445
    await waitForSocketAssertion(
      client,
      "retained assistant-undo turns",
      async () => {
        await assertTurnPresence(assistantView, ["assistant-undo-prefix"], true);
        // master undo-claude-live-middle.spec.ts:447
        await expect(
          assistantView.locator(
            ".message.user-message:visible:not(.pending):not(.meta-message)",
            { hasText: "assistant-undo-selected" },
          ),
        ).toBeVisible();
        // master undo-claude-live-middle.spec.ts:453
        await expect(
          assistantText(assistantView, "assistant-undo-selected"),
        ).toHaveCount(0);
        await assertTurnPresence(
          assistantView,
          ["assistant-undo-later"],
          false,
        );
      },
    );

    // master undo-claude-live-middle.spec.ts:458
    client.sendMessage(
      assistantTid,
      'Please reply with "assistant-undo-follow-up"',
    );
    // master undo-claude-live-middle.spec.ts:459
    await expect(
      assistantText(assistantView, "assistant-undo-follow-up"),
    ).toBeVisible();
  },
);

// Requires Claude's joined API reply format and Stop hook.
harnessTest(
  "Claude joined transcript append makes an open Undo preview stale",
  { only: ["claude"], because: "Requires a Claude joined API reply." },
  async ({ client, agentType, backend }) => {
    const profile = backend.env.CLAUDE_CONFIG_DIR!;
    const workspace = "/tmp/cydo-test-workspace";
    const replyRelease = join(workspace, "joined-undo-reply.release");
    const stopRelease = join(profile, "joined-undo-stop.release");
    const stopReached = join(profile, "joined-undo-stop.reached");
    const settingsPath = join(profile, "settings.json");
    const settings = existsSync(settingsPath)
      ? JSON.parse(readFileSync(settingsPath, "utf8"))
      : {};
    writeFileSync(
      settingsPath,
      JSON.stringify({
        ...settings,
        env: {
          ...settings.env,
          CLAUDE_CODE_WEBSEARCH_CITATIONS: "1",
        },
        hooks: {
          ...settings.hooks,
          Stop: [
            {
              hooks: [
                {
                  type: "command",
                  command: `case "$(cat)" in
                *joined-undo-last*)
                  touch ${stopReached}
                  while [ ! -f ${stopRelease} ]; do sleep 0.1; done
                  ;;
              esac`,
                },
              ],
            },
          ],
        },
      }),
    );

    const bootstrap = "joined-undo-bootstrap";
    const tid = await client.createTask(agentType, userPrompt(bootstrap));
    const anchor = await assistantUndoAnchor(
      client,
      tid,
      await taskView(client, tid),
      bootstrap,
    );
    const prompt = "Claude joined Undo fixture";
    const correlationId = client.sendMessage(tid, prompt);
    await waitForUserHistoryAnchor(client, tid, prompt, {
      canonicalFor: correlationId,
    });
    const preview = await previewUndo(client, tid, anchor);
    const operations = client.tasks.get(tid)!.historyOperations;
    const cursor = client.frames.length;
    try {
      writeFileSync(replyRelease, "");
      await client.waitFor("Claude Stop hook holds the turn result", () =>
        existsSync(stopReached),
      );
      await client.waitFor(
        "joined reply makes the Undo preview stale",
        () => client.tasks.get(tid)?.undoPending?.kind === "stale",
      );
      const projects = join(profile, "projects");
      const lines = readdirSync(projects, { recursive: true, encoding: "utf8" })
        .filter((name) => name.endsWith(".jsonl"))
        .flatMap((name) =>
          readFileSync(join(projects, name), "utf8").split("\n"),
        );
      const joinedReplies = lines.filter(
        (line) =>
          line.includes("joined-undo-firstjoined-undo-last") &&
          JSON.parse(line).joinedApiReply === true,
      );
      assert.equal(
        joinedReplies.length,
        1,
        "Claude persisted one joined reply",
      );

      const pending = client.tasks.get(tid)!.undoPending;
      assert.ok(pending?.kind === "stale");
      assert.deepEqual(pending.shown, preview);
      assert.deepEqual(client.tasks.get(tid)!.historyOperations, operations);
      assert.ok(client.tasks.get(tid)!.isProcessing);
      for (const frame of taskFrames(client, tid, cursor)) {
        if (!("type" in frame)) {
          assert.notEqual(frame.event.type, "cydo/event_patch");
          assert.notEqual(frame.event.type, "turn/result");
          assert.notEqual(frame.event.type, "turn/working");
          assert.equal(
            "history_boundary" in frame.event &&
              frame.event.history_boundary != null,
            false,
          );
        }
      }
    } finally {
      writeFileSync(stopRelease, "");
    }
    await client.waitForTurnIdle(tid);
  },
);
