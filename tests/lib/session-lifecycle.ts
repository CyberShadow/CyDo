import type { HarnessClient } from "../../web/src/headless/client";
import { one, renderTaskPane } from "../../web/src/headless/render";

export function waitForPaneElement(
  client: HarnessClient,
  tid: number,
  selector: string,
  enabled = false,
) {
  return client.waitFor(`rendered ${selector}`, () => {
    const node = one(renderTaskPane(client, tid), selector);
    return node && (!enabled || !node.hasAttribute("disabled"))
      ? node
      : undefined;
  });
}

export async function stopTask(client: HarnessClient, tid: number) {
  await waitForPaneElement(client, tid, ".btn-banner-stop", true);
  client.stopTask(tid);
  await waitForPaneElement(client, tid, ".btn-banner-archive");
}

export async function fillComposer(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  await waitForPaneElement(client, tid, ".input-textarea", true);
  const task = client.tasks.get(tid)!;
  client.draftStore.ensure(task.uuid, task.serverDraft ?? "");
  client.draftStore.write(task.uuid, text);
  await client.waitFor("enabled Send in the rendered input box", () => {
    const pane = renderTaskPane(client, tid);
    const box = one(pane, ".input-textarea")?.closest(".input-box");
    const button = box && one(box, ".btn-send");
    return button && !button.hasAttribute("disabled") ? button : undefined;
  });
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
