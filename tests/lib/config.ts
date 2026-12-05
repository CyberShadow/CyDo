import { mkdirSync, readFileSync, writeFileSync } from "fs";
import { join } from "path";
import type { AgentType } from "./agent";

const testConfigBasePath = join(
  typeof __dirname === "string" ? __dirname : join(process.cwd(), "lib"),
  "test-config-base.yaml",
);

/**
 * Prepend the common e2e settings to a complete CyDo config: dev mode (so
 * unknown agent data reaches the post-test assertions) and the explicit
 * child environment.
 *
 * Agent launch clears its environment by default. Every e2e config replacement
 * must retain this fragment instead of relying on the backend's parent env.
 */
export function withTestAgentEnvironment(config: string): string {
  const base = readFileSync(testConfigBasePath, "utf8").trimEnd();
  return base + "\n" + config.trim() + "\n";
}

export function writeTestConfig(path: string, config: string): void {
  writeFileSync(path, withTestAgentEnvironment(config));
}

export const entryAgentPolicyAlternate = "review-agent";

export function entryAgentPolicyConfig(agentType: AgentType): string {
  const workspace = "/tmp/cydo-test-workspace";
  const projectConfig = join(workspace, ".cydo");
  mkdirSync(projectConfig, { recursive: true });
  writeFileSync(
    join(projectConfig, "task-types.yaml"),
    `task_types:
  conversation:
    agent: ${entryAgentPolicyAlternate}
    allowed_agents: [${agentType}, ${entryAgentPolicyAlternate}]
  blank:
    allowed_agents: [${agentType}]
`,
  );

  return `default_agent: ${agentType}
log_level: trace
agents:
  ${agentType}:
    driver: ${agentType}
  ${entryAgentPolicyAlternate}:
    driver: ${agentType}
workspaces:
  local:
    root: ${workspace}
`;
}
