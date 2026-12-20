import { trimD, trimEndD } from "./composerModel";

export type OrdinaryDraftListener = (text: string, prepended?: boolean) => void;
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
  const subscriptions = new Map<string, Set<Subscription>>();

  const retire = (uuid: string) => {
    const listeners = subscriptions.get(uuid);
    subscriptions.delete(uuid);
    for (const subscription of listeners ?? []) subscription.onRetire?.();
  };

  return {
    read,
    edit(uuid: string, text: string) {
      onEdit?.(uuid, text);
    },
    publish(uuid: string, prepended: boolean) {
      const listeners = subscriptions.get(uuid);
      if (!listeners) return;
      const text = read(uuid) ?? "";
      for (const { listener } of listeners) listener(text, prepended);
    },
    register(
      uuid: string,
      listener: OrdinaryDraftListener,
      onRetire?: () => void,
    ) {
      const listeners = subscriptions.get(uuid) ?? new Set<Subscription>();
      subscriptions.set(uuid, listeners);
      const subscription = { listener, onRetire };
      listeners.add(subscription);
      const current = read(uuid);
      if (current !== undefined) listener(current);
      return () => {
        if (
          listeners.delete(subscription) &&
          listeners.size === 0 &&
          subscriptions.get(uuid) === listeners
        )
          subscriptions.delete(uuid);
      };
    },
    retire,
    clear() {
      for (const uuid of subscriptions.keys()) retire(uuid);
    },
  };
}
