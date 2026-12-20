import { agentInfoEntry } from "./testFixtures/controlMessages";
import { describe, expect, it } from "vitest";
import {
  selectionView,
  editorMetadataReady,
  editorSubmittable,
  projectDraftDefaults,
  createDraftState,
  createProjectKey,
  getEditor,
  hasDraftContent,
  editorSettingsView,
  editorOverrides,
  reduceDraft,
  tombstonedTids,
  type DraftEffect,
  type DraftEvent,
  type EditorId,
  type DraftState,
  type ProjectIdentity,
  type PersistedSnapshot,
} from "./draftReconciler";

const project = { workspace: "workspace", projectPath: "/project" };
const projectKey = createProjectKey(project.workspace, project.projectPath);
const entryDefaults = { entryPoint: "entry" };
const defaults = { ...entryDefaults, agent: "agent" };
const metadata = {
  type: "fixture-project-metadata",
  project,
  metadata: { catalog: null, defaults },
} as const;
const uuidA = "11111111-1111-4111-8111-111111111111";
const uuidB = "22222222-2222-4222-8222-222222222222";
const a = `composition:${uuidA}` as const;
const b = `composition:${uuidB}` as const;
const c = "composition:33333333-3333-4333-8333-333333333333";

function assertDraftInvariants(state: DraftState) {
  const tids: number[] = [];
  const correlations: string[] = [];
  const tombstones: number[] = [];
  for (const [key, id] of Object.entries(state.newTaskByProject)) {
    const editor = getEditor(state, id);
    expect(id).toMatch(/^composition:/);
    expect(
      createProjectKey(editor.project.workspace, editor.project.projectPath),
    ).toBe(key);
    expect(editor.desired.kind).not.toBe("none");
    expect(["absent", "creating"]).toContain(editor.remote.kind);
  }
  for (const [id, editor] of Object.entries(state.editors)) {
    const { project: owner, remote, desired } = editor;
    if (remote.kind === "present" || remote.kind === "deleting")
      tids.push(remote.tid);
    if (remote.kind === "deleting") {
      tombstones.push(remote.tid);
      expect(desired.kind).toBe("none");
    }
    if (remote.kind === "creating") {
      correlations.push(remote.correlationId);
      expect(id).toBe(`composition:${remote.correlationId}`);
    }
    if (id.startsWith("task:")) {
      expect(remote.kind === "present" || remote.kind === "deleting").toBe(
        true,
      );
      if (remote.kind === "present" || remote.kind === "deleting")
        expect(id).toBe(`task:${remote.tid}`);
    }
    if (desired.kind === "editing") {
      if (projectDraftDefaults(state, owner)) {
        expect(editor.defaults.entryPoint).not.toBeNull();
      }
    }
  }
  expect(new Set(tids).size).toBe(tids.length);
  expect(new Set(correlations).size).toBe(correlations.length);
  expect(tombstonedTids(state)).toEqual(tombstones.sort((a, b) => a - b));
}

type ProjectMetadataFixture = {
  type: "fixture-project-metadata";
  project: ProjectIdentity;
  metadata: {
    catalog: readonly string[] | null;
    defaults: typeof defaults | null;
  };
};

function editorTrace(
  initial = reduceDraft(createDraftState(), {
    type: "agents-list",
    agents: [],
  }).state,
) {
  let state = initial;
  const dispatch = (event: DraftEvent): readonly DraftEffect[] => {
    const before = state;
    const result = reduceDraft(before, event);
    if (
      event.type === "project-catalog" ||
      event.type === "workspace-draft-defaults" ||
      event.type === "global-draft-defaults" ||
      event.type === "agents-list"
    ) {
      expect(Object.keys(result.state.editors)).toEqual(
        Object.keys(before.editors),
      );
      for (const effect of result.effects) {
        expect(effect.type).toBe("schedule-create");
        expect(getEditor(before, effect.editorId).remote.kind).toBe("absent");
      }
    }
    state = result.state;
    assertDraftInvariants(state);
    return result.effects;
  };
  return {
    get state() {
      return state;
    },
    dispatch(event: DraftEvent | ProjectMetadataFixture) {
      if (event.type !== "fixture-project-metadata") return dispatch(event);
      const { project, metadata } = event;
      const projects = new Map(state.metadata.projects).set(
        createProjectKey(project.workspace, project.projectPath),
        {
          project,
          entryPoint: metadata.defaults?.entryPoint ?? null,
        },
      );
      const effects = dispatch({
        type: "workspace-draft-defaults",
        projects: [...projects.values()],
      });
      const catalog =
        metadata.catalog ??
        (metadata.defaults ? [metadata.defaults.entryPoint] : null);
      if (!catalog) return effects;
      return [
        ...effects,
        ...dispatch({
          type: "project-catalog",
          project,
          catalog: catalog.map((name) => ({
            name,
            task_type: name,
            default_agent: metadata.defaults?.agent ?? "agent",
            allowed_agents: [
              "agent",
              "other",
              "selected",
              "alternate",
              "copilot",
              "codex",
            ],
            description: "",
            model_class: "",
            read_only: false,
          })),
        }),
      ];
    },
  };
}

function snapshot(tid: number): PersistedSnapshot {
  return {
    tid,
    attachmentCount: 0,
    title: "",
    overrides: {},
    ...defaults,
    active: false,
    processing: false,
    hasMessages: false,
  };
}

