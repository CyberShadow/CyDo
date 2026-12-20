import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

const reply =
  "Want me to <suggestion>run the tests</suggestion> or <suggestion>commit `main.d`</suggestion>?";
const prompt = `reply with "${reply}"`;

test("inline suggestion chips send on click and fill the draft on drop", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, prompt);

  const paragraph = assistantText(page, "Want me to").locator("p");
  const chips = paragraph.getByRole("button");
  await expect(chips).toHaveCount(2, { timeout: responseTimeout(agentType) });
  await expect(paragraph).toHaveText("Want me to run the tests or commit main.d?");

  const run = paragraph.getByRole("button", {
    name: "run the tests",
    exact: true,
  });
  const commit = paragraph.getByRole("button", {
    name: "commit main.d",
    exact: true,
  });
  await expect(run).toBeEnabled({ timeout: responseTimeout(agentType) });
  await expect(commit.locator("code")).toHaveText("main.d");
  await run.click();

  const userMessages = page.locator(".message-list .user-message");
  await expect(
    userMessages.getByText("run the tests", { exact: true }),
  ).toBeVisible();
  await expect(assistantText(page, /^run the tests$/)).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect(commit).toBeEnabled({ timeout: responseTimeout(agentType) });

  const messageCount = await userMessages.count();
  const input = page.locator(".input-textarea:visible");
  await commit.dragTo(input);
  await expect(input).toHaveValue("commit `main.d`");
  await expect(userMessages).toHaveCount(messageCount);
});

test("partially selected suggestion chip copies and quotes as Markdown", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  await sendMessage(page, prompt);

  const paragraph = assistantText(page, "Want me to").locator("p");
  const commit = paragraph.getByRole("button", {
    name: "commit main.d",
    exact: true,
  });
  await expect(commit).toBeEnabled({ timeout: responseTimeout(agentType) });
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"], {
    origin: new URL(page.url()).origin,
  });
  await commit.evaluate((element) => {
    (document.activeElement as HTMLElement).blur();
    const label = element.querySelector(".local-file-link-label")!;
    const start = label.firstChild as Text;
    const end = element.nextSibling as Text;
    const range = document.createRange();
    range.setStart(start, 2);
    range.setEnd(end, end.length);
    const selection = window.getSelection()!;
    selection.removeAllRanges();
    selection.addRange(range);
  });

  await page.keyboard.press("c");
  await expect(
    page.getByText("Copied as Markdown", { exact: true }),
  ).toBeVisible();
  await expect
    .poll(() => page.evaluate(() => navigator.clipboard.readText()))
    .toBe("mmit `main.d`?");

  await page.keyboard.press("r");
  await expect(page.locator(".input-textarea:visible")).toHaveValue(
    "> mmit `main.d`?\n\n",
  );
});
