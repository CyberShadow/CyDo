import { test as base } from "@playwright/test";

export type AgentType = "claude" | "codex" | "copilot";

export const test = base.extend<{ validateAgentTags: void }, { agentType: AgentType }>({
  agentType: [
    async ({}, use) => {
      const agentType = process.env.CYDO_TEST_AGENT;
      if (
        agentType !== "claude" &&
        agentType !== "codex" &&
        agentType !== "copilot"
      ) {
        throw new Error(
          `CYDO_TEST_AGENT must be claude, codex, or copilot (got ${agentType})`,
        );
      }
      await use(agentType);
    },
    { scope: "worker", auto: true },
  ],

  validateAgentTags: [
    async ({ agentType }, use, testInfo) => {
      const onlyTags = testInfo.tags.filter((tag) => tag.endsWith("-only"));
      if (
        (onlyTags.length > 0 && !onlyTags.includes(`@${agentType}-only`)) ||
        testInfo.tags.includes(`@no-${agentType}`)
      ) {
        throw new Error(
          `Test "${testInfo.title}" excludes agent ${agentType} via tags: ${testInfo.tags.join(", ")}`,
        );
      }
      await use();
    },
    { auto: true },
  ],
});

export { expect } from "@playwright/test";