describe("identity-keyed draft editors", () => {
  it("allocates a blank editor before typing and creates with its UUID after metadata resolves", () => {
    const trace = editorTrace();
    expect(
      trace.dispatch({
        type: "attach-new-task",
        editorId: a,
        project,
      }),
    ).toEqual([]);
    expect(trace.state.newTaskByProject[projectKey]).toBe(a);
    expect(getEditor(trace.state, a).desired.kind).toBe("editing");
    expect(
      trace.dispatch({
        type: "edit-text",
        editorId: a,
        hasText: true,
      }),
    ).toEqual([]);
    expect(trace.dispatch(metadata)).toEqual([
      expect.objectContaining({
        type: "schedule-create",
        editorId: a,
        correlationId: uuidA,
      }),
    ]);
    const due = {
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    } as const;
    expect(trace.dispatch(due)).toEqual([
      {
        type: "create-task",
        editorId: a,
        correlationId: uuidA,
        entryPoint: defaults.entryPoint,
        agent: undefined,
      },
    ]);
    expect(trace.dispatch(due)).toEqual([]);
    trace.dispatch({
      type: "task-created",
      agent: "agent",
      editorId: a,
      correlationId: uuidA,
      tid: 71,
      successor: b,
    });
    trace.dispatch({
      type: "task-observed",
      editorId: a,
      observation: { tid: 71, agent: "agent" },
    });
    expect(getEditor(trace.state, a)).toMatchObject({
      remote: { kind: "present", tid: 71, status: "pending" },
      desired: entryDefaults,
    });
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    expect(getEditor(trace.state, b).desired).toMatchObject({
      ...entryDefaults,
    });
  });

  it("creates B before A settles and deletes only A when its acknowledgement arrives", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    expect(
      trace.dispatch({ type: "clear", editorId: a, successor: b }),
    ).toEqual([]);
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    trace.dispatch({ type: "edit-text", editorId: b, hasText: true });
    expect(
      trace.dispatch({
        type: "create-timer-due",
        editorId: b,
        correlationId: uuidB,
      }),
    ).toEqual([
      expect.objectContaining({
        type: "create-task",
        editorId: b,
        correlationId: uuidB,
      }),
    ]);
    const lateAck = {
      type: "task-created",
      agent: "agent",
      editorId: a,
      correlationId: uuidA,
      tid: 71,
    } as const;
    expect(trace.dispatch(lateAck)).toEqual([
      { type: "delete-task", editorId: a, tid: 71 },
    ]);
    expect(tombstonedTids(trace.state)).toEqual([71]);
    expect(() => trace.dispatch(lateAck)).toThrow();
    trace.dispatch({
      type: "task-created",
      agent: "agent",
      editorId: b,
      correlationId: uuidB,
      tid: 72,
      successor: c,
    });
    expect(
      trace.dispatch({ type: "task-deleted", editorId: a, tid: 71 }),
    ).toEqual([]);
    expect(trace.state.editors[a]).toBeUndefined();
    expect(tombstonedTids(trace.state)).toEqual([]);
    expect(getEditor(trace.state, b)).toMatchObject({
      remote: { kind: "present", tid: 72, status: "pending" },
      desired: { kind: "editing" },
    });
    expect(trace.state.newTaskByProject[projectKey]).toBe(c);
  });

  it("scopes deletion to the selected persisted editor", () => {
    const trace = editorTrace();
    for (const tid of [71, 72]) {
      trace.dispatch({
        type: "open-persisted",
        editorId: `task:${tid}`,
        project,
        snapshot: snapshot(tid),
      });
    }
    const sibling = getEditor(trace.state, "task:72");
    expect(trace.dispatch({ type: "clear", editorId: "task:71" })).toEqual([
      { type: "delete-task", editorId: "task:71", tid: 71 },
    ]);
    expect(() =>
      trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 72 }),
    ).toThrow();
    trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 71 });
    expect(trace.state.editors["task:71"]).toBeUndefined();
    expect(getEditor(trace.state, "task:72")).toBe(sibling);
  });

  it.each([
    ["active", { active: true }],
    ["processing", { processing: true }],
    ["has messages", { hasMessages: true }],
  ] as const)(
    "rejects a %s snapshot before opening an editor",
    (_name, overrides) => {
      const trace = editorTrace(createDraftState());
      expect(() =>
        trace.dispatch({
          type: "open-persisted",
          editorId: "task:71",
          project,
          snapshot: { ...snapshot(71), ...overrides },
        }),
      ).toThrow();
      expect(trace.state).toEqual(createDraftState());
    },
  );

  it("cancels a scheduled create when the composition is cleared", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({
      type: "edit-text",
      editorId: a,
      hasText: true,
    });
    expect(
      trace.dispatch({ type: "clear", editorId: a, successor: b }),
    ).toEqual([
      { type: "cancel-create-schedule", editorId: a, correlationId: uuidA },
    ]);
    expect(trace.state.editors[a]).toBeUndefined();
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    expect(getEditor(trace.state, b).desired).toMatchObject({
      ...entryDefaults,
    });
    expect(trace.dispatch({ type: "clear", editorId: b })).toEqual([]);
  });

  it("keeps an empty composer bound while a Send is pending", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: snapshot(71),
      hasText: true,
    });
    expect(getEditor(trace.state, editorId).hasText).toBe(true);
    const emptied = { type: "edit-text", editorId, hasText: false } as const;

    expect(trace.dispatch({ ...emptied, hasPending: true })).toEqual([
      expect.objectContaining({ type: "project-draft", editorId, tid: 71 }),
    ]);
    expect(trace.dispatch({ ...emptied, hasPending: false })).toEqual([
      { type: "delete-task", editorId, tid: 71 },
    ]);
  });

  it("uses restored text to schedule creation when the project becomes ready", () => {
    const trace = editorTrace();
    trace.dispatch({
      type: "attach-new-task",
      editorId: a,
      project,
      hasText: true,
    });
    expect(trace.dispatch(metadata)).toEqual([
      expect.objectContaining({ type: "schedule-create", editorId: a }),
    ]);
  });

  it("creates a draft task for an image-only composition", () => {
    expect(
      hasDraftContent({
        hasText: false,
        title: "",
        overrides: {},
        attachmentCount: 1,
      }),
    ).toBe(true);
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    expect(
      trace.dispatch({ type: "set-attachment-count", editorId: a, count: 1 }),
    ).toContainEqual(
      expect.objectContaining({
        type: "schedule-create",
        editorId: a,
        correlationId: uuidA,
      }),
    );
    expect(
      trace.dispatch({
        type: "create-timer-due",
        editorId: a,
        correlationId: uuidA,
      }),
    ).toContainEqual(
      expect.objectContaining({
        type: "create-task",
        editorId: a,
      }),
    );
  });

  it("keeps a pending task when its text is erased and an image remains", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch(metadata);
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: { ...snapshot(71), attachmentCount: 1 },
      hasText: true,
    });
    const effects = trace.dispatch({
      type: "edit-text",
      editorId,
      hasText: false,
    });
    expect(effects).not.toContainEqual(
      expect.objectContaining({ type: "delete-task" }),
    );
    expect(getEditor(trace.state, editorId)).toMatchObject({
      remote: { kind: "present", tid: 71 },
      desired: { kind: "editing" },
    });
  });

  it("cancels draft creation when the last image is removed before binding", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "set-attachment-count", editorId: a, count: 1 });
    expect(
      trace.dispatch({
        type: "remove-attachment",
        editorId: a,
        hasText: false,
        attachmentCount: 0,
        successor: b,
      }),
    ).toContainEqual({
      type: "cancel-create-schedule",
      editorId: a,
      correlationId: uuidA,
    });
  });

  it("deletes the late task when its last image is removed during creation", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "set-attachment-count", editorId: a, count: 1 });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    trace.dispatch({
      type: "remove-attachment",
      editorId: a,
      hasText: false,
      attachmentCount: 0,
      successor: b,
    });

    expect(getEditor(trace.state, a).desired.kind).toBe("none");
    expect(
      trace.dispatch({
        type: "task-created",
        agent: "agent",
        editorId: a,
        tid: 71,
        correlationId: uuidA,
      }),
    ).toContainEqual({ type: "delete-task", editorId: a, tid: 71 });
  });

  it("deletes a pending task when its last image is removed", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch(metadata);
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: { ...snapshot(71), attachmentCount: 1 },
    });
    expect(
      trace.dispatch({
        type: "remove-attachment",
        editorId,
        hasText: false,
        attachmentCount: 0,
      }),
    ).toContainEqual({ type: "delete-task", editorId, tid: 71 });
  });

  it.each(["creating", "present"] as const)(
    "records a passive drop to zero while %s without clearing",
    (remote) => {
      const trace = editorTrace();
      trace.dispatch(metadata);
      const editorId = remote === "creating" ? a : "task:71";
      if (remote === "creating") {
        trace.dispatch({ type: "attach-new-task", editorId: a, project });
        trace.dispatch({ type: "set-attachment-count", editorId: a, count: 1 });
        trace.dispatch({
          type: "create-timer-due",
          editorId: a,
          correlationId: uuidA,
        });
      } else {
        trace.dispatch({
          type: "open-persisted",
          editorId,
          project,
          snapshot: { ...snapshot(71), attachmentCount: 1 },
        });
      }
      expect(
        trace.dispatch({ type: "set-attachment-count", editorId, count: 0 }),
      ).toEqual([]);
      expect(getEditor(trace.state, editorId)).toMatchObject({
        desired: { kind: "editing" },
        attachmentCount: 0,
      });
    },
  );

  it("skips a stale create timer after the last read finishes without an image", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "set-attachment-count", editorId: a, count: 1 });
    trace.dispatch({ type: "set-attachment-count", editorId: a, count: 0 });
    expect(
      trace.dispatch({
        type: "create-timer-due",
        editorId: a,
        correlationId: uuidA,
      }),
    ).toEqual([]);
    expect(getEditor(trace.state, a).createSchedule).toBeNull();
    expect(
      trace.dispatch({ type: "set-attachment-count", editorId: a, count: 1 }),
    ).toContainEqual(
      expect.objectContaining({ type: "schedule-create", editorId: a }),
    );
  });

  it.each([
    [false, 1],
    [true, 0],
  ] as const)(
    "keeps a pending editor with hasText=%s and %d remaining attachments",
    (hasText, attachmentCount) => {
      const trace = editorTrace();
      const editorId = "task:71";
      trace.dispatch(metadata);
      trace.dispatch({
        type: "open-persisted",
        editorId,
        project,
        snapshot: { ...snapshot(71), attachmentCount: 2 },
        hasText,
      });
      expect(
        trace.dispatch({
          type: "remove-attachment",
          editorId,
          hasText,
          attachmentCount,
        }),
      ).toEqual([]);
      expect(getEditor(trace.state, editorId)).toMatchObject({
        desired: { kind: "editing" },
        attachmentCount,
      });
    },
  );

  it("keeps a promoted composition when a snapshot names an unlisted entry point", () => {
    const trace = editorTrace();
    trace.dispatch({ ...metadata, metadata: { catalog: ["entry"], defaults } });
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    trace.dispatch({
      type: "task-created",
      agent: "agent",
      editorId: a,
      correlationId: uuidA,
      tid: 71,
      successor: b,
    });
    expect(
      trace.dispatch({
        type: "task-observed",
        editorId: a,
        observation: { tid: 71, entryPoint: "unavailable" },
      }),
    ).toEqual([
      expect.objectContaining({ type: "project-draft", editorId: a, tid: 71 }),
    ]);
    expect(getEditor(trace.state, a).desired).toMatchObject({
      entryPoint: "unavailable",
    });
    expect(editorSubmittable(trace.state, a)).toBe(false);
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
  });

  it("retains an absent editor and ignores repeated project metadata", () => {
    const trace = editorTrace();
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    const rejecting = {
      ...metadata,
      metadata: { catalog: [], defaults: null },
    };
    expect(trace.dispatch(rejecting)).toEqual([]);
    expect(trace.state.editors[a]).toBeDefined();
    const before = trace.state;
    expect(trace.dispatch(rejecting)).toEqual([]);
    expect(trace.state).toBe(before);
  });

  it("tracks tombstones independently across projects and removes only the matching deletion", () => {
    const trace = editorTrace();
    const otherProject = { ...project, workspace: "other workspace" };
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ ...metadata, project: otherProject });
    trace.dispatch({
      type: "attach-new-task",
      editorId: b,
      project: otherProject,
    });
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:71",
      project,
      snapshot: snapshot(71),
    });
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:72",
      project: otherProject,
      snapshot: snapshot(72),
    });
    trace.dispatch({ type: "clear", editorId: "task:71" });
    trace.dispatch({ type: "clear", editorId: "task:72" });
    expect(tombstonedTids(trace.state)).toEqual([71, 72]);

    trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 71 });
    expect(tombstonedTids(trace.state)).toEqual([72]);
    expect(trace.state.newTaskByProject).toEqual({
      [projectKey]: a,
      [createProjectKey(otherProject.workspace, otherProject.projectPath)]: b,
    });
    expect(
      trace.dispatch({
        type: "task-observed",
        editorId: "task:72",
        observation: { tid: 72, isProcessing: true },
      }),
    ).toEqual([]);
    expect(tombstonedTids(trace.state)).toEqual([]);
    expect(trace.state.editors["task:72"]).toBeUndefined();
  });

  it("drops an externally deleted editor and keeps its sibling", () => {
    const trace = editorTrace();
    for (const tid of [71, 72]) {
      trace.dispatch({
        type: "open-persisted",
        editorId: `task:${tid}`,
        project,
        snapshot: snapshot(tid),
      });
    }
    const sibling = getEditor(trace.state, "task:72");
    expect(
      trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 71 }),
    ).toEqual([]);
    expect(trace.state.editors["task:71"]).toBeUndefined();
    expect(getEditor(trace.state, "task:72")).toBe(sibling);
  });

  it("rejects duplicate identities and acknowledgements for another editor", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    const inFlight = trace.state;
    expect(() =>
      trace.dispatch({
        type: "attach-new-task",
        editorId: a,
        project: { ...project, workspace: "other" },
      }),
    ).toThrow("Duplicate draft editor");
    expect(() =>
      trace.dispatch({
        type: "open-persisted",
        editorId: "task:72",
        project,
        snapshot: snapshot(71),
      }),
    ).toThrow("must match the task ID");
    expect(() =>
      trace.dispatch({
        type: "task-created",
        agent: "agent",
        editorId: a,
        correlationId: uuidB,
        tid: 71,
        successor: b,
      }),
    ).toThrow("does not match the editor");
    expect(trace.state).toBe(inFlight);
    trace.dispatch({
      type: "task-created",
      agent: "agent",
      editorId: a,
      correlationId: uuidA,
      tid: 71,
      successor: b,
    });
    expect(() =>
      trace.dispatch({
        type: "open-persisted",
        editorId: "task:71",
        project,
        snapshot: snapshot(71),
      }),
    ).toThrow();
  });

  it("creates in the background and promotes the matching editor", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(
      trace.dispatch({
        type: "create-timer-due",
        editorId: a,
        correlationId: uuidA,
      }),
    ).toEqual([
      {
        type: "create-task",
        editorId: a,
        correlationId: uuidA,
        entryPoint: defaults.entryPoint,
        agent: undefined,
      },
    ]);
    const created = {
      type: "task-created",
      agent: "agent",
      editorId: a,
      correlationId: uuidA,
      tid: 71,
      successor: b,
    } as const;
    expect(() =>
      trace.dispatch({ ...created, correlationId: uuidB }),
    ).toThrow();
    expect(trace.state.newTaskByProject[projectKey]).toBe(a);
    expect(trace.dispatch(created)).toEqual([
      expect.objectContaining({
        type: "project-draft",
        editorId: a,
        tid: 71,
        form: { ...defaults, title: "", overrides: {} },
      }),
    ]);
    expect(getEditor(trace.state, a)).toMatchObject({
      remote: { kind: "present", tid: 71 },
      desired: { kind: "editing" },
    });
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    expect(getEditor(trace.state, b).desired).toMatchObject({
      kind: "editing",
    });
  });

  it("drops open, creating, and tombstoned editors and the project pointer on reset", () => {
    const trace = editorTrace();
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:71",
      project,
      snapshot: snapshot(71),
    });
    trace.dispatch({ type: "clear", editorId: "task:71" });
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:72",
      project,
      snapshot: snapshot(72),
    });
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    expect(trace.dispatch({ type: "connection-reset" })).toEqual([]);
    expect(trace.state).toEqual(createDraftState());
    expect(tombstonedTids(trace.state)).toEqual([]);
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: b, project });
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    expect(getEditor(trace.state, b).desired.kind).toBe("editing");
  });
});

