export type AgentType = "claude" | "codex" | "copilot" | "pi";

export function parseTestAgent(agent: string | undefined): AgentType {
  if (
    agent === "claude" ||
    agent === "codex" ||
    agent === "copilot" ||
    agent === "pi"
  )
    return agent;
  throw new Error(`Expected claude, codex, copilot, or pi (got ${agent})`);
}
