import type {
  TaskCatalogRow,
  TaskUpdatedMessage,
} from "../../web/src/protocol";
import { supportsMcpCallCorrelation } from "../lib/agent";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  taskPane,
  observeDeliveredOutcomes,
  waitForDeliveredOutcome,
  resultsDivider,
} from "./fixtures";
import {
  currentMessageList,
  lastTaskTool,
  observeTaskResultItems,
  observeSelectionHistory,
  retainCompletedChildHistory,
  waitForLatestTaskResultEvent,
  openTask,
  waitForTaskResultItem,
  type ObservedTaskEvent,
  parseTaskResultItems,
  eventText,
  observeTaskEvents,
  observeTaskStatuses,
  waitForTaskEvent,
  observeTaskResultEvents,
  observeTaskCreatedEvents,
  observeTaskReloadEvents,
} from "./ask-answer-helpers";
import { waitsForCydoCalls } from "../lib/agent";
import { randomUUID } from "node:crypto";
import { rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";

test("Ask/Answer: follow-up to completed sub-task", async ({
  page,
  agentType,
}) => {
  const observedTaskEvents = observeTaskEvents(page);
  const outcomes = observeDeliveredOutcomes(page);
  const taskCreatedEvents = observeTaskCreatedEvents(page);
  const reloadEvents = observeTaskReloadEvents(page);
  const completedTasks: { tid: number; eventIndex: number }[] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", (frame) => {
      const data = JSON.parse(frame.payload.toString()) as Partial<
        Pick<TaskUpdatedMessage, "type">
      > & { task?: Pick<TaskCatalogRow, "tid" | "status"> };
      if (
        (data.type === "task_updated" ||
          data.type === "task_catalog_updated") &&
        data.task?.status === "completed"
      ) {
        completedTasks.push({
          tid: data.task.tid,
          eventIndex: observedTaskEvents.length,
        });
      }
    });
  });
  await enterSession(page);
  const selectionHistory = observeSelectionHistory(page);

  // Create a sub-task that completes normally.
  await sendMessage(page, 'call task research reply with "initial-result"');

  // Wait for the sub-task result to appear (marker text from sub-task).
  if (waitsForCydoCalls(agentType))
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("initial-result", { exact: true })
        .last(),
    ).toBeVisible();
  else {
    await waitForDeliveredOutcome(outcomes, {
      status: "success",
      summary: "initial-result",
    });
    await expect(resultsDivider(page)).toBeVisible();
    // agy replied once to Task's immediate return, and again to the results.
    await expect(
      currentMessageList(page).getByText("Done.", { exact: true }),
    ).toHaveCount(2);
  }

  // Wait for the parent's turn to complete (mock responds "Done." after seeing
  // the Task tool result). This ensures the session is in "alive" state before
  // sending the follow-up.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // L137's Task call drifts focus to the child. Wait for the corrective
  // focus_hint(child → parent) from delivery of the batch result
  // before sending the follow-up Ask, otherwise its sendMessage
  // may click the child's textarea, which gets hidden mid-action when
  // focus returns to parent.
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  let childTid: number | null = null;
  await expect(async () => {
    childTid =
      taskCreatedEvents.find(
        (event) => event.relation_type === "subtask" && event.parent_tid === 1,
      )?.tid ?? null;
    expect(childTid).not.toBeNull();
  }).toPass();

  await expect.poll(() => selectionHistory.returnedFrom(childTid)).toBe(true);

  await retainCompletedChildHistory(
    page,
    childTid!,
    "initial-result",
    reloadEvents,
  );

  const doneCountBeforeFollowUpAsk = await currentMessageList(page)
    .getByText("Done.", { exact: true })
    .count();
  const reloadCountBeforeFollowUpAsk = reloadEvents.length;
  const followUpStart = observedTaskEvents.length;

  // Parent calls Ask on the completed child with a follow-up question.
  await sendMessage(page, `call ask ${childTid} any follow-up?`);

  const parentAskStarted = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/started" &&
      event.item_type === "tool_use" &&
      event.name === "Ask" &&
      event.tool_server === "cydo",
    { sinceIndex: followUpStart },
  );
  const parentAskItemId = parentAskStarted.event.item_id;
  expect(parentAskItemId).toEqual(expect.any(String));
  expect(parentAskItemId).not.toBe("");

  const childFollowUp = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === childTid &&
      event.type === "item/started" &&
      event.item_type === "user_message" &&
      // Claude labels its live resumed user echo replay; the high-water
      // boundary still excludes historical events for that driver.
      (agentType === "claude" || !event.is_replay) &&
      !event.is_synthetic &&
      !event.is_meta &&
      eventText(event).includes(
        "[SYSTEM: Follow-up question from parent task (qid=",
      ) &&
      eventText(event).includes("any follow-up?"),
    { sinceIndex: followUpStart },
  );
  const childFollowUpText = eventText(childFollowUp.event);
  const qid = childFollowUpText.match(/qid=(\d+)/)?.[1];
  expect(qid).toBeDefined();
  if (agentType !== "claude") {
    expect(childFollowUp.event.correlation_id).toBe(`follow-up:${qid}`);
  }

  const childAnswerStarted = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === childTid &&
      event.type === "item/started" &&
      event.item_type === "tool_use" &&
      event.name === "Answer" &&
      event.tool_server === "cydo",
    { sinceIndex: childFollowUp.index + 1 },
  );

  const parentAskResult = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/result" &&
      event.item_id === parentAskItemId,
    // agy's Ask returns before the child can answer.
    {
      sinceIndex:
        (waitsForCydoCalls(agentType) ? childAnswerStarted : parentAskStarted)
          .index + 1,
    },
  );
  expect(eventText(parentAskResult.event)).toMatch(/"events"\s*:\s*\[/);
  if (waitsForCydoCalls(agentType))
    expect(parseTaskResultItems(parentAskResult.event)).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          status: "answered",
          tid: childTid,
          message: "follow-up-answered",
        }),
      ]),
    );
  else {
    expect(eventText(parentAskResult.event)).toContain(
      "This call did not wait",
    );
    await waitForDeliveredOutcome(outcomes, {
      status: "answered",
      tid: childTid!,
      message: "follow-up-answered",
    });
  }

  const childAnswerResult = await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === childTid &&
      event.type === "item/result" &&
      event.item_id === childAnswerStarted.event.item_id,
    { sinceIndex: childAnswerStarted.index + 1 },
  );
  expect(parseTaskResultItems(childAnswerResult.event)).toEqual(
    expect.arrayContaining([
      expect.objectContaining({
        status: "delivered",
        tid: 1,
        qid: Number(qid),
      }),
    ]),
  );

  // The child's completion follows its own Answer result. The parent's
  // agent process publishes the Ask result independently.
  await expect
    .poll(
      () =>
        completedTasks.find(
          ({ tid, eventIndex }) =>
            tid === childTid && eventIndex > childAnswerStarted.index,
        )?.eventIndex,
    )
    .toBeGreaterThan(childAnswerResult.index);

  await waitForTaskEvent(
    observedTaskEvents,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/started" &&
      event.item_type === "text" &&
      !event.is_replay &&
      !event.is_synthetic &&
      !event.is_meta,
    { sinceIndex: parentAskResult.index + 1 },
  );

  // Keep the rendered result assertion separate from the protocol evidence.
  if (waitsForCydoCalls(agentType))
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("follow-up-answered", { exact: true })
        .last(),
    ).toBeVisible();
  else
    await expect(
      currentMessageList(page).locator(".system-user-label", {
        hasText: /^Answer to your question \d+ from task/,
      }),
    ).toBeVisible();

  if (agentType === "claude") {
    await expect
      .poll(async () => {
        return currentMessageList(page)
          .getByText("Done.", { exact: true })
          .count();
      })
      .toBeGreaterThan(doneCountBeforeFollowUpAsk);
  }

  await openTask(page, childTid!);
  await expect(
    page.locator(
      '[style*="display: contents"] .message-list .message.user-message.system-user-message',
      { hasText: "Follow-up from parent task" },
    ),
  ).toBeVisible();

  await expect(
    currentMessageList(page)
      .locator('[data-testid="assistant-text"]')
      .getByText("initial-result", { exact: true }),
  ).toBeVisible();

  await expect
    .poll(() =>
      reloadEvents
        .slice(reloadCountBeforeFollowUpAsk)
        .some((event) => event.tid === childTid),
    )
    .toBe(true);

  await page.reload();
  await openTask(page, 1);
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();
  await openTask(page, childTid!);
  await expect(
    page.locator(
      '[style*="display: contents"] .message-list .message.user-message.system-user-message',
      { hasText: "Follow-up from parent task" },
    ),
  ).toBeVisible();
});

