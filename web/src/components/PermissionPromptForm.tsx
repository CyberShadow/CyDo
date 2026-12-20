import closeIcon from "../icons/close-14.svg?raw";
import type { RefObject } from "preact";
import { useEffect, useLayoutEffect, useRef, useState } from "preact/hooks";

import type {
  PermissionPromptDraft,
  PermissionPromptResponse,
} from "../protocol";
import { usePromptDraftSave } from "../usePromptDraftSave";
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
  /** The answer sent from here, awaiting the server's reply. */
  sending?: PermissionPromptResponse["behavior"];
  insertTextRef?: RefObject<((text: string) => void) | null>;
  draft: PermissionPromptDraft;
  onDraftEdit: (draft: PermissionPromptDraft) => void;
  onDraftSave: (draft: PermissionPromptDraft) => void;
  onCancelTimeout: () => void;
  allowForSession: boolean;
  denyReason: boolean;
  onAllow: () => void;
  onAllowForSession: () => void;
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
  draft,
  onDraftEdit,
  onDraftSave,
  onCancelTimeout,
  allowForSession,
  denyReason,
  onAllow,
  onAllowForSession,
  onDeny,
}: Props) {
  const view = toolInputView(toolName, tool_server, driver, input, {
    streaming: false,
  });
  const save = usePromptDraftSave(draft, onDraftSave);
  const focusOnOpen = useRef(false);

  const editReason = (reason: string) => {
    const next = { ...draft, reason };
    onDraftEdit(next);
    save.later(next);
  };

  const textareaRef = useRef<HTMLTextAreaElement>(null);

  useLayoutEffect(() => {
    if (focusOnOpen.current) {
      textareaRef.current!.focus();
      focusOnOpen.current = false;
    }

    if (
      !insertTextRef ||
      !denyReason ||
      !draft.reasonOpen ||
      sending !== undefined
    )
      return;
    insertTextRef.current = (quoted) => {
      const textarea = textareaRef.current!;
      const previous = textarea.value;
      const value = previous ? `${previous.trimEnd()}\n\n${quoted}` : quoted;
      textarea.value = value;
      editReason(value);
      textarea.focus();
      textarea.setSelectionRange(value.length, value.length);
      textarea.scrollTop = textarea.scrollHeight;
    };
    return () => {
      insertTextRef.current = null;
    };
  });

  return (
    <div class="permission-prompt-form">
      <div class="permission-prompt-header">
        <div class="permission-prompt-title">
          <span>Allow</span>
          <div class="permission-prompt-tool">
            <ToolCallLabel name={toolName} toolServer={tool_server} />
          </div>
          <span>?</span>
        </div>
        {expiresAt !== undefined && (
          <div class="permission-prompt-timer">
            <PermissionPromptTimeout expiresAt={expiresAt} />
            <button
              type="button"
              class="close-btn"
              title="Cancel the automatic denial and wait for your answer"
              aria-label="Cancel the automatic denial and wait for your answer"
              onClick={onCancelTimeout}
              disabled={sending !== undefined}
            >
              <span
                class="action-icon"
                aria-hidden="true"
                dangerouslySetInnerHTML={{ __html: closeIcon }}
              />
            </button>
          </div>
        )}
      </div>
      <div class="permission-prompt-content" data-quotable>
        <div class="permission-prompt-tool-details">{view.subtitle}</div>
        {view.body !== undefined && (
          <div class="permission-prompt-input">{view.body}</div>
        )}
        {reason && <div class="permission-prompt-reason">{reason}</div>}
      </div>
      <div class="permission-prompt-actions">
        {denyReason && draft.reasonOpen ? (
          <>
            <textarea
              ref={textareaRef}
              class="text-input permission-deny-reason"
              placeholder="Reason (optional)"
              value={draft.reason}
              onInput={(e) => {
                editReason(e.currentTarget.value);
              }}
              disabled={sending !== undefined}
            />
            <button
              class="btn permission-deny-btn"
              onClick={() => {
                save.cancel();
                onDeny(draft.reason || undefined);
              }}
              disabled={sending !== undefined}
            >
              {sending === "deny" ? "Sending…" : "Deny"}
            </button>
          </>
        ) : (
          <button
            class="btn permission-deny-btn"
            onClick={() => {
              if (!denyReason) {
                onDeny();
                return;
              }
              const next = { ...draft, reasonOpen: true };
              focusOnOpen.current = true;
              onDraftEdit(next);
              save.now(next);
            }}
            disabled={sending !== undefined}
          >
            {sending === "deny" ? "Sending…" : "Deny"}
          </button>
        )}
        {allowForSession && (
          <button
            class="btn"
            onClick={() => {
              save.cancel();
              onAllowForSession();
            }}
            disabled={sending !== undefined}
          >
            {sending === "allow_for_session" ? "Sending…" : "Allow for session"}
          </button>
        )}
        <button
          class="btn permission-allow-btn"
          onClick={() => {
            save.cancel();
            onAllow();
          }}
          disabled={sending !== undefined}
        >
          {sending === "allow" ? "Sending…" : "Allow"}
        </button>
      </div>
    </div>
  );
}
