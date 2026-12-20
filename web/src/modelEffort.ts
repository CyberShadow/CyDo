import type {
  ModelChoice,
  TaskOverrides,
  TaskSettingsDefaults,
} from "./protocol";

export function inheritedEffort(
  modelClass: string | null | undefined,
  defaults: TaskSettingsDefaults,
  models: readonly ModelChoice[],
): string {
  return modelClass == null
    ? defaults.effort
    : (models.find(({ name }) => name === modelClass)?.effort ?? "");
}

export function effectiveEffort(
  overrides: TaskOverrides,
  defaults: TaskSettingsDefaults,
  models: readonly ModelChoice[],
): string {
  return (
    overrides.effort ?? inheritedEffort(overrides.model_class, defaults, models)
  );
}

export function pairForModel(
  desired: TaskOverrides,
  liveEffort: string | undefined,
  modelClass: string | null,
  defaults: TaskSettingsDefaults,
  models: readonly ModelChoice[],
  driver: string | undefined,
): TaskOverrides {
  const pair = { ...desired };
  if (modelClass === null) delete pair.model_class;
  else pair.model_class = modelClass;
  const target =
    modelClass === null
      ? defaults
      : models.find(({ name }) => name === modelClass);
  const targetModel = target?.model ?? modelClass;
  if (!defaults.supports_effort || (driver === "opencode" && !targetModel)) {
    delete pair.effort;
  } else if (pair.effort == null && liveEffort !== undefined) {
    const effort = target?.effort || liveEffort;
    if (effort) pair.effort = effort;
  }
  return pair;
}
