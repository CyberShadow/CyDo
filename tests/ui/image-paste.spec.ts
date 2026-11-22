import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
} from "./fixtures";

import { pasteImage, TINY_PNG_BASE64 } from "../harness-ui/image-paste-helpers";

test.describe("image paste", () => {
  test("remove image from preview before sending", async ({
    page,
    agentType,
  }) => {

    await enterSession(page);

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();

    // Paste an image
    await input.focus();
    await pasteImage(page, TINY_PNG_BASE64);

    // Verify preview appears
    await expect(page.locator(".image-preview img")).toBeVisible();

    // Click remove button
    await page.locator(".image-preview-remove").click();

    // Verify preview is gone
    await expect(page.locator(".image-preview img")).not.toBeVisible();

    // Send text-only message to confirm normal flow still works
    await input.fill('reply with "text only works"');
    await page.locator(".btn-send:visible").first().click();

    await expect(assistantText(page, "text only works")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
  });
});
