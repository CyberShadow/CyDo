import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect, type ProbeView } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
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

const socketAssertionTimeout = 540_000;

// Retry the same assertions as Playwright's toPass, retaining the last
// assertion's diagnostic at the deadline.
function retrySocketAssertion(error: unknown, deadline: number) {
  if (!(error instanceof assert.AssertionError) || Date.now() >= deadline)
    throw error;
}

function userPrompt(turn: string) {
  return `Please reply with "${turn}"`;
}

// These tests require conversation undo and canonical undo boundaries.
harnessTest(
  "all agents publish canonical boundary replacements without duplicate transcript messages",
  { except: ["pi"], because: "Pi lacks conversation undo." },
  async ({ client, agentType }) => {
    const bootstrap = "boundary-bootstrap";
    // master undo-claude-live-middle.spec.ts:197
    // master undo-claude-live-middle.spec.ts:199
    const tid = await client.createTask(agentType, userPrompt(bootstrap));
    const view = taskView(client, tid);
    // master undo-claude-live-middle.spec.ts:200
    await expect(assistantText(view, bootstrap)).toBeVisible();

    const turn = "boundary-cross-driver";
    const targetPrompt = userPrompt(turn);
    // master undo-claude-live-middle.spec.ts:205
    client.sendMessage(tid, targetPrompt);
    // master undo-claude-live-middle.spec.ts:206
    await expect(assistantText(view, turn)).toBeVisible();
    const frames = client.rawFrames as readonly any[];
    // Codex can replay the same message in a new history generation after End.
    const liveCodexFrames = agentType === "codex" ? frames.slice() : null;
    // master undo-claude-live-middle.spec.ts:213
    await endTask(client, tid);

    const deadline = Date.now() + socketAssertionTimeout;
    // master undo-claude-live-middle.spec.ts:214
    await client.waitFor(
      "canonical boundary replacements",
      function assertCanonicalBoundaries() {
        try {
          const replacements = frames.filter(
            (frame) =>
              frame?.type === "task_history_boundary_replaced" &&
              typeof frame?.seq === "number" &&
              typeof frame?.event?.history_boundary?.anchor === "string",
          );
          // master undo-claude-live-middle.spec.ts:221
          assert.ok(replacements.length > 0);
          // master undo-claude-live-middle.spec.ts:222
          assert.equal(
            new Set(replacements.map((frame) => frame.seq)).size,
            replacements.length,
          );
          // Codex names a turn when it accepts the message that starts it, so its
          // user messages arrive with their boundary; the end of a turn is known
          // only once the turn is over. The other agents' boundaries are all read
          // from their history files afterwards.
          const userBoundaryAtEmission = agentType === "codex";
          // master undo-claude-live-middle.spec.ts:230
          assert.deepEqual(
            new Set(
              replacements.map((frame) => frame.event.history_boundary.kind),
            ),
            new Set(
              userBoundaryAtEmission ? ["agent_turn"] : ["user", "agent_turn"],
            ),
          );
          const targetUsers = (liveCodexFrames ?? frames).filter(
            (frame) =>
              frame?.type !== "task_history_boundary_replaced" &&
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
          const targetSeq = targetUsers[0]?.seq;
          // master undo-claude-live-middle.spec.ts:250
          assert.equal(
            replacements.filter(
              (frame) =>
                frame.seq === targetSeq &&
                frame.event.history_boundary.kind === "user",
            ).length,
            userBoundaryAtEmission ? 0 : 1,
          );
          for (const replacement of replacements) {
            // master undo-claude-live-middle.spec.ts:258
            assert.ok(
              frames.some(
                (frame) =>
                  frame?.type !== "task_history_boundary_replaced" &&
                  frame?.seq === replacement.seq &&
                  !frame?.event?.history_boundary,
              ),
            );
          }
          return true;
        } catch (error) {
          retrySocketAssertion(error, deadline);
        }
      },
      socketAssertionTimeout + 1_000,
    );

    const reconnectStart = frames.length;
    client.disconnect();
    await client.reconnect();
    await client.waitForHistory();
    const replayStart = client.frames.length;
    await client.reloadHistory(tid);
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

// Codex excluded: the generic JSONL undo coverage excludes native Codex
// rollback, tested separately (40647c8e).
// These tests require conversation undo and canonical undo boundaries.
harnessTest(
  "non-Codex live idle undo removes selected user or assistant history",
  {
    except: ["codex", "pi"],
    because:
      "Requires live conversation undo through the file-backed path, which Codex and Pi lack.",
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
    const view = messageListView(client, tid);
    for (const [index, turn] of turns.entries()) {
      // master undo-claude-live-middle.spec.ts:381
      if (index > 0) client.sendMessage(tid, userPrompt(turn));
      // master undo-claude-live-middle.spec.ts:382
      await expect(assistantText(view, turn)).toBeVisible();
    }
    await waitForReplyBoundary(client, tid, view, "live-five");
    const anchor = await waitForUserHistoryAnchor(client, tid, "live-three");
    const preview = await previewUndo(client, tid, anchor);
    await confirmConversationUndo(client, tid, preview);

    const userDeadline = Date.now() + socketAssertionTimeout;
    // master undo-claude-live-middle.spec.ts:390
    await client.waitFor(
      "retained user-undo turns",
      async () => {
        try {
          const { userTexts, assistantTexts } =
            await readVisibleTurnTexts(view);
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
          return true;
        } catch (error) {
          retrySocketAssertion(error, userDeadline);
        }
      },
      socketAssertionTimeout + 1_000,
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
    const assistantView = messageListView(client, assistantTid);
    // master undo-claude-live-middle.spec.ts:419
    await expect(
      assistantText(assistantView, "assistant-undo-prefix"),
    ).toBeVisible();
    // master undo-claude-live-middle.spec.ts:422
    client.sendMessage(
      assistantTid,
      'Please reply with "assistant-undo-selected"',
    );
    // master undo-claude-live-middle.spec.ts:423
    await expect(
      assistantText(assistantView, "assistant-undo-selected"),
    ).toBeVisible();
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
    await waitForReplyBoundary(client, assistantTid, assistantView, "assistant-undo-later");
    const assistantPreview = await previewUndo(client, assistantTid, selected);
    await confirmConversationUndo(client, assistantTid, assistantPreview);
    const assistantDeadline = Date.now() + socketAssertionTimeout;
    // master undo-claude-live-middle.spec.ts:445
    await client.waitFor(
      "retained assistant-undo turns",
      async () => {
        try {
          await assertTurnPresence(
            assistantView,
            ["assistant-undo-prefix"],
            true,
          );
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
          return true;
        } catch (error) {
          retrySocketAssertion(error, assistantDeadline);
        }
      },
      socketAssertionTimeout + 1_000,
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
      taskView(client, tid),
      bootstrap,
    );
    const started = client.frames.length;
    client.sendMessage(tid, "Claude joined Undo fixture");
    await client.waitFor(
      "persisted prompt before opening Undo",
      () =>
        taskFrames(client, tid, started).some(
          (frame) =>
            "type" in frame &&
            frame.type === "history_operations" &&
            frame.undo_history_appended,
        ),
      30_000,
    );
    const preview = await previewUndo(client, tid, anchor);
    const operations = client.tasks.get(tid)!.historyOperations;
    const cursor = client.frames.length;
    try {
      writeFileSync(replyRelease, "");
      await client.waitFor(
        "Claude Stop hook holds the turn result",
        () => existsSync(stopReached),
        30_000,
      );
      await client.waitFor(
        "joined reply makes the Undo preview stale",
        () => client.tasks.get(tid)?.undoPending?.kind === "stale",
        30_000,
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
        if ("type" in frame) {
          assert.notEqual(frame.type, "task_history_boundary_replaced");
        } else {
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
