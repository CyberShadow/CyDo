import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import type { AgentType } from "./agent";

type ProviderPart = {
  type?: string;
  text?: string;
};

type ProviderMessage = {
  role?: string;
  content?: string | ProviderPart[];
  parts?: ProviderPart[];
};

type ProviderRequest = {
  stream?: boolean;
  isToolOutput?: boolean;
  isToolResult?: boolean;
  userText?: string | null;
  input?: ProviderMessage[];
  threadId?: string | null;
  messages?: ProviderMessage[];
  contents?: ProviderMessage[];
};

function userTextBlocks({ role, content, parts }: ProviderMessage): string[] {
  if (role !== "user") return [];
  return typeof content === "string"
    ? [content]
    : (content ?? parts ?? []).flatMap(({ type, text }) =>
        text && (type === undefined || type === "input_text" || type === "text")
          ? [text]
          : [],
      );
}

function isNewUserInput(text: string): boolean {
  const input = text.trim();
  return (
    !!input &&
    !input.startsWith("<environment_context>") &&
    !input.startsWith("<system_reminder>") &&
    !input.includes("Conversation summary: previous context compacted.")
  );
}

export function requestPromptReader(prompts: readonly string[]) {
  const priorInputs = new Map<string | null, string[]>();

  return (request: ProviderRequest): string[] => {
    if (
      request.stream === false ||
      // Gemini can carry steers alongside function responses.
      (request.isToolOutput && !request.contents) ||
      request.isToolResult ||
      request.userText?.includes("Initial request / task description:")
    )
      return [];

    // Providers repeat prior turns as context. Count all user content after the
    // latest assistant turn, including several messages coalesced into one call.
    const messages = request.input ?? request.messages ?? request.contents!;
    let start = 0;
    for (const [index, message] of messages.entries())
      if (message.role === "assistant" || message.role === "model")
        start = index + 1;

    if (request.input) {
      // Codex can send a longer version of an interrupted input, with no
      // intervening assistant row. Discount the prefix only if this request
      // carries a new user input after it. Context-only growth is a replay.
      const thread = request.threadId ?? null;
      const previous = priorInputs.get(thread);
      const current = request.input.map((item) => JSON.stringify(item));
      if (
        previous &&
        previous.length < current.length &&
        previous.every((item, index) => item === current[index]) &&
        messages
          .slice(previous.length)
          .flatMap(userTextBlocks)
          .some(isNewUserInput)
      )
        start = Math.max(start, previous.length);
      priorInputs.set(thread, current);
    }

    return messages
      .slice(start)
      .flatMap(userTextBlocks)
      .flatMap((text) =>
        text.includes("Initial request / task description:")
          ? []
          : text
              .split("\n")
              .flatMap((line) =>
                prompts.filter((prompt) => line.trim() === prompt),
              ),
      );
  };
}

export function requestPrompts(agentType: AgentType, ...prompts: string[]) {
  const capture = {
    agy: process.env.MOCK_GEMINI_CAPTURE,
    claude: process.env.MOCK_ANTHROPIC_CAPTURE,
    codex: process.env.MOCK_OPENAI_CAPTURE,
    copilot: "/tmp/copilot-proxy.log",
    opencode: process.env.MOCK_ANTHROPIC_CAPTURE,
    pi: process.env.MOCK_ANTHROPIC_CAPTURE,
  }[agentType];
  assert.ok(capture, `Missing mock API request log for ${agentType}`);
  const read = () =>
    existsSync(capture)
      ? readFileSync(capture, "utf8").split("\n").slice(0, -1)
      : [];
  const offset = read().length;
  return () => {
    const readPrompts = requestPromptReader(prompts);
    return read()
      .slice(offset)
      .flatMap((line): string[] => {
        if (agentType === "copilot") {
          const captured = /chat completions requestMessages=(.+)$/.exec(
            line,
          )?.[1];
          return captured
            ? readPrompts({ messages: JSON.parse(captured) })
            : [];
        }
        const request: ProviderRequest = JSON.parse(line);
        // OpenCode's title worker quotes the prompt in a separate request.
        if (
          agentType === "opencode" &&
          request.messages?.length === 1 &&
          request.messages[0]?.role === "user" &&
          /^Here is the first message of the conversation:\n\n<message>\n[\s\S]*\n<\/message>\n\nReply with only the title\.$/.test(
            request.userText ?? "",
          )
        )
          return [];
        return readPrompts(request);
      });
  };
}
