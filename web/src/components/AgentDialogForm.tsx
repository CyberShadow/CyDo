import viewSourceIcon from "../icons/view-source-14.svg?raw";
import { useLayoutEffect, useRef, useState } from "preact/hooks";

import {
  draftedInputs,
  draftValue,
  formContent,
  initialFormInputs,
  readFormField,
  type AgentFormInput,
  type AgentFormInputs,
} from "../agentForm";
import { useDevMode } from "../devMode";
import type {
  AgentDialogResponseRequest,
  AgentFormField,
} from "../generated/protocol";
import type { AgentDialogDraft, PendingAgentDialog } from "../types";
import { usePromptDraftSave } from "../usePromptDraftSave";
import { LocalFileContext } from "./LocalFileContext";
import { Markdown } from "./Markdown";
import { PromptCountdown } from "./PromptCountdown";
import { SourceView } from "./SourceView";

interface Props {
  dialog: PendingAgentDialog;
  disabled: boolean;
  onResponse: (response: AgentDialogResponseRequest) => void;
  onDraftEdit: (draft: AgentDialogDraft) => void;
  onDraftSave: (draft: AgentDialogDraft) => void;
  onCancelTimeout: (tid: number, dialogId: string) => void;
}

const inputTypes: Record<string, string> = {
  email: "email",
  uri: "url",
  date: "date",
  "date-time": "datetime-local",
};

const optionLabel = (label: string) =>
  label === "" ? <em>(empty string)</em> : label;

function FormField({
  field,
  input,
  error,
  disabled,
  onInput,
}: {
  field: AgentFormField;
  input: AgentFormInput;
  error?: string;
  disabled: boolean;
  onInput: (input: AgentFormInput) => void;
}) {
  // Text inputs are uncontrolled: the browser reports no value for one it
  // cannot read, and writing that back would erase what the user typed. Only a
  // value from elsewhere is written into them.
  const [initial] = useState(input);
  const inputRef = useRef<HTMLInputElement>(null);
  useLayoutEffect(() => {
    const element = inputRef.current;
    if (element && input !== null && element.value !== input)
      element.value = input as string;
  }, [input]);
  const numeric = field.type === "number" || field.type === "integer";
  const toggle = (value: string) => {
    if (field.type === "choice")
      onInput(input === value && !field.required ? undefined : value);
    else {
      const chosen = input as string[];
      onInput(
        field
          .options!.map((option) => option.value)
          .filter((option) =>
            option === value
              ? !chosen.includes(option)
              : chosen.includes(option),
          ),
      );
    }
  };

  return (
    <div class="ask-user-form-question">
      {field.type === "boolean" ? (
        <label class="search-option">
          <input
            type="checkbox"
            class="checkbox"
            checked={input as boolean}
            onChange={(event) => {
              onInput(event.currentTarget.checked);
            }}
            disabled={disabled}
          />
          <span>{field.label}</span>
        </label>
      ) : (
        <div class="ask-question-text">{field.label}</div>
      )}
      {field.description && (
        <div class="ask-option-desc">{field.description}</div>
      )}
      {(field.type === "choice" || field.type === "choices") && (
        <>
          {field.type === "choices" && (
            <div class="ask-multi-hint">Select all that apply</div>
          )}
          <div class="ask-options-interactive">
            {field.options?.map((option) => {
              const selected =
                field.type === "choice"
                  ? input === option.value
                  : (input as string[]).includes(option.value);
              return (
                <button
                  key={option.value}
                  type="button"
                  class={`ask-option-btn ${selected ? "selected" : ""}`}
                  aria-pressed={selected}
                  onClick={() => {
                    toggle(option.value);
                  }}
                  disabled={disabled}
                >
                  <span class="ask-option-label">
                    {optionLabel(option.label)}
                  </span>
                </button>
              );
            })}
          </div>
        </>
      )}
      {(field.type === "text" || numeric) && (
        <input
          ref={inputRef}
          class="text-input"
          type={numeric ? "number" : (inputTypes[field.format ?? ""] ?? "text")}
          step={
            field.type === "integer"
              ? 1
              : numeric
                ? "any"
                : field.format === "date-time"
                  ? 1
                  : undefined
          }
          aria-label={field.label}
          aria-invalid={error !== undefined}
          defaultValue={initial as string}
          onInput={(event) => {
            const element = event.currentTarget;
            onInput(element.validity.badInput ? null : element.value);
          }}
          // Emptying a half-typed date fires no input event.
          onKeyUp={(event) => {
            const element = event.currentTarget;
            if (input === null && !element.validity.badInput)
              onInput(element.value);
          }}
          disabled={disabled}
        />
      )}
      {error && (
        <p class="task-settings-error" role="alert">
          {error}
        </p>
      )}
    </div>
  );
}

