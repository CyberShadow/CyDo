import type { RefObject } from "preact";
import type { DraftImageUploads } from "../draftImageUploads";
import { TaskInputBox } from "./TaskInputBox";
import { useCallback, useEffect, useRef, useState } from "preact/hooks";
import type { StateUpdater } from "preact/hooks";
import type { ServerConfigEditorUi } from "../generated/protocol";
import {
  highlightClass,
  renderHighlightedSource,
  useHighlight,
} from "../highlight";
import closeIcon from "../icons/close-14.svg?raw";
import { Modal } from "../overlay";
import type { Notice } from "../protocol";
import { settingsSessionAgent, settingsTarget } from "../settingsTarget";
import type { AgentInfoEntry, LiveTaskManager } from "../useSessionManager";
import { useTaskIndex } from "../useTaskStore";
import { AgentPicker } from "./AgentPicker";
import { CopyButton } from "./CopyButton";
import { EditButton } from "./EditButton";
import { liveFileUrl } from "./file-preview/LiveFilePreview";
import { NoticeBar } from "./NoticeBar";
import { TaskLink } from "./TaskLink";

interface SettingsEdit {
  kind: "edit";
  url: string;
  file: string;
  tid: number;
  text: string;
  etag: string | null;
  saving?: boolean;
  error?: string;
  previewRevision?: symbol;
}

export type SettingsFileEdit =
  | SettingsEdit
  | { kind: "saved"; tid: number; file: string; previewRevision: symbol };

interface Props {
  config: ServerConfigEditorUi;
  agentChoice: string | undefined;
  retargetAttempt: RefObject<{ tid: number; agent: string; id: string } | null>;
  onAgentChoice: (agent: string) => void;
  fileChoice: string | undefined;
  onFileChoice: (file: string) => void;
  fileEdit?: SettingsFileEdit;
  onEdit: (edit: StateUpdater<SettingsFileEdit | undefined>) => void;
  onClose: () => void;
  onNavigateToTask: (tid: number) => void;
  draftImageUploads: DraftImageUploads;
  agents: readonly AgentInfoEntry[];
  notices: Record<string, Notice>;
  manager: Pick<
    LiveTaskManager,
    | "settingsEntryPoint"
    | "tasksLoaded"
    | "createSettingsDraft"
    | "settingsCreatePending"
    | "settingsCreateError"
    | "clearSettingsCreateError"
    | "onExistingAgentChange"
    | "taskSettings"
    | "send"
    | "saveDraft"
    | "ordinaryDraftStore"
    | "heicConversion"
    | "getHeicConversion"
  >;
}

async function settingsHttpError(response: Response) {
  const body = await response.text();
  return body.trim()
    ? body
    : `Settings request failed (HTTP ${response.status}).`;
}

export function SettingsDialog(props: Props) {
  return (
    <Modal
      class="settings-dialog-panel"
      aria-labelledby="settings-title"
      onClose={props.onClose}
    >
      <div class="modal-dialog-header">
        <span id="settings-title">Settings</span>
        <button
          class="close-btn"
          type="button"
          autofocus
          aria-label="Close"
          onClick={props.onClose}
        >
          <span
            class="action-icon"
            aria-hidden="true"
            dangerouslySetInnerHTML={{ __html: closeIcon }}
          />
        </button>
      </div>
      <div class="settings-dialog">
        {props.config.enabled ? (
          <SettingsContent {...props} />
        ) : (
          <p>
            Set <code class="inline-code">ui.config_editor: true</code> in{" "}
            <code class="inline-code">{props.config.config_path}</code> to view
            and change CyDo’s configuration here. If the file is missing, run{" "}
            <code class="inline-code">cydo init</code> first.
          </p>
        )}
      </div>
    </Modal>
  );
}

function configNoticeKey(file: string | undefined) {
  return file === "config.yaml" ? "config" : "task-types";
}

