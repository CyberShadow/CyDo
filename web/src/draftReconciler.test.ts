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
    if (editor.desired.kind === "submitting")
      expect(editor.remote.kind).toBe("creating");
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

function snapshot(tid: number, text: string): PersistedSnapshot {
  return {
    tid,
    text,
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
    expect(getEditor(trace.state, a).desired).toMatchObject({ text: "" });
    expect(
      trace.dispatch({
        type: "edit-text",
        editorId: a,
        text: "before metadata",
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
        content: null,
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
      desired: { text: "before metadata", ...entryDefaults },
    });
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    expect(getEditor(trace.state, b).desired).toMatchObject({
      text: "",
      ...entryDefaults,
    });
  });

  it("creates B before A settles and deletes only A when its acknowledgement arrives", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, text: "discard A" });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    expect(
      trace.dispatch({ type: "clear", editorId: a, successor: b }),
    ).toEqual([]);
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    trace.dispatch({ type: "edit-text", editorId: b, text: "keep B" });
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
      desired: { text: "keep B" },
    });
    expect(trace.state.newTaskByProject[projectKey]).toBe(c);
  });

  it("keeps independent persisted forms and scopes delayed saves and deletion to each tid", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    expect(
      trace.dispatch({
        type: "open-persisted",
        editorId: "task:71",
        project,
        snapshot: snapshot(71, "A"),
      }),
    ).toEqual([]);
    expect(
      trace.dispatch({
        type: "open-persisted",
        editorId: "task:72",
        project,
        snapshot: snapshot(72, "B"),
      }),
    ).toEqual([]);
    expect(trace.dispatch({ type: "clear", editorId: a })).toEqual([]);
    for (const [tid, text] of [
      [71, "local A"],
      [72, "local B"],
    ] as const) {
      const editorId = `task:${tid}` as const;
      expect(trace.dispatch({ type: "edit-text", editorId, text })).toEqual([
        expect.objectContaining({ type: "project-draft", editorId, tid }),
        expect.objectContaining({ type: "ensure-draft-save", editorId, tid }),
      ]);
    }
    const { formVersion } = getEditor(trace.state, "task:71");
    expect(
      trace.dispatch({
        type: "save-timer-due",
        editorId: "task:71",
        tid: 71,
        formVersion,
      }),
    ).toEqual([
      expect.objectContaining({
        type: "write-field",
        trigger: "controlled_edit",
        tid: 71,
        field: "text",
        value: "local A",
      }),
    ]);
    expect(trace.dispatch({ type: "clear", editorId: "task:71" })).toEqual([
      { type: "delete-task", editorId: "task:71", tid: 71 },
    ]);
    expect(() =>
      trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 72 }),
    ).toThrow();
    trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 71 });
    expect(trace.state.editors["task:71"]).toBeUndefined();
    expect(getEditor(trace.state, "task:72").desired).toMatchObject({
      text: "local B",
    });
    expect(getEditor(trace.state, a).desired).toMatchObject({ text: "" });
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
          snapshot: { ...snapshot(71, "A"), ...overrides },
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
      text: "discard before create",
    });
    expect(
      trace.dispatch({ type: "clear", editorId: a, successor: b }),
    ).toEqual([
      { type: "cancel-create-schedule", editorId: a, correlationId: uuidA },
    ]);
    expect(trace.state.editors[a]).toBeUndefined();
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    expect(getEditor(trace.state, b).desired).toMatchObject({
      text: "",
      ...entryDefaults,
    });
    expect(trace.dispatch({ type: "clear", editorId: b })).toEqual([]);
  });

  it("creates a draft task for an image-only composition", () => {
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
        content: null,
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
      snapshot: { ...snapshot(71, "erase me"), attachmentCount: 1 },
    });
    const effects = trace.dispatch({ type: "edit-text", editorId, text: "" });
    expect(effects).not.toContainEqual(
      expect.objectContaining({ type: "delete-task" }),
    );
    expect(getEditor(trace.state, editorId)).toMatchObject({
      remote: { kind: "present", tid: 71 },
      desired: { kind: "editing", text: "" },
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
      snapshot: { ...snapshot(71, ""), attachmentCount: 1 },
    });
    expect(
      trace.dispatch({
        type: "remove-attachment",
        editorId,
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
          snapshot: { ...snapshot(71, ""), attachmentCount: 1 },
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
    ["", 1],
    ["keep text", 0],
  ] as const)(
    "keeps a pending editor with text %j and %d remaining attachments",
    (text, attachmentCount) => {
      const trace = editorTrace();
      const editorId = "task:71";
      trace.dispatch(metadata);
      trace.dispatch({
        type: "open-persisted",
        editorId,
        project,
        snapshot: { ...snapshot(71, text), attachmentCount: 2 },
      });
      expect(
        trace.dispatch({
          type: "remove-attachment",
          editorId,
          attachmentCount,
        }),
      ).toEqual([]);
      expect(getEditor(trace.state, editorId)).toMatchObject({
        desired: { kind: "editing", text },
        attachmentCount,
      });
    },
  );

  it("rejects removing an attachment while submitting", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch(metadata);
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: { ...snapshot(71, "send this"), attachmentCount: 1 },
    });
    trace.dispatch({
      type: "submit",
      editorId,
      images: [],
      messageCorrelationId: "send",
    });
    expect(() =>
      trace.dispatch({
        type: "remove-attachment",
        editorId,
        attachmentCount: 0,
      }),
    ).toThrow("Only an editing draft can remove attachments");
  });

  it("rejects atomic create with a draft image reference", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, text: "send this" });
    expect(() =>
      trace.dispatch({
        type: "submit",
        editorId: a,
        images: [
          { id: "image-one", name: "image.png", media_type: "image/png" },
        ],
        messageCorrelationId: "first-message",
      }),
    ).toThrow(/imag/i);
  });

  it("flushes only the pending save of the same editor after a catalog drop", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: snapshot(71, "server"),
    });
    const idle = trace.state;
    expect(
      trace.dispatch({
        type: "flush",
        editorId,
        trigger: "controlled_pagehide",
      }),
    ).toEqual([]);
    expect(trace.state).toBe(idle);
    trace.dispatch({ type: "edit-text", editorId, text: "local edit" });
    const edited = getEditor(trace.state, editorId);
    expect(
      trace.dispatch({
        ...metadata,
        metadata: { catalog: [], defaults: null },
      }),
    ).toEqual([]);
    expect(getEditor(trace.state, editorId)).toBe(edited);
    expect(editorSubmittable(trace.state, editorId)).toBe(false);
    expect(
      trace.dispatch({
        type: "flush",
        editorId,
        trigger: "controlled_pagehide",
      }),
    ).toEqual([
      {
        type: "cancel-draft-save",
        editorId,
        tid: 71,
        formVersion: edited.formVersion,
      },
      {
        type: "write-field",
        trigger: "controlled_pagehide",
        editorId,
        tid: 71,
        field: "text",
        value: "local edit",
        id: expect.stringMatching(/^draft-write:/) as unknown,
      },
    ]);
    expect(tombstonedTids(trace.state)).toEqual([]);
  });

  it("keeps a promoted composition when a snapshot names an unlisted entry point", () => {
    const trace = editorTrace();
    trace.dispatch({ ...metadata, metadata: { catalog: ["entry"], defaults } });
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, text: "original" });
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
    trace.dispatch({ type: "edit-text", editorId: a, text: "new edit" });
    const { formVersion } = getEditor(trace.state, a);
    expect(
      trace.dispatch({
        type: "task-observed",
        editorId: a,
        observation: { tid: 71, entryPoint: "unavailable", text: "original" },
      }),
    ).toEqual([
      expect.objectContaining({ type: "project-draft", editorId: a, tid: 71 }),
      expect.objectContaining({
        type: "ensure-draft-save",
        editorId: a,
        tid: 71,
        formVersion: formVersion + 1,
      }),
    ]);
    expect(getEditor(trace.state, a).desired).toMatchObject({
      text: "new edit",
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

  it("cancels the exact pending save when the persisted editor is cleared", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: snapshot(71, "A"),
    });
    trace.dispatch({ type: "edit-text", editorId, text: "unsaved A" });
    const { formVersion } = getEditor(trace.state, editorId);
    expect(trace.dispatch({ type: "clear", editorId })).toEqual([
      { type: "cancel-draft-save", editorId, tid: 71, formVersion },
      { type: "delete-task", editorId, tid: 71 },
    ]);
    expect(
      trace.dispatch({
        type: "save-timer-due",
        editorId,
        tid: 71,
        formVersion,
      }),
    ).toEqual([]);
  });

  it("merges pristine peer fields while retaining divergent local text", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: snapshot(71, "A"),
    });
    trace.dispatch({ type: "edit-text", editorId, text: "local A" });
    trace.dispatch({
      type: "task-observed",
      editorId,
      observation: {
        tid: 71,
        text: "peer B",
        entryPoint: "peer entry",
        agent: "peer agent",
      },
    });
    expect({
      ...getEditor(trace.state, editorId).desired,
      ...selectionView(trace.state, getEditor(trace.state, editorId)),
    }).toMatchObject({
      text: "local A",
      entryPoint: "peer entry",
      agent: "peer agent",
    });
    trace.dispatch({
      type: "task-observed",
      editorId,
      observation: {
        tid: 71,
        text: "peer C",
      },
    });
    expect({
      ...getEditor(trace.state, editorId).desired,
      ...selectionView(trace.state, getEditor(trace.state, editorId)),
    }).toMatchObject({
      text: "local A",
      entryPoint: "peer entry",
      agent: "peer agent",
    });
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
      snapshot: snapshot(71, "A"),
    });
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:72",
      project: otherProject,
      snapshot: snapshot(72, "B"),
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

  it("drops an externally deleted editor and leaves its sibling's save intact", () => {
    const trace = editorTrace();
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:71",
      project,
      snapshot: snapshot(71, "A"),
    });
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:72",
      project,
      snapshot: snapshot(72, "B"),
    });
    trace.dispatch({
      type: "edit-text",
      editorId: "task:71",
      text: "unsaved A",
    });
    trace.dispatch({
      type: "edit-text",
      editorId: "task:72",
      text: "unsaved B",
    });
    const { formVersion } = getEditor(trace.state, "task:71");
    expect(
      trace.dispatch({ type: "task-deleted", editorId: "task:71", tid: 71 }),
    ).toEqual([
      { type: "cancel-draft-save", editorId: "task:71", tid: 71, formVersion },
    ]);
    expect(trace.state.editors["task:71"]).toBeUndefined();
    const bVersion = getEditor(trace.state, "task:72").formVersion;
    expect(
      trace.dispatch({
        type: "save-timer-due",
        editorId: "task:72",
        tid: 72,
        formVersion: bVersion,
      }),
    ).toEqual([
      {
        type: "write-field",
        trigger: "controlled_edit",
        editorId: "task:72",
        tid: 72,
        field: "text",
        value: "unsaved B",
        id: expect.stringMatching(/^draft-write:/) as unknown,
      },
    ]);
  });

  it("rejects duplicate identities and acknowledgements for another editor", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, text: "A" });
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
        snapshot: snapshot(71, "A"),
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
        snapshot: snapshot(71, "A"),
      }),
    ).toThrow();
  });

  it("delivers an in-flight create submission once on the matching acknowledgement", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({
      type: "edit-text",
      editorId: a,
      text: "send after create",
    });
    trace.dispatch({
      type: "create-timer-due",
      editorId: a,
      correlationId: uuidA,
    });
    expect(
      trace.dispatch({
        type: "submit",
        editorId: a,
        images: [],
        messageCorrelationId: "first-message",
      }),
    ).toEqual([]);
    expect(getEditor(trace.state, a).desired).toMatchObject({
      kind: "editing",
      text: "send after create",
      ...entryDefaults,
      send: { images: [], messageCorrelationId: "first-message" },
    });
    const effects = trace.dispatch({
      type: "task-created",
      agent: "agent",
      editorId: a,
      correlationId: uuidA,
      tid: 71,
      successor: b,
    });
    expect(effects).toContainEqual(
      expect.objectContaining({
        type: "write-field",
        field: "text",
        value: "send after create",
      }),
    );
    expect(effects).toContainEqual(
      expect.objectContaining({
        type: "send-first-message",
        editorId: a,
        tid: 71,
        content: { text: "send after create", images: [] },
      }),
    );
    const frozen = getEditor(trace.state, a).desired;
    expect(frozen).toMatchObject({
      kind: "submitting",
      text: "send after create",
      attempt: {
        delivery: "send-when-present",
        messageCorrelationId: "first-message",
      },
    });
    for (const observation of [
      { status: "active" },
      { hasMessages: true },
      { isProcessing: true, text: "" },
    ] as const) {
      expect(
        trace.dispatch({
          type: "task-observed",
          editorId: a,
          observation: { tid: 71, ...observation },
        }),
      ).toEqual([]);
      expect(getEditor(trace.state, a).desired).toEqual(frozen);
    }
    expect(trace.state.newTaskByProject[projectKey]).toBe(b);
    trace.dispatch({ type: "submission-accepted", editorId: a, tid: 71 });
    expect(trace.state.editors[a]).toBeUndefined();
  });

  it.each(["atomic", "waiting-for-tid"] as const)(
    "returns a rejected %s submission to the same root without issuing a create",
    (delivery) => {
      const trace = editorTrace();
      trace.dispatch(metadata);
      trace.dispatch({ type: "attach-new-task", editorId: a, project });
      trace.dispatch({ type: "edit-text", editorId: a, text: "retry this" });
      if (delivery === "waiting-for-tid") {
        trace.dispatch({
          type: "create-timer-due",
          editorId: a,
          correlationId: uuidA,
        });
      }
      const submit = {
        type: "submit",
        editorId: a,
        images: [],
        messageCorrelationId: "first-message",
      } as const;
      trace.dispatch(submit);

      expect(
        trace.dispatch({ type: "submission-rejected", editorId: a }),
      ).toEqual([]);
      expect(trace.state.newTaskByProject[projectKey]).toBe(a);
      expect(getEditor(trace.state, a)).toMatchObject({
        remote: { kind: "absent" },
        desired: { kind: "editing", text: "retry this", ...entryDefaults },
      });
      expect(trace.dispatch(submit)).toEqual([
        expect.objectContaining({
          type: "create-task",
          correlationId: uuidA,
          content: { text: "retry this", images: [] },
        }),
      ]);
    },
  );

  it("does not clear or release a present submission and preserves its form for a new nonce after rejection", () => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch(metadata);
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: snapshot(71, "send this"),
    });
    const submit = {
      type: "submit",
      editorId,
      images: [],
      messageCorrelationId: "first-message",
    } as const;
    expect(
      trace.dispatch({ ...submit, messageCorrelationId: "first" }),
    ).toEqual([
      expect.objectContaining({
        type: "send-first-message",
        editorId,
        tid: 71,
      }),
    ]);
    trace.dispatch({ type: "submission-rejected", editorId, tid: 71 });
    expect(getEditor(trace.state, editorId)).toMatchObject({
      remote: { kind: "present", tid: 71, status: "pending" },
      desired: { kind: "editing", text: "send this", ...entryDefaults },
    });
    trace.dispatch({ ...submit, messageCorrelationId: "retry" });
    expect(getEditor(trace.state, editorId).desired).toMatchObject({
      attempt: {
        delivery: "send-when-present",
        messageCorrelationId: "retry",
      },
    });
  });

  it("drops open, creating, and tombstoned editors and the project pointer on reset", () => {
    const trace = editorTrace();
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:71",
      project,
      snapshot: snapshot(71, "A"),
    });
    trace.dispatch({ type: "clear", editorId: "task:71" });
    trace.dispatch({
      type: "open-persisted",
      editorId: "task:72",
      project,
      snapshot: snapshot(72, "B"),
    });
    trace.dispatch(metadata);
    trace.dispatch({ type: "attach-new-task", editorId: a, project });
    trace.dispatch({ type: "edit-text", editorId: a, text: "in flight" });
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
    expect(getEditor(trace.state, b).desired).toMatchObject({ text: "" });
  });
});

