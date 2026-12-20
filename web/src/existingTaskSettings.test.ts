/** @vitest-environment jsdom */
import { h } from "preact";
import { act } from "preact/test-utils";
import { TaskSettingsForm } from "./components/TaskSettingsForm";
import type { TaskSettingsDefaults } from "./protocol";
import { agentInfoEntry } from "./testFixtures/controlMessages";
import { ownedRoots } from "./test-support/preactAct";
import { expect, it } from "vitest";
import {
  change,
  changeAgent,
  changeTaskType,
  observeAgent,
  observeTaskType,
  settleAgent,
  settleTaskType,
  existingTaskSettings,
  observe,
  settle,
} from "./existingTaskSettings";

it("writes the full replacement with its correlation ID and retains it after success", () => {
  const initial = existingTaskSettings({ read_only: false }, "claude", "blank");
  expect(change(initial, { read_only: false }, "unchanged")).toEqual({
    state: initial,
  });

  const overrides = { read_only: false, model_class: "custom-model" };
  const edit = change(initial, overrides, "model");
  expect(edit.write).toEqual({ id: "model", overrides });
  expect(edit.state.desiredOverrides).toEqual(overrides);
  const accepted = settle(edit.state, "model");
  expect(accepted.desiredOverrides).toEqual(overrides);
  expect(accepted.error).toBeNull();
  expect(change(accepted, { ...overrides }, "duplicate").write).toBeUndefined();
});

it("adopts a peer update when no write is pending", () => {
  const overrides = { effort: "high" };
  const updated = observe(
    existingTaskSettings({}, "claude", "blank"),
    overrides,
  );
  expect(updated.desiredOverrides).toEqual(overrides);
  expect(change(updated, { ...overrides }, "duplicate").write).toBeUndefined();
});

it("rolls back a refused edit to the latest server value", () => {
  const edit = change(
    existingTaskSettings({}, "claude", "blank"),
    { model_class: "mine" },
    "model",
  );
  const peer = { effort: "high" };
  const observed = observe(edit.state, peer);
  expect(observed.desiredOverrides).toEqual({ model_class: "mine" });

  const rejected = settle(
    observed,
    "model",
    "Model was refused",
    "model_class",
  );
  expect(rejected.desiredOverrides).toEqual(peer);
  expect(rejected.error).toEqual({
    field: "model_class",
    message: "Model was refused",
  });
  expect(change(rejected, { ...peer }, "duplicate").write).toBeUndefined();
  expect(
    change(rejected, { ...peer, model_class: "retry" }, "retry").state.error,
  ).toBeNull();
});

it("keeps a newer edit when an older write is refused", () => {
  const first = change(
    existingTaskSettings({}, "claude", "blank"),
    { model_class: "first" },
    "first",
  );
  const latest = { model_class: "latest" };
  const second = change(first.state, latest, "second");
  const superseded = settle(second.state, "first", "First model was refused");
  expect(superseded.desiredOverrides).toEqual(latest);
  expect(superseded.error).toBeNull();
  expect(settle(superseded, "second").desiredOverrides).toEqual(latest);
});

it("rejects receipts that arrive out of order", () => {
  const first = change(
    existingTaskSettings({}, "claude", "blank"),
    { effort: "high" },
    "first",
  );
  const second = change(first.state, { effort: "low" }, "second");
  expect(() => settle(second.state, "second")).toThrow(
    "Out-of-order field result",
  );
});

it("restores the observed agent on rejection while retaining a pending override", () => {
  const initial = existingTaskSettings({}, "claude", "blank");
  expect(changeAgent(initial, "claude", "duplicate").write).toBeUndefined();
  const editing = change(initial, { effort: "high" }, "effort").state;
  const { state, write } = changeAgent(editing, "alternate", "agent");
  expect(write).toEqual({ id: "agent", agentName: "alternate" });
  expect(state.desiredAgent).toBe("alternate");
  const rejected = settleAgent(state, "agent", "Different history root");
  expect(rejected.desiredAgent).toBe("claude");
  expect(rejected.error).toEqual({
    field: "agent",
    message: "Different history root",
  });
  expect(rejected.overrides).toBe(editing.overrides);
  expect(observeAgent(rejected, "peer").desiredAgent).toBe("peer");
});

