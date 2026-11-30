// @vitest-environment jsdom
import { expect, it } from "vitest";
import { ownedRoots } from "../test-support/preactAct";
import { withTaskLinks } from "../test-support/taskLinks";
import { makeTaskState, type TaskState } from "../types";
import { ToolCall } from "./ToolCall";

const roots = ownedRoots();
const ownerTid = 7;
const otherOwnerTid = 8;
const activity = {
  kind: "started",
  agentThreadId: "child-a",
  agentPath: "/root/research",
};

function child(
  tid: number,
  resourceId: string,
  parentTid = ownerTid,
): TaskState {
  return {
    ...makeTaskState(tid, false, false, resourceId),
    parentTid,
    resourceKind: "codex_thread",
    resourceId,
  };
}

function childLinks(
  name: string,
  input: Record<string, unknown>,
  resources: TaskState[],
) {
  const tasks = new Map(
    [makeTaskState(ownerTid), makeTaskState(otherOwnerTid), ...resources].map(
      (task) => [String(task.tid), task],
    ),
  );
  const root = roots.create();
  roots.render(
    withTaskLinks(
      <ToolCall name={name} driver="codex" input={input} taskTid={ownerTid} />,
      { tasks },
    ),
    root,
  );
  return Array.from(
    root.querySelectorAll('[data-testid="codex-child-open"]'),
    (chip) => chip.getAttribute("href"),
  );
}

it("links a V2 activity to the matching child task", () => {
  expect(
    childLinks("subAgentActivity", activity, [child(9, "child-a")]),
  ).toEqual(["/task/9"]);
});

it("omits the V2 chip when the thread is absent from the owner", () => {
  expect(
    childLinks("subAgentActivity", activity, [child(9, "child-b")]),
  ).toEqual([]);
});

it("links both V1 spawn receivers", () => {
  expect(
    childLinks(
      "spawnAgent",
      { prompt: "Research", receiverThreadIds: ["child-a", "child-b"] },
      [child(9, "child-a"), child(10, "child-b")],
    ),
  ).toEqual(["/task/9", "/task/10"]);
});

it("omits the V2 chip for a matching child under a different owner", () => {
  expect(
    childLinks("subAgentActivity", activity, [
      child(9, "child-a", otherOwnerTid),
    ]),
  ).toEqual([]);
});