describe("draft reducer validation and full observations", () => {
  const id = "task:71";
  const open = {
    type: "open-persisted",
    editorId: id,
    project,
    snapshot: snapshot(71, "original"),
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

  it("advances the baseline across consecutive full snapshots even while a field diverges", () => {
    const trace = editorTrace();
    trace.dispatch(open);
    trace.dispatch({ type: "edit-text", editorId: id, text: "local" });
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: {
        tid: 71,
        text: "peer-1",
        entryPoint: "peer-entry-1",
        agent: "peer-agent-1",
      },
    });
    expect(getEditor(trace.state, id)).toMatchObject({
      observed: {
        text: "peer-1",
        entryPoint: "peer-entry-1",
        agent: "peer-agent-1",
      },
      desired: {
        text: "local",
        entryPoint: "peer-entry-1",
      },
    });
    trace.dispatch({ type: "edit-text", editorId: id, text: "peer-1" });
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: {
        tid: 71,
        text: "peer-2",
        entryPoint: "peer-entry-2",
        agent: "peer-agent-2",
      },
    });
    const expected = {
      text: "peer-2",
      entryPoint: "peer-entry-2",
      agent: "peer-agent-2",
    };
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { text: expected.text, entryPoint: expected.entryPoint },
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
        Object.create({ text: "inherited", agent: "inherited" }) as object,
        { tid: 71, entryPoint: "" },
      ),
    });
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { text: "original", entryPoint: "" },
      observed: { text: "original", agent: "agent", entryPoint: "" },
    });
    trace.dispatch({
      type: "task-observed",
      editorId: id,
      observation: { tid: 71, text: "", agent: "" },
    });
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { text: "", entryPoint: "" },
      observed: { text: "", agent: "", entryPoint: "" },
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
      trace.dispatch({ type: "edit-text", editorId: a, text: "prompt" });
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
    "text",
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
    trace.dispatch({ ...open, snapshot: snapshot(71, "") });
    expect(getEditor(trace.state, "task:71").desired).toMatchObject({
      kind: "editing",
      text: "",
    });
  });

  it("keeps a reopened image-only draft when the empty input is reported", () => {
    const trace = editorTrace();
    trace.dispatch({
      ...open,
      snapshot: { ...snapshot(71, ""), attachmentCount: 1 },
    });
    expect(
      trace.dispatch({
        type: "edit-text",
        editorId: open.editorId,
        text: "",
      }),
    ).toEqual([]);
    expect(getEditor(trace.state, open.editorId).remote).toMatchObject({
      kind: "present",
      tid: 71,
    });
  });

  it.each([
    "text",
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
      { type: "flush", editorId: a, trigger: "controlled_teardown" },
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
    trace.dispatch({ type: "edit-text", editorId: a, text: "prompt" });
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

  it("rejects empty, unresolved, and repeated submission, and form edits during submission", () => {
    const trace = editorTrace();
    trace.dispatch({
      ...metadata,
      metadata: { catalog: ["entry", "other"], defaults },
    });
    trace.dispatch(attach);
    const submit = {
      type: "submit",
      editorId: a,
      images: [],
      messageCorrelationId: "first-message",
    } as const;
    reject(trace, submit, "Cannot submit an empty draft");
    trace.dispatch({ type: "edit-text", editorId: a, text: "prompt" });
    trace.dispatch(submit);
    reject(trace, submit, "Only an editing draft can be submitted");
    reject(
      trace,
      { type: "edit-text", editorId: a, text: "other" },
      "Only an editing draft can change text",
    );
    reject(
      trace,
      { type: "clear", editorId: a },
      "A submitting draft cannot be cleared",
    );
    reject(
      trace,
      { type: "change-entry-point", editorId: a, entryPoint: "other" },
      "cannot change entry point",
    );
    reject(
      trace,
      { type: "change-agent", editorId: a, agent: "other" },
      "cannot change agent",
    );
  });

  it("ignores stale create and save callbacks with different identities", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch(attach);
    trace.dispatch({ type: "edit-text", editorId: a, text: "waiting" });
    const scheduled = trace.state;
    expect(
      trace.dispatch({
        type: "create-timer-due",
        editorId: a,
        correlationId: uuidB,
      }),
    ).toEqual([]);
    expect(trace.state).toBe(scheduled);

    trace.dispatch(open);
    const idle = trace.state;
    expect(
      trace.dispatch({
        type: "save-timer-due",
        editorId: id,
        tid: 71,
        formVersion: 0,
      }),
    ).toEqual([]);
    expect(trace.state).toBe(idle);
    trace.dispatch({ type: "edit-text", editorId: id, text: "unsaved" });
    const pending = trace.state;
    const { formVersion } = getEditor(pending, id);
    for (const invalid of [
      { tid: 72, formVersion },
      { tid: 71, formVersion: formVersion - 1 },
    ]) {
      expect(
        trace.dispatch({ type: "save-timer-due", editorId: id, ...invalid }),
      ).toEqual([]);
      expect(trace.state).toBe(pending);
    }
  });

  it("rejects an unexpected event type before touching state", () => {
    reject(
      editorTrace(),
      { type: "bogus" } as unknown as DraftEvent,
      "Unexpected value",
    );
  });

  it("fails fast for inconsistent internal submission and observation states", () => {
    const trace = editorTrace();
    trace.dispatch(metadata);
    trace.dispatch(attach);
    trace.dispatch({ type: "edit-text", editorId: a, text: "prompt" });
    trace.dispatch({
      type: "submit",
      editorId: a,
      images: [],
      messageCorrelationId: "first-message",
    });
    const current = getEditor(trace.state, a);
    if (current.desired.kind !== "submitting")
      throw new Error("Expected submitting editor");
    const corrupt = (editor: typeof current) =>
      editorTrace({
        ...trace.state,
        metadata: { ...trace.state.metadata, projects: new Map() },
        editors: { [a]: { ...editor, defaults: entryDefaults } },
      });
    const restoreDefaults = {
      type: "workspace-draft-defaults",
      projects: [{ project, ...defaults }],
    } as const;
    reject(
      corrupt({
        ...current,
        remote: { kind: "absent" },
        desired: {
          ...current.desired,
          attempt: {
            delivery: "send-when-present",
            messageCorrelationId: "first-message",
          },
        },
      }),
      restoreDefaults,
      "Submitting editor must have an in-flight or bound task",
    );
    reject(
      trace,
      { type: "submission-accepted", editorId: a, tid: 71 },
      "Acceptance does not match a bound submission",
    );
    reject(
      corrupt({
        ...current,
        remote: { kind: "present", tid: 71, status: "pending" },
      }),
      { type: "task-observed", editorId: a, observation: { tid: 72 } },
      "does not match",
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
    snapshot: snapshot(71, "server"),
  } as const;
  const edit = { type: "edit-text", editorId: id, text: "local edit" } as const;

  it.each([
    ["open", "catalog", "edit"],
    ["open", "edit", "catalog"],
    ["catalog", "open", "edit"],
    ["catalog", "edit", "open"],
    ["edit", "open", "catalog"],
    ["edit", "catalog", "open"],
  ] as const)("keeps the saved agent after %s, %s, %s", (...order) => {
    const trace = editorTrace();
    const events = { open, catalog: known, edit };
    const effects: DraftEffect[] = [];
    let editBeforeOpen = false;
    for (const name of order) {
      if (name === "edit" && !trace.state.editors[id]) {
        expect(() => trace.dispatch(edit)).toThrow("Unknown draft editor");
        editBeforeOpen = true;
        continue;
      }
      effects.push(...trace.dispatch(events[name]));
      if (name === "open" && editBeforeOpen)
        effects.push(...trace.dispatch(edit));
    }
    expect(getEditor(trace.state, id)).toMatchObject({
      desired: { text: "local edit", ...entryDefaults },
      observed: {
        text: "server",
        entryPoint: defaults.entryPoint,
        agent: "agent",
      },
      defaults: { entryPoint: defaults.entryPoint },
    });
    expect(editorMetadataReady(trace.state, id)).toBe(true);
    // Catalog arrival must not schedule an agent write.
    expect(effects.filter(({ type }) => type !== "project-draft")).toEqual([
      expect.objectContaining({
        type: "ensure-draft-save",
        editorId: id,
        tid: 71,
      }),
    ]);
  });

  it.each(["untouched", "pending", "saved"] as const)(
    "keeps the %s editor across a catalog drop on either side of a stale snapshot",
    (variant) => {
      for (const observeFirst of [true, false]) {
        const trace = editorTrace();
        trace.dispatch(known);
        trace.dispatch(open);
        if (variant !== "untouched") trace.dispatch(edit);
        if (variant === "saved") {
          const { formVersion } = getEditor(trace.state, id);
          trace.dispatch({
            type: "save-timer-due",
            editorId: id,
            tid: 71,
            formVersion,
          });
        }
        const initial = getEditor(trace.state, id);
        const stale = {
          type: "task-observed",
          editorId: id,
          observation: { tid: 71, text: "server" },
        } as const;
        if (observeFirst) trace.dispatch(stale);
        expect(trace.dispatch(rejected)).toEqual([]);
        if (!observeFirst) trace.dispatch(stale);
        expect(getEditor(trace.state, id)).toEqual(initial);
        expect(editorSubmittable(trace.state, id)).toBe(false);
      }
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
  )(
    "keeps ownership, baseline and the pending save across $order",
    ({ order }) => {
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
            trace.dispatch(edit);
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
                observation: { tid: 71, text: "server" },
              });
            break;
        }
        if (trace.state.editors[id]) {
          expect(getEditor(trace.state, id)).toMatchObject({
            desired: { text: "local edit", entryPoint: "entry" },
            observed: { text: "server", entryPoint: "entry" },
            saveSchedule: { tid: 71, formVersion: 1 },
          });
          expect(editorSubmittable(trace.state, id)).toBe(listsEntry);
        }
      }
    },
  );

  it("resolves a detached composition independently of the current project's editor", () => {
    const trace = editorTrace();
    trace.dispatch(attach);
    trace.dispatch({ ...edit, editorId: a });
    trace.dispatch({
      ...attach,
      editorId: b,
      project: { ...project, projectPath: "/other" },
    });
    trace.dispatch({ ...edit, editorId: b });
    expect(trace.dispatch(known)).toEqual([
      expect.objectContaining({
        type: "schedule-create",
        editorId: a,
        correlationId: uuidA,
      }),
    ]);
    expect(getEditor(trace.state, a).desired).toMatchObject({
      text: "local edit",
      ...entryDefaults,
    });
    expect(getEditor(trace.state, b).defaults).toEqual({ entryPoint: null });
  });

  it("resolves a successor minted before metadata and keeps predecessor defaults thereafter", () => {
    const trace = editorTrace();
    trace.dispatch(attach);
    trace.dispatch({ ...edit, editorId: a });
    trace.dispatch({ type: "clear", editorId: a, successor: b });
    expect(getEditor(trace.state, b).defaults).toEqual({ entryPoint: null });
    expect(trace.dispatch(known)).toEqual([]);
    expect(getEditor(trace.state, b).defaults).toEqual(entryDefaults);
    trace.dispatch({ type: "change-agent", editorId: b, agent: "selected" });
    trace.dispatch({ ...edit, editorId: b });
    trace.dispatch({ type: "clear", editorId: b, successor: c });
    expect(getEditor(trace.state, c).desired).toMatchObject({
      text: "",
      entryPoint: "entry",
    });
  });

  it("updates the existing save when an observation merges an unlisted entry point and text", () => {
    const trace = editorTrace();
    trace.dispatch(known);
    trace.dispatch(open);
    trace.dispatch(edit);
    trace.dispatch({ ...edit, text: "server" });
    const { formVersion } = getEditor(trace.state, id);
    expect(
      trace.dispatch({
        type: "task-observed",
        editorId: id,
        observation: {
          tid: 71,
          entryPoint: "unavailable",
          text: "merged server",
        },
      }),
    ).toEqual([
      expect.objectContaining({ type: "project-draft", editorId: id, tid: 71 }),
      expect.objectContaining({
        type: "ensure-draft-save",
        editorId: id,
        tid: 71,
        formVersion: formVersion + 1,
      }),
    ]);
    expect(getEditor(trace.state, id).desired).toMatchObject({
      text: "merged server",
      entryPoint: "unavailable",
    });
    expect(editorSubmittable(trace.state, id)).toBe(false);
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
      expect(() =>
        trace.dispatch({
          type: "submit",
          editorId: id,
          images: [],
          messageCorrelationId: "first-message",
        }),
      ).toThrow("Draft metadata does not allow submission");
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

  it("leaves server text authoritative when another client activates a pending-edit task", () => {
    const trace = editorTrace();
    trace.dispatch(open);
    trace.dispatch(edit);
    const { formVersion } = getEditor(trace.state, id);
    expect(
      trace.dispatch({
        type: "task-observed",
        editorId: id,
        observation: { tid: 71, isProcessing: true },
      }),
    ).toEqual([
      { type: "cancel-draft-save", editorId: id, tid: 71, formVersion },
    ]);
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
    snapshot: snapshot(71, "A"),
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

it("adopts a post-result peer write and ignores a pre-result peer write", () => {
  const trace = editorTrace();
  const editorId = "task:71";
  trace.dispatch({
    type: "open-persisted",
    editorId,
    project,
    snapshot: snapshot(71, "A"),
  });
  trace.dispatch({ type: "edit-text", editorId, text: "mine" });
  const effects = trace.dispatch({
    type: "flush",
    editorId,
    trigger: "controlled_pagehide",
  });
  const write = effects.find(
    (effect) =>
      effect.type === "write-field" || effect.type === "write-selection",
  )!;
  trace.dispatch({
    type: "task-observed",
    editorId,
    observation: { tid: 71, text: "earlier peer write" },
  });
  expect(getEditor(trace.state, editorId).desired).toMatchObject({
    text: "mine",
  });
  trace.dispatch({ type: "write-result", editorId, id: write.id });
  trace.dispatch({
    type: "task-observed",
    editorId,
    observation: { tid: 71, text: "later peer write" },
  });
  expect(getEditor(trace.state, editorId).desired).toMatchObject({
    text: "later peer write",
  });
});

it("writes a local revert after declining a newer peer value", () => {
  const trace = editorTrace();
  const editorId = "task:71";
  trace.dispatch({
    type: "open-persisted",
    editorId,
    project,
    snapshot: snapshot(71, "A"),
  });
  trace.dispatch({ type: "edit-text", editorId, text: "local" });
  trace.dispatch({
    type: "task-observed",
    editorId,
    observation: { tid: 71, text: "peer B" },
  });
  trace.dispatch({ type: "edit-text", editorId, text: "A" });
  expect(
    trace.dispatch({ type: "flush", editorId, trigger: "controlled_pagehide" }),
  ).toContainEqual(
    expect.objectContaining({ type: "write-field", value: "A" }),
  );
  expect(getEditor(trace.state, editorId)).toMatchObject({
    desired: { text: "A" },
    observed: { text: "peer B" },
    sync: {
      text: { base: "A", pending: [expect.stringMatching(/^draft-write:/)] },
    },
  });
});

it.each([false, true])(
  "settles a text refusal according to deletion state=%s",
  (deleting) => {
    const trace = editorTrace();
    const editorId = "task:71";
    trace.dispatch({
      type: "open-persisted",
      editorId,
      project,
      snapshot: snapshot(71, "before"),
    });
    trace.dispatch({ type: "edit-text", editorId, text: "after" });
    const write = trace
      .dispatch({ type: "flush", editorId, trigger: "controlled_pagehide" })
      .find((effect) => effect.type === "write-field");
    if (!write) throw new Error("Expected a text write");
    const refused = {
      type: "write-result",
      editorId,
      id: write.id,
      error: "Task does not exist",
    } as const;
    if (deleting) {
      trace.dispatch({ type: "clear", editorId });
      expect(trace.dispatch(refused)).toEqual([]);
      expect(getEditor(trace.state, editorId).sync.text.pending).toEqual([]);
    } else {
      expect(trace.dispatch(refused)).toEqual([
        {
          type: "show-error",
          editorId,
          tid: 71,
          message: refused.error,
        },
      ]);
      expect(getEditor(trace.state, editorId)).toMatchObject({
        desired: { text: "after" },
        sync: { text: { base: "before", pending: [] } },
      });
    }
  },
);

it("treats a peer return to the old text as a change after our private receipt", () => {
  const trace = editorTrace();
  const editorId = "task:71";
  trace.dispatch({
    type: "open-persisted",
    editorId,
    project,
    snapshot: snapshot(71, "Before"),
  });
  trace.dispatch({ type: "edit-text", editorId, text: "Local" });
  const write = trace
    .dispatch({ type: "flush", editorId, trigger: "controlled_pagehide" })
    .find((effect) => effect.type === "write-field");
  if (!write) throw new Error("Expected a controlled text write");
  trace.dispatch({ type: "write-result", editorId, id: write.id });
  expect(getEditor(trace.state, editorId).observed.text).toBe("Local");
  trace.dispatch({
    type: "task-observed",
    editorId,
    observation: { tid: 71, text: "Before" },
  });
  expect(getEditor(trace.state, editorId).desired).toMatchObject({
    text: "Before",
  });
});

describe("per-task settings", () => {
  const tid = 71;
  const id = "task:71";
  const text = "A task";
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
    "sends an existing draft after reload with $allowed_agents",
    ({ allowed_agents }) => {
      const draft = settingsTrace(id, { agent: "codex" });
      const [write] = writes(draft.title(preset));
      expect(draft.submit()).toEqual([]);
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
      expect(draft.result(write!.id)).toContainEqual(
        expect.objectContaining({ type: "send-first-message", tid }),
      );
    },
  );

  it.each(["timed", "immediate"] as const)(
    "sends explicit choices on %s creation",
    (path) => {
      const draft = settingsTrace(a);
      draft.dispatch({ type: "change-agent", editorId: a, agent: "codex" });
      draft.dispatch({ type: "edit-text", editorId: a, text });
      const effects =
        path === "immediate"
          ? draft.submit()
          : draft.dispatch({
              type: "create-timer-due",
              editorId: a,
              correlationId: uuidA,
            });
      expect(effects).toContainEqual(
        expect.objectContaining({ type: "create-task", agent: "codex" }),
      );
    },
  );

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
        snapshot: { ...snapshot(tid, text), ...persisted },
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
    const submit = () =>
      dispatch({
        type: "submit",
        editorId,
        images: [],
        messageCorrelationId: "message",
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
    const reject = (tid?: number) =>
      dispatch({
        type: "submission-rejected",
        editorId,
        tid,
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
      submit,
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

  it.each(["title", "picker", "background create"] as const)(
    "freezes the clicked composer payload while waiting for %s",
    (wait) => {
      const draft = settingsTrace(wait === "background create" ? a : id);
      const editorId = wait === "background create" ? a : id;
      if (wait === "background create") {
        draft.title(preset);
        draft.dispatch({ type: "edit-text", editorId, text });
      }
      const staged =
        wait === "picker"
          ? selectAgent(draft, id, "alternate")
          : wait === "title"
            ? draft.title(preset)
            : [];
      const images =
        wait === "background create"
          ? []
          : [{ id: "photo", name: "photo.png", media_type: "image/png" }];
      expect(
        draft.dispatch({
          type: "submit",
          editorId,
          images,
          messageCorrelationId: "captured-message",
        }),
      ).toEqual([]);
      let [write] = writes(staged);
      if (wait === "background create") {
        const [textWrite, titleWrite] = writes(draft.created());
        draft.result(textWrite!.id);
        write = titleWrite;
      }
      if (wait === "picker") draft.observe({ agent: "alternate" });
      else draft.observe({ title: preset });
      const peer = "Peer text typed after Send";
      expect(draft.observe({ text: peer })).not.toContainEqual(
        expect.objectContaining({ type: "send-first-message" }),
      );
      expect(draft.editor().observed.text).toBe(peer);
      expect(draft.result(write!.id)).toContainEqual(
        expect.objectContaining({
          type: "send-first-message",
          messageCorrelationId: "captured-message",
          content: { text, images },
        }),
      );
      draft.observe({ text: "Another peer edit" });
      expect(draft.form()).toMatchObject({ kind: "submitting", text });
      expect(draft.editor().observed.text).toBe("Another peer edit");
    },
  );

  it.each(["title", "overrides", "picker"] as const)(
    "retains and resends the clicked text after a delayed %s refusal",
    (field) => {
      const draft = settingsTrace();
      const [write] = writes(
        field === "title"
          ? draft.title("Refused title")
          : field === "overrides"
            ? draft.overrides(model)
            : selectAgent(draft, id, "alternate"),
      );
      expect(draft.submit()).toEqual([]);
      const peer = "Peer text during the wait";
      draft.observe({ text: peer });
      expect(draft.form()).toMatchObject({ kind: "editing", text });
      expect(draft.editor().observed.text).toBe(peer);

      const refused = draft.result(write!.id, "Settings refused");
      expect(refused).not.toContainEqual(
        expect.objectContaining({ type: "send-first-message" }),
      );
      expect(refused).toContainEqual(
        expect.objectContaining({ type: "ensure-draft-save" }),
      );
      expect(draft.form()).toMatchObject({ kind: "editing", text });
      expect(draft.form()).not.toHaveProperty("send", expect.anything());

      const [fix] = writes(
        field === "title"
          ? draft.title(preset)
          : field === "overrides"
            ? draft.overrides({})
            : [],
      );
      const retry = draft.submit();
      expect(writes(retry)).toContainEqual(
        expect.objectContaining({ field: "text", value: text }),
      );
      if (fix) draft.observe({ title: preset });
      expect(fix ? draft.result(fix.id) : retry).toContainEqual(
        expect.objectContaining({
          type: "send-first-message",
          content: { text, images: [] },
        }),
      );
    },
  );

  it("keeps the clicked text when a background create is refused and retried", () => {
    const draft = settingsTrace(a);
    draft.title(preset);
    draft.dispatch({ type: "edit-text", editorId: a, text });
    expect(draft.submit()).toEqual([]);
    expect(draft.reject()).toEqual([]);
    expect(draft.form()).toMatchObject({ kind: "editing", text });
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    const [textWrite, titleWrite] = writes(draft.created());
    expect(textWrite).toMatchObject({ field: "text", value: text });
    draft.result(textWrite!.id);
    draft.observe({ text: "Peer text after retry", title: preset });
    expect(draft.result(titleWrite!.id)).toContainEqual(
      expect.objectContaining({
        type: "send-first-message",
        content: { text, images: [] },
      }),
    );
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
    expect(trace.dispatch({ type: "edit-text", editorId: a, text })).toEqual(
      [],
    );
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
          default_agent: "copilot",
          allowed_agents: ["copilot", "alternate"],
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
    expect(() => draft.submit()).toThrow(
      "Draft metadata does not allow submission",
    );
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
      if (field !== "entryPoint") expect(draft.submit()).toEqual([]);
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
      expect(rejected).not.toContainEqual(
        expect.objectContaining({ type: "send-first-message" }),
      );
      expect(draft.form()).toMatchObject({
        entryPoint: "entry",
        agent: "agent",
        overrides: field === "overrides" ? effort : {},
      });
      expect(draft.editor().desired).not.toHaveProperty(
        "send",
        expect.anything(),
      );
      expect(editorSettingsView(draft.editor()).errors).toContainEqual({
        message: "Selection refused",
        field: controlField,
      });
      if (field === "overrides") expect(draft.submit()).toEqual([]);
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
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
  });

  it("does not restore the implicit agent from a rejected first Send", () => {
    const draft = settingsTrace(a);
    draft.dispatch({ type: "edit-text", editorId: a, text });
    expect(draft.submit()).toContainEqual(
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
    draft.created("alternate");
    expect(writes(draft.reject(tid))).toEqual([]);
    expect(draft.form()).toMatchObject({ kind: "editing", agent: "alternate" });
  });

  it("creates without settings, then writes the preset before dispatch", () => {
    const draft = settingsTrace(a);
    expect(draft.title(preset)).toEqual([
      {
        type: "create-task",
        editorId: a,
        correlationId: uuidA,
        entryPoint: defaults.entryPoint,
        content: null,
      },
    ]);
    draft.dispatch({ type: "edit-text", editorId: a, text });
    expect(draft.submit()).toEqual([]);
    const fieldWrites = writes(draft.created()).filter(
      (effect) => effect.type === "write-field",
    );
    expect(fieldWrites.map(({ field, value }) => [field, value])).toEqual([
      ["text", text],
      ["title", preset],
    ]);
    expect(draft.form().kind).toBe("editing");
    expect(draft.result(fieldWrites[1]!.id)).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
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
    expect(draft.submit()).toEqual([]);
    const [reset] = writes(draft.overrides({}));
    expect(reset).toMatchObject({ overrides: {} });
    draft.observe({ overrides: {} });
    draft.result(reset!.id);
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Title refused", field: "title" },
    ]);
    expect(draft.submit()).toEqual([]);
  });

  it("keeps an override rejection when another field changes in a peer snapshot", () => {
    const draft = settingsTrace();
    draft.result(writes(draft.overrides(model))[0]!.id, "Override refused");

    draft.observe({ agent: "codex", overrides: {} });
    expect(draft.form()).toMatchObject({ overrides: model });
    expect(editorSettingsView(draft.editor()).errors).toEqual([
      { message: "Override refused" },
    ]);
    expect(draft.submit()).toEqual([]);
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
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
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
    expect(draft.submit()).toEqual([]);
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
      expect(draft.submit()).toEqual([]);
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
    "restores saved overrides after a refused %s picker and leaves no Send queued",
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
      if (field === "agent") {
        expect(draft.submit()).toEqual([]);
        expect(draft.editor().desired).toHaveProperty("send.text", text);
      }

      const refused = draft.result(picker!.id, "Picker refused");

      expect(draft.form()).toMatchObject({
        entryPoint: "entry",
        agent: "agent",
        overrides: template,
      });
      expect(writes(refused)).toEqual([]);
      expect(refused).not.toContainEqual(
        expect.objectContaining({ type: "send-first-message" }),
      );
      expect(draft.editor().desired).not.toHaveProperty(
        "send",
        expect.anything(),
      );
    },
  );

  it("adopts a changed peer override and clears the prior rejection", () => {
    const draft = settingsTrace();
    draft.result(writes(draft.overrides(model))[0]!.id, "Override refused");

    draft.observe({ overrides: template });
    expect(draft.form()).toMatchObject({ overrides: template });
    expect(editorSettingsView(draft.editor()).errors).toEqual([]);
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
  });

  it("settles a recovered title rejection globally and lets a correction dispatch", () => {
    const draft = settingsTrace();
    draft.submit();
    draft.reject(tid);
    expect(
      draft.result(writes(draft.title("bad title"))[0]!.id, "Title refused"),
    ).toContainEqual(
      expect.objectContaining({ type: "show-error", message: "Title refused" }),
    );
    const correction = writes(draft.title(preset))[0]!;
    expect(draft.submit()).toEqual([]);
    draft.observe({ title: preset });
    expect(draft.result(correction.id)).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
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

  it("ignores a superseded title refusal and accepts a peer entry point while Send waits", () => {
    const draft = settingsTrace();
    const older = writes(draft.title("old title"))[0]!;
    const newer = writes(draft.title(preset))[0]!;
    draft.submit();
    draft.observe({ entryPoint: "other", overrides: model });
    expect(draft.result(older.id, "refused")).toEqual([]);
    const ready = draft.result(newer.id);
    expect(writes(ready)).toEqual([]);
    expect(ready).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
    expect(draft.form()).toMatchObject({
      entryPoint: "other",
      overrides: model,
    });
  });

  function queuedPoolSelection() {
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
    const [pick] = writes(selectAgent(draft, id, "pool"));
    expect(pick).toMatchObject({ type: "write-selection", agent: "pool" });
    expect(draft.form()).toMatchObject({ kind: "editing", agent: "pool" });
    expect(draft.submit()).toEqual([]);
    return { draft, writeId: pick!.id };
  }

  const poolMemberTimings = ["before", "after"] as const;

  it.each([
    ...poolMemberTimings.map((timing) => ({ timing, poolSnapshot: true })),
    { timing: "before", poolSnapshot: false },
  ])(
    "releases Send once on pool success with a member snapshot $timing the receipt (pool snapshot: $poolSnapshot)",
    ({ timing, poolSnapshot }) => {
      const { draft, writeId } = queuedPoolSelection();
      const observeMember = () => draft.observe({ agent: "good-member" });

      if (poolSnapshot) {
        const committed = draft.observe({ agent: "pool" });
        expect(writes(committed)).toEqual([]);
        expect(committed).not.toContainEqual(
          expect.objectContaining({ type: "send-first-message" }),
        );
      }
      if (timing === "before") {
        const observed = observeMember();
        expect(writes(observed)).toEqual([]);
        expect(observed).not.toContainEqual(
          expect.objectContaining({ type: "send-first-message" }),
        );
        expect(draft.form()).toMatchObject({
          kind: "editing",
          agent: poolSnapshot ? "good-member" : "pool",
        });
      }

      const receipt = draft.result(writeId);
      expect(writes(receipt)).toEqual([]);
      expect(
        receipt.filter(({ type }) => type === "send-first-message"),
      ).toEqual([
        expect.objectContaining({
          tid,
          content: { text, images: [] },
        }),
      ]);
      expect(draft.form()).toMatchObject({
        kind: "submitting",
        agent: timing === "before" ? "good-member" : "pool",
      });
      if (timing === "after") {
        const observed = observeMember();
        expect(writes(observed)).toEqual([]);
        expect(observed).not.toContainEqual(
          expect.objectContaining({ type: "send-first-message" }),
        );
      }
      expect(draft.form()).toMatchObject({
        kind: "submitting",
        agent: "good-member",
      });
      expect(editorSettingsView(draft.editor()).errors).toEqual([]);
    },
  );

  it("releases Send once when the observed pool member is removed from the catalog before success", () => {
    const { draft, writeId } = queuedPoolSelection();
    const observed = draft.observe({ agent: "good-member" });
    const refreshed = draft.dispatch({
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
    const receipt = draft.result(writeId);
    const laterObservation = draft.observe({ agent: "good-member" });

    expect(
      [...observed, ...refreshed, ...laterObservation].filter(
        ({ type }) => type === "send-first-message",
      ),
    ).toEqual([]);
    expect(receipt.filter(({ type }) => type === "send-first-message")).toEqual(
      [expect.objectContaining({ tid, content: { text, images: [] } })],
    );
    expect(draft.form()).toMatchObject({
      kind: "submitting",
      agent: "good-member",
    });
  });

  it.each(poolMemberTimings)(
    "cancels Send on pool rejection with a member snapshot %s the receipt",
    (timing) => {
      const { draft, writeId } = queuedPoolSelection();
      const observeMember = () => {
        const observed = draft.observe({ agent: "good-member" });
        expect(writes(observed)).toEqual([]);
        expect(observed).not.toContainEqual(
          expect.objectContaining({ type: "send-first-message" }),
        );
        expect(draft.form()).toMatchObject({
          kind: "editing",
          agent: timing === "before" ? "pool" : "good-member",
          text,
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
      expect(receipt).not.toContainEqual(
        expect.objectContaining({ type: "send-first-message" }),
      );
      expect(draft.form()).toMatchObject({
        kind: "editing",
        agent: timing === "before" ? "good-member" : "agent",
        text,
      });
      expect(draft.form()).not.toHaveProperty("send", expect.anything());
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
    draft.dispatch({ type: "edit-text", editorId: a, text });
    expect(draft.submit()).toContainEqual({
      type: "create-task",
      editorId: a,
      correlationId: uuidA,
      entryPoint: "other",
      content: null,
    });
    expect(writes(draft.created())).toEqual([
      expect.objectContaining({ field: "text", value: text }),
      expect.objectContaining({ type: "write-selection", overrides: template }),
    ]);
  });

  it("creates and hydrates a draft with only a raw U+FEFF title", () => {
    const title = "\ufeff";
    const fresh = settingsTrace(a);
    expect(fresh.title(title)).toContainEqual(
      expect.objectContaining({ type: "create-task", content: null }),
    );
    expect(writes(fresh.created())).toEqual([
      expect.objectContaining({ field: "title", value: title }),
    ]);
    expect(settingsTrace(id, { text: "", title }).form()).toMatchObject({
      kind: "editing",
      title,
      text: "",
    });
  });

  it("publishes a fresh rejection signal when a retry repeats the create error", () => {
    const draft = settingsTrace(a);
    draft.dispatch({ type: "edit-text", editorId: a, text });
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    draft.reject();
    const first = editorSettingsView(draft.editor());
    expect(first.errors).toEqual([{ message: "rejected" }]);
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "create-task" }),
    );
    draft.reject();
    const second = editorSettingsView(draft.editor());
    expect(second.errors).toEqual(first.errors);
    expect(second.settingsErrorVersion).toBe(first.settingsErrorVersion + 1);
  });

  it("preserves an undispatched Send when a peer starts the task", () => {
    const draft = settingsTrace();
    draft.title(preset);
    expect(draft.submit()).toEqual([]);
    expect(draft.observe({ hasMessages: true })).toEqual([
      { type: "restore-started-draft", editorId: id, tid, text },
      expect.objectContaining({
        type: "show-error",
        tid,
        message:
          "The task was started from another tab. This message was not sent.",
      }),
    ]);
    expect(draft.trace.state.editors[id]).toBeUndefined();
  });

  it.each(["title", "overrides"] as const)(
    "writes the last %s reset while keeping a remote draft bound",
    (field) => {
      const draft = settingsTrace(id, {
        text: "",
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

  it("records a passive drop to zero while recovered without clearing", () => {
    const draft = settingsTrace(id);
    draft.submit();
    draft.observe({ status: "failed" });
    draft.reject(tid);
    draft.dispatch({ type: "set-attachment-count", editorId: id, count: 1 });
    draft.dispatch({ type: "edit-text", editorId: id, text: "" });
    expect(
      draft.dispatch({ type: "set-attachment-count", editorId: id, count: 0 }),
    ).toEqual([]);
    expect(draft.editor().desired).toMatchObject({
      kind: "editing",
      recovered: true,
    });
  });

  it("clears a recovered started draft after the last image is removed", () => {
    const draft = settingsTrace(id);
    draft.submit();
    draft.observe({ status: "failed" });
    draft.reject(tid);
    draft.dispatch({ type: "set-attachment-count", editorId: id, count: 1 });
    draft.dispatch({ type: "edit-text", editorId: id, text: "" });
    expect(
      draft.dispatch({
        type: "remove-attachment",
        editorId: id,
        attachmentCount: 0,
      }),
    ).toContainEqual({ type: "clear-task-draft", editorId: id, tid });
  });

  it.each(["title", "overrides"] as const)(
    "settles the last %s reset in a recovered failed draft",
    (field) => {
      const draft = settingsTrace(
        id,
        field === "title" ? { title: preset } : { overrides: model },
      );
      draft.submit();
      draft.observe({ status: "failed" });
      draft.reject(tid);
      draft.dispatch({ type: "edit-text", editorId: id, text: "" });
      const effects = field === "title" ? draft.title("") : draft.overrides({});
      const [write] = writes(effects);
      expect(write).toMatchObject(
        field === "title"
          ? { field, value: "" }
          : {
              type: "write-selection",
              stoppedField: "overrides",
              overrides: {},
            },
      );
      draft.observe(field === "title" ? { title: "" } : { overrides: {} });
      draft.result(write!.id);
      expect(draft.editor().observed).toMatchObject({
        title: "",
        overrides: {},
      });
      expect(draft.editor().remote).toMatchObject({
        kind: "present",
        tid,
        status: "failed",
      });
    },
  );

  it("clears a rejected local title when a dedicated peer observation repeats the mirror", () => {
    const draft = settingsTrace(id, { title: preset });
    const [write] = writes(draft.title("Rejected title"));
    draft.result(write!.id, "Invalid title");
    expect(draft.submit()).toEqual([]);
    draft.observe({ title: preset });
    expect(draft.form()).toMatchObject({ title: preset });
    expect(editorSettingsView(draft.editor()).errors).toEqual([]);
    expect(draft.submit()).toContainEqual(
      expect.objectContaining({ type: "send-first-message" }),
    );
  });

  it("reopens settings-only drafts", () => {
    const draft = settingsTrace(id, {
      text: "",
      title: preset,
      overrides: model,
    });
    expect(draft.form()).toMatchObject({
      kind: "editing",
      text: "",
      title: preset,
      overrides: model,
    });
  });
});

describe("image-only Send with a pending settings write", () => {
  it.each(["title", "overrides"] as const)(
    "settles the staged %s and latest override before Send",
    (field) => {
      const trace = editorTrace();
      trace.dispatch(metadata);
      const editorId = "task:91";
      trace.dispatch({
        type: "open-persisted",
        editorId,
        project,
        snapshot: {
          ...snapshot(91, ""),
          attachmentCount: 1,
          title: field === "title" ? "Original" : "",
          overrides: field === "overrides" ? { model_class: "original" } : {},
        },
      });
      const update = (value: string) =>
        field === "title"
          ? trace.dispatch({ type: "change-title", editorId, title: value })
          : trace.dispatch({
              type: "change-overrides",
              editorId,
              changes: { model_class: value || undefined },
            });
      const pending = update("Updated").find(
        (effect) =>
          effect.type === "write-field" || effect.type === "write-selection",
      )!;
      const images = [
        {
          id: "image",
          name: "image.png",
          media_type: "image/png",
        },
      ];
      expect(
        hasDraftContent({
          text: "",
          title: "",
          overrides: {},
          attachmentCount: 1,
        }),
      ).toBe(true);
      trace.dispatch({
        type: "submit",
        editorId,
        images,
        messageCorrelationId: "send",
      });
      expect(getEditor(trace.state, editorId).desired).toMatchObject({
        send: { images },
      });
      if (field === "title")
        expect(() => update("")).toThrow(
          "Only an editing draft can change settings",
        );
      else
        expect(
          update("").some((effect) => effect.type === "write-selection"),
        ).toBe(false);
      expect(() =>
        trace.dispatch({ type: "change-agent", editorId, agent: "other" }),
      ).toThrow("A submitting draft");
      expect(() =>
        trace.dispatch({
          type: "change-entry-point",
          editorId,
          entryPoint: defaults.entryPoint,
        }),
      ).toThrow("A submitting draft");
      let effects = trace.dispatch({
        type: "write-result",
        editorId,
        id: pending.id,
      });
      if (field === "overrides") {
        const followup = effects.find(
          (effect) => effect.type === "write-selection",
        );
        expect(followup).toMatchObject({ overrides: {} });
        expect(
          effects.some((effect) => effect.type === "send-first-message"),
        ).toBe(false);
        effects = trace.dispatch({
          type: "write-result",
          editorId,
          id: followup!.id,
        });
      }
      expect(effects).toContainEqual(
        expect.objectContaining({
          type: "send-first-message",
          messageCorrelationId: "send",
          content: { text: "", images },
        }),
      );
    },
  );
});
