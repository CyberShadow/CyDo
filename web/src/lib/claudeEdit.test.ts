import { expect, it } from "vitest";
import { applyClaudeEdit } from "./claudeEdit";

it("replaces only the first occurrence by default", () => {
  expect(applyClaudeEdit("red and red", "red", "green", false)).toBe(
    "green and red",
  );
});

it("replaces every occurrence when replace_all is enabled", () => {
  expect(applyClaudeEdit("red and red", "red", "green", true)).toBe(
    "green and green",
  );
});

it.each([false, true])(
  "returns null when the text does not match (replace_all=%s)",
  (replaceAll) => {
    expect(
      applyClaudeEdit("red and red", "blue", "green", replaceAll),
    ).toBeNull();
  },
);
