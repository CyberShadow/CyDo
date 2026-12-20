import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { Locator } from "@playwright/test";
import {
  assistantText,
  enterSession,
  expect,
  sendMessage,
  test,
} from "./fixtures";

test.use({
  viewport: { width: 390, height: 844 },
  backendEnv: {
    CLAUDE_CODE_ENTRYPOINT: "claude-desktop",
    CLAUDE_CODE_OAUTH_TOKEN: "cydo-test-oauth-token",
  },
});

// Claude-only: drives account usage with Anthropic rate-limit headers.
test(
  "the task bar, account usage, and background command fit on mobile",
  { tag: "@claude-only" },
  async ({ page }) => {
    await enterSession(page);
    const bar = page.locator(".task-bar:visible");
    const welcome = page.locator(".welcome-prompt:visible");
    const draftDocumentScroll = await page.evaluate(() => {
      window.scrollTo(0, document.documentElement.scrollHeight);
      return window.scrollY;
    });
    expect(draftDocumentScroll).toBe(0);
    await welcome.evaluate((element) => {
      element.scrollTop = element.scrollHeight;
    });
    await expect(bar).toBeInViewport({ ratio: 1 });
    await expect(welcome.locator(".input-textarea")).toBeInViewport({
      ratio: 1,
    });

    await sendMessage(page, "usage headers fixture 5h");
    await expect(assistantText(page, "usage-headers-5h")).toBeVisible();
    await sendMessage(page, "usage headers fixture 7d");
    await expect(assistantText(page, "usage-headers-7d")).toBeVisible();

    const documentWidth = () =>
      page.evaluate(() => document.documentElement.scrollWidth);
    await expect(bar).toHaveAttribute("data-connection", "connected");
    await bar.locator(".hamburger-btn").click();
    const account = page.locator(".sidebar .sidebar-account");
    await expect(account).toBeVisible();
    await expect(account.locator(".account-usage-value")).toHaveText([
      "42%",
      "71%",
    ]);
    expect(await documentWidth(), "document with sidebar open").toBe(390);
    await page.locator(".sidebar-backdrop").click({
      position: { x: 345, y: 400 },
    });
    await expect(account).toBeHidden();
    await expect(bar.locator(".btn-banner-end")).toBeVisible();
    await expect(bar.locator(".btn-banner-stop")).toBeHidden();
    await expect(bar.locator(".theme-toggle")).toBeVisible();

    const barWidth = await bar.evaluate((element) => ({
      scroll: element.scrollWidth,
      client: element.clientWidth,
    }));
    expect(barWidth.scroll, "task bar scroll width").toBeLessThanOrEqual(
      barWidth.client,
    );
    expect(await documentWidth(), "document with task bar").toBe(390);

    const path = `/tmp/${"longbackgroundcommandpath".repeat(5)}output`;
    const fifo = `/tmp/mobile-overflow-${Math.random().toString(36).slice(2, 10)}`;
    const header = page
      .locator(".message-list .tool-header")
      .filter({
        has: page.locator(".tool-name").getByText("Bash", { exact: true }),
      })
      .filter({ hasText: path });
    const icon = header.locator(".tool-icon");

    const expectNoOverflow = async (phase: string) => {
      await header.scrollIntoViewIfNeeded();
      const widths = await header.evaluate((element) => {
        const list = element.closest(".message-list")!;
        return {
          header: { scroll: element.scrollWidth, client: element.clientWidth },
          list: { scroll: list.scrollWidth, client: list.clientWidth },
        };
      });
      expect(
        widths.header.scroll,
        `Bash header scroll width ${phase}`,
      ).toBeLessThanOrEqual(widths.header.client);
      expect(
        widths.list.scroll,
        `message list scroll width ${phase}`,
      ).toBeLessThanOrEqual(widths.list.client);
      expect(await documentWidth(), `document width ${phase}`).toBe(390);
    };

    try {
      await sendMessage(
        page,
        `run detached command mkfifo ${fifo} && read r < ${fifo} && printf %s ${path} with description ${path}`,
      );
      await expect(icon.getByTitle("Running in background")).toBeVisible();
      await expect.poll(() => existsSync(fifo)).toBe(true);
      await expectNoOverflow("while running");

      writeFileSync(fifo, "release\n");
      await expect(icon.getByTitle(/completed \(exit code 0\)/)).toBeVisible();
      await expectNoOverflow("after completion");
    } finally {
      rmSync(fifo, { force: true });
    }
  },
);

