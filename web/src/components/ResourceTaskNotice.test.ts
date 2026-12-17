/** @vitest-environment jsdom */

import { h } from "preact";
import { describe, expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState } from "../types";
import { ResourceTaskNotice } from "./ResourceTaskNotice";

describe("Antigravity subagent notice", () => {
  const roots = ownedRoots();

  function mount(missing: boolean) {
    const owner = makeTaskState(1, false, false, "Owner session");
    const parent = {
      ...makeTaskState(2),
      parentTid: 1,
      resourceKind: "agy_subagent" as const,
    };
    const child = {
      ...makeTaskState(3),
      parentTid: 2,
      resourceKind: "agy_subagent" as const,
    };
    const root = roots.create();
    roots.render(
      withTaskLinks(h(ResourceTaskNotice, { task: child, missing }), {
        tasks: new Map([
          [owner.uuid, owner],
          [parent.uuid, parent],
        ]),
        getTaskHref: (id) => `/task/${id}`,
      }),
      root,
    );
    return root;
  }

  it("labels the subagent and links to the owning session", () => {
    const root = mount(false);
    expect(root.textContent).toContain("Antigravity subagent of ");
    const owner = root.querySelector(".task-link-chip");
    expect(owner?.getAttribute("href")).toBe("/task/1");
    expect(owner?.getAttribute("title")).toBe("Owner session");
  });

  it("shows a tombstone for a missing Antigravity subagent", () => {
    expect(mount(true).textContent).toContain(
      "This subagent no longer exists in Antigravity.",
    );
  });
});
