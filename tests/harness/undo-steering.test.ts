import { expect } from "../../web/src/headless/locator";
import { messageListView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import {
  confirmConversationUndo,
  previewUndo,
  waitForUserHistoryAnchor,
} from "./history-actions";

// Codex excluded: the assertion targets queue-operation history, while
// Codex uses a different steering protocol (1e61bd05).
// Pi and Antigravity lack undo. OpenCode does not give mid-turn steers undo boundaries.
harnessTest(
  "undo removes preceding queue-operation lines from steering message",
  {
    except: ["codex", "pi", "agy", "opencode"],
    because: "Requires queue-operation history and an undo boundary on a mid-turn steer. OpenCode has neither.",
  },
  async ({ client, agentType }) => {
    // master undo-steering.spec.ts:15
    // master undo-steering.spec.ts:19
    const tid = await client.createTask(agentType, "run command sleep 5");
    const view = await messageListView(client, tid);
    // master undo-steering.spec.ts:20
    await expect(
      view.locator(".tool-call", { hasText: "sleep 5" }),
    ).toBeVisible();

    // master undo-steering.spec.ts:26
    client.sendMessage(tid, 'reply with "steered-reply"');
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
