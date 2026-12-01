import { equalOverrides, type TaskSettingsError } from "./draftReconciler";
import {
  dirty,
  fieldSync,
  observeField,
  rebaseField,
  sendField,
  settleField,
  type FieldSync,
} from "./fieldSync";
import type { TaskOverrides } from "./protocol";

export interface ExistingTaskSettings {
  overrides: FieldSync<TaskOverrides>;
  desiredOverrides: TaskOverrides;
  observedOverrides: TaskOverrides;
  agent: FieldSync<string>;
  desiredAgent: string;
  observedAgent: string;
  error: TaskSettingsError | null;
}

export function existingTaskSettings(
  overrides: TaskOverrides,
  agentName: string,
): ExistingTaskSettings {
  return {
    overrides: fieldSync(overrides),
    desiredOverrides: overrides,
    observedOverrides: overrides,
    agent: fieldSync(agentName),
    desiredAgent: agentName,
    observedAgent: agentName,
    error: null,
  };
}

export function change(
  state: ExistingTaskSettings,
  value: TaskOverrides,
  id: string,
) {
  if (!dirty(state.overrides, value, equalOverrides)) return { state };
  return {
    state: {
      ...state,
      overrides: sendField(state.overrides, id, value),
      desiredOverrides: value,
      error: null,
    },
    write: { id, overrides: value },
  };
}

export function settle(
  state: ExistingTaskSettings,
  id: string,
  error?: string,
  errorField?: string,
): ExistingTaskSettings {
  const { sync, superseded } = settleField(state.overrides, id, error);
  if (error === undefined || superseded) return { ...state, overrides: sync };
  return {
    ...state,
    overrides: rebaseField(sync, state.observedOverrides),
    desiredOverrides: state.observedOverrides,
    error: { field: errorField, message: error },
  };
}

export function observe(
  state: ExistingTaskSettings,
  incoming: TaskOverrides,
): ExistingTaskSettings {
  if (equalOverrides(incoming, state.observedOverrides)) return state;
  const [overrides, desiredOverrides] = observeField(
    state.overrides,
    state.desiredOverrides,
    incoming,
    state.observedOverrides,
    false,
    equalOverrides,
  );
  return { ...state, overrides, desiredOverrides, observedOverrides: incoming };
}

export function changeAgent(
  state: ExistingTaskSettings,
  value: string,
  id: string,
) {
  if (!dirty(state.agent, value)) return { state };
  return {
    state: {
      ...state,
      agent: sendField(state.agent, id, value),
      desiredAgent: value,
      error: null,
    },
    write: { id, agentName: value },
  };
}

export function settleAgent(
  state: ExistingTaskSettings,
  id: string,
  error?: string,
): ExistingTaskSettings {
  const { sync, superseded } = settleField(state.agent, id, error);
  if (error === undefined || superseded) return { ...state, agent: sync };
  return {
    ...state,
    agent: rebaseField(sync, state.observedAgent),
    desiredAgent: state.observedAgent,
    error: { field: "agent", message: error },
  };
}

export function observeAgent(
  state: ExistingTaskSettings,
  incoming: string,
): ExistingTaskSettings {
  if (incoming === state.observedAgent) return state;
  const [agent, desiredAgent] = observeField(
    state.agent,
    state.desiredAgent,
    incoming,
    state.observedAgent,
    false,
  );
  return { ...state, agent, desiredAgent, observedAgent: incoming };
}