test("Ask/Answer: child asks parent, parent answers", async ({
  page,
  agentType,
}) => {
  const observedTaskResults = waitsForCydoCalls(agentType)
    ? observeTaskResultItems(page)
    : observeDeliveredOutcomes(page);
  const observedTaskEvents = observeTaskEvents(page);

  await enterSession(page);

  // Create a sub-task that calls Ask(question) with no tid (asks parent).
  // The parent's Task call returns with the question.
  // The mock sees "[SYSTEM:" in parent's turn-complete and returns "Done."
  // Parent stays alive (interactive) and waits.
  await sendMessage(
    page,
    "call task research call ask what approach should I use?",
  );

  // Wait for the child (tid=2) to appear in the sidebar (confirms auto-focus happened),
  // then navigate back to the parent (tid=1) to see the Task result with the question.
  await page.locator('.sidebar-item[data-tid="2"]').waitFor({
    state: "visible",
  });
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for question to appear in parent's Task tool result, or on agy in the
  // system message that delivers it.
  await expect(
    waitsForCydoCalls(agentType)
      ? currentMessageList(page).getByText("what approach should I use?").last()
      : currentMessageList(page)
          .locator(".system-user-message")
          .filter({
            has: page.locator(".system-user-heading", {
              hasText: /^Question from task$/,
            }),
          })
          .locator(".system-user-body", {
            hasText: "what approach should I use?",
          }),
  ).toBeVisible();

  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 2 &&
      item["message"] === "what approach should I use?",
  );
  const capturedQid = questionResult["qid"] as number;

  // Wait for parent's Turn 2 to complete (mock responds "Done." after seeing the
  // Task result with the question). This prevents a race where the Answer
  // arrives before Turn 2 finishes processing the Task result.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  await openTask(page, 2);
  // ACP toolCallId is not propagated to MCP, so agy has no child-task link.
  if (supportsMcpCallCorrelation(agentType)) {
    const pendingAskTarget = page
      .locator('[style*="display: contents"] .message-list')
      .getByTestId("cydo-call-target-open");
    await expect(pendingAskTarget).toBeVisible();
    await expect(pendingAskTarget).toHaveAttribute(
      "href",
      new RegExp(`/task/1\\?qid=${capturedQid}&event=question_received$`),
    );
    const pendingAsk = page
      .locator('[style*="display: contents"] .message-list .tool-call')
      .filter({ has: page.getByTestId("cydo-call-target-open") });
    await expect(pendingAsk.getByTestId("tool-result")).toHaveCount(0);
    const askStarted = await waitForTaskEvent(
      observedTaskEvents,
      ({ tid, event }) =>
        tid === 2 &&
        event.type === "item/started" &&
        event.item_type === "tool_use" &&
        event.name === "Ask" &&
        event.tool_server === "cydo",
    );
    const askItemId = askStarted.event.item_id;
    expect(askItemId).toEqual(expect.any(String));
    const askWaiting = await waitForTaskEvent(
      observedTaskEvents,
      ({ tid, event }) =>
        tid === askStarted.tid &&
        event.type === "cydo/item_enriched" &&
        event.item_id === askItemId &&
        event.waiting != null,
      { sinceIndex: askStarted.index + 1 },
    );
    expect(askWaiting.event.waiting).toEqual({
      batches: [],
      questions: [{ qid: capturedQid, target_tid: 1 }],
    });
    expect(askWaiting.seq).toEqual(expect.any(Number));
    const messageId = await pendingAsk.evaluate(
      (call) => call.closest(".message-wrapper")!.id,
    );
    const wrapper = currentMessageList(page).locator(
      `[id=${JSON.stringify(messageId)}]`,
    );
    const sourceButton = wrapper.locator(
      ":scope > .message-actions .view-source-btn",
    );
    await sourceButton.press("Enter");
    await expect(
      wrapper.locator(".source-view .source-event-seq", {
        hasText: new RegExp(`^${askWaiting.seq}$`),
      }),
    ).toBeVisible();
    await sourceButton.press("Enter");
    await expect(pendingAsk).toBeVisible();
    await expect(pendingAsk.getByTestId("cydo-waiting")).toHaveCount(0);
  } else {
    const ask = page
      .locator('[style*="display: contents"] .message-list .tool-call')
      .filter({ has: page.locator(".tool-name", { hasText: /^Ask$/ }) });
    await expect(ask).toBeVisible();
    await expect(ask.getByTestId("cydo-call-target-open")).toHaveCount(0);
    // agy's Ask has already returned; OpenCode's is still waiting.
    await expect(ask.getByTestId("tool-result")).toHaveCount(
      waitsForCydoCalls(agentType) ? 0 : 1,
    );
  }

  await openTask(page, 1);
  // Parent answers the pending question using the observed qid.
  await sendMessage(page, `call answer ${capturedQid} use approach A`);

  // The child receives the answer, responds "Done." (isToolResult → mock), and exits.
  // Parent's Answer call returns with the batch completion result.
  await expect(
    page
      .locator(
        '[style*="display: contents"] .message-list .tool-result, [style*="display: contents"] .message-list .cydo-task-spec',
      )
      .last(),
  ).toBeVisible();
  await openTask(page, 1);
  const answerTarget = page
    .locator('[style*="display: contents"] .message-list')
    .getByTestId("cydo-call-target-open");
  // ACP toolCallId is not propagated to MCP, so agy has no child-task link.
  if (supportsMcpCallCorrelation(agentType)) {
    await expect(answerTarget).toBeVisible();
    await expect(answerTarget).toHaveAttribute(
      "href",
      new RegExp(`/task/2\\?qid=${capturedQid}&event=answer_received$`),
    );
  } else {
    await expect(answerTarget).toHaveCount(0);
  }
  if (!waitsForCydoCalls(agentType))
    await waitForDeliveredOutcome(observedTaskResults, {
      status: "success",
      tid: 2,
    });
  await expect(page.locator(".toast-item-error")).toHaveCount(0);
});

