import { readMockCapture } from "../../web/src/test-support/appendLogs";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  assistantText,
  responseTimeout,
} from "./fixtures";

// Empirical finding (probed the real `claude` CLI against the mock Anthropic
// API with and without `--effort`): the resolved effort reaches the outbound
// POST /v1/messages request body as `output_config.effort` — not `thinking`,
// which stays `{"type":"adaptive","display":"omitted"}` regardless of the
// flag. `output_config.effort` defaults to "high" when `--effort` is absent,
// so this spec configures claude's `large` alias to a non-default value
// ("low") — asserting the default "high" would pass even if `--effort` were
// never appended to argv. CyDo's title request on the unconfigured `small`
// model class also quotes the probe text, so a substring match alone would
// pick up whichever request lands first. Both drivers prefix the session
// turn's request with CyDo's "Session start: agentic" system message (see
// `known_messages.d`, `KnownSystemMessageKind.sessionStart`). The predicate
// matches that prefix to identify the session turn.
type AnthropicCaptureRecord = {
  path: string;
  model: string;
  userText: string | null;
  isToolResult: boolean;
  effort: string | null;
};

type OpenAICaptureRecord = {
  path: string;
  model: string;
  userText: string | null;
  isToolOutput: boolean;
  reasoningEffort: string | null;
};

function isSessionTurnRecord(userText: string | null): boolean {
  return userText?.startsWith("[SYSTEM: Session start:") ?? false;
}

// Codex only: inspects the Codex outbound Responses request (410267c0).
test(
  "Codex per-model-class effort reaches the outbound Responses API request",
  { tag: "@codex-only" },
  async ({ page, agentType }) => {
    const probeText = "model effort e2e probe codex";
    const initialCount = readMockCapture<OpenAICaptureRecord>("openai").length;

    await enterSession(page);
    await sendMessage(page, probeText);
    await expect(assistantText(page, probeText)).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    await expect
      .poll(
        () =>
          readMockCapture<OpenAICaptureRecord>("openai")
            .slice(initialCount)
            .find((record) => isSessionTurnRecord(record.userText))
            ?.reasoningEffort ?? null,
        { timeout: responseTimeout(agentType) },
      )
      .toBe("high");
  },
);

// Claude-only: asserts the Claude CLI's outbound Anthropic Messages API
// request.
test(
  "Claude per-model-class effort reaches the outbound Messages API request",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const probeText = "model effort e2e probe claude";
    const initialCount =
      readMockCapture<AnthropicCaptureRecord>("anthropic").length;

    await enterSession(page);
    await sendMessage(page, probeText);
    await expect(assistantText(page, probeText)).toBeVisible({
      timeout: responseTimeout(agentType),
    });

    await expect
      .poll(
        () =>
          readMockCapture<AnthropicCaptureRecord>("anthropic")
            .slice(initialCount)
            .find((record) => isSessionTurnRecord(record.userText))?.effort ??
          null,
        { timeout: responseTimeout(agentType) },
      )
      .toBe("low");
  },
);
