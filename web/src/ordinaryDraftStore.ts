import { hasDraftText, trimD, trimEndD } from "./composerModel";

export type OrdinaryDraftListener = (text: string, prepended?: boolean) => void;
export type DraftSuggestionOrigin =
  | { traceId: string; action: "typed" }
  | { traceId: string; action: "fill" | "drag"; chipText: string };

export type SuggestionOutcome =
  | DraftSuggestionOrigin
  | { traceId: string; action: "click"; chipText: string };

export function abbreviateDraft(draft: string): string {
  const text = trimD(draft);
  let end = 0;
  let characterCount = 0;
  for (const codePoint of text) {
    if (characterCount === 300) break;
    end += codePoint.length;
    characterCount++;
  }
  const preview = trimEndD(
    text
      .slice(0, end)
      .split(/(?<=\n)/)
      .slice(0, 8)
      .join(""),
  );
  return preview.length < text.length ? preview + "…" : preview;
}

type Subscription = {
  listener: OrdinaryDraftListener;
  onRetire?: () => void;
};

export type OrdinaryDraftStore = ReturnType<typeof createOrdinaryDraftStore>;

export function createOrdinaryDraftStore(
  read: (uuid: string) => string | undefined = () => undefined,
  onEdit?: (uuid: string, text: string) => void,
) {
  const origins = new Map<string, DraftSuggestionOrigin>();
  const subscriptions = new Map<string, Subscription>();

  const retire = (uuid: string) => {
    origins.delete(uuid);
    const subscription = subscriptions.get(uuid);
    subscriptions.delete(uuid);
    subscription?.onRetire?.();
  };

  return {
    read,
    readSuggestionOrigin: (uuid: string) => origins.get(uuid),
    edit(uuid: string, text: string, start?: DraftSuggestionOrigin) {
      if (!hasDraftText(text)) origins.delete(uuid);
      else if (!hasDraftText(read(uuid) ?? "") && start)
        origins.set(uuid, start);
      onEdit?.(uuid, text);
    },
    publish(uuid: string, prepended: boolean, preserveOrigin: boolean) {
      if (!preserveOrigin) origins.delete(uuid);
      subscriptions.get(uuid)?.listener(read(uuid) ?? "", prepended);
    },
    register(
      uuid: string,
      listener: OrdinaryDraftListener,
      onRetire?: () => void,
    ) {
      if (subscriptions.has(uuid))
        throw new Error(`Ordinary draft already has a listener: ${uuid}`);
      const subscription = { listener, onRetire };
      subscriptions.set(uuid, subscription);
      const current = read(uuid);
      if (current !== undefined) listener(current);
      return () => {
        if (subscriptions.get(uuid) === subscription)
          subscriptions.delete(uuid);
      };
    },
    retire,
    clear() {
      for (const uuid of subscriptions.keys()) retire(uuid);
      origins.clear();
    },
  };
}
