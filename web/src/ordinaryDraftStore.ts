import { computeStatusClass } from "./taskStatus";
import type { TaskState } from "./types";
import type { DraftUpdatedMessage } from "./protocol";

export type OrdinaryDraftUpdate = Pick<
  DraftUpdatedMessage,
  "old_draft" | "new_draft"
>;

export type OrdinaryDraftListener = (text: string) => void;

export interface OrdinaryDraftStore {
  /** Observe blankness changes and removal of entries. */
  observePresence(listener: () => void): void;
  ensure(taskUuid: string, initialText: string): string;
  read(taskUuid: string): string | undefined;
  write(taskUuid: string, text: string): void;
  recover(taskUuid: string, text: string): void;
  saveRecovery(taskUuid: string, save: (text: string) => boolean): void;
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
  recovered: boolean;
  recoveryPending: boolean;
  listener: OrdinaryDraftListener | null;
  onRetire?: () => void;
};

export function applyRecoveredInputDraft(
  recovered: string,
  current: string,
  currentIsRecovery: boolean,
): string {
  if (current.length === 0) return recovered;
  if (!currentIsRecovery || current === recovered) return current;
  return `${current}\n\n${recovered}`;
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
        recovered: false,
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
      entry.recovered = false;
      entry.recoveryPending = false;
      entry.listener?.(text);
      if (presenceChanged) onPresenceChange?.();
    },

    recover(taskUuid, recovered) {
      const entry = entryFor(taskUuid);
      const next = applyRecoveredInputDraft(
        recovered,
        entry.text,
        entry.recovered,
      );
      if (next === entry.text) return;
      const presenceChanged = hasText(entry.text) !== hasText(next);
      entry.text = next;
      entry.recovered = true;
      entry.recoveryPending = true;
      entry.listener?.(next);
      if (presenceChanged) onPresenceChange?.();
    },

    saveRecovery(taskUuid, save) {
      const entry = entryFor(taskUuid);
      if (entry.recoveryPending && save(entry.text))
        entry.recoveryPending = false;
    },

    applyRemote(taskUuid, { old_draft, new_draft }) {
      const entry = entries.get(taskUuid) ?? {
        text: old_draft,
        recovered: false,
        recoveryPending: false,
        listener: null,
      };
      entries.set(taskUuid, entry);
      if (entry.text !== "" && entry.text !== old_draft) return false;
      if (entry.text !== new_draft) {
        entry.recovered = false;
        entry.recoveryPending = false;
      }
      const presenceChanged = hasText(entry.text) !== hasText(new_draft);
      entry.text = new_draft;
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
