import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  type Page,
  type AgentType,
  type Locator,
} from "./fixtures";

async function lastShellToolCall(
  page: Page,
  agentType: AgentType,
  timeout: number,
) {
  const toolName = agentType === "codex" ? "commandExecution" : "Bash";
  const toolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: toolName }) })
    .last();
  await expect(toolCall).toBeVisible({ timeout });
  return toolCall;
}

async function expandResultIfHidden(resultHeader: Locator) {
  await resultHeader.evaluate((header) => {
    const container = header
      .closest(".tool-result-section")
      ?.querySelector(".tool-result-container");
    if (container instanceof HTMLElement) return;
    (header as HTMLElement).click();
  });
}

// Semantic classification is asynchronous and collapses read/diff results
// once it lands, possibly after a check saw them expanded. The predicates
// below therefore only sample the DOM: a waiting assertion inherits the
// suite's whole expect budget, so toPass would never get to re-click.
async function expectExpandedResultContent(
  toolCall: Locator,
  selector: string,
  timeout: number,
) {
  const resultHeader = toolCall.locator(".tool-result-header");
  const resultContainer = toolCall.locator(".tool-result-container");
  const semanticContent = toolCall.locator(selector);
  await expect(async () => {
    await expandResultIfHidden(resultHeader);
    expect(await resultContainer.isVisible()).toBe(true);
    expect(await semanticContent.isVisible()).toBe(true);
  }).toPass({ timeout });
}

async function expectExpandedRawResultText(
  toolCall: Locator,
  expected: string | RegExp,
  timeout: number,
) {
  const resultHeader = toolCall.locator(".tool-result-header");
  const resultContainer = toolCall.locator(".tool-result-container");
  const rawResult = toolCall.locator(".tool-result").first();
  await expect(async () => {
    await expandResultIfHidden(resultHeader);
    expect(await resultContainer.isVisible()).toBe(true);
    expect((await rawResult.allTextContents()).join("")).toMatch(expected);
  }).toPass({ timeout });
}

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
  { tag: "@claude-only" },
  async ({ page }) => {
    await page.setContent(`
    <div class="tool-result-section">
      <button class="tool-result-header" type="button">result</button>
    </div>
  `);
    await page.evaluate(() => {
      const section = document.querySelector(".tool-result-section");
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
        page.locator(".tool-result-section").getAttribute("data-clicks"),
      )
      .toBe("1");

    await expandResultIfHidden(resultHeader);
    await expandResultIfHidden(resultHeader);
    await expect(page.locator(".tool-result-container")).toHaveCount(1);
    await expect
      .poll(() =>
        page.locator(".tool-result-section").getAttribute("data-clicks"),
      )
      .toBe("1");
  },
);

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
  const toolName = agentType === "codex" ? "commandExecution" : "Bash";
  const toolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: toolName }) })
    .last();
  await expect(toolCall).toBeVisible({ timeout });

  await expectExpandedResultContent(
    toolCall,
    '[data-testid="semantic-shell-output"]',
    timeout,
  );
});

/**
 * Test 2: heredoc write
 *
 * Sends a prompt that triggers a heredoc `cat > file.md <<EOF` command.
 * Asserts that the command input renders as three visible parts:
 * header line, body content, and terminator.
 */
test("semantic shell: heredoc write renders header/body/footer", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell heredoc");

  // Wait for the tool call to appear
  const toolName = agentType === "codex" ? "commandExecution" : "Bash";
  const toolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: toolName }) })
    .last();
  await expect(toolCall).toBeVisible({ timeout });

  // Assert the semantic-shell-write container is in the input area
  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });

  // The header line should show the cat command
  await expect(semanticWrite).toContainText("cat");

  // The body should render the heredoc content ("Hello World" appears in both
  // rendered and source views of the markdown)
  await expect(semanticWrite).toContainText("Hello World");
  await expect(semanticWrite.locator(".markdown")).toBeVisible({ timeout });

  // The terminator (EOF) should be visible as the footer
  await expect(semanticWrite).toContainText("EOF");
});

