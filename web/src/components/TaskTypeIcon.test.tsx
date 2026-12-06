/** @vitest-environment jsdom */

import { expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { DraftIndicator } from "./TaskTypeIcon";

const roots = ownedRoots();

it("reads the current draft each time the pointer enters", () => {
  const root = roots.create();
  const limit = "x".repeat(300);
  let draft = limit + "extra";
  roots.render(<DraftIndicator tid={1} readInputDraft={() => draft} />, root);
  const icon = root.querySelector<HTMLElement>(".task-type-icon-draft-pencil")!;

  expect(icon.title).toBe("Unsent draft");
  icon.dispatchEvent(new Event("pointerenter"));
  expect(icon.title).toBe(limit + "…");

  draft = "updated draft";
  icon.dispatchEvent(new Event("pointerenter"));
  expect(icon.title).toBe("updated draft");
});
