import type { WsMessage } from "../../web/src/protocol";
import {
  composeTask,
  test,
  expect,
  enterSession,
  openDraftObserver,
  responseTimeout,
  assistantText,
} from "./fixtures";

test("task created on first keystroke, deleted on blanking", async ({
  page,
}) => {
  await enterSession(page);

  const observer = await openDraftObserver(page);
  // Type a character to trigger draft task creation
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () => input.fill("x"));

  // Assert the new sidebar item has draft styling
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

  await observer.waitFor(draftTid, "x");

  // Clear the text to trigger draft deletion
  await input.fill("");

  // Wait for that specific sidebar item to disappear
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();
});

test("draft task becomes active on send", async ({ page, agentType }) => {
  await enterSession(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () =>
    input.fill('Please reply with "draft-active-test"'),
  );

  // Send the message
  await page.locator(".btn-send:visible").first().click();

  await expect(page).toHaveURL(new RegExp(`/task/${draftTid}$`));
  await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
  await expect(input).toHaveValue("");

  await expect(
    page.locator(".user-message:visible", { hasText: "draft-active-test" }),
  ).toHaveCount(1);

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

  const input = page.locator(".input-textarea:visible").first();
  await input.click();

  const initialInput = await input.elementHandle();
  // Trigger draft creation with the first keystroke, then wait for the
  // promotion boundary to settle before continuing to type through it.
  const draftTid = await composeTask(page, () => input.press("h"));
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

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
  const tid1 = await composeTask(page, () => input.fill("first draft"));

  // Clear → draft deleted
  await input.fill("");
  await expect(
    page.locator(`.sidebar-item[data-tid="${tid1}"]`),
  ).not.toBeAttached();

  // Cycle 2: type new text → new draft created (different tid)
  const tid2 = await composeTask(page, () => input.fill("second draft"));

  // The two drafts should have different task IDs
  expect(tid2).not.toBe(tid1);

  // Clean up: delete the second draft so it doesn't leak into other tests
  // sharing this worker.
  await input.fill("");
  await expect(
    page.locator(`.sidebar-item[data-tid="${tid2}"]`),
  ).not.toBeAttached();
});

test("draft task visible to second client", async ({ page, browser }) => {
  await enterSession(page);

  // Client 1: type text (creates draft)
  const input1 = page.locator(".input-textarea:visible").first();
  await input1.click();
  const draftTid = await composeTask(page, () =>
    input1.fill("visible to others"),
  );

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
        const message = JSON.parse(frame.payload.toString()) as Partial<Pick<WsMessage, "type" | "tid">>;
        if (message.type === "delete_task" && typeof message.tid === "number")
          deletedTasks.push(message.tid);
      } catch {
        // The application WebSocket transports JSON, but leave unrelated frames alone.
      }
    });
  });

  await enterSession(page);

  // Create and persist draft A.
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () =>
    input.fill("draft navigation test"),
  );
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"] .draft-label`),
  ).toBeVisible();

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
        const message = JSON.parse(frame.payload.toString()) as Partial<Pick<WsMessage, "type" | "tid">>;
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
  let draftTid: number;
  try {
    await enterSession(seedPage);
    draftTid = await composeTask(seedPage, () =>
      seedPage.locator(".input-textarea:visible").fill(persistedText),
    );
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

test("draft sidebar title survives page reload", async ({ page }) => {
  await enterSession(page);

  const draft = "my important draft title";
  const observer = await openDraftObserver(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () => input.fill(draft));

  // Verify sidebar shows draft text as title (before reload)
  const sidebarLabel = page.locator(
    `.sidebar-item[data-tid="${draftTid}"] .sidebar-label`,
  );
  await expect(sidebarLabel).toHaveText(draft);

  await observer.waitFor(draftTid, draft);
  await observer.peer.close();

  // Navigate Home so InputBox for this task is NOT mounted after reload.
  await page.locator(".sidebar-back-btn:visible").click();
  await expect(page).toHaveURL(/\/$/);

  // Reload the page
  await page.reload();

  // Home intentionally renders its own task links. Re-enter the hydrated task
  // route before asserting the project sidebar's persisted-draft title.
  await expect(page.locator(`.welcome-page a[href$="/task/${draftTid}"]`)).toBeAttached();
  await page.locator(`.welcome-page a[href$="/task/${draftTid}"]`).click();

  // Sidebar title should still show the draft text, not "Task NNN"
  const reloadedLabel = page.locator(
    `.sidebar-item[data-tid="${draftTid}"] .sidebar-label`,
  );
  await expect(reloadedLabel).toHaveText(draft);
});

test("draft deletable after page reload", async ({ page }) => {
  await enterSession(page);

  const draft = "delete after reload";
  const observer = await openDraftObserver(page);

  // Type text to create draft task
  const input = page.locator(".input-textarea:visible").first();
  await input.click();
  const draftTid = await composeTask(page, () => input.fill(draft));
  await observer.waitFor(draftTid, draft);
  await observer.peer.close();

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
  await expect(restoredInput).toHaveValue(draft);

  // The restored numeric route must expose the controlled editor.
  await expect(page.locator(".welcome-prompt .task-type-picker")).toBeVisible();

  // Clear the text — this should trigger draft deletion
  await restoredInput.fill("");

  // Assert that the draft task is deleted from the sidebar
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).not.toBeAttached();
});
