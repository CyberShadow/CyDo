import { TaskOrigin } from "./TaskOrigin";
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
  createdByTid?: number;
  mode: "draft" | "existing";
  alive: boolean;
  disabledReason?: string;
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

const titlePlaceholder = "Auto-generate";

function fieldTitle(value: string, reason?: string) {
  return value && reason ? `${value}\n${reason}` : value || reason;
}

export function TaskSettingsForm({
  defaults,
  overrides,
  agent,
  title,
  createdByTid,
  mode,
  alive,
  disabledReason,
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
      formRef
        .current!.querySelector('[role="alert"]')
        ?.scrollIntoView({ block: "nearest" });
    });
    return () => {
      cancelAnimationFrame(frame);
    };
  }, [firstError, rejectedPrompt, blockedSendAttempt]);
  const gate = gateOn(defaults);
  const [choosingCustomModel, setChoosingCustomModel] = useState(false);
  const id = useId();
  const effortList = `${id}-efforts`;
  const locked = (mode === "existing" && alive) || overridesLocked;
  const canEditTemplate = gate && !locked && !disabledReason;
  const editingTemplate = canEditTemplate && templateEditSelected;
  const lockedReason = locked
    ? mode === "existing" && alive
      ? "End the task to change settings"
      : "Overrides are locked while the draft change is pending"
    : undefined;
  const lockReasonId =
    lockedReason && !disabledReason ? `${id}-settings-lock` : undefined;
  const fieldsetReasonId = disabledReason ? `${id}-disabled-reason` : undefined;
  const describedBy = (...ids: (string | undefined)[]) =>
    [lockReasonId ?? fieldsetReasonId, ...ids].filter(Boolean).join(" ") ||
    undefined;
  const blockedReadOnly =
    !gate && defaults.read_only && overrides.read_only === false;
  const blockedNativeSubagents =
    !defaults.native_subagents_permitted &&
    overrides.allow_native_subagents === true;
  const storedIsolation = isolationFields.some((key) => overrides[key] != null);
  const blockedIsolation = !gate && storedIsolation;
  const defaultModelText = `Default (${defaults.model_class} → ${defaults.model})`;
  const baselineVerdictRank = verdicts.indexOf(
    defaults.unsandboxed_command_execution,
  );
  const allowedVerdicts = gate
    ? verdicts
    : verdicts.slice(0, baselineVerdictRank + 1);
  const savedVerdict = overrides.unsandboxed_command_execution;
  const defaultVerdictText = `Default (${defaults.unsandboxed_command_execution})`;
  const effortPlaceholder = defaults.effort
    ? `Default: ${defaults.effort}`
    : "Agent default";
  const blockedVerdict =
    savedVerdict != null && !allowedVerdicts.includes(savedVerdict);
  const blockedFirstTemplate = !gate && overrides.prompt_template != null;
  const blockedSystemTemplate =
    !gate && overrides.system_prompt_template != null;
  const gateReasonId =
    blockedReadOnly ||
    blockedVerdict ||
    blockedIsolation ||
    blockedFirstTemplate ||
    blockedSystemTemplate
      ? `${id}-privileged-refusals`
      : undefined;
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
  const promptPreview = () => {
    if (awaitingDraft || preview === undefined)
      return (
        <p class="task-settings-prompt-body">
          {awaitingDraft
            ? "Type a task description to preview the prompt"
            : "Waiting for prompt preview"}
        </p>
      );

    switch (preview.outcome) {
      case "rendered":
        return <pre class="task-settings-prompt-body">{preview.text}</pre>;
      case "none":
        return (
          <p class="task-settings-prompt-body">
            This task type has no system prompt.
          </p>
        );
      case "refused":
        return (
          <p class="task-settings-prompt-body">
            This template cannot be previewed.
          </p>
        );
      case "diagnostic":
        return (
          <p class="task-settings-prompt-body" role="alert">
            {preview.message}
          </p>
        );
      default: {
        const unhandled: never = preview;
        return unhandled;
      }
    }
  };
  const reset = (key: keyof TaskOverrides, keepCustomModel = false) => {
    if (key === "model_class") setChoosingCustomModel(keepCustomModel);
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
    label: string,
    onReset: () => void,
    reason?: string,
    refused = false,
  ) => (
    <span class="task-settings-modified">
      {refused ? "Refused" : "Modified"}
      <button
        type="button"
        class="msg-action-btn"
        aria-label={`Reset ${label}`}
        title={reason ?? disabledReason ?? `Reset ${label}`}
        aria-describedby={reason || disabledReason ? describedBy() : undefined}
        disabled={reason !== undefined}
        onClick={onReset}
      >
        ↺
      </button>
    </span>
  );
  const overrideMarker = (
    key: keyof TaskOverrides,
    refused = false,
    label = fieldLabels[key],
  ) =>
    overrides[key] != null &&
    marker(
      label,
      () => {
        reset(key);
      },
      lockedReason,
      refused,
    );
  const fieldLabel = (key: keyof TaskOverrides, refused = false) => (
    <div class="task-settings-label">
      <label for={`${id}-${key}`}>{fieldLabels[key]}</label>
      {overrideMarker(key, refused)}
    </div>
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
    key: "read_only" | "allow_native_subagents",
    reason?: string,
    refused: boolean = false,
  ) => (
    <div
      class={`task-panel-row task-settings-field${refused ? "" : " task-settings-check"}`}
      key={key}
    >
      {fieldLabel(key, refused)}
      {refused ? (
        <>
          <output
            id={`${id}-${key}`}
            aria-describedby={key === "read_only" ? gateReasonId : undefined}
          >
            Stored value “{String(overrides[key])}”
          </output>
          {key === "allow_native_subagents" && (
            <p class="task-settings-note">
              This task type can create tasks.
              {!gateReasonId && " Reset it to launch."}
            </p>
          )}
        </>
      ) : (
        <>
          <input
            id={`${id}-${key}`}
            aria-describedby={reason ? `${id}-${key}-reason` : describedBy()}
            class="checkbox"
            type="checkbox"
            checked={overrides[key] ?? defaults[key]}
            disabled={locked || reason !== undefined}
            onChange={(event) => {
              change(key, event.currentTarget.checked);
            }}
          />
          {reason && (
            <span id={`${id}-${key}-reason`} class="task-settings-note">
              {reason}
            </span>
          )}
        </>
      )}
      {showErrors(key)}
    </div>
  );

  return (
    <fieldset
      ref={formRef}
      class="task-settings-form"
      disabled={disabledReason !== undefined}
      aria-describedby={fieldsetReasonId}
      aria-label="Task settings"
    >
      {disabledReason && (
        <p
          id={`${id}-disabled-reason`}
          class="task-settings-note task-settings-form-reason"
        >
          {disabledReason}
        </p>
      )}
      {gateReasonId && (
        <p
          id={gateReasonId}
          class="task-settings-note task-settings-form-reason"
        >
          Privileged overrides are disabled. Reset the settings marked Refused
          to launch.
        </p>
      )}
      {lockReasonId && (
        <p
          id={lockReasonId}
          class="task-settings-note task-settings-form-reason"
        >
          {lockedReason}
        </p>
      )}
      {defaults.error && <p role="alert">{defaults.error}</p>}
      {showErrors()}
      <section class="task-panel-section">
        <h3>General</h3>
        <div class="task-panel-row task-settings-field">
          <div class="task-settings-label">
            <label for={`${id}-title`}>Title</label>
            {hasDraftTitle(title) &&
              marker("Title", () => {
                onTitleChange("");
              })}
          </div>
          <input
            id={`${id}-title`}
            aria-describedby={fieldsetReasonId}
            class="text-input"
            value={title}
            placeholder={titlePlaceholder}
            title={title || titlePlaceholder}
            onInput={(event) => {
              onTitleChange(event.currentTarget.value);
            }}
          />
          {showErrors("title")}
        </div>
        {createdByTid !== undefined && <TaskOrigin creatorTid={createdByTid} />}
      </section>
      <section class="task-panel-section">
        <h3>Model &amp; effort</h3>
        <div class="task-panel-row task-settings-field">
          {fieldLabel("model_class")}
          <select
            id={`${id}-model_class`}
            title={fieldTitle(
              modelClass ?? (customModel ? "Custom" : defaultModelText),
              lockedReason,
            )}
            class="text-input"
            aria-describedby={describedBy()}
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
            <option value="default">{defaultModelText}</option>
            {models.map(({ name }) => (
              <option key={name} value={`model:${name}`}>
                {name}
              </option>
            ))}
            <option value="custom">Custom</option>
          </select>
          {customModel && (
            <input
              aria-label="Custom model"
              title={fieldTitle(modelClass ?? "", lockedReason)}
              class="text-input"
              aria-describedby={describedBy()}
              disabled={locked}
              value={modelClass ?? ""}
              onInput={(event) => {
                const value = event.currentTarget.value;
                if (value === "") reset("model_class", true);
                else change("model_class", value);
              }}
            />
          )}
          {showErrors("model_class")}
        </div>
        {(agent.supports_effort || overrides.effort !== undefined) && (
          <div class="task-panel-row task-settings-field">
            {fieldLabel("effort")}
            <input
              id={`${id}-effort`}
              title={fieldTitle(
                overrides.effort || effortPlaceholder,
                agent.supports_effort
                  ? lockedReason
                  : "This agent does not support effort",
              )}
              placeholder={effortPlaceholder}
              class="text-input"
              list={effortList}
              aria-describedby={
                agent.supports_effort ? describedBy() : undefined
              }
              disabled={locked || !agent.supports_effort}
              value={overrides.effort ?? ""}
              onInput={(event) => {
                const value = event.currentTarget.value;
                if (value === "") reset("effort");
                else change("effort", value);
              }}
            />
            <datalist id={effortList}>
              {efforts.map((effort) => (
                <option key={effort} value={effort} />
              ))}
            </datalist>
            {showErrors("effort")}
          </div>
        )}
      </section>
      <section class="task-panel-section">
        <h3>Permissions</h3>
        {checkbox(
          "read_only",
          !gate && defaults.read_only
            ? "Required by this task type"
            : undefined,
          blockedReadOnly,
        )}
        {checkbox(
          "allow_native_subagents",
          !defaults.native_subagents_permitted
            ? "Disabled by the current configuration"
            : undefined,
          blockedNativeSubagents,
        )}
        <div class="task-panel-row task-settings-field">
          {fieldLabel("unsandboxed_command_execution", blockedVerdict)}
          {blockedVerdict ? (
            <>
              <output
                id={`${id}-unsandboxed_command_execution`}
                aria-describedby={gateReasonId}
              >
                {defaultVerdictText}
              </output>
              <p class="task-settings-note">Stored value “{savedVerdict}”</p>
            </>
          ) : (
            <select
              id={`${id}-unsandboxed_command_execution`}
              title={fieldTitle(
                savedVerdict ?? defaultVerdictText,
                lockedReason,
              )}
              class="text-input"
              aria-describedby={describedBy()}
              disabled={locked}
              value={savedVerdict ?? "default"}
              onChange={(event) => {
                const value = event.currentTarget.value;
                if (value === "default") reset("unsandboxed_command_execution");
                else change("unsandboxed_command_execution", value);
              }}
            >
              <option value="default">{defaultVerdictText}</option>
              {allowedVerdicts.map((verdict) => (
                <option key={verdict} value={verdict}>
                  {verdict}
                </option>
              ))}
            </select>
          )}
          {showErrors("unsandboxed_command_execution")}
        </div>
      </section>
      {(gate || storedIsolation) && (
        <section class="task-panel-section">
          <h3>Sandbox isolation</h3>
          <div
            class="task-panel-row task-settings-field task-settings-isolation-row"
            role="group"
            aria-labelledby={`${id}-isolation-label`}
            aria-describedby={
              blockedIsolation
                ? `${gateReasonId} ${id}-isolation-status`
                : `${id}-isolation-status`
            }
          >
            <span id={`${id}-isolation-label`}>Isolate</span>
            <div class="task-settings-isolation-controls">
              <div class="task-settings-choices">
                {isolationFields
                  .filter((key) => gate || overrides[key] != null)
                  .map((key) => (
                    <span class="task-settings-choice" key={key}>
                      <label>
                        <input
                          id={`${id}-${key}`}
                          class="checkbox"
                          type="checkbox"
                          checked={overrides[key] ?? defaults[key]}
                          aria-describedby={
                            blockedIsolation ? gateReasonId : describedBy()
                          }
                          disabled={locked || !gate}
                          onChange={(event) => {
                            change(key, event.currentTarget.checked);
                          }}
                        />
                        <span>{fieldLabels[key]}</span>
                      </label>
                      {overrideMarker(key, blockedIsolation)}
                    </span>
                  ))}
              </div>
              <p id={`${id}-isolation-status`} class="task-settings-note">
                {blockedIsolation
                  ? "Stored choices inactive."
                  : (overrides.isolate_filesystem ??
                        defaults.isolate_filesystem) ||
                      (overrides.isolate_processes ??
                        defaults.isolate_processes)
                    ? "Filesystem and/or process isolation uses Bubblewrap."
                    : (overrides.isolate_environment ??
                        defaults.isolate_environment)
                      ? "Environment only (no sandbox)."
                      : "No sandbox."}
              </p>
              {isolationFields.flatMap(showErrors)}
            </div>
          </div>
        </section>
      )}
      <section class="task-panel-section task-settings-prompt">
        <h3>Prompt</h3>
        <div class="task-panel-row">
          <div class="task-settings-label">
            <span>Template</span>
            {overrides[template] == null ? (
              <span class="task-settings-note">Default</span>
            ) : (
              overrideMarker(
                template,
                prompt === "first"
                  ? blockedFirstTemplate
                  : blockedSystemTemplate,
                "template",
              )
            )}
          </div>
          {mode === "draft" ? (
            <div
              class="task-settings-actions"
              role="group"
              aria-label="Prompt kind"
            >
              <button
                type="button"
                class="btn"
                aria-describedby={fieldsetReasonId}
                aria-pressed={prompt === "first"}
                onClick={() => {
                  setPrompt("first");
                }}
              >
                First message
              </button>
              <button
                type="button"
                class="btn"
                aria-describedby={fieldsetReasonId}
                aria-pressed={prompt === "system"}
                onClick={() => {
                  setPrompt("system");
                }}
              >
                System prompt
              </button>
            </div>
          ) : (
            <span>System prompt</span>
          )}
        </div>
        {canEditTemplate && (
          <div class="task-panel-row">
            <span>View</span>
            <div
              class="task-settings-actions"
              role="group"
              aria-label="Prompt view"
            >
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
              <button
                type="button"
                class="btn"
                aria-pressed={editingTemplate}
                onClick={() => {
                  setEditingTemplate(true);
                }}
              >
                Edit template
              </button>
            </div>
          </div>
        )}
        {editingTemplate ? (
          <textarea
            class="text-input task-settings-prompt-body"
            aria-label="Prompt template"
            value={overrides[template] ?? templateSource ?? ""}
            onInput={(event) => {
              change(template, event.currentTarget.value);
            }}
          />
        ) : (
          promptPreview()
        )}
        {showErrors(template)}
      </section>
    </fieldset>
  );
}
