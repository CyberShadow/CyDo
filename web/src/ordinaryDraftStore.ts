import { computeStatusClass } from "./taskStatus";
import type { RecoveredDraft, TaskState } from "./types";
import type { DraftUpdatedMessage } from "./protocol";

export type OrdinaryDraftUpdate = Pick<
  DraftUpdatedMessage,
  "old_draft" | "new_draft"
>;

export type OrdinaryDraftListener = (text: string) => void;
type SaveDraft = (text: string) => boolean;

export interface OrdinaryDraftStore {
  /** Observe blankness changes and removal of entries. */
  observePresence(listener: () => void): void;
  ensure(taskUuid: string, initialText: string): string;
  read(taskUuid: string): string | undefined;
  write(taskUuid: string, text: string): void;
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
  retire(taskUuid: string): void;
  clear(): void;
}

type Entry = {
  text: string;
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

const hasText = (text: string) => /\S/.test(text);

export function collectInputDraftTids(
  tasks: Iterable<TaskState>,
  store: Pick<OrdinaryDraftStore, "read">,
): Set<number> {
  const tids = new Set<number>();
  for (const task of tasks) {
    if (task.tid === null) continue;
    if (
      computeStatusClass({ ...task, hasMessages: task.messages.length > 0 }) ===
      "draft"
    )
      continue;
    if (hasText(store.read(task.uuid) ?? task.serverDraft ?? ""))
      tids.add(task.tid);
  }
  return tids;
}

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

export function createOrdinaryDraftStore(): OrdinaryDraftStore {
  let onPresenceChange: (() => void) | undefined;
  const entries = new Map<string, Entry>();

  const entryFor = (taskUuid: string) => {
    const entry = entries.get(taskUuid);
    if (!entry) throw new Error(`Missing ordinary draft: ${taskUuid}`);
    return entry;
  };

  const saveEntry = (entry: Entry, save: SaveDraft) => {
    if (save(entry.text)) entry.recoveryPending = false;
  };

  return {
    observePresence(listener) {
      if (onPresenceChange)
        throw new Error("Ordinary draft presence already has an observer");
      onPresenceChange = listener;
    },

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
      return initialText;
    },

    read(taskUuid) {
      return entries.get(taskUuid)?.text;
    },

    write(taskUuid, text) {
      const entry = entryFor(taskUuid);
      const presenceChanged = hasText(entry.text) !== hasText(text);
      entry.text = text;
      entry.listener?.(text);
      if (presenceChanged) onPresenceChange?.();
    },

    discard(taskUuid) {
      const entry = entryFor(taskUuid);
      const presenceChanged = hasText(entry.text);
      entry.text = "";
      entry.recoveryPending = false;
      entry.listener?.("");
      if (presenceChanged) onPresenceChange?.();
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
      const presenceChanged = hasText(current) !== hasText(next);
      entry.text = next;
      entry.recoveryPending = true;
      entry.listener?.(next);
      if (presenceChanged) onPresenceChange?.();
      return true;
    },

    saveRecovery(taskUuid, save) {
      const entry = entryFor(taskUuid);
      if (entry.recoveryPending) saveEntry(entry, save);
    },

    applyRemote(taskUuid, { old_draft, new_draft }) {
      const entry = entries.get(taskUuid) ?? {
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
      const presenceChanged = hasText(entry.text) !== hasText(new_draft);
      entry.text = new_draft;
      entry.recoveryPending = false;
      entry.listener?.(new_draft);
      if (presenceChanged) onPresenceChange?.();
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

    retire(taskUuid) {
      const entry = entries.get(taskUuid);
      entries.delete(taskUuid);
      entry?.onRetire?.();
      if (entry) onPresenceChange?.();
    },

    clear() {
      const retired = [...entries.values()];
      entries.clear();
      for (const entry of retired) entry.onRetire?.();
      if (retired.length) onPresenceChange?.();
    },
  };
}
