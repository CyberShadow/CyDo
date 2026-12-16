export type AgentType = "claude" | "codex" | "copilot" | "pi" | "agy" | "opencode";

export function parseTestAgent(agent: string | undefined): AgentType {
  if (
    agent === "claude" ||
    agent === "codex" ||
    agent === "copilot" ||
    agent === "pi" ||
    agent === "agy" ||
    agent === "opencode"
  )
    return agent;
  throw new Error(`Expected claude, codex, copilot, pi, agy, or opencode (got ${agent})`);
}

export function supportsMcpCallCorrelation(agent: AgentType) {
  return agent !== "agy" && agent !== "opencode";
}
