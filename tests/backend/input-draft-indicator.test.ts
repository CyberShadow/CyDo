import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView, welcomeView } from "../../web/src/headless/render";
import { harnessTest } from "../lib/harness";

harnessTest(
  "shows a saved input draft and removes the indicator when it is cleared",
  {},
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, 'Please reply with "OK"');
    await client.waitForTurnIdle(tid, (task) =>
      task.messages.some((message) => message.type === "assistant"),
    );

    client.saveDraft(tid, "unsent idea");
    // The history response orders the save before the new client connects.
    await client.reloadHistory(tid);

    const subscriber = new HarnessClient();
    try {
      await subscriber.waitForTaskList();
      await subscriber.reloadHistory(tid);
      const pencil = ".task-type-icon-draft-pencil";
      const welcomeRow = welcomeView(subscriber).locator(
        `.project-card-sessions a[href$="/task/${tid}"]`,
      );
      const sidebarRow = (await taskView(subscriber, tid)).locator(
        `.sidebar-item[data-tid="${tid}"]`,
      );

      await expect(welcomeRow.locator(pencil)).toBeVisible();
      await expect(sidebarRow.locator(pencil)).toBeVisible();

      client.saveDraft(tid, "   ");
      await subscriber.waitFor(
        "live whitespace-only input draft",
        () => subscriber.tasks.get(tid)?.serverDraft === "   ",
      );
      await expect(welcomeRow.locator(pencil)).toBeVisible();
      await expect(sidebarRow.locator(pencil)).toBeVisible();

      client.saveDraft(tid, "");
      await subscriber.waitFor(
        "cleared input draft",
        () => subscriber.tasks.get(tid)?.serverDraft === undefined,
      );
      await expect(welcomeRow.locator(pencil)).toHaveCount(0);
      await expect(sidebarRow.locator(pencil)).toHaveCount(0);
    } finally {
      subscriber.close();
    }
  },
);
