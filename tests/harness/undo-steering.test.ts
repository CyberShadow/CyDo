import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { blockedCommand } from "../lib/blocked-command";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import {
  confirmConversationUndo,
  previewUndo,
  waitForUserHistoryAnchor,
} from "./history-actions";

// This check needs queue-operation history from steering. Pi lacks undo.
harnessTest(
  "undo removes preceding queue-operation lines from steering message",
  {
    except: ["codex", "pi", "agy", "opencode"],
    because: "Requires queue-operation history for the mid-turn steer.",
  },
  async ({ client, agentType, backend }) => {
    const gate = blockedCommand(backend.wsDir, "undo-steering", "sleep 5");
    // master undo-steering.spec.ts:15
    // master undo-steering.spec.ts:19
    const tid = await client.createTask(agentType, gate.prompt);
    const view = await messageListView(client, tid);
    try {
      // master undo-steering.spec.ts:20
      await expect(
        view.locator(".tool-call", { hasText: "sleep 5" }),
      ).toBeVisible();
      await gate.waitForStart(client);

      // master undo-steering.spec.ts:26
      client.sendMessage(tid, 'reply with "steered-reply"');
      // Claude acknowledges the steer. CyDo queues Copilot's until the turn ends.
      const accepted = agentType === "copilot" ? 4 : 2;
      await expect(
        view.locator(`.message.user-message.ack-${accepted}`, {
          hasText: "steered-reply",
        }),
      ).toBeVisible();
    } finally {
      gate.release();
    }
    // master undo-steering.spec.ts:31
    await expect(
      view.locator(".message.user-message:not(.pending)", {
        hasText: "steered-reply",
      }),
    ).toBeVisible();

    // master undo-steering.spec.ts:36
    await endTask(client, tid);
    // master undo-steering.spec.ts:41
    await expect(
      view.locator(".message.user-message:not(.pending)", {
        hasText: "steered-reply",
      }),
    ).toBeVisible();

    const anchor = await waitForUserHistoryAnchor(client, tid, "steered-reply");
    const preview = await previewUndo(client, tid, anchor);
    await confirmConversationUndo(client, tid, preview);

    // strengthen: S4 master undo-steering.spec.ts:62
    // strengthen: S4 master undo-steering.spec.ts:67
    await expect(
      view.locator(".tool-call", { hasText: "sleep 5" }),
    ).toBeVisible();
    // master undo-steering.spec.ts:62
    await expect(
      view.locator(".message.user-message.pending"),
    ).not.toBeVisible();
    // master undo-steering.spec.ts:67
    await expect(
      view.locator(".message.user-message:not(.pending)", {
        hasText: "steered-reply",
      }),
    ).not.toBeVisible();
  },
);
