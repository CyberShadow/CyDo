import {
  observeField,
  dirty,
  fieldSync,
  sendField,
  settleField,
  type FieldSync,
} from "./fieldSync";
import type { AgentInfoEntry, EntryPointInfo, TaskOverrides } from "./protocol";
import type { TaskStatus } from "./types";

export type { AgentInfoEntry, EntryPointInfo, ModelChoice } from "./protocol";

export type ProjectKey = string;
export type DraftId = string;
export type CompositionId = `composition:${string}`;
export type EditorId = CompositionId | `task:${number}`;

export const CREATE_DELAY_MS = 16 as const;
export const DRAFT_SAVE_DELAY_MS = 500 as const;
const MAX_TASK_ID = 2_147_483_647;
const PERSISTED_SNAPSHOT_FIELDS = [
  "tid",
  "attachmentCount",
  "entryPoint",
  "agent",
  "title",
  "overrides",
  "active",
  "processing",
  "hasMessages",
] as const;

export interface ProjectIdentity {
  workspace: string;
  projectPath: string;
}

export interface FormDefaults {
  entryPoint: string | null;
}

export interface DraftForm extends FormDefaults {
  agent: string | null;
  title: string;
  overrides: TaskOverrides;
}

interface ResolvedDraftForm extends DraftForm {
  entryPoint: string;
  agent: string;
}

type EditableForm = Omit<DraftForm, "agent" | "overrides">;

export type Desired = { kind: "none" } | ({ kind: "editing" } & EditableForm);

export type Remote =
  | { kind: "absent" }
  | { kind: "creating"; correlationId: DraftId }
  | { kind: "present"; tid: number; status: TaskStatus }
  | { kind: "deleting"; tid: number };

type DraftSync = { title: FieldSync<string> };

export interface TaskSettingsError {
  message: string;
  field?: string;
}

type OverrideEdit = { changes: TaskOverrides } & (
  | { kind: "unsent" | "pending" }
  | { kind: "rejected"; error: TaskSettingsError }
);

function syncForm(form: EditableForm): DraftSync {
  return {
    title: fieldSync(form.title),
  };
}

type SelectionChange =
  | { field: "entryPoint"; entryPoint: string }
  | { field: "agent"; agent: string }
  | { field: "overrides"; changes: TaskOverrides };

interface SelectionWrite {
  id: string;
  entryPoint: string;
  change: SelectionChange;
  selectsPool: boolean;
  confirmed?: true;
}

export interface EditorState {
  notice: (TaskSettingsError & { informational?: true }) | null;
  settingsErrorVersion: number;
  sync: DraftSync;
  overrideEdit?: OverrideEdit;
  choice: string | null;
  selectionWrite: SelectionWrite | null;
  project: ProjectIdentity;
  defaults: FormDefaults;
  observed: DraftForm;
  desired: Desired;
  remote: Remote;
  // Current at lifecycle decisions. Counts reads, staged files, uploads, and saved images.
  attachmentCount: number;
  formVersion: number;
  createSchedule: DraftId | null;
  hasText: boolean;
}

export interface ProjectDraftDefaults {
  project: ProjectIdentity;
  entryPoint: string | null;
}

interface DraftMetadata {
  agents: readonly AgentInfoEntry[] | null;
  catalogs: ReadonlyMap<string, readonly EntryPointInfo[]>;
  projects: ReadonlyMap<ProjectKey, ProjectDraftDefaults>;
  entryPoint: string | null;
}

export interface DraftState {
  metadata: DraftMetadata;
  editors: Readonly<Record<EditorId, EditorState>>;
  newTaskByProject: Readonly<Record<ProjectKey, CompositionId>>;
}

export interface TaskSnapshot extends ResolvedDraftForm {
  tid: number;
  active: boolean;
  processing: boolean;
  hasMessages: boolean;
}

export type PersistedSnapshot = Omit<TaskSnapshot, "agent"> & {
  agent: string | null;
  attachmentCount: number;
};
export type ProjectedDraftForm = DraftForm & { entryPoint: string };

export interface TaskObservation {
  tid: number;
  status?: TaskStatus;
  alive?: boolean;
  agentBound?: boolean;
  isProcessing?: boolean;
  hasMessages?: boolean;
  entryPoint?: string;
  agent?: string;
  title?: string;
  overrides?: TaskOverrides;
}

export type DraftEffect =
  | {
      type: "schedule-create";
      editorId: EditorId;
      correlationId: DraftId;
      delayMs: typeof CREATE_DELAY_MS;
    }
  | {
      type: "cancel-create-schedule";
      editorId: EditorId;
      correlationId: DraftId;
    }
  | {
      type: "create-task";
      editorId: EditorId;
      correlationId: DraftId;
      entryPoint: string;
      agent?: string;
    }
  | {
      type: "write-field";
      editorId: EditorId;
      tid: number;
      id: string;
      field: "title";
      value: string;
    }
  | {
      type: "write-selection";
      editorId: EditorId;
      tid: number;
      id: string;
      entryPoint?: string;
      agent?: string;
      overrides?: TaskOverrides;
      stoppedField?: "agent" | "overrides";
    }
  | {
      type: "project-draft";
      editorId: EditorId;
      tid: number;
      form: ProjectedDraftForm;
      formVersion: number;
    }
  | { type: "show-error"; editorId: EditorId; tid: number; message: string }
  | { type: "clear-task-draft"; editorId: EditorId; tid: number }
  | { type: "delete-task"; editorId: EditorId; tid: number };

export type DraftEvent =
  | {
      type: "attach-new-task";
      editorId: CompositionId;
      hasText?: boolean;
      project: ProjectIdentity;
    }
  | {
      type: "project-catalog";
      project: ProjectIdentity;
      catalog: readonly EntryPointInfo[];
    }
  | {
      type: "workspace-draft-defaults";
      projects: readonly ProjectDraftDefaults[];
    }
  | { type: "global-draft-defaults"; entryPoint?: string }
  | { type: "agents-list"; agents: readonly AgentInfoEntry[] }
  | {
      type: "edit-text";
      editorId: EditorId;
      hasPending?: boolean;
      hasText: boolean;
      successor?: CompositionId;
    }
  | {
      type: "set-attachment-count";
      editorId: EditorId;
      count: number;
    }
  | {
      type: "remove-attachment";
      editorId: EditorId;
      hasPending?: boolean;
      hasText: boolean;
      attachmentCount: number;
      successor?: CompositionId;
    }
  | { type: "clear"; editorId: EditorId; successor?: CompositionId }
  | {
      type: "change-entry-point";
      editorId: EditorId;
      entryPoint: string;
    }
  | {
      type: "change-title";
      editorId: EditorId;
      title: string;
    }
  | {
      type: "change-overrides";
      editorId: EditorId;
      changes: TaskOverrides;
    }
  | { type: "change-agent"; editorId: EditorId; agent: string }
  | {
      type: "create-timer-due";
      editorId: EditorId;
      correlationId: DraftId;
    }
  | {
      type: "task-created";
      editorId: EditorId;
      correlationId: DraftId;
      tid: number;
      agent: string;
      successor?: CompositionId;
    }
  | {
      type: "create-rejected";
      editorId: EditorId;
      hasText?: boolean;
      reason?: string;
      errorField?: string;
    }
  | { type: "task-deleted"; editorId: EditorId; tid: number }
  | {
      type: "task-observed";
      editorId: EditorId;
      observation: TaskObservation;
    }
  | {
      type: "open-persisted";
      editorId: EditorId;
      project: ProjectIdentity;
      snapshot: PersistedSnapshot;
      hasText?: boolean;
    }
  | {
      type: "write-result";
      editorId: EditorId;
      id: string;
      error?: string;
      errorField?: string;
      notice?: string;
    }
  | { type: "connection-reset" };