test("Ask/Answer: batch with one completing child and one asking child", async ({
  page,
  agentType,
}) => {
  const callResults = observeTaskResultItems(page);
  const observedTaskResults = waitsForCydoCalls(agentType)
    ? callResults
    : observeDeliveredOutcomes(page);

  await enterSession(page);

  // "call mixed batch research" spawns two children:
  //   - child A: replies with "normal-child-done" (completes normally)
  //   - child B: calls Ask("what approach should I use?") (asks parent)
  // The first available question wakes the parent's Task call.
  await sendMessage(page, "call mixed batch research");

  // Capture the qid from child B's observed question result.
  const questionResult = await waitForTaskResultItem(
    observedTaskResults,
    (item) =>
      item["status"] === "question" &&
      item["tid"] === 3 &&
      item["message"] === "what approach should I use?",
  );
  const capturedQid = questionResult["qid"] as number;

  // The batch is still open while child B waits for an answer.
  await page.locator('.sidebar-item[data-tid="1"]').click();
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // Wait for child B's question to appear in parent's result.
  await expect(
    waitsForCydoCalls(agentType)
      ? currentMessageList(page).getByText("what approach should I use?").last()
      : currentMessageList(page)
          .locator(".system-user-message")
          .filter({
            has: page.locator(".system-user-heading", {
              hasText: /^Question from task$/,
            }),
          })
          .locator(".system-user-body", {
            hasText: "what approach should I use?",
          }),
  ).toBeVisible();

  // Wait for the parent's turn to complete after returning the question.
  // Sending Answer while this turn is still finalizing can race and skip
  // the expected batch-result shape.
  await expect(
    page
      .locator('[style*="display: contents"] .message-list')
      .getByText("Done.", { exact: true })
      .last(),
  ).toBeVisible();

  // Parent answers child B using the observed qid.
  await sendMessage(page, `call answer ${capturedQid} use approach A`);

  // The batch result retains request order, whichever carrier receives it.
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 2,
  );
  await waitForTaskResultItem(
    observedTaskResults,
    (item) => item["status"] === "success" && item["tid"] === 3,
  );
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();
  if (!waitsForCydoCalls(agentType)) {
    // Answer returned at once; both results arrive together afterwards.
    const answered = await waitForTaskResultItem(
      callResults,
      (item) => item["status"] === "complete" && item["qid"] === capturedQid,
    );
    expect(answered["tid"]).toBe(3);
    expect(answered["note"]).toContain("This call did not wait");
    await expect(resultsDivider(page)).toBeVisible();
    expect(
      observedTaskResults
        .flat()
        .filter((item) => item["status"] === "success")
        .map((item) => [item["tid"], item["summary"]]),
    ).toEqual([
      [2, "normal-child-done"],
      [3, expect.any(String)],
    ]);
    return;
  }
  const finalSpecs = page
    .locator(
      '[style*="display: contents"] .message-list .tool-result-container',
    )
    .last()
    .locator(".cydo-task-spec");
  await expect(finalSpecs).toHaveCount(3);
  await expect(
    finalSpecs.nth(0).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute(
    "href",
    new RegExp(`/task/3[?]qid=${capturedQid}&event=answer_received$`),
  );
  await expect(finalSpecs.nth(0)).toContainText(
    "Your answer was delivered to task 3.",
  );
  await expect(
    finalSpecs.nth(1).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute("href", /\/task\/2$/);
  await expect(finalSpecs.nth(1)).toContainText("normal-child-done");
  await expect(
    finalSpecs.nth(2).locator('[data-testid="cydo-task-spec-open"]'),
  ).toHaveAttribute("href", /\/task\/3$/);
});

test("Ask/Answer: answer reaches the parent's Ask", async ({
  page,
  agentType,
}) => {
  const events = observeTaskEvents(page);
  const outcomes = observeDeliveredOutcomes(page);
  await enterSession(page);

  // Create a child that completes normally.
  await sendMessage(page, 'call task research reply with "initial-result"');
  if (waitsForCydoCalls(agentType)) {
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("initial-result", { exact: true })
        .last(),
    ).toBeVisible();
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("Done.", { exact: true })
        .last(),
    ).toBeVisible();
  } else {
    await waitForDeliveredOutcome(outcomes, {
      status: "success",
      summary: "initial-result",
    });
    await expect(
      currentMessageList(page).getByText("Done.", { exact: true }),
    ).toHaveCount(2);
  }

  // L713's Task call drifts focus to the child. Wait for the corrective
  // focus_hint(child → parent) from delivery of the batch result
  // before sending the follow-up Ask, otherwise its sendMessage
  // may click the child's textarea, which gets hidden mid-action when
  // focus returns to parent.
  await expect(
    page.locator('.sidebar-item[data-tid="1"].active'),
  ).toBeVisible();

  // The child Answers and then runs a separate Bash tool.
  await sendMessage(page, "call ask 2 deferred-test");

  if (!waitsForCydoCalls(agentType)) {
    await waitForDeliveredOutcome(outcomes, {
      status: "answered",
      tid: 2,
      message: "deferred-answer-result",
    });
    return;
  }
  await waitForTaskEvent(
    events,
    ({ tid, event }) =>
      tid === 1 &&
      event.type === "item/result" &&
      parseTaskResultItems(event)?.some(
        (item) =>
          item["status"] === "answered" &&
          item["tid"] === 2 &&
          item["message"] === "deferred-answer-result" &&
          typeof item["qid"] === "number",
      ) === true,
  );
});

