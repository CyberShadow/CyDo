import { test, expect, enterSession, sendMessage } from "./fixtures";
import {
  activeTid,
  createTopLevelTask,
  currentMessageList,
  eventText,
  extractLatestQuestionQid,
  observeTaskCreatedEvents,
  observeTaskEvents,
  observeSelectionHistory,
  openTask,
  waitForTaskEvent,
  observeTaskResultItems,
  waitForTaskResultItem,
} from "../harness-ui/ask-answer-helpers";

test("Ask/Answer: two children asking simultaneously are queued", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  const taskCreatedEvents = observeTaskCreatedEvents(page);
  const events = observeTaskEvents(page);

  await enterSession(page);

  // Create two sub-tasks that both call Ask(question) with no tid (ask parent).
  // The first child's question is the next event returned by the parent's Task call.
  // The second question is queued and delivered after the first is answered.
  await sendMessage(page, "call 2 tasks research call ask what approach?");

  let secondChildTid: number | null = null;
  await expect(async () => {
    const subtaskTids = taskCreatedEvents
      .filter(
        (event) => event.relation_type === "subtask" && event.parent_tid === 1,
      )
      .map((event) => event.tid)
      .sort((a, b) => a - b);
    expect(subtaskTids.length).toBeGreaterThanOrEqual(2);
    secondChildTid = subtaskTids[1] ?? null;
    expect(secondChildTid).not.toBeNull();
  }).toPass();

  // Wait for both children to appear in the sidebar (confirms auto-focus to tid=2
  // has settled), then navigate back to the parent (tid=1) to see the Task result.
  await page.locator(`.sidebar-item[data-tid="${secondChildTid}"]`).waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for parent's Turn 2 to complete (mock returns "Done." for the Task result).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Capture qid of the first question from the observed task result.
  const firstQuestion = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" && item["message"] === "what approach?",
  );
  const firstQid = firstQuestion["qid"] as number;
  const secondQuestion = await waitForTaskEvent(
    events,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      eventText(event).includes("[SYSTEM: Question from task ") &&
      eventText(event).includes("what approach?"),
  );
  const secondQid = Number(
    eventText(secondQuestion.event).match(/qid=(\d+)/)?.[1],
  );
  expect(secondQid).toBeGreaterThan(firstQid);

  // Answer the first child using the observed qid.
  await sendMessage(page, `call answer ${firstQid} answer one`);

  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "delivered" && item["qid"] === firstQid,
  );

  // The first Answer focuses its child. The batch is still open, so
  // select the parent to answer the other child.
  await expect(
    page.locator(`.sidebar-item[data-tid="${firstQuestion["tid"]}"].active`),
  ).toBeVisible();
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Answer the second child using the observed qid.
  const selectionHistory = await observeSelectionHistory(page);
  await sendMessage(page, `call answer ${secondQid} answer two`);

  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 2,
  );
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === secondChildTid,
  );
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();
  const answeredChildTid = taskCreatedEvents.find(
    (event) =>
      event.parent_tid === 1 &&
      event.relation_type === "subtask" &&
      event.tid !== firstQuestion.tid,
  )?.tid;
  expect(answeredChildTid).toBeDefined();
  await expect
    .poll(() => selectionHistory.returnedFrom(answeredChildTid))
    .toBe(true);
});

test("Ask/Answer: same-workspace top-level peer Ask succeeds", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "peer-root-ready"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("peer-root-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const askerTid = await activeTid(page);

  // Create another top-level task.
  const targetTid = await createTopLevelTask(page);

  // Ask from one top-level peer to another.
  await openTask(page, askerTid);
  await sendMessage(page, `call ask ${targetTid} peer question`);

  await openTask(page, targetTid);
  const askerWaitingIcon = page.locator(
    `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
  );
  const peerQuestion = page
    .locator(".system-user-message")
    .filter({ hasText: /Question from task.*qid=/ })
    .last();
  await expect
    .poll(async () => {
      if (await askerWaitingIcon.isVisible()) return "waiting";
      if (await peerQuestion.isVisible()) return "questioned";
      return "pending";
    })
    .not.toBe("pending");

  const qid = await extractLatestQuestionQid(page);
  await openTask(page, targetTid);
  await sendMessage(page, `call answer ${qid} peer-answer`);

  await openTask(page, askerTid);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("peer-answer", { exact: true })
      .last(),
  ).toBeVisible();
  await expect(
    page.locator(
      `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
    ),
  ).not.toBeVisible();
  const askTarget = page
    .locator('[style*="display: contents"] .message-list')
    .getByTestId("cydo-call-target-open");
  await expect(askTarget).toBeVisible();
  await expect(askTarget).toHaveAttribute(
    "href",
    new RegExp(`/task/${targetTid}$`),
  );
  await expect(page.locator(".toast-item-error")).toHaveCount(0);
});

