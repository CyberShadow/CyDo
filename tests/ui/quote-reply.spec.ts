import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  assistantText,
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

test(
  "quote-reply preserves the assistant's original Markdown",
  async ({ page, agentType }) => {
    const markdown = [
      "Deployment Notes\n================",
      "Use __strong__ wording and *emphasis*.",
      "3) Build package\n   + Run tests\n8) Publish package",
      "~~~ts info\nconst ready = true;\n~~~",
      "See [1](/task/1) and escape \\*literal\\*.",
    ].join("\n\n");

    await enterSession(page);
    await sendMessage(page, `reply with "${markdown}"`);

    const reply = page
      .locator(".message-list .assistant-message .markdown")
      .filter({
        hasText: "Deployment Notes",
      });
    await expect(
      reply.getByText("and escape *literal*.", { exact: false }),
    ).toBeVisible({ timeout: responseTimeout(agentType) });
    await expect(reply.getByTestId("markdown-task-reference")).toBeVisible();
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
      timeout: responseTimeout(agentType),
    });

    await reply.evaluate((element) => {
      // Sending leaves focus in the composer, where "r" is ordinary typing.
      (document.activeElement as HTMLElement).blur();
      const selection = window.getSelection()!;
      const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
      const first = walker.nextNode() as Text;
      let last = first;
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        last = node as Text;
      }
      const range = document.createRange();
      range.setStart(first, 0);
      range.setEnd(last, last.length);
      selection.removeAllRanges();
      selection.addRange(range);
    });
    await page.keyboard.press("r");

    await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
      "> " + markdown.replace(/\n/g, "\n> ") + "\n\n",
    );
  },
);

test("quote-reply preserves diff lines from a commit link in a list item", async ({
  page,
  backend,
  agentType,
}) => {
  const git = (...args: string[]) =>
    execFileSync("git", args, { cwd: backend.wsDir, encoding: "utf8" }).trim();
  const path = "quote.txt";
  const writeVersion = (changedLine: string) => {
    writeFileSync(join(backend.wsDir, path), `before\n${changedLine}\nafter\n`);
    git("add", "--", path);
  };
  writeVersion("old *value*");
  git("commit", "-qm", "Add quote sample");
  writeVersion("new _value_");
  git("commit", "-qm", "Edit quote sample");
  const hash = git("rev-parse", "HEAD");

  await enterSession(page);
  await sendMessage(page, `reply with "- [edit](x-git-object:${hash})"`);

  const reply = assistantText(page, "edit");
  await reply.locator("li .git-commit-chip .task-link-title").click();
  const item = reply.locator("li").filter({
    has: page.locator(".git-commit-card"),
  });
  await item
    .getByRole("button", { name: `Expand ${path}`, exact: true })
    .click();
  const diff = item.locator(".git-commit-card .diff-view");
  await expect(diff.locator(".diff-added .diff-code")).toHaveText(
    "new _value_",
  );
  await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
    timeout: responseTimeout(agentType),
  });

  await diff.evaluate((element) => {
    (document.activeElement as HTMLElement).blur();
    const first = element.querySelector(
      ".diff-context .diff-code",
    )!.previousSibling!;
    const addedCode = element.querySelector(".diff-added .diff-code")!;
    const range = document.createRange();
    range.setStart(first, 0);
    range.setEnd(addedCode, addedCode.childNodes.length);
    const selection = window.getSelection()!;
    selection.removeAllRanges();
    selection.addRange(range);
  });
  await page.keyboard.press("r");

  await expect(page.locator(".input-textarea:visible").first()).toHaveValue(
    `In ${path}:1-2 from commit ${hash.slice(0, 7)}:\n>   before\n> - old *value*\n> + new _value_\n\n`,
  );
});