// Claude-only: streams the Ask before the Claude assistant message finishes.
test(
  "Ask/Answer: answer delivery tolerates an eagerly dispatched Ask",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    // Claude Code ≥2.1.2xx dispatches a completed tool_use block as soon as
    // its input finishes streaming, before the rest of the assistant message
    // has arrived. The Ask result must still arrive while that stream runs.
    await enterSession(page);

    // Create a child that completes normally.
    await sendMessage(page, 'call task research reply with "initial-result"');
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("initial-result", { exact: true })
        .last(),
    ).toBeVisible();
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("Done.", { exact: true })
        .last(),
    ).toBeVisible();

    // Wait for the batch result’s focus_hint (child → parent) before
    // sending the follow-up Ask.
    await expect(
      page.locator('.sidebar-item[data-tid="1"].active'),
    ).toBeVisible();

    // The mock streams the Ask as block 0 of a message whose block 1 keeps
    // trickling for ~25s. The child answers and then does post-answer work.
    await sendMessage(page, "call eager ask 2 deferred-test");

    // The answer must reach the parent as the Ask tool result.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("deferred-answer-result", { exact: true })
        .last(),
    ).toBeVisible();

    // The parent's trailing Bash tool call must also run to completion —
    // the turn survives the mid-stream answer delivery.
    await expect(
      page
        .locator('[style*="display: contents"] .message-list')
        .getByText("post-ask-work", { exact: true })
        .last(),
    ).toBeVisible();
  },
);

