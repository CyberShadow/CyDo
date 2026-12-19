import type { McpServerState, McpServerStatus } from "../generated/protocol";

const states = {
  connected: { label: "Connected", color: "var(--success)" },
  pending: { label: "Pending", color: "var(--warn)" },
  failed: { label: "Failed", color: "var(--error)" },
  needs_auth: { label: "Needs authentication", color: "var(--warn)" },
  disabled: { label: "Disabled", color: "var(--text-dim)" },
  stopped: { label: "Stopped", color: "var(--text-dim)" },
  unknown: { label: "Unknown", color: "var(--text-dim)" },
} satisfies Record<McpServerState, { label: string; color: string }>;

export function McpServerList({
  servers,
  showSessionStart,
}: {
  servers: McpServerStatus[];
  showSessionStart?: boolean;
}) {
  return (
    <>
      {showSessionStart && <div>From session start</div>}
      <ul class="init-detail-list">
        {servers.map((server) => {
          const { label, color } = states[server.state];
          return (
            <li key={server.name}>
              {server.name}
              {server.reserved && " (CyDo task tools)"} ·{" "}
              <span style={{ color }}>
                {label}
                {server.state === "unknown" &&
                  server.native_status &&
                  ` (${server.native_status})`}
              </span>
              {server.error && (
                <div style={{ color: "var(--error)" }}>{server.error}</div>
              )}
            </li>
          );
        })}
      </ul>
    </>
  );
}
