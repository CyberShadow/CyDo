import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  anthropicPromptRequest,
  assistantText,
  observeDeliveredOutcomes,
} from "./fixtures";
import { waitsForCydoCalls } from "../lib/agent";

// Codex excluded: asserts the provider prompt channel, while Codex uses a
// user-input fallback (96f53c92).
test("system_prompt_template is sent to the LLM API", { tag: "@no-codex" }, async ({
  page,
  agentType,
}) => {
  const outcomes = observeDeliveredOutcomes(page);
  await enterSession(page);
  const timeout = responseTimeout(agentType);
  const passedResults = page.locator(
    ".tool-result-container .text-content:visible",
    {
      hasText: "context-check-passed",
    },
  );

  const rolePromptMarker = Buffer.from("CYDO_TEST_SYSTEM_PROMPT_MARKER").toString(
    "base64",
  );
  const childSessionMarker = Buffer.from(
    "Every child starts a fresh session and does not inherit this conversation or any other task's conversation.",
  ).toString("base64");

  // agy's results arrive in a system message, not in the Task result.
  const passed = async () =>
    waitsForCydoCalls(agentType)
      ? passedResults.count()
      : outcomes
          .flat()
          .filter((item) => item["summary"] === "context-check-passed").length;

  let passCount = await passed();
  await sendMessage(
    page,
    `call task test_system_prompt check context contains ${rolePromptMarker}`,
  );
  await expect.poll(passed, { timeout }).toBeGreaterThan(
    passCount,
  );

  passCount = await passed();
  await sendMessage(
    page,
    `call task test_system_prompt check context contains ${childSessionMarker}`,
  );
  await expect.poll(passed, { timeout }).toBeGreaterThan(
    passCount,
  );
  if (agentType === "pi") {
    for (const marker of [rolePromptMarker, childSessionMarker]) {
      const request = anthropicPromptRequest((text) =>
        text.includes(`\n\ncheck context contains ${marker}`),
      );
      expect(request.systemTextBlocks.join("\n")).toContain(
        Buffer.from(marker, "base64").toString("utf8"),
      );
    }
  }
});

// Codex only: checks the Codex user-input fallback for task system prompts
// (96f53c92).
test("codex sends task system prompt through user input text", { tag: "@codex-only" }, async ({
  page,
  agentType,
}) => {

  await enterSession(page);

  const rolePromptMarker = Buffer.from("CYDO_TEST_SYSTEM_PROMPT_MARKER").toString(
    "base64",
  );
  const childSessionMarker = Buffer.from(
    "Every child starts a fresh session and does not inherit this conversation or any other task's conversation.",
  ).toString("base64");
  const passedResults = page.locator(
    ".tool-result-container .text-content:visible",
    {
      hasText: "context-check-passed",
    },
  );
  const timeout = responseTimeout(agentType);

  let passCount = await passedResults.count();
  await sendMessage(
    page,
    `call task test_system_prompt check user text contains ${rolePromptMarker}`,
  );
  await expect.poll(() => passedResults.count(), { timeout }).toBeGreaterThan(
    passCount,
  );

  passCount = await passedResults.count();
  await sendMessage(
    page,
    `call task test_system_prompt check user text contains ${childSessionMarker}`,
  );
  await expect.poll(() => passedResults.count(), { timeout }).toBeGreaterThan(
    passCount,
  );
});

// Antigravity only: exercises Gemini's user/model roles and text parts.
test("Gemini mock context checks distinguish user and model roles", { tag: "@agy-only" }, async ({
  page,
}) => {
  await enterSession(page);
  const marker = "gemini-role-check-é";
  const prompt = `Please reply with "${marker}"`;
  await sendMessage(page, prompt);
  await expect(assistantText(page, marker)).toBeVisible();

  const encodedPrompt = Buffer.from(prompt).toString("base64");
  const encodedMarker = Buffer.from(marker).toString("base64");
  await sendMessage(
    page,
    [
      `check context contains user ${encodedPrompt}`,
      `check context contains assistant ${encodedMarker}`,
      `check context omits assistant ${encodedPrompt}`,
    ].join("\n"),
  );
  await expect(assistantText(page, "context-check-passed")).toBeVisible();

  await sendMessage(page, `check context omits assistant ${encodedMarker}`);
  await expect(assistantText(page, "context-check-failed")).toBeVisible();
});
