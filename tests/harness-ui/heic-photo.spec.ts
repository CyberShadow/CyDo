import { readFileSync } from "node:fs";
import { join } from "node:path";
import {
  test,
  expect,
  enterSession,
  responseTimeout,
  assistantText,
  sendMessage,
} from "./fixtures";

// Claude and Pi use the Anthropic image payload and replay attached images.
test(
  "send a picked HEIC photo as JPEG and restore it after reload",
  { tag: ["@claude-only", "@pi-only"] },
  async ({ page, agentType }) => {
    await enterSession(page);
    await expect(
      page.locator(".input-box:visible .input-file"),
    ).toHaveAttribute("accept", /\.heic/);

    const chooser = page.waitForEvent("filechooser");
    await page.getByRole("button", { name: "Attach images" }).click();
    await (await chooser).element().setInputFiles({
      name: "IMG_0001.HEIC",
      mimeType: "",
      buffer: readFileSync(join(__dirname, "..", "data", "colors.heic")),
    });

    const preview = page.locator(".input-box:visible .image-preview img");
    await expect(preview).toHaveAttribute("src", /^\/_\/api\/draft-image\?/);
    const uploaded = await page.request.get(
      (await preview.getAttribute("src"))!,
    );
    expect(uploaded.ok()).toBe(true);
    expect(uploaded.headers()["content-type"]).toBe("image/jpeg");
    expect((await uploaded.body()).subarray(0, 3).toString("hex")).toBe(
      "ffd8ff",
    );

    const prompt = "describe this photo";
    await sendMessage(page, prompt);
    await expect(
      assistantText(page, "image received: image/jpeg ffd8ff"),
    ).toBeVisible({ timeout: responseTimeout(agentType) });

    await page.reload();
    await expect(
      page
        .locator(".message.user-message")
        .filter({ hasText: prompt })
        .locator("img.user-image"),
    ).toBeVisible({ timeout: responseTimeout(agentType) });
  },
);
