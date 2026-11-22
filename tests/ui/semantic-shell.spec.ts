import { test, expect, enterSession, sendMessage, responseTimeout } from "./fixtures";
import { expectExpandedResultContent, toolCallForCommand } from "../harness-ui/semantic-shell-helpers";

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
