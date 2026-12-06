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
  // Claude only: the test drives the Claude-native image round trip
  // originally covered by this fixture (22ec1261).
  test(
    "paste image into input, send, and verify round-trip",
    { tag: "@claude-only" },
    async ({ page, agentType }) => {
      await enterSession(page);

      const input = page.locator(".input-textarea:visible").first();
      await expect(input).toBeEnabled();

      await input.focus();
      await pasteImage(page, TINY_PNG_BASE64);

      const preview = page.locator(".input-box:visible .image-preview img");
      await expect(preview).toHaveAttribute("src", /^\/api\/draft-image\?/);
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
});