it("writes a changed task type and keeps it after acceptance", () => {
  const initial = existingTaskSettings({}, "claude", "blank");
  expect(changeTaskType(initial, "blank", "duplicate").write).toBeUndefined();
  const { state, write } = changeTaskType(initial, "write_mode", "type");
  expect(write).toEqual({ id: "type", taskType: "write_mode" });
  expect(state.desiredTaskType).toBe("write_mode");
  const accepted = settleTaskType(state, "type");
  expect(accepted.desiredTaskType).toBe("write_mode");
  expect(accepted.error).toBeNull();
});

it("restores the latest observed type when the write is rejected", () => {
  const initial = existingTaskSettings({}, "claude", "blank");
  const pending = changeTaskType(initial, "write_mode", "type").state;
  const observed = observeTaskType(pending, "conversation");
  expect(observed.desiredTaskType).toBe("write_mode");
  const rejected = settleTaskType(
    observed,
    "type",
    "End the task to change type",
  );
  expect(rejected.desiredTaskType).toBe("conversation");
  expect(rejected.error).toEqual({
    field: "task_type",
    message: "End the task to change type",
  });
  expect(observeTaskType(rejected, "blank").desiredTaskType).toBe("blank");
});

it("keeps a newer type selection when an earlier write is refused", () => {
  const initial = existingTaskSettings({}, "claude", "blank");
  const first = changeTaskType(initial, "write_mode", "first").state;
  const second = changeTaskType(first, "conversation", "second").state;
  const superseded = settleTaskType(second, "first", "Refused");
  expect(superseded.error).toBeNull();
  expect(superseded.desiredTaskType).toBe("conversation");
  expect(settleTaskType(superseded, "second").desiredTaskType).toBe(
    "conversation",
  );
});

const roots = ownedRoots();

it("shows the status file override and restores the inherited default on reset", async () => {
  const root = roots.create();
  const defaults: TaskSettingsDefaults = {
    model_class: "large",
    model: "test-model",
    effort: "medium",
    supports_effort: true,
    read_only: false,
    status_file: true,
    allow_native_subagents: false,
    native_subagents_permitted: false,
    unsandboxed_command_execution: "ask",
    isolate_filesystem: true,
    isolate_processes: true,
    isolate_environment: true,
    allow_privileged_overrides: false,
    prompt_template: "First template",
    system_prompt_template: null,
  };
  const agent = agentInfoEntry({
    name: "claude",
    driver: "claude",
    availability: "available",
  });
  let state = existingTaskSettings({ read_only: true }, "claude", "blank");
  let write: ReturnType<typeof change>["write"];
  const render = () => {
    roots.render(
      h(TaskSettingsForm, {
        mode: "existing",
        defaults,
        agent,
        overrides: state.desiredOverrides,
        alive: false,
        errors: [],
        onOverridesChange(overrides) {
          ({ state, write } = change(state, overrides, "status-file"));
        },
      }),
      root,
    );
  };
  const checkbox = () => {
    const control = [...root.querySelectorAll("label")].find(
      (label) => label.textContent.trim() === "Status file",
    )?.control;
    expect(control).toBeInstanceOf(HTMLInputElement);
    const input = control as HTMLInputElement;
    expect(input.type).toBe("checkbox");
    return input;
  };
  const reset = () =>
    root.querySelector<HTMLButtonElement>('[aria-label="Reset Status file"]');

  render();
  expect(checkbox().checked).toBe(true);
  expect(reset()).toBeNull();

  await act(() => {
    checkbox().click();
  });
  expect(write).toEqual({
    id: "status-file",
    overrides: { read_only: true, status_file: false },
  });
  state = settle(state, "status-file");
  render();
  expect(checkbox().checked).toBe(false);

  await act(() => {
    reset()!.click();
  });
  expect(write).toEqual({ id: "status-file", overrides: { read_only: true } });
  render();
  expect(checkbox().checked).toBe(true);
  expect(reset()).toBeNull();
});
