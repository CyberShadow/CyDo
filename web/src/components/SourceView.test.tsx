/** @vitest-environment jsdom */

import { expect, it } from "vitest";
import type { AgentContextEvent } from "../protocol";
import { ownedRoots } from "../test-support/preactAct";
import { SourceView } from "./SourceView";

const roots = ownedRoots();

it("labels a collapsed agent context event with its category and kind", () => {
  const event = {
    type: "agent/context",
    uuid: "record",
    category: "hook_additional_context",
    kind: "model_context",
    model_text: ["Hook output"],
    owner: { kind: "message", id: "user" },
    setup_anchor: "user",
  } satisfies AgentContextEvent;
  const root = roots.create();
  roots.render(
    <SourceView
      msg={{ id: "user", type: "user", content: [], rawSource: event, seq: 1 }}
      tid={1}
    />,
    root,
  );

  expect(root.querySelector(".source-event-type")?.textContent).toBe(
    "agent/context",
  );
  expect(root.querySelector(".source-event-detail")?.textContent).toBe(
    "hook_additional_context model_context",
  );
});
