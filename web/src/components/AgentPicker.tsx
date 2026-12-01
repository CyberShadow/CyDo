import type { AgentInfo } from "../useSessionManager";

interface Props {
  agents: readonly AgentInfo[];
  selected: string;
  onChange: (agentName: string) => void;
  disabled?: boolean;
  id?: string;
  className?: string;
  describedBy?: string;
  useConfiguredNames?: boolean;
}

export function AgentPicker({
  agents,
  selected,
  onChange,
  disabled = false,
  id,
  className = "agent-picker",
  describedBy,
  useConfiguredNames = false,
}: Props) {
  if (agents.length === 0) return null;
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
      {agents.map((a) => (
        <option key={a.name} value={a.name} disabled={a.is_available === false}>
          {useConfiguredNames ? a.name : a.display_name || a.name}
          {a.is_available === false ? " (not installed)" : ""}
        </option>
      ))}
    </select>
  );
}