describe("draft reducer validation and full observations", () => {
  const id = "task:71";
  const open = {
    type: "open-persisted",
    editorId: id,
    project,
    snapshot: snapshot(71),
  } as const;
  const attach = {
    type: "attach-new-task",
    editorId: a,
    project,
  } as const;

  function reject(
    trace: ReturnType<typeof editorTrace>,
    event: DraftEvent | ProjectMetadataFixture,
    message: string,
  ) {
    const before = trace.state;
    expect(() => trace.dispatch(event)).toThrow(message);
    expect(trace.state).toBe(before);
  }

  it("advances the baseline across consecutive settings observations", () => {
    const trace = editorTrace();
    trace.dispatch(open);
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: {
        tid: 71,
        entryPoint: "peer-entry-1",
        agent: "peer-agent-1",
      },
    });
    expect(getEditor(trace.state, id)).toMatchObject({
      observed: {
        entryPoint: "peer-entry-1",
        agent: "peer-agent-1",
      },
      desired: {
        entryPoint: "peer-entry-1",
      },
    });
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: {
        tid: 71,
        entryPoint: "peer-entry-2",
        agent: "peer-agent-2",
      },
    });
    const expected = {
      entryPoint: "peer-entry-2",
      agent: "peer-agent-2",
    };
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { entryPoint: expected.entryPoint },
      observed: expected,
    });
  });

  it("distinguishes omitted and explicitly empty form fields", () => {
    const trace = editorTrace();
    trace.dispatch(open);
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: Object.assign(
        Object.create({ agent: "inherited" }) as object,
        { tid: 71, entryPoint: "" },
      ),
    });
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { entryPoint: "" },
      observed: { agent: "agent", entryPoint: "" },
    });
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: { tid: 71, agent: "" },
    });
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { entryPoint: "" },
      observed: { agent: "", entryPoint: "" },
    });
  });

  it.each([0, -1, 1.5, 2147483648, NaN, "71"])(
    "rejects malformed tid %s",
    (tid) => {
      const trace = editorTrace();
      reject(
        trace,
        { ...open, snapshot: { ...open.snapshot, tid } as PersistedSnapshot },
        "positive signed 32-bit integer",
      );
      trace.dispatch(metadata);
      trace.dispatch(attach);
      trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
      trace.dispatch({
        type: "create-timer-due",
        editorId: a,
        correlationId: uuidA,
      });
      reject(
        trace,
        {
          type: "task-created",
          agent: "agent",
          editorId: a,
          correlationId: uuidA,
          tid: tid as number,
          successor: b,
        },
        "positive signed 32-bit integer",
      );
    },
  );

  it.each(["task:70", "composition:", "composition:  "])(
    "rejects malformed composition identity %s",
    (editorId) => {
      reject(
        editorTrace(),
        { ...attach, editorId: editorId as typeof a },
        "requires a browser UUID",
      );
    },
  );

  it.each(Object.keys(open.snapshot) as (keyof PersistedSnapshot)[])(
    "rejects inherited persisted field %s",
    (field) => {
      const { [field]: inherited, ...own } = open.snapshot;
      const incomplete = Object.assign(
        Object.create({ [field]: inherited }) as Partial<PersistedSnapshot>,
        own,
      );
      reject(
        editorTrace(),
        { ...open, snapshot: incomplete as PersistedSnapshot },
        "snapshot must be complete",
      );
    },
  );

  it.each([
    "entryPoint",
    "agent",
    "active",
    "processing",
    "hasMessages",
  ] as const)("rejects malformed persisted field %s", (field) => {
    reject(
      editorTrace(),
      { ...open, snapshot: { ...open.snapshot, [field]: undefined } },
      "snapshot must be complete",
    );
  });

  it.each([undefined, null, "snapshot"])(
    "rejects non-record persisted snapshot %s",
    (value) => {
      reject(
        editorTrace(),
        { ...open, snapshot: value as unknown as PersistedSnapshot },
        "snapshot must be complete",
      );
    },
  );

  it.each(["active", "processing", "hasMessages"] as const)(
    "rejects a persisted snapshot with %s",
    (field) => {
      reject(
        editorTrace(),
        { ...open, snapshot: { ...open.snapshot, [field]: true } },
        "Only a pending task",
      );
    },
  );

  it("opens an empty persisted pending draft", () => {
    const trace = editorTrace();
    trace.dispatch({ ...open, snapshot: snapshot(71) });
    expect(getEditor(trace.state, "task:71").desired).toMatchObject({
      kind: "editing",
    });
  });

  it("keeps a reopened image-only draft when the empty input is reported", () => {
    const trace = editorTrace();
    trace.dispatch({
      ...open,
      snapshot: { ...snapshot(71), attachmentCount: 1 },
    });
    expect(
      trace.dispatch({
        type: "edit-text",
        editorId: open.editorId,
        hasText: false,
      }),
    ).toEqual([expect.objectContaining({ type: "project-draft" })]);
    expect(getEditor(trace.state, open.editorId).remote).toMatchObject({
      kind: "present",
      tid: 71,
    });
  });

  it.each([
    "entryPoint",
    "agent",
    "status",
    "isProcessing",
    "hasMessages",
  ] as const)(
    "rejects malformed observation field %s before applying an active fact",
    (field) => {
      const trace = editorTrace();
      trace.dispatch(open);
      reject(
        trace,
        {
          type: "task-observed",
          editorId: id,
          observation: { tid: 71, status: "active", [field]: null },
        },
        `Observed ${["status", "isProcessing", "hasMessages"].includes(field) ? "activity" : "form"} field ${field}`,
      );
    },
  );

  it.each(["status", "isProcessing", "hasMessages"] as const)(
    "ignores inherited activity flag %s",
    (field) => {
      const trace = editorTrace();
      trace.dispatch(open);
      const before = trace.state;
      trace.dispatch({
        type: "task-observed",
        editorId: id,
        observation: Object.assign(
          Object.create({
            [field]: field === "status" ? "active" : true,
          }) as object,
          {
            tid: 71,
          },
        ),
      });
      expect(trace.state).toBe(before);
    },
  );

  it("rejects invalid delete and observation routing while retaining the owner and tombstone", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch(attach);
    trace.dispatch(open);
    for (const editorId of [a, id] as const) {
      reject(
        trace,
        { type: "task-deleted", editorId, tid: 72 },
        "Deletion acknowledgement does not match",
      );
      reject(
        trace,
        { type: "task-observed", editorId, observation: { tid: 72 } },
        "Observation does not match",
      );
    }
    trace.dispatch({ type: "clear", editorId: id });
    reject(
      trace,
      { type: "task-deleted", editorId: id, tid: 72 },
      "Deletion acknowledgement does not match",
    );
    reject(
      trace,
      { type: "task-observed", editorId: id, observation: { tid: 71 } },
      "Only a present task",
    );
    expect(tombstonedTids(trace.state)).toEqual([71]);
  });

  it("rejects an unknown editor, duplicate root, bad project, and missing successor", () => {
    const trace = editorTrace();
    reject(
      trace,
      { type: "edit-text", editorId: a, hasText: true },
      "Unknown draft editor",
    );
    expect(() => createProjectKey("bad\0workspace", "/ok")).toThrow(
      "cannot contain NUL",
    );
    expect(() => createProjectKey("good", "/bad\0path")).toThrow(
      "cannot contain NUL",
    );
    trace.dispatch(metadata);
    trace.dispatch(attach);
    reject(trace, { ...attach, editorId: b }, "already has a New Task editor");
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    reject(
      trace,
      { type: "clear", editorId: a },
      "requires the current editor and a successor",
    );
    const invalidPointer: DraftState = { ...trace.state, newTaskByProject: {} };
    reject(
      editorTrace(invalidPointer),
      { type: "clear", editorId: a, successor: b },
      "requires the current editor and a successor",
    );
  });

  it("ignores a create callback with a different identity", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch(attach);
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    const scheduled = trace.state;
    expect(
      trace.dispatch({
        type: "create-timer-due",
        editorId: a,
        correlationId: uuidB,
      }),
    ).toEqual([]);
    expect(trace.state).toBe(scheduled);
  });

  it("rejects an unexpected event type before touching state", () => {
    reject(
      editorTrace(),
      { type: "bogus" } as unknown as DraftEvent,
      "Unexpected value",
    );
  });
});

