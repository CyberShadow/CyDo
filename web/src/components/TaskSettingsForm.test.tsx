/** @vitest-environment jsdom */
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import type { ComponentProps } from "preact";
import { ownedRoots } from "../test-support/preactAct";
import { TaskSettingsForm } from "./TaskSettingsForm";

const roots = ownedRoots();
const taskDefaults = (gate = false) => ({
  model_class: "large",
  model: "test-model",
  effort: "medium",
  supports_effort: true,
  read_only: false,
  allow_native_subagents: false,
  native_subagents_permitted: false,
  unsandboxed_command_execution: "ask",
  isolate_filesystem: true,
  isolate_processes: true,
  isolate_environment: true,
  allow_privileged_overrides: gate,
  prompt_template: "First template",
  system_prompt_template: "System template",
});
const defaults = taskDefaults();
const isolation = ["Filesystem", "Processes", "Environment"];

function mount(props: Partial<ComponentProps<typeof TaskSettingsForm>> = {}) {
  const root = roots.create();
  const onOverridesChange = vi.fn();
  const render = (current: typeof props) => {
    roots.render(
      <TaskSettingsForm
        defaults={defaults}
        overrides={{}}
        agent={{ name: "claude", driver: "claude", supports_effort: true }}
        title=""
        mode="draft"
        errors={[]}
        alive={false}
        onTitleChange={vi.fn()}
        onOverridesChange={onOverridesChange}
        {...current}
      />,
      root,
    );
  };
  render(props);
  const label = (text: string) =>
    [...root.querySelectorAll("label")].find((label) =>
      label.textContent.trim().startsWith(text),
    );
  return {
    root,
    render,
    label,
    input: (text: string) => label(text)!.querySelector("input")!,
    button: (text: string) =>
      [...root.querySelectorAll("button")].find(
        (button) =>
          button.textContent === text ||
          button.getAttribute("aria-label") === text,
      ),
    onOverridesChange,
  };
}

it("marks a U+FEFF-only title as modified and resettable", async () => {
  const title = "\ufeff";
  const onTitleChange = vi.fn();
  const { input, button } = mount({ title, onTitleChange });
  expect(input("Title").value).toBe(title);
  const reset = button("Reset Title")!;
  expect(reset.parentElement?.textContent).toContain("modified");
  expect(reset.textContent).toBe("↺");
  await act(() => {
    reset.click();
  });
  expect(onTitleChange).toHaveBeenCalledExactlyOnceWith("");
});

it("shows an inherited effort without a reset action", () => {
  const { root, input, button } = mount();
  expect(input("Effort").value).toBe("medium");
  expect(root.textContent).toContain("Default (medium)");
  expect(button("Reset Effort")).toBeUndefined();
});

it("marks an explicit effort as modified and resets only that key", async () => {
  const { root, button, onOverridesChange } = mount({
    overrides: { effort: "medium", model_class: "custom-model" },
  });
  expect(root.textContent).not.toContain("Default (medium)");
  expect(button("Reset Effort")!.parentElement!.textContent).toContain(
    "modified",
  );
  await act(() => {
    button("Reset Effort")!.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "custom-model",
  });
});

it("stores an effort edited to the default value", async () => {
  const { input, onOverridesChange } = mount({ overrides: { effort: "high" } });
  const effort = input("Effort");
  await act(() => {
    effort.value = defaults.effort;
    effort.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    effort: defaults.effort,
  });
});

