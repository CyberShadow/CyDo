import { agentInfoEntry } from "../testFixtures/controlMessages";
/** @vitest-environment jsdom */
import { act } from "preact/test-utils";
import { expect, it, vi } from "vitest";
import type { ComponentProps } from "preact";
import { ownedRoots } from "../test-support/preactAct";
import { structure } from "../test-support/structure";
import { TaskSettingsForm } from "./TaskSettingsForm";

const roots = ownedRoots();
const taskDefaults = (gate = false) => ({
  model_class: "large",
  model: "test-model",
  effort: "medium",
  supports_effort: true,
  read_only: false,
  status_file: false,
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
        agent={agentInfoEntry({
          name: "claude",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
          supports_effort: true,
        })}
        title=""
        mode="draft"
        errors={[]}
        alive={false}
        onTitleChange={vi.fn()}
        onOverridesChange={(overrides) => {
          onOverridesChange(overrides);
        }}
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
  expect(reset.querySelector('[aria-hidden="true"] svg')).not.toBeNull();
  expect(reset.textContent.trim()).toBe("");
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

it("shows agent default for an explicit empty effort with inherited xhigh", () => {
  const props = {
    mode: "existing",
    defaults: { ...defaults, effort: "xhigh" },
  } as const;
  const { input, render } = mount(props);
  expect(input("Effort").placeholder).toBe("Default: xhigh");
  expect(input("Effort").title).toBe("Default: xhigh");

  render({ ...props, overrides: { effort: "" } });
  expect(input("Effort").value).toBe("");
  expect(input("Effort").placeholder).toBe("Agent default");
  expect(input("Effort").title).toBe("Agent default");
});

it("marks an explicit effort as modified and resets only that key", async () => {
  const onOverridesChange = vi.fn();
  const { input, button } = mount({
    overrides: { effort: "medium", model_class: "custom-model" },
    onOverridesChange,
  });
  expect(input("Effort").value).toBe("medium");
  expect(button("Reset Effort")!.parentElement!.textContent).toContain(
    "Modified",
  );
  await act(() => {
    button("Reset Effort")!.click();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(
    { model_class: "custom-model" },
    "effort",
  );
});

it("stores an effort edited to the default value", async () => {
  const onOverridesChange = vi.fn();
  const { input } = mount({
    overrides: { effort: "high", model_class: "custom-model" },
    onOverridesChange,
  });
  const effort = input("Effort");
  await act(() => {
    effort.value = defaults.effort;
    effort.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(
    { effort: defaults.effort, model_class: "custom-model" },
    "effort",
  );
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
    agent: agentInfoEntry({
      name: "copilot",
      driver: "copilot",
      supports_steering: false,
      availability: "available" as const,
      supports_effort: false,
    }),
  });
  expect(label("Effort")).toBeUndefined();
});

it("shows stored effort with a reset when the agent does not support it", async () => {
  const { input, button, onOverridesChange } = mount({
    agent: agentInfoEntry({
      name: "copilot",
      driver: "copilot",
      supports_steering: false,
      availability: "available" as const,
      supports_effort: false,
    }),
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
    expect(reset.querySelector('[aria-hidden="true"] svg')).not.toBeNull();
    expect(reset.textContent.trim()).toBe("");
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

const templateEditingSetting = "sandbox.allow_privileged_task_overrides";
const templateEditingNote = "p.task-settings-note";

it.each(["draft", "existing"] as const)(
  "explains why template editing is unavailable below the %s preview",
  (mode) => {
    const { root, button } = mount({ mode });
    const preview = root.querySelector(".task-settings-prompt-body")!;
    const note = preview.nextElementSibling;
    expect(note?.matches(templateEditingNote)).toBe(true);
    expect(note?.textContent).toBe(
      `Editing templates requires ${templateEditingSetting}.`,
    );
    expect(note?.querySelector("code")?.textContent).toBe(
      templateEditingSetting,
    );
    expect(button("Edit template")).toBeUndefined();
  },
);

it.each([
  ["defaults are loading", { mode: "existing", defaults: undefined }],
  ["the gate is enabled", { defaults: taskDefaults(true) }],
  ["overrides are locked", { overridesLocked: true }],
  ["the existing task is live", { mode: "existing", alive: true }],
  [
    "a privileged override was refused",
    {
      defaults: { ...defaults, read_only: true },
      overrides: { read_only: false },
    },
  ],
] as const)("omits the template editing note when %s", (_, props) => {
  const { root } = mount(props);
  expect(
    root.querySelector(".task-settings-prompt")?.textContent,
  ).not.toContain(templateEditingSetting);
});

it.each(
  [
    { gate: false, editor: false },
    { gate: true, editor: false },
    { gate: true, editor: true },
  ].flatMap((selection) =>
    [false, true].map((customModel) => ({ ...selection, customModel })),
  ),
)(
  "preserves disabled settings structure with gate=$gate, editor=$editor, custom model=$customModel",
  async ({ gate, editor, customModel }) => {
    const props = {
      mode: "existing",
      alive: false,
      defaults: gate ? taskDefaults(true) : defaults,
    } as const;
    const { root, render, button, select } = mount(props);
    if (customModel) {
      await act(() => {
        const model = select("Model");
        model.value = "custom";
        model.dispatchEvent(new Event("change", { bubbles: true }));
      });
    }
    if (editor)
      await act(() => {
        button("Edit template")!.click();
      });
    const fieldset = () => root.querySelector("fieldset")!;
    const template = () =>
      root.querySelector<HTMLTextAreaElement>(
        'textarea[aria-label="Prompt template"]',
      );
    const pressed = () => button("Edit template")?.getAttribute("aria-pressed");
    const expectedPressed = gate ? String(editor) : undefined;

    expect(pressed()).toBe(expectedPressed);
    expect(Boolean(template())).toBe(editor);
    expect(Boolean(root.querySelector('[aria-label="Custom model"]'))).toBe(
      customModel,
    );
    const enabledStructure = structure(fieldset());

    render({ ...props, disabledReason: "Task is paused" });
    expect(fieldset()).toMatchObject({
      disabled: true,
      title: "Task is paused",
    });
    expect(structure(fieldset())).toEqual(enabledStructure);
    expect(pressed()).toBe(expectedPressed);
    if (editor) expect(template()).toMatchObject({ disabled: true });
    if (!gate) {
      expect(
        [...root.querySelectorAll(templateEditingNote)].map(
          (note) => note.textContent,
        ),
      ).toContain(`Editing templates requires ${templateEditingSetting}.`);
    }

    render(props);
    expect(fieldset().disabled).toBe(false);
    expect(structure(fieldset())).toEqual(enabledStructure);
    expect(pressed()).toBe(expectedPressed);
    if (editor) expect(template()).toMatchObject({ disabled: false });
  },
);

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
    agent: agentInfoEntry({
      name: "copilot",
      driver: "copilot",
      supports_steering: false,
      availability: "available" as const,
      supports_effort: false,
    }),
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
  [{ mode: "existing", alive: true }, "End the task to change settings", false],
  [
    { overridesLocked: true },
    "Overrides are locked while the draft change is pending",
    true,
  ],
] as const)(
  "locks override resets according to field availability %#",
  (props, reason, effortLocked) => {
    const { button } = mount({
      ...props,
      overrides: { effort: "high", isolate_filesystem: false },
    });
    const resetIsolation = button("Reset Filesystem")!;
    expect(resetIsolation.disabled).toBe(true);
    expect(resetIsolation.title).toBe(reason);
    const resetEffort = button("Reset Effort")!;
    expect(resetEffort.disabled).toBe(effortLocked);
    if ("overridesLocked" in props) expect(resetEffort.title).toBe(reason);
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
  expect(controls).toHaveLength(19);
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

it("omits the title and commits only the system template for an existing task", async () => {
  const { root, label, button, onOverridesChange } = mount({
    mode: "existing",
    title: "Existing title",
    defaults: taskDefaults(true),
    overrides: { prompt_template: "Saved first message", read_only: true },
  });
  expect(label("Title")).toBeUndefined();
  expect(button("Reset Title")).toBeUndefined();
  expect(button("First message")).toBeUndefined();
  await act(() => {
    button("Edit template")!.click();
  });
  const template = root.querySelector<HTMLTextAreaElement>(
    'textarea[aria-label="Prompt template"]',
  )!;
  expect(template.value).toBe("System template");

  await act(() => {
    template.focus();
    template.value = "Revised system prompt";
    template.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(template.value).toBe("Revised system prompt");
  expect(onOverridesChange).not.toHaveBeenCalled();

  await act(() => {
    template.blur();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    prompt_template: "Saved first message",
    read_only: true,
    system_prompt_template: "Revised system prompt",
  });
});

it("commits a custom model once and resets only the model override", async () => {
  const props = { mode: "existing", overrides: { read_only: true } } as const;
  const { root, select, button, render, onOverridesChange } = mount(props);
  const model = select("Model");
  await act(() => {
    model.value = "custom";
    model.dispatchEvent(new Event("change", { bubbles: true }));
  });
  const custom = root.querySelector<HTMLInputElement>(
    'input[aria-label="Custom model"]',
  )!;
  await act(() => {
    custom.focus();
    custom.value = "new-model";
    custom.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(custom.value).toBe("new-model");
  expect(onOverridesChange).not.toHaveBeenCalled();

  await act(() => {
    custom.blur();
  });
  const overrides = { ...props.overrides, model_class: "new-model" };
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(overrides);

  render({ ...props, overrides });
  const reset = button("Reset Model")!;
  expect(reset.parentElement?.textContent).toContain("Modified");
  expect(reset.querySelector('[aria-hidden="true"] svg')).not.toBeNull();
  expect(reset.textContent.trim()).toBe("");
  await act(() => {
    reset.click();
  });
  expect(onOverridesChange).toHaveBeenLastCalledWith(props.overrides);
});

it.each([true, false])(
  "gates restart fields and the system template when alive is %s",
  (alive) => {
    const { root, label, button } = mount({
      mode: "existing",
      alive,
      defaults: { ...taskDefaults(true), native_subagents_permitted: true },
    });
    for (const name of [
      "Read-only",
      "Native subagents",
      "Unsandboxed commands",
      ...isolation,
    ]) {
      const control = label(name)!.control!;
      expect(control.matches(":disabled"), name).toBe(alive);
      const descriptions =
        control.getAttribute("aria-describedby")?.split(" ") ?? [];
      expect(
        descriptions.some(
          (id) =>
            root.ownerDocument.getElementById(id)?.textContent ===
            "End the task to change settings",
        ),
        name,
      ).toBe(alive);
    }
    expect(button("Edit template") !== undefined).toBe(!alive);
  },
);

it("shows a rejected model edit next to the restored value", async () => {
  const props = {
    mode: "existing",
    overrides: { model_class: "saved-model" },
  } as const;
  const { root, render, onOverridesChange } = mount(props);
  const custom = root.querySelector<HTMLInputElement>(
    'input[aria-label="Custom model"]',
  )!;
  await act(() => {
    custom.focus();
    custom.value = "refused-model";
    custom.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await act(() => {
    custom.blur();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "refused-model",
  });
  render({ ...props, overrides: { model_class: "refused-model" } });
  expect(custom.value).toBe("refused-model");

  render({
    ...props,
    errors: [{ field: "model_class", message: "Model was refused" }],
  });
  expect(custom.value).toBe("saved-model");
  const alert = custom.parentElement!.querySelector('[role="alert"]');
  expect(alert?.textContent).toBe(
    "Change rejected. Model was refused Previous value restored.",
  );
});

it("clearing effort or a custom model restores inheritance on blur", async () => {
  const { root, input, onOverridesChange } = mount({
    mode: "existing",
    overrides: { effort: "low", model_class: "custom-model" },
  });
  const custom = root.querySelector<HTMLInputElement>(
    '[aria-label="Custom model"]',
  )!;
  const effort = input("Effort");
  await typeText(effort, "");
  await act(() => {
    effort.blur();
  });
  expect(onOverridesChange).toHaveBeenLastCalledWith({
    model_class: "custom-model",
  });

  await typeText(custom, "");
  await act(() => {
    custom.blur();
  });
  expect(onOverridesChange).toHaveBeenLastCalledWith({ effort: "low" });
});

it.each(["draft", "existing"] as const)(
  "allows an explicit empty system prompt template in %s mode",
  async (mode) => {
    const { root, button, onOverridesChange } = mount({
      mode,
      defaults: taskDefaults(true),
    });
    await act(() => {
      if (mode === "draft") button("System prompt")!.click();
      button("Edit template")!.click();
    });
    const template = root.querySelector<HTMLTextAreaElement>(
      'textarea[aria-label="Prompt template"]',
    )!;
    await act(() => {
      template.focus();
      template.value = "";
      template.dispatchEvent(new Event("input", { bubbles: true }));
    });
    if (mode === "existing") {
      await act(() => {
        template.blur();
      });
    }
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
      system_prompt_template: "",
    });
  },
);

it("preserves a focused correction when the previous text write is rejected", async () => {
  const props = {
    mode: "existing",
    defaults: taskDefaults(true),
    overrides: { system_prompt_template: "Invalid template" },
  } as const;
  const { root, render, button, onOverridesChange } = mount(props);
  await act(() => {
    button("Edit template")!.click();
  });
  const template = root.querySelector<HTMLTextAreaElement>(
    'textarea[aria-label="Prompt template"]',
  )!;
  await act(() => {
    template.focus();
    template.value = "My newer valid correction";
    template.dispatchEvent(new Event("input", { bubbles: true }));
  });
  expect(template.value).toBe("My newer valid correction");

  render({
    ...props,
    overrides: {},
    errors: [{ field: "system_prompt_template", message: "Invalid template" }],
  });
  expect(template.value).toBe("My newer valid correction");
  await act(() => {
    template.blur();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    system_prompt_template: "My newer valid correction",
  });
});

it("keeps a newer custom model edit visible when a rejection restores inheritance", async () => {
  const props = {
    mode: "existing",
    overrides: { model_class: "Rejected custom model" },
  } as const;
  const { root, render, onOverridesChange } = mount(props);
  const custom = root.querySelector<HTMLInputElement>(
    '[aria-label="Custom model"]',
  )!;
  await act(() => {
    custom.focus();
    custom.value = "Newer custom model";
    custom.dispatchEvent(new Event("input", { bubbles: true }));
  });
  render({
    ...props,
    overrides: {},
    errors: [{ field: "model_class", message: "Model rejected" }],
  });
  expect(root.querySelector('[aria-label="Custom model"]')).toBe(custom);
  expect(custom.value).toBe("Newer custom model");
  await act(() => {
    custom.blur();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "Newer custom model",
  });
});

it("omits the launch-blocking refusal for an immutable first-message template", () => {
  const { root, button } = mount({
    mode: "existing",
    overrides: { prompt_template: "A template used at first submission" },
  });
  expect(button("Reset template")).toBeUndefined();
  expect(root.textContent).not.toContain("Reset the settings marked Refused");
});

function typeText(
  control: HTMLInputElement | HTMLTextAreaElement,
  text: string,
) {
  return act(() => {
    control.focus();
    control.value = text;
    control.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

function pressKey(
  control: HTMLElement,
  key: string,
  options?: KeyboardEventInit,
) {
  return act(() => {
    control.dispatchEvent(
      new KeyboardEvent("keydown", {
        key,
        bubbles: true,
        cancelable: true,
        ...options,
      }),
    );
  });
}

it.each(["Model", "Effort", "System prompt"] as const)(
  "buffers several input events for %s and commits once on blur",
  async (field) => {
    const { root, input, button, onOverridesChange } = mount({
      mode: "existing",
      defaults: taskDefaults(true),
      overrides: { model_class: "Old model" },
    });
    if (field === "System prompt") {
      await act(() => {
        button("Edit template")!.click();
      });
    }
    const control =
      field === "Effort"
        ? input("Effort")
        : root.querySelector<HTMLInputElement | HTMLTextAreaElement>(
            field === "Model" ? '[aria-label="Custom model"]' : "textarea",
          )!;
    await typeText(control, "n");
    await typeText(control, "ne");
    await typeText(control, "new");
    expect(control.value).toBe("new");
    expect(onOverridesChange).not.toHaveBeenCalled();
    await act(() => {
      control.blur();
    });
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(
      field === "Model"
        ? { model_class: "new" }
        : field === "Effort"
          ? { model_class: "Old model", effort: "new" }
          : { model_class: "Old model", system_prompt_template: "new" },
    );
  },
);

it.each([{}, { model_class: "saved" }])(
  "restores the saved model selection after rejecting a custom edit (%j)",
  async (overrides) => {
    const props = {
      mode: "existing" as const,
      alive: true,
      liveModel: {
        model: overrides.model_class ?? defaults.model,
        effort: "",
        status: "synced" as const,
      },
      agent: {
        ...liveModelAgent,
        models: [{ name: "saved", model: "saved", effort: "" }],
      },
      overrides,
    };
    const { root, render, select, onOverridesChange } = mount(props);
    const savedValue = overrides.model_class ? "model:saved" : "default";
    expect(select("Model").value).toBe(savedValue);
    await act(() => {
      const model = select("Model");
      model.value = "custom";
      model.dispatchEvent(new Event("change", { bubbles: true }));
    });
    const field = 'input[aria-label="Custom model"]';
    const custom = root.querySelector<HTMLInputElement>(field)!;
    await typeText(custom, "rejected-model");
    await pressKey(custom, "Enter");
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
      model_class: "rejected-model",
    });
    render({
      ...props,
      overrides: { model_class: "rejected-model" },
      writePending: true,
    });
    render({
      ...props,
      errors: [
        { field: "model_class", message: "Claude couldn't switch model" },
      ],
    });
    expect(select("Model").value).toBe(savedValue);
    expect(root.querySelector(field)).toBeNull();
    expect(root.querySelector('[role="alert"]')?.textContent).toContain(
      "Claude couldn't switch model",
    );
  },
);

it("commits a custom model on Enter and keeps focus without a second blur write", async () => {
  const { root, onOverridesChange } = mount({
    mode: "existing",
    overrides: { model_class: "Old model" },
  });
  const control = root.querySelector<HTMLInputElement>(
    '[aria-label="Custom model"]',
  )!;
  await typeText(control, "New model");
  await pressKey(control, "Enter", { shiftKey: true });
  await pressKey(control, "Enter", { isComposing: true });
  expect(onOverridesChange).not.toHaveBeenCalled();
  await pressKey(control, "Enter");
  expect(document.activeElement).toBe(control);
  await act(() => {
    control.blur();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "New model",
  });
});

it("keeps template edits buffered on Shift+Enter and commits on Enter", async () => {
  const { root, button, onOverridesChange } = mount({
    mode: "existing",
    defaults: taskDefaults(true),
  });
  await act(() => {
    button("Edit template")!.click();
  });
  const template = root.querySelector("textarea")!;
  const emptyEnter = new KeyboardEvent("keydown", {
    key: "Enter",
    bubbles: true,
    cancelable: true,
  });
  await act(() => {
    template.focus();
    template.dispatchEvent(emptyEnter);
  });
  expect(emptyEnter.defaultPrevented).toBe(true);
  expect(onOverridesChange).not.toHaveBeenCalled();
  await typeText(template, "One line");
  await pressKey(template, "Enter", { shiftKey: true });
  // jsdom does not insert the native Shift+Enter newline.
  await typeText(template, "One line\n");
  expect(onOverridesChange).not.toHaveBeenCalled();
  await pressKey(template, "Enter");
  expect(document.activeElement).toBe(template);
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    system_prompt_template: "One line\n",
  });
});

it("cancels effort on the first Escape and lets the second Escape propagate", async () => {
  const { input, onOverridesChange } = mount({
    mode: "existing",
    overrides: { effort: "low" },
  });
  const effort = input("Effort");
  const documentKeyDown = vi.fn();
  document.addEventListener("keydown", documentKeyDown);
  try {
    await typeText(effort, "high");
    await pressKey(effort, "Escape");
    expect(effort.value).toBe("low");
    expect(documentKeyDown).not.toHaveBeenCalled();
    await pressKey(effort, "Escape");
    expect(documentKeyDown).toHaveBeenCalledOnce();
    await act(() => {
      effort.blur();
      effort.focus();
      effort.blur();
    });
    expect(onOverridesChange).not.toHaveBeenCalled();
  } finally {
    document.removeEventListener("keydown", documentKeyDown);
  }
});

it("discards an effort buffer on lock and starts with the committed value on unlock", async () => {
  const props = {
    mode: "existing",
    alive: true,
    overrides: { effort: "low" },
  } as const;
  const { input, render, onOverridesChange } = mount(props);
  const old = input("Effort");
  await typeText(old, "high");
  render({ ...props, writePending: true });
  const disabled = input("Effort");
  expect(disabled).not.toBe(old);
  expect(disabled.disabled).toBe(true);
  expect(disabled.value).toBe("low");
  await act(() => {
    old.dispatchEvent(new FocusEvent("blur"));
  });

  render(props);
  const enabled = input("Effort");
  expect(enabled.value).toBe("low");
  await act(() => {
    enabled.focus();
    enabled.blur();
  });
  expect(onOverridesChange).not.toHaveBeenCalled();
});

it.each(["Model", "Effort"] as const)(
  "discards the %s buffer before disabling the whole form",
  async (field) => {
    const props = {
      mode: "existing",
      overrides: { effort: "low", model_class: "Saved custom model" },
    } as const;
    const { root, input, render, onOverridesChange } = mount(props);
    const control = () =>
      field === "Effort"
        ? input("Effort")
        : root.querySelector<HTMLInputElement>(
            'input[aria-label="Custom model"]',
          )!;
    const old = control();
    const fieldset = old.closest("fieldset")!;
    const committed = old.value;
    await typeText(old, "high");
    render({ ...props, disabledReason: "Task settings are unavailable" });

    expect(root.querySelector("fieldset")).not.toBe(fieldset);
    expect(fieldset.disabled).toBe(false);
    expect(old.isConnected).toBe(false);
    expect(control().disabled).toBe(true);
    await act(() => {
      old.dispatchEvent(new FocusEvent("blur"));
    });
    expect(onOverridesChange).not.toHaveBeenCalled();

    render(props);
    expect(control().value).toBe(committed);
    expect(control().disabled).toBe(false);
  },
);

it("discards a template buffer when locking removes its textarea", async () => {
  const props = { mode: "existing", defaults: taskDefaults(true) } as const;
  const { root, button, render, onOverridesChange } = mount(props);
  await act(() => {
    button("Edit template")!.click();
  });
  const old = root.querySelector("textarea")!;
  await typeText(old, "Abandoned template");
  const newProps = {
    ...props,
    overrides: { system_prompt_template: "New server value" },
  };
  render({ ...newProps, alive: true });
  expect(root.querySelector("textarea")).toBeNull();
  await act(() => {
    old.dispatchEvent(new FocusEvent("blur"));
  });

  render(newProps);
  await act(() => {
    button("Edit template")!.click();
  });
  const restored = root.querySelector("textarea")!;
  expect(restored.value).toBe("New server value");
  await act(() => {
    restored.focus();
    restored.blur();
  });
  expect(onOverridesChange).not.toHaveBeenCalled();
});

it("keeps the same custom model editor when a rejected Enter restores a known class", async () => {
  const props = {
    mode: "existing",
    agent: agentInfoEntry({
      name: "claude",
      supports_steering: true,
      driver: "claude",
      availability: "available",
      models: [{ name: "large", model: "inherited-model", effort: "" }],
    }),
    overrides: { model_class: "Previous custom" },
  } as const;
  const { root, render, onOverridesChange } = mount({
    ...props,
    agent: { ...props.agent, models: [...props.agent.models] },
  });
  const custom = root.querySelector<HTMLInputElement>(
    '[aria-label="Custom model"]',
  )!;
  await typeText(custom, "Rejected custom");
  await pressKey(custom, "Enter");
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "Rejected custom",
  });
  await typeText(custom, "Newer custom");
  render({
    ...props,
    agent: { ...props.agent, models: [...props.agent.models] },
    overrides: { model_class: "large" },
    errors: [{ field: "model_class", message: "Rejected" }],
  });
  expect(root.querySelector('[aria-label="Custom model"]')).toBe(custom);
  expect(custom.value).toBe("Newer custom");
  await act(() => {
    custom.blur();
  });
  expect(onOverridesChange).toHaveBeenNthCalledWith(2, {
    model_class: "Newer custom",
  });
});

it.each(["Inherited source", null])(
  "shows the effective source %j when resetting a preview",
  async (source) => {
    const props = {
      mode: "existing",
      defaults: { ...taskDefaults(true), system_prompt_template: source },
      overrides: { system_prompt_template: "Override" },
      prompts: {
        type: "task_prompts",
        tid: 7,
        first_message: { outcome: "none" },
        first_message_template: "",
        system_prompt: { outcome: "rendered", text: "Rendered override" },
        system_prompt_template: "Override",
      },
    } as const;
    const { root, button, render, onOverridesChange } = mount(props);
    expect(root.textContent).toContain("Rendered override");
    await act(() => {
      button("Reset template")!.click();
    });
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
    render({ ...props, overrides: {}, prompts: undefined });
    expect(root.textContent).not.toContain("Rendered override");
    expect(root.textContent).not.toContain("Waiting for prompt preview");
    if (source === null) {
      expect(root.textContent).toContain("The rendered preview is loading.");
    } else {
      expect(root.querySelector("pre")?.textContent).toBe(source);
      expect(root.textContent).toContain(
        "Template source. The rendered preview is loading.",
      );
    }
  },
);

it.each([
  {
    field: "isolate_filesystem",
    label: "Filesystem",
    enabled: {
      defaults: taskDefaults(true),
      overrides: { isolate_filesystem: false },
    },
    restored: { defaults: taskDefaults(false), overrides: {} },
  },
  {
    field: "effort",
    label: "Effort",
    enabled: { overrides: { effort: "high" } },
    restored: {
      agent: agentInfoEntry({
        name: "claude",
        driver: "claude",
        supports_steering: true,
        availability: "available" as const,
        supports_effort: false,
      }),
      overrides: {},
    },
  },
] as const)(
  "keeps the $field rejection visible when rollback hides the control",
  ({ field, label, enabled, restored }) => {
    const error = { field, message: "The setting is no longer available" };
    const {
      root,
      render,
      label: findLabel,
    } = mount({
      mode: "existing",
      ...enabled,
      errors: [error],
    });
    const form = root.querySelector("fieldset")!;
    expect(findLabel(label)).toBeDefined();
    expect(form.querySelectorAll('[role="alert"]')).toHaveLength(1);
    expect(form.querySelector(':scope > [role="alert"]')).toBeNull();

    render({ mode: "existing", ...restored, errors: [error] });
    expect(findLabel(label)).toBeUndefined();
    expect(root.querySelectorAll('[role="alert"]')).toHaveLength(1);
    expect(
      form.querySelector(':scope > [role="alert"]')?.textContent,
    ).toContain(error.message);
  },
);

const liveModelAgent = agentInfoEntry({
  availability: "available" as const,
  name: "claude",
  supports_steering: true,
  driver: "claude",
  display_name: "Claude Code",
  supports_effort: true,
  supports_live_model_change: true,
});

it("labels existing-task agent options with display and configured names", () => {
  const { select } = mount({
    mode: "existing",
    agentPicker: {
      agents: [
        liveModelAgent,
        agentInfoEntry({
          name: "work",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
        agentInfoEntry({
          name: "same",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
          display_name: "same",
        }),
        { ...liveModelAgent, name: "missing", availability: "not_installed" },
      ],
      selected: "claude",
      onChange: vi.fn(),
    },
  });
  const agent = select("Agent");
  expect([...agent.options].map(({ value, text }) => [value, text])).toEqual([
    ["claude", "Claude Code (claude)"],
    ["work", "work"],
    ["same", "same"],
    ["missing", "Claude Code (missing) (not installed)"],
  ]);
  expect(agent.options[3]?.disabled).toBe(true);
});

it("shows the reason when the selected task agent is unavailable", () => {
  const reason = "Work needs an account sign-in";
  const { root, select } = mount({
    mode: "existing",
    agentPicker: {
      agents: [
        agentInfoEntry({
          name: "personal",
          driver: "claude",
          availability: "available",
        }),
        agentInfoEntry({
          name: "work",
          driver: "claude",
          availability: "unavailable",
          unavailable_reason: reason,
        }),
      ],
      selected: "work",
      onChange: vi.fn(),
    },
  });

  expect(select("Agent").value).toBe("work");
  expect(root.textContent).toContain(reason);
});

it("locks both identity pickers while a stopped task is processing", () => {
  const { root, select } = mount({
    mode: "existing",
    alive: false,
    processing: true,
    typePicker: {
      options: ["blank", "write_mode"],
      selected: "blank",
      onChange: vi.fn(),
    },
    agentPicker: {
      agents: [liveModelAgent, { ...liveModelAgent, name: "work" }],
      selected: "claude",
      onChange: vi.fn(),
    },
  });
  for (const field of ["Type", "Agent"]) {
    const control = select(field);
    expect(control.disabled).toBe(true);
    const reason = root.ownerDocument.getElementById(
      control.getAttribute("aria-describedby")!,
    );
    expect(reason?.textContent).toBe("End the task to change");
  }
});

it("allows only model and effort edits on an idle live task", () => {
  const { root, button, input, select } = mount({
    mode: "existing",
    alive: true,
    agent: liveModelAgent,
    liveModel: { model: defaults.model, effort: "medium", status: "synced" },
    defaults: { ...taskDefaults(true), native_subagents_permitted: true },
  });

  expect(select("Model").disabled).toBe(false);
  expect(input("Effort").disabled).toBe(false);
  expect(input("Read-only").disabled).toBe(true);
  expect(input("Native subagents").disabled).toBe(true);
  expect(select("Unsandboxed commands").disabled).toBe(true);
  for (const name of isolation) expect(input(name).disabled).toBe(true);
  expect(button("Edit template")).toBeUndefined();
  expect(
    root.querySelector("fieldset > .task-settings-form-reason"),
  ).toBeNull();
  const modelSection = select("Model").closest("section");
  expect(modelSection?.textContent).not.toContain("End the task to change");
  expect(select("Model").getAttribute("aria-describedby")).toBeNull();
  expect(input("Effort").getAttribute("aria-describedby")).toBeNull();
  for (const control of [input("Read-only"), input("Filesystem")]) {
    const reason = root.ownerDocument.getElementById(
      control.getAttribute("aria-describedby")!,
    );
    expect(reason?.textContent).toBe("End the task to change settings");
    expect(reason?.closest("section")).toBe(control.closest("section"));
  }
});

it("locks Model and Effort while the running selection is being established", () => {
  const { root, select, input } = mount({
    mode: "existing",
    alive: true,
    agent: liveModelAgent,
    overrides: { model_class: "custom-model", effort: "low" },
  });

  for (const control of [select("Model"), input("Effort")]) {
    expect(control.disabled).toBe(true);
    const reason = root.ownerDocument.getElementById(
      control.getAttribute("aria-describedby")!,
    );
    expect(reason?.textContent).toBe("The task is starting");
  }
});

it.each([
  [
    { processing: true },
    "Model can be switched between turns",
    "Effort can be switched between turns",
  ],
  [
    {
      liveModel: { model: "running-model", effort: "low", status: "applying" },
    },
    "Switching model…",
    "Effort can be changed after the pending switch",
  ],
  [
    { writePending: true },
    "Switching model…",
    "Effort can be changed after the pending switch",
  ],
] as const)(
  "locks both live controls while %j",
  (props, modelReason, effortReason) => {
    const { root, select, input, button } = mount({
      mode: "existing",
      alive: true,
      agent: liveModelAgent,
      overrides: { model_class: "custom-model", effort: "low" },
      errors: [{ field: "effort", message: "Previous effort rejected" }],
      liveModel: { model: "running-model", effort: "low", status: "synced" },
      ...props,
    });
    const custom = root.querySelector<HTMLInputElement>(
      'input[aria-label="Custom model"]',
    )!;
    for (const [control, reason] of [
      [select("Model"), modelReason],
      [custom, modelReason],
      [input("Effort"), effortReason],
      [button("Reset Model")!, modelReason],
      [button("Reset Effort")!, effortReason],
    ] as const) {
      expect(control.disabled).toBe(true);
      expect(control.title).toContain(reason);
      const note = root.ownerDocument.getElementById(
        control.getAttribute("aria-describedby")!,
      );
      expect(note?.textContent).toBe(reason);
      expect(note?.closest(".task-settings-field")).toBe(
        control.closest(".task-settings-field"),
      );
    }
    expect(input("Effort").parentElement?.textContent).toContain(
      "Previous effort rejected",
    );
  },
);

it("allows a model edit on a running Copilot task and keeps Effort hidden", async () => {
  const { select, label, onOverridesChange } = mount({
    mode: "existing",
    alive: true,
    agent: agentInfoEntry({
      name: "work-copilot",
      supports_steering: false,
      driver: "copilot",
      availability: "available",
      supports_effort: false,
      supports_live_model_change: false,
      models: [{ name: "small", model: "small-model", effort: "" }],
    }),
    liveModel: { model: "running-model", effort: "", status: "synced" },
  });
  const control = select("Model");
  expect(control.disabled).toBe(false);
  expect(label("Effort")).toBeUndefined();
  await act(() => {
    control.value = "model:small";
    control.dispatchEvent(new Event("change", { bubbles: true }));
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "small",
  });
});

it("offers an effort reset on a live idle task with no configured default", () => {
  const { button, onOverridesChange } = mount({
    mode: "existing",
    alive: true,
    agent: liveModelAgent,
    liveModel: { model: defaults.model, effort: "low", status: "synced" },
    defaults: { ...taskDefaults(true), effort: "" },
    overrides: { effort: "low" },
  });
  const reset = button("Reset Effort")!;
  expect(reset.disabled).toBe(false);
  reset.click();
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
});

it("offers Default and Reset Model on a running agy task with no configured default", () => {
  const { button, select } = mount({
    mode: "existing",
    alive: true,
    agent: { ...liveModelAgent, driver: "agy" },
    liveModel: { model: "custom-model", effort: "medium", status: "synced" },
    defaults: { ...taskDefaults(true), model: "" },
    overrides: { model_class: "custom-model" },
  });
  expect(button("Reset Model")?.disabled).toBe(false);
  expect(
    select("Model").querySelector<HTMLOptionElement>('option[value="default"]')
      ?.disabled,
  ).toBe(false);
});

it.each(["Default", "Reset Model"])(
  "sends the native OpenCode selection without inherited effort when using %s",
  async (action) => {
    const { button, select, onOverridesChange } = mount({
      mode: "existing",
      alive: true,
      agent: {
        ...liveModelAgent,
        name: "opencode",
        driver: "opencode",
        models: [{ name: "large", model: "provider/model", effort: "high" }],
      },
      liveModel: { model: "provider/model", effort: "high", status: "synced" },
      defaults: {
        ...taskDefaults(true),
        model_class: "",
        model: "",
        effort: "",
      },
      overrides: { model_class: "large" },
    });

    await act(() => {
      if (action === "Reset Model") {
        const reset = button("Reset Model")!;
        expect(reset.disabled).toBe(false);
        reset.click();
      } else {
        const model = select("Model");
        const option = model.querySelector<HTMLOptionElement>(
          'option[value="default"]',
        )!;
        expect(option.disabled).toBe(false);
        model.value = option.value;
        model.dispatchEvent(new Event("change", { bubbles: true }));
      }
    });
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});
  },
);

it("shows a live effort reset refusal under Effort", () => {
  const message =
    "Effort can't be cleared on a running task. End the task to clear it.";
  const { button, input } = mount({
    mode: "existing",
    alive: true,
    agent: liveModelAgent,
    liveModel: { model: defaults.model, effort: "high", status: "synced" },
    overrides: { effort: "high" },
    errors: [{ field: "effort", message }],
  });
  expect(
    input("Effort").parentElement?.querySelector('[role="alert"]')?.textContent,
  ).toContain(message);
  expect(button("Reset Effort")?.disabled).toBe(false);
});

it("shows status file guidance as off while the task has no system prompt", () => {
  const refusal = "Status file guidance requires a system prompt.";
  const overrides = { status_file: true };
  const { root, input, button, onOverridesChange, render } = mount({
    defaults: { ...defaults, status_file_refusal: refusal },
    overrides,
  });
  const control = input("Status file");
  expect(control.checked).toBe(false);
  expect(control.disabled).toBe(true);
  expect(button("Reset Status file")).toBeUndefined();
  const reasonId = control.getAttribute("aria-describedby");
  expect(reasonId).not.toBeNull();
  expect(root.querySelector(`[id="${reasonId}"]`)?.textContent).toBe(refusal);
  control.click();
  expect(onOverridesChange).not.toHaveBeenCalled();

  render({ defaults, overrides });
  expect(input("Status file").checked).toBe(true);
  expect(input("Status file").disabled).toBe(false);
  expect(button("Reset Status file")?.disabled).toBe(false);
});

const smallModelAgent = {
  ...liveModelAgent,
  models: [{ name: "small", model: "small-model", effort: "low" }],
};

const customModelField = 'input[aria-label="Custom model"]';
const customModelInput = (root: HTMLElement) =>
  root.querySelector<HTMLInputElement>(customModelField)!;

function chooseCustomModel(model: HTMLSelectElement) {
  return act(() => {
    model.value = "custom";
    model.dispatchEvent(new Event("change", { bubbles: true }));
  });
}

const refusedModelProps = {
  mode: "existing",
  alive: true,
  agent: smallModelAgent,
  overrides: { model_class: "custom-x", effort: "high" },
  liveModel: {
    status: "refused",
    model: "small-model",
    effort: "low",
    reason: "High effort is unavailable",
    effort_unsupported: true,
    revert: { model_class: "small" },
  },
} as const;

it("carries running effort to a Custom choice from a refused saved model", async () => {
  const props = {
    ...refusedModelProps,
    overrides: { model_class: "custom-x" },
  };
  const { root, input, render, onOverridesChange } = mount(props);
  await typeText(customModelInput(root), "another-model");
  await pressKey(customModelInput(root), "Enter");
  const pair = { model_class: "another-model", effort: "low" };
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(pair);

  render({ ...props, overrides: pair });
  expect(customModelInput(root).value).toBe("another-model");
  expect(input("Effort").value).toBe("low");
});

it("shows the refusal and the saved effort with guidance to choose a supported effort", () => {
  const { root, select, input, button } = mount(refusedModelProps);
  const modelField = select("Model").closest(".task-settings-field");
  expect(modelField?.textContent).toContain("Pending");
  expect(modelField?.querySelector('[role="status"]')?.textContent).toBe(
    refusedModelProps.liveModel.reason,
  );
  expect(button("Revert Model")).toBeDefined();
  expect(customModelInput(root).value).toBe("custom-x");
  const effort = input("Effort");
  expect(effort.value).toBe("high");
  expect(effort.closest(".task-settings-field")?.textContent).toContain(
    "custom-x doesn't offer high. Choose an effort it supports.",
  );
  expect(root.querySelector('[role="alert"]')).toBeNull();
});

it("shows Pending without a Revert action when no revert target is available", () => {
  const { select, button } = mount({
    ...refusedModelProps,
    liveModel: { ...refusedModelProps.liveModel, revert: undefined },
  });
  expect(
    select("Model").closest(".task-settings-field")?.textContent,
  ).toContain("Pending");
  expect(button("Revert Model")).toBeUndefined();
});

it("shows that a waiting model change applies when the turn ends", () => {
  const { select, button } = mount({
    ...refusedModelProps,
    processing: true,
    liveModel: { status: "waiting", model: "small-model", effort: "low" },
  });
  const modelField = select("Model").closest(".task-settings-field");
  expect(modelField?.textContent).toContain("Pending");
  expect(modelField?.querySelector('[role="status"]')?.textContent).toBe(
    "Applies when the current turn ends",
  );
  expect(button("Revert Model")).toBeUndefined();
});

it.each(["Model", "Effort"] as const)(
  "writes the revert target and discards the buffered %s edit",
  async (field) => {
    const onOverridesChange = vi.fn();
    const { root, input, button, select, render } = mount({
      ...refusedModelProps,
      onOverridesChange,
    });
    const editor = field === "Model" ? customModelInput(root) : input("Effort");
    await typeText(editor, "other");
    const revert = button("Revert Model")!;
    await act(() => {
      revert.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true }));
      revert.focus();
      revert.click();
    });

    const overrides = refusedModelProps.liveModel.revert;
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(
      overrides,
      "model_class",
    );
    expect(customModelInput(root).value).toBe("custom-x");
    expect(input("Effort").value).toBe("high");
    render({
      ...refusedModelProps,
      onOverridesChange,
      overrides,
      liveModel: { status: "synced", model: "small-model", effort: "low" },
    });
    expect(select("Model").value).toBe("model:small");
    expect(root.querySelector(customModelField)).toBeNull();
    expect(input("Effort").value).toBe("");
  },
);

it("uses the first Custom Escape to discard the draft and the second to revert", async () => {
  const { root, onOverridesChange } = mount(refusedModelProps);
  const custom = customModelInput(root);
  await typeText(custom, "other");
  const documentKeyDown = vi.fn();
  document.addEventListener("keydown", documentKeyDown);
  try {
    await pressKey(custom, "Escape");
    expect(custom.value).toBe("custom-x");
    expect(onOverridesChange).not.toHaveBeenCalled();

    await pressKey(custom, "Escape");
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(
      refusedModelProps.liveModel.revert,
    );
    expect(documentKeyDown).not.toHaveBeenCalled();
  } finally {
    document.removeEventListener("keydown", documentKeyDown);
  }
});

it.each(["Model", "Effort"] as const)(
  "writes the revert target on Escape from %s without bubbling",
  async (field) => {
    const { input, select, onOverridesChange } = mount(refusedModelProps);
    const documentKeyDown = vi.fn();
    document.addEventListener("keydown", documentKeyDown);
    try {
      await pressKey(
        field === "Model" ? select(field) : input(field),
        "Escape",
      );
      expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(
        refusedModelProps.liveModel.revert,
      );
      expect(documentKeyDown).not.toHaveBeenCalled();
    } finally {
      document.removeEventListener("keydown", documentKeyDown);
    }
  },
);

it("keeps a buffered Custom edit through task end and commits it on blur", async () => {
  const { root, render, select, onOverridesChange } = mount(refusedModelProps);
  const custom = customModelInput(root);
  await typeText(custom, "other-model");

  render({ ...refusedModelProps, alive: false, liveModel: undefined });
  expect(select("Model").value).toBe("custom");
  expect(customModelInput(root).value).toBe("other-model");
  expect(onOverridesChange).not.toHaveBeenCalled();

  await act(() => {
    custom.blur();
  });
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({
    model_class: "other-model",
    effort: "high",
  });
});

it("keeps the saved Custom model when a task ends after a refusal", () => {
  const { root, select, button, render } = mount(refusedModelProps);
  expect(button("Revert Model")).toBeDefined();
  render({ ...refusedModelProps, alive: false, liveModel: undefined });

  expect(select("Model").value).toBe("custom");
  expect(customModelInput(root).value).toBe("custom-x");
  expect(button("Revert Model")).toBeUndefined();
});

const runningCustomModelProps = {
  mode: "existing",
  alive: true,
  agent: liveModelAgent,
  overrides: { model_class: "custom-x" },
  liveModel: { status: "synced", model: "custom-x", effort: "" },
} as const;

it("keeps the custom editor open after clearing the model of a task that just ended", async () => {
  const { root, select, render, onOverridesChange } = mount(
    runningCustomModelProps,
  );
  const ended = {
    ...runningCustomModelProps,
    alive: false,
    liveModel: undefined,
  };
  render(ended);

  const custom = customModelInput(root);
  await typeText(custom, "");
  await pressKey(custom, "Enter");
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith({});

  render({ ...ended, overrides: {} });
  expect(select("Model").value).toBe("custom");
  expect(customModelInput(root)).toBe(custom);
  expect(custom.value).toBe("");
});

it.each([
  ["after the task ended", false],
  ["while the task was still running", true],
] as const)(
  "keeps the custom editor focused after a stopped-task commit with focus acquired %s",
  async (_focusTiming, alive) => {
    const props = {
      ...runningCustomModelProps,
      alive,
      agent: {
        ...liveModelAgent,
        models: [{ name: "neon-probe", model: "gemini-4-neon", effort: "" }],
      },
    };
    const { root, select, render, onOverridesChange } = mount(props);
    const custom = customModelInput(root);
    await act(() => {
      custom.focus();
    });
    const ended = { ...props, alive: false, liveModel: undefined };
    if (alive) render(ended);
    expect(document.activeElement).toBe(custom);

    await typeText(custom, "neon-probe");
    await pressKey(custom, "Enter");
    const overrides = { model_class: "neon-probe" };
    expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(overrides);
    render({ ...ended, overrides });

    expect(select("Model").value).toBe("custom");
    expect(customModelInput(root)).toBe(custom);
    expect(custom.value).toBe("neon-probe");
    expect(document.activeElement).toBe(custom);
  },
);

it("selects the alias when its name is typed into a draft task's custom model field", async () => {
  const props = {
    mode: "draft",
    agent: smallModelAgent,
    overrides: { model_class: "custom-x" },
  } as const;
  const { root, select, render, onOverridesChange } = mount(props);
  await typeText(customModelInput(root), "small");
  const overrides = { model_class: "small" };
  expect(onOverridesChange).toHaveBeenCalledExactlyOnceWith(overrides);
  render({ ...props, overrides });

  expect(select("Model").value).toBe("model:small");
  expect(root.querySelector(customModelField)).toBeNull();
});

it("keeps Custom selected when a peer changes an unrelated setting on a live task", async () => {
  const props = {
    mode: "existing",
    alive: true,
    agent: smallModelAgent,
    overrides: { model_class: "small" },
    liveModel: { status: "synced", model: "small-model", effort: "low" },
  } as const;
  const { root, select, render, onOverridesChange } = mount(props);
  await chooseCustomModel(select("Model"));

  render({ ...props, overrides: { ...props.overrides, read_only: true } });
  expect(select("Model").value).toBe("custom");
  expect(customModelInput(root).value).toBe("small");
  expect(onOverridesChange).not.toHaveBeenCalled();
});
