// @vitest-environment jsdom

import { expect, it } from "vitest";
import type { AgentInfo } from "../protocol";
import { ownedRoots } from "../test-support/preactAct";
import { AgentPicker, taskAgentChoices } from "./AgentPicker";

const roots = ownedRoots();
const agents: AgentInfo[] = [
  {
    name: "work",
    driver: "claude",
    display_name: "Work",
    pool_members: [],
    pool_strategy: "",
  },
  { name: "personal", driver: "claude" },
  {
    name: "rotation",
    driver: "claude",
    display_name: "Rotation",
    pool_members: ["work", "personal"],
    pool_strategy: "round_robin",
  },
  { name: "codex", driver: "codex" },
];

it.each([
  [false, ["work", "personal", "rotation"]],
  [true, ["work", "personal"]],
] as const)("filters task agents with agent bound = %s", (bound, names) => {
  expect(
    taskAgentChoices(agents, "claude", bound).map(({ name }) => name),
  ).toEqual(names);
});

it.each([
  ["draft", undefined, "Rotation — pool of 2", "Work"],
  ["task settings", true, "Rotation (rotation) — pool of 2", "Work (work)"],
] as const)(
  "shows agent and pool labels in %s",
  (_, showConfiguredName, poolLabel, agentLabel) => {
    const root = roots.create();
    roots.render(
      <AgentPicker
        agents={agents}
        selected="rotation"
        onChange={() => {}}
        showConfiguredName={showConfiguredName}
      />,
      root,
    );

    const select = root.querySelector("select")!;
    expect(select.selectedOptions[0]?.textContent).toBe(poolLabel);
    expect(select.title).toBe(poolLabel);
    expect(root.querySelector(".agent-picker-pool-status")?.textContent).toBe(
      "Pool of 2 · assigned at first message",
    );
    expect(select.selectedOptions[0]?.title).toBe(poolLabel);
    expect(select.options[0]?.textContent).toBe(agentLabel);
    expect(select.options[1]?.textContent).toBe("personal");
  },
);
