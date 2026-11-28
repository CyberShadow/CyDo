export interface FieldSync<T> {
  base: T;
  pending: readonly string[];
  rejected: string | null;
}

export function fieldSync<T>(base: T): FieldSync<T> {
  return { base, pending: [], rejected: null };
}

export function dirty<T>(sync: FieldSync<T>, desired: T, equal = Object.is) {
  return !equal(desired, sync.base);
}

export function sendField<T>(
  sync: FieldSync<T>,
  id: string,
  base: T,
): FieldSync<T> {
  return { base, pending: [...sync.pending, id], rejected: null };
}

export function settleField<T>(sync: FieldSync<T>, id: string, error?: string) {
  if (sync.pending[0] !== id)
    throw new Error("Out-of-order field result: " + id);
  const pending = sync.pending.slice(1);
  const superseded = pending.length > 0;
  return {
    sync: { ...sync, pending, rejected: superseded ? null : (error ?? null) },
    superseded,
  };
}

export function observeField<T>(
  sync: FieldSync<T>,
  desired: T,
  incoming: T,
  lastObserved: T,
  frozen: boolean,
  equal = Object.is,
): [FieldSync<T>, T] {
  if (sync.pending.length || equal(incoming, lastObserved))
    return [sync, desired];
  return [
    fieldSync(incoming),
    !frozen && !dirty(sync, desired, equal) ? incoming : desired,
  ];
}

export function rebaseField<T>(sync: FieldSync<T>, incoming: T): FieldSync<T> {
  if (sync.pending.length)
    throw new Error("Cannot rebase a field with pending writes");
  return fieldSync(incoming);
}