export interface DraftResult {
  state: DraftState;
  effects: readonly DraftEffect[];
}

export function createProjectKey(
  workspace: string,
  projectPath: string,
): ProjectKey {
  if (workspace.includes("\0") || projectPath.includes("\0")) {
    throw new Error("Canonical project identity cannot contain NUL");
  }
  return workspace + "\0" + projectPath;
}

export function createDraftState(): DraftState {
  return {
    editors: {},
    newTaskByProject: {},
    metadata: {
      agents: null,
      catalogs: new Map(),
      projects: new Map(),
      entryPoint: null,
    },
  };
}

function createEditor(
  project: ProjectIdentity,
  defaults: FormDefaults,
): EditorState {
  const form = { title: "", overrides: {}, agent: null, ...defaults };
  return {
    notice: null,
    settingsErrorVersion: 0,
    project: { ...project },
    defaults: { ...defaults },
    observed: form,
    sync: syncForm(form),
    choice: null,
    selectionWrite: null,
    desired: { kind: "editing", ...formOf(form) },
    remote: { kind: "absent" },
    attachmentCount: 0,
    formVersion: 0,
    createSchedule: null,
    hasText: false,
  };
}

export function getEditor(state: DraftState, editorId: EditorId): EditorState {
  const editor = state.editors[editorId];
  if (!editor) throw new Error("Unknown draft editor: " + editorId);
  return editor;
}

export function tombstonedTids(state: DraftState): readonly number[] {
  return Object.values(state.editors)
    .flatMap((editor) =>
      editor.remote.kind === "deleting" ? [editor.remote.tid] : [],
    )
    .sort((left, right) => left - right);
}

export function isTombstoned(state: DraftState, tid: number): boolean {
  return tombstonedTids(state).includes(tid);
}

export function reduceDraft(state: DraftState, event: DraftEvent): DraftResult {
  switch (event.type) {
    case "attach-new-task":
      return attachNewTask(state, event);
    case "project-catalog": {
      const key = projectKeyOf(event.project);
      const previous = state.metadata.catalogs.get(key);
      if (JSON.stringify(previous) === JSON.stringify(event.catalog))
        return { state, effects: [] };
      const catalogs = new Map(state.metadata.catalogs).set(key, event.catalog);
      return updateDraftMetadata(state, { ...state.metadata, catalogs });
    }
    case "workspace-draft-defaults": {
      const projects = new Map(
        event.projects.map((defaults) => [
          projectKeyOf(defaults.project),
          defaults,
        ]),
      );
      if (
        JSON.stringify([...projects]) ===
        JSON.stringify([...state.metadata.projects])
      )
        return { state, effects: [] };
      return updateDraftMetadata(state, { ...state.metadata, projects });
    }
    case "global-draft-defaults": {
      const entryPoint = event.entryPoint ?? state.metadata.entryPoint;
      if (entryPoint === state.metadata.entryPoint)
        return { state, effects: [] };
      return updateDraftMetadata(state, { ...state.metadata, entryPoint });
    }
    case "agents-list": {
      const { agents } = event;
      if (JSON.stringify(agents) === JSON.stringify(state.metadata.agents))
        return { state, effects: [] };
      return updateDraftMetadata(state, { ...state.metadata, agents });
    }
    case "set-attachment-count":
      return setAttachmentCount(state, event);
    case "remove-attachment":
      return removeAttachment(state, event);
    case "edit-text":
      return editText(state, event);
    case "clear":
      return clearEditor(state, event.editorId, event.successor);
    case "change-entry-point":
      return changeEntryPoint(state, event.editorId, event.entryPoint);
    case "change-title":
    case "change-overrides":
      return changeSettings(state, event);
    case "change-agent":
      return changeAgent(state, event.editorId, event.agent);
    case "create-timer-due":
      return createTimerDue(state, event);
    case "task-created":
      return taskCreated(state, event);
    case "task-deleted":
      return taskDeleted(state, event);
    case "create-rejected":
      return rejectCreation(state, event);

    case "task-observed":
      return taskObserved(state, event);
    case "open-persisted":
      return openPersisted(state, event);
    case "write-result":
      return writeResult(state, event);
    case "connection-reset":
      return { state: createDraftState(), effects: [] };
    default:
      return assertNever(event);
  }
}

export function assertNever(value: never): never {
  throw new Error("Unexpected value: " + JSON.stringify(value));
}

function resolvedEntryPoint(entryPoint: string | null): string {
  if (entryPoint === null)
    throw new Error("Draft create/sync requires a resolved entry point");
  return entryPoint;
}

function projectKeyOf(project: ProjectIdentity): ProjectKey {
  return createProjectKey(project.workspace, project.projectPath);
}

export function projectDraftDefaults(
  state: DraftState,
  project: ProjectIdentity,
): FormDefaults | null {
  const policy = state.metadata.projects.get(projectKeyOf(project));
  const catalog = state.metadata.catalogs.get(projectKeyOf(project));
  if (!policy || !catalog) return null;
  const preference = policy.entryPoint ?? state.metadata.entryPoint;
  if (preference === null) return null;
  const entryPoint =
    catalog.find(
      (candidate) =>
        candidate.name === preference || candidate.task_type === preference,
    ) ?? catalog[0];
  return entryPoint ? { entryPoint: entryPoint.name } : null;
}

function catalogEntry(
  state: DraftState,
  project: ProjectIdentity,
  entryPoint: string | null,
): EntryPointInfo | undefined {
  return state.metadata.catalogs
    .get(projectKeyOf(project))
    ?.find((candidate) => candidate.name === entryPoint);
}

export function agentPickerReady(
  catalogReady: boolean,
  agents: readonly AgentInfoEntry[] | null,
): boolean {
  return catalogReady && agents !== null;
}

export function usesDraftSelection(remote: Remote): boolean {
  return remote.kind !== "present" || remote.status === "pending";
}

function namesPool(state: DraftState, name: string | null): boolean {
  return Boolean(
    state.metadata.agents?.find((agent) => agent.name === name)?.pool_members
      .length,
  );
}

