import { expect, it } from "vitest";
import { pairForModel } from "./modelEffort";
import type { TaskOverrides, TaskSettingsDefaults } from "./protocol";

const defaults: TaskSettingsDefaults = {
  model_class: "standard",
  model: "standard-model",
  effort: "medium",
  supports_effort: true,
  status_file: false,
  read_only: false,
  allow_native_subagents: false,
  native_subagents_permitted: false,
  unsandboxed_command_execution: "ask",
  isolate_filesystem: true,
  isolate_processes: true,
  isolate_environment: true,
  allow_privileged_overrides: false,
  prompt_template: "",
  system_prompt_template: null,
};
const models = [
  { name: "small", model: "small-model", effort: "low" },
  { name: "concrete", model: "provider/model", effort: "" },
  { name: "native", model: "", effort: "" },
];
const noDefaultEffort = { ...defaults, effort: "" };
const saved = { model_class: "unknown-alias" };

it.each<{
  name: string;
  desired: TaskOverrides;
  liveEffort: string | undefined;
  model: string | null;
  driver?: string;
  defaults: TaskSettingsDefaults;
  expected: TaskOverrides;
}>([
  {
    name: "keeps explicit effort ahead of the alias effort",
    desired: { ...saved, effort: "medium", read_only: true },
    liveEffort: "high",
    model: "small",
    defaults,
    expected: { model_class: "small", effort: "medium", read_only: true },
  },
  {
    name: "uses the new alias effort ahead of the running effort",
    desired: saved,
    liveEffort: "high",
    model: "small",
    defaults,
    expected: { model_class: "small", effort: "low" },
  },
  {
    name: "carries running effort from an unresolved saved model to a custom model",
    desired: saved,
    liveEffort: "high",
    model: "custom-x",
    defaults,
    expected: { model_class: "custom-x", effort: "high" },
  },
  {
    name: "leaves effort unset when no effort is in effect",
    desired: {},
    liveEffort: undefined,
    model: "custom-x",
    defaults: noDefaultEffort,
    expected: { model_class: "custom-x" },
  },
  {
    name: "uses the configured effort when picking Default",
    desired: saved,
    liveEffort: "high",
    model: null,
    defaults,
    expected: { effort: "medium" },
  },
  {
    name: "carries running effort when Default has no effort",
    desired: saved,
    liveEffort: "high",
    model: null,
    defaults: noDefaultEffort,
    expected: { effort: "high" },
  },
  {
    name: "drops running effort when OpenCode Default uses the native model",
    desired: saved,
    liveEffort: "high",
    model: null,
    driver: "opencode",
    defaults: { ...noDefaultEffort, model_class: "", model: "" },
    expected: {},
  },
  {
    name: "drops running effort when an OpenCode alias uses the native model",
    desired: saved,
    liveEffort: "high",
    model: "native",
    driver: "opencode",
    defaults,
    expected: { model_class: "native" },
  },
  {
    name: "carries running effort to a concrete OpenCode alias",
    desired: saved,
    liveEffort: "high",
    model: "concrete",
    driver: "opencode",
    defaults,
    expected: { model_class: "concrete", effort: "high" },
  },
  {
    name: "carries running effort to a custom OpenCode model",
    desired: saved,
    liveEffort: "high",
    model: "provider/custom",
    driver: "opencode",
    defaults,
    expected: { model_class: "provider/custom", effort: "high" },
  },
  {
    name: "drops explicit effort when choosing the native OpenCode default without a running model",
    desired: { ...saved, effort: "high", read_only: true },
    liveEffort: undefined,
    model: null,
    driver: "opencode",
    defaults: { ...noDefaultEffort, model_class: "", model: "" },
    expected: { read_only: true },
  },
])("$name", ({ desired, liveEffort, model, defaults, driver, expected }) => {
  expect(
    pairForModel(desired, liveEffort, model, defaults, models, driver),
  ).toEqual(expected);
});
