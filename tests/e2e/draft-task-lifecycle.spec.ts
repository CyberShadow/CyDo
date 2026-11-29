import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
} from "./fixtures";
import type { Page } from "./fixtures";

async function snapshotTids(page: Page): Promise<Set<string>> {
  const tids = await page
    .locator(".sidebar-item[data-tid]")
    .evaluateAll((els: Element[]) =>
      els.map((el) => el.getAttribute("data-tid")!),
    );
  return new Set(tids);
}

async function waitForNewTid(page: Page, before: Set<string>): Promise<string> {
  let newTid: string | undefined;
  await expect(async () => {
    const tids = await page
      .locator(".sidebar-item[data-tid]")
      .evaluateAll((els: Element[]) =>
        els.map((el) => el.getAttribute("data-tid")!),
      );
    newTid = tids.find((tid: string) => !before.has(tid));
    expect(newTid).toBeTruthy();
  }).toPass();
  return newTid!;
}

test("task created on first keystroke, deleted on blanking", async ({
  page,
}) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  // Type a character to trigger draft task creation
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("x");

  // Wait for a new draft sidebar item to appear
  const draftTid = await waitForNewTid(page, before);

  // Assert the new sidebar item has draft styling
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  // Clear the text to trigger draft deletion
  await input.fill("");

  // Wait for that specific sidebar item to disappear
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();
});

test("draft task becomes active on send", async ({ page, agentType }) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill('Please reply with "draft-active-test"');

  // Wait for draft to appear in sidebar
  const draftTid = await waitForNewTid(page, before);

  // Send the message
  await page.locator(".btn-send:visible").first().click();

  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}$`));
  await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
  await expect(input).toHaveValue("");

  // Assert agent response arrives
  await expect(assistantText(page, "draft-active-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  // Assert sidebar item no longer has draft styling
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).not.toBeAttached();
});

test("no remount during draft creation", async ({ page, agentType }) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  const input = page.locator(".input-textarea:visible").first();
  await input.click();

  const initialInput = await input.elementHandle();
  // Trigger draft creation with the first keystroke, then wait for the
  // promotion boundary to settle before continuing to type through it.
  await input.press("h");

  const draftTid = await waitForNewTid(page, before);
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}(?:/|$)`));
  expect(await initialInput!.evaluate((element) => element.isConnected)).toBe(
    true,
  );
  await initialInput!.dispose();
  await expect(input).toBeFocused();
  await expect(input).toHaveValue("h");

  await input.pressSequentially("ello world", { delay: 100 });

  // The draft should continue accepting input without losing focus or text.
  await expect(input).toBeFocused();
  await expect(input).toHaveValue("hello world");

  // Send and verify all characters came through
  await page.locator(".btn-send:visible").first().click();
  await expect(
    page.locator(".message.user-message", { hasText: "hello world" }),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
});

test("multiple draft create-delete cycles", async ({ page }) => {
  await enterSession(page);

  const input = page.locator(".input-textarea:visible").first();
  await input.click();

  // Cycle 1: type → draft created
  const before1 = await snapshotTids(page);
  await input.fill("first draft");
  const tid1 = await waitForNewTid(page, before1);

  // Clear → draft deleted
  await input.fill("");
  await expect(
    page.locator(`.sidebar-item[data-tid="${tid1}"]`),
  ).not.toBeAttached();

  // Cycle 2: type new text → new draft created (different tid)
  const before2 = await snapshotTids(page);
  await input.fill("second draft");
  const tid2 = await waitForNewTid(page, before2);

  // The two drafts should have different task IDs
  expect(tid2).not.toBe(tid1);

  // Clean up: delete the second draft so it doesn't leak into other tests
  // sharing this worker.
  await input.fill("");
  await expect(
    page.locator(`.sidebar-item[data-tid="${tid2}"]`),
  ).not.toBeAttached();
});

