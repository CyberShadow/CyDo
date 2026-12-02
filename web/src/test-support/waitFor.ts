import { vi } from "vitest";
import { hangTimeout } from "./hangTimeout";

// Polls outside act. Use act-owned waits for DOM updates that schedule passive effects.
export function waitFor<T>(callback: () => T | Promise<T>): Promise<T> {
  return vi.waitFor(callback, hangTimeout);
}