describe("project metadata and ownership handoff", () => {
  const id = "task:71";
  const attach = { type: "attach-new-task", project, editorId: a } as const;
  const known = {
    ...metadata,
    metadata: { catalog: ["entry"], defaults },
  } as const;
  const rejected = {
    ...metadata,
    metadata: {
      catalog: ["other"],
      defaults: { ...defaults, entryPoint: "other" },
    },
  } as const;
  const open = {
    type: "open-persisted",
    project,
    editorId: id,
    snapshot: snapshot(71),
  } as const;
  it.each([true, false])(
    "keeps the saved agent when the catalog arrives before opening: %s",
    (catalogFirst) => {
      const trace = editorTrace();
      for (const event of catalogFirst ? [known, open] : [open, known])
        expect(trace.dispatch(event)).toEqual([]);
      expect(
        selectionView(trace.state, getEditor(trace.state, id)),
      ).toMatchObject({
        entryPoint: defaults.entryPoint,
        agent: "agent",
      });
      expect(editorMetadataReady(trace.state, id)).toBe(true);
    },
  );

  const orders = (items: readonly string[]): string[][] =>
    items.length === 0
      ? [[]]
      : items.flatMap((first) =>
          orders(items.filter((other) => other !== first)).map((rest) => [
            first,
            ...rest,
          ]),
        );

  it.each(
    orders(["open", "drop", "restore", "snapshot"]).map((order) => ({
      order: order.join(","),
    })),
  )("keeps ownership and saved settings across $order", ({ order }) => {
    const trace = editorTrace();
    const catalog = (name: string): DraftEvent => ({
      type: "project-catalog",
      project,
      catalog: [
        {
          name,
          task_type: name,
          default_agent: "agent",
          allowed_agents: [
            "agent",
            "other",
            "selected",
            "alternate",
            "copilot",
          ],
          description: "",
          model_class: "",
          read_only: false,
        },
      ],
    });
    trace.dispatch({
      type: "workspace-draft-defaults",
      projects: [{ project, ...defaults }],
    });
    let listsEntry = false;
    for (const step of order.split(",")) {
      switch (step) {
        case "open":
          trace.dispatch(open);
          break;
        case "drop":
        case "restore":
          listsEntry = step === "restore";
          expect(
            trace.dispatch(catalog(listsEntry ? "entry" : "other")),
          ).toEqual([]);
          break;
        case "snapshot":
          if (trace.state.editors[id])
            trace.dispatch({
              type: "task-observed",
              editorId: id,
              observation: { tid: 71, ...defaults },
            });
          break;
      }
      if (trace.state.editors[id]) {
        expect(getEditor(trace.state, id)).toMatchObject({
          desired: entryDefaults,
          observed: defaults,
        });
        expect(editorSubmittable(trace.state, id)).toBe(listsEntry);
      }
    }
  });

  it("resolves a detached composition independently of the current project's editor", () => {
    const trace = editorTrace();
    trace.dispatch(attach);
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    trace.dispatch({
      ...attach,
      editorId: b,
      project: { ...project, projectPath: "/other" },
    });
    trace.dispatch({ type: "edit-text", editorId: b, hasText: true });
    expect(trace.dispatch(known)).toEqual([
      expect.objectContaining({
        type: "schedule-create",
        editorId: a,
        correlationId: uuidA,
      }),
    ]);
    expect(getEditor(trace.state, a).desired).toMatchObject({
      ...entryDefaults,
    });
    expect(getEditor(trace.state, b).defaults).toEqual({ entryPoint: null });
  });

  it("resolves a successor minted before metadata and keeps predecessor defaults thereafter", () => {
    const trace = editorTrace();
    trace.dispatch(attach);
    trace.dispatch({ type: "edit-text", editorId: a, hasText: true });
    trace.dispatch({ type: "clear", editorId: a, successor: b });
    expect(getEditor(trace.state, b).defaults).toEqual({ entryPoint: null });
    expect(trace.dispatch(known)).toEqual([]);
    expect(getEditor(trace.state, b).defaults).toEqual(entryDefaults);
    trace.dispatch({ type: "change-agent", editorId: b, agent: "selected" });
    trace.dispatch({ type: "edit-text", editorId: b, hasText: true });
    trace.dispatch({ type: "clear", editorId: b, successor: c });
    expect(getEditor(trace.state, c).desired).toMatchObject({
      entryPoint: "entry",
    });
  });

  it("rejects picker and submit intents with an unknown or unlisting catalog", () => {
    const trace = editorTrace();
    trace.dispatch(open);
    for (const catalog of [null, rejected]) {
      if (catalog) trace.dispatch(catalog);
      const state = trace.state;
      expect(() =>
        trace.dispatch({
          type: "change-entry-point",
          editorId: id,
          entryPoint: "entry",
        }),
      ).toThrow("Unknown entry point: entry");
      expect(editorSubmittable(trace.state, id)).toBe(false);
      expect(trace.state).toBe(state);
    }
    trace.dispatch({
      type: "change-entry-point",
      editorId: id,
      entryPoint: "other",
    });
    expect(editorSubmittable(trace.state, id)).toBe(false);
    const pending = getEditor(trace.state, id).selectionWrite!;
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: { tid: 71, entryPoint: "other", agent: "agent" },
    });
    trace.dispatch({ type: "write-result", editorId: id, id: pending.id });
    expect(editorSubmittable(trace.state, id)).toBe(true);
  });

  it("updates the roster and default together, preserves equal input, and clears both on reset", () => {
    const trace = editorTrace();
    trace.dispatch(known);
    trace.dispatch({
      type: "workspace-draft-defaults",
      projects: [{ project, entryPoint: defaults.entryPoint }],
    });
    trace.dispatch(open);
    const first = {
      type: "agents-list",
      agents: [
        agentInfoEntry({
          name: "agent",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
      ],
    } as const;
    expect(trace.dispatch(first)).toEqual([]);
    expect(selectionView(trace.state, getEditor(trace.state, id)).agent).toBe(
      "agent",
    );
    expect(trace.state.metadata.agents).toEqual(first.agents);
    const before = trace.state;
    expect(
      trace.dispatch({
        ...first,
        agents: first.agents.map((agent) => ({ ...agent })),
      }),
    ).toEqual([]);
    expect(trace.state).toBe(before);
    expect(
      trace.dispatch({
        ...first,
        agents: [
          ...first.agents,
          agentInfoEntry({
            name: "other",
            driver: "codex",
            supports_steering: true,
            availability: "available" as const,
          }),
        ],
      }),
    ).toEqual([]);
    expect(trace.state).not.toBe(before);
    expect(trace.state.editors).toBe(before.editors);
    expect(trace.dispatch({ type: "connection-reset" })).toEqual([]);
    expect(trace.state.metadata.agents).toBeNull();
  });

  it("releases a persisted editor when another client activates its task", () => {
    const trace = editorTrace();
    trace.dispatch(open);
    expect(
      trace.dispatch({
        type: "task-observed",
        editorId: id,
        observation: { tid: 71, isProcessing: true },
      }),
    ).toEqual([]);
    expect(trace.state.editors[id]).toBeUndefined();
  });

  it("rejects malformed metadata identities and non-null, non-string persisted agents", () => {
    const trace = editorTrace();
    const before = trace.state;
    expect(() =>
      trace.dispatch({
        type: "workspace-draft-defaults",
        projects: [
          { project: { ...project, workspace: "bad\0workspace" }, ...defaults },
        ],
      }),
    ).toThrow("cannot contain NUL");
    expect(() =>
      trace.dispatch({
        ...open,
        snapshot: { ...open.snapshot, agent: 1 as unknown as string },
      }),
    ).toThrow("snapshot must be complete");
    expect(trace.state).toBe(before);
  });
});

it("ignores an entry-point revert until the first write settles", () => {
  const trace = editorTrace();
  const editorId = "task:71";
  trace.dispatch({
    ...metadata,
    metadata: { catalog: ["entry", "other"], defaults },
  });
  trace.dispatch({
    type: "open-persisted",
    editorId,
    project,
    snapshot: snapshot(71),
  });
  trace.dispatch({ type: "change-entry-point", editorId, entryPoint: "other" });
  expect(
    trace.dispatch({
      type: "change-entry-point",
      editorId,
      entryPoint: "entry",
    }),
  ).toEqual([]);
  trace.dispatch({
    type: "task-observed",
    editorId,
    observation: { tid: 71, entryPoint: "other" },
  });
  expect(getEditor(trace.state, editorId).desired).toMatchObject({
    entryPoint: "other",
  });
});

