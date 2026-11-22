import {
  enterSession,
  expect,
  responseTimeout,
  sendMessage,
  test,
} from "./fixtures";

// Default-agent coverage in the legacy master matrix.
test(
  "quote-reply preserves the assistant's original Markdown",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    test.skip(agentType !== "claude", "Exercises quote-reply with Claude");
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