it("resets the custom model selector to its inherited choice", async () => {
  const { label, root, button, render, onOverridesChange } = mount({
    overrides: { model_class: "custom-model" },
  });
  const select = label("Model")!.querySelector("select")!;
  await act(() => {
    select.value = "custom";
    select.dispatchEvent(new Event("change", { bubbles: true }));
  });
  await act(() => {
    button("Reset Model")!.click();
    render({ overrides: {} });
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
  expect(select.value).toBe("default");
  expect(root.querySelector('[aria-label="Custom model"]')).toBeNull();
});

it("keeps only stored isolation rows visible with the gate off", () => {
  const { input, label, button } = mount({
    overrides: { isolate_filesystem: false },
  });
  expect(input("Filesystem").checked).toBe(false);
  expect(input("Filesystem").disabled).toBe(true);
  expect(button("Reset Filesystem")?.disabled).toBe(false);
  expect(label("Processes")).toBeUndefined();
  expect(label("Environment")).toBeUndefined();
});

it("keeps the first-message template out of existing-task settings", () => {
  const { button, root } = mount({
    mode: "existing",
    defaults: taskDefaults(true),
    overrides: { prompt_template: "Stored first message" },
  });
  expect(button("First message")).toBeUndefined();
  expect(button("Reset template")).toBeUndefined();
  expect(root.textContent).not.toContain("Stored first message");
});

it("hides effort for Copilot", () => {
  const { label } = mount({
    agent: { name: "copilot", driver: "copilot", supports_effort: false },
  });
  expect(label("Effort")).toBeUndefined();
});

it("shows stored effort with a reset when the agent does not support it", async () => {
  const { input, button, onOverridesChange } = mount({
    agent: { name: "copilot", driver: "copilot", supports_effort: false },
    overrides: { effort: "high", model_class: "custom" },
  });
  expect(input("Effort").value).toBe("high");
  expect(input("Effort").disabled).toBe(true);
  const reset = button("Reset Effort")!;
  expect(reset.parentElement!.textContent).toContain("modified");
  expect(reset.disabled).toBe(false);
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "custom",
  });
});

it("disables native subagents without permission", () => {
  const { input } = mount();
  expect(input("Native subagents").disabled).toBe(true);
});

it("keeps a read-only task type checked and locked when loosening is disallowed", () => {
  const { input } = mount({ defaults: { ...defaults, read_only: true } });
  expect(input("Read-only").checked).toBe(true);
  expect(input("Read-only").disabled).toBe(true);
});

it.each([
  ["Read-only", { read_only: false }, false],
  ["Native subagents", { allow_native_subagents: true }, true],
] as const)(
  "shows and allows resetting a blocked %s override",
  async (field, overrides, checked) => {
    const { input, button, onOverridesChange } = mount({
      defaults: {
        ...defaults,
        read_only: true,
        allow_privileged_overrides: false,
      },
      overrides,
    });
    expect(input(field).checked).toBe(checked);
    expect(input(field).disabled).toBe(true);
    const reset = button(`Reset ${field}`)!;
    expect(reset.disabled).toBe(false);
    expect(reset.textContent).toBe("↺");
    expect(reset.parentElement!.textContent).toContain("modified");
    await act(() => {
      reset.click();
    });
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
  },
);

it.each([
  ["no", ["default", "no"]],
  ["ask", ["default", "no", "ask"]],
  ["yes", ["default", "no", "ask", "yes"]],
] as const)(
  "limits unsandboxed commands to %s when loosening is disallowed",
  (baseline, expected) => {
    const { label } = mount({
      defaults: { ...defaults, unsandboxed_command_execution: baseline },
    });
    const select = label("Unsandboxed commands")!.querySelector("select")!;
    expect([...select.options].map(({ value }) => value)).toEqual(expected);
  },
);

it("renders a saved verdict above the gate-off baseline as disabled", () => {
  const { label } = mount({
    defaults: { ...defaults, unsandboxed_command_execution: "ask" },
    overrides: { unsandboxed_command_execution: "yes" },
  });
  const select = label("Unsandboxed commands")!.querySelector("select")!;
  expect(
    [...select.options].map(({ value, disabled }) => [value, disabled]),
  ).toEqual([
    ["default", false],
    ["no", false],
    ["ask", false],
    ["yes", true],
  ]);
  expect(select.value).toBe("yes");
});

it("hides the isolation switches when loosening is disallowed", () => {
  const { label } = mount();
  for (const field of isolation) expect(label(field)).toBeUndefined();
});

