export const RECONNECT_PROBE_INITIAL_MS = 1000;
export const RECONNECT_PROBE_MAX_MS = 10_000;

export function nextReconnectProbeDelay(ms: number) {
  return Math.min(ms * 2, RECONNECT_PROBE_MAX_MS);
}
