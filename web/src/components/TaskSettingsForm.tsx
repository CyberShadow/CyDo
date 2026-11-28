import { hasDraftTitle, type TaskSettingsError } from "../draftReconciler";
import { useId, useLayoutEffect, useRef, useState } from "preact/hooks";
import type {
  AgentInfo,
  TaskOverrides,
  TaskPromptsMessage,
  TaskSettingsDefaults,
} from "../protocol";

interface TaskSettingsFormProps {
  defaults: TaskSettingsDefaults;
  overrides: TaskOverrides;
  agent: AgentInfo;
  title: string;
  mode: "draft" | "existing";
  alive: boolean;
  disabled?: boolean;
  awaitingDraft?: boolean;
  prompts?: TaskPromptsMessage;
  errors: readonly TaskSettingsError[];
  blockedSendAttempt?: number;
  overridesLocked?: boolean;
  onTitleChange: (title: string) => void;
  onOverridesChange: (overrides: TaskOverrides) => void;
}

const efforts = ["low", "medium", "high", "xhigh", "max"];
const verdicts = ["no", "ask", "yes"];
const isolationFields = [
  "isolate_filesystem",
  "isolate_processes",
  "isolate_environment",
] as const;

const fieldLabels = {
  model_class: "Model",
  effort: "Effort",
  read_only: "Read-only",
  allow_native_subagents: "Native subagents",
  unsandboxed_command_execution: "Unsandboxed commands",
  isolate_filesystem: "Filesystem",
  isolate_processes: "Processes",
  isolate_environment: "Environment",
  prompt_template: "First message template",
  system_prompt_template: "System prompt template",
} satisfies Record<keyof TaskOverrides, string>;

function gateOn(defaults: TaskSettingsDefaults): boolean {
  return defaults.allow_privileged_overrides;
}

