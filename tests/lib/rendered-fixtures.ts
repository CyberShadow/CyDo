import { expect, type ProbeView } from "../../web/src/headless/locator";
import { currentMessageList } from "../../web/src/headless/renderedTools";

export { currentMessageList, toolResult } from "../../web/src/headless/renderedTools";

export function assistantText(view: ProbeView, textOrRegex: string | RegExp) {
  return view.locator('[data-testid="assistant-text"]:visible', {
    hasText: textOrRegex,
  });
}

export function lastAssistantText(
  view: ProbeView,
  textOrRegex: string | RegExp,
) {
  return assistantText(view, textOrRegex).last();
}

export function activeStatusBand(view: ProbeView) {
  return view.locator(`${view.pane} .status-band`);
}

export function lastTaskTool(view: ProbeView) {
  return currentMessageList(view)
    .locator(".message-wrapper")
    .filter({
      has: view.locator(".tool-call", {
        has: view.locator(".tool-name", { hasText: "Task" }),
      }),
    })
    .last();
}

export async function waitForSidebarTask(view: ProbeView, labelText: string) {
  // master resume.spec.ts:216
  await expect(
    view.locator(".sidebar-item .sidebar-label", { hasText: labelText }),
  ).toBeVisible();
}

export function sidebarTaskByLabel(view: ProbeView, labelText: string) {
  return view.locator(".sidebar-item:not(.sidebar-new-task)", {
    has: view.locator(".sidebar-label", { hasText: labelText }),
  });
}

export async function expectVisibleToolCall(
  view: ProbeView,
  commandText: string,
) {
  // master resume.spec.ts:244
  await expect(
    view.locator(".tool-call:visible", { hasText: commandText }),
  ).toBeVisible();
}

export async function extractLatestQuestionQid(view: ProbeView) {
  const questionMessage = view
    .locator(".system-user-message")
    .filter({ hasText: /Question from task.*qid=\d+/ })
    .last();
  const text = await questionMessage.textContent();
  return Number.parseInt(text!.match(/qid=(\d+)/)![1]!, 10);
}