function SettingsContent({
  config,
  agentChoice,
  retargetAttempt,
  onAgentChoice,
  fileChoice,
  onFileChoice,
  fileEdit,
  onEdit,
  agents,
  notices,
  onClose,
  onNavigateToTask,
  draftImageUploads,
  manager: {
    settingsEntryPoint,
    tasksLoaded,
    createSettingsDraft,
    settingsCreatePending,
    settingsCreateError,
    clearSettingsCreateError,
    onExistingAgentChange,
    taskSettings,
    send,
    saveDraft,
    ordinaryDraftStore,
    heicConversion,
    getHeicConversion,
  },
}: Props) {
  const edit = fileEdit?.kind === "edit" ? fileEdit : undefined;
  const focusEditor = useCallback((element: HTMLTextAreaElement | null) => {
    if (!element) return;
    element.focus();
    element.setSelectionRange(0, 0);
    element.scrollTop = 0;
  }, []);
  const tasks = useTaskIndex("settings");
  const allowedAgents = settingsEntryPoint?.allowed_agents;
  const agent =
    agentChoice !== undefined && allowedAgents?.includes(agentChoice)
      ? agentChoice
      : (settingsSessionAgent(tasks.values(), config, allowedAgents ?? []) ??
        settingsEntryPoint?.default_agent);
  const selection =
    tasksLoaded && agent && allowedAgents?.includes(agent)
      ? settingsTarget(
          tasks.values(),
          config,
          agent,
          agents.find(({ name }) => name === agent)?.pool_members ?? [],
        )
      : undefined;
  const usable = selection?.action === "use" ? selection : undefined;
  const target = usable?.target;
  const retargetTid =
    selection?.action === "set-agent" ? selection.target.tid : undefined;
  const retargetEdit =
    retargetTid === undefined ? undefined : taskSettings.get(retargetTid)?.edit;
  const attempt = retargetAttempt.current;
  const matchingAttempt =
    attempt && attempt.tid === retargetTid && attempt.agent === agent
      ? attempt
      : null;
  const retargetPending = Boolean(retargetEdit?.agent.pending.length);
  const retargetError =
    matchingAttempt &&
    retargetEdit?.agentRefusalId === matchingAttempt.id &&
    retargetEdit.error?.field === "agent"
      ? retargetEdit.error.message
      : undefined;
  const needsCreate = selection?.action === "create";
  const hasTarget = selection !== undefined && !needsCreate;
  const createError =
    needsCreate && settingsCreateError && settingsCreateError.agent === agent
      ? settingsCreateError.message
      : undefined;
  useEffect(() => {
    if (edit) return;
    if (!matchingAttempt || (!retargetPending && !retargetError))
      retargetAttempt.current = null;
    if (
      settingsCreateError &&
      (hasTarget || settingsCreateError.agent !== agent)
    )
      clearSettingsCreateError();
    if (!agent) return;
    if (needsCreate && !settingsCreatePending && !createError)
      createSettingsDraft(agent);
    if (retargetTid !== undefined && !retargetPending && !retargetError) {
      const id = onExistingAgentChange(retargetTid, agent);
      if (id !== undefined)
        retargetAttempt.current = { tid: retargetTid, agent, id };
    }
  }, [
    edit,
    agent,
    matchingAttempt,
    needsCreate,
    hasTarget,
    settingsCreateError,
    clearSettingsCreateError,
    settingsCreatePending,
    createError,
    createSettingsDraft,
    retargetTid,
    retargetPending,
    retargetError,
    retargetAttempt,
    onExistingAgentChange,
  ]);

  const file =
    edit?.file ??
    (fileChoice && config.files.includes(fileChoice)
      ? fileChoice
      : config.files[0]);
  const filePath = file && `${config.project_path}/${file}`;
  const noticeKey = configNoticeKey(file);
  const notice = notices[noticeKey];
  const lastTarget = useRef<typeof target>();
  if (!edit && target) lastTarget.current = target;
  const previous = lastTarget.current;
  const composerTarget =
    previous && tasks.has(previous.uuid) ? previous : undefined;
  const readyComposerTarget =
    target &&
    !settingsCreatePending &&
    !taskSettings.get(target.tid)?.edit.agent.pending.length
      ? target
      : undefined;
  // The target supplies a sandbox for the read. The file and reload triggers
  // determine when to read, even if a different sandbox becomes available.
  const recoveryUrl = edit?.previewRevision ? edit.url : undefined;
  const canRead = previous !== undefined || recoveryUrl !== undefined;
  const lastPreviewRevision = useRef<symbol>();
  if (fileEdit?.previewRevision)
    lastPreviewRevision.current = fileEdit.previewRevision;
  const previewRevision = lastPreviewRevision.current;
  const [fileRead, setFileRead] = useState<{
    path: string;
    previewRevision: symbol | undefined;
    result: SettingsFileResult;
  }>();
  useEffect(() => {
    const transport = lastTarget.current;
    if (!filePath) return;
    const url =
      recoveryUrl ?? (transport && liveFileUrl(transport.tid, filePath));
    if (!url) return;
    const controller = new AbortController();
    void readSettingsFile(url, controller.signal).then(
      (result) => {
        if (!controller.signal.aborted)
          setFileRead({ path: filePath, previewRevision, result });
      },
      (error: unknown) => {
        if (!controller.signal.aborted)
          setFileRead({
            path: filePath,
            previewRevision,
            result: { error: String(error) },
          });
      },
    );
    return () => {
      controller.abort();
    };
  }, [canRead, filePath, config, notice, previewRevision]);
  const result = fileRead?.path === filePath ? fileRead?.result : undefined;
  const error = createError ?? retargetError ?? settingsEntryPoint?.agent_error;
  const saveConfirmation = fileEdit?.kind === "saved" &&
    !notices[configNoticeKey(fileEdit.file)] && (
      <p class="task-settings-note" role="status">
        Saved. CyDo reloads it automatically; problems appear here.
        {(fileEdit.tid !== composerTarget?.tid || fileEdit.file !== file) && (
          <>
            {" "}
            <code>{fileEdit.file}</code>{" "}
            <TaskLink
              tid={fileEdit.tid}
              layout="chip"
              testId="settings-saved-task-link"
            />
          </>
        )}
      </p>
    );
  if (!edit && settingsEntryPoint === null)
    return (
      <>
        {saveConfirmation}
        <p>
          The configure entry point is unavailable for the CyDo configuration
          workspace. Check <code class="inline-code">task-types.yaml</code>.
        </p>
      </>
    );

  async function save() {
    if (!edit || edit.saving) return;
    const pending = { ...edit, saving: true, error: undefined };
    onEdit(pending);
    let outcome: SettingsFileEdit;
    let revision = edit.previewRevision;
    try {
      const headers = new Headers();
      if (edit.etag) headers.set("If-Match", edit.etag);
      else headers.set("If-None-Match", "*");
      const response = await fetch(edit.url, {
        method: "PUT",
        headers,
        body: edit.text,
      });
      if (response.status === 412) revision = Symbol();
      if (!response.ok) throw new Error(await settingsHttpError(response));
      outcome = {
        kind: "saved",
        tid: edit.tid,
        file: edit.file,
        previewRevision: Symbol(),
      };
    } catch (error) {
      outcome = {
        ...edit,
        saving: false,
        previewRevision: revision,
        error: error instanceof Error ? error.message : String(error),
      };
    }
    onEdit((current) => (current === pending ? outcome : current));
  }

  return (
    <>
      <div class="tabs">
        {config.files.map((name) => (
          <button
            key={name}
            type="button"
            class={file === name ? "active" : ""}
            disabled={Boolean(edit)}
            onClick={() => {
              onFileChoice(name);
            }}
          >
            <span class="tool-subtitle-path">{name}</span>
          </button>
        ))}
      </div>
      {notice && <NoticeBar notices={{ [noticeKey]: notice }} />}
      {edit ? (
        <textarea
          class="text-input edit-textarea raw-edit-textarea"
          aria-label={`Edit ${edit.file}`}
          value={edit.text}
          readOnly={edit.saving}
          ref={focusEditor}
          onInput={(event) => {
            onEdit({ ...edit, text: event.currentTarget.value });
          }}
          onKeyDown={(event) => {
            if (event.key === "Enter" && event.ctrlKey) {
              event.preventDefault();
              void save();
            }
          }}
        />
      ) : (
        <SettingsFile
          result={result}
          preparing={!error}
          editPending={fileRead?.previewRevision !== previewRevision}
          onEdit={
            file && filePath && composerTarget
              ? (text, etag) => {
                  onEdit({
                    kind: "edit",
                    url: liveFileUrl(composerTarget.tid, filePath),
                    file,
                    text,
                    etag,
                    tid: composerTarget.tid,
                  });
                }
              : undefined
          }
        />
      )}
      {edit ? (
        <div class="edit-actions">
          <button
            type="button"
            class="btn"
            disabled={edit.saving}
            onClick={() => {
              onEdit(undefined);
            }}
          >
            Cancel
          </button>
          <button
            type="button"
            class="btn"
            disabled={edit.saving}
            onClick={() => void save()}
          >
            Save
          </button>
        </div>
      ) : (
        <>
          {saveConfirmation}
          <p class="task-settings-note">
            Request a change in your own words, or ask a question about how CyDo
            is configured. An agent will help.
          </p>
          <AgentPicker
            id="settings-agent"
            ariaLabel="Agent"
            className="text-input"
            agents={agents.filter(({ name }) => allowedAgents?.includes(name))}
            selected={agent ?? ""}
            onChange={(name) => {
              retargetAttempt.current = null;
              clearSettingsCreateError();
              onAgentChoice(name);
            }}
          />
          {composerTarget && (
            <div class="settings-composer" inert={!readyComposerTarget}>
              <TaskInputBox
                key={composerTarget.uuid}
                uuid={composerTarget.uuid}
                tid={composerTarget.tid}
                heicConversion={heicConversion}
                getHeicConversion={getHeicConversion}
                ordinaryDraftStore={ordinaryDraftStore}
                draftImageUploads={draftImageUploads}
                onSaveDraft={saveDraft}
                onSend={(uuid, text, images) => {
                  if (!readyComposerTarget || !send(uuid, text, images))
                    return false;
                  onClose();
                  onNavigateToTask(readyComposerTarget.tid);
                  return true;
                }}
              />
            </div>
          )}
        </>
      )}
      {(edit ? edit.error : error) && (
        <p class="task-settings-note task-settings-error" role="alert">
          {edit ? edit.error : error}
        </p>
      )}
    </>
  );
}

