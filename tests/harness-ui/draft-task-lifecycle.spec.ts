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