it("shows that the sandbox is disabled when all isolation switches are off", () => {
  const { root, input } = mount({
    defaults: taskDefaults(true),
    overrides: {
      isolate_filesystem: false,
      isolate_processes: false,
      isolate_environment: false,
    },
  });
  for (const field of isolation) {
    expect(input(field).checked).toBe(false);
    expect(input(field).disabled).toBe(false);
  }
  expect(root.textContent).toContain("Sandbox disabled");
});

it("shows the rendered first message and system prompt on their respective tabs", async () => {
  const { root, button } = mount({
    prompts: {
      type: "task_prompts",
      tid: 71,
      first_message: { outcome: "rendered", text: "Rendered first message" },
      system_prompt: { outcome: "rendered", text: "Rendered system prompt" },
      first_message_template: "First template",
      system_prompt_template: "System template",
    },
  });
  expect(root.querySelector("pre")?.textContent).toBe("Rendered first message");
  expect(button("First message")?.getAttribute("aria-pressed")).toBe("true");
  expect(button("System prompt")?.getAttribute("aria-pressed")).toBe("false");
  await act(() => {
    button("System prompt")!.click();
  });
  expect(root.querySelector("pre")?.textContent).toBe("Rendered system prompt");
  expect(button("First message")?.getAttribute("aria-pressed")).toBe("false");
  expect(button("System prompt")?.getAttribute("aria-pressed")).toBe("true");
});

it("keeps preview and resets a stored template while editing is gated", async () => {
  const { button, root, onOverridesChange } = mount({
    overrides: { prompt_template: "stored" },
  });
  expect(button("Edit template")).toBeUndefined();
  expect(root.querySelector("textarea")).toBeNull();
  expect(button("Preview")).toBeDefined();
  expect(button("System prompt")).toBeDefined();
  expect(button("First message")).toBeDefined();
  const reset = button("Reset template")!;
  expect(reset.parentElement!.textContent).toContain("modified");
  expect(reset.disabled).toBe(false);
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
});

it("marks Preview and Edit template as selected in turn", async () => {
  const { button } = mount({ defaults: taskDefaults(true) });
  expect(button("Preview")?.getAttribute("aria-pressed")).toBe("true");
  expect(button("Edit template")?.getAttribute("aria-pressed")).toBe("false");
  await act(() => {
    button("Edit template")!.click();
  });
  expect(button("Preview")?.getAttribute("aria-pressed")).toBe("false");
  expect(button("Edit template")?.getAttribute("aria-pressed")).toBe("true");
});

it("exposes editing with the privileged gate enabled and renders all errors", () => {
  const { button, root } = mount({
    defaults: taskDefaults(true),
    errors: [
      { message: "Title was refused" },
      { message: "Overrides were refused" },
    ],
  });
  expect(button("Edit template")).toBeDefined();
  expect(
    [...root.querySelectorAll('[role="alert"]')].map(
      (alert) => alert.textContent,
    ),
  ).toEqual(["Title was refused", "Overrides were refused"]);
});

it("shows and resets carried isolation while the gate is off", async () => {
  const { input, button, onOverridesChange } = mount({
    overrides: { isolate_processes: false },
  });
  expect(input("Processes").disabled).toBe(true);
  expect(input("Processes").checked).toBe(false);
  const reset = button("Reset Processes")!;
  expect(reset.disabled).toBe(false);
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
});

it("attributes the shared worktree refusal to Read-only", () => {
  const { root, input } = mount({
    defaults: taskDefaults(true),
    errors: [
      {
        field: "read_only",
        message: "A shared worktree cannot be made writable.",
      },
    ],
  });
  const alert = root.querySelector('[role="alert"]');
  expect(alert?.parentElement?.contains(input("Read-only"))).toBe(true);
  expect(alert?.textContent).toBe("A shared worktree cannot be made writable.");
});

it("preserves the server diagnostic payload beside the attributed field", () => {
  const message =
    "First message template: Unknown template variable: read_only";
  const { root } = mount({
    defaults: taskDefaults(true),
    errors: [{ field: "prompt_template", message }],
  });
  const alert = root.querySelector('[role="alert"]');
  expect(alert?.parentElement?.querySelector("textarea")).toBeTruthy();
  expect(alert?.textContent).toBe(message);
});
