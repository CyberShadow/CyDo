import { expect, it } from "vitest";
import { blockToolCall, toolInput } from "./toolInput";
import type { Block } from "./types";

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

const questionBlock: Block = {
  type: "tool_use",
  itemId: "tool-1",
  creationOrder: 1,
  completed: true,
  name: "AskUserQuestion",
  toolServer: "cydo",
  text: "",
  ask: {
    questions: [{ question: "Which region?", options: [{ label: "West" }] }],
    answers: [{ joined: "West" }],
    comment: "Use the west region.",
  },
  result: { toolUseId: "tool-1", content: "West" },
};

it("keeps questions and the result for a denied call while hiding the answers and comment", () => {
  const call = blockToolCall({
    ...questionBlock,
    denial: { by: "classifier" },
  });
  expect(call.ask?.questions).toEqual(questionBlock.ask!.questions);
  expect(call.ask?.answers).toBeUndefined();
  expect(call.ask?.comment).toBeUndefined();
  expect(call.result).toEqual(questionBlock.result);
});

it("keeps an incomplete call streaming and shows its result", () => {
  const call = blockToolCall({ ...questionBlock, completed: false });
  expect(call.streaming).toBe(true);
  expect(call.result).toEqual(questionBlock.result);
  expect(call.ask?.answers).toEqual(questionBlock.ask!.answers);
});
