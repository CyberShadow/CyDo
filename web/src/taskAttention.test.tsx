/** @vitest-environment jsdom */

import { expect, it } from "vitest";
import {
  compareTasksByAttention,
  TaskAttentionIcon,
  type TaskWithTid,
} from "./taskAttention";
import { computeStatusClass } from "./taskStatus";
import { withTaskLinks } from "./test-support/taskLinks";
import { ownedRoots } from "./test-support/preactAct";
import { makeTaskState } from "./types";

const roots = ownedRoots();

const task = (
  tid: number,
  overrides: Partial<TaskWithTid> = {},
): TaskWithTid => ({
  ...makeTaskState(tid),
  tid,
  ...overrides,
});

it("orders by attention tier, then newest activity, then highest task ID", () => {
  const tasks = [
    task(9),
    task(8, { lastActive: 5 }),
    task(3, { lastActive: 10 }),
    task(4, { lastActive: 10 }),
    task(2, { lastActive: 2, needsAttention: true }),
    task(1, { lastActive: 1, hasPendingQuestion: true, needsAttention: true }),
  ];

  expect(tasks.sort(compareTasksByAttention).map(({ tid }) => tid)).toEqual([
    1, 2, 4, 3, 8, 9,
  ]);
});

it.each([
  {
    state: { hasPendingQuestion: true, needsAttention: true },
    selector: ".task-type-icon-question.asking",
  },
  {
    state: { needsAttention: true },
    selector: ".task-type-icon-check.alive",
  },
])("renders the attention icon $selector", ({ state, selector }) => {
  const root = roots.create();
  roots.render(
    withTaskLinks(<TaskAttentionIcon task={task(1, state)} />),
    root,
  );

  expect(root.querySelector(selector)).not.toBeNull();
});

it("uses the standard status class for a failed, resumable task", () => {
  const failed = task(1, { status: "failed", resumable: true });
  const root = roots.create();
  roots.render(withTaskLinks(<TaskAttentionIcon task={failed} />), root);

  expect(root.querySelector(".task-type-icon")?.classList).toContain(
    computeStatusClass(failed),
  );
  expect(root.querySelector(".task-type-icon.resumable")).toBeNull();
});