function headerGeometry(header: Locator) {
  return header.evaluate((element) => {
    const card = element.closest(".tool-call")!;
    const pattern = element.querySelector(".tool-subtitle-pattern");
    const segment = element.querySelector(".tool-subtitle-tags");
    const tags = Array.from(element.querySelectorAll(".tool-subtitle-tag"));
    const copy = element.querySelector(".tool-path-wrap .btn-copy")!;

    const clippingAncestors = (target: Element) => {
      const clips: Element[] = [];
      for (
        let ancestor = target.parentElement;
        ancestor;
        ancestor = ancestor.parentElement
      ) {
        const style = getComputedStyle(ancestor);
        if (style.display !== "contents" && style.overflowX !== "visible") {
          clips.push(ancestor);
        }
        if (ancestor === card) break;
      }
      return clips;
    };
    const visibleRect = (target: Element) => {
      const bounds = target.getBoundingClientRect();
      let { top, right, bottom, left } = bounds;
      for (const clip of clippingAncestors(target)) {
        const rect = clip.getBoundingClientRect();
        top = Math.max(top, rect.top);
        right = Math.min(right, rect.right);
        bottom = Math.min(bottom, rect.bottom);
        left = Math.max(left, rect.left);
      }
      return { top, right, bottom, left, width: Math.max(0, right - left) };
    };
    const inside = (
      inner: DOMRect | ReturnType<typeof visibleRect>,
      outer: DOMRect | ReturnType<typeof visibleRect>,
    ) =>
      inner.left >= outer.left &&
      inner.right <= outer.right &&
      inner.top >= outer.top &&
      inner.bottom <= outer.bottom;
    const rect = element.getBoundingClientRect();
    const copyRect = copy.getBoundingClientRect();
    const x = copyRect.x + copyRect.width / 2;
    const y = copyRect.y + copyRect.height / 2;
    const hit = document.elementFromPoint(x, y);
    const primaryRect = pattern?.getBoundingClientRect();
    const range = document.createRange();
    if (pattern) range.selectNodeContents(pattern);
    const visiblePattern = pattern && visibleRect(pattern);
    const tagRects = tags.map((tag) => tag.getBoundingClientRect());
    return {
      overflows: [
        ...new Set([
          element,
          ...clippingAncestors(copy),
          ...(pattern ? clippingAncestors(pattern) : []),
        ]),
      ]
        .filter((box) => box.scrollWidth > box.clientWidth)
        .map((box) => box.className),
      hovered: element.matches(":hover"),
      headerInsideCard: inside(rect, card.getBoundingClientRect()),
      patternWidth: visiblePattern && visiblePattern.width,
      patternFullyVisible: Boolean(
        visiblePattern && inside(range.getBoundingClientRect(), visiblePattern),
      ),
      copy: {
        x,
        y,
        visible: inside(copyRect, visibleRect(copy)),
        hit: copy.contains(hit),
      },
      scrollOffsets: [element, ...element.querySelectorAll("*"), card]
        .map((box) => box.scrollLeft)
        .filter((offset) => offset !== 0),
      tagsAfterPath:
        segment &&
        segment.getBoundingClientRect().left >=
          visibleRect(copy.closest(".tool-path-wrap")!).right,
      tagRows: new Set(tagRects.map(({ top }) => top)).size,
      tagsOnPatternRow:
        primaryRect &&
        tagRects.every(
          (tag) =>
            Math.abs(
              tag.top +
                tag.height / 2 -
                (primaryRect.top + primaryRect.height / 2),
            ) < 4,
        ),
      lastTagBelowPattern:
        primaryRect && tagRects.at(-1)!.top > primaryRect.top,
      clippedTags: tags
        .filter((tag, index) => {
          const bounds = tagRects[index]!;
          return (
            getComputedStyle(tag).visibility !== "visible" ||
            !inside(bounds, visibleRect(tag)) ||
            !inside(bounds, rect)
          );
        })
        .map((tag) => tag.textContent),
      tagTextOverflow: segment && getComputedStyle(segment).textOverflow,
      tagsOverflow: segment && segment.scrollWidth > segment.clientWidth,
    };
  });
}

async function hoveredGeometry(header: Locator) {
  let geometry!: Awaited<ReturnType<typeof headerGeometry>>;
  await expect(async () => {
    await header.locator(".tool-name").hover();
    geometry = await headerGeometry(header);
    expect(geometry.hovered).toBe(true);
  }).toPass();
  return geometry;
}

