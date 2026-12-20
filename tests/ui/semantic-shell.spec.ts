import { test, expect, enterSession, sendMessage, responseTimeout, type Locator } from "./fixtures";
import { expandResultIfHidden, expectExpandedRawResultText, expectExpandedResultContent, toolCallForCommand } from "../harness-ui/semantic-shell-helpers";

/**
 * Test 1: cat file read
 *
 * Sends a prompt that triggers `cat README.md`. Asserts that the result renders
 * through SemanticShellOutput (data-testid="semantic-shell-output") now that
 * cat produces an outputPlan. The result section is collapsed by default for
 * reads (local, re-derivable); the test expands it before asserting.
 */
test("semantic shell: cat read renders through file content preview", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell cat README.md");

  // Wait for the tool call to appear
  const toolCall = toolCallForCommand(page, "cat README.md");

  await expectExpandedResultContent(
    toolCall,
    '[data-testid="semantic-shell-output"]',
    timeout,
  );
});

/**
 * Test 5: heredoc script execution
 *
 * Sends a prompt that triggers a heredoc Python script execution.
 * Asserts that the command input renders as three parts: header, script
 * content, and terminator, using the semantic-shell-script container.
 */
test("semantic shell: heredoc script renders with syntax-highlighted body", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell script");

  const toolCall = toolCallForCommand(page, "python3 - <<PY");

  // Assert semantic-shell-script container is visible in the input area
  const semanticScript = toolCall.locator(
    '[data-testid="semantic-shell-script"]',
  );
  await expect(semanticScript).toBeVisible({ timeout });

  // The header should contain the python3 command
  await expect(semanticScript).toContainText("python3");

  // The script content should be visible
  await expect(semanticScript).toContainText("import json");
  await expect(
    semanticScript
      .locator("pre")
      .filter({ hasText: "import json" })
      .locator('span[style*="color"]')
      .filter({ hasText: /^import$/ }),
  ).toBeVisible({ timeout });

  // The terminator should be visible as the footer
  await expect(semanticScript).toContainText("PY");
});

/**
 * Test N: git diff renders through HunkDiffView (semantic-shell-diff)
 *
 * Sends a prompt that triggers `git log -p -1 --no-color -- README.md`.
 * Asserts that the result renders through the semantic shell diff pipeline
 * (data-testid="semantic-shell-diff") rather than plain terminal output.
 * The result section is collapsed by default for diffs (local, re-derivable);
 * the test expands it before asserting.
 */
test("semantic shell: git diff renders through patch view", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell diff");

  const toolCall = toolCallForCommand(page, "git log -p");

  // Result is collapsed by default for diffs (local source, re-derivable).
  await expectExpandedResultContent(
    toolCall,
    '[data-testid="semantic-shell-diff"]',
    timeout,
  );
});

test("semantic shell: direct svg heredoc write offers rendered image preview", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell reproduce svg heredoc payload");
  const toolCall = toolCallForCommand(page, "/tmp/cydo-heredoc-render.svg");

  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });
  await expect(semanticWrite.locator('img[alt="SVG preview"]')).toBeVisible({
    timeout,
  });
});

async function expectStructuredCommandInput(
  toolCall: Locator,
  expected: string | RegExp,
  timeout: number,
) {
  const sourceTree = toolCall.locator('[data-testid="source-tree-input"]');
  await expect(async () => {
    await expect(sourceTree).toBeVisible();
    await expect(sourceTree).toContainText(expected);
  }).toPass({ timeout });
  return sourceTree;
}

async function expectSourceTreeBlocks(
  sourceTree: Locator,
  expected: readonly string[],
  timeout: number,
) {
  await expect
    .poll(
      () =>
        sourceTree
          .locator(".source-tree-block")
          .evaluateAll((blocks) =>
            blocks.map((block) => block.textContent ?? ""),
          ),
      { timeout },
    )
    .toEqual(expected);
}

