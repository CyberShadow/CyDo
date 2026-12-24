import {
  test,
  expect,
  enterSession,
  sendMessage,
  observeDeliveredOutcomes,
  resultsDivider,
} from "./fixtures";
import { waitsForCydoCalls } from "../lib/agent";

test("parallel Task results keep request order and never render null", async ({
  page,
  agentType,
}) => {
  const outcomes = observeDeliveredOutcomes(page);
  await enterSession(page);

  // Create 2 parallel sub-tasks that each reply with a known marker.
  // "call 2 tasks research reply with ..." creates a Task tool call with
  // 2 task specs, both of type "research" and prompt 'reply with "parallel-ok"'.
  await sendMessage(page, 'call 2 tasks research reply with "parallel-ok"');

  // The second child's row or the folded summary shows that both children exist.
  await page
    .locator('.sidebar-item[data-tid="3"], .sidebar-item[data-tid="subtasks:1"]')
    .first()
    .waitFor({ state: "visible" });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  const msgList = page.locator('[style*="display: contents"] .message-list');

  // Wait for the parent turn to complete. Copilot/Claude agents emit "Done." as
  // an assistant text response after processing the Task tool result.  Codex may
  // not emit any text (context compaction can end the turn silently), so we also
  // accept the first task spec appearing as an equivalent completion signal.
  const firstSpec = msgList.locator('.tool-result-container .cydo-task-spec').first();
  await expect(
    msgList.getByText("Done.", { exact: true }).or(firstSpec).first(),
  ).toBeVisible();

  if (!waitsForCydoCalls(agentType)) {
    // agy's Task returned at once; one system message carries both results.
    await expect(resultsDivider(page)).toBeVisible();
    expect(outcomes).toHaveLength(1);
    expect(
      outcomes[0]!.map((item) => [item["tid"], item["summary"]]),
    ).toEqual([
      [2, "parallel-ok"],
      [3, "parallel-ok"],
    ]);
    return;
  }

  // Scope to the tool result container inside the Task tool call.
  // The .tool-result-container holds result items, while .cydo-task-spec also
  // appears in the input section. Scoping avoids double-counting.
  const resultSpecs = msgList.locator(
    '.tool-result-container .cydo-task-spec',
  );
  await expect(resultSpecs).toHaveCount(2);

  // The UI should preserve request order (tid 2, then tid 3) and each item
  // should contain the child output instead of fallback null text.
  await expect(
    resultSpecs.nth(0).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute("href", /\/task\/2$/);
  await expect(
    resultSpecs.nth(1).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute("href", /\/task\/3$/);
  for (let i = 0; i < 2; i++) {
    const spec = resultSpecs.nth(i);
    await expect(spec.getByText("parallel-ok")).toBeVisible();
  }
  await expect(
    msgList.locator('.tool-result-container').last().getByText("result: null"),
  ).toHaveCount(0);
});
