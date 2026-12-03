export type AgentType = "claude" | "codex" | "copilot" | "pi" | "agy";

export function parseTestAgent(agent: string | undefined): AgentType {
  if (
    agent === "claude" ||
    agent === "codex" ||
    agent === "copilot" ||
    agent === "pi" ||
    agent === "agy"
  )
    return agent;
  throw new Error(`Expected claude, codex, copilot, pi, or agy (got ${agent})`);
}

export function supportsMcpCallCorrelation(agent: AgentType) {
  return agent !== "agy";
}