export function selectionView(state: DraftState, editor: EditorState) {
  const { desired, remote, observed, choice, selectionWrite } = editor;
  const entryPoint =
    desired.kind === "none" ? editor.defaults.entryPoint : desired.entryPoint;
  const pending = selectionWrite?.confirmed ? null : selectionWrite;
  let agent =
    choice ??
    (pending?.change.field === "agent" && pending.entryPoint === entryPoint
      ? pending.change.agent
      : null);
  let agentResolving = false;
  if (agent === null) {
    if (remote.kind === "absent") {
      agent =
        catalogEntry(state, editor.project, entryPoint)?.default_agent || null;
    } else if (remote.kind === "creating") {
      if (entryPoint === observed.entryPoint)
        agent =
          observed.agent ??
          (catalogEntry(state, editor.project, entryPoint)?.default_agent ||
            null);
      agentResolving = agent === null;
    } else if (
      entryPoint !== observed.entryPoint ||
      pending?.change.field === "entryPoint" ||
      pending?.change.field === "agent"
    ) {
      agentResolving = true;
    } else {
      agent = observed.agent;
    }
  }
  return {
    entryPoint,
    agent,
    agentResolving,
    overrides: editorOverrides(editor),
  };
}

export function editorMetadataReady(
  state: DraftState,
  editorId: EditorId,
): boolean {
  const editor = getEditor(state, editorId);
  return (
    agentPickerReady(
      projectDraftDefaults(state, editor.project) !== null,
      state.metadata.agents,
    ) &&
    editor.desired.kind !== "none" &&
    editor.desired.entryPoint !== null
  );
}

export function editorSubmittable(
  state: DraftState,
  editorId: EditorId,
): boolean {
  const editor = getEditor(state, editorId);
  if (editor.desired.kind === "none" || !editorMetadataReady(state, editorId))
    return false;
  const { entryPoint, agent, agentResolving } = selectionView(state, editor);
  const entry = catalogEntry(state, editor.project, entryPoint);
  if (!entry || agentResolving) return false;
  if (editor.remote.kind === "creating") return true;
  if (editor.remote.kind === "present")
    return Boolean(editor.observed.agent) || editor.selectionWrite !== null;
  return (
    agent !== null &&
    entry.allowed_agents.includes(agent) &&
    (editor.choice !== null || Boolean(entry.default_agent))
  );
}

function updateDraftMetadata(
  state: DraftState,
  metadata: DraftMetadata,
): DraftResult {
  let next = { ...state, metadata };
  const effects: DraftEffect[] = [];
  for (const id of (Object.keys(state.editors) as EditorId[]).sort()) {
    const current = getEditor(next, id);
    const editor = clearPoolOverrideEdit(next, current);
    if (editor !== current) next = replaceEditor(next, id, editor);
    const { project } = editor;
    const resolved = resolveEditorDefaults(
      next,
      id,
      projectDraftDefaults(next, project),
    );
    next = resolved.state;
    effects.push(...resolved.effects);
    const key = projectKeyOf(project);
    if (
      getEditor(next, id).remote.kind === "absent" &&
      state.metadata.projects.has(key) !== metadata.projects.has(key)
    ) {
      const reconciled = reconcileCore(next, id);
      next = reconciled.state;
      effects.push(...reconciled.effects);
    }
  }
  return { state: next, effects };
}

function attachNewTask(
  state: DraftState,
  {
    project,
    editorId,
    hasText,
  }: Extract<DraftEvent, { type: "attach-new-task" }>,
): DraftResult {
  const projectKey = createProjectKey(project.workspace, project.projectPath);
  if (state.newTaskByProject[projectKey] !== undefined) {
    throw new Error("Project already has a New Task editor");
  }
  compositionCorrelation(editorId);
  const defaults = projectDraftDefaults(state, project) ?? {
    entryPoint: null,
  };
  const editor = createEditor(project, defaults);
  editor.hasText = hasText ?? false;
  return {
    state: {
      ...insertEditor(state, editorId, editor),
      newTaskByProject: { ...state.newTaskByProject, [projectKey]: editorId },
    },
    effects: [],
  };
}

function replaceNewTask(
  state: DraftState,
  editorId: EditorId,
  successor: CompositionId | undefined,
): DraftState {
  const editor = getEditor(state, editorId);
  const projectKey = createProjectKey(
    editor.project.workspace,
    editor.project.projectPath,
  );
  if (
    state.newTaskByProject[projectKey] !== editorId ||
    successor === undefined
  ) {
    throw new Error(
      "Replacing New Task requires the current editor and a successor",
    );
  }
  compositionCorrelation(successor);
  const explicit =
    editor.choice ??
    (editor.remote.kind === "creating" ? editor.observed.agent : null);
  const allowed = catalogEntry(
    state,
    editor.project,
    editor.defaults.entryPoint,
  )?.allowed_agents;
  const next = {
    ...insertEditor(state, successor, {
      ...createEditor(editor.project, editor.defaults),
      choice:
        explicit !== null && allowed?.includes(explicit) ? explicit : null,
    }),
    newTaskByProject: { ...state.newTaskByProject, [projectKey]: successor },
  };
  return resolveEditorDefaults(
    next,
    successor,
    projectDraftDefaults(state, editor.project),
  ).state;
}

function resolveEditorDefaults(
  state: DraftState,
  editorId: EditorId,
  fallback: FormDefaults | null,
): DraftResult {
  const current = getEditor(state, editorId);
  if (current.remote.kind !== "absent" || !fallback)
    return { state, effects: [] };
  const entryPoint = current.defaults.entryPoint ?? fallback.entryPoint;
  const next = {
    ...current,
    defaults: { entryPoint },
    desired:
      current.desired.kind === "none"
        ? current.desired
        : { ...current.desired, entryPoint },
  };
  return reconcileCore(replaceEditor(state, editorId, next), editorId);
}

function overrideKeys(overrides: TaskOverrides): (keyof TaskOverrides)[] {
  return Object.keys(overrides) as (keyof TaskOverrides)[];
}

function applyOverrideChanges(
  observed: TaskOverrides,
  changes: TaskOverrides,
): TaskOverrides {
  const result = { ...observed, ...changes };
  return Object.fromEntries(
    overrideKeys(result).flatMap((key) => {
      const value = result[key];
      return value === undefined ? [] : [[key, value]];
    }),
  );
}

export function editorOverrides(
  editor: Pick<EditorState, "overrideEdit" | "observed" | "selectionWrite">,
): TaskOverrides {
  const { overrideEdit, observed, selectionWrite } = editor;
  if (!overrideEdit) return observed.overrides;
  const pending = selectionWrite?.change;
  const changes =
    pending?.field === "overrides" && overrideEdit.kind === "unsent"
      ? { ...pending.changes, ...overrideEdit.changes }
      : overrideEdit.changes;
  return applyOverrideChanges(observed.overrides, changes);
}

function overrideError(editor: EditorState): TaskSettingsError | null {
  return editor.overrideEdit?.kind === "rejected"
    ? editor.overrideEdit.error
    : null;
}

function selectionLocked(editor: EditorState): boolean {
  return editor.remote.kind === "creating" || editor.selectionWrite !== null;
}

