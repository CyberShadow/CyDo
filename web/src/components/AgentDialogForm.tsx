import { useState } from "preact/hooks";
import type {
  AgentDialogMessage,
  AgentDialogResponseRequest,
} from "../generated/protocol";

interface Props {
  dialog: AgentDialogMessage;
  disabled: boolean;
  onResponse: (response: AgentDialogResponseRequest) => void;
}

export function AgentDialogForm({ dialog, disabled, onResponse }: Props) {
  const [selected, setSelected] = useState<string>();
  const [input, setInput] = useState("");
  const respond = (
    outcome: AgentDialogResponseRequest["outcome"],
    value?: string,
  ) => {
    onResponse({
      type: "agent_dialog_response",
      tid: dialog.tid,
      dialog_id: dialog.dialog_id,
      outcome,
      value,
    });
  };

  return (
    <form
      class="ask-user-form agent-dialog-form"
      onSubmit={(event) => {
        event.preventDefault();
        if (dialog.kind === "input") respond("value", input);
        if (dialog.kind === "select" && selected !== undefined)
          respond("value", selected);
      }}
    >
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
                disabled={disabled}
              >
                <span class="ask-option-label">
                  {option === "" ? <em>(empty string)</em> : option}
                </span>
              </button>
            ))}
          </div>
        )}
        {dialog.kind === "input" && (
          <input
            class="text-input"
            aria-label={dialog.title}
            placeholder={dialog.placeholder}
            value={input}
            onInput={(event) => {
              setInput(event.currentTarget.value);
            }}
            disabled={disabled}
          />
        )}
      </div>
      <div class="ask-submit-row">
        <button
          type="button"
          class="btn"
          disabled={disabled}
          onClick={() => {
            respond("cancelled");
          }}
        >
          Dismiss
        </button>
        {dialog.kind === "confirm" ? (
          <>
            <button
              type="button"
              class="btn"
              disabled={disabled}
              onClick={() => {
                respond("declined");
              }}
            >
              No
            </button>
            <button
              type="button"
              class="ask-submit-btn"
              disabled={disabled}
              onClick={() => {
                respond("confirmed");
              }}
            >
              Yes
            </button>
          </>
        ) : (
          <button
            type="submit"
            class="ask-submit-btn"
            disabled={
              disabled || (dialog.kind === "select" && selected === undefined)
            }
          >
            Submit
          </button>
        )}
      </div>
    </form>
  );
}
