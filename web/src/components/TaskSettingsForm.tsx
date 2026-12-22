import resetIcon from "../icons/undo-14.svg?raw";
import { AgentPicker, type SavedAgentSelection } from "./AgentPicker";
import { TaskOrigin } from "./TaskOrigin";
import { hasDraftTitle, type TaskSettingsError } from "../draftReconciler";
import { effectiveEffort, inheritedEffort, pairForModel } from "../modelEffort";
import { useId, useLayoutEffect, useRef, useState } from "preact/hooks";
import type {
  HTMLAttributes,
  TargetedEvent,
  TargetedKeyboardEvent,
  RefObject,
} from "preact";
import type {
  AgentInfoEntry,
  TaskOverrides,
  TaskPromptsMessage,
  TaskSettingsDefaults,
  TaskLiveModel,
} from "../protocol";

interface TaskSettingsFields {
  overrides: TaskOverrides;
  liveModel?: TaskLiveModel;
  typePicker?: {
    options: readonly string[];
    selected: string;
    refusal?: string;
    refreshing?: boolean;
    onChange: (name: string) => void;
  };
  agentPicker?: {
    agents: readonly AgentInfoEntry[];
    selected: string;
    disabled?: boolean;
    savedSelection?: SavedAgentSelection;
    onChange: (name: string) => void;
  };
  title?: string;
  createdByTid?: number;
  alive: boolean;
  processing?: boolean;
  writePending?: boolean;
  disabledReason?: string;
  defaultsLoadingReason?: string;
  defaultsLoadingIdentity?: "agent" | "taskType";
  awaitingDraft?: boolean;
  prompts?: TaskPromptsMessage;
  errors: readonly TaskSettingsError[];
  overridesLocked?: boolean;
  titleLocked?: boolean;
  onTitleChange?: (title: string) => void;
  onOverridesChange: (
    overrides: TaskOverrides,
    field: keyof TaskOverrides,
  ) => void;
}

type TaskSettingsFormProps = TaskSettingsFields &
  (
    | {
        mode: "draft";
        defaults: TaskSettingsDefaults | undefined;
        agent: AgentInfoEntry | undefined;
      }
    | {
        mode: "existing";
        defaults: TaskSettingsDefaults | undefined;
        agent: AgentInfoEntry;
      }
  );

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
  status_file: "Status file",
  allow_native_subagents: "Native subagents",
  unsandboxed_command_execution: "Unsandboxed commands",
  isolate_filesystem: "Filesystem",
  isolate_processes: "Processes",
  isolate_environment: "Environment",
  prompt_template: "First message template",
  system_prompt_template: "System prompt template",
} satisfies Record<keyof TaskOverrides, string>;

const titlePlaceholder = "Auto-generate";

function fieldTitle(value: string, reason?: string) {
  return value && reason ? `${value}\n${reason}` : value || reason;
}

export function existingFieldStatus(
  field: keyof TaskOverrides | "agent" | "task_type",
  {
    alive,
    processing,
    applying,
  }: {
    alive: boolean;
    processing: boolean;
    applying: boolean;
  },
): "enabled" | { disabled: string } {
  if (field === "agent" || field === "task_type")
    return alive || processing
      ? { disabled: "End the task to change" }
      : "enabled";
  if (!alive) return "enabled";
  if (field !== "model_class" && field !== "effort")
    return { disabled: "End the task to change settings" };
  if (applying)
    return {
      disabled:
        field === "model_class"
          ? "Switching model…"
          : "Effort can be changed after the pending switch",
    };
  if (processing)
    return { disabled: `${fieldLabels[field]} can be switched between turns` };
  return "enabled";
}

type TextControl = HTMLInputElement | HTMLTextAreaElement;

interface SettingsTextProps extends Pick<
  HTMLAttributes<TextControl>,
  "id" | "class" | "aria-label" | "aria-describedby" | "title" | "onFocus"
