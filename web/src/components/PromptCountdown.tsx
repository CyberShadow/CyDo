import closeIcon from "../icons/close-14.svg?raw";
import { useEffect, useState } from "preact/hooks";

/** "m:ss" until `expiresAt`, never negative. */
export function formatTimeLeft(expiresAt: number, nowMs: number): string {
  const seconds = Math.max(0, Math.ceil((expiresAt - nowMs) / 1000));
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

/** A countdown to when a prompt is settled unanswered, and its stop button. */
export function PromptCountdown({
  expiresAt,
  outcome,
  cancelLabel,
  disabled,
  onCancel,
}: {
  expiresAt: number;
  /** What happens at the deadline, e.g. "Denied". */
  outcome: string;
  cancelLabel: string;
  disabled: boolean;
  onCancel: () => void;
}) {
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
    <div class="permission-prompt-timer">
      <span class="permission-prompt-timeout">
        {outcome} automatically in {formatTimeLeft(expiresAt, now)}
      </span>
      <button
        type="button"
        class="close-btn"
        title={cancelLabel}
        aria-label={cancelLabel}
        onClick={onCancel}
        disabled={disabled}
      >
        <span
          class="action-icon"
          aria-hidden="true"
          dangerouslySetInnerHTML={{ __html: closeIcon }}
        />
      </button>
    </div>
  );
}
