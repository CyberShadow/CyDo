import type { RefObject } from "preact";
import { useEffect, useLayoutEffect, useRef } from "preact/hooks";
import type { UndoPending } from "../types";
import { PathDisplay } from "./PathDisplay";
import { useActionMenu } from "./useActionMenu";

export type UndoSelection = (
  revertConversation: boolean,
  revertFiles: boolean,
) => void;

export function UndoMenu({
  pending,
  buttonRef,
  onSelect,
  conversationDisabledReason,
  fileRevertRefusal,
  onDismiss,
  onRefresh,
}: {
  pending: Exclude<UndoPending, { kind: "applying" }>;
  buttonRef: RefObject<HTMLButtonElement>;
  onSelect: UndoSelection;
  conversationDisabledReason?: string;
  fileRevertRefusal?: string;
  onDismiss: () => void;
  onRefresh: () => void;
}) {
  const menuRef = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const menu = menuRef.current!;
    const list = menu.closest(".message-list");
    if (!list)
      throw new Error("UndoMenu must be mounted inside a message list");
    const row = menu.parentElement!;
    const button = buttonRef.current!;
    let frame: number | undefined;

    const place = () => {
      frame = undefined;
      const listRect = list.getBoundingClientRect();
      const rowRect = row.getBoundingClientRect();
      const top = Math.max(0, listRect.top + list.clientTop);
      const bottom = Math.min(
        window.innerHeight,
        listRect.top + list.clientTop + list.clientHeight,
      );
      if (rowRect.top < top || rowRect.bottom > bottom) {
        if (menu.contains(document.activeElement))
          button.focus({ preventScroll: true });
        onDismiss();
        return false;
      }

      const up = rowRect.top - top;
      const down = bottom - rowRect.bottom;
      const needed = menu.scrollHeight + menu.offsetHeight - menu.clientHeight;
      const opensDown = needed <= down || down >= up;
      menu.classList.toggle("undo-menu-up", !opensDown);
      menu.style.maxHeight = `${opensDown ? down : up}px`;
      menu.style.setProperty(
        "--undo-menu-width",
        `${rowRect.right - Math.max(0, listRect.left + list.clientLeft)}px`,
      );
      frame = requestAnimationFrame(place);
      return true;
    };

    button.scrollIntoView({ block: "nearest" });
    if (place()) menu.focus({ preventScroll: true });
    return () => {
      if (frame !== undefined) cancelAnimationFrame(frame);
    };
  }, [buttonRef, onDismiss]);
  const overlayRef = useActionMenu({
    buttonRef,
    menuRef,
    onDismiss,
    focusOnOpen: false,
  });

  useEffect(() => {
    if (pending.kind === "stale") onRefresh();
  }, [pending.kind, onRefresh]);

  const refreshing = pending.kind === "stale" || pending.kind === "requesting";
  const shown = refreshing ? pending.shown : pending;
  const disabled = refreshing || !shown?.scope;
  const combinedRefusal = conversationDisabledReason ?? fileRevertRefusal;
  return (
    <div
      class="undo-menu"
      role="menu"
      aria-label="Undo"
      tabIndex={-1}
      ref={menuRef}
    >
      <div class="undo-menu-content" ref={overlayRef}>
        <div class="undo-menu-header">
          {pending.retainsPrompt
            ? "Remove this response and later history?"
            : "Remove this message and later history?"}
        </div>
        {!shown ? (
          <div class="undo-menu-loading" role="status">
            Loading…
          </div>
        ) : (
          <>
            {shown.messagesRemoved > 0 && (
              <div class="undo-menu-count">
                {shown.messagesRemoved}{" "}
                {shown.kind === "codex_turns" ? "whole turn" : "message"}
                {shown.messagesRemoved !== 1 ? "s" : ""} will be removed.
              </div>
            )}
            {!refreshing && !shown.scope && (
              <div class="undo-menu-loading" role="status">
                Undo is unavailable until the agent’s history is up to date.
              </div>
            )}
            <button
              type="button"
              role="menuitem"
              aria-label="Undo conversation"
              disabled={disabled || conversationDisabledReason !== undefined}
              title={conversationDisabledReason}
              class="btn undo-menu-item"
              onClick={() => {
                onSelect(true, false);
              }}
            >
              <span>Undo conversation</span>
              <span class="undo-menu-item-detail">
                {pending.retainsPrompt
                  ? "The preceding prompt will remain."
                  : "Its prompt will return to the composer."}
              </span>
            </button>
            {shown.canRevertFiles && (
              <>
                <button
                  type="button"
                  role="menuitem"
                  class="btn undo-menu-item"
                  disabled={disabled || combinedRefusal !== undefined}
                  title={combinedRefusal}
                  onClick={() => {
                    onSelect(true, true);
                  }}
                >
                  Undo conversation + files
                </button>
                {!shown.filesRequireConversation && (
                  <button
                    type="button"
                    role="menuitem"
                    class="btn undo-menu-item"
                    disabled={disabled || fileRevertRefusal !== undefined}
                    title={fileRevertRefusal}
                    onClick={() => {
                      onSelect(false, true);
                    }}
                  >
                    Undo files only
                  </button>
                )}
              </>
            )}
            {shown.canRevertFiles && shown.fileChanges && (
              <div class="undo-menu-files">
                <div>
                  {shown.fileChanges.files && (
                    <>
                      Restores {shown.fileChanges.files.length} file
                      {shown.fileChanges.files.length === 1 ? "" : "s"}{" "}
                    </>
                  )}
                  {shown.fileChanges.insertions !== undefined &&
                    shown.fileChanges.deletions !== undefined && (
                      <>
                        <span class="diffstat-added">
                          +{shown.fileChanges.insertions}
                        </span>{" "}
                        <span class="diffstat-removed">
                          −{shown.fileChanges.deletions}
                        </span>
                      </>
                    )}
                </div>
                {shown.fileChanges.files && (
                  <ul class="undo-menu-paths">
                    {shown.fileChanges.files.map((path) => (
                      <li key={path}>
                        <PathDisplay path={path} />
                      </li>
                    ))}
                  </ul>
                )}
              </div>
            )}
            {shown.fileChanges && shown.fileChanges.failedBackup > 0 && (
              <div class="undo-menu-files-skipped">
                Leaves {shown.fileChanges.failedBackup} file
                {shown.fileChanges.failedBackup === 1 ? "" : "s"} unchanged
                because a backup failed.
              </div>
            )}
          </>
        )}
      </div>
    </div>
  );
}
