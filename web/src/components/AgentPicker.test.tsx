import { agentInfoEntry } from "../testFixtures/controlMessages";
// @vitest-environment jsdom

import { expect, it } from "vitest";
import type { AgentInfoEntry } from "../protocol";
import { ownedRoots } from "../test-support/preactAct";
import {
  AgentPicker,
  canSelectTaskPool,
  taskAgentChoices,
} from "./AgentPicker";

const roots = ownedRoots();
const agents: AgentInfoEntry[] = [
  agentInfoEntry({
    name: "work",
    supports_steering: true,
    driver: "claude",
    availability: "available",
    display_name: "Work",
    pool_members: [],
  }),
  agentInfoEntry({
    name: "personal",
    driver: "claude",
    supports_steering: true,
    availability: "available" as const,
  }),
  agentInfoEntry({
    name: "rotation",
    supports_steering: true,
    driver: "claude",
    availability: "available",
    display_name: "Rotation",
    pool_members: ["work", "personal"],
    pool_strategy: "round_robin",
  }),
  agentInfoEntry({
    name: "codex",
    driver: "codex",
    supports_steering: true,
    availability: "available" as const,
  }),
];

it.each([
  ["pending", false, false, false, undefined, ["work", "personal", "rotation"]],
  ["pending", true, false, false, undefined, ["work", "personal"]],
  ["pending", false, true, false, undefined, ["work", "personal"]],
  ["pending", false, false, true, undefined, ["work", "personal"]],
  ["pending", false, false, false, "codex_thread", ["work", "personal"]],
  ["failed", false, false, false, undefined, ["work", "personal"]],
] as const)(
  "filters task agents with status %s, bound %s, accepted %s, alive %s, resource %s",
  (status, agentBound, firstSubmissionAccepted, alive, resourceKind, names) => {
    const allowPool = canSelectTaskPool({
      status,
      agentBound,
      firstSubmissionAccepted,
      alive,
      resourceKind,
    });
    expect(
      taskAgentChoices(agents, "claude", allowPool).map(({ name }) => name),
    ).toEqual(names);
  },
);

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

it.each([
  ["not_installed", "not installed", "work was not found"],
  ["unavailable", "unavailable", "Work needs an account sign-in"],
] as const)(
  "disables %s agents and explains why",
  (availability, suffix, reason) => {
    const root = roots.create();
    roots.render(
      <AgentPicker
        agents={[
          agentInfoEntry({
            name: "personal",
            driver: "claude",
            availability: "available",
          }),
          agentInfoEntry({
            name: "work",
            driver: "claude",
            display_name: "Work",
            availability,
            unavailable_reason: reason,
          }),
        ]}
        selected="personal"
        onChange={() => {}}
      />,
      root,
    );

    const option = root.querySelector<HTMLOptionElement>(
      'option[value="work"]',
    )!;
    expect(option.textContent).toBe(`Work (${suffix})`);
    expect(option.disabled).toBe(true);
    expect(option.title).toBe(reason);
    expect(root.textContent).not.toContain(reason);
  },
);
