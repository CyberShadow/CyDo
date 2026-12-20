import type { RefObject } from "preact";
import type { DraftImageUploads } from "../draftImageUploads";
import { TaskInputBox } from "./TaskInputBox";
import { useEffect, useState } from "preact/hooks";
import type { ServerAgenticConfigUi } from "../generated/protocol";
import {
  highlightClass,
  renderHighlightedSource,
  useHighlight,
} from "../highlight";
import closeIcon from "../icons/close-14.svg?raw";
import { Modal } from "../overlay";
import type { Notice } from "../protocol";
import { settingsTarget } from "../settingsTarget";
import type { AgentInfoEntry, LiveTaskManager } from "../useSessionManager";
import { useTaskIndex } from "../useTaskStore";
import { AgentPicker } from "./AgentPicker";
import { CodePre } from "./CopyButton";
import { liveFileUrl } from "./file-preview/LiveFilePreview";
import { NoticeBar } from "./NoticeBar";

interface Props {
  config: ServerAgenticConfigUi;
  agentChoice: string | undefined;
  retargetAttempt: RefObject<{ tid: number; agent: string; id: string } | null>;
  onAgentChoice: (agent: string) => void;
  fileChoice: string | undefined;
  onFileChoice: (file: string) => void;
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
            Set <code class="inline-code">ui.agentic_config: true</code> in{" "}
            <code class="inline-code">{props.config.config_path}</code> to view
            and change CyDo’s configuration here. If the file is missing, run{" "}
            <code class="inline-code">cydo init</code> first.
          </p>
        )}
      </div>
    </Modal>
  );
}

function SettingsContent({
  config,
  agentChoice,
  retargetAttempt,
  onAgentChoice,
  fileChoice,
  onFileChoice,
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
  const tasks = useTaskIndex("settings");
  const allowedAgents = settingsEntryPoint?.allowed_agents;
  const agent =
    agentChoice !== undefined && allowedAgents?.includes(agentChoice)
      ? agentChoice
      : settingsEntryPoint?.default_agent;
  const selection =
    tasksLoaded && agent && allowedAgents?.includes(agent)
      ? settingsTarget(tasks.values(), config, agent)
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
    fileChoice && config.files.includes(fileChoice)
      ? fileChoice
      : config.files[0];
  const noticeKey = file === "config.yaml" ? "config" : "task-types";
  const notice = notices[noticeKey];
  const error = createError ?? retargetError ?? settingsEntryPoint?.agent_error;
  if (settingsEntryPoint === null)
    return (
      <p>
        The configure entry point is unavailable for the CyDo configuration
        workspace. Check <code class="inline-code">task-types.yaml</code>.
      </p>
    );

  return (
    <>
      <div class="tabs">
        {config.files.map((name) => (
          <button
            key={name}
            type="button"
            class={file === name ? "active" : ""}
            onClick={() => {
              onFileChoice(name);
            }}
          >
            <span class="tool-subtitle-path">{name}</span>
          </button>
        ))}
      </div>
      {notice && <NoticeBar notices={{ [noticeKey]: notice }} />}
      {target && file ? (
        <SettingsFile
          key={JSON.stringify([target.tid, target.agentName, file])}
          url={liveFileUrl(target.tid, `${config.project_path}/${file}`)}
          config={config}
          notice={notice}
        />
      ) : (
        !error && <p role="status">Preparing…</p>
      )}
      <p class="task-settings-note">
        Ask an agent to change CyDo’s configuration.
      </p>
      <div class="task-panel-row task-settings-field">
        <label class="task-settings-label" for="settings-agent">
          Agent
        </label>
        <AgentPicker
          id="settings-agent"
          className="text-input"
          agents={agents.filter(({ name }) => allowedAgents?.includes(name))}
          selected={agent ?? ""}
          onChange={(name) => {
            retargetAttempt.current = null;
            clearSettingsCreateError();
            onAgentChoice(name);
          }}
        />
      </div>
      {target && (
        <TaskInputBox
          key={target.uuid}
          uuid={target.uuid}
          tid={target.tid}
          heicConversion={heicConversion}
          getHeicConversion={getHeicConversion}
          ordinaryDraftStore={ordinaryDraftStore}
          draftImageUploads={draftImageUploads}
          onSaveDraft={saveDraft}
          onSend={(uuid, text, images) => {
            if (!send(uuid, text, images)) return false;
            onClose();
            onNavigateToTask(target.tid);
            return true;
          }}
        />
      )}
      {error && (
        <p class="task-settings-note task-settings-error" role="alert">
          {error}
        </p>
      )}
    </>
  );
}

function SettingsFile({
  url,
  config,
  notice,
}: {
  url: string;
  config: ServerAgenticConfigUi;
  notice?: Notice;
}) {
  const [result, setResult] = useState<{ text: string } | { error: string }>();
  useEffect(() => {
    const controller = new AbortController();
    async function read() {
      const response = await fetch(url, {
        signal: controller.signal,
        cache: "no-store",
      });
      const text = await response.text();
      return response.ok
        ? { text }
        : { error: response.status === 404 ? "Not created yet" : text };
    }
    void read().then(
      (value) => {
        if (!controller.signal.aborted) setResult(value);
      },
      (error: unknown) => {
        if (!controller.signal.aborted) setResult({ error: String(error) });
      },
    );
    return () => {
      controller.abort();
    };
  }, [url, config, notice]);
  const text = result && "text" in result ? result.text : "";
  const { tokens, pending } = useHighlight(text, "yaml");
  if (!result) return <p role="status">Preparing…</p>;
  if ("error" in result) return <p>{result.error}</p>;
  return (
    <CodePre class={highlightClass(pending, "write-content")} copyText={text}>
      <code>{renderHighlightedSource(text, tokens)}</code>
    </CodePre>
  );
}
