import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
} from "./fixtures";
import type { Page } from "./fixtures";

async function disableFocusForAttentionChecks(page: Page) {
  // Keep this false across navigations; otherwise auto-dismiss can clear
  // attention before assertions run.
  await page.addInitScript(() => {
    Document.prototype.hasFocus = () => false;
  });
  await page.evaluate(() => {
    document.hasFocus = () => false;
  });
}

test("tab title shows attention count scoped to current project", async ({
  page,
  agentType,
}) => {

  // Enter session 1. Override hasFocus to prevent auto-dismiss from racing
  // with navigation (auto-dismiss gates on document.hasFocus()).
  await enterSession(page);
  await disableFocusForAttentionChecks(page);
  await sendMessage(page, "call askuserquestion Do you agree?");
  await page.goto("/local/cydo-test-workspace");

  // The tab title should show "(1)" because session 1 (same project) needs
  // attention. This exercises the bug fix: the counter now uses the resolved
  // project path rather than the raw project name string.
  await expect(page).toHaveTitle(/^\(1\) /, {
    timeout: responseTimeout(agentType),
  });
});
