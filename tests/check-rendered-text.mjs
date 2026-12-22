import { readFileSync } from "node:fs";

const bannedPattern = /\.(?:innerText|allInnerTexts)\(/;

const offenders = process.argv
  .slice(2)
  .filter((file) => bannedPattern.test(readFileSync(file, "utf8")));

if (offenders.length) {
  throw new Error(
    `Chromium returns '' for rows skipped by content-visibility. Use toHaveText, toContainText or textContent() in these integration test sources:\n${offenders.join("\n")}`,
  );
}
