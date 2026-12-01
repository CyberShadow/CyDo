import { expect, it } from "vitest";
import {
  change,
  changeAgent,
  observeAgent,
  settleAgent,
  existingTaskSettings,
  observe,
  settle,
} from "./existingTaskSettings";

it("writes the full replacement with its correlation ID and retains it after success", () => {
  const initial = existingTaskSettings({ read_only: false }, "claude");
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
  const updated = observe(existingTaskSettings({}, "claude"), overrides);
  expect(updated.desiredOverrides).toEqual(overrides);
  expect(change(updated, { ...overrides }, "duplicate").write).toBeUndefined();
});

it("rolls back a refused edit to the latest server value", () => {
  const edit = change(
    existingTaskSettings({}, "claude"),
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
    existingTaskSettings({}, "claude"),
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
    existingTaskSettings({}, "claude"),
    { effort: "high" },
    "first",
  );
  const second = change(first.state, { effort: "low" }, "second");
  expect(() => settle(second.state, "second")).toThrow(
    "Out-of-order field result",
  );
});

it("restores the observed agent on rejection while retaining a pending override", () => {
  const initial = existingTaskSettings({}, "claude");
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
