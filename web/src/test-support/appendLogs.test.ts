import { appendFileSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  readCompleteJsonLines,
  readCompleteLines,
  readMockCapture,
} from "./appendLogs";

let directory: string;
let logPath: string;

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "cydo-append-logs-"));
  logPath = join(directory, "capture.jsonl");
});

afterEach(() => {
  vi.unstubAllEnvs();
  rmSync(directory, { recursive: true, force: true });
});

describe("readCompleteJsonLines", () => {
  it("reads a record only after its LF arrives, even across a split UTF-8 character", () => {
    const first = { text: "ready" };
    const second = { text: "café" };
    const bytes = Buffer.from(JSON.stringify(second));
    const split = bytes.indexOf(Buffer.from("é")) + 1;
    writeFileSync(logPath, JSON.stringify(first) + "\n");
    appendFileSync(logPath, bytes.subarray(0, split));

    expect(readCompleteJsonLines(logPath)).toEqual([first]);

    appendFileSync(logPath, bytes.subarray(split));
    expect(readCompleteJsonLines(logPath)).toEqual([first]);

    appendFileSync(logPath, "\n");
    expect(readCompleteJsonLines(logPath)).toEqual([first, second]);
  });

  it.each([
    ["malformed", "{\n"],
    ["blank", "\n"],
  ])("rejects a %s complete JSON line", (_kind, contents) => {
    writeFileSync(logPath, contents);

    expect(() => readCompleteJsonLines(logPath)).toThrow(SyntaxError);
  });
});

describe("readCompleteLines", () => {
  it("returns no lines for a missing file", () => {
    expect(readCompleteLines(logPath)).toEqual([]);
  });

  it.each([
    ["empty", ""],
    ["unterminated", "partial"],
  ])("returns no lines for an %s file", (_kind, contents) => {
    writeFileSync(logPath, contents);

    expect(readCompleteLines(logPath)).toEqual([]);
  });

  it("propagates EISDIR for a directory path", () => {
    expect(() => readCompleteLines(directory)).toThrow(
      expect.objectContaining({ code: "EISDIR" }),
    );
  });

  it("rejects invalid UTF-8 in a complete line", () => {
    writeFileSync(logPath, Buffer.from([0xff, 0x0a]));

    expect(() => readCompleteLines(logPath)).toThrow(TypeError);
  });
});

describe.each([
  ["anthropic", "MOCK_ANTHROPIC_CAPTURE"],
  ["openai", "MOCK_OPENAI_CAPTURE"],
  ["gemini", "MOCK_GEMINI_CAPTURE"],
] as const)("readMockCapture for %s", (api, variable) => {
  it("reads the records from the configured file in order", () => {
    const records = [{ text: "first" }, { text: "second" }];
    writeFileSync(
      logPath,
      records.map((record) => JSON.stringify(record) + "\n").join(""),
    );
    vi.stubEnv(variable, logPath);

    expect(readMockCapture(api)).toEqual(records);
  });

  it("names the missing variable when the capture path is unset", () => {
    vi.stubEnv(variable, undefined);

    expect(() => readMockCapture(api)).toThrow(`${variable} is unset`);
  });
});