type SettingsFileResult =
  | { text: string; etag: string }
  | { missing: true }
  | { error: string };

async function readSettingsFile(
  url: string,
  signal: AbortSignal,
): Promise<SettingsFileResult> {
  const response = await fetch(url, { signal, cache: "no-store" });
  if (response.status === 404) return { missing: true };
  if (!response.ok) return { error: await settingsHttpError(response) };
  const text = await response.text();
  const etag = response.headers.get("ETag");
  if (!etag || !response.headers.get("Content-Type")?.startsWith("text/plain"))
    return { error: "The configuration file could not be opened as text." };
  return { text, etag };
}

function SettingsFile({
  result,
  preparing,
  editPending,
  onEdit,
}: {
  result: SettingsFileResult | undefined;
  preparing: boolean;
  editPending: boolean;
  onEdit?: (text: string, etag: string | null) => void;
}) {
  const text = result && "text" in result ? result.text : "";
  const { tokens, pending } = useHighlight(text, "yaml");
  if (!result)
    return preparing ? (
      <div class="code-pre-wrap">
        <p role="status">Preparing…</p>
      </div>
    ) : null;
  if ("error" in result)
    return (
      <div class="code-pre-wrap">
        <p>{result.error}</p>
      </div>
    );
  return (
    <div class="code-pre-wrap">
      {"text" in result && <CopyButton text={text} />}
      {onEdit && (
        <EditButton
          title="Edit configuration file"
          disabled={editPending}
          onClick={() => {
            onEdit(text, "etag" in result ? result.etag : null);
          }}
        />
      )}
      {"missing" in result ? (
        <p>Not created yet</p>
      ) : (
        <pre class={highlightClass(pending, "write-content")}>
          <code>{renderHighlightedSource(text, tokens)}</code>
        </pre>
      )}
    </div>
  );
}
