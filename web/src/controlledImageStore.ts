import type { PendingImage } from "./draftImages";

export interface ControlledImageEntry {
  resetToken: number;
  generation: number;
  images: PendingImage[];
  reading: Set<symbol>;
  onChange?: () => void;
  refusals: readonly string[];
  listeners: Set<
    (
      images: PendingImage[],
      refusals: readonly string[],
      generation: number,
    ) => void
  >;
}

export interface ControlledImageStore {
  entries: Map<string, ControlledImageEntry>;
  onChange?: (key: string) => void;
}

export function createControlledImageStore(): ControlledImageStore {
  return { entries: new Map() };
}

export function controlledImageEntry(
  store: ControlledImageStore,
  key: string,
  resetToken: number,
): ControlledImageEntry {
  const existing = store.entries.get(key);
  if (existing?.resetToken === resetToken) return existing;
  const entry: ControlledImageEntry = {
    resetToken,
    onChange: () => store.onChange?.(key),
    reading: new Set(),
    generation: existing ? existing.generation + 1 : 0,
    images: [],
    refusals: [],
    listeners: new Set(),
  };
  store.entries.set(key, entry);
  if (existing) invalidateControlledImageEntry(existing, false);
  return entry;
}

export function controlledIntakeCount(entry: ControlledImageEntry): number {
  return entry.images.length + entry.reading.size;
}

function notifyControlledImageEntry(
  entry: ControlledImageEntry,
  changed: boolean,
) {
  if (changed) entry.onChange?.();
  for (const listener of entry.listeners) {
    listener(entry.images, entry.refusals, entry.generation);
  }
}

export function publishControlledImageEntry(
  entry: ControlledImageEntry,
  images: PendingImage[],
  refusals: readonly string[],
  notify = true,
  finishedRead?: symbol,
) {
  const readFinished =
    finishedRead !== undefined && entry.reading.delete(finishedRead);
  const imagesChanged = entry.images.length !== images.length;
  entry.images = images;
  entry.refusals = refusals;
  if (notify) notifyControlledImageEntry(entry, imagesChanged || readFinished);
}

export function beginControlledRead(entry: ControlledImageEntry): symbol {
  const token = Symbol();
  entry.reading.add(token);
  notifyControlledImageEntry(entry, true);
  return token;
}

export function endControlledRead(entry: ControlledImageEntry, token: symbol) {
  if (entry.reading.delete(token)) notifyControlledImageEntry(entry, true);
}

export function invalidateControlledImageEntry(
  entry: ControlledImageEntry,
  notify = true,
) {
  entry.generation++;
  delete entry.onChange;
  entry.reading.clear();
  publishControlledImageEntry(entry, [], [], notify);
  entry.listeners.clear();
}

export function retireControlledImage(
  store: ControlledImageStore,
  key: string,
) {
  const entry = store.entries.get(key);
  if (!entry) return;
  store.entries.delete(key);
  invalidateControlledImageEntry(entry, false);
}

export function resetControlledImageStore(store: ControlledImageStore) {
  const entries = Array.from(store.entries.values());
  store.entries.clear();
  for (const entry of entries) {
    invalidateControlledImageEntry(entry);
  }
}
