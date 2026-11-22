import { test, expect } from "./fixtures";

test("page loads and shows CyDo branding", async ({ page, agentType }) => {
  await page.goto("/");
  await expect(page.locator(".welcome-page-header .logo-banner")).toBeVisible();
});

test(
  "welcome filter value survives back navigation after Enter opens a project",
  async ({ page }) => {
    await page.goto("/");

    const filterInput = page.locator(".welcome-filter-input");
    await expect(filterInput).toBeVisible();

    await filterInput.fill("cydo-test-workspace");
    await filterInput.press("Enter");

    await expect(page).toHaveURL(/\/local\/cydo-test-workspace$/);
    await expect(
      page.locator(".sidebar-title", { hasText: "cydo-test-workspace" }),
    ).toBeVisible();

    await page.goBack();

    await expect(filterInput).toBeVisible();
    await expect(filterInput).toHaveValue("cydo-test-workspace");
  },
);