// Claude and Copilot use the same search flags and different path argument shapes.
test(
  "flagged Grep keeps primary text and path Copy usable at narrow widths",
  { tag: ["@claude-only", "@copilot-only"] },
  async ({ page, backend, agentType }) => {
    await page
      .context()
      .grantPermissions(["clipboard-read", "clipboard-write"]);
    const fullPath = join(
      backend.wsDir,
      "verification-directory-with-a-long-name",
      "second-verification-directory-with-a-long-name",
      "input.txt",
    );
    mkdirSync(dirname(fullPath), { recursive: true });
    writeFileSync(fullPath, "TODO PATHCOPY\n");
    await enterSession(page);
    const claude = agentType === "claude";
    const name = claude ? "Grep" : "grep";
    const flags = {
      output_mode: "content",
      "-i": true,
      "-n": true,
      "-A": 2,
      "-B": 2,
      type: "md",
      head_limit: 40,
      multiline: true,
    };
    const cases = [
      {
        pattern: "PATHCOPY",
        path: claude ? { path: fullPath } : { paths: [fullPath] },
      },
      {
        pattern: "TODO",
        path: claude ? { path: "." } : { paths: [".", "./"] },
      },
    ];
    const headerFor = (toolName: string) =>
      page.locator(".message-list .tool-header").filter({
        has: page.locator(".tool-name").getByText(toolName, { exact: true }),
      });
    for (const { pattern, path } of cases) {
      await sendMessage(
        page,
        `call permissiontool ${name} ${JSON.stringify({ pattern, ...path, ...flags })}`,
      );
      await expect(
        headerFor(name).filter({
          has: page
            .locator(".tool-subtitle-pattern")
            .getByText(pattern, { exact: true }),
        }),
      ).toBeVisible();
      await expect(assistantText(page, "Done.").last()).toBeVisible();
    }

    const clickCopy = async (
      header: Locator,
      geometry: Awaited<ReturnType<typeof headerGeometry>>,
      expanded: boolean,
    ) => {
      expect(geometry.copy.visible).toBe(true);
      expect(geometry.copy.hit).toBe(true);
      await page.evaluate(() => navigator.clipboard.writeText(""));
      await header.locator(".tool-path-wrap .btn-copy").click();
      await expect
        .poll(() => page.evaluate(() => navigator.clipboard.readText()))
        .toBe(fullPath);
      await expect(header).toHaveAttribute("aria-expanded", String(expanded));
    };

    for (const width of [390, 1280]) {
      await page.setViewportSize({ width, height: 844 });
      for (const { pattern } of cases) {
        const header = headerFor(name).filter({
          has: page
            .locator(".tool-subtitle-pattern")
            .getByText(pattern, { exact: true }),
        });
        const toolName = header.locator(".tool-name");
        const copy = header.locator(".tool-path-wrap .btn-copy");
        for (const expanded of [false, true]) {
          if (
            (await header.getAttribute("aria-expanded")) !== String(expanded)
          ) {
            await toolName.click();
          }
          await expect(header).toHaveAttribute(
            "aria-expanded",
            String(expanded),
          );
          const geometry = await hoveredGeometry(header);
          if (pattern === "PATHCOPY")
            await clickCopy(header, geometry, expanded);
          expect(geometry.overflows).toEqual([]);
          expect(geometry.headerInsideCard).toBe(true);
          expect(geometry.patternWidth).toBeGreaterThan(0);
          if (pattern === "TODO")
            expect(geometry.patternFullyVisible).toBe(true);
          if (expanded) {
            expect(geometry.clippedTags).toEqual([]);
            if (width === 390) {
              expect(geometry.tagRows).toBeGreaterThanOrEqual(2);
              expect(geometry.lastTagBelowPattern).toBe(true);
            }
            await expect(header.locator(".tool-subtitle-tag")).toHaveText([
              "content",
              "-i",
              "-n",
              "-A 2",
              "-B 2",
              "type md",
              "head 40",
              "multiline",
            ]);
          } else {
            expect(geometry.tagsAfterPath).toBe(true);
            expect(geometry.tagsOnPatternRow).toBe(true);
            expect(geometry.tagTextOverflow).toBe("ellipsis");
            if (pattern === "PATHCOPY" && width === 390)
              expect(geometry.tagsOverflow).toBe(true);

            expect(geometry.scrollOffsets).toEqual([]);
            await copy.evaluate((element) => (element as HTMLElement).blur());
            await copy.focus();
            const checkFocusGeometry = async () => {
              await expect(copy).toBeFocused();
              const focused = await headerGeometry(header);
              expect(focused.scrollOffsets).toEqual([]);
              expect(focused.patternWidth).toBe(geometry.patternWidth);
              if (pattern === "TODO")
                expect(focused.patternFullyVisible).toBe(true);
              expect(focused.copy.hit).toBe(true);
            };
            await checkFocusGeometry();
            await page.keyboard.press("Shift+Tab");
            await expect(copy).not.toBeFocused();
            await page.keyboard.press("Tab");
            await checkFocusGeometry();
          }
        }
      }
    }

    const readName = claude ? "Read" : "view";
    await sendMessage(
      page,
      `call permissiontool ${readName} ${JSON.stringify(claude ? { file_path: fullPath } : { path: fullPath })}`,
    );
    const read = headerFor(readName);
    for (const width of [390, 1280]) {
      await page.setViewportSize({ width, height: 844 });
      await expect(read).toHaveAttribute("aria-expanded", "false");
      const geometry = await hoveredGeometry(read);
      expect(geometry.overflows).toEqual([]);
      expect(geometry.headerInsideCard).toBe(true);
      await clickCopy(read, geometry, false);
    }
  },
);

