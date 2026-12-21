import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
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
    const git = (...args: string[]) =>
      execFileSync("git", args, { cwd: backend.wsDir, encoding: "utf8" }).trim();
    const hash = git("rev-parse", "HEAD");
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
    await reference.scrollIntoViewIfNeeded();
    await expect(reference).toHaveAttribute("title", `${hash} · init\n${description}`);

    const cardBodySelector = ".git-commit-expansion > .local-file-expansion-body";
    const cardBody = reply.locator(cardBodySelector);
    const card = reply.locator(".git-commit-card");
    await expect(card).toHaveCount(0);
    await chip.click();
    await cardBody.scrollIntoViewIfNeeded();
    await expect(card.getByText("init", { exact: true })).toBeVisible();
    const caption = reply.locator(
      ".git-commit-expansion > figcaption.local-file-expansion-caption",
    );
    const commitHash = caption.locator(".tool-path-wrap > code.git-commit-hash");
    await expect(commitHash).toHaveText(hash);
    await expect(
      caption.locator('.tool-path-wrap > button[title="Copy to clipboard"]'),
    ).toBeVisible();
    const metadata = card.locator(".git-commit-metadata");
    await expect(metadata).not.toContainText(abbrev);
    await expect(metadata.locator(".btn-copy")).toHaveCount(0);

    const files = card.locator(".git-commit-files");
    const file = files.locator(".expandable-card").filter({
      has: page.getByText("README.md", { exact: true }),
    });
    await expect(file.getByText("README.md", { exact: true })).toBeVisible();
    const diffLine = file.locator(".diff-added");
    await expect(diffLine).toHaveCount(0);
    await file
      .getByRole("button", { name: "Expand README.md", exact: true })
      .click();
    await file.locator(".expandable-card-body").scrollIntoViewIfNeeded();
    await expect(diffLine).toBeVisible();
    await expect(diffLine).toContainText("test");

    await file.getByRole("button", { name: "Show rendered", exact: true }).click();
    await expect(file.locator(".markdown-diff p")).toHaveText("test");
    await expect(diffLine).toHaveCount(0);
    const documentPath = "guide.md";
    const document = (changed: string) =>
      `# Guide introduction\n\nFirst section.\n\nSecond section.\n\n${changed}\n\nThird section.\n\nFourth section.\n\n## Guide conclusion\n`;
    writeFileSync(join(backend.wsDir, documentPath), document("Old paragraph."));
    git("add", "--", documentPath);
    git("commit", "-qm", "Add guide");
    writeFileSync(join(backend.wsDir, documentPath), document("Changed paragraph."));
    git("add", "--", documentPath);
    git("commit", "-qm", "Edit guide paragraph");
    const editHash = git("rev-parse", "HEAD");

    const editDescription = "guide paragraph change";
    await sendMessage(page, `reply with "[${editDescription}](x-git-object:${editHash})"`);
    const editReply = assistantText(page, editDescription);
    await editReply.locator(".git-commit-chip .task-link-title").click();
    await editReply.locator(cardBodySelector).scrollIntoViewIfNeeded();
    const guide = editReply.locator(".git-commit-card .expandable-card").filter({
      has: page.getByText(documentPath, { exact: true }),
    });
    await guide.getByRole("button", { name: "Expand guide.md", exact: true }).click();
    await guide.locator(".expandable-card-body").scrollIntoViewIfNeeded();
    const lineDiff = guide.locator(".diff-view");
    await expect(lineDiff.locator(".diff-added")).toContainText("Changed paragraph.");
    await expect(lineDiff).not.toContainText("Guide introduction");
    await expect(lineDiff).not.toContainText("Guide conclusion");

    await guide.getByRole("button", { name: "Show rendered", exact: true }).click();
    const rendered = guide.locator(".markdown-diff");
    await expect(rendered.getByRole("heading", { name: "Guide introduction" })).toBeVisible();
    await expect(rendered.getByRole("heading", { name: "Guide conclusion" })).toBeVisible();
    await expect(rendered).toContainText("Changed paragraph.");

  },
);
