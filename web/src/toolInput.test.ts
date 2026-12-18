import { expect, it } from "vitest";
import { toolInput } from "./toolInput";

it.each([
  { name: "Read", text: '{"file_path":"', expected: {} },
  {
    name: "Grep",
    text: '{"pattern":"x","path":"',
    expected: { pattern: "x" },
  },
  {
    name: "Grep",
    text: '{"pattern":"x","path":""',
    expected: { pattern: "x", path: "" },
  },
  {
    name: "Grep",
    text: '{"pattern":"x","path":""}',
    expected: { pattern: "x", path: "" },
  },
])(
  "parses streamed $name arguments ending in $text",
  ({ name, text, expected }) => {
    expect(
      toolInput({
        type: "tool_use",
        itemId: "tool-1",
        creationOrder: 1,
        completed: false,
        name,
        driver: "claude",
        text,
      }),
    ).toEqual(expected);
  },
);
