import checkIcon from "../icons/check.svg?raw";
import closeIcon from "../icons/close.svg?raw";
import { useOverlay } from "../overlay";
import { TaskOrigin } from "./TaskOrigin";
import type { ComponentChildren, Ref } from "preact";
import { useId, useState } from "preact/hooks";
import editIcon from "../icons/edit-14.svg?raw";
import type { SessionInfo, TaskState } from "../types";
import { useDevMode } from "../devMode";
import { ContextMeter } from "./ContextMeter";
import { SourceView } from "./SourceView";
import type { CompactOperation, TaskCatalogRow } from "../protocol";
import { McpServerList, type McpControls } from "./McpServerList";
import type { McpStatusSnapshot } from "../generated/protocol";
import { CompactAction } from "./CompactAction";
import { formatBytes } from "../lib/formatBytes";
import { useCopyFeedback } from "./CopyButton";

export function TaskId({ tid }: { tid: number }) {
  return <CopyId value={String(tid)} label={`#${tid}`} title="Copy task ID" />;
}

function CopyId({
  value,
  label = value,
  title,
}: {
  value: string;
  label?: string;
  title: string;
}) {
  const { copied, copyFailed, onClick } = useCopyFeedback(value);
  return (
    <button
      type="button"
      class="task-bar-id"
      onClick={onClick}
      title={copyFailed ? "Copy failed" : copied ? "Copied!" : title}
    >
      <span>{label}</span>
      {copied && (
        <span
          class="action-icon"
          aria-hidden="true"
          dangerouslySetInnerHTML={{ __html: checkIcon }}
        />
      )}
    </button>
  );
}

interface Props {
  tid?: number;
  createdByTid?: number;
  settings?: ComponentChildren;
  settingsUnavailable?: string;
  showAgentPicker?: boolean;
  showTypePicker?: boolean;
  panelRef: Ref<HTMLElement>;
  title: string;
  /** The unsaved title while the title is being edited, null otherwise. */
  titleDraft: string | null;
  titleSavePending: boolean;
  onTitleDraftChange: (draft: string | null) => void;
  titleInputRef: Ref<HTMLInputElement>;
  onSetTitle?: (title: string) => void;
  agentName?: string;
  agentDisplayName?: string;
  poolAgentLabel?: string;
  taskType?: string;
  entryPoint?: string;
  sessionInfo?: SessionInfo | null;
  model?: string | null;
  diskUsage?: TaskState["diskUsage"];
  diskCleanup?: TaskState["diskCleanup"];
  canRequestCleanup?: boolean;
  onRequestCleanup?: () => void;
  mcpStatus?: McpStatusSnapshot | null;
  mcpControls?: McpControls;
  agent_session_id?: TaskCatalogRow["agent_session_id"];
  livePermissionMode?: string;
  cost?: number;
  contextUsage?: TaskState["contextUsage"];
  createdAt?: number;
  lastActive?: number;
  mobileAction: ComponentChildren;
  alive?: boolean;
  paused?: boolean;
  compact?: CompactOperation;
  onCompact?: (instructions: string) => void;
  onClose: () => void;
}

