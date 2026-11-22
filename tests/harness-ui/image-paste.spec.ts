import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
} from "./fixtures";

import { pasteImage, TINY_PNG_BASE64 } from "./image-paste-helpers";

test.describe("image paste", () => {
  // Claude only: the test drives the Claude-native image round trip
  // originally covered by this fixture (22ec1261).
  test("paste image into input, send, and verify round-trip", { tag: "@claude-only" }, async ({
    page,
    agentType,
  }) => {

    await enterSession(page);

    const input = page.locator(".input-textarea:visible").first();
    await expect(input).toBeEnabled();

    // Step 1: Simulate pasting an image
    await input.focus();
    await pasteImage(page, TINY_PNG_BASE64);

    // Step 2: Verify image preview appears
    await expect(page.locator(".image-preview img")).toBeVisible();

    // Step 3: Type text and send
    await input.fill("describe this image");
    await page.locator(".btn-send:visible").first().click();

    // Step 4: Verify image appears in the user message in chat history
    await expect(page.locator(".message.user-message .user-image")).toBeVisible(
      { timeout: responseTimeout(agentType) },
    );

    // Step 5: Verify user message text is also present
    await expect(
      page.locator(".message.user-message .user-text"),
    ).toContainText("describe this image");

    // Step 6: Verify mock API recognized the image and responded
    await expect(assistantText(page, "image received")).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    // Step 7: Verify image preview was cleared from input area after send
    await expect(page.locator(".image-preview img")).not.toBeVisible();
  });
});