/**
 * Test 3: pipe-read (accepted)
 *
 * Sends a prompt that triggers `cat README.md | head -5`. With the v2 parser,
 * this pipeline is classified as a Read and renders through SemanticShellOutput
 * (data-testid="semantic-shell-output") now that cat/head produce an outputPlan.
 */
test("semantic shell: pipe read renders through file content preview", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell pipe read README.md");

  const toolName = agentType === "codex" ? "commandExecution" : "Bash";
  const toolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: toolName }) })
    .last();
  await expect(toolCall).toBeVisible({ timeout });

  await expectExpandedResultContent(
    toolCall,
    '[data-testid="semantic-shell-output"]',
    timeout,
  );
});

/**
 * Test 4: rejection fallback
 *
 * Sends a prompt that triggers `cat README.md | rev`. The pipe stage
 * "rev" is not in the formatting allowlist, so the parser rejects it and
 * output renders through the normal .tool-result path.
 */
test("semantic shell: unrecognized pipe stage falls back to normal rendering", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell pipe reject README.md");

  const toolName = agentType === "codex" ? "commandExecution" : "Bash";
  const toolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: toolName }) })
    .last();
  await expect(toolCall).toBeVisible({ timeout });

  // No semantic-shell-read container should appear
  await expect(
    toolCall.locator('[data-testid="semantic-shell-read"]'),
  ).not.toBeVisible();

  await expectExpandedRawResultText(toolCall, /[\s\S]/, timeout);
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

  const toolName = agentType === "codex" ? "commandExecution" : "Bash";
  const toolCall = page
    .locator(".tool-call")
    .filter({ has: page.locator(".tool-name", { hasText: toolName }) })
    .last();
  await expect(toolCall).toBeVisible({ timeout });

  // Assert semantic-shell-script container is visible in the input area
  const semanticScript = toolCall.locator(
    '[data-testid="semantic-shell-script"]',
  );
  await expect(semanticScript).toBeVisible({ timeout });

  // The header should contain the python3 command
  await expect(semanticScript).toContainText("python3");

  // The script content should be visible
  await expect(semanticScript).toContainText("import json");

  // The terminator should be visible as the footer
  await expect(semanticScript).toContainText("PY");
});

test("semantic shell: compound heredoc preserves header and trailing pipeline", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell compound heredoc");
  const toolCall = await lastShellToolCall(page, agentType, timeout);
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
    ["cd /tmp && python3 - <<'EOF'\n", "print(1)", "\nEOF\ngit diff | cat"],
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
  const toolCall = await lastShellToolCall(page, agentType, timeout);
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
  const toolCall = await lastShellToolCall(page, agentType, timeout);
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

test("semantic shell: multi-level wrapper keeps nested source projections raw", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell multi-level wrapper");
  const toolCall = await lastShellToolCall(page, agentType, timeout);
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

  const toolCall = await lastShellToolCall(page, agentType, timeout);

  // Result is collapsed by default for diffs (local source, re-derivable).
  await expectExpandedResultContent(
    toolCall,
    '[data-testid="semantic-shell-diff"]',
    timeout,
  );
});

test("semantic shell: wrapped python heredoc preserves wrapper syntax and content", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell wrapped python heredoc");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const semanticScript = toolCall.locator(
    '[data-testid="semantic-shell-script"]',
  );
  await expect(semanticScript).toBeVisible({ timeout });
  await expect(semanticScript).toContainText("/run/current-system/sw/bin/zsh");
  await expect(semanticScript).toContainText("-lc");
  await expect(semanticScript).toContainText("<<'PY'");
  await expect(semanticScript).toContainText("PY");
  await expect(semanticScript).toContainText('print("wrapped")');
  const markdown = semanticScript.locator(
    '[data-testid="source-projected-inline"][data-language="markdown"]',
  );
  await expect(markdown).toHaveText(String.raw`# T\n\n- a\n`);
  await expect(semanticScript).toContainText('"');
});

