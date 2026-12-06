import { useLayoutEffect, useState } from "preact/hooks";
import type { ConversationOutlineEntry } from "../conversationOutline";
import { HistoryWindowRow } from "./HistoryWindowRow";
import closeIcon from "../icons/close.svg?raw";
import { Modal } from "../overlay";

export function ConversationOutline({
  entries,
  historyWindow,
  loading = false,
  onSelect,
  onClose,
}: {
  entries: readonly ConversationOutlineEntry[];
  historyWindow?: Parameters<typeof HistoryWindowRow>[0] & { start: number };
  loading?: boolean;
  onSelect: (entry: ConversationOutlineEntry) => void;
  onClose: () => void;
}) {
  const [mobile, setMobile] = useState(false);

  useLayoutEffect(() => {
    const media = matchMedia("(max-width: 768px)");
    const update = () => {
      setMobile(media.matches);
    };
    update();
    media.addEventListener("change", update);
    return () => {
      media.removeEventListener("change", update);
    };
  }, []);

  const contents = (
    <>
      <header>
        <h2>Conversation overview</h2>
        <button
          type="button"
          class="file-viewer-close"
          onClick={onClose}
          aria-label="Close conversation overview"
        >
          <span
            class="action-icon"
            aria-hidden="true"
            dangerouslySetInnerHTML={{ __html: closeIcon }}
          />
        </button>
      </header>
      {loading && (
        <p class="overview-loading" role="status">
          Loading conversation…
        </p>
      )}
      {!loading && historyWindow && historyWindow.start > 0 && (
        <HistoryWindowRow {...historyWindow} />
      )}
      <ol>
        {entries.map((entry) => {
          const user = entry.kind === "user";
          const preview = entry.preview || "(no text)";
          return (
            <li
              key={entry.key}
              class={
                user
                  ? "overview-user"
                  : entry.final
                    ? "overview-final"
                    : "overview-intermediate"
              }
            >
              <button
                class={user ? "user-message" : "assistant-message"}
                type="button"
                onClick={() => {
                  onSelect(entry);
                }}
                aria-label={entry.preview ? undefined : preview}
                title={preview}
              >
                <span class="overview-text">
                  {entry.badge && (
                    <span class={`meta-badge ${entry.badge.class}`}>
                      {entry.badge.label}
                    </span>
                  )}
                  {entry.preview ? (
                    preview
                  ) : (
                    <em class="overview-empty-preview">{preview}</em>
                  )}
                </span>
              </button>
            </li>
          );
        })}
      </ol>
    </>
  );

  return mobile ? (
    <Modal
      class="conversation-overview"
      aria-label="Conversation overview"
      onClose={onClose}
      onKeyDown={(event) => {
        // Native dialogs can send focus to the browser chrome at a Tab boundary.
        if (event.key !== "Tab") return;
        const buttons = event.currentTarget.querySelectorAll<HTMLButtonElement>(
          "button:not(:disabled)",
        );
        const first = buttons[0]!;
        const last = buttons[buttons.length - 1]!;
        if (document.activeElement === (event.shiftKey ? first : last)) {
          event.preventDefault();
          (event.shiftKey ? last : first).focus();
        }
      }}
    >
      {contents}
    </Modal>
  ) : (
    <aside class="conversation-overview" aria-label="Conversation overview">
      {contents}
    </aside>
  );
}