test(
  "semantic shell: result expansion checks presence atomically",
  async ({ page }) => {
    await page.setContent(`
    <div class="tool-result-section" data-testid="tool-result">
      <button class="tool-result-header" type="button">result</button>
    </div>
  `);
    await page.evaluate(() => {
      const section = document.querySelector("[data-testid='tool-result']");
      const header = section?.querySelector(".tool-result-header");
      if (
        !(section instanceof HTMLElement) ||
        !(header instanceof HTMLElement)
      ) {
        throw new Error("static result fixture did not mount");
      }
      header.addEventListener("click", () => {
        section.dataset.clicks = String(
          Number(section.dataset.clicks ?? "0") + 1,
        );
        section.insertAdjacentHTML(
          "beforeend",
          '<div class="tool-result-container">expanded</div>',
        );
      });
    });

    const resultHeader = page.locator(".tool-result-header");
    await expandResultIfHidden(resultHeader);
    await expect(page.locator(".tool-result-container")).toHaveCount(1);
    await expect
      .poll(() =>
        page.locator("[data-testid='tool-result']").getAttribute("data-clicks"),
      )
      .toBe("1");

    await expandResultIfHidden(resultHeader);
    await expandResultIfHidden(resultHeader);
    await expect(page.locator(".tool-result-container")).toHaveCount(1);
    await expect
      .poll(() =>
        page.locator("[data-testid='tool-result']").getAttribute("data-clicks"),
      )
      .toBe("1");
  },
);

test("semantic shell: compound heredoc preserves header and trailing pipeline", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell compound heredoc");
  const toolCall = toolCallForCommand(page, "cd /tmp && python3");
  const sourceTree = await expectStructuredCommandInput(
    toolCall,
    "cd /tmp",
    timeout,
  );

  await expect(sourceTree).toContainText("python3 - <<'EOF'");
  await expect(sourceTree).toContainText("print(1)");
  await expect(sourceTree).toContainText("EOF");
  await expect(sourceTree).toContainText("git diff | cat");

  await expect(
    toolCall.locator('[data-testid="semantic-shell-script"]'),
  ).toBeVisible({ timeout });
  await expectSourceTreeBlocks(
    sourceTree,
    ["cd /tmp && python3 - <<'EOF'\n", "print(1)\n", "EOF\ngit diff | cat"],
    timeout,
  );
  await expect(
    toolCall.locator('[data-testid="semantic-shell-diff"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output-search"]'),
  ).not.toBeVisible();
  await expectExpandedRawResultText(toolCall, "1", timeout);
});

test("semantic shell: env-prefixed heredoc keeps its prefix and Python body", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell env heredoc");
  const toolCall = toolCallForCommand(page, "env FOO=1 python3");
  const sourceTree = await expectStructuredCommandInput(
    toolCall,
    "env FOO=1 python3",
    timeout,
  );

  await expect(sourceTree).toContainText("env FOO=1 python3 - <<EOF");
  await expect(sourceTree).toContainText("print(1)");
  await expect(sourceTree).toContainText("EOF");
});

test("semantic shell: inline interpreter preserves projected payload and raw output", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell inline interpreter");
  const toolCall = toolCallForCommand(page, "inline-semantic");
  const command = `node -e 'console.log("inline-semantic")'`;
  const sourceTree = await expectStructuredCommandInput(
    toolCall,
    command,
    timeout,
  );
  const inline = sourceTree.locator('[data-testid="source-projected-inline"]');

  await expectSourceTreeBlocks(sourceTree, [command], timeout);
  await expect(async () => {
    await expect(inline).toHaveCount(1);
    await expect(inline).toBeVisible();
    await expect(inline).toHaveAttribute("data-language", "javascript");
    await expect(inline).toHaveText('console.log("inline-semantic")');
  }).toPass({ timeout });
  await expect(
    toolCall.locator('[data-testid="semantic-shell-diff"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output-search"]'),
  ).not.toBeVisible();
  await expectExpandedRawResultText(toolCall, "inline-semantic", timeout);
});

