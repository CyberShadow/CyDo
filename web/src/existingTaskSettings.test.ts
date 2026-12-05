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
