import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";

// This scenario checks the item and turn event types produced by Claude.
test("View Source shows item-level events in collapsible list", { tag: "@claude-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);
  await sendMessage(page, "run command echo view-source-events-test");

  const timeout = responseTimeout(agentType);

  // The selected message's turn/stop row marks the end of the turn.
  await expect(
    page.locator(".tool-result", { hasText: "view-source-events-test" }),
  ).toBeVisible({ timeout });

  // Wait for the final "Done." response from the assistant
  await expect(assistantText(page, "Done.")).toBeVisible({ timeout });

  // Hover over the last assistant message to reveal action buttons
  const lastAssistantMsg = page.locator(".message-wrapper").filter({
    has: assistantText(page, "Done."),
  });
  await lastAssistantMsg.hover();

  // Click the View Source button
  const id = await lastAssistantMsg.getAttribute("id");
  expect(id).toBeTruthy();
  const wrapper = page.locator(`[id=${JSON.stringify(id)}]`);
  const viewSourceBtn = wrapper.locator(".view-source-btn");
  await expect(viewSourceBtn).toBeVisible();
  await viewSourceBtn.click();

  // The source view should show collapsible event items with type labels
  const sourceView = wrapper.locator(":scope > .source-view");
  await expect(sourceView).toBeVisible();

  // Event types should be visible in collapsed headers
  const eventTypes = sourceView.locator(".source-event-type");
  const eventType = (label: string) =>
    eventTypes.filter({ hasText: new RegExp(`^${label}$`) });
  await expect(eventType("turn/stop")).toBeVisible({ timeout });

  await expect(eventType("item/started").first()).toBeVisible();
  await expect(eventType("item/completed").first()).toBeVisible();

  // item/delta events must NOT be in rawSource (they are excluded to avoid bloat)
  await expect(eventType("item/delta")).toHaveCount(0);
});
