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
  error: TaskSettingsError | null;
}

export function existingTaskSettings(
  overrides: TaskOverrides,
): ExistingTaskSettings {
  return {
    overrides: fieldSync(overrides),
    desiredOverrides: overrides,
    observedOverrides: overrides,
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