test("a user follow-up keeps a completed child open until End", async ({
  page,
}) => {
  const created = observeTaskCreatedEvents(page);
  const returnedToParent = new Set<number>();
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString());
      if (frame.type === "focus_hint" && frame.to_tid === 1)
        returnedToParent.add(frame.from_tid);
    });
  });
  await enterSession(page);
  await sendMessage(page, 'call task research reply with "initial-report"');
  const child = () =>
    created.find((event) => event.relation_type === "subtask");
  await expect.poll(() => child()?.tid).toBeDefined();
  const tid = child()!.tid;
  await expect.poll(() => returnedToParent.has(tid)).toBe(true);
  await expect(page.locator('.sidebar-item[data-tid="1"]')).toHaveClass(
    /\bactive\b/,
  );

  await openTask(page, tid);
  const item = page.locator(`.sidebar-item[data-tid="${tid}"]`);
  const pane = taskPane(page, tid);
  const taskCount = created.length;
  await sendMessage(pane, 'reply with "follow-up-report"');
  await expect(
    pane.getByText("follow-up-report", { exact: true }),
  ).toBeVisible();
  await expect(item.locator(".task-type-icon.alive")).toBeVisible();
  const end = pane.getByRole("button", { name: "End", exact: true });
  await expect(end).toBeVisible();
  expect(created).toHaveLength(taskCount);

  await end.click();
  await expect(
    item.locator(".task-type-icon.completed, .task-type-icon.resumable"),
  ).toBeVisible();
  await expect(item.locator(".task-type-icon.alive")).not.toBeVisible();
  expect(created).toHaveLength(taskCount);
});