test("Ask/Answer: same-workspace non-direct Ask succeeds", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "non-direct-root-ready"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("non-direct-root-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const rootTid = await activeTid(page);
  const observedRootTaskResults = observeTaskResultItems(page, rootTid);

  // Create a second top-level task and a child under the first one.
  const askerTid = await createTopLevelTask(page);
  await openTask(page, rootTid);
  await sendMessage(
    page,
    'call task research reply with "non-direct-leaf-ready"',
  );
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("non-direct-leaf-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const leafTaskResult = await waitForTaskResultItem(
    observedRootTaskResults,
    (item) =>
      item["status"] === "success" &&
      item["summary"] === "non-direct-leaf-ready" &&
      typeof item["tid"] === "number",
  );
  const leafTid = leafTaskResult["tid"] as number;
  expect(leafTid).toBeGreaterThan(askerTid);
  await page.locator(`.sidebar-item[data-tid="${leafTid}"]`).waitFor({
    state: "visible",
  });

  // Ask from top-level peer to a non-direct task in the same workspace.
  await openTask(page, askerTid);
  await sendMessage(page, `call ask ${leafTid} non-direct question`);

  const askerWaitingIcon = page.locator(
    `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
  );
  const nonDirectAnswer = page
    .locator('[style*="display: contents"] .message-list')
    .getByText("non-direct-answer", { exact: true })
    .last();
  await expect
    .poll(async () => {
      if (await askerWaitingIcon.isVisible()) return "waiting";
      if (await nonDirectAnswer.isVisible()) return "answered";
      return "pending";
    })
    .not.toBe("pending");

  await expect(nonDirectAnswer).toBeVisible();
  await expect(
    page.locator(`.sidebar-item[data-tid="${askerTid}"].active`),
  ).toBeVisible();

  await openTask(page, leafTid);
  await expect(
    page
      .locator(".system-user-message")
      .filter({ hasText: /Question from task.*qid=/ })
      .last(),
  ).toBeVisible();

  await openTask(page, askerTid);
  await expect(nonDirectAnswer).toBeVisible();
  await expect(
    page.locator(
      `.sidebar-item[data-tid="${askerTid}"] .task-type-icon.waiting`,
    ),
  ).not.toBeVisible();
});

test("Ask/Answer: wrong answerer gets Unknown question ID", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  await enterSession(page);

  await sendMessage(
    page,
    "call task research call ask what approach should I use?",
  );
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("what approach should I use?")
      .last(),
  ).toBeVisible();
  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 2 &&
      item["message"] === "what approach should I use?",
  );
  const capturedQid = questionResult["qid"] as number;
  const askerTid = await activeTid(page);

  // Create an unrelated top-level task that is not the answerer for the captured qid.
  const wrongAnswererTid = await createTopLevelTask(page);

  // Parent (tid=1) is the authorized answerer for the captured qid.
  await openTask(page, askerTid);

  // Wrong answerer cannot answer the captured qid.
  await openTask(page, wrongAnswererTid);
  await sendMessage(page, `call answer ${capturedQid} wrong`);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/unknown question id/i)
      .last(),
  ).toBeVisible();

  // Authorized answerer responds and unblocks the waiting child.
  await openTask(page, askerTid);
  await sendMessage(page, `call answer ${capturedQid} recovered-answer`);

  await openTask(page, askerTid);
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("recovered-answer", { exact: true })
      .last(),
  ).toBeVisible();
});

test("Ask/Answer: self Ask is rejected", async ({ page, agentType }) => {
  await enterSession(page);
  await sendMessage(page, 'reply with "self-ask-root-ready"');
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("self-ask-root-ready", { exact: true })
      .last(),
  ).toBeVisible();
  const selfTid = await activeTid(page);

  await sendMessage(page, `call ask ${selfTid} hello`);

  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/ask target must be a different task/i)
      .last(),
  ).toBeVisible();
  await expect(
    page.locator(
      `.sidebar-item[data-tid="${selfTid}"] .task-type-icon.waiting`,
    ),
  ).not.toBeVisible();
});

test("Ask/Answer: invalid Ask target returns error", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  // Ask a nonexistent tid — should return an error.
  await sendMessage(page, "call ask 999 hello");

  // The error message should include "not found".
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/not found/i)
      .last(),
  ).toBeVisible();
});

test("Ask/Answer: Ask to active sub-task delivers follow-up message", async ({
  page,
  agentType,
}) => {
  await enterSession(page);

  // "call active-child-test" creates:
  //   - child tid=2: stalls (LLM connection kept open)
  //   - child tid=3: calls Ask("am I doing this right?") asking parent
  await sendMessage(page, "call active-child-test");

  // The UI auto-focuses to tid=2 (the stalling child, created first).
  // Since tid=2 never completes, the UI never auto-returns to the parent.
  // Wait for both children to appear in the sidebar (confirming they were
  // created and the auto-focus to tid=2 has settled), then navigate to tid=1.
  await page.locator('.sidebar-item[data-tid="3"]').waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for child 3's question to appear in the parent's Task tool result.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("am I doing this right?")
      .last(),
  ).toBeVisible();

  // Wait for the parent's Turn 2 to complete: after the Task result with the
  // question is delivered, the mock responds "Done." which the parent outputs
  // as assistant text. This ensures Turn 2 is complete before we send a new
  // user message (otherwise it would race with the task result delivery).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Parent asks the stalling (active) child tid=2 with a follow-up.
  // This should succeed now — asking an active child is allowed.
  // The old behavior would return "Cannot Ask active sub-task" error.
  await sendMessage(page, "call ask 2 hey are you done?");

  // Verify success: the parent enters "waiting" state (yellow dot in sidebar).
  // This means Ask was accepted and the parent is blocking on the batch loop.
  // The old behavior would have returned an error immediately without changing state.
  await expect(
    page.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
  ).toBeVisible();
});

test("Ask/Answer: Ask to busy (waiting) sub-task is enqueued", async ({
  page,
  agentType,
}) => {
  const childResults = observeTaskResultItems(page, 2);
  await enterSession(page);

  // "call busy-child-test" creates two children:
  //   - child A (tid=2): creates grandchild (tid=4) that stalls → becomes "waiting"
  //   - child B (tid=3): asks parent → makes parent's Task return early with a question
  // Tids: 1=parent, 2=child A, 3=child B, 4=grandchild (created by child A).
  await sendMessage(page, "call busy-child-test");

  // Wait for grandchild (tid=4) to appear in sidebar — confirms child A (tid=2) has
  // created its sub-task and entered "waiting" status.
  await page.locator('.sidebar-item[data-tid="4"]').waitFor({
    state: "visible",
  });

  // Navigate to parent (tid=1) which should have the Task result.
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for the parent's turn to finish (mock responds "Done." after task result).
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Parent asks the busy (waiting) child tid=2.
  await sendMessage(page, "call ask 2 hey are you done?");

  // Ask is enqueued — parent enters "waiting" state (no error returned).
  await expect(
    page.locator('.sidebar-item[data-tid="1"] .task-type-icon.waiting'),
  ).toBeVisible();
  const question = await waitForTaskResultItem(
    childResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 1 &&
      String(item["message"]).startsWith("hey are you done?"),
  );
  expect(question["qid"]).toEqual(expect.any(Number));
});

test("Ask/Answer: Answer with invalid qid returns error", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, "call answer 999 hello");
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText(/unknown question/i)
      .last(),
  ).toBeVisible();
});
