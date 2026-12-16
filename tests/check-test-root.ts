import { readFileSync, writeFileSync } from "node:fs";
import type { FullConfig, Reporter, Suite, TestCase } from "@playwright/test/reporter";
import { test as root } from "./playwright-fixtures";

type FixtureGroup = { fixtures: Record<string, unknown> };

function isFixtureGroup(group: unknown): group is FixtureGroup {
  return typeof group === "object" && group !== null &&
    "fixtures" in group && typeof group.fixtures === "object" &&
    group.fixtures !== null;
}

function fixtureGroups(value: unknown): FixtureGroup[] | undefined {
  return Array.isArray(value) && value.every(isFixtureGroup) ? value : undefined;
}

function overridesAgentFixtures({ fixtures }: FixtureGroup): boolean {
  return Object.hasOwn(fixtures, "agentType") ||
    Object.hasOwn(fixtures, "validateAgentTags");
}

export default class CheckTestRoot implements Reporter {
  onBegin(_config: FullConfig, suite: Suite): void {
    // In-process Playwright listing retains the TestTypeImpl behind the
    // testType symbol and TestCase._testType. Suite._use holds test.use fixtures.
    const symbol = Object.getOwnPropertySymbols(root).find(
      (key) => key.description === "testType",
    );
    const types = root as unknown as Record<symbol, { fixtures?: unknown }>;
    const rootFixtures = symbol && fixtureGroups(types[symbol]?.fixtures)?.at(-1);
    const violations = new Set<string>();
    const sourceLines = new Map<string, string[]>();

    for (const test of suite.allTests()) {
      const { file, line } = test.location;
      const location = `${file}:${line}`;
      if (test.parent.project()?.name === "harness-ui" &&
          test.tags.some((tag) => /^@(?:(?:claude|codex|copilot|pi|opencode)-only|no-(?:claude|codex|copilot|pi|opencode))$/.test(tag))) {
        let lines = sourceLines.get(file);
        if (!lines) {
          lines = readFileSync(file, "utf8").split("\n");
          sourceLines.set(file, lines);
        }
        if (!/^\s*\/\/\s*\S/.test(lines[line - 2] ?? "")) {
          violations.add(`${location} capability tag requires a reason comment immediately above the test`);
        }
      }

      const type = (test as TestCase & { _testType?: { fixtures?: unknown } })._testType;
      const groups = fixtureGroups(type?.fixtures);
      const localGroups: FixtureGroup[] = [];
      let inspected = true;
      for (let parent = test.parent; parent; parent = parent.parent) {
        const use = fixtureGroups((parent as Suite & { _use?: unknown })._use);
        if (use === undefined) {
          inspected = false;
          break;
        }
        localGroups.push(...use);
      }

      if (!rootFixtures || !overridesAgentFixtures(rootFixtures) || !groups || !inspected) {
        violations.add(`${location} Playwright lineage check could not inspect the test fixtures`);
        continue;
      }

      const index = groups.indexOf(rootFixtures);
      if (index === -1 || groups.slice(index + 1).some(overridesAgentFixtures) ||
          localGroups.some(overridesAgentFixtures)) {
        violations.add(`${location} must use the root Playwright test and its agent fixtures`);
      }
    }
    writeFileSync("test-root-errors", [...violations].join("\n"));
  }
}
