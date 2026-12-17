import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
  sendMessage,
} from "./fixtures";
import { pasteImage, TINY_PNG_BASE64 } from "./image-paste-helpers";

test.describe("image paste", () => {
  // Claude and Pi receive the image acknowledgment from the Anthropic mock.
  test(
    "paste image into input, send, and verify round-trip",
    { tag: ["@claude-only", "@pi-only"] },
    async ({ page, agentType }) => {
      await enterSession(page);

      const input = page.locator(".input-textarea:visible").first();
      await expect(input).toBeEnabled();

      await input.focus();
      await pasteImage(page, TINY_PNG_BASE64);

      const preview = page.locator(".input-box:visible .image-preview img");
      await expect(preview).toHaveAttribute("src", /^\/_\/api\/draft-image\?/);
      await sendMessage(page, "describe this image");

      await expect(
        page.locator(".message.user-message .user-image"),
      ).toBeVisible({ timeout: responseTimeout(agentType) });

      await expect(
        page.locator(".message.user-message .user-text"),
      ).toContainText("describe this image");

      await expect(assistantText(page, "image received")).toBeVisible({
        timeout: responseTimeout(agentType),
      });

      await expect(preview).not.toBeVisible();
    },
  );

  // Claude and Pi can accept the image before the test removes it.
  test(
    "remove image from preview before sending",
    { tag: ["@claude-only", "@pi-only"] },
    async ({ page, agentType }) => {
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
    },
  );
});
