import type { RecoveredDraft } from "./types";
import type { DraftUpdatedMessage } from "./protocol";

export type OrdinaryDraftUpdate = Pick<
  DraftUpdatedMessage,
  "old_draft" | "new_draft"
>;

export type OrdinaryDraftListener = (text: string) => void;
export type DraftSuggestionOrigin =
  | { traceId: string; action: "typed" }
  | { traceId: string; action: "fill" | "drag"; chipText: string };

export type SuggestionOutcome =
  | DraftSuggestionOrigin
  | { traceId: string; action: "click"; chipText: string };

type SaveDraft = (text: string) => boolean;

export interface OrdinaryDraftStore {
  ensure(taskUuid: string, initialText: string): string;
  read(taskUuid: string): string | undefined;
  readSuggestionOrigin(taskUuid: string): DraftSuggestionOrigin | undefined;
  presence(taskUuid: string): boolean | undefined;
  edit(
    taskUuid: string,
    text: string,
    start: DraftSuggestionOrigin | undefined,
  ): void;
  write(taskUuid: string, text: string): void;
  restoreSuggestionOrigin(
    taskUuid: string,
    origin: DraftSuggestionOrigin,
  ): void;
  discard(taskUuid: string): void;
  save(taskUuid: string, save: SaveDraft): void;
  recover(taskUuid: string, drafts: readonly RecoveredDraft[]): boolean;
  saveRecovery(taskUuid: string, save: SaveDraft): void;
  applyRemote(taskUuid: string, update: OrdinaryDraftUpdate): boolean;
  register(
    taskUuid: string,
    listener: OrdinaryDraftListener,
    onRetire?: () => void,
  ): () => void;
  retire(taskUuid: string, publishPresence?: boolean): void;
  clear(): void;
}

type Entry = {
  text: string;
  suggestionOrigin?: DraftSuggestionOrigin;
  recoveredSeq: number;
  recoveryPending: boolean;
  listener: OrdinaryDraftListener | null;
  onRetire?: () => void;
};

export function normalizeTextareaValue(text: string): string {
  return text.replace(/\r\n?/g, "\n");
}

export function applyRecoveredInputDraft(
  recovered: string,
  current: string,
): string {
  const recoveredValue = normalizeTextareaValue(recovered);
  const currentValue = normalizeTextareaValue(current);
  if (currentValue.trim() === recoveredValue.trim()) return currentValue;
  const trimmedStart = currentValue.trimStart();
  return trimmedStart
    ? `${recoveredValue.trimEnd()}\n\n${trimmedStart}`
    : recoveredValue;
}

export const hasDraftText = (text: string) => /\S/.test(text);

export function abbreviateDraft(draft: string): string {
  const text = draft.trim();
  let end = 0;
  let characterCount = 0;
  for (const codePoint of text) {
    if (characterCount === 300) break;
    end += codePoint.length;
    characterCount++;
  }
  const preview = text
    .slice(0, end)
    .split(/(?<=\n)/)
    .slice(0, 8)
    .join("")
    .trimEnd();
  return preview.length < text.length ? preview + "…" : preview;
}

