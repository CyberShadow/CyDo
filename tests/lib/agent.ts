export type AgentType = "claude" | "codex" | "copilot";

export function parseTestAgent(agent: string | undefined): AgentType {
  if (agent === "claude" || agent === "codex" || agent === "copilot")
    return agent;
  throw new Error(`Expected claude, codex, or copilot (got ${agent})`);
}
