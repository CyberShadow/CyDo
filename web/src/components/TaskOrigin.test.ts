/** @vitest-environment jsdom */

import { h } from "preact";
import renderToString from "preact-render-to-string";
import { expect, it } from "vitest";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState, type TaskState } from "../types";
import { TaskOrigin } from "./TaskOrigin";

function renderOrigin(tasks: Map<string, TaskState> = new Map()) {
  const root = document.createElement("div");
  root.innerHTML = renderToString(
    withTaskLinks(h(TaskOrigin, { creatorTid: 7 }), {
      tasks,
      getTaskHref: (id) => `/workspace/task/${id}`,
    }),
  );
  return root;
}

it("renders an inline Created by label followed by the creator chip", () => {
  const creator = {
    ...makeTaskState(7, true, false, "Parent task"),
    isProcessing: true,
  };
  const root = renderOrigin(new Map([["7", creator]]));
  const chip = root.querySelector<HTMLAnchorElement>(
    'a.task-link-chip[data-testid="banner-created-by"]',
  );

  expect(chip?.previousElementSibling?.textContent).toBe("Created by");
  expect(root.querySelectorAll("a")).toHaveLength(1);
  expect(chip?.textContent).not.toContain("Created by");
  expect(chip?.getAttribute("href")).toBe("/workspace/task/7");
  expect(chip?.getAttribute("title")).toBe("Parent task");
  expect(chip?.querySelector(".task-link-title")?.textContent).toBe(
    "Parent task",
  );
  expect(chip?.querySelector(".task-link-status")?.textContent).toBe("Running");
});

it("links to an unknown creator by task number without a status", () => {
  const root = renderOrigin();
  const chip = root.querySelector('a[data-testid="banner-created-by"]');

  expect(chip?.getAttribute("href")).toBe("/workspace/task/7");
  expect(chip?.querySelector(".task-link-title")?.textContent).toBe("Task #7");
  expect(chip?.querySelector(".task-link-status")).toBeNull();
});