test("semantic shell: command and heredoc body Copy buttons do not overlap", async ({
  page,
  agentType,
}) => {
  const body = "const value = 1;\n";
  const command = "cat > /tmp/cydo-copy-heredoc.ts <<'TS'\n" + body + "TS";
  await page.setViewportSize({ width: 760, height: 800 });
  await enterSession(page);
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"], {
    origin: new URL(page.url()).origin,
  });
  await sendMessage(page, "semantic shell copy typescript heredoc");

  const toolCall = toolCallForCommand(page, "/tmp/cydo-copy-heredoc.ts");
  const sourceTree = toolCall.getByTestId("source-tree-input");
  const commandCopy = sourceTree.locator(":scope > .btn-copy");
  const bodyCopy = sourceTree.locator(".source-tree-rich-block .btn-copy");
  await expect(bodyCopy).toBeVisible({ timeout: responseTimeout(agentType) });
  await expect(commandCopy).toBeVisible();

  for (const width of [760, 360]) {
    await test.step(`Copy buttons at ${width}px`, async () => {
      await page.setViewportSize({ width, height: 800 });
      await sourceTree.hover();
      const commandBox = (await commandCopy.boundingBox())!;
      const bodyBox = (await bodyCopy.boundingBox())!;
      const overlapWidth =
        Math.min(commandBox.x + commandBox.width, bodyBox.x + bodyBox.width) -
        Math.max(commandBox.x, bodyBox.x);
      const overlapHeight =
        Math.min(commandBox.y + commandBox.height, bodyBox.y + bodyBox.height) -
        Math.max(commandBox.y, bodyBox.y);
      expect.soft(overlapWidth > 0 && overlapHeight > 0).toBe(false);

      await commandCopy.click();
      await expect
        .poll(() => page.evaluate(() => navigator.clipboard.readText()))
        .toBe(command);
      await bodyCopy.click();
      await expect
        .poll(() => page.evaluate(() => navigator.clipboard.readText()))
        .toBe(body);
    });
  }
});

test("semantic shell: multi-level wrapper keeps nested source projections raw", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell multi-level wrapper");
  const toolCall = toolCallForCommand(page, "bash -lc");
  const command = `bash -lc "bash -lc 'cat README.md'"`;
  const sourceTree = await expectStructuredCommandInput(
    toolCall,
    command,
    timeout,
  );
  const wrapperInput = toolCall.locator(
    '[data-testid="semantic-shell-wrapper-input"]',
  );
  const nested = sourceTree.locator('[data-testid="source-projected-inline"]');

  await expect(wrapperInput).toBeVisible({ timeout });
  await expectSourceTreeBlocks(sourceTree, [command], timeout);
  await expect(async () => {
    const texts = await nested.evaluateAll((spans) =>
      spans.map((span) => span.textContent ?? ""),
    );

    expect(texts).toEqual(["bash -lc '", "cat README.md", "'"]);
    expect(texts.join("")).toBe("bash -lc 'cat README.md'");
    await expect(nested).toHaveCount(3);
    await expect(nested.nth(0)).toBeVisible();
    await expect(nested.nth(0)).toHaveAttribute("data-language", "bash");
    await expect(nested.nth(1)).toBeVisible();
    await expect(nested.nth(1)).toHaveAttribute("data-language", "bash");
    await expect(nested.nth(1)).toHaveText("cat README.md");
    await expect(nested.nth(2)).toBeVisible();
    await expect(nested.nth(2)).toHaveAttribute("data-language", "bash");
  }).toPass({ timeout });
  for (const selector of [
    '[data-testid="semantic-shell-write"]',
    '[data-testid="semantic-shell-script"]',
    '[data-testid="semantic-shell-read"]',
    '[data-testid="semantic-shell-diff"]',
    '[data-testid="semantic-shell-output"]',
    '[data-testid="semantic-shell-output-search"]',
  ]) {
    await expect(toolCall.locator(selector)).not.toBeVisible();
  }
  await expectExpandedRawResultText(toolCall, "test", timeout);
});