// Claude and Copilot exercise the same pattern with their respective short path shapes.
test(
  "Grep tags do not take width from a tight collapsed pattern",
  { tag: ["@claude-only", "@copilot-only"] },
  async ({ page, agentType }) => {
    await enterSession(page);
    const claude = agentType === "claude";
    const name = claude ? "Grep" : "grep";
    const input = {
      pattern: "x".repeat(claude ? 21 : 18),
      ...(claude ? { path: "." } : { paths: [".", "./"] }),
    };
    const headers = page.locator(".message-list .tool-header").filter({
      has: page
        .locator(".tool-subtitle-pattern")
        .getByText(input.pattern, { exact: true }),
    });
    await sendMessage(
      page,
      `call permissiontool ${name} ${JSON.stringify(input)}`,
    );
    await expect(headers).toHaveCount(1);
    await expect(assistantText(page, "Done.").last()).toBeVisible();
    await sendMessage(
      page,
      `call permissiontool ${name} ${JSON.stringify({ ...input, output_mode: "content" })}`,
    );
    await expect(headers).toHaveCount(2);
    const plain = headers.first();
    const tagged = headers.last();
    await expect(plain).toHaveAttribute("aria-expanded", "false");
    await expect(tagged).toHaveAttribute("aria-expanded", "false");
    await expect(tagged.locator(".tool-subtitle-tag")).toHaveText("content");
    const dimensions = (header: Locator) =>
      header.evaluate((element) => {
        const pattern = element.querySelector(".tool-subtitle-pattern")!;
        return {
          pattern: pattern.getBoundingClientRect().width,
          text: pattern.scrollWidth,
          path: element
            .querySelector(".tool-path-wrap")!
            .getBoundingClientRect().width,
        };
      });
    const baseline = await dimensions(plain);
    expect(baseline.pattern).toBeCloseTo(baseline.text, 0);
    expect(await dimensions(tagged)).toEqual(baseline);
  },
);

// Claude Edit and Antigravity write_file expose both path Copy and a View file control.
test(
  "fixed edit and write tags keep Copy clear of View file",
  { tag: ["@claude-only", "@agy-only"] },
  async ({ page, backend, agentType }) => {
    await page
      .context()
      .grantPermissions(["clipboard-read", "clipboard-write"]);
    const fullPath = join(
      backend.wsDir,
      "verification-directory-with-a-long-name",
      "second-verification-directory-with-a-long-name",
      "input.txt",
    );
    mkdirSync(dirname(fullPath), { recursive: true });
    writeFileSync(fullPath, "old text\n");
    await enterSession(page);
    const claude = agentType === "claude";
    const name = claude ? "Edit" : "write_file";
    const input = claude
      ? {
          file_path: fullPath,
          old_string: "old",
          new_string: "new",
          replace_all: true,
        }
      : { path: fullPath, content: "new line\n", append: true };
    await sendMessage(
      page,
      `call permissiontool ${name} ${JSON.stringify(input)}`,
    );
    await expect(assistantText(page, "Done.").last()).toBeVisible();
    const header = page.locator(".message-list .tool-header").filter({
      has: page.locator(".tool-name").getByText(name, { exact: true }),
    });
    const toolName = header.locator(".tool-name");
    const viewFile = header.getByTitle("View file", { exact: true });
    for (const width of [390, 1280]) {
      await page.setViewportSize({ width, height: 844 });
      for (const expanded of [false, true]) {
        if ((await header.getAttribute("aria-expanded")) !== String(expanded))
          await toolName.click();
        await expect(header).toHaveAttribute("aria-expanded", String(expanded));
        let geometry!: Awaited<ReturnType<typeof headerGeometry>>;
        await expect(async () => {
          await toolName.hover();
          geometry = await headerGeometry(header);
          expect(geometry.hovered).toBe(true);
          expect(await viewFile.isVisible()).toBe(true);
        }).toPass();
        expect(
          geometry.copy.hit,
          `Copy hit target at ${width}px, expanded=${expanded}`,
        ).toBe(true);
        await page.evaluate(() => navigator.clipboard.writeText(""));
        await header.locator(".tool-path-wrap .btn-copy").click();
        await expect
          .poll(() => page.evaluate(() => navigator.clipboard.readText()))
          .toBe(fullPath);
        await expect(header).toHaveAttribute("aria-expanded", String(expanded));
      }
    }
    await expect(header.locator(":scope > .tool-subtitle-tag")).toHaveText(
      claude ? "all" : "append",
    );
  },
);
