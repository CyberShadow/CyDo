import type { ProbeView } from "./locator";

export function currentMessageList(view: ProbeView) {
  return view.locator(`${view.pane} .message-list`);
}

// Additive result checks use the output of the intended tool, after selecting
// the call itself. The request can contain the same marker as its result.
export function toolResult(view: ProbeView, name: "Task" | "Ask" | "Answer") {
  return currentMessageList(view)
    .locator(".tool-call", {
      has: view.locator(":scope > .tool-header > .tool-name", {
        hasText: new RegExp(`^(?:(?:mcp__)?cydo[:_]+)?${name}$`, "i"),
      }),
    })
    .last()
    .locator(":scope > [data-testid='tool-result']");
}