export function editorSettingsView(editor: EditorState) {
  const { desired, sync, notice } = editor;
  const editing = desired.kind === "editing";
  const errors = editing
    ? [
        sync.title.rejected === null
          ? null
          : { field: "title", message: sync.title.rejected },
        overrideError(editor),
        notice?.informational ? null : notice,
      ].filter((error): error is TaskSettingsError => error !== null)
    : [];
  return {
    selectionLocked: selectionLocked(editor),
    settingsLocked: !editing,
    errors,
    notice: notice?.informational ? notice.message : undefined,
    settingsErrorVersion: editor.settingsErrorVersion,
  };
}

function changeSettings(
  state: DraftState,
  event: Extract<DraftEvent, { type: "change-title" | "change-overrides" }>,
): DraftResult {
  const { editorId } = event;
  const current = getEditor(state, editorId);
  if (current.desired.kind !== "editing")
    throw new Error("Only an editing draft can change settings");
  const desired =
    event.type === "change-title"
      ? { ...current.desired, title: event.title }
      : current.desired;
  let overrideEdit = current.overrideEdit;
  if (event.type === "change-overrides") {
    if (
      namesPool(state, current.observed.agent) ||
      namesPool(state, selectionView(state, current).agent)
    )
      return { state, effects: [] };
    const visible = editorOverrides(current);
    const changedKeys = overrideKeys(event.changes).filter(
      (key) => visible[key] !== event.changes[key],
    );
    if (changedKeys.length === 0) return { state, effects: [] };
    const pending = current.selectionWrite?.change;
    const pendingChanges =
      pending?.field === "overrides" ? pending.changes : undefined;
    const intended: TaskOverrides =
      overrideEdit?.kind === "pending" ? {} : { ...overrideEdit?.changes };
    for (const key of changedKeys)
      Object.assign(intended, { [key]: event.changes[key] });
    const changes: TaskOverrides = Object.fromEntries(
      overrideKeys(intended).flatMap((key) => {
        const value = intended[key];
        const matchesPending =
          pendingChanges &&
          key in pendingChanges &&
          pendingChanges[key] === value;
        const matchesUnsaved =
          current.remote.kind === "absent" &&
          current.observed.overrides[key] === value;
        return matchesPending || matchesUnsaved ? [] : [[key, value]];
      }),
    );
    overrideEdit = overrideKeys(changes).length
      ? { kind: "unsent", changes }
      : pendingChanges
        ? { kind: "pending", changes: pendingChanges }
        : undefined;
  }
  const updated = { ...current, desired, overrideEdit, notice: null };
  const next = replaceEditor(state, editorId, updated);
  if (current.remote.kind !== "absent")
    return afterLocalFormChange(next, editorId);
  if (
    !hasDraftContent({
      ...desired,
      hasText: updated.hasText,
      attachmentCount: updated.attachmentCount,
      overrides: editorOverrides(updated),
    })
  )
    return {
      state: replaceEditor(next, editorId, {
        ...updated,
        createSchedule: null,
      }),
      effects: cancelCreateEffect(current, editorId),
    };
  const correlationId =
    current.createSchedule ?? compositionCorrelation(editorId);
  const created = createTimerDue(
    replaceEditor(next, editorId, {
      ...updated,
      createSchedule: correlationId,
    }),
    { type: "create-timer-due", editorId, correlationId },
  );
  return {
    state: created.state,
    effects: [...cancelCreateEffect(current, editorId), ...created.effects],
  };
}

function hasEditorContent(editor: EditorState, hasText: boolean): boolean {
  if (editor.desired.kind !== "editing")
    throw new Error("Only an editing draft can change content");
  return hasDraftContent({
    ...editor.desired,
    hasText,
    overrides: editorOverrides(editor),
    attachmentCount: editor.attachmentCount,
  });
}

function setAttachmentCount(
  state: DraftState,
  { editorId, count }: Extract<DraftEvent, { type: "set-attachment-count" }>,
): DraftResult {
  const current = getEditor(state, editorId);
  if (current.attachmentCount === count) return { state, effects: [] };
  const editor = { ...current, attachmentCount: count };
  const next = replaceEditor(state, editorId, editor);
  if (editor.desired.kind !== "editing") return { state: next, effects: [] };
  return reconcileCore(next, editorId);
}

function removeAttachment(
  state: DraftState,
  {
    editorId,
    attachmentCount,
    successor,
    hasPending,
    hasText,
  }: Extract<DraftEvent, { type: "remove-attachment" }>,
): DraftResult {
  const current = getEditor(state, editorId);
  if (current.desired.kind !== "editing")
    throw new Error("Only an editing draft can remove attachments");
  const editor = { ...current, attachmentCount };
  if (!hasPending && !hasEditorContent(editor, hasText))
    return clearEditor(state, editorId, successor);
  return reconcileCore(replaceEditor(state, editorId, editor), editorId);
}

function editText(
  state: DraftState,
  event: Extract<DraftEvent, { type: "edit-text" }>,
): DraftResult {
  const current = getEditor(state, event.editorId);
  if (current.desired.kind !== "editing") {
    throw new Error("Only an editing draft can change text");
  }
  if (!event.hasPending && !hasEditorContent(current, event.hasText))
    return clearEditor(state, event.editorId, event.successor);
  const next = replaceEditor(state, event.editorId, {
    ...current,
    notice: null,
    hasText: event.hasText,
    formVersion: current.formVersion + 1,
  });
  return afterLocalFormChange(next, event.editorId);
}

function clearEditor(
  state: DraftState,
  editorId: EditorId,
  successor: CompositionId | undefined,
): DraftResult {
  const current = getEditor(state, editorId);
  if (current.desired.kind === "none") return { state, effects: [] };
  if (
    current.remote.kind === "absent" &&
    !hasDraftContent({
      ...current.desired,
      hasText: current.hasText,
      overrides: editorOverrides(current),
      attachmentCount: current.attachmentCount,
    })
  ) {
    return { state, effects: [] };
  }
  if (current.remote.kind === "present")
    return closePresentEditor(state, editorId, current, current.remote);
  const next = replaceNewTask(state, editorId, successor);
  return {
    state:
      current.remote.kind === "creating"
        ? replaceEditor(next, editorId, {
            ...current,
            desired: { kind: "none" },
            attachmentCount: 0,
          })
        : removeEditor(next, editorId),
    effects: cancelCreateEffect(current, editorId),
  };
}

function changeEntryPoint(
  state: DraftState,
  editorId: EditorId,
  entryPoint: string,
): DraftResult {
  const current = getEditor(state, editorId);
  if (!usesDraftSelection(current.remote)) return { state, effects: [] };

  const entry = catalogEntry(state, current.project, entryPoint);
  if (!entry) {
    throw new Error(`Unknown entry point: ${entryPoint}`);
  }

  switch (current.desired.kind) {
    case "none":
      if (current.defaults.entryPoint === entryPoint) {
        return { state, effects: [] };
      }
      return {
        state: replaceEditor(state, editorId, {
          ...current,
          defaults: { ...current.defaults, entryPoint },
        }),
        effects: [],
      };

    case "editing": {
      if (
        selectionLocked(current) ||
        current.desired.entryPoint === entryPoint
      ) {
        return { state, effects: [] };
      }
      const next = replaceEditor(state, editorId, {
        ...current,
        defaults: { entryPoint },
        choice:
          current.remote.kind === "absent" &&
          current.choice !== null &&
          entry.allowed_agents.includes(current.choice)
            ? current.choice
            : null,
        notice: null,
        desired: { ...current.desired, entryPoint },
        formVersion: current.formVersion + 1,
      });
      if (current.remote.kind === "present")
        return commitSelectionChange(next, editorId, {
          field: "entryPoint",
          entryPoint,
        });
      return afterLocalFormChange(next, editorId);
    }

    default:
      return assertNever(current.desired);
  }
}

