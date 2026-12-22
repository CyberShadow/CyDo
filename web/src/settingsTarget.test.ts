import { expect, it } from "vitest";
import {
  settingsSessionAgent,
  settingsTarget,
  type settingsTask,
} from "./settingsTarget";

const config = {
  enabled: true,
  config_path: "/config/config.yaml",
  workspace: "cydo-config",
  project_path: "/config",
  files: ["config.yaml"],
};

type Candidate = ReturnType<typeof settingsTask>;

function candidate(tid: number, overrides: Partial<Candidate> = {}): Candidate {
  return {
    tid,
    uuid: String(tid),
    workspace: config.workspace,
    agentName: "A",
    entryPoint: "configure",
    parentTid: undefined,
    archived: false,
    archiving: false,
    status: "pending",
    createdAt: tid,
    firstSubmissionAccepted: false,
    outboxLength: 0,
    pendingSealCount: 0,
    ...overrides,
  };
}

it("prefers the newest started task for the chosen agent over any draft", () => {
  const started = { firstSubmissionAccepted: true };
  const newest = candidate(3, { ...started, createdAt: 5 });
  expect(
    settingsTarget(
      [
        candidate(1, started),
        newest,
        candidate(4, started),
        candidate(6),
        candidate(7, { ...started, agentName: "B" }),
      ],
      config,
      "A",
      [],
    ),
  ).toMatchObject({ action: "use", target: { tid: 3 } });
});

it("uses the newest matching draft before considering an other-agent draft", () => {
  const tasks = [candidate(1), candidate(2), candidate(3, { agentName: "B" })];
  expect(settingsTarget(tasks, config, "A", [])).toMatchObject({
    action: "use",
    target: { tid: 2 },
  });
  expect(settingsTarget(tasks, config, "C", [])).toMatchObject({
    action: "set-agent",
    target: { tid: 3 },
  });
});

it.each<Partial<Candidate>>([
  { status: "failed" },
  { status: "importable" },
  { archived: true },
  { archiving: true },
  { parentTid: 1 },
  { workspace: "elsewhere" },
  { entryPoint: "ordinary" },
  { tid: null },
])("excludes an ineligible configure target (%j)", (overrides) => {
  expect(settingsTarget([candidate(2, overrides)], config, "A", [])).toEqual({
    action: "create",
  });
});

it.each<Partial<Candidate>>([
  { firstSubmissionAccepted: true },
  { outboxLength: 1 },
  { pendingSealCount: 1 },
])(
  "leaves an other-agent task with submitted or queued work alone (%j)",
  (work) => {
    expect(
      settingsTarget(
        [candidate(1, { agentName: "B", ...work })],
        config,
        "A",
        [],
      ),
    ).toEqual({ action: "create" });
  },
);

it("keeps one unsent draft through open, A to B to A, and reopen", () => {
  const tasks: Candidate[] = [];
  const actions = [];
  for (const agent of ["A", "B", "A", "A"]) {
    const selection = settingsTarget(tasks, config, agent, []);
    actions.push(selection.action);
    if (selection.action === "create") {
      tasks.push(candidate(tasks.length + 1, { agentName: agent }));
    } else {
      expect(selection.target.tid).toBe(1);
      if (selection.action === "set-agent") {
        tasks.find((task) => task.tid === selection.target.tid)!.agentName =
          agent;
      }
    }
    expect(tasks).toHaveLength(1);
    expect(tasks[0]!.agentName).toBe(agent);
  }
  expect(actions).toEqual(["create", "set-agent", "set-agent", "use"]);
});

it("defaults to the agent of the newest started task", () => {
  const started = { firstSubmissionAccepted: true };
  const tasks = [
    candidate(1, { ...started, agentName: "A" }),
    candidate(2, { ...started, agentName: "B" }),
    candidate(3, { ...started, agentName: "removed" }),
    candidate(4, { ...started, agentName: "A", status: "failed" }),
    candidate(5, { agentName: "A" }),
  ];
  expect(settingsSessionAgent(tasks, config, ["A", "B"])).toBe("B");
});

it("continues an ended session", () => {
  const ended = candidate(1, {
    firstSubmissionAccepted: true,
    status: "completed",
  });
  expect(settingsSessionAgent([ended], config, ["A"])).toBe("A");
  expect(settingsTarget([ended, candidate(2)], config, "A", [])).toMatchObject({
    action: "use",
    target: { tid: 1 },
  });
});

it("has no session agent when only a draft exists", () => {
  expect(settingsSessionAgent([candidate(1)], config, ["A"])).toBeUndefined();
});

it("continues a pool session through the member it was bound to", () => {
  const tasks = [
    candidate(1, { agentName: "member", firstSubmissionAccepted: true }),
    candidate(2, { agentName: "pool" }),
  ];
  expect(settingsTarget(tasks, config, "pool", ["member"])).toMatchObject({
    action: "use",
    target: { tid: 1 },
  });
});