test("fast type and send before task_created", async ({ page, agentType }) => {
  type ContentBlock = { type: string; text?: string };
  const sends: Array<{
    type: string;
    correlation_id?: string;
    content?: ContentBlock[];
  }> = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname === "/ws") {
      socket.on("framesent", ({ payload }) =>
        sends.push(JSON.parse(payload.toString())),
      );
    }
  });
  await enterSession(page);

  const before = await snapshotTids(page);

  const input = page.locator(".input-textarea:visible").first();
  await input.click();

  const clockStart = new Date();
  await page.clock.install({ time: clockStart });
  await page.clock.pauseAt(new Date(clockStart.getTime() + 60_000));
  // Keep the draft-creation timer pending until this first send.
  await input.fill('Please reply with "fast-send-test"');
  await input.press("Enter");
  await page.clock.resume();
  await expect(page).toHaveURL(/\/task\/\d+/, { timeout: 15_000 });
  await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
  await expect(input).toHaveValue("");
  await expect(
    page.locator(".message.user-message:visible", {
      hasText: "fast-send-test",
    }),
  ).toHaveCount(1);

  // Assert agent response arrives (the atomic create+send path handled it)
  await expect(assistantText(page, "fast-send-test")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const atomic = sends.find(
    (frame) =>
      frame.type === "create_task" &&
      frame.content?.some(
        (block) =>
          block.type === "text" && block.text?.includes("fast-send-test"),
      ),
  );
  expect(atomic?.correlation_id).toBeTruthy();
  if (agentType === "claude") {
    await expect
      .poll(
        () => {
          const rows: Array<{
            type: string;
            uuid?: string;
            message?: { content: string | ContentBlock[] };
          }> = readHistoryFile(historyPathForTask(currentTaskTid(page)))
            .split("\n")
            .filter(Boolean)
            .map((line) => JSON.parse(line));
          return rows.find(({ type, message }) => {
            if (type !== "user" || !message) return false;
            const { content } = message;
            return typeof content === "string"
              ? content.includes("fast-send-test")
              : content.some(
                  (block) =>
                    block.type === "text" &&
                    block.text?.includes("fast-send-test"),
                );
          })?.uuid;
        },
        { timeout: responseTimeout(agentType) },
      )
      .toBe(atomic?.correlation_id);
  }

  // Assert no zombie draft tasks remain — any new sidebar items should not
  // have .draft-label (the sent task becomes active, not a lingering draft).
  const current = await snapshotTids(page);
  const newTids = [...current].filter((tid) => !before.has(tid));
  for (const tid of newTids) {
    await expect(
      page.locator(`.sidebar-item[data-tid="${tid}"] .draft-label`),
    ).not.toBeAttached();
  }
});

test("draft task visible to second client", async ({ page, browser }) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  // Client 1: type text (creates draft)
  const input1 = page.locator(".input-textarea:visible").first();
  await input1.click();
  await input1.fill("visible to others");

  // Wait for new draft to appear in client 1's sidebar
  const draftTid = await waitForNewTid(page, before);

  // Open second page (client 2)
  const context2 = await browser.newContext();
  const page2 = await context2.newPage();
  await page2.goto(page.url());

  // Client 2 should see the same draft item
  await expect(
    page2.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).toBeAttached();

  // Client 1: clear text (deletes draft)
  await input1.fill("");

  // Client 2's draft item should disappear
  await expect(
    page2.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();

  await context2.close();
});

test("new task opens a blank composition after local promotion", async ({
  page,
}) => {
  const deletedTasks: number[] = [];
  page.on("websocket", (ws) => {
    ws.on("framesent", (frame) => {
      try {
        const message = JSON.parse(frame.payload.toString()) as {
          type?: string;
          tid?: number;
        };
        if (message.type === "delete_task" && typeof message.tid === "number")
          deletedTasks.push(message.tid);
      } catch {
        // The application WebSocket transports JSON, but leave unrelated frames alone.
      }
    });
  });

  await enterSession(page);

  const before = await snapshotTids(page);

  // Create and persist draft A.
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("draft navigation test");

  // The sidebar's concrete task id confirms the empty draft was persisted.
  const draftTid = await waitForNewTid(page, before);
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}(?:/|$)`));
  await page.locator(".sidebar-new-task").click();

  const projectInput = page.locator(".input-textarea:visible");
  await expect(projectInput).toBeEnabled();
  await expect(projectInput).toHaveValue("");
  await projectInput.fill("");
  await page.locator(`.sidebar-item[data-tid="${draftTid}"]`).click();
  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}(?:/|$)`));
  await expect(projectInput).toHaveValue("draft navigation test");
  expect(deletedTasks).toEqual([]);
});

