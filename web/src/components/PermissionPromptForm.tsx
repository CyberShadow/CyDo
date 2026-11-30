import type { RefObject } from "preact";
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks";

import { toolInputView, ToolCallLabel } from "./ToolCall";

interface Props {
  toolName: string;
  tool_server?: string;
  driver?: string;
  input: Record<string, unknown>;
  /** Why the agent's own safety checks flag the call, if they do. */
  reason?: string;
  /** When CyDo denies the call unanswered (Unix ms); absent: never. */
  expiresAt?: number;
  /** Answered: awaiting the agent taking the answer. */
  sending?: boolean;
  insertTextRef?: RefObject<((text: string) => void) | null>;
  onCancelTimeout: () => void;
  onAllow: () => void;
  onDeny: (message?: string) => void;
}

/** "m:ss" until `expiresAt`, never negative. */
export function formatTimeLeft(expiresAt: number, nowMs: number): string {
  const seconds = Math.max(0, Math.ceil((expiresAt - nowMs) / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

/** A countdown to when the prompt is denied unanswered. */
function PermissionPromptTimeout({ expiresAt }: { expiresAt: number }) {
  const [now, setNow] = useState(Date.now());
  useEffect(() => {
    const timer = setInterval(() => {
      setNow(Date.now());
    }, 1000);
    return () => {
      clearInterval(timer);
    };
  }, []);
  return (
    <span class="permission-prompt-timeout">
      Denied automatically in {formatTimeLeft(expiresAt, now)}
    </span>
  );
}

export function PermissionPromptForm({
  toolName,
  tool_server,
  driver,
  input,
  reason,
  expiresAt,
  sending,
  insertTextRef,
  onCancelTimeout,
  onAllow,
  onDeny,
}: Props) {
  const view = toolInputView(toolName, tool_server, driver, input, {});
  const [showDenyReason, setShowDenyReason] = useState(false);
  const [denyReason, setDenyReason] = useState("");

  const textareaRef = useRef<HTMLTextAreaElement>(null);

  useLayoutEffect(() => {
    if (!insertTextRef || !showDenyReason || sending) return;
    insertTextRef.current = (quoted) => {
      const textarea = textareaRef.current!;
      const previous = textarea.value;
      const value = previous ? `${previous.trimEnd()}\n\n${quoted}` : quoted;
      textarea.value = value;
      setDenyReason(value);
      textarea.focus();
      textarea.setSelectionRange(value.length, value.length);
      textarea.scrollTop = textarea.scrollHeight;
    };
    return () => {
      insertTextRef.current = null;
    };
  }, [insertTextRef, showDenyReason, sending]);

  return (
    <div class={`permission-prompt-form${sending ? " sending" : ""}`}>
      <div class="permission-prompt-header">
        <div class="permission-prompt-title">
          <span>Allow</span>
          <div class="permission-prompt-tool">
            <ToolCallLabel name={toolName} toolServer={tool_server} />
          </div>
          <span>?</span>
        </div>
        {sending ? (
          <span class="permission-prompt-sending">
            <span class="permission-prompt-spinner" />
            Sending…
          </span>
        ) : (
          expiresAt !== undefined && (
            <div class="permission-prompt-timer">
              <PermissionPromptTimeout expiresAt={expiresAt} />
              <button
                type="button"
                class="permission-prompt-cancel-timeout"
                title="Cancel the automatic denial and wait for your answer"
                aria-label="Cancel the automatic denial and wait for your answer"
                onClick={onCancelTimeout}
              >
                ×
              </button>
            </div>
          )
        )}
      </div>
      <div class="permission-prompt-tool-details">{view.subtitle}</div>
      <div class="permission-prompt-input">{view.body}</div>
      {reason && <div class="permission-prompt-reason">{reason}</div>}
      <div class="permission-prompt-actions">
        {showDenyReason ? (
          <>
            <textarea
              ref={textareaRef}
              class="text-input permission-deny-reason"
              placeholder="Reason (optional)"
              value={denyReason}
              onInput={(e) => {
                setDenyReason((e.target as HTMLTextAreaElement).value);
              }}
              autoFocus
              disabled={sending}
            />
            <button
              class="btn permission-deny-btn"
              onClick={() => {
                onDeny(denyReason || undefined);
              }}
              disabled={sending}
            >
              Deny
            </button>
          </>
        ) : (
          <button
            class="btn permission-deny-btn"
            onClick={() => {
              setShowDenyReason(true);
            }}
            disabled={sending}
          >
            Deny
          </button>
        )}
        <button
          class="btn permission-allow-btn"
          onClick={onAllow}
          disabled={sending}
        >
          Allow
        </button>
      </div>
    </div>
  );
}
