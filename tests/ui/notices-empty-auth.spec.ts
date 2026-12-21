import { test, expect, expectNativeIcons } from "./fixtures";

test.use({ auth: { mode: "password", password: "test-pass" } });

test("auth-enabled startup handles empty notices list", async ({
  page,
}) => {
  await page.goto("/");
  await page.getByLabel("Password").fill("test-pass");
  await page.getByRole("button", { name: "Log in" }).click();
  await expect(page.getByRole("link", { name: "New task" }).first()).toBeVisible();
  await expectNativeIcons(page.locator(".welcome-page"));
});
