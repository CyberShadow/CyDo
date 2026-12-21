import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { test, expect, activeStatusBand, enterSession, sendMessage } from "./fixtures";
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
  parseTaskResultItems,
  waitForTaskEvent,
  observeTaskResultItems,
  waitForTaskResultItem,
} from "../harness-ui/ask-answer-helpers";

test("Ask/Answer: simultaneous questions from two children both arrive", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = observeTaskResultItems(page);
  const taskCreatedEvents = observeTaskCreatedEvents(page);
  const events = observeTaskEvents(page);

  await enterSession(page);

  // Create two sub-tasks that both call Ask(question) with no tid (ask parent).
  // The first question arrives in the Task call. The other arrives in the
  // same inbox drain or in a system message while the parent is idle.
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
  await expect(
    currentMessageList(page).getByText(
      /will be returned by a later waiting CyDo call/,
    ),
  ).toBeVisible();
  const firstQid = firstQuestion["qid"] as number;
  const secondQuestion = await waitForTaskEvent(events, ({ tid, event }) => {
    if (tid !== 1) return false;
    if (event.type === "item/result")
      return parseTaskResultItems(event)?.some(
        (item) => item.status === "question" && item.tid !== firstQuestion.tid &&
          item.message === "what approach?",
      ) ?? false;
    return event.type === "item/started" && event.item_type === "user_message" &&
      eventText(event).includes("[SYSTEM: Question from task ") &&
      eventText(event).includes("what approach?");
  });
  const secondQid = secondQuestion.event.type === "item/result"
    ? Number(parseTaskResultItems(secondQuestion.event)?.find(
        (item) => item.status === "question" && item.tid !== firstQuestion.tid &&
          item.message === "what approach?",
      )?.qid)
    : Number(eventText(secondQuestion.event).match(/qid=(\d+)/)?.[1]);
  expect(secondQid).toBeGreaterThan(firstQid);

  await waitForTaskEvent(
    events,
    ({ tid, event }) => tid === 1 && event.type === "turn/result",
    { sinceIndex: secondQuestion.index + 1 },
  );
  await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");

  // Answer the first child using the observed qid.
  await sendMessage(page, `call answer ${firstQid} answer one`);

  const delivered = await waitForTaskEvent(
    events,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/result" &&
      (parseTaskResultItems(event)?.some(
        (item) => item["status"] === "delivered" && item["qid"] === firstQid,
      ) ?? false),
  );
  // The delivered result anchors the first Answer turn.
  await waitForTaskEvent(
    events,
    ({ tid, event }) => tid === 1 && event.type === "turn/result",
    { sinceIndex: delivered.index + 1 },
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
  const selectionHistory = observeSelectionHistory(page);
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
    new RegExp(`/task/${targetTid}\\?qid=${qid}&event=question_received$`),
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

test("Idle waiting row shows its event in View source", async ({
  page,
  backend,
}) => {
  const events = observeTaskEvents(page);
  const releasePath = join(backend.wsDir, `waiting-source-${randomUUID()}`);
  await enterSession(page);
  try {
    await sendMessage(
      page,
      `call task research call held-question-test ${releasePath}`,
    );

    // The page follows focus hints and only stays subscribed to tasks it
    // renders. Child 4 finishes after every hint away from task 2.
    await expect(
      page
        .locator('.sidebar-item[data-tid="4"]')
        .locator(".task-type-icon.completed, .task-type-icon.resumable"),
    ).toBeVisible();
    await openTask(page, 2);

    const { tid: parent, event } = await waitForTaskEvent(
      events,
      ({ event }) =>
        event.type === "cydo/task_waiting" &&
        (event.waiting?.batches.some((batch) => batch.finished === 1) ?? false),
    );
    await openTask(page, parent);

    const messages = currentMessageList(page);
    const waiting = messages.getByTestId("task-waiting");
    await expect(waiting).toBeVisible();
    const wrapper = messages.locator(".message-wrapper").filter({
      has: page.getByTestId("task-waiting"),
    });
    const viewSource = wrapper.getByTitle("View source");
    expect(await viewSource.count()).toBe(1);
    await viewSource.click();

    const entry = messages.locator(".source-event").filter({
      has: page.getByText("cydo/task_waiting", { exact: true }),
    });
    await entry.getByText("cydo/task_waiting", { exact: true }).click();
    await entry.getByRole("button", { name: "Abstract" }).click();
    await expect
      .poll(async () => JSON.parse((await entry.locator("pre").textContent())!))
      .toEqual(event);
  } finally {
    writeFileSync(releasePath, "");
    rmSync(releasePath, { force: true });
  }
});
