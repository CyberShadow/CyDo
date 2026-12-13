import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";

export async function killTask(client: HarnessClient, tid: number) {
  const view = taskView(client, tid);
  await expect(view.locator(".btn-banner-stop")).toBeEnabled();
  // master fixtures.ts:206
  client.killTask(tid, "task");
  // master fixtures.ts:207
  await expect(view.locator(".btn-banner-archive")).toBeVisible();
}

export async function endTask(client: HarnessClient, tid: number) {
  const view = taskView(client, tid);
  await expect(view.locator(".btn-banner-end")).toBeEnabled();
  client.closeStdin(tid);
  await expect(view.locator(".btn-banner-archive")).toBeVisible();
}

export async function fillComposer(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  const view = taskView(client, tid);
  await expect(view.activePane.locator(".input-textarea")).toBeEnabled();
  const task = client.tasks.get(tid)!;
  client.draftStore.ensure(task.uuid, task.serverDraft ?? "");
  client.draftStore.write(task.uuid, text);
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
  client.draftStore.write(client.tasks.get(tid)!.uuid, "");
  client.saveDraft(tid, "");
  client.sendMessage(tid, text.trim());
}
