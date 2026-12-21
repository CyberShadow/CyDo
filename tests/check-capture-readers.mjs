import { readFileSync } from "node:fs";

const bannedPattern =
  /\bMOCK_(?:ANTHROPIC|OPENAI|GEMINI)_CAPTURE\b|copilot-proxy\.log/;

const offenders = process.argv
  .slice(2)
  .filter((file) => bannedPattern.test(readFileSync(file, "utf8")));

if (offenders.length) {
  throw new Error(
    `Use the framed capture readers in web/src/test-support/appendLogs.ts in these integration test sources:\n${offenders.join("\n")}`,
  );
}
