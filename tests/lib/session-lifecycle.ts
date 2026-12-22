import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";

export async function killTask(client: HarnessClient, tid: number) {
  const view = await taskView(client, tid);
  await expect(view.locator(".btn-banner-stop")).toBeEnabled();
  // master fixtures.ts:206
  client.killTask(tid, "task");
  await client.waitFor("session stopped", () => {
    const task = client.tasks.get(tid);
    return task?.alive === false && task.inputState === "stopped";
  });
  await client.waitForHistory();
}

export async function endTask(client: HarnessClient, tid: number) {
  const view = await taskView(client, tid);
  await expect(view.locator(".btn-banner-end")).toBeEnabled();
  client.closeStdin(tid);
  await client.waitFor("session stopped", () => {
    const task = client.tasks.get(tid);
    return task?.alive === false && task.inputState === "stopped";
  });
  await client.waitForHistory();
}

export async function fillComposer(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  const view = await taskView(client, tid);
  await expect(view.activePane.locator(".input-textarea")).toBeEnabled();
  client.saveDraft(tid, text);
  await client.waitFor("saved composer text", () =>
    client.tasks.get(tid)?.serverDraft === text,
  );
  const inputBox = view.activePane.locator(".input-box", {
    has: view.locator(".input-textarea"),
  });
  await expect(inputBox.locator(".btn-send")).toBeEnabled();
}

export async function sendFromComposer(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  await fillComposer(client, tid, text);
  client.saveDraft(tid, "");
  client.sendMessage(tid, text.trim());
}
