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
    [...root.querySelectorAll("label")].find(
      (label) => label.textContent.trim() === text,
    );
  return {
    root,
    render,
    label,
    input: (text: string) => label(text)!.control as HTMLInputElement,
    select: (text: string) => label(text)!.control as HTMLSelectElement,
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
  expect(reset.parentElement?.textContent).toContain("Modified");
  expect(reset.textContent).toBe("↺");
  await act(() => {
    reset.click();
  });
  expect(onTitleChange).toHaveBeenCalledExactlyOnceWith("");
});

it("shows an inherited effort without a reset action", () => {
  const { input, button } = mount();
  expect(input("Effort").value).toBe("");
  expect(input("Effort").placeholder).toBe("Default: medium");
  expect(button("Reset Effort")).toBeUndefined();
});

it("marks an explicit effort as modified and resets only that key", async () => {
  const { input, button, onOverridesChange } = mount({
    overrides: { effort: "medium", model_class: "custom-model" },
  });
  expect(input("Effort").value).toBe("medium");
  expect(button("Reset Effort")!.parentElement!.textContent).toContain(
    "Modified",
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
  const { select, root, button, render, onOverridesChange } = mount({
    overrides: { model_class: "custom-model" },
  });
  const model = select("Model");
  await act(() => {
    model.value = "custom";
    model.dispatchEvent(new Event("change", { bubbles: true }));
  });
  await act(() => {
    button("Reset Model")!.click();
    render({ overrides: {} });
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
  expect(model.value).toBe("default");
  expect(model.selectedOptions[0]!.textContent).toBe(
    "Default (large → test-model)",
  );
  expect(root.querySelector('[aria-label="Custom model"]')).toBeNull();
});

it("groups task settings under descriptive headings", () => {
  const { root } = mount({ defaults: taskDefaults(true) });
  expect(
    [...root.querySelectorAll("h3")].map((heading) => heading.textContent),
  ).toEqual([
    "General",
    "Model & effort",
    "Permissions",
    "Sandbox isolation",
    "Prompt",
  ]);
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
  expect(reset.parentElement!.textContent).toContain("Modified");
  expect(reset.disabled).toBe(false);
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "custom",
  });
});

it("explains why native subagents are disabled", () => {
  const { input, root } = mount();
  expect(input("Native subagents").disabled).toBe(true);
  expect(root.textContent).toContain("Disabled by the current configuration");
});

it("keeps a read-only task type checked and locked when loosening is disallowed", () => {
  const { input } = mount({ defaults: { ...defaults, read_only: true } });
  expect(input("Read-only").checked).toBe(true);
  expect(input("Read-only").disabled).toBe(true);
});

it.each([
  ["Read-only", { read_only: false }, "false"],
  ["Native subagents", { allow_native_subagents: true }, "true"],
] as const)(
  "shows and allows resetting a blocked %s override",
  async (field, overrides, value) => {
    const { label, root, button, onOverridesChange } = mount({
      defaults: {
        ...defaults,
        read_only: true,
        allow_privileged_overrides: false,
      },
      overrides,
    });
    expect(label(field)?.control?.textContent).toBe(`Stored value “${value}”`);
    expect(root.textContent).toContain(
      field === "Read-only"
        ? "Privileged overrides are disabled. Reset the settings marked Refused to launch."
        : "This task type can create tasks. Reset it to launch.",
    );
    const reset = button(`Reset ${field}`)!;
    expect(reset.disabled).toBe(false);
    expect(reset.textContent).toBe("↺");
    expect(reset.parentElement!.textContent).toContain("Refused");
    await act(() => {
      reset.click();
    });
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
  },
);

it.each([
  ["ask", ["default", "no", "ask"]],
  ["yes", ["default", "no", "ask", "yes"]],
] as const)(
  "limits unsandboxed commands to %s when loosening is disallowed",
  (baseline, expected) => {
    const { select } = mount({
      defaults: { ...defaults, unsandboxed_command_execution: baseline },
    });
    const commands = select("Unsandboxed commands");
    expect([...commands.options].map(({ value }) => value)).toEqual(expected);
  },
);

it("stores an explicit no separately from the inherited no verdict", async () => {
  const { select, onOverridesChange } = mount({
    defaults: { ...defaults, unsandboxed_command_execution: "no" },
  });
  const commands = select("Unsandboxed commands");
  expect([...commands.options].map(({ text }) => text)).toEqual([
    "Default (no)",
    "no",
  ]);
  expect(commands.value).toBe("default");
  await act(() => {
    commands.value = "no";
    commands.dispatchEvent(new Event("change", { bubbles: true }));
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    unsandboxed_command_execution: "no",
  });
});

it("shows the default and explains why a saved verdict was refused", async () => {
  const { label, root, button, onOverridesChange } = mount({
    defaults: { ...defaults, unsandboxed_command_execution: "ask" },
    overrides: { unsandboxed_command_execution: "yes" },
  });
  expect(label("Unsandboxed commands")?.control?.textContent).toBe(
    "Default (ask)",
  );
  expect(root.textContent).toContain("Stored value “yes”");
  const reset = button("Reset Unsandboxed commands")!;
  expect(reset.disabled).toBe(false);
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
});

it("hides the isolation switches when loosening is disallowed", () => {
  const { label } = mount();
  for (const field of isolation) expect(label(field)).toBeUndefined();
});

it("describes every effective isolation combination without disabling the choices", () => {
  const { root, input, render } = mount();
  const none = "No sandbox.";
  const envOnly = "Environment only (no sandbox).";
  const bubblewrap = "Filesystem and/or process isolation uses Bubblewrap.";
  // Each step toggles one choice. The sequence covers all eight combinations
  // and every direction between the three reported states.
  const steps = [
    [false, false, false, none],
    [false, false, true, envOnly],
    [false, true, true, bubblewrap],
    [false, true, false, bubblewrap],
    [false, false, false, none],
    [true, false, false, bubblewrap],
    [true, false, true, bubblewrap],
    [false, false, true, envOnly],
    [false, false, false, none],
    [false, true, false, bubblewrap],
    [true, true, false, bubblewrap],
    [true, true, true, bubblewrap],
  ] as const;

  for (const [filesystem, processes, environment, status] of steps) {
    render({
      defaults: taskDefaults(true),
      overrides: {
        isolate_filesystem: filesystem,
        isolate_processes: processes,
        isolate_environment: environment,
      },
    });
    const notes = root.querySelectorAll(".task-settings-isolation-controls p");
    expect([...notes].at(-1)?.textContent).toBe(status);
    expect(isolation.map((field) => input(field).checked)).toEqual([
      filesystem,
      processes,
      environment,
    ]);
    for (const field of isolation) expect(input(field).disabled).toBe(false);
  }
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
  expect(button("Preview")).toBeUndefined();
  expect(button("System prompt")).toBeDefined();
  expect(button("First message")).toBeDefined();
  const reset = button("Reset template")!;
  expect(reset.parentElement!.textContent).toContain("Refused");
  expect(reset.disabled).toBe(false);
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
});

it("shows the system template without a one-option kind selector for existing tasks", () => {
  const { button, root } = mount({ mode: "existing" });
  expect(button("System prompt")).toBeUndefined();
  expect(button("First message")).toBeUndefined();
  expect(root.querySelector(".task-settings-prompt-body")).not.toBeNull();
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

it.each([
  [
    false,
    false,
    ["Processes"],
    "Privileged overrides are disabled. Reset the settings marked Refused to launch.",
  ],
  [
    false,
    true,
    ["Processes"],
    "Privileged overrides are disabled. Reset the settings marked Refused to launch.",
  ],
  [
    true,
    true,
    isolation,
    "Overrides are locked while the draft change is pending",
  ],
] as const)(
  "shares one isolation explanation for disabled choices with gate %s and lock %s",
  (gate, overridesLocked, visibleChoices, reason) => {
    const { root, input, button } = mount({
      defaults: { ...taskDefaults(gate), read_only: !gate },
      overridesLocked,
      overrides: { isolate_processes: false },
    });
    const heading = [...root.querySelectorAll("h3")].find(
      (heading) => heading.textContent === "Sandbox isolation",
    )!;
    const group = heading.parentElement!.querySelector('[role="group"]')!;
    const labelId = group.getAttribute("aria-labelledby");
    expect(root.ownerDocument.getElementById(labelId!)?.textContent).toBe(
      "Isolate",
    );
    const descriptions = group.getAttribute("aria-describedby")!.split(" ");
    expect(
      input(visibleChoices[0])
        .getAttribute("aria-describedby")!
        .split(" ")
        .map((id) => root.ownerDocument.getElementById(id)?.textContent),
    ).toContain(reason);
    expect(
      [...root.querySelectorAll("p")].filter(
        (note) => note.textContent === reason,
      ),
    ).toHaveLength(1);
    if (overridesLocked) {
      const lockId = root.querySelector<HTMLElement>(
        '[id$="-settings-lock"]',
      )!.id;
      expect(root.ownerDocument.getElementById(lockId)?.parentElement).toBe(
        root.querySelector("fieldset"),
      );
      expect(
        input("Read-only")
          .getAttribute("aria-describedby")
          ?.split(" ")
          .includes(lockId),
      ).toBe(gate);
      expect(
        input("Native subagents").getAttribute("aria-describedby"),
      ).not.toContain(lockId);
      expect(descriptions).not.toContain(lockId);
      if (!gate)
        expect(
          input("Processes").getAttribute("aria-describedby"),
        ).not.toContain(lockId);
      expect(group.textContent).not.toContain(reason);
    }
    expect(
      [...group.querySelectorAll("label")].map((label) => label.textContent),
    ).toEqual(visibleChoices);
    for (const field of visibleChoices) {
      expect(input(field).disabled).toBe(true);
      expect(
        input(field).getAttribute("aria-describedby")?.split(" "),
      ).toContain(
        gate
          ? root.querySelector<HTMLElement>('[id$="-settings-lock"]')!.id
          : descriptions[0],
      );
    }
    expect(input("Processes").checked).toBe(false);
    expect(button("Reset Processes")!.disabled).toBe(overridesLocked);
  },
);

it.each([
  ["prompt_template", "First message"],
  ["system_prompt_template", "System prompt"],
] as const)(
  "marks a stored %s as refused when the gate is off",
  async (field, kind) => {
    const { button, root, onOverridesChange } = mount({
      overrides: { [field]: "Saved template" },
    });
    expect(root.textContent).toContain(
      "Privileged overrides are disabled. Reset the settings marked Refused to launch.",
    );
    await act(() => {
      button(kind)!.click();
    });
    const reset = button("Reset template")!;
    expect(reset.parentElement?.textContent).toContain("Refused");
    expect(reset.disabled).toBe(false);
    await act(() => {
      reset.click();
    });
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
  },
);

it.each([
  [
    "First message",
    {
      first_message: { outcome: "refused" },
      system_prompt: { outcome: "none" },
    },
    "System prompt",
    "This task type has no system prompt.",
  ],
  [
    "System prompt",
    { system_prompt: { outcome: "refused" } },
    "First message",
    "Rendered first message",
  ],
] as const)(
  "keeps a refused %s preview out of the other tab",
  async (refused, status, other, otherBody) => {
    const { button, root } = mount({
      prompts: {
        type: "task_prompts",
        tid: 71,
        first_message: { outcome: "rendered", text: "Rendered first message" },
        first_message_template: "",
        system_prompt_template: null,
        ...status,
      },
    });
    await act(() => {
      button(refused)!.click();
    });
    expect(root.querySelector(".task-settings-prompt-body")?.textContent).toBe(
      "This template cannot be previewed.",
    );
    expect(root.querySelector('[role="alert"]')).toBeNull();
    await act(() => {
      button(other)!.click();
    });
    expect(root.querySelector(".task-settings-prompt-body")?.textContent).toBe(
      otherBody,
    );
  },
);

it("displays a system template diagnostic only on the system tab", async () => {
  const { button, root } = mount({
    prompts: {
      type: "task_prompts",
      tid: 71,
      first_message: { outcome: "rendered", text: "Rendered first message" },
      first_message_template: "",
      system_prompt: {
        outcome: "diagnostic",
        message: "Unexpected template token",
      },
      system_prompt_template: null,
    },
  });
  expect(root.querySelector(".task-settings-prompt-body")?.textContent).toBe(
    "Rendered first message",
  );
  expect(root.querySelector('[role="alert"]')).toBeNull();
  await act(() => {
    button("System prompt")!.click();
  });
  expect(root.querySelector('[role="alert"]')?.textContent).toBe(
    "Unexpected template token",
  );
});

it("keeps unsupported effort described by its own reason during the lock", () => {
  const { input, button } = mount({
    agent: { name: "copilot", driver: "copilot", supports_effort: false },
    overrides: { effort: "high" },
    overridesLocked: true,
  });
  expect(input("Effort").disabled).toBe(true);
  expect(input("Effort").getAttribute("aria-describedby")).toBeNull();
  expect(input("Effort").title).toContain("This agent does not support effort");
  expect(button("Reset Effort")?.getAttribute("aria-describedby")).toMatch(
    /-settings-lock$/,
  );
});

it("uses one shared warning for multiple gate-off refusals", () => {
  const { root, button } = mount({
    defaults: { ...defaults, read_only: true },
    overrides: {
      read_only: false,
      allow_native_subagents: true,
      effort: "high",
      prompt_template: "",
      unsandboxed_command_execution: "yes",
      isolate_processes: false,
    },
  });
  const notes = [...root.querySelectorAll("p")].map((note) => note.textContent);
  expect(
    notes.filter((note) => note.includes("Privileged overrides are disabled")),
  ).toEqual([
    "Privileged overrides are disabled. Reset the settings marked Refused to launch.",
  ]);
  expect(notes.filter((note) => note.includes("launch"))).toHaveLength(1);
  expect(notes).toContain("This task type can create tasks.");
  expect(button("Reset Effort")?.parentElement?.textContent).toContain(
    "Modified",
  );
  for (const label of [
    "Read-only",
    "Native subagents",
    "Unsandboxed commands",
    "Processes",
    "template",
  ]) {
    const reset = button(`Reset ${label}`)!;
    expect(reset.disabled).toBe(false);
    expect(reset.parentElement?.textContent).toContain("Refused");
  }
});

it("places the marker and reset inside only the overridden isolation choice", () => {
  const { input, button } = mount({
    defaults: taskDefaults(true),
    overrides: { isolate_processes: false },
  });
  const reset = button("Reset Processes")!;
  for (const field of isolation) {
    const choice = input(field).closest(".task-settings-choice")!;
    const overridden = field === "Processes";
    expect(choice.textContent.includes("Modified")).toBe(overridden);
    expect(choice.contains(reset)).toBe(overridden);
    if (!overridden) expect(button(`Reset ${field}`)).toBeUndefined();
  }
});

it.each([
  [false, ""],
  [true, "\nOverrides are locked while the draft change is pending"],
] as const)(
  "uses the inherited Model option as the select title with lock %s",
  (overridesLocked, suffix) => {
    const { select } = mount({ overridesLocked });
    const model = select("Model");
    expect(model.value).toBe("default");
    expect(model.title).toBe(model.selectedOptions[0]!.text + suffix);
  },
);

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

it.each([
  [{ mode: "existing", alive: true }, "End the task to change settings"],
  [
    { overridesLocked: true },
    "Overrides are locked while the draft change is pending",
  ],
] as const)(
  "disables override resets while settings are locked %#",
  (props, reason) => {
    const { button } = mount({
      ...props,
      overrides: { effort: "high", isolate_filesystem: false },
    });
    for (const name of ["Reset Effort", "Reset Filesystem"]) {
      const reset = button(name)!;
      expect(reset.disabled).toBe(true);
      expect(reset.title).toBe(reason);
    }
  },
);

it("scrolls a settings error into the panel scrollport", () => {
  const requestFrame = vi
    .spyOn(window, "requestAnimationFrame")
    .mockReturnValue(0);
  try {
    const { root } = mount({ errors: [{ message: "Settings refused" }] });
    const alert = root.querySelector('[role="alert"]')!;
    const scrollIntoView = vi.fn();
    alert.scrollIntoView = scrollIntoView;

    requestFrame.mock.calls[0]![0](0);

    expect(scrollIntoView).toHaveBeenCalledWith({ block: "nearest" });
  } finally {
    requestFrame.mockRestore();
  }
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

it("associates the shared disabled reason with the settings fieldset", () => {
  const disabledReason = "Settings are unavailable while the task loads";
  const { root } = mount({ disabledReason });
  const form = root.querySelector('fieldset[aria-label="Task settings"]')!;
  expect(form.matches(":disabled")).toBe(true);
  const reason = document.getElementById(
    form.getAttribute("aria-describedby")!,
  );
  expect(form.contains(reason)).toBe(true);
  expect(reason?.textContent).toBe(disabledReason);
});

it("keeps the Custom model control disabled with its reason on an active task", () => {
  const { root } = mount({
    mode: "existing",
    alive: true,
    defaults: taskDefaults(true),
    overrides: { model_class: "custom-model" },
  });
  const control = root.querySelector<HTMLInputElement>(
    'input[aria-label="Custom model"]',
  )!;
  expect(control.disabled).toBe(true);
  expect(control.title).toBe("custom-model\nEnd the task to change settings");
});

it("links every lock-disabled control to the shared description", async () => {
  const props = {
    defaults: { ...taskDefaults(true), native_subagents_permitted: true },
    overrides: {
      model_class: "custom-model",
      effort: "high",
      read_only: false,
      allow_native_subagents: false,
      unsandboxed_command_execution: "yes",
      isolate_filesystem: false,
      isolate_processes: false,
      isolate_environment: false,
      prompt_template: "Stored template",
    },
  } as const;
  const { button, input, root, render } = mount(props);
  await act(() => {
    button("Edit template")!.click();
    render({ ...props, overridesLocked: true });
  });
  const controls = root.querySelectorAll(
    "input:disabled, select:disabled, textarea:disabled, button:disabled",
  );
  for (const control of [
    input("Title"),
    button("First message")!,
    button("System prompt")!,
  ]) {
    expect(control.disabled).toBe(false);
    expect(control.hasAttribute("aria-describedby")).toBe(false);
  }
  expect(
    root.querySelector('textarea[aria-label="Prompt template"]'),
  ).toBeNull();
  expect(controls).toHaveLength(18);
  for (const control of controls) {
    const ids = control.getAttribute("aria-describedby")?.split(" ") ?? [];
    expect(
      ids.map((id) => root.ownerDocument.getElementById(id)?.textContent),
    ).toContain("Overrides are locked while the draft change is pending");
  }
});

it("allows native subagents with the gate off when the task type permits them", () => {
  const { input } = mount({
    defaults: { ...defaults, native_subagents_permitted: true },
    overrides: { allow_native_subagents: true },
  });
  expect(input("Native subagents").checked).toBe(true);
  expect(input("Native subagents").disabled).toBe(false);
});

it("identifies the default template for the selected prompt", async () => {
  const { button, root } = mount();
  expect(
    root.querySelector(".task-settings-prompt .task-settings-label")
      ?.textContent,
  ).toBe("TemplateDefault");
  await act(() => {
    button("System prompt")!.click();
  });
  expect(
    root.querySelector(".task-settings-prompt .task-settings-label")
      ?.textContent,
  ).toBe("TemplateDefault");
  expect(button("System prompt")?.getAttribute("aria-pressed")).toBe("true");
});

it.each([
  [{}, "Waiting for prompt preview", "First message"],
  [
    { awaitingDraft: true },
    "Type a task description to preview the prompt",
    "First message",
  ],
  [
    {
      prompts: {
        type: "task_prompts",
        tid: 71,
        first_message: { outcome: "rendered", text: "" },
        system_prompt: { outcome: "none" },
        first_message_template: "",
        system_prompt_template: null,
      },
    },
    "This task type has no system prompt.",
    "System prompt",
  ],
  [
    {
      prompts: {
        type: "task_prompts",
        tid: 71,
        first_message: {
          outcome: "diagnostic",
          message: "Failed to render preview",
        },
        system_prompt: { outcome: "none" },
        first_message_template: "",
        system_prompt_template: "",
      },
    },
    "Failed to render preview",
    "First message",
  ],
] as const)(
  "uses the editor body class for preview feedback %#",
  async (props, message, tab) => {
    const { button, root } = mount({ defaults: taskDefaults(true), ...props });
    await act(() => {
      button(tab)!.click();
    });
    const feedback = [...root.querySelectorAll("p")].find(
      (paragraph) => paragraph.textContent === message,
    );
    await act(() => {
      button("Edit template")!.click();
    });
    const editor = root.querySelector('textarea[aria-label="Prompt template"]');
    expect(editor?.classList.contains("task-settings-prompt-body")).toBe(true);
    expect(feedback?.classList.contains("task-settings-prompt-body")).toBe(
      true,
    );
  },
);

it("clearing a draft effort or custom model restores inheritance immediately", async () => {
  const { root, input, onOverridesChange } = mount({
    overrides: { effort: "low", model_class: "custom-model" },
  });
  const effort = input("Effort");
  const custom = root.querySelector<HTMLInputElement>(
    '[aria-label="Custom model"]',
  )!;

  await act(() => {
    effort.value = "";
    effort.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(onOverridesChange).toHaveBeenLastCalledWith({
    model_class: "custom-model",
  });

  await act(() => {
    custom.value = "";
    custom.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(onOverridesChange).toHaveBeenLastCalledWith({ effort: "low" });
});
