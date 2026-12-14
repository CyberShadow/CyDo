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
      request.isToolOutput ||
      request.isToolResult ||
      request.userText?.includes("Initial request / task description:") ||
      request.userText?.startsWith("[SUGGESTION MODE:")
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