export function createOrdinaryDraftStore(
  onPresenceChange?: (uuid: string, present: boolean | undefined) => void,
): OrdinaryDraftStore {
  const entries = new Map<string, Entry>();

  const entryFor = (taskUuid: string) => {
    const entry = entries.get(taskUuid);
    if (!entry) throw new Error(`Missing ordinary draft: ${taskUuid}`);
    return entry;
  };

  const updateText = (taskUuid: string, entry: Entry, text: string) => {
    const present = hasDraftText(text);
    const presenceChanged = hasDraftText(entry.text) !== present;
    entry.text = text;
    entry.listener?.(text);
    if (presenceChanged) onPresenceChange?.(taskUuid, present);
  };

  const saveEntry = (entry: Entry, save: SaveDraft) => {
    if (save(entry.text)) entry.recoveryPending = false;
  };

  return {
    ensure(taskUuid, initialText) {
      // Callers seed with the server draft, preserving the effective text.
      const existing = entries.get(taskUuid);
      if (existing) return existing.text;
      entries.set(taskUuid, {
        text: initialText,
        recoveredSeq: 0,
        recoveryPending: false,
        listener: null,
      });
      onPresenceChange?.(taskUuid, hasDraftText(initialText));
      return initialText;
    },

    read(taskUuid) {
      return entries.get(taskUuid)?.text;
    },

    readSuggestionOrigin(taskUuid) {
      return entries.get(taskUuid)?.suggestionOrigin;
    },

    presence(taskUuid) {
      const entry = entries.get(taskUuid);
      return entry && hasDraftText(entry.text);
    },

    edit(taskUuid, text, start) {
      const entry = entryFor(taskUuid);
      if (!hasDraftText(text)) entry.suggestionOrigin = undefined;
      else if (!hasDraftText(entry.text)) entry.suggestionOrigin = start;
      updateText(taskUuid, entry, text);
    },

    write(taskUuid, text) {
      const entry = entryFor(taskUuid);
      if (text !== entry.text) entry.suggestionOrigin = undefined;
      updateText(taskUuid, entry, text);
    },

    restoreSuggestionOrigin(taskUuid, origin) {
      const entry = entryFor(taskUuid);
      if (!hasDraftText(entry.text) || entry.suggestionOrigin)
        throw new Error(
          `Cannot restore suggestion origin for draft: ${taskUuid}`,
        );
      entry.suggestionOrigin = origin;
    },

    discard(taskUuid) {
      const entry = entryFor(taskUuid);
      const presenceChanged = hasDraftText(entry.text);
      entry.text = "";
      entry.suggestionOrigin = undefined;
      entry.recoveryPending = false;
      entry.listener?.("");
      if (presenceChanged) onPresenceChange?.(taskUuid, false);
    },

    save(taskUuid, save) {
      saveEntry(entryFor(taskUuid), save);
    },

    recover(taskUuid, drafts) {
      const entry = entryFor(taskUuid);
      const current = normalizeTextareaValue(entry.text);
      let next = current;
      for (const { seq, text } of drafts) {
        if (seq <= entry.recoveredSeq) continue;
        next = applyRecoveredInputDraft(text, next);
        entry.recoveredSeq = seq;
      }
      if (next === current) return false;
      const presenceChanged = hasDraftText(current) !== hasDraftText(next);
      entry.text = next;
      entry.suggestionOrigin = undefined;
      entry.recoveryPending = true;
      entry.listener?.(next);
      if (presenceChanged) onPresenceChange?.(taskUuid, hasDraftText(next));
      return true;
    },

    saveRecovery(taskUuid, save) {
      const entry = entryFor(taskUuid);
      if (entry.recoveryPending) saveEntry(entry, save);
    },

    applyRemote(taskUuid, { old_draft, new_draft }) {
      const existing = entries.get(taskUuid);
      const entry = existing ?? {
        text: old_draft,
        recoveredSeq: 0,
        recoveryPending: false,
        listener: null,
      };
      entries.set(taskUuid, entry);
      if (
        entry.text !== old_draft &&
        (entry.recoveryPending || entry.text !== "")
      )
        return false;
      if (entry.text !== new_draft) entry.suggestionOrigin = undefined;
      entry.text = new_draft;
      entry.recoveryPending = false;
      entry.listener?.(new_draft);
      return true;
    },

    register(taskUuid, listener, onRetire) {
      const entry = entryFor(taskUuid);
      if (entry.listener)
        throw new Error(`Ordinary draft already has a listener: ${taskUuid}`);
      entry.listener = listener;
      entry.onRetire = onRetire;
      listener(entry.text);
      return () => {
        if (entries.get(taskUuid) === entry && entry.listener === listener) {
          entry.listener = null;
          entry.onRetire = undefined;
        }
      };
    },

    retire(taskUuid, publishPresence = true) {
      const entry = entries.get(taskUuid);
      entries.delete(taskUuid);
      entry?.onRetire?.();
      if (entry && publishPresence) onPresenceChange?.(taskUuid, undefined);
    },

    clear() {
      const retired = [...entries];
      entries.clear();
      for (const [uuid, entry] of retired) {
        entry.onRetire?.();
        onPresenceChange?.(uuid, undefined);
      }
    },
  };
}
