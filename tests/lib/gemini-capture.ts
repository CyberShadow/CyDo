import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

type GeminiRequest = {
  route: "cloud-code";
  userText: string | null;
  isToolOutput: boolean;
  priorUserTextBlocks: string[];
};

export function readGeminiRequests(): GeminiRequest[] {
  const path = process.env.MOCK_GEMINI_CAPTURE;
  assert.ok(path, "Gemini request capture is required");
  const capture = readFileSync(path, "utf8");
  return capture
    .trimEnd()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as GeminiRequest);
}

export function originalGeminiPrompt(prompt: string, fromOffset = 0) {
  const requests = readGeminiRequests();
  const index = requests.findIndex(
    ({ userText, isToolOutput }, index) =>
      index >= fromOffset &&
      !isToolOutput &&
      (userText === prompt ||
        (userText !== null &&
          /^\[SYSTEM: (?:Session start|Task prompt)(?:: [^\]\n]+)?\]/.test(
            userText,
          ) &&
          userText
            .replace(/\n+\[\/SYSTEM\]$/, "")
            .trimEnd()
            .endsWith(`\n${prompt}`))),
  );
  const original = requests[index]?.userText;
  assert.ok(original, `missing initial Gemini request for ${prompt}`);
  return { original, afterInitial: index + 1 };
}

export function belongsToGeminiConversation(
  { userText, priorUserTextBlocks }: GeminiRequest,
  original: string,
) {
  return userText === original || priorUserTextBlocks.includes(original);
}

function conversationRequests(
  original: string,
  fromOffset: number,
  toOffset?: number,
) {
  // One-shot title and suggestion requests quote the prompt in their instructions.
  return readGeminiRequests()
    .slice(fromOffset, toOffset)
    .filter((request) => belongsToGeminiConversation(request, original));
}

export function assertNoRequestBeforePrompt(
  original: string,
  sinceOffset: number,
  label: string,
) {
  assertFirstPrompt(original, sinceOffset, `[SYSTEM: ${label}]`);
}

export function assertFirstPrompt(
  original: string,
  sinceOffset: number,
  prefix: string,
) {
  const [first] = conversationRequests(original, sinceOffset);
  assert.ok(first, `missing Gemini request for ${prefix}`);
  assert.equal(first.isToolOutput, false, `tool follow-up before ${prefix}`);
  assert.ok(
    first.userText?.startsWith(prefix),
    `expected first Gemini request to start with ${prefix}, got ${JSON.stringify(first.userText?.slice(0, 180))}`,
  );
}

export function assertNoRequestWhilePending(
  original: string,
  fromOffset: number,
  toOffset: number,
) {
  const requests = conversationRequests(original, fromOffset, toOffset);
  assert.deepEqual(
    requests.map(({ userText, isToolOutput }) => ({
      userText: userText?.slice(0, 180),
      isToolOutput,
    })),
    [],
    "unexpected Gemini requests while the tool was pending",
  );
}