describe("per-task settings", () => {
  const tid = 71;
  const id = "task:71";
  const preset = "Preset";
  const model = { model_class: "custom-model" };
  const template = { prompt_template: "Source-only prompt" };

  it("uses each entry default until the user picks an allowed agent", () => {
    const draft = settingsTrace(a);
    const catalog = [
      {
        name: "entry",
        default_agent: "agent",
        allowed_agents: ["agent", "alternate"],
      },
      {
        name: "other",
        default_agent: "alternate",
        allowed_agents: ["agent", "alternate"],
      },
      {
        name: "third",
        default_agent: "alternate",
        allowed_agents: ["alternate"],
      },
    ].map((entry) => ({
      ...entry,
      task_type: entry.name,
      description: "",
      model_class: "",
      read_only: false,
    }));
    draft.dispatch({ type: "project-catalog", project, catalog });
    draft.pick("other");
    expect(draft.form()).toMatchObject({ agent: "alternate" });
    draft.dispatch({ type: "change-agent", editorId: a, agent: "agent" });
    draft.pick("entry");
    draft.pick("other");
    expect(draft.form()).toMatchObject({ agent: "agent" });
    draft.pick("third");
    expect(draft.form()).toMatchObject({ agent: "alternate" });
    expect(draft.editor().choice).toBeNull();
  });

  it("keeps a saved allowed agent usable when a reloaded default is invalid", () => {
    const draft = settingsTrace(id, { agent: "codex" });
    const entry = {
      name: "entry",
      task_type: "entry",
      description: "",
      read_only: false,
      model_class: "",
      default_agent: "",
      allowed_agents: ["codex"],
      agent_error:
        "agent expression resolved to alternate; allowed agents: [codex]",
    };
    draft.dispatch({ type: "project-catalog", project, catalog: [entry] });
    expect(draft.form()).toMatchObject({ agent: "codex" });
    expect(editorSubmittable(draft.trace.state, id)).toBe(true);

    draft.dispatch({
      type: "project-catalog",
      project,
      catalog: [
        {
          ...entry,
          allowed_agents: ["alternate"],
          default_agent: "alternate",
          agent_error: undefined,
        },
      ],
    });
    expect(draft.form()).toMatchObject({ agent: "codex" });
    expect(editorSubmittable(draft.trace.state, id)).toBe(true);
    expect(
      writes(
        draft.dispatch({
          type: "change-agent",
          editorId: id,
          agent: "alternate",
        }),
      ),
    ).toContainEqual(
      expect.objectContaining({ type: "write-selection", agent: "alternate" }),
    );
  });

  it.each([{ allowed_agents: [] }, { allowed_agents: ["alternate"] }])(
    "keeps an existing draft eligible after reload with $allowed_agents",
    ({ allowed_agents }) => {
      const draft = settingsTrace(id, { agent: "codex" });
      const [write] = writes(draft.title(preset));
      draft.dispatch({
        type: "project-catalog",
        project,
        catalog: [
          {
            name: "entry",
            task_type: "entry",
            description: "",
            read_only: false,
            model_class: "",
            allowed_agents,
            default_agent: "",
            agent_error: "No usable entry default",
          },
        ],
      });
      expect(draft.form()).toMatchObject({ agent: "codex" });
      expect(editorSubmittable(draft.trace.state, id)).toBe(true);
      draft.observe({ title: preset });
      expect(writes(draft.result(write!.id))).toEqual([]);
      expect(draft.form()).toMatchObject({ title: preset });
    },
  );

  it("sends explicit choices on background creation", () => {
    const draft = settingsTrace(a);
    draft.dispatch({ type: "change-agent", editorId: a, agent: "codex" });
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual(
      expect.objectContaining({ type: "create-task", agent: "codex" }),
    );
  });

  it("adopts a server re-default without sending an agent write", () => {
    const draft = settingsTrace();
    const [write] = writes(draft.pick("other"));
    expect(write).toMatchObject({
      type: "write-selection",
      entryPoint: "other",
    });
    expect(
      writes(draft.observe({ entryPoint: "other", agent: "alternate" })),
    ).toEqual([]);
    const notice = "Agent switched to alternate: other allows [alternate]";
    expect(
      writes(
        draft.dispatch({
          type: "write-result",
          editorId: id,
          id: write!.id,
          notice,
        }),
      ),
    ).toEqual([]);
    expect(draft.form()).toMatchObject({ agent: "alternate" });
    expect(editorSettingsView(draft.editor())).toMatchObject({
      notice,
      errors: [],
    });
  });

  function settingsTrace(
    editorId: EditorId = id,
    persisted: Partial<PersistedSnapshot> = {},
  ) {
    const trace = editorTrace();
    trace.dispatch({
      ...metadata,
      metadata: { defaults, catalog: ["entry", "other", "third"] },
    });
    if (editorId === a)
      trace.dispatch({ type: "attach-new-task", editorId: a, project });
    else
      trace.dispatch({
        type: "open-persisted",
        editorId,
        project,
        snapshot: { ...snapshot(tid), ...persisted },
      });
    const dispatch = (event: DraftEvent) => trace.dispatch(event);
    const editor = () => getEditor(trace.state, editorId);
    const form = () => ({
      ...editor().desired,
      ...selectionView(trace.state, editor()),
    });
    const title = (title: string) =>
      dispatch({
        type: "change-title",
        editorId,
        title,
      });
    const changeOverrides = (changes: PersistedSnapshot["overrides"]) =>
      dispatch({
        type: "change-overrides",
        editorId,
        changes,
      });
    const overrides = (overrides: PersistedSnapshot["overrides"]) => {
      const visible = editorOverrides(editor());
      const keys = Object.keys({
        ...visible,
        ...overrides,
      }) as (keyof PersistedSnapshot["overrides"])[];
      return changeOverrides(
        Object.fromEntries(
          keys
            .filter((key) => visible[key] !== overrides[key])
            .map((key) => [key, overrides[key]]),
        ),
      );
    };
    const pick = (entryPoint: string) =>
      dispatch({ type: "change-entry-point", editorId, entryPoint });
    const observe = (
      fields: Omit<
        Extract<DraftEvent, { type: "task-observed" }>["observation"],
        "tid"
      >,
    ) =>
      dispatch({
        type: "task-observed",
        editorId,
        observation: { tid, ...fields },
      });
    const result = (
      id: string,
      error?: string,
      errorField?: string,
      notice?: string,
    ) =>
      dispatch({
        type: "write-result",
        editorId,
        id,
        error,
        errorField,
        notice,
      });
    const createTimer = () =>
      dispatch({
        type: "create-timer-due",
        editorId,
        correlationId: uuidA,
      });
    const created = (agent = editor().observed.agent ?? "agent") => [
      ...dispatch({
        type: "task-created",
        agent,
        editorId,
        correlationId: uuidA,
        tid,
        successor: b,
      }),
    ];
    const reject = () =>
      dispatch({
        type: "create-rejected",
        editorId,
        reason: "rejected",
      });
    return {
      trace,
      dispatch,
      editor,
      form,
      title,
      overrides,
      changeOverrides,
      pick,
      observe,
      result,
      createTimer,
      created,
      reject,
    };
  }

  function writes(effects: readonly DraftEffect[]) {
    return effects.filter(
      (effect) =>
        effect.type === "write-field" || effect.type === "write-selection",
    );
  }

  it("keeps the title when a background create is refused and retried", () => {
    const draft = settingsTrace(a);
    draft.title(preset);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.reject()).toEqual([]);
    expect(draft.form()).toMatchObject({
      kind: "editing",
      title: preset,
    });
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    expect(writes(draft.created())).toEqual([
      expect.objectContaining({ field: "title", value: preset }),
    ]);
  });

  it("waits for the roster after the scoped catalog resolves", () => {
    const trace = editorTrace(createDraftState());
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    expect(selectionView(trace.state, getEditor(trace.state, a)).agent).toBe(
      "agent",
    );
    expect(editorMetadataReady(trace.state, a)).toBe(false);
    expect(editorSubmittable(trace.state, a)).toBe(false);
    expect(
      trace.dispatch({ type: "edit-text", editorId: a, hasText: true }),
    ).toEqual([]);
    expect(
      trace.dispatch({
        type: "agents-list",
        agents: [
          agentInfoEntry({
            name: "agent",
            driver: "claude",
            supports_steering: true,
            availability: "available" as const,
          }),
        ],
      }),
    ).toContainEqual(
      expect.objectContaining({ type: "schedule-create", editorId: a }),
    );
    expect(editorMetadataReady(trace.state, a)).toBe(true);
  });

  const roster = [
    agentInfoEntry({
      name: "agent",
      driver: "claude",
      supports_steering: true,
      availability: "available" as const,
      supports_effort: true,
    }),
    agentInfoEntry({
      name: "copilot",
      driver: "copilot",
      supports_steering: false,
      availability: "available" as const,
      supports_effort: false,
    }),
    agentInfoEntry({
      name: "alternate",
      driver: "codex",
      supports_steering: true,
      availability: "available" as const,
      supports_effort: true,
    }),
  ];
  const effort = { effort: "high" };
  function catalog(
    draft: ReturnType<typeof settingsTrace>,
    defaultAgent = "agent",
    otherDefaultAgent = "copilot",
  ) {
    return draft.dispatch({
      type: "project-catalog",
      project,
      catalog: [
        {
          name: "entry",
          default_agent: defaultAgent,
          allowed_agents: ["agent", "copilot", "alternate"],
        },
        {
          name: "other",
          default_agent: otherDefaultAgent,
          allowed_agents: [otherDefaultAgent, "alternate"],
        },
      ].map((entry) => ({
        ...entry,
        task_type: entry.name,
        description: "",
        model_class: "",
        read_only: false,
      })),
    });
  }
  function selectAgent(
    draft: ReturnType<typeof settingsTrace>,
    editorId: EditorId,
    agent: string,
  ) {
    return draft.dispatch({ type: "change-agent", editorId, agent });
  }

  it("locks pickers during creation but writes the latest overrides and title at acknowledgement", () => {
    const draft = settingsTrace(a);
    catalog(draft);
    expect(draft.overrides(effort)).toContainEqual(
      expect.objectContaining({ type: "create-task", entryPoint: "entry" }),
    );
    expect(editorSettingsView(draft.editor()).selectionLocked).toBe(true);
    expect(draft.pick("other")).toEqual([]);
    expect(selectAgent(draft, a, "alternate")).toEqual([]);
    expect(draft.overrides({ effort: "low" })).toEqual([]);
    draft.title("Latest title");
    const selected = writes(draft.created("agent"));
    expect(selected).toEqual([
      expect.objectContaining({
        type: "write-field",
        field: "title",
        value: "Latest title",
      }),
      expect.objectContaining({
        type: "write-selection",
        overrides: { effort: "low" },
      }),
    ]);
    expect(selected[1]).not.toHaveProperty("entryPoint");
    expect(selected[1]).not.toHaveProperty("agent");
    expect(draft.form()).toMatchObject({
      entryPoint: "entry",
      agent: "agent",
      overrides: { effort: "low" },
    });
  });

  it.each(["entryPoint", "agent", "overrides"] as const)(
    "writes only %s and locks selection through its receipt",
    (field) => {
      const draft = settingsTrace();
      catalog(draft);
      const change =
        field === "entryPoint"
          ? draft.pick("other")
          : field === "agent"
            ? selectAgent(draft, id, "alternate")
            : draft.overrides(effort);
      const [effect] = writes(change);
      if (effect?.type !== "write-selection")
        throw new Error("Expected a selection write");
      const { id: writeId, ...write } = effect;
      expect(writeId).toMatch(/^draft-write:/);
      expect(write).toEqual({
        type: "write-selection",
        editorId: id,
        tid,
        ...(field === "entryPoint"
          ? { entryPoint: "other" }
          : field === "agent"
            ? { agent: "alternate" }
            : { overrides: effort }),
      });
      expect(editorSettingsView(draft.editor())).toMatchObject({
        selectionLocked: true,
        settingsLocked: false,
      });
      expect(draft.pick(field === "entryPoint" ? "entry" : "other")).toEqual(
        [],
      );
      expect(selectAgent(draft, id, "alternate")).toEqual([]);
      expect(writes(draft.title("Unblocked title"))).toContainEqual(
        expect.objectContaining({ field: "title", value: "Unblocked title" }),
      );
      draft.observe(
        field === "entryPoint"
          ? { entryPoint: "other", agent: "copilot" }
          : field === "agent"
            ? { agent: "alternate" }
            : { overrides: effort },
      );
      expect(editorSettingsView(draft.editor()).selectionLocked).toBe(true);
      expect(writes(draft.result(writeId))).toEqual([]);
      expect(editorSettingsView(draft.editor()).selectionLocked).toBe(false);
    },
  );

  it("uses a resolving placeholder until the server confirms the entry", () => {
    const draft = settingsTrace();
    catalog(draft);
    const [write] = writes(draft.pick("other"));
    expect(draft.form()).toMatchObject({
      entryPoint: "other",
      agent: null,
      agentResolving: true,
    });
    expect(editorSubmittable(draft.trace.state, id)).toBe(false);
    draft.observe({ entryPoint: "other", agent: "copilot" });
    expect(draft.form()).toMatchObject({
      agent: "copilot",
      agentResolving: false,
    });
    expect(writes(draft.result(write!.id))).toEqual([]);
  });

  it("does not resend an already committed entry after a peer changes it", () => {
    const draft = settingsTrace();
    catalog(draft);
    const [entry] = writes(draft.pick("other"));
    draft.observe({ entryPoint: "other", agent: "copilot" });
    expect(selectAgent(draft, id, "alternate")).toEqual([]);
    draft.observe({ entryPoint: "entry", agent: "agent" });
    expect(writes(draft.result(entry!.id))).toEqual([]);
    expect(draft.form()).toMatchObject({ entryPoint: "entry", agent: "agent" });
    const [agent] = writes(selectAgent(draft, id, "alternate"));
    expect(agent).toMatchObject({ agent: "alternate" });
    expect(agent).not.toHaveProperty("entryPoint");
    draft.observe({ agent: "alternate" });
    expect(writes(draft.result(agent!.id))).toEqual([]);
    expect(draft.form()).toMatchObject({
      entryPoint: "entry",
      agent: "alternate",
    });
  });

  it.each(["entryPoint", "agent", "overrides"] as const)(
    "shows a rejected %s write without queuing a newer choice",
    (field) => {
      const draft = settingsTrace();
      catalog(draft);
      const [write] = writes(
        field === "entryPoint"
          ? draft.pick("other")
          : field === "agent"
            ? selectAgent(draft, id, "alternate")
            : draft.overrides(effort),
      );
      expect(draft.pick(field === "entryPoint" ? "entry" : "other")).toEqual(
        [],
      );
      expect(selectAgent(draft, id, "alternate")).toEqual([]);
      const wireField = {
        entryPoint: "agent",
        agent: undefined,
        overrides: "effort",
      }[field];
      const controlField = {
        entryPoint: "entry_point",
        agent: "agent",
        overrides: "effort",
      }[field];
      const rejected = draft.result(write!.id, "Selection refused", wireField);
      expect(writes(rejected)).toEqual([]);

      expect(draft.form()).toMatchObject({
        entryPoint: "entry",
        agent: "agent",
        overrides: field === "overrides" ? effort : {},
      });

      expect(editorSettingsView(draft.editor()).errors).toContainEqual({
        message: "Selection refused",
        field: controlField,
      });
    },
  );

  it("retains effort through absent previews and writes it on acknowledgement before observations", () => {
    const draft = settingsTrace(a);
    draft.dispatch({
      type: "agents-list",
      agents: roster,
    });
    catalog(draft);
    draft.overrides(effort);
    draft.reject();
    catalog(draft, "copilot");
    expect(draft.form()).toMatchObject({ agent: "copilot", overrides: effort });
    expect(editorSettingsView(draft.editor()).notice).toBeUndefined();
    const effects = draft.title("Saved");
    expect(effects).toContainEqual(
      expect.objectContaining({ type: "create-task", agent: undefined }),
    );
    catalog(draft, "agent");
    catalog(draft, "copilot");
    expect(writes(draft.created("agent"))).toContainEqual(
      expect.objectContaining({ type: "write-selection", overrides: effort }),
    );
  });

  it("uses the committed override and the notice from the server result", () => {
    const draft = settingsTrace(id, { overrides: effort });
    catalog(draft);
    const [write] = writes(draft.pick("other"));
    draft.observe({ entryPoint: "other", agent: "copilot", overrides: {} });
    const notice = "Agent switched to copilot. Reset overrides: Effort";
    expect(
      writes(draft.result(write!.id, undefined, undefined, notice)),
    ).toEqual([]);
    expect(editorSettingsView(draft.editor()).notice).toBe(notice);
    expect(draft.form()).toMatchObject({ agent: "copilot", overrides: {} });
  });

  it.each(["prompt_template", "system_prompt_template"] as const)(
    "keeps a removed %s override dropped when flushing a queued effort edit",
    (field) => {
      const draft = settingsTrace(id, {
        overrides: { [field]: "Replacement template" },
      });
      catalog(draft);
      const [picker] = writes(draft.pick("other"));
      expect(writes(draft.changeOverrides(effort))).toEqual([]);
      draft.observe({ entryPoint: "other", agent: "copilot", overrides: {} });

      const followups = writes(draft.result(picker!.id));
      expect(followups).toEqual([
        expect.objectContaining({ type: "write-selection", overrides: effort }),
      ]);
      expect(draft.form().overrides).toEqual(effort);
      draft.observe({ overrides: effort });
      expect(writes(draft.result(followups[0]!.id))).toEqual([]);
      expect(draft.form().overrides).toEqual(effort);
    },
  );

  it("requires the matching committed snapshot before settling selection", () => {
    const draft = settingsTrace();
    catalog(draft);
    const [write] = writes(draft.pick("other"));
    draft.observe({ entryPoint: "third", agent: "alternate" });
    expect(draft.form()).toMatchObject({
      entryPoint: "other",
      agentResolving: true,
    });
    expect(() => draft.result(write!.id)).toThrow(
      "without its committed snapshot",
    );
    draft.observe({ entryPoint: "other", agent: "copilot" });
    draft.result(write!.id);
    expect(
      writes(
        draft.observe({
          entryPoint: "third",
          agent: "alternate",
          overrides: effort,
        }),
      ),
    ).toEqual([]);
    expect(draft.form()).toMatchObject({
      entryPoint: "third",
      agent: "alternate",
      overrides: effort,
    });
  });

  it("does not write a same-agent choice and rejects a mismatched creation acknowledgement", () => {
    const saved = settingsTrace();
    expect(writes(selectAgent(saved, id, "agent"))).toEqual([]);
    expect(saved.editor().choice).toBeNull();
    const pending = settingsTrace(a);
    catalog(pending);
    selectAgent(pending, a, "alternate");
    pending.title("Create");
    expect(() => pending.created("agent")).toThrow(
      "does not match the saved agent",
    );
  });

  it.each([true, false])(
    "carries an explicit choice to a successor only if still allowed (%s)",
    (allowed) => {
      const draft = settingsTrace(a);
      catalog(draft);
      selectAgent(draft, a, "alternate");
      draft.title("Create");
      if (!allowed) {
        draft.dispatch({
          type: "project-catalog",
          project,
          catalog: [
            {
              name: "entry",
              task_type: "entry",
              description: "",
              model_class: "",
              read_only: false,
              default_agent: "agent",
              allowed_agents: ["agent"],
            },
          ],
        });
      }
      draft.created("alternate");
      const successor = getEditor(draft.trace.state, b);
      expect(successor.choice).toBe(allowed ? "alternate" : null);
      expect(selectionView(draft.trace.state, successor).agent).toBe(
        allowed ? "alternate" : "agent",
      );
    },
  );

  it("recovers an empty saved agent only after an explicit selection", () => {
    const draft = settingsTrace(id, { agent: "" });
    catalog(draft);
    expect(draft.form()).toMatchObject({ agent: "", agentResolving: false });
    expect(editorMetadataReady(draft.trace.state, id)).toBe(true);
    expect(editorSubmittable(draft.trace.state, id)).toBe(false);
    expect(writes(draft.observe({ agent: "" }))).toEqual([]);
    const [write] = writes(selectAgent(draft, id, "alternate"));
    expect(write).toMatchObject({
      type: "write-selection",
      agent: "alternate",
    });
    expect(write).not.toHaveProperty("entryPoint");
    draft.observe({ agent: "alternate" });
    expect(writes(draft.result(write!.id))).toEqual([]);
    expect(editorSubmittable(draft.trace.state, id)).toBe(true);
  });

  it("uses the new implicit agent after a create rejection", () => {
    const draft = settingsTrace(a);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual(
      expect.objectContaining({ type: "create-task", agent: undefined }),
    );
    draft.dispatch({
      type: "project-catalog",
      project,
      catalog: [
        {
          name: "entry",
          task_type: "entry",
          description: "",
          read_only: false,
          model_class: "",
          default_agent: "alternate",
          allowed_agents: ["agent", "alternate"],
        },
      ],
    });
    expect(draft.reject()).toEqual([]);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual(
      expect.objectContaining({ type: "create-task", agent: undefined }),
    );
    draft.created("alternate");
    expect(draft.form()).toMatchObject({ kind: "editing", agent: "alternate" });
  });

  it("writes the preset when background creation binds the task", () => {
    const draft = settingsTrace(a);
    expect(draft.title(preset)).toEqual([
      {
        type: "create-task",
        editorId: a,
        correlationId: uuidA,
        entryPoint: defaults.entryPoint,
        agent: undefined,
      },
    ]);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    const fieldWrites = writes(draft.created()).filter(
      (effect) => effect.type === "write-field",
    );
    expect(fieldWrites.map(({ field, value }) => [field, value])).toEqual([
      ["title", preset],
    ]);
    expect(draft.form().kind).toBe("editing");

    const successor = getEditor(draft.trace.state, b);
    expect(successor.desired).toMatchObject({ title: "" });
    expect(editorOverrides(successor)).toEqual({});
  });

  it("sends a reset only after the previous override receipt", () => {
    const draft = settingsTrace();
    const [first] = writes(draft.overrides(model));
    expect(writes(draft.overrides({}))).toEqual([]);
    draft.observe({ overrides: model });
    expect(draft.form()).toMatchObject({ overrides: {} });
    const [reset] = writes(draft.result(first!.id));
    expect(reset).toMatchObject({ type: "write-selection", overrides: {} });
    draft.observe({ overrides: {} });
    expect(writes(draft.result(reset!.id))).toEqual([]);
  });

  it("rebases a newer edit onto the committed overrides after an override receipt", () => {
    const draft = settingsTrace();
    const [first] = writes(draft.overrides(model));
    expect(writes(draft.changeOverrides(effort))).toEqual([]);
    const committed = { model_class: "server-model", read_only: true };
    draft.observe({ overrides: committed });

    const expected = { ...committed, ...effort };
    expect(writes(draft.result(first!.id))).toEqual([
      expect.objectContaining({ type: "write-selection", overrides: expected }),
    ]);
    expect(draft.form().overrides).toEqual(expected);
  });

  it("emits a selection write for compatible effort at create acknowledgement", () => {
    const draft = settingsTrace(a);
    const effort = { effort: "high" };
    draft.overrides(effort);
    const effects = writes(draft.created("agent"));
    expect(effects).toEqual([
      expect.objectContaining({ type: "write-selection", overrides: effort }),
    ]);
  });

  it("keeps a rejected title across a model edit and never retries either rejected value on Send", () => {
    const draft = settingsTrace();
    draft.result(writes(draft.title("bad title"))[0]!.id, "Title refused");
    draft.result(writes(draft.overrides(model))[0]!.id, "Override refused");
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Title refused", field: "title" },
      { message: "Override refused" },
    ]);
    const [reset] = writes(draft.overrides({}));
    expect(reset).toMatchObject({ overrides: {} });
    draft.observe({ overrides: {} });
    draft.result(reset!.id);
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Title refused", field: "title" },
    ]);
  });

  it("keeps an override rejection when another field changes in a peer snapshot", () => {
    const draft = settingsTrace();
    draft.result(writes(draft.overrides(model))[0]!.id, "Override refused");

    draft.observe({ agent: "codex", overrides: {} });
    expect(draft.form()).toMatchObject({ overrides: model });
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Override refused" },
    ]);
  });

  it("adopts a peer override received during a picker write that fails", () => {
    const draft = settingsTrace();
    const picker = writes(draft.pick("other"))[0]!;
    draft.observe({ entryPoint: "entry", overrides: model });
    draft.result(picker.id, "Picker refused");
    expect(draft.editor().observed.overrides).toEqual(model);
    const next = writes(
      draft.overrides({ ...draft.form().overrides, read_only: true }),
    );
    expect(next).toEqual([
      expect.objectContaining({
        type: "write-selection",
        overrides: { ...model, read_only: true },
      }),
    ]);
  });

  it("keeps the carry from an accepted picker when the next picker fails", () => {
    const draft = settingsTrace(id, { overrides: template });
    const accepted = writes(draft.pick("other"))[0]!;
    expect(writes(draft.pick("third"))).toEqual([]);
    draft.observe({ entryPoint: "other", overrides: {} });
    expect(writes(draft.result(accepted.id))).toEqual([]);
    const [refused] = writes(draft.pick("third"));
    draft.result(refused!.id, "Picker refused");
    expect(draft.form()).toMatchObject({ entryPoint: "other" });
    expect(draft.form().overrides).toEqual({});
  });

  it("clears a rejected edit on a genuine peer change during a picker that fails", () => {
    const draft = settingsTrace();
    const setting = writes(draft.overrides(model))[0]!;
    draft.result(setting.id, "Override refused");
    const picker = writes(draft.pick("other"))[0]!;
    draft.observe({ overrides: template });
    draft.result(picker.id, "Picker refused");
    expect(draft.form().overrides).toEqual(template);
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Picker refused", field: "entry_point" },
    ]);
  });

  it("keeps unconfirmed settings when a picker fails after an override refusal", () => {
    const draft = settingsTrace();
    const [setting] = writes(draft.overrides(model));
    draft.result(setting!.id, "Override refused");
    const [picker] = writes(draft.pick("other"));
    draft.result(picker!.id, "Picker refused");
    expect(draft.form()).toMatchObject({
      entryPoint: "entry",
      overrides: model,
    });
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Override refused", field: undefined },
      { message: "Picker refused", field: "entry_point" },
    ]);
  });

  it.each(["entry", "agent"] as const)(
    "preserves a refused override when a successful %s picker leaves saved overrides unchanged",
    (pickerField) => {
      const draft = settingsTrace();
      catalog(draft);
      const [setting] = writes(draft.overrides(model));
      draft.result(setting!.id, "Override refused", "model_class");
      const [picker] = writes(
        pickerField === "entry"
          ? draft.pick("other")
          : selectAgent(draft, id, "alternate"),
      );
      draft.observe({
        ...(pickerField === "entry"
          ? { entryPoint: "other" }
          : { agent: "alternate" }),
        overrides: {},
      });
      expect(writes(draft.result(picker!.id))).toEqual([]);
      expect(editorSettingsView(draft.editor()).errors).toEqual([
        { message: "Override refused", field: "model_class" },
      ]);
      expect(draft.form()).toMatchObject({ overrides: model });
    },
  );

  it.each(["entry", "agent", "overrides"] as const)(
    "flushes only the latest override after a pending %s write",
    (field) => {
      const draft = settingsTrace(id, { overrides: template });
      catalog(draft);
      const [write] = writes(
        field === "entry"
          ? draft.pick("other")
          : field === "agent"
            ? selectAgent(draft, id, "alternate")
            : draft.overrides({ prompt_template: "A" }),
      );
      expect(writes(draft.overrides({ prompt_template: "AB" }))).toEqual([]);
      const latest = { prompt_template: "ABC" };
      expect(writes(draft.overrides(latest))).toEqual([]);
      draft.observe(
        field === "entry"
          ? { entryPoint: "other", overrides: {} }
          : field === "agent"
            ? { agent: "alternate", overrides: {} }
            : { overrides: { prompt_template: "A" } },
      );
      expect(draft.form().overrides).toEqual(latest);
      const [followup] = writes(draft.result(write!.id));
      expect(followup).toEqual({
        type: "write-selection",
        editorId: id,
        tid,
        id: followup?.id,
        overrides: latest,
      });
      draft.observe({ overrides: latest });
      expect(writes(draft.result(followup!.id))).toEqual([]);
      expect(draft.form().overrides).toEqual(latest);
    },
  );

  it.each(["entry", "agent"] as const)(
    "restores saved overrides after a refused %s picker",
    (field) => {
      const draft = settingsTrace(id, { overrides: template });
      catalog(draft);
      const [picker] = writes(
        field === "entry"
          ? draft.pick("other")
          : selectAgent(draft, id, "alternate"),
      );
      const latest = { prompt_template: "New prompt" };
      expect(writes(draft.overrides(latest))).toEqual([]);
      expect(draft.form().overrides).toEqual(latest);

      const refused = draft.result(picker!.id, "Picker refused");

      expect(draft.form()).toMatchObject({
        entryPoint: "entry",
        agent: "agent",
        overrides: template,
      });
      expect(writes(refused)).toEqual([]);
    },
  );

  it("adopts a changed peer override and clears the prior rejection", () => {
    const draft = settingsTrace();
    draft.result(writes(draft.overrides(model))[0]!.id, "Override refused");

    draft.observe({ overrides: template });
    expect(draft.form()).toMatchObject({ overrides: template });
    expect(editorSettingsView(draft.editor()).errors).toEqual([]);
  });

  it("uses raw title values while pending and adopts a later peer title", () => {
    const draft = settingsTrace(id, { title: "\ufeffTitle" });
    const first = writes(draft.title("Title"))[0]!;
    expect(first).toMatchObject({ field: "title", value: "Title" });
    draft.result(first.id);
    const padded = writes(draft.title("  Local  "))[0]!;
    draft.observe({ title: "Local" });
    draft.result(padded.id);
    expect(draft.form()).toMatchObject({ title: "  Local  " });
    draft.observe({ title: "Peer" });
    expect(draft.form()).toMatchObject({ title: "Peer" });
  });

  it("ignores a superseded title refusal and accepts a peer entry point", () => {
    const draft = settingsTrace();
    const older = writes(draft.title("old title"))[0]!;
    const newer = writes(draft.title(preset))[0]!;
    draft.observe({ entryPoint: "other", overrides: model });
    expect(draft.result(older.id, "refused")).toEqual([]);
    const ready = draft.result(newer.id);
    expect(writes(ready)).toEqual([]);

    expect(draft.form()).toMatchObject({
      entryPoint: "other",
      overrides: model,
    });
  });

  function draftWithPool() {
    const draft = settingsTrace();
    draft.dispatch({
      type: "agents-list",
      agents: [
        agentInfoEntry({
          name: "agent",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
        agentInfoEntry({
          name: "good-member",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
        agentInfoEntry({
          name: "broken-member",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
        agentInfoEntry({
          name: "pool",
          supports_steering: true,
          driver: "claude",
          availability: "available",
          pool_members: ["good-member", "broken-member"],
          pool_strategy: "round_robin",
        }),
      ],
    });
    return draft;
  }

  function pendingPoolSelection() {
    const draft = draftWithPool();
    const [pick] = writes(selectAgent(draft, id, "pool"));
    expect(pick).toMatchObject({ type: "write-selection", agent: "pool" });
    expect(draft.form()).toMatchObject({ kind: "editing", agent: "pool" });
    return { draft, writeId: pick!.id };
  }

  it("ignores an override edit while a pool selection is pending", () => {
    const { draft, writeId } = pendingPoolSelection();

    expect(writes(draft.overrides(model))).toEqual([]);
    expect(draft.form()).toMatchObject({ agent: "pool", overrides: {} });
    expect(writes(draft.observe({ agent: "pool", overrides: {} }))).toEqual([]);
    expect(writes(draft.result(writeId))).toEqual([]);
    expect(writes(draft.overrides(model))).toEqual([]);
    expect(draft.form()).toMatchObject({ agent: "pool", overrides: {} });
  });

  it("drops queued overrides when an entry-point change selects a pool", () => {
    const draft = draftWithPool();
    catalog(draft, "agent", "pool");

    const [write] = writes(draft.pick("other"));
    expect(writes(draft.overrides(model))).toEqual([]);
    expect(draft.form()).toMatchObject({ overrides: model });
    expect(
      writes(
        draft.observe({ entryPoint: "other", agent: "pool", overrides: {} }),
      ),
    ).toEqual([]);
    expect(writes(draft.result(write!.id))).toEqual([]);
    expect(draft.form()).toMatchObject({ agent: "pool", overrides: {} });
  });

  it("clears a rejected override when an entry-point change selects a pool", () => {
    const draft = draftWithPool();
    catalog(draft, "agent", "pool");
    const [rejected] = writes(
      draft.overrides({ prompt_template: "{{ read_only }}" }),
    );
    draft.result(rejected!.id, "Unknown variable", "prompt_template");
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { field: "prompt_template", message: "Unknown variable" },
    ]);

    const [toPool] = writes(draft.pick("other"));
    draft.observe({ entryPoint: "other", agent: "pool", overrides: {} });
    expect(editorSettingsView(draft.editor()).errors).toEqual([]);
    expect(draft.form()).toMatchObject({ overrides: {} });
    expect(writes(draft.result(toPool!.id))).toEqual([]);

    const [toConcrete] = writes(draft.pick("entry"));
    draft.observe({ entryPoint: "entry", agent: "agent", overrides: {} });
    expect(writes(draft.result(toConcrete!.id))).toEqual([]);
    expect(editorSettingsView(draft.editor()).errors).toEqual([]);
    expect(writes(draft.overrides(model))).toEqual([
      expect.objectContaining({ type: "write-selection", overrides: model }),
    ]);
  });

  const poolMemberTimings = ["before", "after"] as const;

  it.each([
    ...poolMemberTimings.map((timing) => ({ timing, poolSnapshot: true })),
    { timing: "before", poolSnapshot: false },
  ])(
    "adopts the pool member on success with a member snapshot $timing the receipt (pool snapshot: $poolSnapshot)",
    ({ timing, poolSnapshot }) => {
      const { draft, writeId } = pendingPoolSelection();
      const observeMember = () => draft.observe({ agent: "good-member" });

      if (poolSnapshot) {
        const committed = draft.observe({ agent: "pool" });
        expect(writes(committed)).toEqual([]);
      }
      if (timing === "before") {
        const observed = observeMember();
        expect(writes(observed)).toEqual([]);

        expect(draft.form()).toMatchObject({
          kind: "editing",
          agent: poolSnapshot ? "good-member" : "pool",
        });
      }

      const receipt = draft.result(writeId);
      expect(writes(receipt)).toEqual([]);

      expect(draft.form()).toMatchObject({
        kind: "editing",
        agent: timing === "before" ? "good-member" : "pool",
      });
      if (timing === "after") {
        const observed = observeMember();
        expect(writes(observed)).toEqual([]);
      }
      expect(draft.form()).toMatchObject({
        kind: "editing",
        agent: "good-member",
      });
      expect(editorSettingsView(draft.editor()).errors).toEqual([]);
    },
  );

  it("adopts the pool member when the observed pool member is removed from the catalog before success", () => {
    const { draft, writeId } = pendingPoolSelection();
    expect(writes(draft.observe({ agent: "good-member" }))).toEqual([]);
    draft.dispatch({
      type: "agents-list",
      agents: [
        agentInfoEntry({
          name: "agent",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
        agentInfoEntry({
          name: "broken-member",
          driver: "claude",
          supports_steering: true,
          availability: "available" as const,
        }),
        agentInfoEntry({
          name: "pool",
          supports_steering: true,
          driver: "claude",
          availability: "available",
          pool_members: ["broken-member"],
          pool_strategy: "round_robin",
        }),
      ],
    });
    expect(writes(draft.result(writeId))).toEqual([]);
    expect(draft.form()).toMatchObject({ agent: "good-member" });
    expect(writes(draft.observe({ agent: "good-member" }))).toEqual([]);

    expect(draft.form()).toMatchObject({
      kind: "editing",
      agent: "good-member",
    });
  });

  it.each(poolMemberTimings)(
    "handles pool rejection with a member snapshot %s the receipt",
    (timing) => {
      const { draft, writeId } = pendingPoolSelection();
      const observeMember = () => {
        const observed = draft.observe({ agent: "good-member" });
        expect(writes(observed)).toEqual([]);

        expect(draft.form()).toMatchObject({
          kind: "editing",
          agent: timing === "before" ? "pool" : "good-member",
        });
      };
      if (timing === "before") {
        observeMember();
        expect(draft.editor().selectionWrite).toMatchObject({ id: writeId });
        expect(draft.editor().selectionWrite?.confirmed).toBeUndefined();
      }

      const error = "Pool member 'broken-member' has invalid settings";
      const receipt = draft.result(writeId, error);
      expect(writes(receipt)).toEqual([]);

      expect(draft.form()).toMatchObject({
        kind: "editing",
        agent: timing === "before" ? "good-member" : "agent",
      });

      expect(editorSettingsView(draft.editor()).errors).toEqual([
        { message: error, field: "agent" },
      ]);
      if (timing === "after") observeMember();
    },
  );

  it("retries a rejected settings-only create under the newly selected entry point", () => {
    const draft = settingsTrace(a);
    draft.overrides(template);
    expect(draft.reject()).toEqual([]);
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "rejected" },
    ]);
    draft.trace.dispatch({
      ...metadata,
      metadata: {
        defaults: { ...defaults, entryPoint: "other" },
        catalog: ["other"],
      },
    });
    draft.pick("other");
    expect(editorSettingsView(draft.editor()).settingsLocked).toBe(false);
    expect(draft.form().overrides).toEqual(template);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual({
      type: "create-task",
      editorId: a,
      correlationId: uuidA,
      entryPoint: "other",
      agent: undefined,
    });
    expect(writes(draft.created())).toEqual([
      expect.objectContaining({ type: "write-selection", overrides: template }),
    ]);
  });

  it("creates and hydrates a draft with only a raw U+FEFF title", () => {
    const title = "\ufeff";
    const fresh = settingsTrace(a);
    expect(fresh.title(title)).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    expect(writes(fresh.created())).toEqual([
      expect.objectContaining({ field: "title", value: title }),
    ]);
    expect(settingsTrace(id, { title }).form()).toMatchObject({
      kind: "editing",
      title,
    });
  });

  it("publishes a fresh rejection signal when a retry repeats the create error", () => {
    const draft = settingsTrace(a);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    draft.reject();
    const first = editorSettingsView(draft.editor());
    expect(first.errors).toEqual([{ message: "rejected" }]);
    draft.dispatch({ type: "edit-text", editorId: a, hasText: true });
    expect(draft.createTimer()).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    draft.reject();
    const second = editorSettingsView(draft.editor());
    expect(second.errors).toEqual(first.errors);
    expect(second.settingsErrorVersion).toBe(first.settingsErrorVersion + 1);
  });

  it("releases the editor when a peer starts the task during a pending title write", () => {
    const draft = settingsTrace();
    expect(writes(draft.title(preset))).toEqual([
      expect.objectContaining({ field: "title", value: preset }),
    ]);
    expect(draft.observe({ hasMessages: true })).toEqual([]);
    expect(draft.trace.state.editors[id]).toBeUndefined();
  });

  it.each(["title", "overrides"] as const)(
    "writes the last %s reset while keeping a remote draft bound",
    (field) => {
      const draft = settingsTrace(id, {
        ...(field === "title" ? { title: preset } : { overrides: model }),
      });
      const effects = field === "title" ? draft.title("") : draft.overrides({});
      expect(writes(effects)).toEqual([
        expect.objectContaining(
          field === "title"
            ? { field, value: "" }
            : { type: "write-selection", overrides: {} },
        ),
      ]);
      const [write] = writes(effects);
      draft.observe(field === "title" ? { title: "" } : { overrides: {} });
      expect(writes(draft.result(write!.id))).toEqual([]);
      expect(draft.form()).toMatchObject({ title: "", overrides: {} });
      expect(draft.editor().remote).toMatchObject({ kind: "present", tid });
    },
  );

  it("keeps the created draft after a pre-ack settings reset", () => {
    const draft = settingsTrace(a);
    draft.title(preset);
    expect(draft.title("")).toEqual([]);
    expect(draft.editor().desired).toMatchObject({
      kind: "editing",
      title: "",
    });
    expect(writes(draft.created())).toEqual([]);
    expect(draft.editor().remote).toMatchObject({ kind: "present", tid });
  });

  it("clears a rejected local title when a dedicated peer observation repeats the mirror", () => {
    const draft = settingsTrace(id, { title: preset });
    const [write] = writes(draft.title("Rejected title"));
    draft.result(write!.id, "Invalid title");
    draft.observe({ title: preset });
    expect(draft.form()).toMatchObject({ title: preset });
    expect(editorSettingsView(draft.editor()).errors).toEqual([]);
  });

  it("reopens settings-only drafts", () => {
    const draft = settingsTrace(id, {
      title: preset,
      overrides: model,
    });
    expect(draft.form()).toMatchObject({
      kind: "editing",
      title: preset,
      overrides: model,
    });
  });
});