test("new task is blank after leaving a directly opened persisted draft", async ({
  page,
  browser,
  baseURL,
}) => {
  const deletedTasks: number[] = [];
  page.on("websocket", (ws) => {
    ws.on("framesent", (frame) => {
      try {
        const message = JSON.parse(frame.payload.toString()) as {
          type?: string;
          tid?: number;
        };
        if (message.type === "delete_task" && typeof message.tid === "number")
          deletedTasks.push(message.tid);
      } catch {
        // The application WebSocket transports JSON, but leave unrelated frames alone.
      }
    });
  });

  const seedContext = await browser.newContext({ baseURL });
  const seedPage = await seedContext.newPage();
  const persistedText = "persisted draft must not become a new task";
  let draftTid: string;
  try {
    await enterSession(seedPage);
    const before = await snapshotTids(seedPage);
    await seedPage.locator(".input-textarea:visible").fill(persistedText);
    draftTid = await waitForNewTid(seedPage, before);
    // Read the body after reload to verify persistence.
    await seedPage.reload();
    await seedPage.locator(`.sidebar-item[data-tid="${draftTid}"]`).click();
    await expect(seedPage.locator(".input-textarea:visible")).toHaveValue(
      persistedText,
    );
  } finally {
    await seedContext.close();
  }

  await enterSession(page);
  const projectUrl = page.url();
  const input = page.locator(".input-textarea:visible");
  await expect(input).toHaveCount(1);
  await expect(input).toHaveValue("");

  const persistedDraft = page.locator(`.sidebar-item[data-tid="${draftTid}"]`);
  await expect(persistedDraft).toHaveCount(1);
  await persistedDraft.click();
  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}(?:/|$)`));
  await expect(input).toHaveValue(persistedText);

  await page.locator(".sidebar-new-task").click();
  await expect(page).toHaveURL(projectUrl);
  await expect(input).toBeEnabled();
  await expect(input).toHaveValue("");

  await input.fill("");
  await persistedDraft.click();
  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}(?:/|$)`));
  await expect(input).toHaveValue(persistedText);
  expect(deletedTasks).toEqual([]);
});

test("draft persists across page reload", async ({ page }) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("reload test draft");

  // Wait for draft to appear in sidebar and debounce to save
  const draftTid = await waitForNewTid(page, before);
  await page.waitForTimeout(1000); // wait for debounce

  // Reload the page
  await page.reload();

  // Assert that specific draft task appears in the sidebar after reload
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).toBeAttached();

  // Click it to navigate to the draft task
  await page.locator(`.sidebar-item[data-tid="${draftTid}"]`).click();
  const restoredInput = page.locator(".input-textarea:visible").first();
  await expect(restoredInput).toBeVisible();
  await expect(restoredInput).toHaveValue("reload test draft");
});

test("draft sidebar title survives page reload", async ({ page }) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("my important draft title");

  // Wait for draft to appear in sidebar
  const draftTid = await waitForNewTid(page, before);

  // Verify sidebar shows draft text as title (before reload)
  const sidebarLabel = page.locator(
    `.sidebar-item[data-tid="${draftTid}"] .sidebar-label`,
  );
  await expect(sidebarLabel).toHaveText("my important draft title");

  // Wait for debounce to persist draft to backend
  await page.waitForTimeout(1000);

  // Navigate Home so InputBox for this task is NOT mounted after reload.
  await page.locator(".sidebar-back-btn:visible").click();
  await expect(page).toHaveURL(/\/$/);

  // Reload the page
  await page.reload();

  // Home intentionally renders its own task links. Re-enter the hydrated task
  // route before asserting the project sidebar's persisted-draft title.
  await expect(page.locator(`a[href$="/task/${draftTid}"]`)).toBeAttached();
  await page.locator(`a[href$="/task/${draftTid}"]`).click();

  // Sidebar title should still show the draft text, not "Task NNN"
  const reloadedLabel = page.locator(
    `.sidebar-item[data-tid="${draftTid}"] .sidebar-label`,
  );
  await expect(reloadedLabel).toHaveText("my important draft title");
});

test("draft deletable after page reload", async ({ page }) => {
  await enterSession(page);

  const before = await snapshotTids(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  await input.fill("delete after reload");

  // Wait for draft to appear in sidebar and debounce to save
  const draftTid = await waitForNewTid(page, before);
  await page.waitForTimeout(1000); // wait for debounce

  // Reload the page
  await page.reload();

  // Wait for the draft task to reappear in sidebar after reload
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).toBeAttached();

  // Click the draft task in the sidebar to navigate to it
  await page.locator(`.sidebar-item[data-tid="${draftTid}"]`).click();
  const restoredInput = page.locator(".input-textarea:visible").first();
  await expect(restoredInput).toBeVisible();
  await expect(restoredInput).toHaveValue("delete after reload");

  // The restored numeric route must expose the controlled editor.
  await expect(page.locator(".welcome-prompt .task-type-picker")).toBeVisible();

  // Clear the text — this should trigger draft deletion
  await restoredInput.fill("");

  // Assert that the draft task is deleted from the sidebar
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();
});
