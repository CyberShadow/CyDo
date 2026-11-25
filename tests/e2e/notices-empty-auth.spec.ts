import { test, expect } from "./fixtures";

test.use({ auth: { mode: "password", password: "test-pass" } });

test("auth-enabled startup handles empty notices list", { tag: "@claude-only" }, async ({
  page,
}) => {
  await page.goto("/");
  await page.getByLabel("Password").fill("test-pass");
  await page.getByRole("button", { name: "Log in" }).click();
  await expect(page.locator('button[title="New task"]').first()).toBeVisible();
});
