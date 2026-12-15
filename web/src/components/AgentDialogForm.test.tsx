// @vitest-environment jsdom
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import type { AgentDialogMessage } from "../generated/protocol";
import { ownedRoots } from "../test-support/preactAct";
import { AgentDialogForm } from "./AgentDialogForm";

const roots = ownedRoots();

function mountDialog(
  kind: AgentDialogMessage["kind"],
  options = ["Alpha", "Beta"],
) {
  const root = roots.create();
  const onResponse = vi.fn();
  const dialog: AgentDialogMessage = {
    type: "agent_dialog",
    tid: 7,
    dialog_id: "dialog",
    kind,
    title: "Choose",
    options: kind === "select" ? options : undefined,
    placeholder: kind === "input" ? "Name" : undefined,
  };
  roots.render(
    <AgentDialogForm
      dialog={dialog}
      disabled={false}
      onResponse={onResponse}
    />,
    root,
  );
  return { root, onResponse };
}

function click(root: HTMLElement, label: string) {
  const button = Array.from(root.querySelectorAll("button")).find(
    (button) => button.textContent === label,
  );
  expect(button).toBeDefined();
  void act(() => {
    button!.click();
  });
}

it("offers the exact options and submits the selected value", () => {
  const { root, onResponse } = mountDialog("select");
  expect(
    Array.from(root.querySelectorAll("button"), (button) => button.textContent),
  ).toEqual(["Alpha", "Beta", "Dismiss", "Submit"]);
  expect(root.querySelector("textarea, input")).toBeNull();
  click(root, "Beta");
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "value",
    value: "Beta",
  });
});

it.each([
  ["No", "declined"],
  ["Yes", "confirmed"],
  ["Dismiss", "cancelled"],
])("sends the distinct result for %s", (label, outcome) => {
  const { root, onResponse } = mountDialog("confirm");
  click(root, label);
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome,
  });
});

it("shows the supplied placeholder and submits empty input", () => {
  const { root, onResponse } = mountDialog("input");
  expect(root.querySelector("input")?.placeholder).toBe("Name");
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "value",
    value: "",
  });
});

it.each(["a b", "a  b", "a\tb", ""])("submits option %j verbatim", (value) => {
  const options = ["a b", "a  b", "a\tb", ""];
  const { root, onResponse } = mountDialog("select", options);
  expect(
    Array.from(
      root.querySelectorAll(".ask-option-label"),
      (label) => label.textContent,
    ),
  ).toEqual(["a b", "a  b", "a\tb", "(empty string)"]);
  click(root, value === "" ? "(empty string)" : value);
  click(root, "Submit");
  expect(onResponse).toHaveBeenCalledExactlyOnceWith({
    type: "agent_dialog_response",
    tid: 7,
    dialog_id: "dialog",
    outcome: "value",
    value,
  });
});
