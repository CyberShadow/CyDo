import { execFileSync } from "node:child_process";
import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
} from "./fixtures";

test(
  "Markdown commit links expand to a commit card and file diff",
  async ({ page, backend }) => {
    // The e2e workspace starts with an "init" commit adding README.md.
    const hash = execFileSync("git", ["rev-parse", "HEAD"], {
      cwd: backend.wsDir,
      encoding: "utf8",
    }).trim();
    const abbrev = hash.slice(0, 7);

    await enterSession(page);
    const description = "initial workspace snapshot";
    const authored = "initial `workspace` snapshot";
    await sendMessage(page, `reply with "[${authored}](x-git-object:${hash})"`);

    const reply = assistantText(page, description);
    const reference = reply.locator(".git-commit-chip");
    const chip = reference.locator(".task-link-title");
    await expect(chip).toBeVisible();
    await expect(chip.locator("code", { hasText: "workspace" })).toHaveCSS(
      "font-size",
      "13px",
    );
    await expect(chip).toHaveText(`${abbrev} ${description}`);
    await expect(reference).toHaveAttribute("title", `${hash} · init\n${description}`);

    const card = reply.locator(".git-commit-card");
    await expect(card).toHaveCount(0);
    await chip.click();
    await expect(card.getByText("init", { exact: true })).toBeVisible();
    const commitHash = card.locator(".git-commit-metadata .git-commit-hash").first();
    await expect(commitHash).toHaveText(abbrev);
    await expect(commitHash).toHaveAttribute("title", hash);

    const files = card.locator(".git-commit-files");
    const file = files.locator(".expandable-row").filter({
      has: page.getByText("README.md", { exact: true }),
    });
    await expect(file.getByText("README.md", { exact: true })).toBeVisible();
    const diffLine = file.locator(".diff-added");
    await expect(diffLine).toHaveCount(0);
    await file
      .getByRole("button", { name: "Expand README.md", exact: true })
      .click();
    await expect(diffLine).toBeVisible();
    await expect(diffLine).toContainText("test");
  },
);