export function AgentDialogForm({
  dialog,
  disabled,
  onResponse,
  onDraftEdit,
  onDraftSave,
  onCancelTimeout,
}: Props) {
  const [selected, setSelected] = useState<string>();
  const [text, setText] = useState("");
  const [inputs, setInputs] = useState<AgentFormInputs>(() =>
    draftedInputs(initialFormInputs(dialog.fields ?? []), dialog.draft),
  );
  useLayoutEffect(() => {
    setInputs((inputs) => draftedInputs(inputs, dialog.draft));
  }, [dialog.draft]);
  const save = usePromptDraftSave(dialog.draft, onDraftSave);
  const [submitted, setSubmitted] = useState(false);
  const [sourceOpen, setSourceOpen] = useState(false);
  const devMode = useDevMode();
  const elicitation = dialog.kind === "form" || dialog.kind === "url";
  const fields = dialog.fields ?? [];
  const locked = disabled || dialog.sending !== undefined;
  const answers = fields.map((field) =>
    readFormField(field, inputs[field.key]),
  );

  const respond = (
    outcome: AgentDialogResponseRequest["outcome"],
    answer?: Pick<AgentDialogResponseRequest, "value" | "content">,
  ) => {
    // A refused answer leaves the form open, with its draft up to date.
    save.flush();
    onResponse({
      type: "agent_dialog_response",
      tid: dialog.tid,
      dialog_id: dialog.dialog_id,
      outcome,
      ...answer,
    });
  };
  const label = (
    outcome: AgentDialogResponseRequest["outcome"],
    text: string,
  ) => (dialog.sending === outcome ? "Sending…" : text);
  const cancelTimeout = () => {
    if (dialog.deadline_ms !== undefined)
      onCancelTimeout(dialog.tid, dialog.dialog_id);
  };
  const editField = (field: AgentFormField, input: AgentFormInput) => {
    cancelTimeout();
    setInputs((inputs) => ({ ...inputs, [field.key]: input }));
    const draft = { ...dialog.draft, [field.key]: draftValue(input) };
    onDraftEdit(draft);
    // Typing is saved once it pauses, a click right away.
    if (field.type === "boolean" || field.options) save.now(draft);
    else save.later(draft);
  };

  const submit = (form: HTMLFormElement) => {
    switch (dialog.kind) {
      case "input":
        respond("value", { value: text });
        break;
      case "select":
        if (selected !== undefined) respond("value", { value: selected });
        break;
      case "form": {
        setSubmitted(true);
        const questions = form.querySelectorAll(".ask-user-form-question");
        // Half-typing a date into an empty field fires no input event, so ask
        // the controls themselves what they cannot read.
        const read = { ...inputs };
        fields.forEach((field, index) => {
          const element =
            questions[index]!.querySelector<HTMLInputElement>(
              "input.text-input",
            );
          if (element?.validity.badInput) read[field.key] = null;
          else if (element && read[field.key] === null)
            read[field.key] = element.value;
        });
        setInputs(read);
        const invalid = fields.findIndex(
          (field) => readFormField(field, read[field.key]).error !== undefined,
        );
        if (invalid === -1) {
          respond("submitted", { content: formContent(fields, read) });
        } else {
          // A long form can leave the field's error outside the view.
          questions[invalid]!.querySelector<HTMLElement>(
            "input, button",
          )!.focus();
        }
        break;
      }
      case "url":
        respond("confirmed");
        break;
      case "confirm":
        break;
    }
  };

  return (
    <form
      class="ask-user-form agent-dialog-form"
      noValidate
      onSubmit={(event) => {
        event.preventDefault();
        submit(event.currentTarget);
      }}
    >
      {elicitation ? (
        <>
          <div class="permission-prompt-header">
            <div class="permission-prompt-title">
              <span>{dialog.server}</span>
              {devMode && dialog.source_seq != null && (
                <button
                  type="button"
                  class="msg-action-btn view-source-btn"
                  title="View source"
                  aria-expanded={sourceOpen}
                  onClick={() => {
                    setSourceOpen(!sourceOpen);
                  }}
                >
                  <span
                    class="action-icon"
                    dangerouslySetInnerHTML={{ __html: viewSourceIcon }}
                  />
                </button>
              )}
            </div>
            {dialog.deadline_ms !== undefined && (
              <PromptCountdown
                expiresAt={dialog.deadline_ms}
                outcome="Cancelled"
                cancelLabel="Stop the countdown and wait for your answer"
                disabled={locked}
                onCancel={cancelTimeout}
              />
            )}
          </div>
          {devMode && sourceOpen && dialog.source_seq != null && (
            <SourceView
              tid={dialog.tid}
              msg={{
                id: "agent-dialog",
                type: "system",
                content: [],
                rawSource: {
                  type: "agent/dialog_source",
                  dialog_id: dialog.dialog_id,
                  open: true,
                },
                seq: dialog.source_seq,
              }}
            />
          )}
          <LocalFileContext.Provider value={null}>
            <Markdown text={dialog.message ?? ""} class="ask-question-text" />
          </LocalFileContext.Provider>
          {dialog.kind === "form" &&
            fields.map((field, index) => (
              <FormField
                key={field.key}
                field={field}
                input={inputs[field.key]}
                error={submitted ? answers[index]!.error : undefined}
                disabled={locked}
                onInput={(input) => {
                  editField(field, input);
                }}
              />
            ))}
          {dialog.kind === "url" && (
            <div class="ask-user-form-question">
              <div class="ask-option">
                <div class="ask-option-label">{new URL(dialog.url!).host}</div>
                <div class="ask-option-desc">{dialog.url}</div>
              </div>
              <a href={dialog.url} target="_blank" rel="noopener noreferrer">
                Open link
              </a>
            </div>
          )}
          {dialog.error && (
            <p class="task-settings-error" role="alert">
              {dialog.error}
            </p>
          )}
        </>
      ) : (
        <div class="ask-user-form-question">
          <div class="ask-question-header">{dialog.title}</div>
          {dialog.message && (
            <div class="ask-question-text">{dialog.message}</div>
          )}
          {dialog.kind === "select" && (
            <div class="ask-options-interactive">
              {dialog.options!.map((option) => (
                <button
                  key={option}
                  type="button"
                  class={`ask-option-btn ${selected === option ? "selected" : ""}`}
                  aria-pressed={selected === option}
                  onClick={() => {
                    setSelected(option);
                  }}
                  disabled={locked}
                >
                  <span class="ask-option-label">{optionLabel(option)}</span>
                </button>
              ))}
            </div>
          )}
          {dialog.kind === "input" && (
            <input
              class="text-input"
              aria-label={dialog.title}
              placeholder={dialog.placeholder}
              value={text}
              onInput={(event) => {
                setText(event.currentTarget.value);
              }}
              disabled={locked}
            />
          )}
        </div>
      )}
      <div class="ask-submit-row">
        <button
          type="button"
          class="btn"
          title="Close without answering"
          disabled={locked}
          onClick={() => {
            respond("cancelled");
          }}
        >
          {label("cancelled", "Dismiss")}
        </button>
        {dialog.kind === "confirm" ? (
          <>
            <button
              type="button"
              class="btn"
              disabled={locked}
              onClick={() => {
                respond("declined");
              }}
            >
              {label("declined", "No")}
            </button>
            <button
              type="button"
              class="ask-submit-btn"
              disabled={locked}
              onClick={() => {
                respond("confirmed");
              }}
            >
              {label("confirmed", "Yes")}
            </button>
          </>
        ) : (
          <>
            {dialog.can_decline && (
              <button
                type="button"
                class="btn"
                title="Refuse this request"
                disabled={locked}
                onClick={() => {
                  respond("declined");
                }}
              >
                {label("declined", "Decline")}
              </button>
            )}
            <button
              type="submit"
              class="ask-submit-btn"
              disabled={
                locked || (dialog.kind === "select" && selected === undefined)
              }
            >
              {dialog.kind === "url"
                ? label("confirmed", "Continue")
                : label(
                    dialog.kind === "form" ? "submitted" : "value",
                    "Submit",
                  )}
            </button>
          </>
        )}
      </div>
    </form>
  );
}