function changeAgent(
  state: DraftState,
  editorId: EditorId,
  agent: string,
): DraftResult {
  const current = getEditor(state, editorId);

  if (selectionLocked(current) || selectionView(state, current).agent === agent)
    return { state, effects: [] };
  const next = replaceEditor(state, editorId, {
    ...current,
    choice: current.remote.kind === "absent" ? agent : current.choice,
    notice: null,
    formVersion: current.formVersion + 1,
  });
  return current.remote.kind === "present"
    ? commitSelectionChange(next, editorId, { field: "agent", agent })
    : afterLocalFormChange(next, editorId);
}

function rejectCreation(
  state: DraftState,
  {
    editorId,
    reason,
    errorField,
    hasText,
  }: Extract<DraftEvent, { type: "create-rejected" }>,
): DraftResult {
  const current = getEditor(state, editorId);
  const { desired, remote } = current;
  if (remote.kind !== "creating") throw new Error("No matching create request");
  if (desired.kind === "none")
    return { state: removeEditor(state, editorId), effects: [] };
  const entry = catalogEntry(state, current.project, desired.entryPoint);
  const explicit = current.choice ?? current.observed.agent;
  return {
    state: replaceEditor(state, editorId, {
      ...current,
      hasText: hasText ?? current.hasText,
      remote: { kind: "absent" },
      choice:
        explicit !== null && entry?.allowed_agents.includes(explicit)
          ? explicit
          : null,
      notice:
        reason === undefined ? null : { message: reason, field: errorField },
      settingsErrorVersion: current.settingsErrorVersion + 1,
    }),
    effects: [],
  };
}

function createTimerDue(
  state: DraftState,
  event: Extract<DraftEvent, { type: "create-timer-due" }>,
): DraftResult {
  const current = getEditor(state, event.editorId);
  if (
    current.createSchedule !== event.correlationId ||
    current.remote.kind !== "absent" ||
    current.desired.kind !== "editing"
  ) {
    return { state, effects: [] };
  }
  if (
    !hasEditorContent(current, current.hasText) ||
    !editorSubmittable(state, event.editorId)
  )
    return {
      state: replaceEditor(state, event.editorId, {
        ...current,
        createSchedule: null,
      }),
      effects: [],
    };
  const entryPoint = resolvedEntryPoint(
    selectionView(state, current).entryPoint,
  );

  const next = replaceEditor(state, event.editorId, {
    ...current,
    observed: {
      title: "",
      overrides: {},
      entryPoint,
      agent: current.choice,
    },
    choice: null,
    remote: { kind: "creating", correlationId: event.correlationId },
    createSchedule: null,
  });
  return {
    state: next,
    effects: [
      {
        type: "create-task",
        editorId: event.editorId,
        correlationId: event.correlationId,
        entryPoint,
        agent: current.choice ?? undefined,
      },
    ],
  };
}

function taskCreated(
  state: DraftState,
  event: Extract<DraftEvent, { type: "task-created" }>,
): DraftResult {
  const { editorId, correlationId, tid } = event;
  const current = getEditor(state, editorId);
  if (
    current.remote.kind !== "creating" ||
    current.remote.correlationId !== correlationId
  ) {
    throw new Error("Create acknowledgement does not match the editor");
  }
  assertTaskId(tid);
  assertTidUnowned(state, tid);
  const promoted =
    current.desired.kind === "none"
      ? state
      : replaceNewTask(state, editorId, event.successor);
  if (
    !event.agent ||
    (current.observed.agent !== null && current.observed.agent !== event.agent)
  )
    throw new Error("Create acknowledgement does not match the saved agent");
  const observed = { ...current.observed, agent: event.agent };
  const next = replaceEditor(promoted, editorId, {
    ...current,
    remote: { kind: "present", tid, status: "pending" },
    observed,
    sync: syncForm(observed),
  });
  if (current.desired.kind === "none") return reconcileCore(next, editorId);
  const flushed = flushFields(next, editorId);
  const editor = getEditor(flushed.state, editorId);
  return isPresentEditing(editor)
    ? {
        state: flushed.state,
        effects: [...flushed.effects, projectEffect(editorId, tid, editor)],
      }
    : flushed;
}

function taskDeleted(
  state: DraftState,
  { editorId, tid }: Extract<DraftEvent, { type: "task-deleted" }>,
): DraftResult {
  const current = getEditor(state, editorId);
  if (
    (current.remote.kind !== "present" && current.remote.kind !== "deleting") ||
    current.remote.tid !== tid
  ) {
    throw new Error("Deletion acknowledgement does not match the editor");
  }
  return {
    state: removeEditor(state, editorId),
    effects: [],
  };
}

function taskObserved(
  state: DraftState,
  event: Extract<DraftEvent, { type: "task-observed" }>,
): DraftResult {
  const { editorId, observation } = event;
  const current = getEditor(state, editorId);
  if (
    (current.remote.kind !== "present" && current.remote.kind !== "deleting") ||
    current.remote.tid !== observation.tid
  ) {
    throw new Error("Observation does not match an owned task");
  }
  assertObservedFormFieldTypes(observation);
  assertObservedActivityFactTypes(observation);

  const remote =
    current.remote.kind === "present" &&
    hasOwnProperty(observation, "status") &&
    observation.status !== undefined &&
    observation.status !== current.remote.status
      ? { ...current.remote, status: observation.status }
      : current.remote;

  const observed = mergeObservedBaseline(current.observed, observation);
  const overrideEdit =
    current.overrideEdit?.kind === "rejected" &&
    observed.overrides !== current.observed.overrides
      ? undefined
      : current.overrideEdit;

  let selectionWrite = current.selectionWrite;
  if (
    selectionWrite &&
    !selectionWrite.confirmed &&
    selectionWrite.change.field !== "overrides" &&
    selectionMatchesObservation(selectionWrite.change, observed)
  )
    selectionWrite = { ...selectionWrite, confirmed: true };

  if (isActiveObservation(observation))
    return {
      state: removeEditor(state, editorId),
      effects: [],
    };

  if (current.remote.kind !== "present") {
    throw new Error("Only a present task accepts a pending observation");
  }
  if (current.desired.kind !== "editing") {
    throw new Error("Only an editing draft accepts a task observation");
  }

  if (!hasObservedFormFields(observation)) {
    return {
      state:
        remote === current.remote
          ? state
          : replaceEditor(state, editorId, { ...current, remote }),
      effects: [
        projectEffect(editorId, observation.tid, {
          ...current,
          desired: current.desired,
        }),
      ],
    };
  }

  const { form, sync } = mergeObservedForm(
    current.desired,
    current.sync,
    current.observed,
    observation,
  );
  if (
    (selectionWrite?.change.field !== "entryPoint" ||
      selectionWrite.confirmed) &&
    (form.entryPoint === current.observed.entryPoint ||
      selectionWrite?.change.field === "entryPoint")
  ) {
    form.entryPoint = observed.entryPoint;
  }
  const changed =
    form.entryPoint !== current.desired.entryPoint ||
    form.title !== current.desired.title;
  const formVersion = changed ? current.formVersion + 1 : current.formVersion;
  const nextEditor: EditorState = {
    ...current,
    remote,
    selectionWrite,
    sync,
    defaults: { entryPoint: form.entryPoint },
    observed,
    overrideEdit,
    desired: changed ? { ...current.desired, ...form } : current.desired,
    formVersion,
  };
  if (!isPresentEditing(nextEditor))
    throw new Error("Observation must retain the bound editing draft");
  const next = replaceEditor(state, editorId, nextEditor);
  const effects: DraftEffect[] = [
    projectEffect(editorId, observation.tid, {
      ...getEditor(next, editorId),
      desired: nextEditor.desired,
    }),
  ];
  const flushed = flushFields(next, editorId);
  return { state: flushed.state, effects: [...effects, ...flushed.effects] };
}