> {
  mode: TaskSettingsFormProps["mode"];
  multiline?: boolean;
  disabled?: boolean;
  placeholder?: string;
  list?: string;
  value: string;
  onCommit: (value: string) => void;
  onDraftChange?: (active: boolean) => void;
  onEscape?: () => void;
  skipBlurTo?: RefObject<HTMLButtonElement>;
}

function SettingsText({ mode, disabled, ...props }: SettingsTextProps) {
  const {
    multiline,
    value,
    onCommit,
    onDraftChange,
    onEscape,
    skipBlurTo,
    ...attributes
  } = props;
  const Control = multiline ? "textarea" : "input";
  if (mode === "draft") {
    return (
      <Control
        {...attributes}
        value={value}
        disabled={disabled}
        onInput={(event: TargetedEvent<TextControl>) => {
          onCommit(event.currentTarget.value);
        }}
      />
    );
  }
  if (disabled) return <Control {...attributes} value={value} disabled />;
  return (
    <TextEditor
      {...props}
      onDraftChange={onDraftChange}
      onEscape={onEscape}
      skipBlurTo={skipBlurTo}
    />
  );
}

// Enter and user blur commit the mounted editor's buffer. Escape cancels it.
// Preact unmounts layout effects before removing the node (preact/src/diff/index.js
// unmount), so a blur caused by removal never reaches the native listener.
function TextEditor({
  multiline,
  value,
  onCommit,
  onDraftChange,
  onEscape,
  skipBlurTo,
  ...attributes
}: Omit<SettingsTextProps, "mode" | "disabled">) {
  const [draft, setDraft] = useState<string>();
  const ref = useRef<TextControl>(null);
  const Control = multiline ? "textarea" : "input";
  const commit = () => {
    if (draft === undefined) return;
    setDraft(undefined);
    if (draft !== value) onCommit(draft);
  };
  const hasDraft = draft !== undefined;
  useLayoutEffect(() => {
    if (!hasDraft || !onDraftChange) return;
    onDraftChange(true);
    return () => {
      onDraftChange(false);
    };
  }, [hasDraft, onDraftChange]);
  useLayoutEffect(() => {
    if (draft === undefined) return;
    const element: HTMLElement = ref.current!;
    const onBlur = (event: FocusEvent) => {
      if (!skipBlurTo?.current || event.relatedTarget !== skipBlurTo.current)
        commit();
    };
    element.addEventListener("blur", onBlur);
    return () => {
      element.removeEventListener("blur", onBlur);
    };
  });
  return (
    <Control
      {...attributes}
      ref={(element: TextControl | null) => {
        ref.current = element;
      }}
      value={draft ?? value}
      onInput={(event: TargetedEvent<TextControl>) => {
        setDraft(event.currentTarget.value);
      }}
      onKeyDown={(event: TargetedKeyboardEvent<TextControl>) => {
        if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
          event.preventDefault();
          commit();
        } else if (event.key === "Escape") {
          if (draft !== undefined) {
            event.stopPropagation();
            setDraft(undefined);
          } else if (onEscape) {
            event.stopPropagation();
            onEscape();
          }
        }
      }}
    />
  );
}

