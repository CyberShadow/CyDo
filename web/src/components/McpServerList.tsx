import { useState } from "preact/hooks";
import type { TaskState } from "../types";
import type {
  McpServerState,
  McpServerStatus,
  McpStatusSnapshot,
} from "../generated/protocol";

const states = {
  connected: { label: "Connected", color: "var(--success)" },
  pending: { label: "Pending", color: "var(--warn)" },
  failed: { label: "Failed", color: "var(--error)" },
  needs_auth: { label: "Needs authentication", color: "var(--warn)" },
  disabled: { label: "Disabled", color: "var(--text-dim)" },
  stopped: { label: "Stopped", color: "var(--text-dim)" },
  unknown: { label: "Unknown", color: "var(--text-dim)" },
} satisfies Record<McpServerState, { label: string; color: string }>;

export interface McpControls {
  rowWrites: TaskState["mcpRowWrites"];
  refreshRefusal?: string;
  reconnectRefusal?: string;
  toggleRefusal?: string;
  refresh?: () => Promise<string | undefined>;
  reconnect?: (server: string) => Promise<string | undefined>;
  toggle?: (server: string, enabled: boolean) => Promise<string | undefined>;
}

export function McpServerList({
  servers,
  showSessionStart,
  snapshot,
  controls,
}: {
  servers: McpServerStatus[];
  showSessionStart?: boolean;
  snapshot?: McpStatusSnapshot | null;
  controls?: McpControls;
}) {
  const [refreshing, setRefreshing] = useState(false);
  const [refreshError, setRefreshError] = useState<{
    snapshot: typeof snapshot;
    message: string;
  }>();
  const rows = snapshot?.servers ?? servers;
  const checked = snapshot?.observed_at
    ? new Date(snapshot.observed_at).toLocaleTimeString([], { hour12: false })
    : null;

  async function refresh() {
    setRefreshing(true);
    setRefreshError(undefined);
    try {
      const error = await controls?.refresh?.();
      if (error) setRefreshError({ snapshot, message: error });
    } finally {
      setRefreshing(false);
    }
  }

  return (
    <>
      {(snapshot || showSessionStart || controls) && (
        <div class="mcp-server-header">
          {snapshot
            ? snapshot.live
              ? checked
                ? `Live · checked ${checked}`
                : "Live"
              : checked
                ? `Not live · last checked ${checked}`
                : "Not live"
            : showSessionStart
              ? "From session start"
              : null}
          {controls && (
            <button
              type="button"
              class="btn btn-background"
              disabled={refreshing || controls.refreshRefusal !== undefined}
              title={controls.refreshRefusal}
              onClick={() => void refresh()}
            >
              Refresh
            </button>
          )}
        </div>
      )}
      {(snapshot?.error ||
        (refreshError?.snapshot === snapshot && refreshError?.message)) && (
        <div style={{ color: "var(--error)" }}>
          {snapshot?.error ?? refreshError?.message}
        </div>
      )}
      <ul class="init-detail-list mcp-server-list">
        {rows.map((server) => {
          const { label, color } = states[server.state];
          const staleRefusal = snapshot?.live
            ? undefined
            : "Refresh MCP server status first";
          const disabled = server.state === "disabled";
          const reconnectRefusal =
            controls?.reconnectRefusal ??
            staleRefusal ??
            (disabled
              ? "Enable this MCP server before reconnecting"
              : undefined);
          const toggleRefusal = controls?.toggleRefusal ?? staleRefusal;
          const write = controls?.rowWrites.get(server.name);
          const pending = !!write && write.error === undefined;
          const error = write?.error;
          return (
            <li key={server.name}>
              <span class="mcp-server-name">
                {server.name}
                {server.reserved && " (CyDo task tools)"}
              </span>
              <div class="mcp-server-state">
                <span class="mcp-server-state-label" style={{ color }}>
                  {label}
                </span>
                {server.state === "unknown" && server.native_status && (
                  <span style={{ color }}> ({server.native_status})</span>
                )}
                {server.error && (
                  <div style={{ color: "var(--error)" }}>{server.error}</div>
                )}
                {error && <div style={{ color: "var(--error)" }}>{error}</div>}
              </div>
              {!server.reserved && controls && (
                <button
                  type="button"
                  class="btn btn-background mcp-server-reconnect"
                  disabled={pending || reconnectRefusal !== undefined}
                  title={reconnectRefusal}
                  onClick={() => void controls.reconnect?.(server.name)}
                >
                  Reconnect
                </button>
              )}
              {!server.reserved && controls && (
                <button
                  type="button"
                  class="btn btn-background mcp-server-toggle"
                  disabled={pending || toggleRefusal !== undefined}
                  title={toggleRefusal}
                  onClick={() => void controls.toggle?.(server.name, disabled)}
                >
                  {disabled ? "Enable" : "Disable"}
                </button>
              )}
            </li>
          );
        })}
      </ul>
      {snapshot?.live &&
        controls &&
        controls.toggleRefusal === undefined &&
        rows.some((row) => !row.reserved) && (
          <p>
            {snapshot.toggle_persistence ??
              "Enable/Disable applies to this agent session only."}
          </p>
        )}
      {snapshot && snapshot.source !== null && (
        <details>
          <summary>Source</summary>
          <pre class="detail-json">
            {JSON.stringify(snapshot.source, null, 2)}
          </pre>
        </details>
      )}
    </>
  );
}
