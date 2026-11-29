type ReloadAttempt = { from: string; to: string };
type MismatchAction = "reload" | "stale_server" | "reload_failed";

export function classifyProtocolMismatch(
  localBuildId: string,
  serverBuildId: string | null,
  lastAttempt: ReloadAttempt | null,
): MismatchAction {
  if (!serverBuildId || !localBuildId || localBuildId === serverBuildId)
    return "stale_server";
  if (lastAttempt?.from === localBuildId && lastAttempt.to === serverBuildId)
    return "reload_failed";
  return "reload";
}

const reloadAttemptKey = "cydo.protocolReload.v1";

export function readReloadAttempt(): ReloadAttempt | null {
  const value = sessionStorage.getItem(reloadAttemptKey);
  return value === null ? null : (JSON.parse(value) as ReloadAttempt);
}

export function recordReloadAttempt(attempt: ReloadAttempt): void {
  sessionStorage.setItem(reloadAttemptKey, JSON.stringify(attempt));
}

export function clearReloadAttempt(): void {
  sessionStorage.removeItem(reloadAttemptKey);
}
