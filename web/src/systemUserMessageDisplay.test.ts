import type { CydoMeta } from "./types";
import {
  estimateHeight,
  multipartItemGap,
  multipartItemPadding,
} from "./messageHeight";
import { expect, it } from "vitest";
import {
  expandedSystemMessageHeight,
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
  const metas = ["first", "second\nwith two lines"].map((text) => ({
    label: "Question from task",
    vars: { message: text },
    bodyVar: "message",
  }));
  const parts = metas.map(selectSystemUserMessageDisplay);
  const width = 400;
  const singleHeights = parts.map((part, index) =>
    estimateHeight(
      systemUserMessageHeight([part], [metas[index]!], [])!,
      width,
    ),
  );
  expect(
    estimateHeight(systemUserMessageHeight(parts, metas, [])!, width),
  ).toBe(
    singleHeights[0]! +
      singleHeights[1]! +
      2 * multipartItemPadding +
      multipartItemGap,
  );
});

it("includes chip height in single and bundled system messages", () => {
  const template = {
    label: "Question",
    vars: { message: "Body" },
    bodyVar: "message",
  };
  const divider = { label: "Answer" };
  const estimate = (metas: CydoMeta[]) =>
    estimateHeight(
      systemUserMessageHeight(
        metas.map(selectSystemUserMessageDisplay),
        metas,
        [],
      )!,
      390,
    );
  const question = { ...template, tid: 1 };
  const answer = { ...divider, tid: 2 };
  expect(estimate([question]) - estimate([template])).toBe(10);
  expect(estimate([answer])).toBe(28);
  expect(estimate([question, answer])).toBe(
    estimate([question]) + 28 + multipartItemPadding + multipartItemGap,
  );
  const expanded = expandedSystemMessageHeight(
    systemUserMessageHeight([null], [answer], []),
    "Body",
  );
  expect(estimateHeight(expanded!, 390)).toBe(Math.round(28 + 28 + 16.5));
});

const longChipLabel = "Question from task";
const narrowWidth = 166;

function chipMessageHeight(
  metas: CydoMeta[],
  statuses: readonly (string | undefined)[] = [],
) {
  return systemUserMessageHeight(
    metas.map(selectSystemUserMessageDisplay),
    metas,
    [],
    statuses,
  )!;
}

it("uses the baseline template height for a long chip-less label", () => {
  const template = {
    label:
      "Session start: Review the implementation and verify the proposed changes",
    vars: { message: "Body" },
    bodyVar: "message",
  };
  const height = systemUserMessageHeight(
    [selectSystemUserMessageDisplay(template)],
    [template],
    [],
  );
  expect(estimateHeight(height!, narrowWidth)).toBe(48 + 18);
});

it("leaves a standalone chip-less nudge without an expanded height model", () => {
  expect(expandedSystemMessageHeight(undefined, "Body")).toBeUndefined();
});

it("adds two label lines and a stack gap to a narrow single template", () => {
  const template = {
    label: longChipLabel,
    tid: 1,
    vars: { message: "Body" },
    bodyVar: "message",
  };
  const height = chipMessageHeight([template]);
  expect(
    estimateHeight(height, narrowWidth) - estimateHeight(height, 390),
  ).toBe(2 * 14 + 6);
});

it("stacks a collapsed divider when the status makes the chip too wide", () => {
  const divider = { label: longChipLabel, tid: 2 };
  const width = 260;
  expect(estimateHeight(chipMessageHeight([divider]), width)).toBe(28);
  expect(
    estimateHeight(chipMessageHeight([divider], ["Needs attention"]), width),
  ).toBe(28 + 14 + 6);
});

it("adds the stacked header height to a narrow expanded nudge", () => {
  const collapsed = chipMessageHeight([{ label: longChipLabel, tid: 3 }]);
  const expanded = expandedSystemMessageHeight(collapsed, "Body");
  expect(
    estimateHeight(expanded!, narrowWidth) - estimateHeight(expanded!, 390),
  ).toBe(2 * 14 + 6);
});

it("adds the stacked header height of each narrow multipart item", () => {
  const template = {
    label: longChipLabel,
    tid: 1,
    vars: { message: "Body" },
    bodyVar: "message",
  };
  const divider = { label: longChipLabel, tid: 2 };
  const height = chipMessageHeight([template, divider]);
  expect(
    estimateHeight(height, narrowWidth) - estimateHeight(height, 390),
  ).toBe(2 * (2 * 14 + 6));
});