export function TaskSettingsForm({
  defaults,
  overrides,
  agent,
  title,
  mode,
  alive,
  disabled,
  awaitingDraft,
  prompts,
  errors,
  blockedSendAttempt,
  overridesLocked = false,
  onTitleChange,
  onOverridesChange,
}: TaskSettingsFormProps) {
  const rejectedTemplate = errors.find(
    ({ field }) =>
      field === "prompt_template" || field === "system_prompt_template",
  )?.field;
  const rejectedPrompt =
    rejectedTemplate === undefined
      ? undefined
      : rejectedTemplate === "prompt_template"
        ? "first"
        : "system";
  const [prompt, setPrompt] = useState<"first" | "system">(
    rejectedPrompt ?? (mode === "draft" ? "first" : "system"),
  );
  const [templateEditSelected, setEditingTemplate] = useState(
    rejectedPrompt !== undefined,
  );
  const firstError = errors[0]?.message ?? defaults.error;
  const formRef = useRef<HTMLFieldSetElement>(null);
  useLayoutEffect(() => {
    if (firstError === undefined) return;
    if (rejectedPrompt !== undefined) {
      setPrompt(rejectedPrompt);
      setEditingTemplate(true);
    }
    const frame = requestAnimationFrame(() => {
      const form = formRef.current!;
      const alert = form.querySelector('[role="alert"]');
      const panel = form.closest<HTMLElement>(".task-panel");
      if (panel && alert) {
        const bounds = panel.getBoundingClientRect();
        const error = alert.getBoundingClientRect();
        if (error.top < bounds.top)
          panel.scrollTop += error.top - bounds.top - 16;
        else if (error.bottom > bounds.bottom)
          panel.scrollTop += error.bottom - bounds.bottom + 16;
      }
    });
    return () => {
      cancelAnimationFrame(frame);
    };
  }, [firstError, rejectedPrompt, blockedSendAttempt]);
  const gate = gateOn(defaults);
  const editingTemplate = gate && templateEditSelected;
  const [choosingCustomModel, setChoosingCustomModel] = useState(false);
  const effortList = useId();
  const locked = (mode === "existing" && alive) || overridesLocked;
  const baselineVerdictRank = verdicts.indexOf(
    defaults.unsandboxed_command_execution,
  );
  const allowedVerdicts = gate
    ? verdicts
    : verdicts.slice(0, baselineVerdictRank + 1);
  const savedVerdict = overrides.unsandboxed_command_execution;
  const blockedVerdict =
    savedVerdict != null && !allowedVerdicts.includes(savedVerdict);
  const models = agent.models ?? [];
  const modelClass = overrides.model_class;
  const isCustom =
    modelClass != null && !models.some(({ name }) => name === modelClass);
  const customModel = choosingCustomModel || isCustom;
  const template =
    prompt === "first" ? "prompt_template" : "system_prompt_template";
  const templateSource =
    prompt === "first"
      ? (prompts?.first_message_template ?? defaults.prompt_template)
      : (prompts?.system_prompt_template ?? defaults.system_prompt_template);
  const preview =
    prompt === "first" ? prompts?.first_message : prompts?.system_prompt;
  const renderPreview = () => {
    if (awaitingDraft) return null;
    if (preview === undefined) return <p>Waiting for prompt preview</p>;

    switch (preview.outcome) {
      case "rendered":
        return <pre>{preview.text}</pre>;
      case "none":
        return <p>This task type has no system prompt.</p>;
      case "refused":
        return <p>This template cannot be previewed.</p>;
      case "diagnostic":
        return <p role="alert">{preview.message}</p>;
      default: {
        const unhandled: never = preview;
        return unhandled;
      }
    }
  };

  const reset = (key: keyof TaskOverrides) => {
    if (key === "model_class") setChoosingCustomModel(false);
    onOverridesChange(
      Object.fromEntries(
        Object.entries(overrides).filter(([name]) => name !== key),
      ),
    );
  };
  const change = <K extends keyof TaskOverrides>(
    key: K,
    value: TaskOverrides[K],
  ) => {
    onOverridesChange({ ...overrides, [key]: value });
  };
  const marker = (
    key: keyof TaskOverrides,
    label: string,
    fallback: string,
    unavailable = false,
  ) =>
    overrides[key] == null ? (
      <small>Default ({fallback})</small>
    ) : (
      <span>
        <small>modified</small>{" "}
        <button
          type="button"
          class="btn"
          aria-label={`Reset ${label}`}
          disabled={unavailable}
          onClick={() => {
            reset(key);
          }}
        >
          ↺
        </button>
      </span>
    );
  const showErrors = (field?: keyof TaskOverrides | "title") =>
    errors
      .filter((item) => item.field === field)
      .map(({ message }) => (
        <p key={message} role="alert">
          {message}
        </p>
      ));
  const checkbox = (
    key:
      | "read_only"
      | "allow_native_subagents"
      | (typeof isolationFields)[number],
    unavailable: boolean,
    resetLocked = locked,
  ) => (
    <div class="task-settings-field" key={key}>
      <label class="search-option">
        <input
          class="checkbox"
          type="checkbox"
          checked={overrides[key] ?? defaults[key]}
          disabled={unavailable}
          onChange={(event) => {
            change(key, event.currentTarget.checked);
          }}
        />
        {fieldLabels[key]}
      </label>
      {marker(key, fieldLabels[key], defaults[key] ? "on" : "off", resetLocked)}
      {showErrors(key)}
    </div>
  );

  return (
    <fieldset
      ref={formRef}
      class="task-settings-form"
      disabled={disabled}
      aria-label="Task settings"
    >
      {defaults.error && <p role="alert">{defaults.error}</p>}
      {showErrors()}
      <div class="task-settings-fields">
        <div class="task-settings-field">
          <label>
            Title{" "}
            <input
              class="text-input"
              value={title}
              placeholder="Auto-generate"
              onInput={(event) => {
                onTitleChange(event.currentTarget.value);
              }}
            />
          </label>
          {hasDraftTitle(title) ? (
            <span>
              <small>modified</small>{" "}
              <button
                type="button"
                class="btn"
                aria-label="Reset Title"
                onClick={() => {
                  onTitleChange("");
                }}
              >
                ↺
              </button>
            </span>
          ) : (
            <small>Default (auto-generate)</small>
          )}
          {showErrors("title")}
        </div>
        <div class="task-settings-field">
          <label>
            Model{" "}
            <select
              class="text-input"
              disabled={locked}
              value={
                customModel
                  ? "custom"
                  : modelClass == null
                    ? "default"
                    : `model:${modelClass}`
              }
              onChange={(event) => {
                const value = event.currentTarget.value;
                setChoosingCustomModel(value === "custom");
                if (value === "default") reset("model_class");
                else if (value !== "custom")
                  change("model_class", value.slice(6));
              }}
            >
              <option value="default">
                Default ({defaults.model_class} → {defaults.model})
              </option>
              {models.map(({ name }) => (
                <option key={name} value={`model:${name}`}>
                  {name}
                </option>
              ))}
              <option value="custom">Custom</option>
            </select>
          </label>
          {customModel && (
            <input
              aria-label="Custom model"
              class="text-input"
              disabled={locked}
              value={modelClass ?? ""}
              onInput={(event) => {
                change("model_class", event.currentTarget.value);
              }}
            />
          )}
          {marker("model_class", "Model", defaults.model_class, locked)}
          {showErrors("model_class")}
        </div>
        {(agent.supports_effort || overrides.effort !== undefined) && (
          <div class="task-settings-field">
            <label>
              Effort{" "}
              <input
                class="text-input"
                list={effortList}
                disabled={locked || !agent.supports_effort}
                value={overrides.effort ?? defaults.effort}
                onInput={(event) => {
                  change("effort", event.currentTarget.value);
                }}
              />
            </label>
            <datalist id={effortList}>
              {efforts.map((effort) => (
                <option key={effort} value={effort} />
              ))}
            </datalist>
            {marker(
              "effort",
              "Effort",
              defaults.effort || "agent default",
              locked,
            )}
            {showErrors("effort")}
          </div>
        )}
        {checkbox("read_only", locked || (!gate && defaults.read_only))}
        {checkbox(
          "allow_native_subagents",
          locked || !defaults.native_subagents_permitted,
        )}
        <div class="task-settings-field">
          <label>
            Unsandboxed commands{" "}
            <select
              class="text-input"
              disabled={locked || blockedVerdict}
              value={savedVerdict ?? "default"}
              onChange={(event) => {
                const value = event.currentTarget.value;
                if (value === "default") reset("unsandboxed_command_execution");
                else change("unsandboxed_command_execution", value);
              }}
            >
              <option value="default">
                Default ({defaults.unsandboxed_command_execution})
              </option>
              {allowedVerdicts.map((verdict) => (
                <option key={verdict} value={verdict}>
                  {verdict}
                </option>
              ))}
              {blockedVerdict && (
                <option value={savedVerdict} disabled>
                  {savedVerdict}
                </option>
              )}
            </select>
          </label>
          {marker(
            "unsandboxed_command_execution",
            "Unsandboxed commands",
            defaults.unsandboxed_command_execution,
            locked,
          )}
          {showErrors("unsandboxed_command_execution")}
        </div>
      </div>
      {mode === "existing" && alive && (
        <small>End the task to change settings</small>
      )}
      {(gate || isolationFields.some((key) => overrides[key] != null)) && (
        <div class="task-settings-isolation">
          {isolationFields
            .filter((key) => gate || overrides[key] != null)
            .map((key) => checkbox(key, !gate || locked, locked))}
          {gate &&
            isolationFields.every(
              (key) => !(overrides[key] ?? defaults[key]),
            ) && <p>Sandbox disabled</p>}
        </div>
      )}
      <div class="task-settings-prompt">
        <div class="task-settings-actions">
          {mode === "draft" && (
            <button
              type="button"
              class="btn"
              aria-pressed={prompt === "first"}
              onClick={() => {
                setPrompt("first");
              }}
            >
              First message
            </button>
          )}
          <button
            type="button"
            class="btn"
            aria-pressed={prompt === "system"}
            onClick={() => {
              setPrompt("system");
            }}
          >
            System prompt
          </button>
          <button
            type="button"
            class="btn"
            aria-pressed={!editingTemplate}
            onClick={() => {
              setEditingTemplate(false);
            }}
          >
            Preview
          </button>
          {gate && (
            <button
              type="button"
              class="btn"
              aria-pressed={editingTemplate}
              disabled={locked}
              onClick={() => {
                setEditingTemplate(true);
              }}
            >
              Edit template
            </button>
          )}
          {marker(template, "template", "inherited template", locked)}
        </div>
        {awaitingDraft && <p>Type a task description to preview the prompt</p>}
        {editingTemplate ? (
          <textarea
            class="text-input"
            aria-label="Prompt template"
            value={overrides[template] ?? templateSource ?? ""}
            disabled={locked}
            onInput={(event) => {
              change(template, event.currentTarget.value);
            }}
          />
        ) : (
          renderPreview()
        )}
        {showErrors(template)}
      </div>
    </fieldset>
  );
}
