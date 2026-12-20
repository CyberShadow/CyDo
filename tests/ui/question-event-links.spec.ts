import { readFileSync } from "node:fs";
import { withTestAgentEnvironment } from "../lib/config";
import {
  activeTid,
  createTopLevelTask,
  currentMessageList,
  openTask,
} from "../harness-ui/ask-answer-helpers";
import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
  type Page,
} from "./fixtures";

test.use({
  cydoConfig: async ({}, use) => {
    const original = readFileSync(
      "/tmp/playwright-home/.config/cydo/config.yaml",
      "utf8",
    );
    const sharedPrefix = withTestAgentEnvironment("").trimEnd() + "\n";
    expect(original.startsWith(sharedPrefix)).toBe(true);
    await use(`${original.slice(sharedPrefix.length).trimEnd()}
ui:
  history:
    initial_events: 8
`);
  },
});

const question = "Which route should I take?";
const delivery = (page: Page) =>
  currentMessageList(page).locator(".system-user-message", {
    hasText: question,
  });

async function reply(page: Page, marker: string, text = marker) {
  await sendMessage(page, `reply with "${text}"`);
  await expect(assistantText(page, marker)).toBeVisible();
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
}

const tallReply = (marker: string) =>
  marker + "\n\n" + "Extra paragraph.\n\n".repeat(80) + "End.";

async function startQuestion(page: Page) {
  await enterSession(page);
  await reply(page, "question-link-asker-ready");
  const asker = await activeTid(page);
  const answerer = await createTopLevelTask(page);
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
  await openTask(page, asker);
  await reply(
    page,
    "question-link-asker-tail",
    tallReply("question-link-asker-tail"),
  );
  await sendMessage(page, `call ask ${answerer} ${question}`);
  await openTask(page, answerer);
  await expect(delivery(page)).toBeVisible();
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
  await openTask(page, asker);
  const chip = currentMessageList(page).getByTestId("cydo-call-target-open");
  await expect(chip).toHaveAttribute(
    "href",
    new RegExp(`/task/${answerer}\\?qid=\\d+&event=question_received$`),
  );
  return { asker, answerer, chip };
}

test("Ask and question source chips scroll to each other", async ({ page }) => {
  await page.setViewportSize({ width: 1400, height: 720 });
  const { asker, answerer, chip } = await startQuestion(page);
  await openTask(page, answerer);
  await expect(delivery(page)).toBeVisible();
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
  await reply(page, "question-link-tail", tallReply("question-link-tail"));
  await currentMessageList(page).evaluate((list) => {
    list.scrollTop = 0;
  });
  await expect(delivery(page)).not.toBeInViewport();

  await openTask(page, asker);
  await expect(chip).toBeInViewport();
  await chip.click();
  await expect(delivery(page)).toBeInViewport();
  await expect(page).toHaveURL(new RegExp(`/task/${answerer}$`));

  await openTask(page, asker);
  const id = await chip.evaluate(
    (element) => element.closest(".message-wrapper")!.id,
  );
  const row = currentMessageList(page).locator(`[id="${id}"]`);
  await row.getByTitle("View source").press("Enter");
  await expect(row).toHaveClass(/show-source/);
  await currentMessageList(page).evaluate((list) => {
    list.scrollTop = -list.scrollHeight;
  });
  await expect(row).not.toBeInViewport();
  await openTask(page, answerer);
  await delivery(page).getByTestId("system-message-task-link").click();
  await expect(page).toHaveURL(new RegExp(`/task/${asker}$`));
  await expect(row).toHaveClass(/show-source/);
  await expect(row).toBeInViewport();
});

test("an Ask chip reveals its target in the unloaded history prefix", async ({
  page,
  context,
}) => {
  await page.setViewportSize({ width: 1400, height: 720 });
  const { asker, answerer, chip } = await startQuestion(page);
  await openTask(page, answerer);
  await expect(delivery(page)).toBeVisible();
  await expect(page.locator(".banner-processing:visible")).toHaveCount(0);
  for (let turn = 1; turn <= 3; turn++)
    await reply(page, `question-prefix-tail-${turn}`);

  const targetUrl = new URL(page.url());
  const cold = await context.newPage();
  await cold.goto(targetUrl.toString());
  await expect(
    currentMessageList(cold).getByTestId("history-load-more"),
  ).toBeEnabled();
  await expect(delivery(cold)).toHaveCount(0);
  await cold.close();

  await openTask(page, asker);
  const opened = context.waitForEvent("page");
  await chip.click({ modifiers: ["Control"] });
  const target = await opened;
  await expect(delivery(target)).toBeInViewport();
  await expect(target).toHaveURL(new RegExp(`/task/${answerer}$`));
});
