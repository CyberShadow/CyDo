import {
  type TaskSnapshotFixture,
  taskStateFromFixture,
} from "./test-support/taskSnapshots";
import { testTaskActionRefusals } from "./testFixtures/taskActionRefusals";
import { describe, expect, it, vi } from "vitest";
import { makeTaskState } from "./types";

vi.hoisted(() => {
  vi.stubGlobal("CSS", { supports: () => false });
  vi.stubGlobal("document", { querySelector: () => null });
});
import {
  projectDraftTask,
  taskObservationFromEntry,
} from "./useSessionManager";

describe("taskStateFromFixture draft merge", () => {
  const entry = (draft?: string) => ({
    action_refusals: testTaskActionRefusals,
    tid: 11,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    agent_bound: false,
    isProcessing: false,
    ...(draft === undefined ? {} : { draft }),
  });

  it("applies an explicitly present newer draft, including a clear", () => {
    const existing = { ...makeTaskState(11, false), serverDraft: "old draft" };

    expect(
      taskStateFromFixture(entry("new draft"), existing, existing.uuid)
        .serverDraft,
    ).toBe("new draft");
    expect(
      taskStateFromFixture(entry(""), existing, existing.uuid).serverDraft,
    ).toBeUndefined();
  });

  it("clears a prior draft when a snapshot omits the field", () => {
    const existing = { ...makeTaskState(11, false), serverDraft: "old draft" };

    const { draft: _draft, ...snapshot } = entry();
    expect(
      taskStateFromFixture(snapshot, existing, existing.uuid).serverDraft,
    ).toBeUndefined();
  });
});

describe("taskStateFromFixture usage agent", () => {
  const entry = {
    action_refusals: testTaskActionRefusals,
    tid: 11,
    child_count: 0,
    browse_only: false,
    alive: false,
    resumable: false,
    agent_bound: false,
    isProcessing: false,
  };

  it("maps the usage agent when seeding a new task from a snapshot", () => {
    expect(
      taskStateFromFixture(
        { ...entry, usage_agent: "work" },
        undefined,
        undefined,
      ).usageAgent,
    ).toBe("work");
  });

  it("maps the snapshot's usage agent to the task", () => {
    const existing = makeTaskState(11, false);
    const agent = "work";

    expect(
      taskStateFromFixture(
        { ...entry, usage_agent: agent },
        existing,
        existing.uuid,
      ).usageAgent,
    ).toBe(agent);
  });

  it.each([undefined, ""])(
    "clears a previous usage agent when the snapshot agent is %j",
    (usage_agent) => {
      const existing = {
        ...makeTaskState(11, false),
        usageAgent: "work",
      };

      expect(
        taskStateFromFixture({ ...entry, usage_agent }, existing, existing.uuid)
          .usageAgent,
      ).toBeUndefined();
    },
  );
});

describe("task observation adapter", () => {
  const row = { tid: 11, child_count: 0, status: "pending" } as const;

  it("observes launch settings and their defaults from the row", () => {
    expect(taskObservationFromEntry(11, row, false)).toEqual({
      tid: 11,
      status: "pending",
      alive: false,
      isProcessing: false,
      entryPoint: "",
      agent: "",
      overrides: {},
      agentBound: false,
      hasMessages: false,
    });
    expect(
      taskObservationFromEntry(
        11,
        {
          ...row,
          entry_point: "review",
          agent_name: "test",
          agent_bound: true,
        },
        false,
      ),
    ).toMatchObject({ entryPoint: "review", agent: "test", agentBound: true });
  });

  it("leaves launch settings alone when receiving details only", () => {
    expect(taskObservationFromEntry(11, undefined, true)).toEqual({
      tid: 11,
      hasMessages: true,
    });
  });
});

describe("draft projection validation", () => {
  const form = {
    text: "new text",
    title: "",
    overrides: {},
    entryPoint: "entry",
    agent: "agent",
  };
  const task = {
    ...makeTaskState(71, false),
    projectPath: "/project",
    taskType: "snapshot-type",
    entryPoint: "entry",
  };

  const projected = { ...task, title: form.text, agentName: form.agent };
  it("reuses the task when the draft projection is already applied", () => {
    expect(projectDraftTask(projected, 71, form, form.text)).toBe(projected);
  });

  it.each(["title", "entryPoint", "agentName"] as const)(
    "replaces the task when the projected %s changes",
    (field) => {
      const previous = Object.freeze({ ...projected, [field]: "old value" });
      const next = projectDraftTask(previous, 71, form, form.text);
      expect(next).not.toBe(previous);
      expect(next).toEqual(projected);
    },
  );

  it("projects an unresolved agent without changing the underlying task agent", () => {
    expect(
      projectDraftTask(
        {
          ...task,
          agentName: "snapshot-agent",
          serverDraft: "server observation",
        },
        71,
        { ...form, agent: null },
        form.text,
      ),
    ).toMatchObject({
      agentName: "snapshot-agent",
      title: form.text,
      serverDraft: "server observation",
    });
  });

  it("requires the underlying task", () => {
    expect(() => projectDraftTask(undefined, 71, form, form.text)).toThrow(
      "Draft projection requires task 71",
    );
  });

  it("keeps the saved task type while projecting a different entry", () => {
    expect(
      projectDraftTask(task, 71, { ...form, entryPoint: "other" }, form.text),
    ).toMatchObject({
      taskType: "snapshot-type",
      entryPoint: "other",
    });
  });
});

describe("taskStateFromFixture creator", () => {
  const entry: TaskSnapshotFixture = {
    action_refusals: testTaskActionRefusals,
    tid: 11,
    alive: false,
    resumable: false,
    agent_bound: false,
    isProcessing: false,
    child_count: 0,
    browse_only: false,
  };

  it("maps the creator on new snapshots and later updates", () => {
    const uncreated = taskStateFromFixture(entry, undefined, undefined);
    expect(uncreated.creatorTid).toBeUndefined();
    const snapshot = { ...entry, creator_tid: 7 };
    expect(
      taskStateFromFixture(snapshot, undefined, undefined).creatorTid,
    ).toBe(7);
    const updated = taskStateFromFixture(snapshot, uncreated, uncreated.uuid);
    expect(updated.creatorTid).toBe(7);
    expect(taskStateFromFixture(entry, updated, updated.uuid).creatorTid).toBe(
      7,
    );
  });
});
