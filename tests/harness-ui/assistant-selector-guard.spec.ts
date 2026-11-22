import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { test, expect } from "../playwright-fixtures";

test("e2e specs do not use raw assistant text-content selector", async () => {
  const files = ["failure", "harness-ui", "ui"].flatMap((dir) =>
    readdirSync(dir)
      .filter(
        (name) =>
          name.endsWith(".spec.ts") && name !== "assistant-selector-guard.spec.ts",
      )
      .map((name) => join(dir, name)),
  );
  const bannedPattern =
    /\.message\.assistant-message(?:\s|>|~|\+)*\.text-content\b/;
  const offenders: string[] = [];

  for (const file of files) {
    const source = readFileSync(file, "utf8");
    if (bannedPattern.test(source)) offenders.push(file);
  }

  expect(
    offenders,
    `Found banned assistant selector pattern "${bannedPattern}" in e2e specs`,
  ).toEqual([]);
});