export function TaskPanel({
  tid,
  createdByTid,
  settings,
  settingsUnavailable,
  showAgentPicker,
  showTypePicker,
  panelRef,
  title,
  titleDraft,
  titleSavePending,
  onTitleDraftChange,
  titleInputRef,
  onSetTitle,
  agentName,
  agentDisplayName,
  poolAgentLabel,
  taskType,
  entryPoint,
  sessionInfo,
  model,
  diskUsage,
  diskCleanup,
  canRequestCleanup,
  onRequestCleanup,
  mcpStatus,
  mcpControls,
  agent_session_id,
  livePermissionMode,
  cost,
  contextUsage,
  createdAt,
  lastActive,
  mobileAction,
  alive,
  paused,
  compact,
  onCompact,
  onClose,
}: Props) {
  const initMcp = sessionInfo?.mcp_servers;
  const showMcp = !!(mcpStatus || initMcp?.length || mcpControls?.canRefresh);
  const overlayRef = useOverlay();
  const titleInputId = useId();
  const compactStripId = useId();
  const devMode = useDevMode();
  const [sourceOpen, setSourceOpen] = useState(false);
  const disk = diskUsage?.view;
  const usage = alive && tid !== undefined ? contextUsage : undefined;
  const [focusOpen, setFocusOpen] = useState(false);
  const [focusDraft, setFocusDraft] = useState("");
  const compactReady = !paused && compact?.ready;
  const compactReason = paused
    ? "Task is paused"
    : alive
      ? "Available when the agent is idle"
      : "Available while the task is running";
  const submitCompact =
    onCompact &&
    ((instructions: string) => {
      onCompact(instructions);
      onClose();
    });
  return (
    <section ref={panelRef} class="task-panel" aria-label="Task details">
      <header ref={overlayRef}>
        <div class="task-panel-header-row">
          {tid === undefined ? (
            <span class="task-panel-heading">Draft</span>
          ) : (
            <>
              <span class="task-panel-heading">Task</span>
              <TaskId tid={tid} />
            </>
          )}
          <div class="task-panel-header-actions">
            {usage && (
              <ContextMeter
                usedTokens={usage.usedTokens}
                contextWindow={usage.contextWindow}
                autoCompactTokens={usage.autoCompactTokens}
                sourceToggle={{
                  open: sourceOpen,
                  onToggle: () => {
                    setSourceOpen(!sourceOpen);
                  },
                }}
              />
            )}
            {compact && submitCompact && (
              <button
                type="button"
                class="task-panel-compact-button"
                disabled={!compactReady}
                title={compactReady ? undefined : compactReason}
                aria-expanded={compact.instructions ? focusOpen : undefined}
                aria-controls={
                  compact.instructions && focusOpen ? compactStripId : undefined
                }
                onClick={() => {
                  if (compact.instructions) setFocusOpen(!focusOpen);
                  else submitCompact("");
                }}
              >
                Compact
              </button>
            )}
            {mobileAction && (
              <div class="task-panel-mobile-action">{mobileAction}</div>
            )}
          </div>
          <button
            class="close-btn"
            type="button"
            onClick={onClose}
            aria-label="Close task details"
          >
            <span
              class="action-icon"
              aria-hidden="true"
              dangerouslySetInnerHTML={{ __html: closeIcon }}
            />
          </button>
        </div>
        {devMode && sourceOpen && usage && tid !== undefined && (
          <SourceView
            tid={tid}
            msg={{
              id: "context-usage",
              type: "system",
              content: [],
              rawSource: usage.event,
              seq: usage.seq,
            }}
          />
        )}
        {compact && submitCompact && compact.instructions && focusOpen && (
          <CompactAction
            id={compactStripId}
            draft={focusDraft}
            onDraftChange={setFocusDraft}
            onCompact={submitCompact}
            disabled={!compactReady}
          />
        )}
      </header>
      <div class="task-panel-body">
        {(onSetTitle || createdByTid !== undefined) && (
          <section class="task-panel-section">
            <h3>General</h3>
            {onSetTitle &&
              (titleDraft === null ? (
                <div class="task-panel-row task-panel-title">
                  <span>Title</span>
                  <div class="task-panel-title-control">
                    <span>{title}</span>
                    <button
                      type="button"
                      class="msg-action-btn"
                      onClick={() => {
                        onTitleDraftChange(title);
                      }}
                      aria-label="Edit title"
                      title="Edit title"
                    >
                      <span
                        class="action-icon"
                        dangerouslySetInnerHTML={{ __html: editIcon }}
                      />
                    </button>
                  </div>
                </div>
              ) : (
                <form
                  class="task-panel-row task-panel-title"
                  onSubmit={(event) => {
                    event.preventDefault();
                    if (!titleSavePending) onSetTitle(titleDraft);
                  }}
                >
                  <label for={titleInputId}>Title</label>
                  <div class="task-panel-title-control">
                    <input
                      id={titleInputId}
                      ref={titleInputRef}
                      class="text-input"
                      type="text"
                      value={titleDraft}
                      title={titleDraft || undefined}
                      onInput={(event) => {
                        onTitleDraftChange(event.currentTarget.value);
                      }}
                    />
                    <button
                      type="submit"
                      class="btn"
                      disabled={titleSavePending}
                    >
                      {titleSavePending ? "Saving…" : "Save"}
                    </button>
                    <button
                      type="button"
                      class="btn"
                      onClick={() => {
                        onTitleDraftChange(null);
                      }}
                    >
                      Cancel
                    </button>
                  </div>
                </form>
              ))}
            {createdByTid !== undefined && (
              <TaskOrigin creatorTid={createdByTid} />
            )}
          </section>
        )}
        {settings}
        <section class="task-panel-section">
          <h3>Info</h3>
          <dl class="task-panel-info">
            {agentName && (poolAgentLabel || !showAgentPicker) && (
              <div class="task-panel-row">
                <dt>Agent</dt>
                <dd>
                  {poolAgentLabel ?? agentName}
                  {!poolAgentLabel &&
                    agentDisplayName &&
                    agentDisplayName.toLowerCase() !==
                      agentName.toLowerCase() &&
                    ` (${agentDisplayName})`}
                  {settingsUnavailable && (
                    <p class="task-settings-note">{settingsUnavailable}</p>
                  )}
                </dd>
              </div>
            )}
            {taskType && !showTypePicker && (
              <div class="task-panel-row">
                <dt>Type</dt>
                <dd>{taskType}</dd>
              </div>
            )}
            {entryPoint && (
              <div class="task-panel-row">
                <dt>Entry point</dt>
                <dd>{entryPoint}</dd>
              </div>
            )}
            {model && (
              <div class="task-panel-row">
                <dt>Model</dt>
                <dd>{model}</dd>
              </div>
            )}
            {agent_session_id && (
              <div class="task-panel-row">
                <dt>Session ID</dt>
                <dd>
                  <CopyId value={agent_session_id} title="Copy session ID" />
                </dd>
              </div>
            )}
            {cost !== undefined && (
              <div class="task-panel-row">
                <dt>Cost</dt>
                <dd>${cost.toFixed(4)}</dd>
              </div>
            )}
            {createdAt !== undefined && (
              <div class="task-panel-row">
                <dt>Created</dt>
                <dd>{new Date(createdAt).toLocaleString()}</dd>
              </div>
            )}
            {lastActive !== undefined && (
              <div class="task-panel-row">
                <dt>Last active</dt>
                <dd>{new Date(lastActive).toLocaleString()}</dd>
              </div>
            )}
            {onRequestCleanup && (
              <div class="task-panel-row">
                <dt>Disk usage</dt>
                <dd>
                  {diskUsage?.error ? (
                    <p class="task-settings-note">{diskUsage.error}</p>
                  ) : disk ? (
                    <>
                      <div class="task-panel-disk-summary">
                        <span>{formatBytes(disk.total_bytes)}</span>
                        <button
                          type="button"
                          class="task-panel-compact-button"
                          disabled={!canRequestCleanup || diskCleanup?.pending}
                          title={
                            canRequestCleanup
                              ? undefined
                              : paused
                                ? "Task is paused"
                                : "Available when the task can accept a cleanup turn"
                          }
                          onClick={onRequestCleanup}
                        >
                          {diskCleanup?.pending
                            ? "Requesting…"
                            : "Request cleanup"}
                        </button>
                      </div>
                      <details class="task-panel-disk-breakdown">
                        <summary>Breakdown</summary>
                        <table>
                          <thead>
                            <tr>
                              <th scope="col">Category</th>
                              <th scope="col">Size</th>
                            </tr>
                          </thead>
                          <tbody>
                            <tr>
                              <th scope="row">
                                Task directory
                                {disk.absent.includes("task") && " · absent"}
                                <small>{disk.task_dir}</small>
                              </th>
                              <td>{formatBytes(disk.task_bytes)}</td>
                            </tr>
                            <tr>
                              <th scope="row">
                                Task temp
                                {disk.absent.includes("temporary") &&
                                  " · absent"}
                                <small>{disk.temporary_dir}</small>
                              </th>
                              <td>{formatBytes(disk.temporary_bytes)}</td>
                            </tr>
                            <tr>
                              <th scope="row">
                                Shared temp
                                {disk.shared_temporary_bytes === null && (
                                  <small>
                                    Measured only while the task runs
                                  </small>
                                )}
                              </th>
                              <td>
                                {disk.shared_temporary_bytes === null
                                  ? "—"
                                  : formatBytes(disk.shared_temporary_bytes)}
                              </td>
                            </tr>
                            <tr>
                              <th scope="row">
                                Cleanup candidates{" "}
                                <small>
                                  {disk.candidate_count}{" "}
                                  {disk.candidate_count === 1
                                    ? "path"
                                    : "paths"}
                                </small>
                              </th>
                              <td>{formatBytes(disk.candidate_bytes)}</td>
                            </tr>
                            {disk.largest_closure && (
                              <tr>
                                <th scope="row">
                                  Largest Nix closure
                                  <small>
                                    {disk.largest_closure.store_path}
                                  </small>
                                  <small>
                                    {disk.largest_closure.link_count}{" "}
                                    {disk.largest_closure.link_count === 1
                                      ? "link"
                                      : "links"}
                                    {disk.closure_count > 1 &&
                                      ` and ${disk.closure_count - 1} more closures`}
                                  </small>
                                </th>
                                <td>
                                  {formatBytes(disk.largest_closure.bytes)}
                                </td>
                              </tr>
                            )}
                            {disk.unmeasured_count > 0 && (
                              <tr>
                                <th scope="row">
                                  Unmeasured paths{" "}
                                  <small>
                                    {disk.unmeasured_count}{" "}
                                    {disk.unmeasured_count === 1
                                      ? "path"
                                      : "paths"}
                                  </small>
                                </th>
                                <td>—</td>
                              </tr>
                            )}
                          </tbody>
                        </table>
                      </details>
                    </>
                  ) : (
                    "Measuring…"
                  )}
                  {diskCleanup?.error && (
                    <p class="task-settings-note">{diskCleanup.error}</p>
                  )}
                </dd>
              </div>
            )}
          </dl>
          {(sessionInfo || showMcp) && (
            <details>
              <summary>Session</summary>
              <dl class="task-panel-info task-panel-details">
                {sessionInfo?.version && (
                  <div class="task-panel-row">
                    <dt>Version</dt>
                    <dd>{sessionInfo.version}</dd>
                  </div>
                )}
                {sessionInfo && (
                  <div class="task-panel-row">
                    <dt>Directory</dt>
                    <dd>{sessionInfo.cwd}</dd>
                  </div>
                )}
                {sessionInfo && (
                  <div class="task-panel-row">
                    <dt>Permissions</dt>
                    <dd>{livePermissionMode ?? sessionInfo.permission_mode}</dd>
                  </div>
                )}
                {sessionInfo?.api_key_source && (
                  <div class="task-panel-row">
                    <dt>API Key</dt>
                    <dd>{sessionInfo.api_key_source}</dd>
                  </div>
                )}
                {sessionInfo?.fast_mode_state &&
                  sessionInfo.fast_mode_state !== "off" && (
                    <div class="task-panel-row">
                      <dt>Fast mode</dt>
                      <dd>{sessionInfo.fast_mode_state}</dd>
                    </div>
                  )}
                {!!sessionInfo?.tools.length && (
                  <div class="task-panel-row">
                    <dt>Tools ({sessionInfo.tools.length})</dt>
                    <dd>{sessionInfo.tools.join(", ")}</dd>
                  </div>
                )}
                {sessionInfo?.skills && sessionInfo.skills.length > 0 && (
                  <div class="task-panel-row">
                    <dt>Skills</dt>
                    <dd>{sessionInfo.skills.join(", ")}</dd>
                  </div>
                )}
                {showMcp && (
                  <div class="task-panel-row">
                    <dt>MCP</dt>
                    <dd>
                      <McpServerList
                        servers={initMcp ?? []}
                        showSessionStart={!!initMcp?.length}
                        snapshot={mcpStatus}
                        controls={mcpControls}
                      />
                    </dd>
                  </div>
                )}
                {sessionInfo?.agents && sessionInfo.agents.length > 0 && (
                  <div class="task-panel-row">
                    <dt>Agents</dt>
                    <dd>
                      <pre class="detail-json">
                        {JSON.stringify(sessionInfo.agents, null, 2)}
                      </pre>
                    </dd>
                  </div>
                )}
                {sessionInfo?.plugins && sessionInfo.plugins.length > 0 && (
                  <div class="task-panel-row">
                    <dt>Plugins</dt>
                    <dd>
                      <pre class="detail-json">
                        {JSON.stringify(sessionInfo.plugins, null, 2)}
                      </pre>
                    </dd>
                  </div>
                )}
              </dl>
            </details>
          )}
        </section>
      </div>
    </section>
  );
}
