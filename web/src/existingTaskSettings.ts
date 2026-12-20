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
  agentRefusalId?: string;
  desiredAgent: string;
  observedAgent: string;
  taskType: FieldSync<string>;
  desiredTaskType: string;
  observedTaskType: string;
  error: TaskSettingsError | null;
}

export function existingTaskSettings(
  overrides: TaskOverrides,
  agentName: string,
  taskType: string,
): ExistingTaskSettings {
  return {
    overrides: fieldSync(overrides),
    desiredOverrides: overrides,
    observedOverrides: overrides,
    agent: fieldSync(agentName),
    desiredAgent: agentName,
    observedAgent: agentName,
    taskType: fieldSync(taskType),
    desiredTaskType: taskType,
    observedTaskType: taskType,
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

const identities = {
  agent: {
    desired: "desiredAgent",
    observed: "observedAgent",
    errorField: "agent",
  },
  taskType: {
    desired: "desiredTaskType",
    observed: "observedTaskType",
    errorField: "task_type",
  },
} as const;

function identityEditor<Write>(
  key: keyof typeof identities,
  createWrite: (id: string, value: string) => Write,
) {
  const { desired, observed, errorField } = identities[key];
  return {
    change: (state: ExistingTaskSettings, value: string, id: string) => {
      if (!dirty(state[key], value)) return { state };
      return {
        state: {
          ...state,
          [key]: sendField(state[key], id, value),
          [desired]: value,
          error: null,
        },
        write: createWrite(id, value),
      };
    },
    settle: (
      state: ExistingTaskSettings,
      id: string,
      error?: string,
    ): ExistingTaskSettings => {
      const { sync, superseded } = settleField(state[key], id, error);
      if (error === undefined || superseded) return { ...state, [key]: sync };
      return {
        ...state,
        [key]: rebaseField(sync, state[observed]),
        [desired]: state[observed],
        error: { field: errorField, message: error },
      };
    },
    observe: (
      state: ExistingTaskSettings,
      incoming: string,
    ): ExistingTaskSettings => {
      if (incoming === state[observed]) return state;
      const [sync, value] = observeField(
        state[key],
        state[desired],
        incoming,
        state[observed],
        false,
      );
      return { ...state, [key]: sync, [desired]: value, [observed]: incoming };
    },
  };
}

export const {
  change: changeAgent,
  settle: settleAgentField,
  observe: observeAgent,
} = identityEditor("agent", (id, agentName) => ({ id, agentName }));
export function settleAgent(
  state: ExistingTaskSettings,
  id: string,
  error?: string,
) {
  const next = settleAgentField(state, id, error);
  return next.error !== state.error ? { ...next, agentRefusalId: id } : next;
}

export const {
  change: changeTaskType,
  settle: settleTaskType,
  observe: observeTaskType,
} = identityEditor("taskType", (id, taskType) => ({ id, taskType }));