test("semantic shell: quoted wrapper payload renders source tree wrapper input", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell quoted wrapper payload");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const wrapperInput = toolCall.locator(
    '[data-testid="semantic-shell-wrapper-input"]',
  );
  await expect(wrapperInput).toBeVisible({ timeout });
  await expect(wrapperInput).toContainText("/run/current-system/sw/bin/zsh");
  await expect(wrapperInput).toContainText("-lc");
  await expect(wrapperInput).toContainText(
    'program --some-flag -y "hello world"',
  );
  await expect(wrapperInput).toContainText(
    "'program --some-flag -y \"hello world\"'",
  );

  const wrapperPayload = toolCall
    .locator('[data-testid="source-projected-inline"]')
    .first();
  await expect(wrapperPayload).toBeVisible({ timeout });
  await expect(wrapperPayload).toHaveAttribute("data-language", "bash");

  await expect(
    toolCall.locator('[data-testid="semantic-shell-script"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-write"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-read"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-diff"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output-search"]'),
  ).not.toBeVisible();
});

test("semantic shell: mixed-quoted wrapper heredoc stays shell-highlighted", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell mixed quoted wrapper heredoc");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const wrapperInput = toolCall.locator(
    '[data-testid="semantic-shell-wrapper-input"]',
  );
  await expect(wrapperInput).toBeVisible({ timeout });
  await expect(wrapperInput).toContainText("/run/current-system/sw/bin/zsh");
  await expect(wrapperInput).toContainText("<<'EOF'");
  await expect(wrapperInput).toContainText("heredoc body with");
  await expect(wrapperInput).toContainText("quotes");
  await expect(wrapperInput).toContainText("$literal");
  await expect(wrapperInput).toContainText("EOF");

  const wrapperPayload = toolCall
    .locator('[data-testid="source-projected-inline"]')
    .first();
  await expect(wrapperPayload).toBeVisible({ timeout });
  await expect(wrapperPayload).toHaveAttribute("data-language", "bash");
});

test("semantic shell: direct svg heredoc write offers rendered image preview", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell reproduce svg heredoc payload");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });
  await expect(semanticWrite.locator('img[alt="SVG preview"]')).toBeVisible({
    timeout,
  });
});

test("semantic shell: mixed-quoted markdown heredoc renders markdown body", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell mixed quoted markdown heredoc");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });
  await expect(semanticWrite.locator(".markdown h1")).toContainText(
    "Heredoc Markdown Fixture",
  );
  await expect(semanticWrite.locator(".markdown")).toContainText(
    "This file was written by a shell heredoc.",
  );
  await expect(semanticWrite.locator(".markdown")).toContainText(
    'inline code: program --some-flag -y "hello world"',
  );
});

test("semantic shell: mixed-quoted svg heredoc write offers rendered image preview", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell mixed quoted svg heredoc");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });
  await expect(semanticWrite.locator('img[alt="SVG preview"]')).toBeVisible({
    timeout,
  });
});

test("semantic shell: wrapped markdown heredoc renders semantic output with proven boundaries", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell wrapped markdown heredoc");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });
  await expect(semanticWrite).toContainText("bash");
  await expect(semanticWrite).toContainText("-lc");
  await expect(semanticWrite).toContainText("mkdir -p");
  await expect(semanticWrite).toContainText("<<'EOF'");
  await expect(semanticWrite).toContainText("EOF");
  await expect(semanticWrite).toContainText("ls -l");
  await expect(semanticWrite).toContainText("sed -n");

  const semanticOut = toolCall.locator('[data-testid="semantic-shell-output"]');
  await expect(semanticOut).toBeVisible({ timeout });
  await expect(semanticOut.locator(".markdown")).toContainText(
    "Wrapped Markdown",
  );
  await expect(semanticOut.locator(".markdown")).toHaveCount(1);
  await expect(semanticOut).toContainText("-rw");
});