function openPersisted(
  state: DraftState,
  {
    editorId,
    project,
    snapshot,
    hasText,
  }: Extract<DraftEvent, { type: "open-persisted" }>,
): DraftResult {
  assertPersistedSnapshot(snapshot);
  if (editorId !== `task:${snapshot.tid}`) {
    throw new Error("Persisted draft editor must match the task ID");
  }
  assertTidUnowned(state, snapshot.tid);
  const form = formOf(snapshot);
  const next = insertEditor(state, editorId, {
    ...createEditor(project, { entryPoint: form.entryPoint }),
    attachmentCount: snapshot.attachmentCount,
    observed: { ...form, agent: snapshot.agent, overrides: snapshot.overrides },
    sync: syncForm(form),
    desired: { kind: "editing", ...form },
    hasText: hasText ?? false,
    remote: { kind: "present", tid: snapshot.tid, status: "pending" },
  });
  return resolveEditorDefaults(
    next,
    editorId,
    projectDraftDefaults(state, project),
  );
}

export function equalOverrides(
  left: TaskOverrides,
  right: TaskOverrides,
): boolean {
  const keys = overrideKeys(left);
  return (
    keys.length === Object.keys(right).length &&
    keys.every((key) => left[key] === right[key])
  );
}

function flushFields(state: DraftState, editorId: EditorId): DraftResult {
  const current = getEditor(state, editorId);
  const { desired, remote } = current;
  if (remote.kind !== "present" || desired.kind !== "editing")
    return { state, effects: [] };
  const sync = { ...current.sync };
  const effects: DraftEffect[] = [];
  if (dirty(sync.title, desired.title)) {
    const id = `draft-write:${crypto.randomUUID()}`;
    sync.title = sendField(sync.title, id, desired.title);
    effects.push({
      type: "write-field",
      field: "title",
      editorId,
      tid: remote.tid,
      id,
      value: desired.title,
    });
  }

  const { overrideEdit } = current;
  let next = replaceEditor(state, editorId, {
    ...current,
    sync,
  });
  if (
    current.selectionWrite === null &&
    overrideEdit?.kind === "unsent" &&
    !selectionView(state, current).agentResolving
  ) {
    const write = startSelectionWrite(next, editorId, {
      field: "overrides",
      changes: overrideEdit.changes,
    });
    next = write.state;
    effects.push(...write.effects);
  }
  return { state: next, effects };
}

function startSelectionWrite(
  state: DraftState,
  editorId: EditorId,
  change: SelectionChange,
): DraftResult {
  const current = getEditor(state, editorId);
  if (!isPresentEditing(current) || current.selectionWrite !== null)
    throw new Error("Selection writes require an idle persisted editor");
  const id = `draft-write:${crypto.randomUUID()}`;
  const { field } = change;
  const values =
    change.field === "overrides"
      ? {
          overrides: applyOverrideChanges(
            current.observed.overrides,
            change.changes,
          ),
        }
      : change.field === "entryPoint"
        ? { entryPoint: change.entryPoint }
        : { agent: change.agent };
  return {
    state: replaceEditor(state, editorId, {
      ...current,
      selectionWrite: {
        id,
        entryPoint: resolvedEntryPoint(current.desired.entryPoint),
        change,
        selectsPool: field === "agent" && namesPool(state, change.agent),
      },
      overrideEdit:
        field === "overrides"
          ? { kind: "pending", changes: change.changes }
          : current.overrideEdit,
    }),
    effects: [
      {
        type: "write-selection",
        editorId,
        tid: current.remote.tid,
        id,
        ...values,
        ...(field === "entryPoint" || usesDraftSelection(current.remote)
          ? {}
          : { stoppedField: field }),
      },
    ],
  };
}

function commitSelectionChange(
  state: DraftState,
  editorId: EditorId,
  change: SelectionChange,
): DraftResult {
  const started = startSelectionWrite(state, editorId, change);
  const updated = afterLocalFormChange(started.state, editorId);
  return {
    state: updated.state,
    effects: [...started.effects, ...updated.effects],
  };
}

function writeResult(
  state: DraftState,
  event: Extract<DraftEvent, { type: "write-result" }>,
): DraftResult {
  const current = state.editors[event.editorId];
  if (!current) return { state, effects: [] };
  if (current.selectionWrite?.id === event.id)
    return selectionResult(state, current, current.selectionWrite, event);
  return fieldResult(state, current, event);
}

function selectionMatchesObservation(
  change: SelectionChange,
  observed: DraftForm,
): boolean {
  switch (change.field) {
    case "entryPoint":
      return observed.entryPoint === change.entryPoint;
    case "agent":
      return observed.agent === change.agent;
    case "overrides":
      return true;
  }
}

