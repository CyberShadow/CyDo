import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

/** Read LF-terminated lines, leaving any partial append for the next read.
 * Writers create the file on first append, so a missing file has no lines. */
export function readCompleteLines(path: string): string[] {
  let bytes: Buffer;
  try {
    bytes = readFileSync(path);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw error;
  }
  const end = bytes.lastIndexOf(0x0a);
  return end < 0 ? [] : utf8.decode(bytes.subarray(0, end)).split("\n");
}

export function readCompleteJsonLines<T>(path: string): T[] {
  return readCompleteLines(path).map((line) => JSON.parse(line) as T);
}

const captureEnv = {
  anthropic: "MOCK_ANTHROPIC_CAPTURE",
  openai: "MOCK_OPENAI_CAPTURE",
  gemini: "MOCK_GEMINI_CAPTURE",
} as const;
export type MockCaptureApi = keyof typeof captureEnv;

/** Requests the mock API has recorded for one provider API, in arrival order. */
export function readMockCapture<T>(api: MockCaptureApi): T[] {
  const path = process.env[captureEnv[api]];
  assert.ok(path, `${captureEnv[api]} is unset`);
  return readCompleteJsonLines<T>(path);
}

/** Complete lines of the Copilot proxy log written by the test setup in flake.nix. */
export function readCopilotProxyLog(): string[] {
  return readCompleteLines("/tmp/copilot-proxy.log");
}
