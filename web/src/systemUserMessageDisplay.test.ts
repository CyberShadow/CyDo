import { expect, it } from "vitest";
import { selectSystemUserMessageDisplay } from "./systemUserMessageDisplay";

it("uses divider presentation when there are no template variables", () => {
  expect(selectSystemUserMessageDisplay({ label: "Reminder" })).toBeNull();
  expect(
    selectSystemUserMessageDisplay({ label: "Reminder", vars: {} }),
  ).toBeNull();
});

it("selects the designated body and keeps other variables separate", () => {
  expect(
    selectSystemUserMessageDisplay({
      label: "Task prompt",
      vars: { context: "research", prompt: "" },
      bodyVar: "prompt",
      bodyMarkdown: true,
    }),
  ).toEqual({
    body: { text: "", markdown: true },
    otherVars: [["context", "research"]],
  });
});

it("keeps variables visible when the designated body is absent", () => {
  expect(
    selectSystemUserMessageDisplay({
      label: "Task prompt",
      vars: { context: "research" },
      bodyVar: "prompt",
    }),
  ).toEqual({
    body: undefined,
    otherVars: [["context", "research"]],
  });
});