function selectionResult(
  state: DraftState,
  current: EditorState,
  write: SelectionWrite,
  {
    editorId,
    error,
    errorField,
    notice,
  }: Extract<DraftEvent, { type: "write-result" }>,
): DraftResult {
  const next = { ...current, selectionWrite: null };
  if (!isPresentEditing(current))
    return { state: replaceEditor(state, editorId, next), effects: [] };

  if (error === undefined) {
    // A member can supersede the pool snapshot before the receipt arrives.
    if (
      !write.confirmed &&
      !write.selectsPool &&
      !selectionMatchesObservation(write.change, current.observed)
    )
      throw new Error(
        "Draft selection result arrived without its committed snapshot",
      );
    if (
      write.change.field === "overrides" &&
      next.overrideEdit?.kind === "pending"
    )
      next.overrideEdit = undefined;
    if (notice !== undefined)
      next.notice = { message: notice, informational: true };
    const flushed = flushFields(replaceEditor(state, editorId, next), editorId);
    return {
      state: flushed.state,
      effects: [
        projectEffect(editorId, current.remote.tid, {
          ...next,
          desired: current.desired,
        }),
        ...flushed.effects,
      ],
    };
  }

  const failure = { message: error, field: errorField };
  const desired = { ...current.desired };
  if (write.change.field !== "overrides") {
    desired.entryPoint = current.observed.entryPoint;
    next.defaults = { entryPoint: desired.entryPoint };
    if (next.overrideEdit?.kind === "unsent") next.overrideEdit = undefined;
    next.notice = {
      message: error,
      field: write.change.field === "entryPoint" ? "entry_point" : "agent",
    };
  } else if (next.overrideEdit?.kind === "pending") {
    next.overrideEdit = {
      ...next.overrideEdit,
      kind: "rejected",
      error: failure,
    };
  } else if (next.overrideEdit?.kind === "unsent") {
    next.overrideEdit = {
      kind: "unsent",
      changes: { ...write.change.changes, ...next.overrideEdit.changes },
    };
  }
  const rejected = rejectedWrite(state, editorId, current, next, desired);
  const flushed = flushFields(rejected.state, editorId);
  return {
    state: flushed.state,
    effects: [...rejected.effects, ...flushed.effects],
  };
}

function fieldResult(
  state: DraftState,
  current: EditorState,
  { editorId, id, error }: Extract<DraftEvent, { type: "write-result" }>,
): DraftResult {
  if (!current.sync.title.pending.includes(id))
    throw new Error("Unknown field result: " + id);
  const { sync, superseded } = settleField(current.sync.title, id, error);
  const next = { ...current, sync: { title: sync } };
  if (current.remote.kind !== "present" || superseded)
    return { state: replaceEditor(state, editorId, next), effects: [] };
  if (error === undefined)
    return flushFields(replaceEditor(state, editorId, next), editorId);
  if (!isPresentEditing(current))
    throw new Error("Settings rejection requires an editing draft");
  return rejectedWrite(state, editorId, current, next, current.desired);
}

function rejectedWrite(
  state: DraftState,
  editorId: EditorId,
  current: EditorState & {
    remote: Extract<Remote, { kind: "present" }>;
    desired: Extract<Desired, { kind: "editing" }>;
  },
  next: EditorState,
  desired: typeof current.desired,
): DraftResult {
  const effects: DraftEffect[] = [];
  const formVersion = current.formVersion + 1;
  next = {
    ...next,
    desired,
    formVersion,
    settingsErrorVersion: current.settingsErrorVersion + 1,
  };
  const updated = replaceEditor(state, editorId, next);
  effects.push(
    projectEffect(editorId, current.remote.tid, {
      ...getEditor(updated, editorId),
      desired,
    }),
  );
  return { state: updated, effects };
}

function afterLocalFormChange(
  state: DraftState,
  editorId: EditorId,
): DraftResult {
  const reconciled = reconcileCore(state, editorId);
  const flushed = flushFields(reconciled.state, editorId);
  const current = getEditor(flushed.state, editorId);
  if (!isPresentEditing(current)) return reconciled;
  const effects = [
    ...reconciled.effects,
    ...flushed.effects,
    projectEffect(editorId, current.remote.tid, current),
  ];
  return { state: flushed.state, effects };
}

function reconcileCore(state: DraftState, editorId: EditorId): DraftResult {
  const current = getEditor(state, editorId);

  switch (current.remote.kind) {
    case "absent":
      switch (current.desired.kind) {
        case "none":
          return { state, effects: [] };

        case "editing": {
          if (!state.metadata.projects.has(projectKeyOf(current.project))) {
            return current.createSchedule === null
              ? { state, effects: [] }
              : {
                  state: replaceEditor(state, editorId, {
                    ...current,
                    createSchedule: null,
                  }),
                  effects: cancelCreateEffect(current, editorId),
                };
          }
          if (
            !hasDraftContent({
              ...current.desired,
              hasText: current.hasText,
              overrides: editorOverrides(current),
              attachmentCount: current.attachmentCount,
            }) ||
            !editorSubmittable(state, editorId) ||
            current.createSchedule !== null
          ) {
            return { state, effects: [] };
          }
          const correlationId = compositionCorrelation(editorId);
          return {
            state: replaceEditor(state, editorId, {
              ...current,
              createSchedule: correlationId,
            }),
            effects: [
              {
                type: "schedule-create",
                editorId,
                correlationId,
                delayMs: CREATE_DELAY_MS,
              },
            ],
          };
        }

        default:
          return assertNever(current.desired);
      }

    case "creating":
    case "deleting":
      return { state, effects: [] };

    case "present":
      switch (current.desired.kind) {
        case "editing":
          return { state, effects: [] };

        case "none":
          return closePresentEditor(state, editorId, current, current.remote);

        default:
          return assertNever(current.desired);
      }

    default:
      return assertNever(current.remote);
  }
}

function closePresentEditor(
  state: DraftState,
  editorId: EditorId,
  current: EditorState,
  { tid, status }: Extract<Remote, { kind: "present" }>,
): DraftResult {
  if (status !== "pending") {
    return {
      state: removeEditor(state, editorId),
      effects: [{ type: "clear-task-draft", editorId, tid }],
    };
  }
  const next = replaceEditor(state, editorId, {
    ...current,
    remote: { kind: "deleting", tid },
    desired: { kind: "none" },
    attachmentCount: 0,
    createSchedule: null,
    hasText: false,
  });
  return {
    state: next,
    effects: [
      ...cancelCreateEffect(current, editorId),
      { type: "delete-task", editorId, tid },
    ],
  };
}

function cancelCreateEffect(
  current: EditorState,
  editorId: EditorId,
): DraftEffect[] {
  if (current.createSchedule === null) return [];
  return [
    {
      type: "cancel-create-schedule",
      editorId,
      correlationId: current.createSchedule,
    },
  ];
}

function projectEffect(
  editorId: EditorId,
  tid: number,
  current: Pick<
    EditorState,
    "observed" | "overrideEdit" | "selectionWrite" | "formVersion"
  > & {
    desired: EditableForm;
  },
): DraftEffect {
  const form = formOf(current.desired);
  if (form.entryPoint === null)
    throw new Error("Draft projection requires a resolved entry point");
  return {
    type: "project-draft",
    editorId,
    tid,
    form: {
      ...form,
      agent: current.observed.agent,
      entryPoint: form.entryPoint,
      overrides: editorOverrides(current),
    },
    formVersion: current.formVersion,
  };
}

function isPresentEditing(editor: EditorState): editor is EditorState & {
  desired: Extract<Desired, { kind: "editing" }>;
  remote: Extract<Remote, { kind: "present" }>;
} {
  return editor.desired.kind === "editing" && editor.remote.kind === "present";
}

function mergeObservedForm(
  desired: Exclude<Desired, { kind: "none" }>,
  sync: DraftSync,
  observed: DraftForm,
  observation: TaskObservation,
): { form: EditableForm; sync: DraftSync } {
  const form = formOf(desired);
  const next = { ...sync };
  const title = observation.title;
  if (title !== undefined) {
    if (sync.title.rejected !== null) {
      next.title = fieldSync(title);
      form.title = title;
    } else {
      const [updated, value] = observeField(
        sync.title,
        desired.title,
        title,
        observed.title,
        false,
      );
      next.title = updated;
      form.title = value;
    }
  }

  return { form, sync: next };
}

