import type { AgentInfo } from "../useSessionManager";

interface Props {
  agents: readonly AgentInfo[];
  selected: string;
  onChange: (agentName: string) => void;
  disabled?: boolean;
  id?: string;
  className?: string;
  describedBy?: string;
  showConfiguredName?: boolean;
  unlistedSelection?: string;
}

export function AgentPicker({
  agents,
  selected,
  onChange,
  disabled = false,
  id,
  className = "agent-picker",
  describedBy,
  showConfiguredName = false,
  unlistedSelection,
}: Props) {
  if (agents.length === 0 && unlistedSelection === undefined) return null;
  return (
    <select
      class={className}
      id={id}
      aria-describedby={describedBy}
      value={selected}
      disabled={disabled}
      onChange={(e) => {
        if (disabled) return;
        onChange((e.target as HTMLSelectElement).value);
      }}
    >
      {unlistedSelection !== undefined && (
        <option value={selected} disabled>
          {unlistedSelection}
        </option>
      )}
      {agents.map((a) => (
        <option key={a.name} value={a.name} disabled={a.is_available === false}>
          {showConfiguredName && a.display_name && a.display_name !== a.name
            ? `${a.display_name} (${a.name})`
            : a.display_name || a.name}
          {a.is_available === false ? " (not installed)" : ""}
        </option>
      ))}
    </select>
  );
}
