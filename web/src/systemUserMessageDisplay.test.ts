import {
  estimateHeight,
  multipartItemGap,
  multipartItemPadding,
} from "./messageHeight";
import { expect, it } from "vitest";
import {
  selectSystemUserMessageDisplay,
  systemUserMessageHeight,
} from "./systemUserMessageDisplay";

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

it("estimates bundled template parts with their individual padding and the grid gap", () => {
  const parts = ["first", "second\nwith two lines"].map((text) =>
    selectSystemUserMessageDisplay({
      label: "Question from task",
      vars: { message: text },
      bodyVar: "message",
    }),
  );
  const width = 400;
  const singleHeights = parts.map((part) =>
    estimateHeight(systemUserMessageHeight([part], [])!, width),
  );
  expect(estimateHeight(systemUserMessageHeight(parts, [])!, width)).toBe(
    singleHeights[0]! +
      singleHeights[1]! +
      2 * multipartItemPadding +
      multipartItemGap,
  );
});