function mergeObservedBaseline(
  observed: DraftForm,
  observation: TaskObservation,
): DraftForm {
  return {
    title: observation.title ?? observed.title,
    overrides:
      observation.overrides !== undefined &&
      !equalOverrides(observation.overrides, observed.overrides)
        ? observation.overrides
        : observed.overrides,
    entryPoint: hasOwnProperty(observation, "entryPoint")
      ? observation.entryPoint!
      : observed.entryPoint,
    agent: hasOwnProperty(observation, "agent")
      ? observation.agent!
      : observed.agent,
  };
}

function hasObservedFormFields(observation: TaskObservation): boolean {
  return (
    hasOwnProperty(observation, "entryPoint") ||
    hasOwnProperty(observation, "agent") ||
    observation.title !== undefined ||
    observation.overrides !== undefined
  );
}

function assertObservedFormFieldTypes(observation: TaskObservation): void {
  assertObservedFormFieldType(observation, "entryPoint");
  assertObservedFormFieldType(observation, "agent");
  assertObservedFormFieldType(observation, "title");
}

function assertObservedFormFieldType(
  observation: TaskObservation,
  field: Exclude<keyof DraftForm, "overrides">,
): void {
  if (
    hasOwnProperty(observation, field) &&
    typeof observation[field] !== "string"
  ) {
    throw new Error("Observed form field " + field + " must be a string");
  }
}

function assertObservedActivityFactTypes(observation: TaskObservation): void {
  if (
    hasOwnProperty(observation, "status") &&
    typeof observation.status !== "string"
  )
    throw new Error("Observed activity field status must be a string");
  assertObservedActivityFactType(observation, "alive");
  assertObservedActivityFactType(observation, "isProcessing");
  assertObservedActivityFactType(observation, "hasMessages");
}

function assertObservedActivityFactType(
  observation: TaskObservation,
  field: "alive" | "isProcessing" | "hasMessages",
): void {
  if (
    hasOwnProperty(observation, field) &&
    typeof observation[field] !== "boolean"
  ) {
    throw new Error("Observed activity field " + field + " must be a boolean");
  }
}

function hasOwnProperty(value: object, field: PropertyKey): boolean {
  return Object.prototype.hasOwnProperty.call(value, field);
}

function isActiveSnapshot(snapshot: PersistedSnapshot): boolean {
  return snapshot.active || snapshot.processing || snapshot.hasMessages;
}

export function isActiveObservation(observation: TaskObservation): boolean {
  return (
    (hasOwnProperty(observation, "status") &&
      observation.status !== "pending") ||
    (hasOwnProperty(observation, "alive") && observation.alive === true) ||
    (hasOwnProperty(observation, "isProcessing") &&
      observation.isProcessing === true) ||
    (hasOwnProperty(observation, "hasMessages") &&
      observation.hasMessages === true)
  );
}

function assertPersistedSnapshot(
  snapshot: unknown,
): asserts snapshot is PersistedSnapshot {
  if (typeof snapshot !== "object" || snapshot === null) {
    throw new Error("Persisted task snapshot must be complete");
  }

  const candidate = snapshot as Record<string, unknown>;
  assertPersistedSnapshotOwnProperties(candidate);
  assertTaskId(candidate.tid);
  if (
    typeof candidate.title !== "string" ||
    typeof candidate.overrides !== "object" ||
    candidate.overrides === null ||
    typeof candidate.entryPoint !== "string" ||
    (candidate.agent !== null && typeof candidate.agent !== "string") ||
    typeof candidate.active !== "boolean" ||
    typeof candidate.processing !== "boolean" ||
    typeof candidate.hasMessages !== "boolean"
  ) {
    throw new Error("Persisted task snapshot must be complete");
  }

  assertPendingSnapshot(candidate as unknown as PersistedSnapshot);
}

function assertPersistedSnapshotOwnProperties(snapshot: object): void {
  for (const field of PERSISTED_SNAPSHOT_FIELDS) {
    if (!hasOwnProperty(snapshot, field)) {
      throw new Error("Persisted task snapshot must be complete");
    }
  }
}

function assertTaskId(tid: unknown): asserts tid is number {
  if (
    typeof tid !== "number" ||
    !Number.isInteger(tid) ||
    tid <= 0 ||
    tid > MAX_TASK_ID
  ) {
    throw new Error("Task ID must be a positive signed 32-bit integer");
  }
}

function assertPendingSnapshot(snapshot: PersistedSnapshot): void {
  if (isActiveSnapshot(snapshot)) {
    throw new Error("Only a pending task can be opened as a draft");
  }
}

export function hasDraftTitle(title: string): boolean {
  return title !== "";
}

export function hasDraftContent({
  hasText,
  title,
  overrides,
  attachmentCount,
}: Pick<DraftForm, "title" | "overrides"> & {
  attachmentCount: number;
  hasText: boolean;
}): boolean {
  return (
    hasText ||
    attachmentCount > 0 ||
    hasDraftTitle(title) ||
    Object.keys(overrides).length !== 0
  );
}

function compositionCorrelation(editorId: EditorId): DraftId {
  const prefix = "composition:";
  const correlationId = editorId.slice(prefix.length);
  if (!editorId.startsWith(prefix) || correlationId.trim() === "") {
    throw new Error("A composition editor requires a browser UUID");
  }
  return correlationId;
}

function assertTidUnowned(state: DraftState, tid: number): void {
  for (const editor of Object.values(state.editors)) {
    if (
      (editor.remote.kind === "present" || editor.remote.kind === "deleting") &&
      editor.remote.tid === tid
    ) {
      throw new Error(`Task ID is already owned by another editor: ${tid}`);
    }
  }
}

function insertEditor(
  state: DraftState,
  editorId: EditorId,
  value: EditorState,
): DraftState {
  if (state.editors[editorId])
    throw new Error("Duplicate draft editor: " + editorId);
  return { ...state, editors: { ...state.editors, [editorId]: value } };
}

function clearPoolOverrideEdit(
  state: DraftState,
  editor: EditorState,
): EditorState {
  if (!editor.overrideEdit) return editor;
  const agent =
    editor.remote.kind === "absent"
      ? selectionView(state, editor).agent
      : editor.observed.agent;
  return namesPool(state, agent)
    ? { ...editor, overrideEdit: undefined }
    : editor;
}

function replaceEditor(
  state: DraftState,
  editorId: EditorId,
  value: EditorState,
): DraftState {
  return {
    ...state,
    editors: {
      ...state.editors,
      [editorId]: clearPoolOverrideEdit(state, value),
    },
  };
}

function removeEditor(state: DraftState, editorId: EditorId): DraftState {
  const { [editorId]: _removed, ...editors } = state.editors;
  return { ...state, editors };
}

function formOf(form: EditableForm): EditableForm {
  return {
    title: form.title,
    entryPoint: form.entryPoint,
  };
}