test("semantic shell: wrapped markdown heredoc with directory listing keeps stdout raw", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(
    page,
    "semantic shell wrapped markdown heredoc directory listing",
  );
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const semanticWrite = toolCall.locator(
    '[data-testid="semantic-shell-write"]',
  );
  await expect(semanticWrite).toBeVisible({ timeout });
  await expect(semanticWrite).toContainText("bash");
  await expect(semanticWrite).toContainText("-lc");
  await expect(semanticWrite).toContainText("<<'EOF'");
  await expect(semanticWrite).toContainText("EOF");
  await expect(semanticWrite).toContainText("ls -1");

  await expect(
    toolCall.locator('[data-testid="semantic-shell-output"]'),
  ).not.toBeVisible();
  await expect(
    toolCall.locator('[data-testid="semantic-shell-output-search"]'),
  ).not.toBeVisible();

  await expectExpandedRawResultText(toolCall, "output.md", timeout);
  await expect(toolCall.locator(".tool-result .markdown")).toHaveCount(0);
});

test("semantic shell: dynamic wrapper payload renders as plain shell source", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell rejected dynamic wrapper payload");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  await expect(
    toolCall.locator('[data-testid="semantic-shell-wrapper-input"]'),
  ).not.toBeVisible();
  const sourceTree = toolCall.locator('[data-testid="source-tree-input"]');
  await expect(sourceTree).toBeVisible();
  await expect(sourceTree.locator("pre.source-tree-block")).toHaveText(
    '/run/current-system/sw/bin/zsh -lc "cat $HOME/README.md"',
  );
  await expect(
    sourceTree.locator('.source-tree-rich-block, [data-testid="source-projected-inline"]'),
  ).toHaveCount(0);
});

test("semantic shell: rg structured output keeps per-line prefixes and independent line rendering", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell rg structured");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  const searchRoot = toolCall.locator(
    '[data-testid="semantic-shell-output-search"]',
  );
  await expect(searchRoot).toBeVisible({ timeout });

  const prefixes = searchRoot.locator(
    '[data-testid="semantic-shell-line-prefix"]',
  );
  await expect(prefixes.first()).toBeVisible({ timeout });
  const count = await prefixes.count();
  expect(count).toBeGreaterThanOrEqual(2);
  const first = (await prefixes.first().innerText()).trim();
  expect(first).toMatch(/^\d+:/);
});

test("semantic shell: unsupported rg fallback stays raw", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell rg fallback");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  await expect(
    toolCall.locator('[data-testid="semantic-shell-output-search"]'),
  ).not.toBeVisible();
  await expectExpandedRawResultText(
    toolCall,
    /semantic shell|rg: command not found|rg: not found/,
    timeout,
  );
});

test("semantic shell: sed/printf sections keep delimiter anchors", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell sections");
  const toolCall = await lastShellToolCall(page, agentType, timeout);
  const root = toolCall.locator('[data-testid="semantic-shell-output"]');
  await expect(root).toBeVisible({ timeout });

  await expect(root.getByText("--- section ---")).toHaveCount(1);
  const pieceCount = await root
    .locator(".semantic-shell-structured-piece")
    .count();
  expect(pieceCount).toBeGreaterThanOrEqual(2);

  await page.context().grantPermissions(["clipboard-read", "clipboard-write"], {
    origin: "http://localhost:3940",
  });
  await page.bringToFront();
  const copyButton = root.locator(".semantic-shell-output-toolbar .btn-copy");
  await expect(copyButton).toBeVisible({ timeout });
  const probe = await page.evaluate(async () => {
    await navigator.clipboard.writeText("__cydo_clipboard_probe__");
    return navigator.clipboard.readText();
  });
  expect(probe).toBe("__cydo_clipboard_probe__");
  await copyButton.click({ force: true });
  const expectedClipboard =
    agentType === "claude"
      ? "import {\n\n--- section ---\nimport {"
      : "import {\n\n--- section ---\nimport {\n";
  await expect
    .poll(() => page.evaluate(() => navigator.clipboard.readText()))
    .toBe(expectedClipboard);
});

test("semantic shell: duplicated section delimiters fall back without guessed markdown", async ({
  page,
  agentType,
}) => {
  await enterSession(page);
  const timeout = responseTimeout(agentType);

  await sendMessage(page, "semantic shell sections fallback");
  const toolCall = await lastShellToolCall(page, agentType, timeout);

  await expect(
    toolCall.locator('[data-testid="semantic-shell-output"]'),
  ).not.toBeVisible();
  await expectExpandedRawResultText(toolCall, "section", timeout);
});
