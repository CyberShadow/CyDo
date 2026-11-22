import { readFileSync } from "node:fs";

const bannedPattern =
  /\.message\.assistant-message(?:\s|>|~|\+)*\.text-content\b/;

const offenders = process.argv
  .slice(2)
  .filter((file) => bannedPattern.test(readFileSync(file, "utf8")));

if (offenders.length) {
  throw new Error(
    `Found banned assistant selector pattern "${bannedPattern}" in integration test sources:\n${offenders.join("\n")}`,
  );
}
