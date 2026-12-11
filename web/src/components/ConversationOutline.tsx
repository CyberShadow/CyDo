import { useLayoutEffect, useRef, useState } from "preact/hooks";
import type { ConversationOutlineEntry } from "../conversationOutline";
import { HistoryWindowRow } from "./HistoryWindowRow";
import closeIcon from "../icons/close.svg?raw";
import cydoIcon from "../icons/cydo.svg?raw";
import questionIcon from "../icons/question.svg?raw";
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

  const listRef = useRef<HTMLOListElement>(null);
  const expansionGeometry = useRef<{ top: number; height: number }>();
  const expanding = historyWindow?.expanding === true;
  useLayoutEffect(() => {
    const list = listRef.current!;
    if (expanding) {
      expansionGeometry.current = {
        top: list.getBoundingClientRect().top,
        height: list.scrollHeight,
      };
      return;
    }
    const previous = expansionGeometry.current;
    expansionGeometry.current = undefined;
    if (!previous) return;

    const scroll = list.scrollTop;
    const growth = list.scrollHeight - previous.height;
    if (scroll <= 0 || growth <= 0) return;

    // Load all removes the history row above the scrollport.
    const delta = growth + (list.getBoundingClientRect().top - previous.top);
    if (delta !== 0) list.scrollTop = scroll + delta;
  }, [expanding]);

  const contents = (
    <>
      <header>
        <h2>Conversation overview</h2>
        <button
          type="button"
          class="close-btn"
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
      <ol ref={listRef}>
        {entries.map((entry) => {
          const user = entry.kind === "user";
          const preview = entry.preview || "(no text)";
          const { badge, cydoLabel, cydoLabelIsPreview, questionCount } = entry;
          const question = questionCount !== undefined;
          const suffix =
            question && questionCount > 1 ? ` (+${questionCount - 1})` : "";
          const title = cydoLabelIsPreview
            ? cydoLabel
            : cydoLabel
              ? `${cydoLabel}: ${preview}`
              : preview + suffix;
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
                aria-label={
                  badge
                    ? `${badge.label} ${title}`
                    : cydoLabelIsPreview || (!question && !entry.preview)
                      ? title
                      : undefined
                }
                title={title}
              >
                <span
                  class={
                    question
                      ? "overview-text overview-question"
                      : "overview-text"
                  }
                >
                  <span class="overview-line">
                    {question && (
                      <span
                        class="action-icon"
                        role="img"
                        aria-label="Question"
                        title="Question"
                        dangerouslySetInnerHTML={{ __html: questionIcon }}
                      />
                    )}
                    {cydoLabel && (
                      <span
                        class="action-icon"
                        role={cydoLabelIsPreview ? undefined : "img"}
                        aria-hidden={cydoLabelIsPreview || undefined}
                        aria-label={cydoLabelIsPreview ? undefined : cydoLabel}
                        dangerouslySetInnerHTML={{ __html: cydoIcon }}
                      />
                    )}
                    {badge && (
                      <span class={`meta-badge ${badge.class}`}>
                        {badge.label}
                      </span>
                    )}
                    <span class="overview-preview">
                      {entry.preview ? (
                        preview
                      ) : (
                        <em class="overview-empty-preview">{preview}</em>
                      )}
                    </span>
                  </span>
                  {suffix && (
                    <span class="overview-question-count">{suffix}</span>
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