export function TaskSettingsForm({
  defaults,
  overrides,
  liveModel,
  agent,
  agentPicker,
  typePicker,
  title = "",
  createdByTid,
  mode,
  alive,
  processing = false,
  writePending = false,
  disabledReason,
  defaultsLoadingReason = "Loading task settings…",
  defaultsLoadingIdentity,
  awaitingDraft,
  prompts,
  errors,
  overridesLocked = false,
  titleLocked = false,
  onTitleChange,
  onOverridesChange,
}: TaskSettingsFormProps) {
  const rejectedTemplate = errors.find(
    ({ field }) =>
      field === "prompt_template" || field === "system_prompt_template",
  )?.field;
  const rejectedPrompt =
    rejectedTemplate === undefined ||
    (mode === "existing" && rejectedTemplate === "prompt_template")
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
  const firstError = errors[0]?.message ?? defaults?.error;
  const errorSelector =
    mode === "existing" && errors.length > 0
      ? ".task-settings-error"
      : '[role="alert"]';
  const formRef = useRef<HTMLFieldSetElement>(null);
  useLayoutEffect(() => {
    if (firstError === undefined) return;
    if (rejectedPrompt !== undefined) {
      setPrompt(rejectedPrompt);
      setEditingTemplate(true);
    }
    const frame = requestAnimationFrame(() => {
      formRef
        .current!.querySelector(errorSelector)
        ?.scrollIntoView({ block: "nearest" });
    });
    return () => {
      cancelAnimationFrame(frame);
    };
  }, [firstError, rejectedPrompt, errorSelector]);
  const defaultsLoading = defaults === undefined;
  const gate = defaults?.allow_privileged_overrides === true;
  const [customChoice, setCustomChoice] = useState<
    boolean | { liveFor: string | null }
  >(false);
  const [editingCustomModel, setEditingCustomModel] = useState(false);
  const [groupRevision, setGroupRevision] = useState(0);
  const modelWriteError =
    mode === "existing"
      ? errors.find(({ field }) => field === "model_class")
      : undefined;
  const revertModelButton = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    if (modelWriteError && !editingCustomModel) setCustomChoice(false);
  }, [modelWriteError]);
  const id = useId();
  const effortList = `${id}-efforts`;
  const fieldLock = (field: keyof TaskOverrides | "agent" | "task_type") => {
    if (
      mode === "existing" &&
      alive &&
      agent.supports_live_model_change &&
      !liveModel &&
      (field === "model_class" || field === "effort")
    )
      return "The task is starting";
    if (defaultsLoading && field !== "agent" && field !== "task_type")
      return defaultsLoadingReason;
    if (overridesLocked)
      return "Overrides are locked while the draft change is pending";
    const status = existingFieldStatus(field, {
      alive: mode === "existing" && alive,
      processing,
      applying: writePending || liveModel?.status === "applying",
    });
    return status === "enabled" ? undefined : status.disabled;
  };
  const lockedReason = fieldLock("system_prompt_template");
  const modelLock = fieldLock("model_class");
  const effortLock = fieldLock("effort");
  const modelReasonId =
    mode === "existing" && !defaultsLoading && modelLock
      ? `${id}-model-lock`
      : undefined;
  const effortReasonId =
    mode === "existing" && !defaultsLoading && effortLock
      ? `${id}-effort-lock`
      : undefined;
  const restartLock =
    mode === "existing" && !defaultsLoading ? lockedReason : undefined;
  const permissionsReasonId = restartLock
    ? `${id}-permissions-lock`
    : undefined;
  const isolationReasonId = restartLock ? `${id}-isolation-lock` : undefined;
  const promptReasonId = restartLock && gate ? `${id}-prompt-lock` : undefined;
  const formDisabled = disabledReason !== undefined;
  const existingTextDisabled = mode === "existing" && formDisabled;
  const canEditTemplate = gate && !lockedReason;
  // The fieldset key resets editor buffers without resetting the selected view.
  const editingTemplate =
    (canEditTemplate || defaultsLoading) && templateEditSelected;
  const lockReasonId =
    mode === "draft" && lockedReason && !disabledReason
      ? `${id}-settings-lock`
      : undefined;
  const reasonIds: Partial<Record<keyof TaskOverrides, string>> = {
    model_class: modelReasonId,
    effort: effortReasonId,
    read_only: permissionsReasonId,
    status_file: permissionsReasonId,
    allow_native_subagents: permissionsReasonId,
    unsandboxed_command_execution: permissionsReasonId,
    isolate_filesystem: isolationReasonId,
    isolate_processes: isolationReasonId,
    isolate_environment: isolationReasonId,
    system_prompt_template: promptReasonId,
  };
  const fieldsetReasonId = disabledReason ? `${id}-disabled-reason` : undefined;
  const loadingReasonId = defaultsLoading ? `${id}-loading-reason` : undefined;
  const describedBy = (...ids: (string | undefined)[]) =>
    [lockReasonId ?? fieldsetReasonId, loadingReasonId, ...ids]
      .filter(Boolean)
      .join(" ") || undefined;
  const blockedReadOnly =
    !gate && defaults?.read_only === true && overrides.read_only === false;
  const blockedNativeSubagents =
    defaults?.native_subagents_permitted === false &&
    overrides.allow_native_subagents === true;
  const visibleIsolationFields = isolationFields.filter(
    (key) => defaultsLoading || gate || overrides[key] != null,
  );
  const blockedIsolation =
    !defaultsLoading && !gate && visibleIsolationFields.length > 0;
  const defaultModelText = defaults
    ? `Default (${defaults.model_class} → ${defaults.model})`
    : "Default";
  const allowedVerdicts =
    defaults && !gate
      ? verdicts.slice(
          0,
          verdicts.indexOf(defaults.unsandboxed_command_execution) + 1,
        )
      : verdicts;
  const savedVerdict = overrides.unsandboxed_command_execution;
  const defaultVerdictText = defaults
    ? `Default (${defaults.unsandboxed_command_execution})`
    : "Default";
  const blockedVerdict =
    !defaultsLoading &&
    savedVerdict != null &&
    !allowedVerdicts.includes(savedVerdict);
  const blockedFirstTemplate =
    !defaultsLoading &&
    mode === "draft" &&
    !gate &&
    overrides.prompt_template != null;
  const blockedSystemTemplate =
    !defaultsLoading && !gate && overrides.system_prompt_template != null;
  const gateReasonId =
    blockedReadOnly ||
    blockedVerdict ||
    blockedIsolation ||
    blockedFirstTemplate ||
    blockedSystemTemplate
      ? `${id}-privileged-refusals`
      : undefined;
  const models = agent?.models ?? [];
  const modelClass = overrides.model_class;
  const selectedModel = models.find(({ name }) => name === modelClass);
  const isCustom = modelClass != null && selectedModel === undefined;
  const runningModel = mode === "existing" && alive ? liveModel : undefined;
  // A live choice follows this model through an optimistic write or restore.
  const chooseCustom = (model: string | null) => {
    setCustomChoice(runningModel ? { liveFor: model } : true);
  };
  const customChosen =
    customChoice === true ||
    (customChoice !== false && customChoice.liveFor === (modelClass ?? null));
  const pendingModel =
    runningModel?.status === "refused" || runningModel?.status === "waiting"
      ? runningModel
      : undefined;
  const pendingModelName = modelClass ?? defaults?.model_class ?? "Default";
  const displayedEffort =
    defaults &&
    (mode === "existing"
      ? inheritedEffort(modelClass, defaults, models)
      : defaults.effort);
  const effortPlaceholder =
    overrides.effort === ""
      ? "Agent default"
      : defaultsLoading
        ? "Default"
        : displayedEffort
          ? `Default: ${displayedEffort}`
          : "Agent default";
  const template =
    prompt === "first" ? "prompt_template" : "system_prompt_template";
  const templateSource =
    mode === "existing"
      ? defaults?.system_prompt_template
      : prompt === "first"
        ? (prompts?.first_message_template ?? defaults?.prompt_template)
        : (prompts?.system_prompt_template ?? defaults?.system_prompt_template);
  const effectiveTemplate = overrides[template] ?? templateSource;
  const preview =
    prompt === "first" ? prompts?.first_message : prompts?.system_prompt;
  const promptPreview = () => {
    if (defaultsLoading) return null;
    if (mode === "existing" && preview === undefined) {
      if (effectiveTemplate === null)
        return (
          <p class="task-settings-note">The rendered preview is loading.</p>
        );
      return (
        <>
          <p class="task-settings-note">
            Template source. The rendered preview is loading.
          </p>
          <pre class="task-settings-prompt-body">{effectiveTemplate}</pre>
        </>
      );
    }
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
          <p
            class={
              mode === "existing"
                ? "task-settings-note"
                : "task-settings-prompt-body"
            }
          >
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
  const reset = (key: keyof TaskOverrides) => {
    onOverridesChange(
      Object.fromEntries(
        Object.entries(overrides).filter(([name]) => name !== key),
      ),
      key,
    );
  };
  const change = <K extends keyof TaskOverrides>(
    key: K,
    value: TaskOverrides[K],
  ) => {
    onOverridesChange({ ...overrides, [key]: value }, key);
  };
  const pickModel = (model: string | null, keepCustomModel = false) => {
    if (!keepCustomModel) setCustomChoice(false);
    else if (mode === "existing" || model === null) chooseCustom(model);
    if (defaults) {
      onOverridesChange(
        pairForModel(
          overrides,
          runningModel?.effort,
          model,
          defaults,
          models,
          agent?.driver,
        ),
        "model_class",
      );
    } else if (model === null) {
      reset("model_class");
    } else {
      change("model_class", model);
    }
  };
  const revert = pendingModel?.revert;
  const revertModel =
    revert && !modelLock
      ? () => {
          setCustomChoice(false);
          setGroupRevision((n) => n + 1);
          onOverridesChange(revert, "model_class");
        }
      : undefined;
  const commitEffort = (value: string) => {
    if (value !== "") change("effort", value);
    else reset("effort");
  };
  const customModel = isCustom || customChosen || editingCustomModel;
  const marker = (
    label: string,
    onReset: (() => void) | undefined,
    reason?: string,
    refused = false,
    reasonId?: string,
    pending = false,
  ) => (
    <span class="task-settings-modified">
      {pending ? "Pending" : refused ? "Refused" : "Modified"}
      {onReset && (
        <button
          type="button"
          class="msg-action-btn"
          aria-label={`${pending ? "Revert" : "Reset"} ${label}`}
          title={
            reason ??
            disabledReason ??
            `${pending ? "Revert" : "Reset"} ${label}`
          }
          aria-describedby={
            reason || disabledReason ? describedBy(reasonId) : undefined
          }
          disabled={reason !== undefined}
          ref={pending ? revertModelButton : undefined}
          onPointerDown={
            pending
              ? (event) => {
                  // Keep the draft focused until Revert removes the editor.
                  event.preventDefault();
                }
              : undefined
          }
          onClick={onReset}
        >
          <span
            class="action-icon"
            aria-hidden="true"
            dangerouslySetInnerHTML={{ __html: resetIcon }}
          />
        </button>
      )}
    </span>
  );
  const overrideMarker = (
    key: keyof TaskOverrides,
    refused = false,
    label = fieldLabels[key],
  ) =>
    overrides[key] != null &&
    !(key === "status_file" && defaults?.status_file_refusal) &&
    marker(
      label,
      () => {
        reset(key);
      },
      fieldLock(key),
      refused,
      reasonIds[key],
    );
  const fieldLabel = (
    key: keyof TaskOverrides,
    refused = false,
    modifier = overrideMarker(key, refused),
  ) => (
    <div class="task-settings-label">
      <label for={`${id}-${key}`}>{fieldLabels[key]}</label>
      {modifier}
    </div>
  );
  const inlineErrorFields = new Set<string>();
  const renderErrors = (items: readonly TaskSettingsError[]) =>
    items.map(({ message }) => (
      <p
        key={message}
        role="alert"
        class={mode === "existing" ? "task-settings-error" : undefined}
      >
        {mode === "existing" && <strong>Change rejected. </strong>}
        {message}
        {mode === "existing" && (
          <>
            <br />
            {" Previous value restored."}
          </>
        )}
      </p>
    ));
  const renderInlineErrors = (
    field: keyof TaskOverrides | "title" | "agent" | "task_type",
  ) => {
    inlineErrorFields.add(field);
    return renderErrors(errors.filter((item) => item.field === field));
  };
  const checkbox = (
    key: "read_only" | "status_file" | "allow_native_subagents",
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
            aria-describedby={
              reason ? `${id}-${key}-reason` : describedBy(permissionsReasonId)
            }
            class="checkbox"
            type="checkbox"
            checked={
              key === "status_file" && defaults?.status_file_refusal
                ? false
                : (overrides[key] ?? defaults?.[key] ?? false)
            }
            indeterminate={defaultsLoading && overrides[key] === undefined}
            disabled={fieldLock(key) !== undefined || reason !== undefined}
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
      {renderInlineErrors(key)}
    </div>
  );

  const typeReason = typePicker?.refusal || fieldLock("task_type");
  const agentReason = fieldLock("agent");
  const showTypeLoading =
    defaultsLoadingIdentity === "taskType" && typePicker !== undefined;
  const loadingNote = loadingReasonId && (
    <p id={loadingReasonId} class="task-settings-note" role="status">
      {defaultsLoadingReason}
    </p>
  );
  const general = mode === "draft" && (
    <section class="task-panel-section">
      <h3>General</h3>
      <div class="task-panel-row task-settings-field">
        <div class="task-settings-label">
          <label for={`${id}-title`}>Title</label>
          {hasDraftTitle(title) &&
            marker(
              "Title",
              () => {
                onTitleChange!("");
              },
              titleLocked ? "Title is locked while Send is waiting" : undefined,
            )}
        </div>
        <input
          id={`${id}-title`}
          aria-describedby={fieldsetReasonId}
          class="text-input"
          value={title}
          disabled={titleLocked}
          placeholder={titlePlaceholder}
          title={title || titlePlaceholder}
          onInput={(event) => {
            onTitleChange!(event.currentTarget.value);
          }}
        />
        {renderInlineErrors("title")}
      </div>
      {createdByTid !== undefined && <TaskOrigin creatorTid={createdByTid} />}
    </section>
  );
  const showSelections = mode === "existing" || Boolean(agent && defaults);
  const sections = (
    <>
      {mode === "existing" && typePicker && (
        <section class="task-panel-section">
          <h3>Task type</h3>
          <div class="task-panel-row task-settings-field">
            <label class="task-settings-label" for={`${id}-task-type`}>
              Type
            </label>
            <select
              id={`${id}-task-type`}
              class="text-input"
              value={typePicker.selected}
              aria-describedby={
                typePicker.refreshing
                  ? loadingReasonId
                  : typeReason
                    ? `${id}-task-type-reason`
                    : undefined
              }
              disabled={typePicker.refreshing || Boolean(typeReason)}
              onChange={(event) => {
                typePicker.onChange(event.currentTarget.value);
              }}
            >
              {typePicker.options.map((option) => (
                <option key={option} value={option}>
                  {option}
                </option>
              ))}
            </select>
            {typeReason && (
              <p id={`${id}-task-type-reason`} class="task-settings-note">
                {typeReason}
              </p>
            )}
            {showTypeLoading && loadingNote}
            {renderInlineErrors("task_type")}
          </div>
        </section>
      )}
      <section class="task-panel-section">
        <h3>{agentPicker ? "Agent & model" : "Model & effort"}</h3>
        {agentPicker && (
          <div class="task-panel-row task-settings-field">
            <label class="task-settings-label" for={`${id}-agent`}>
              Agent
            </label>
            <AgentPicker
              {...agentPicker}
              id={`${id}-agent`}
              className="text-input"
              showConfiguredName
              describedBy={agentReason ? `${id}-agent-reason` : undefined}
              disabled={Boolean(agentReason) || agentPicker.disabled}
            />
            {agentReason && (
              <p id={`${id}-agent-reason`} class="task-settings-note">
                {agentReason}
              </p>
            )}
            {!showTypeLoading && loadingNote}
            {renderInlineErrors("agent")}
          </div>
        )}
        <div class="task-panel-row task-settings-field">
          {fieldLabel(
            "model_class",
            false,
            pendingModel
              ? marker(
                  "Model",
                  revert ? () => revertModel?.() : undefined,
                  modelLock,
                  false,
                  modelReasonId,
                  true,
                )
              : modelClass != null &&
                  marker(
                    "Model",
                    () => {
                      pickModel(null);
                    },
                    modelLock,
                    false,
                    modelReasonId,
                  ),
          )}
          <select
            id={`${id}-model_class`}
            title={fieldTitle(
              modelClass ?? (customModel ? "Custom" : defaultModelText),
              modelLock,
            )}
            class="text-input"
            aria-describedby={describedBy(modelReasonId)}
            disabled={modelLock !== undefined}
            value={
              customModel
                ? "custom"
                : modelClass == null
                  ? "default"
                  : `model:${modelClass}`
            }
            onChange={(event) => {
              const value = event.currentTarget.value;
              if (value === "custom") chooseCustom(modelClass ?? null);
              else pickModel(value === "default" ? null : value.slice(6));
            }}
            onKeyDown={(event) => {
              if (event.key === "Escape" && revertModel) {
                event.stopPropagation();
                revertModel();
              }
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
          {!agentPicker && !showTypeLoading && loadingNote}
          {customModel && (
            <SettingsText
              key={groupRevision}
              mode={mode}
              aria-label="Custom model"
              title={fieldTitle(modelClass ?? "", modelLock)}
              class="text-input"
              aria-describedby={describedBy(modelReasonId)}
              disabled={existingTextDisabled || modelLock !== undefined}
              value={modelClass ?? ""}
              onDraftChange={setEditingCustomModel}
              onFocus={
                mode === "existing"
                  ? () => {
                      chooseCustom(modelClass ?? null);
                    }
                  : undefined
              }
              onEscape={revertModel}
              skipBlurTo={revertModelButton}
              onCommit={(value) => {
                pickModel(value === "" ? null : value, true);
              }}
            />
          )}
          {modelReasonId && (
            <p id={modelReasonId} class="task-settings-note">
              {modelLock}
            </p>
          )}
          {pendingModel && (
            <p class="task-settings-note" role="status">
              {pendingModel.status === "waiting"
                ? "Applies when the current turn ends"
                : pendingModel.reason}
            </p>
          )}
          {renderInlineErrors("model_class")}
        </div>
        {(agent?.supports_effort || overrides.effort !== undefined) && (
          <div class="task-panel-row task-settings-field">
            {fieldLabel("effort")}
            <SettingsText
              key={groupRevision}
              mode={mode}
              id={`${id}-effort`}
              title={fieldTitle(
                overrides.effort || effortPlaceholder,
                agent?.supports_effort
                  ? effortLock
                  : "This agent does not support effort",
              )}
              placeholder={effortPlaceholder}
              class="text-input"
              list={effortList}
              aria-describedby={
                agent?.supports_effort
                  ? describedBy(effortReasonId)
                  : effortReasonId
              }
              disabled={
                existingTextDisabled ||
                effortLock !== undefined ||
                !agent?.supports_effort
              }
              value={overrides.effort ?? ""}
              onEscape={revertModel}
              skipBlurTo={revertModelButton}
              onCommit={commitEffort}
            />
            <datalist id={effortList}>
              {efforts.map((effort) => (
                <option key={effort} value={effort} />
              ))}
            </datalist>
            {effortReasonId && (
              <p id={effortReasonId} class="task-settings-note">
                {effortLock}
              </p>
            )}
            {pendingModel?.effort_unsupported && defaults && (
              <p class="task-settings-note">
                {pendingModelName} doesn't offer{" "}
                {effectiveEffort(overrides, defaults, models)}. Choose an effort
                it supports.
              </p>
            )}
            {renderInlineErrors("effort")}
          </div>
        )}
      </section>
      <section class="task-panel-section">
        <h3>Permissions</h3>
        {permissionsReasonId && (
          <p id={permissionsReasonId} class="task-settings-note">
            {restartLock}
          </p>
        )}
        {checkbox(
          "read_only",
          !gate && defaults?.read_only
            ? "Required by this task type"
            : undefined,
          blockedReadOnly,
        )}
        {checkbox("status_file", defaults?.status_file_refusal)}
        {checkbox(
          "allow_native_subagents",
          defaults?.native_subagents_permitted === false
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
              aria-describedby={describedBy(permissionsReasonId)}
              disabled={
                fieldLock("unsandboxed_command_execution") !== undefined
              }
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
          {renderInlineErrors("unsandboxed_command_execution")}
        </div>
      </section>
      {visibleIsolationFields.length > 0 && (
        <section class="task-panel-section">
          <h3>Sandbox isolation</h3>
          {isolationReasonId && (
            <p id={isolationReasonId} class="task-settings-note">
              {restartLock}
            </p>
          )}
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
                {visibleIsolationFields.map((key) => (
                  <span class="task-settings-choice" key={key}>
                    <label>
                      <input
                        id={`${id}-${key}`}
                        class="checkbox"
                        type="checkbox"
                        checked={overrides[key] ?? defaults?.[key] ?? false}
                        indeterminate={
                          defaultsLoading && overrides[key] === undefined
                        }
                        aria-describedby={
                          blockedIsolation
                            ? gateReasonId
                            : describedBy(isolationReasonId)
                        }
                        disabled={fieldLock(key) !== undefined || !gate}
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
                {defaultsLoading
                  ? null
                  : blockedIsolation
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
              {visibleIsolationFields.flatMap(renderInlineErrors)}
            </div>
          </div>
        </section>
      )}
      <section class="task-panel-section task-settings-prompt">
        <h3>Prompt</h3>
        {promptReasonId && (
          <p id={promptReasonId} class="task-settings-note">
            End the task to edit the template
          </p>
        )}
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
        {(canEditTemplate || defaultsLoading) && (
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
                aria-describedby={loadingReasonId}
                disabled={defaultsLoading}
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
                aria-describedby={loadingReasonId}
                disabled={defaultsLoading}
                onClick={() => {
                  setEditingTemplate(true);
                }}
              >
                Edit template
              </button>
            </div>
          </div>
        )}
        {mode === "existing" && renderInlineErrors(template)}
        {editingTemplate ? (
          <SettingsText
            mode={mode}
            multiline
            class="text-input task-settings-prompt-body"
            aria-label="Prompt template"
            disabled={defaultsLoading || existingTextDisabled}
            aria-describedby={loadingReasonId}
            value={effectiveTemplate ?? ""}
            onCommit={(value) => {
              change(template, value);
            }}
          />
        ) : (
          promptPreview()
        )}
        {!defaultsLoading && !gate && !lockedReason && !gateReasonId && (
          <p class="task-settings-note">
            Editing templates requires{" "}
            <code>sandbox.allow_privileged_task_overrides</code>.
          </p>
        )}
        {mode === "draft" && renderInlineErrors(template)}
      </section>
    </>
  );

  return (
    // Replace the existing fieldset so the browser cannot disable focused
    // descendants before TextEditor removes its native blur listener.
    <fieldset
      key={existingTextDisabled ? "disabled" : "enabled"}
      ref={formRef}
      class="task-settings-form"
      disabled={formDisabled}
      title={disabledReason}
      aria-describedby={fieldsetReasonId}
      aria-label="Task settings"
    >
      {disabledReason &&
        (mode === "existing" ? (
          <span id={fieldsetReasonId} hidden>
            {disabledReason}
          </span>
        ) : (
          <p
            id={`${id}-disabled-reason`}
            class="task-settings-note task-settings-form-reason"
          >
            {disabledReason}
          </p>
        ))}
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
      {defaults?.error && <p role="alert">{defaults.error}</p>}
      {renderErrors(
        errors.filter(
          ({ field }) =>
            field === undefined ||
            (mode === "existing" && !inlineErrorFields.has(field)) ||
            (!showSelections && field !== "title"),
        ),
      )}
      {general}
      {showSelections && sections}
    </fieldset>
  );
}
