import { test, expect } from "./fixtures";

test("build artifact sanity: hashed asset references", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {
  const response = await page.goto("/");
  const html = await response!.text();

  expect(html).toMatch(/\/assets\/index-[A-Za-z0-9_-]+\.js/);
  expect(html).toMatch(/\/assets\/index-[A-Za-z0-9_-]+\.css/);
  expect(html).not.toContain("/src/main.tsx");
});
