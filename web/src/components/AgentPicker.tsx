import type { AgentInfoEntry } from "../useSessionManager";
import type { TaskState } from "../types";

export type PoolSelectionTask = Pick<
  TaskState,
  "status" | "agentBound" | "firstSubmissionAccepted" | "alive" | "resourceKind"
>;

export function canSelectTaskPool(task: PoolSelectionTask) {
  return (
    task.status === "pending" &&
    !task.agentBound &&
    !task.firstSubmissionAccepted &&
    !task.alive &&
    !task.resourceKind
  );
}

export function canReplaceUnavailableAgent(
  agent: AgentInfoEntry | undefined,
  agentBound: boolean,
) {
  return !agentBound && (agent === undefined || agent.pool_members.length > 0);
}

export function taskAgentChoices(
  agents: readonly AgentInfoEntry[],
  driver: string | undefined,
  allowPool: boolean,
  allowAnyDriver = false,
) {
  return agents.filter(
    (agent) =>
      (allowAnyDriver || agent.driver === driver) &&
      (allowPool || !agent.pool_members.length),
  );
}

/** Picker options: hidden entries are never offered; `selected` stays listed so the current value renders. */
export function pickerAgents(
  agents: readonly AgentInfoEntry[],
  selected?: string,
) {
  return agents.filter((agent) => !agent.hidden || agent.name === selected);
}

export interface SavedAgentSelection {
  name: string;
  agent?: AgentInfoEntry;
  notAllowed?: boolean;
}

function agentOptionLabel(agent: AgentInfoEntry, showConfiguredName: boolean) {
  const name =
    showConfiguredName &&
    agent.display_name &&
    agent.display_name !== agent.name
      ? `${agent.display_name} (${agent.name})`
      : agent.display_name || agent.name;
  const poolSize = agent.pool_members.length;
  const availabilitySuffix = {
    available: "",
    not_installed: " (not installed)",
    unavailable: " (unavailable)",
  }[agent.availability];
  return name + (poolSize ? ` — pool of ${poolSize}` : "") + availabilitySuffix;
}

interface Props {
  agents: readonly AgentInfoEntry[];
  selected: string;
  onChange: (agentName: string) => void;
  disabled?: boolean;
  id?: string;
  className?: string;
  ariaLabel?: string;
  describedBy?: string;
  showConfiguredName?: boolean;
  unlistedSelection?: string;
  savedSelection?: SavedAgentSelection;
}

export function AgentPicker({
  agents,
  selected,
  onChange,
  disabled = false,
  id,
  className = "agent-picker",
  ariaLabel,
  describedBy,
  showConfiguredName = false,
  unlistedSelection,
  savedSelection,
}: Props) {
  const hasOption = (name: string) =>
    agents.some((agent) => agent.name === name);
  const selectedIsListed = hasOption(selected);
  const placeholder =
    savedSelection && !hasOption(savedSelection.name)
      ? {
          value: savedSelection.name,
          label:
            (savedSelection.agent
              ? agentOptionLabel(savedSelection.agent, showConfiguredName)
              : savedSelection.name) +
            (savedSelection.notAllowed ? " (not allowed)" : ""),
        }
      : undefined;
  const unlistedLabel =
    !selectedIsListed && (!savedSelection || !selected)
      ? unlistedSelection
      : undefined;
  const value =
    selectedIsListed || unlistedLabel !== undefined
      ? selected
      : (savedSelection?.name ?? selected);
  const options = pickerAgents(agents, value);
  if (options.length === 0 && !placeholder && unlistedLabel === undefined)
    return null;
  const selectedAgent = agents.find((agent) => agent.name === value);
  const selectedPool = selectedAgent?.pool_members.length
    ? selectedAgent
    : undefined;
  return (
    <>
      <select
        class={className}
        id={id}
        aria-label={ariaLabel}
        aria-describedby={describedBy}
        title={
          selectedPool && agentOptionLabel(selectedPool, showConfiguredName)
        }
        value={value}
        disabled={disabled}
        onChange={(e) => {
          if (disabled) return;
          onChange((e.target as HTMLSelectElement).value);
        }}
      >
        {unlistedLabel !== undefined && (
          <option value={selected} disabled>
            {unlistedLabel}
          </option>
        )}
        {placeholder && (
          <option value={placeholder.value} disabled>
            {placeholder.label}
          </option>
        )}
        {options.map((agent) => {
          const label = agentOptionLabel(agent, showConfiguredName);
          return (
            <option
              key={agent.name}
              value={agent.name}
              disabled={agent.availability !== "available" || agent.hidden}
              title={
                agent.unavailable_reason ??
                (agent.pool_members.length ? label : undefined)
              }
            >
              {label}
            </option>
          );
        })}
      </select>
      {selectedAgent?.unavailable_reason && (
        <span class="task-settings-note agent-picker-unavailable-reason">
          {selectedAgent.unavailable_reason}
        </span>
      )}
      {selectedPool && (
        <span class="task-settings-note agent-picker-pool-status">
          Pool of {selectedPool.pool_members.length} · assigned at first message
        </span>
      )}
    </>
  );
}
