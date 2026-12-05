import { historyBoundaryOf, nativeUuidAmbiguousOf } from "../historyBoundary";
import { Fragment, type RefObject } from "preact";
import { TaskLink } from "./TaskLink";
import { partitionTimeline } from "../lib/timeline";
import { ExtraFields } from "./ExtraFields";
import { memo } from "preact/compat";
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useMemo,
  useCallback,
} from "preact/hooks";
import type {
  DisplayMessage,
  Block,
  ItemEnrichment,
  UndoPending,
} from "../types";
import type { SubtaskEnd } from "../subtaskResultParent";
import type { AgnosticEvent, TurnEndReason } from "../protocol";
import {
  displayedSendContent,
  isPendingSend,
  outbox,
  type OutboxEntry,
} from "../outbox";
import { submissionIdentities } from "../userText";
import { hasAnsi, renderAnsi } from "../ansi";
import { ContextDisclosure } from "./ContextDisclosure";
import { AssistantMessage } from "./AssistantMessage";
import { UserImage, UserMessage } from "./UserMessage";
import { MessageBadges } from "./MessageBadges";
import { CopyButton, CodePre } from "./CopyButton";
import { useDevMode } from "../devMode";
import { Markdown } from "./Markdown";
import { encodeLinkLabelText } from "./MdastRenderer";
import { encodeMarkdownDestination } from "../lib/markdownSerialization";
import { TaskDiagnosticView } from "./TaskDiagnosticView";
import { ReplacementEventsContext, SourceView } from "./SourceView";
import { selectSystemUserMessageDisplay } from "../systemUserMessageDisplay";
import { StatusBand } from "./StatusBand";
import { UndoMenu, type UndoSelection } from "./UndoMenu";
import editIcon from "../icons/edit.svg?raw";
import viewSourceIcon from "../icons/view-source.svg?raw";
import forkIcon from "../icons/fork.svg?raw";
import undoIcon from "../icons/undo.svg?raw";
import undoFileRevertIcon from "../icons/undo-file-revert.svg?raw";
import sunIcon from "../icons/sun.svg?raw";
import checkIcon from "../icons/check.svg?raw";
import errorIcon from "../icons/error.svg?raw";
import { MessageBox } from "./MessageBox";
import closeIcon from "../icons/close.svg?raw";

import { HistoryWindowRow } from "./HistoryWindowRow";

interface Props {
  containerRef: RefObject<HTMLDivElement>;
  historyWindow?: Parameters<typeof HistoryWindowRow>[0] & { start: number };
  userBeforeWindow?: boolean;
  taskTid: number;
  messages: DisplayMessage[];
  replacementEvents: Map<number, AgnosticEvent>;
  historyOperations?: import("../protocol").HistoryOperations | null;
  blocks: Map<string, Block>;
  isProcessing: boolean;
  bandStatus: string;
  compactOutputChars?: number | null;
  onFork?: (sid: number, anchor: string) => void;
  onUndo?: (tid: number, anchor: string) => void;
  undoPending?: UndoPending | null;
  onUndoConfirm?: (
    tid: number,
    ...selection: Parameters<UndoSelection>
  ) => void;
  onUndoDismiss?: (tid: number) => void;
  /** Withdraw a queued, not yet consumed message (by its send nonce). */
  onUnsend?: (tid: number, nonce: string) => void;
  onBackgroundToolCall?: (tid: number, toolUseId: string) => void;
  /** Overrule an auto mode classifier denial (live tasks only). */
  onApproveRetry?: (tid: number, toolName: string, input: unknown) => void;
  onEditMessage?: (tid: number, uuid: string, content: string) => void;
  onEditRawEvent?: (tid: number, seq: number, content: string) => void;
  onViewFile?: (filePath: string) => void;
  itemEnrichments?: Map<string, ItemEnrichment>;
  subtaskEnd?: SubtaskEnd;
}

/** Headlines for turns that ended for a reason worth naming. */
const endReasonHeadlines: Partial<Record<TurnEndReason, string>> = {
  interrupted: "Interrupted",
  hook_stopped: "Stopped by hook",
  context_limit: "Context limit reached",
  max_turns: "Turn limit reached",
  auto_mode_stopped: "Stopped by auto mode",
};

const apiErrorHeadlines: Record<string, string> = {
  claude_code_version_too_old: "Claude Code update required",
  dlp_request_denied: "Request denied by data loss prevention policy",
  safety_monitor_blocked: "Response blocked by safety monitor",
  max_output_tokens: "Output token limit reached",
};

function SubtaskEndFooter({ end }: { end: SubtaskEnd }) {
  return (
    <div
      class={`subtask-end ${end.failed ? "result-error" : "result-success"}`}
      data-testid="subtask-finished-footer"
    >
      <span
        class="subtask-end-icon action-icon"
        dangerouslySetInnerHTML={{ __html: end.failed ? errorIcon : checkIcon }}
      />
      <span class="subtask-end-label">
        {end.failed ? "Sub-task failed" : "Sub-task complete"}
      </span>
      <span class="subtask-end-back">
        Back to
        <TaskLink
          layout="chip"
          tid={end.parentTid}
          testId="subtask-end-parent"
        />
      </span>
    </div>
  );
}

function configFileLink(path: string) {
  const url = `file://${path.split("/").map(encodeURIComponent).join("/")}`;
  return `[${encodeLinkLabelText(path)}](${encodeMarkdownDestination(url)})`;
}

function ResultMessageView({ message }: { message: DisplayMessage }) {
  const d = message.resultData!;
  const durationSec = d.durationMs ? Math.floor(d.durationMs / 1000) : 0;
  const apiSec = d.durationApiMs ? Math.floor(d.durationApiMs / 1000) : 0;
  // A turn the user stopped is not a failure, even where the agent flags it
  // as an error.
  const interrupted = d.endReason === "interrupted";
  const tone = interrupted
    ? "result-interrupted"
    : d.isError
      ? "result-error"
      : "result-success";
  const [expanded, setExpanded] = useState(
    Boolean(d.deferredToolUse) || (d.isError && !interrupted),
  );

  if (!expanded) {
    return (
      <>
        <div
          class={`result-divider ${tone}`}
          title={interrupted ? "Interrupted" : undefined}
          onClick={() => {
            setExpanded(true);
          }}
        >
          <hr />
          <span class="result-divider-icon">
            <span
              class="action-icon"
              dangerouslySetInnerHTML={{
                __html: interrupted
                  ? closeIcon
                  : d.isError
                    ? errorIcon
                    : checkIcon,
              }}
            />
          </span>
          <hr />
        </div>
        <ExtraFields extras={message.extraFields} />
      </>
    );
  }

  return (
    <div
      class={`message result-message ${tone}`}
      onClick={() => {
        setExpanded(false);
      }}
    >
      <div class="result-header">
        {d.startupFailureReason
          ? `Refused to start: ${d.startupFailureReason}`
          : ((d.apiError && Object.hasOwn(apiErrorHeadlines, d.apiError)
              ? apiErrorHeadlines[d.apiError]
              : undefined) ??
            (d.endReason && endReasonHeadlines[d.endReason]) ??
            (d.isError ? "Session Failed" : "Session Complete"))}
        <span class="result-subtype">[{d.subtype}]</span>
      </div>
      <div class="result-meta">
        {d.numTurns > 0 && <span>Turns: {d.numTurns}</span>}
        {durationSec > 0 && (
          <span>
            Duration: {durationSec}s{apiSec > 0 && ` (${apiSec}s API)`}
          </span>
        )}
        {d.totalCostUsd !== undefined && d.totalCostUsd > 0 && (
          <span>Cost: ${d.totalCostUsd.toFixed(4)}</span>
        )}

        {d.stopReason && <span>Stop: {d.stopReason}</span>}
        {d.apiError && <span>API error: {d.apiError}</span>}
        {d.apiErrorType && <span>Type: {d.apiErrorType}</span>}
        {d.apiErrorCode && <span>Code: {d.apiErrorCode}</span>}
        {d.deferredToolUse && <span>Paused on: {d.deferredToolUse.name}</span>}
      </div>
      {d.invalidConfigFile && (
        <div
          class="result-meta"
          onClick={(e) => {
            e.stopPropagation();
          }}
        >
          <Markdown
            text={`Config file: ${configFileLink(d.invalidConfigFile.path)}`}
          />
          {d.invalidConfigFile.backup_path && (
            <Markdown
              text={`Backup: ${configFileLink(
                d.invalidConfigFile.backup_path,
              )}`}
            />
          )}
        </div>
      )}
      {d.deferredToolUse && (
        <details
          class="result-details"
          onClick={(e) => {
            e.stopPropagation();
          }}
        >
          <summary>Deferred tool input</summary>
          <pre>{JSON.stringify(d.deferredToolUse.input, null, 2)}</pre>
        </details>
      )}
      {d.modelUsage && Object.keys(d.modelUsage).length > 0 && (
        <details
          class="result-details"
          onClick={(e) => {
            e.stopPropagation();
          }}
        >
          <summary>Per-model usage</summary>
          <pre>{JSON.stringify(d.modelUsage, null, 2)}</pre>
        </details>
      )}
      {d.permissionDenials && d.permissionDenials.length > 0 && (
        <details
          class="result-details"
          onClick={(e) => {
            e.stopPropagation();
          }}
        >
          <summary>Permission denials ({d.permissionDenials.length})</summary>
          <pre>{JSON.stringify(d.permissionDenials, null, 2)}</pre>
        </details>
      )}
      {d.errors && d.errors.length > 0 && (
        <details
          class="result-details"
          onClick={(e) => {
            e.stopPropagation();
          }}
        >
          <summary>Errors ({d.errors.length})</summary>
          <pre>{d.errors.join("\n\n")}</pre>
        </details>
      )}
      {d.result && <div class="result-text">{d.result}</div>}
      <ExtraFields extras={message.extraFields} />
    </div>
  );
}

function SummaryMessageView({ message }: { message: DisplayMessage }) {
  const text = message.content
    .filter((b): b is { type: "text"; text: string } => b.type === "text")
    .map((b) => b.text)
    .join("\n");

  return (
    <MessageBox class="summary-message">
      <div class="summary-header">Session Summary</div>
      <Markdown text={text} class="summary-text" />
    </MessageBox>
  );
}

function RateLimitMessageView({ message }: { message: DisplayMessage }) {
  const info = message.rateLimitInfo!;
  const resetsAt = info.resetsAt
    ? new Date(info.resetsAt * 1000).toLocaleString()
    : null;

  return (
    <div class="message rate-limit-message">
      <div class="rate-limit-header">
        Rate Limit
        {info.status && <span class="rate-limit-badge">[{info.status}]</span>}
        {info.rateLimitType && (
          <span class="rate-limit-badge">[{info.rateLimitType}]</span>
        )}
      </div>
      <div class="rate-limit-meta">
        {resetsAt && <span>Resets at: {resetsAt}</span>}
        {info.overageStatus && (
          <span>
            Overage: {info.overageStatus}
            {info.overageDisabledReason && ` (${info.overageDisabledReason})`}
          </span>
        )}
      </div>
    </div>
  );
}

function CompactBoundaryMessageView({ message }: { message: DisplayMessage }) {
  const cm = message.compactMetadata;
  return (
    <div class="message compact-boundary-message">
      <span class="compact-label">Context Compacted</span>
      {cm?.trigger && <span class="compact-detail">[{cm.trigger}]</span>}
      {cm?.preTokens && (
        <span class="compact-detail">
          {cm.preTokens.toLocaleString()} tokens before
        </span>
      )}
    </div>
  );
}

function SystemUserMessage({ message }: { message: DisplayMessage }) {
  const meta = message.cydoMeta!;
  // Messages without vars (nudges) start collapsed; messages with vars show them by default.
  const [showFull, setShowFull] = useState(false);

  const text = message.content
    .filter((b): b is { type: "text"; text: string } => b.type === "text")
    .map((b) => b.text)
    .join("\n");

  // Attachments survive the session-start framing (the backend keeps image
  // blocks beside the rendered prompt), so they must survive its rendering
  // too; the optimistic plain user message showed them, and losing them on
  // replay looked like the attachment vanished.
  const imageBlocks = message.content.filter(
    (b): b is { type: "image"; data: string; media_type: string } =>
      b.type === "image" &&
      typeof (b as Record<string, unknown>).data === "string",
  );
  const images = imageBlocks.length > 0 && (
    <div class="user-images">
      {imageBlocks.map((img, i) => (
        <UserImage key={i} {...img} />
      ))}
    </div>
  );

  const display = selectSystemUserMessageDisplay(meta);

  if (!display) {
    // Nudge-style: collapsed divider or expanded full text
    if (!showFull) {
      return (
        <div
          class={`result-divider system-user-message${meta.severity === "error" ? " severity-error" : ""}${message.pending ? " pending" : ""}`}
          onClick={() => {
            setShowFull(true);
          }}
        >
          <hr />
          <svg
            class="result-divider-icon system-user-icon cydo-tool-logo"
            width="13"
            height="13"
            viewBox="0 0 16 16"
            fill="none"
            stroke-width="2"
            stroke-linecap="round"
          >
            <path
              style={{ stroke: "var(--success)" }}
              d="M5.5 12L10.5 4L13 8l-2.5 4"
            />
            <path
              style={{ stroke: "var(--processing)" }}
              d="M5.5 4L3 8l2.5 4"
            />
          </svg>
          <span class="system-user-label">{meta.label}</span>
          <hr />
        </div>
      );
    }
    return (
      <div
        class={`message user-message system-user-expanded${message.pending ? " pending" : ""}`}
        onClick={() => {
          setShowFull(false);
        }}
      >
        <div class="system-user-header">{meta.label}</div>
        {images}
        <pre class="system-user-pre">{text}</pre>
      </div>
    );
  }

  // Template-style: default view shows label + vars (task_description etc.)
  // Keep "user-message" class for backward compatibility with existing selectors.
  const { body, otherVars } = display;

  return (
    <MessageBox
      class={`user-message system-user-message${meta.severity === "error" ? " severity-error" : ""}${message.pending ? " pending" : ""}`}
    >
      <div class="system-user-header">
        <svg
          class="cydo-tool-logo"
          width="13"
          height="13"
          viewBox="0 0 16 16"
          fill="none"
          stroke-width="2"
          stroke-linecap="round"
        >
          <path
            style={{ stroke: "var(--success)" }}
            d="M5.5 12L10.5 4L13 8l-2.5 4"
          />
          <path style={{ stroke: "var(--processing)" }} d="M5.5 4L3 8l2.5 4" />
        </svg>
        {meta.label}
      </div>
      {images}
      {body && (
        <div class="system-user-body">
          {body.markdown ? (
            <Markdown text={body.text} />
          ) : (
            <>
              <CopyButton text={body.text} />
              <div class="user-text">{body.text}</div>
            </>
          )}
        </div>
      )}
      {otherVars.length > 0 && (
        <div class="system-user-vars">
          {otherVars.map(([k, v]) => (
            <div key={k} class="system-user-var">
              <span class="field-label">{k}:</span>{" "}
              <span class="field-value">{v}</span>
            </div>
          ))}
        </div>
      )}
      <details
        class="system-user-full-text"
        onClick={(e) => {
          e.stopPropagation();
        }}
      >
        <summary>Full message</summary>
        <CodePre copyText={text}>{text}</CodePre>
      </details>
    </MessageBox>
  );
}

function InitDetailList({ label, items }: { label: string; items: unknown[] }) {
  return (
    <details class="init-details">
      <summary>
        {label} ({items.length})
      </summary>
      <ul class="init-detail-list">
        {items.map((item, i) => (
          <li key={i}>
            {typeof item === "string"
              ? item
              : typeof item === "object" && item !== null && "name" in item
                ? `${(item as Record<string, unknown>).name}${
                    (item as Record<string, unknown>).status
                      ? ` [${(item as Record<string, unknown>).status}]`
                      : ""
                  }`
                : JSON.stringify(item)}
          </li>
        ))}
      </ul>
    </details>
  );
}

function SystemInitView({ message }: { message: DisplayMessage }) {
  const [expanded, setExpanded] = useState(false);
  const raw = message.rawSource as Record<string, unknown>;

  if (!expanded) {
    return (
      <div
        class="result-divider init-message"
        onClick={() => {
          setExpanded(true);
        }}
      >
        <hr />
        <span class="result-divider-icon">
          <span
            class="action-icon"
            dangerouslySetInnerHTML={{ __html: sunIcon }}
          />
        </span>
        <hr />
      </div>
    );
  }

  return (
    <div class="message system-message init-message">
      <div
        class="init-header"
        onClick={() => {
          setExpanded(false);
        }}
      >
        Session Init
      </div>
      <div class="init-meta">
        {raw.model && <span>Model: {raw.model}</span>}
        {raw.cwd && (
          <span>
            cwd: <code>{raw.cwd}</code>
          </span>
        )}
        {raw.agent_version && <span>v{raw.agent_version}</span>}
        {raw.permission_mode && <span>{raw.permission_mode}</span>}
      </div>
      {Array.isArray(raw.tools) && raw.tools.length > 0 && (
        <InitDetailList label="Tools" items={raw.tools} />
      )}
      {Array.isArray(raw.mcp_servers) && raw.mcp_servers.length > 0 && (
        <InitDetailList label="MCP servers" items={raw.mcp_servers} />
      )}
      {Array.isArray(raw.agents) && raw.agents.length > 0 && (
        <InitDetailList label="Agents" items={raw.agents} />
      )}
      {Array.isArray(raw.skills) && raw.skills.length > 0 && (
        <InitDetailList label="Skills" items={raw.skills} />
      )}
      {Array.isArray(raw.plugins) && raw.plugins.length > 0 && (
        <InitDetailList label="Plugins" items={raw.plugins} />
      )}
    </div>
  );
}

function TaskLifecycleView({ message }: { message: DisplayMessage }) {
  const raw = message.rawSource as Record<string, unknown>;
  const isStarted = raw.type === "task/started";
  const taskType = raw.task_type;
  const taskId = raw.task_id;

  let label: string;
  let description: string;
  if (isStarted) {
    label = "Task started";
    description =
      (raw.description as string | undefined) ||
      (taskId as string | undefined) ||
      "";
  } else {
    label = `Task ${typeof raw.status === "string" ? raw.status : "updated"}`;
    description =
      (raw.summary as string | undefined) ||
      (taskId as string | undefined) ||
      "";
  }

  return (
    <div
      class={`message task-lifecycle-message${
        isStarted ? " task-started" : " task-notification"
      }`}
    >
      <span class="task-lifecycle-label">{label}</span>
      {taskType && <span class="task-lifecycle-type">{taskType}</span>}
      {description && <span class="task-lifecycle-desc">{description}</span>}
      {message.taskState && (
        <span
          class={`task-lifecycle-state task-state-${message.taskState.status}`}
          title={message.taskState.error}
        >
          {message.taskState.status}
          {message.taskState.error && `: ${message.taskState.error}`}
        </span>
      )}
    </div>
  );
}

function ControlResponseView({ message }: { message: DisplayMessage }) {
  const raw = message.rawSource as
    | { response?: { subtype?: string } }
    | undefined;
  const subtype = raw?.response?.subtype ?? "unknown";
  return (
    <div class="message control-response-message">
      <span class="control-response-label">Control response</span>
      <span class="control-response-subtype">{subtype}</span>
    </div>
  );
}

function shallowArrayEqual<T>(a: T[], b: T[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

const MessageView = memo(
  function MessageView({
    msg,
    tid,
    resolvedBlocks,
    childrenByParent,
    resolvedBlocksByMsg,
    onViewFile,
    onFork,
    onUndo,
    undoMenu,
    onUndoSelect,
    onUndoDismiss,
    onUnsend,
    onBackgroundToolCall,
    onApproveRetry,
    onEdit,
    onEditRaw,
    actionUuid,
    nativeUuidAmbiguous,
    actionBoundary,
    itemEnrichments,
  }: {
    msg: DisplayMessage;
    tid: number;
    resolvedBlocks: Block[];
    childrenByParent: Map<string, DisplayMessage[]>;
    resolvedBlocksByMsg: Map<string, Block[]>;
    onViewFile?: (filePath: string) => void;
    onFork?: (anchor: string) => void;
    onUndo?: (anchor: string) => void;
    undoMenu?: UndoPending;
    onUndoSelect?: UndoSelection;
    onUndoDismiss?: () => void;
    onUnsend?: (nonce: string) => void;
    onBackgroundToolCall?: (toolUseId: string) => void;
    onApproveRetry?: (toolName: string, input: unknown) => void;
    onEdit?: (uuid: string, content: string) => void;
    onEditRaw?: (seq: number, content: string) => void;
    actionUuid?: string;
    nativeUuidAmbiguous: boolean;
    actionBoundary?: {
      kind: "user" | "provisional_user" | "agent_turn";
      checkpointUuid?: string;
    };
    itemEnrichments?: Map<string, ItemEnrichment>;
  }) {
    const devMode = useDevMode();
    const [showSource, setShowSource] = useState(false);
    const [editing, setEditing] = useState(false);
    const [editText, setEditText] = useState("");
    const uuid = actionUuid ?? (nativeUuidAmbiguous ? undefined : msg.uuid);

    const startEdit = useCallback(() => {
      let text: string;
      if (msg.type === "assistant") {
        text = resolvedBlocks
          .filter((b) => b.type === "text")
          .map((b) => b.text)
          .join("\n");
      } else {
        text = msg.content
          .filter((b): b is { type: "text"; text: string } => b.type === "text")
          .map((b) => b.text)
          .join("\n");
      }
      setEditText(text);
      setEditing(true);
    }, [msg, resolvedBlocks]);

    const saveEdit = useCallback(() => {
      if (uuid && onEdit) onEdit(uuid, editText);
      setEditing(false);
    }, [uuid, onEdit, editText]);

    const userCopyText =
      msg.type === "user"
        ? msg.content
            .filter(
              (b): b is { type: "text"; text: string } => b.type === "text",
            )
            .map((b) => b.text)
            .join("\n")
        : "";
    const undoButtonRef = useRef<HTMLButtonElement>(null);
    const undoLabel = `${
      actionBoundary?.kind === "agent_turn"
        ? "Undo this response and later history, retaining its prompt"
        : "Undo this message and later history, restoring its prompt to the composer"
    }${actionBoundary?.checkpointUuid ? " (file checkpoint available)" : ""}`;

    const unsendLabel =
      "Un-send this queued message, restoring it to the composer";

    if (msg.subtype === "metadata" && !devMode) return null;

    let inner;
    let badgeRow = null;
    switch (msg.type) {
      case "user":
        inner = msg.cydoMeta ? (
          <SystemUserMessage message={msg} />
        ) : (
          <UserMessage message={msg} />
        );
        if (!msg.cydoMeta) badgeRow = <MessageBadges message={msg} />;
        break;
      case "diagnostic": {
        const body = msg.content
          .filter((block) => block.type === "text")
          .map((block) => block.text)
          .join("\n");
        inner = <TaskDiagnosticView {...msg.diagnostic!} body={body} />;
        break;
      }
      case "assistant":
        badgeRow = <MessageBadges message={msg} />;
        inner = (
          <AssistantMessage
            message={msg}
            resolvedBlocks={resolvedBlocks}
            resolvedBlocksByMsg={resolvedBlocksByMsg}
            childrenByParent={childrenByParent}
            onViewFile={onViewFile}
            onBackgroundToolCall={onBackgroundToolCall}
            onApproveRetry={onApproveRetry}
            sessionId={tid}
            itemEnrichments={itemEnrichments}
          />
        );
        break;
      case "result":
        inner = <ResultMessageView message={msg} />;
        break;
      case "summary":
        inner = <SummaryMessageView message={msg} />;
        break;
      case "rate_limit":
        inner = <RateLimitMessageView message={msg} />;
        break;
      case "compact_boundary":
        inner = <CompactBoundaryMessageView message={msg} />;
        break;
      case "system": {
        if (msg.subtype === "init") {
          inner = <SystemInitView message={msg} />;
        } else if (msg.subtype === "metadata") {
          inner = (
            <div class="message system-message">
              <details open={devMode}>
                <summary>Session metadata</summary>
              </details>
            </div>
          );
        } else if (msg.subtype === "task_lifecycle") {
          inner = <TaskLifecycleView message={msg} />;
        } else if (msg.subtype === "control_response") {
          inner = <ControlResponseView message={msg} />;
        } else if (msg.subtype === "stderr") {
          const text = msg.content
            .filter(
              (b): b is { type: "text"; text: string } => b.type === "text",
            )
            .map((b) => b.text)
            .join("\n");
          inner = (
            <div class="message stderr-message">
              <span class="stderr-badge">stderr</span>
              <pre class="stderr-content">
                {hasAnsi(text) ? renderAnsi(text) : text}
              </pre>
            </div>
          );
        } else if (msg.subtype === "parse_error") {
          const text = msg.content
            .filter(
              (b): b is { type: "text"; text: string } => b.type === "text",
            )
            .map((b) => b.text)
            .join("\n");
          const [headline = "Protocol parse error", ...rest] = text.split("\n");
          if (!devMode && headline.startsWith("Unrecognized agent data")) {
            break;
          }
          const details = rest.join("\n").trim();
          inner = (
            <div class="message system-message">
              <pre>{headline}</pre>
              {details && (
                <details open={devMode}>
                  <summary>Details</summary>
                  <pre>{details}</pre>
                </details>
              )}
            </div>
          );
        } else {
          const text = msg.content
            .filter(
              (b): b is { type: "text"; text: string } => b.type === "text",
            )
            .map((b) => b.text)
            .join("\n");
          inner = (
            <div class="message system-message">
              <pre>{text}</pre>
            </div>
          );
        }
        break;
      }
      default:
        inner = (
          <div class="message system-message">
            <pre>
              Unknown display type: {msg.type}
              {"\n"}
              {JSON.stringify(msg, null, 2)}
            </pre>
          </div>
        );
    }

    return (
      <div
        id={`msg-${msg.id}`}
        data-outline-key={msg.id}
        data-native-id={msg.nativeId}
        class={`message-wrapper${showSource ? " show-source" : ""}${undoMenu ? " undo-menu-open" : ""}`}
      >
        <div class="message-actions">
          {userCopyText && !msg.cydoMeta && <CopyButton text={userCopyText} />}
          {uuid && onEdit && (
            <button
              class="msg-action-btn edit-btn"
              onClick={startEdit}
              title="Edit message"
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: editIcon }}
              />
            </button>
          )}
          {(msg.rawSource != null || msg.streaming === true) && (
            <button
              class="msg-action-btn view-source-btn"
              onClick={() => {
                setShowSource(!showSource);
              }}
              title="View source"
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: viewSourceIcon }}
              />
            </button>
          )}
          {onUnsend && msg.nonce && (
            <button
              class="msg-action-btn unsend-btn"
              onClick={() => {
                onUnsend(msg.nonce!);
              }}
              aria-label={unsendLabel}
              title={unsendLabel}
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: undoIcon }}
              />
            </button>
          )}
          {uuid && onUndo && (
            <button
              ref={undoButtonRef}
              class="msg-action-btn undo-btn"
              onClick={() => {
                if (undoMenu) onUndoDismiss?.();
                else onUndo(uuid);
              }}
              aria-haspopup="menu"
              aria-expanded={!!undoMenu && undoMenu.kind !== "applying"}
              disabled={undoMenu?.kind === "applying"}
              aria-label={undoLabel}
              title={undoLabel}
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{
                  __html: actionBoundary?.checkpointUuid
                    ? undoFileRevertIcon
                    : undoIcon,
                }}
              />
            </button>
          )}
          {undoMenu &&
            undoMenu.kind !== "applying" &&
            onUndo &&
            onUndoSelect &&
            onUndoDismiss && (
              <UndoMenu
                pending={undoMenu}
                buttonRef={undoButtonRef}
                onSelect={onUndoSelect}
                onDismiss={onUndoDismiss}
              />
            )}
        </div>
        {editing ? (
          <div class="message user-message editing">
            <textarea
              class="text-input edit-textarea"
              value={editText}
              onInput={(e) => {
                setEditText((e.target as HTMLTextAreaElement).value);
              }}
              onKeyDown={(e) => {
                if (e.key === "Escape") {
                  setEditing(false);
                } else if (e.key === "Enter" && !e.shiftKey) {
                  e.preventDefault();
                  saveEdit();
                }
              }}
              ref={(el) => el?.focus()}
            />
            <div class="edit-actions">
              <button
                class="btn"
                onClick={() => {
                  setEditing(false);
                }}
              >
                Cancel
              </button>
              <button class="btn" onClick={saveEdit}>
                Save
              </button>
            </div>
          </div>
        ) : showSource ? (
          <SourceView msg={msg} tid={tid} onEditRaw={onEditRaw} />
        ) : (
          <>
            {badgeRow}
            {inner}
            {msg.contextRecords?.length ? (
              <ContextDisclosure records={msg.contextRecords} variant="line" />
            ) : null}
            {msg.type !== "assistant" &&
              msg.type !== "result" &&
              (msg.type !== "user" || msg.cydoMeta) && (
                <ExtraFields extras={msg.extraFields} />
              )}
          </>
        )}
        {uuid && onFork && (
          <div class="message-actions message-actions-bottom">
            <button
              class="msg-action-btn fork-btn"
              data-fork-tid={tid}
              data-fork-anchor={uuid}
              onClick={() => {
                onFork(uuid);
              }}
              title="Fork session after this point"
              aria-label="Fork session after this point"
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: forkIcon }}
              />
            </button>
          </div>
        )}
      </div>
    );
  },
  (prev, next) =>
    prev.msg === next.msg &&
    shallowArrayEqual(prev.resolvedBlocks, next.resolvedBlocks) &&
    prev.tid === next.tid &&
    prev.childrenByParent === next.childrenByParent &&
    prev.resolvedBlocksByMsg === next.resolvedBlocksByMsg &&
    prev.onViewFile === next.onViewFile &&
    prev.onFork === next.onFork &&
    prev.onUndo === next.onUndo &&
    prev.undoMenu === next.undoMenu &&
    prev.onUndoSelect === next.onUndoSelect &&
    prev.onUndoDismiss === next.onUndoDismiss &&
    prev.onUnsend === next.onUnsend &&
    prev.onBackgroundToolCall === next.onBackgroundToolCall &&
    prev.onApproveRetry === next.onApproveRetry &&
    prev.onEdit === next.onEdit &&
    prev.actionBoundary?.kind === next.actionBoundary?.kind &&
    prev.actionBoundary?.checkpointUuid ===
      next.actionBoundary?.checkpointUuid &&
    prev.actionUuid === next.actionUuid &&
    prev.nativeUuidAmbiguous === next.nativeUuidAmbiguous &&
    prev.itemEnrichments === next.itemEnrichments,
);

/** A message the backend accepted that the agent has not yet consumed: its
 * local placeholder, not yet displaced by the agent's replay. */
function isUnsendable(msg: DisplayMessage): boolean {
  return (
    msg.type === "user" &&
    msg.isProvisional === true &&
    msg.nonce !== undefined &&
    msg.ackState === 3
  );
}

function makeOutboxPlaceholder(entry: OutboxEntry): DisplayMessage {
  const content = Array.isArray(entry.content)
    ? displayedSendContent(entry.content as DisplayMessage["content"])
    : [{ type: "text" as const, text: String(entry.content) }];
  return {
    id: `outbox-${entry.nonce}`,
    type: "user" as const,
    content,
    ackState: 4 as const,
    nonce: entry.nonce,
  };
}

export function MessageList({
  containerRef,
  taskTid,
  messages,
  replacementEvents,
  userBeforeWindow,
  historyWindow,
  historyOperations,
  blocks,
  bandStatus,
  compactOutputChars,
  onFork,
  onUndo,
  undoPending,
  onUndoConfirm,
  onUndoDismiss,
  onUnsend,
  onBackgroundToolCall,
  onApproveRetry,
  onEditMessage,
  onEditRawEvent,
  onViewFile,
  itemEnrichments,
  subtaskEnd,
}: Props) {
  // Subscribe to outbox so the component re-renders when entries are added/removed.
  const [outboxTick, setOutboxTick] = useState(0);
  useEffect(() => {
    return outbox.subscribe(() => {
      setOutboxTick((n) => n + 1);
    });
  }, []);

  // Compose outbox entries at render time: show synthetic ack-4 placeholders
  // for sends whose identity is absent from the timeline.
  const composedMessages = useMemo(() => {
    const pending = outbox.byTid(taskTid);
    if (pending.length === 0) return messages;
    const existingIdentities = new Set(
      messages.flatMap((message) =>
        message.type === "user" ? submissionIdentities(message) : [],
      ),
    );
    const extras = pending
      .filter((e) => isPendingSend(e) && !existingIdentities.has(e.nonce))
      .map(makeOutboxPlaceholder);
    return extras.length === 0 ? messages : [...messages, ...extras];
  }, [messages, taskTid, outboxTick]);
  const handleFork = useMemo(
    () =>
      onFork
        ? (anchor: string) => {
            onFork(taskTid, anchor);
          }
        : undefined,
    [onFork, taskTid],
  );
  const handleUndo = useMemo(
    () =>
      onUndo
        ? (anchor: string) => {
            onUndo(taskTid, anchor);
          }
        : undefined,
    [onUndo, taskTid],
  );
  const handleUndoSelect = useMemo<UndoSelection | undefined>(
    () =>
      onUndoConfirm
        ? (revertConversation, revertFiles) => {
            onUndoConfirm(taskTid, revertConversation, revertFiles);
          }
        : undefined,
    [onUndoConfirm, taskTid],
  );
  const handleUndoDismiss = useMemo(
    () =>
      onUndoDismiss
        ? () => {
            onUndoDismiss(taskTid);
          }
        : undefined,
    [onUndoDismiss, taskTid],
  );

  const handleUnsend = useMemo(
    () =>
      onUnsend
        ? (nonce: string) => {
            onUnsend(taskTid, nonce);
          }
        : undefined,
    [onUnsend, taskTid],
  );
  const handleBackgroundToolCall = useMemo(
    () =>
      onBackgroundToolCall
        ? (toolUseId: string) => {
            onBackgroundToolCall(taskTid, toolUseId);
          }
        : undefined,
    [onBackgroundToolCall, taskTid],
  );
  const handleApproveRetry = useMemo(
    () =>
      onApproveRetry
        ? (toolName: string, input: unknown) => {
            onApproveRetry(taskTid, toolName, input);
          }
        : undefined,
    [onApproveRetry, taskTid],
  );
  const canEditMessage = historyOperations?.edit_message;
  const canEditRawEvent = historyOperations?.edit_raw_event;
  const handleEditMessage = useMemo(
    () =>
      canEditMessage && onEditMessage
        ? (uuid: string, content: string) => {
            onEditMessage(taskTid, uuid, content);
          }
        : undefined,
    [canEditMessage, onEditMessage, taskTid],
  );
  const handleEditRawEvent = useMemo(
    () =>
      canEditRawEvent && onEditRawEvent
        ? (seq: number, content: string) => {
            onEditRawEvent(taskTid, seq, content);
          }
        : undefined,
    [canEditRawEvent, onEditRawEvent, taskTid],
  );

  // On session switch, scroll to bottom (scrollTop 0 = bottom in column-reverse).
  const prevTaskTid = useRef(taskTid);
  useLayoutEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    if (prevTaskTid.current !== taskTid) {
      prevTaskTid.current = taskTid;
      el.scrollTop = 0;
    }
    // Toggle overflow-anchor based on scroll position:
    // - At bottom: disable so column-reverse naturally sticks to bottom
    // - Scrolled up: enable so browser anchors viewport when content grows
    el.style.overflowAnchor = el.scrollTop >= -1 ? "none" : "auto";
  });

  // Also toggle on user scroll (which happens between renders).
  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    const onScroll = () => {
      el.style.overflowAnchor = el.scrollTop >= -1 ? "none" : "auto";
    };
    el.addEventListener("scroll", onScroll, { passive: true });
    return () => {
      el.removeEventListener("scroll", onScroll);
    };
  }, []);

  // Partition messages: top-level vs nested under a parent tool_use_id
  const prevChildrenRef = useRef(new Map<string, DisplayMessage[]>());
  const prevResolvedBlocksRef = useRef(new Map<string, Block[]>());
  const { childrenByParent, topLevelMessages, resolvedBlocksByMsg } =
    useMemo(() => {
      const { childrenByParent: newMap, topLevelMessages } =
        partitionTimeline(composedMessages);

      // Stabilize arrays: reuse previous entry arrays when content hasn't changed
      // (same length and same item references). This prevents AssistantMessage
      // from doing unnecessary VDOM work when its parent re-renders.
      const prev = prevChildrenRef.current;
      for (const [key, arr] of newMap) {
        const prevArr = prev.get(key);
        if (
          prevArr &&
          prevArr.length === arr.length &&
          prevArr.every((m, i) => m === arr[i])
        ) {
          newMap.set(key, prevArr);
        }
      }
      // Stabilize the Map itself: if keys and values are unchanged, reuse the
      // previous Map object so MessageView's `===` comparator can skip re-renders.
      let stableChildrenMap: Map<string, DisplayMessage[]>;
      if (
        newMap.size === prev.size &&
        [...newMap].every(([k, v]) => prev.get(k) === v)
      ) {
        stableChildrenMap = prev;
      } else {
        stableChildrenMap = newMap;
      }
      prevChildrenRef.current = stableChildrenMap;

      // Pre-resolve blocks for nested assistant messages so AssistantMessage
      // doesn't need the full blocks Map (which changes on every streaming delta).
      const newResolvedMap = new Map<string, Block[]>();
      for (const [, children] of stableChildrenMap) {
        for (const child of children) {
          if (child.type === "assistant" && child.blockIds) {
            const resolved = child.blockIds
              .map((id) => blocks.get(id))
              .filter(Boolean) as Block[];
            newResolvedMap.set(child.id, resolved);
          }
        }
      }
      // Stabilize arrays
      const prevResolved = prevResolvedBlocksRef.current;
      for (const [key, arr] of newResolvedMap) {
        const prevArr = prevResolved.get(key);
        if (prevArr && shallowArrayEqual(prevArr, arr)) {
          newResolvedMap.set(key, prevArr);
        }
      }
      // Stabilize the Map itself
      let stableResolvedMap: Map<string, Block[]>;
      if (
        newResolvedMap.size === prevResolved.size &&
        [...newResolvedMap].every(([k, v]) => prevResolved.get(k) === v)
      ) {
        stableResolvedMap = prevResolved;
      } else {
        stableResolvedMap = newResolvedMap;
      }
      prevResolvedBlocksRef.current = stableResolvedMap;

      return {
        childrenByParent: stableChildrenMap,
        topLevelMessages,
        resolvedBlocksByMsg: stableResolvedMap,
      };
    }, [composedMessages, blocks]);

  const firstUserMessage = userBeforeWindow
    ? undefined
    : topLevelMessages.find(
        (msg) =>
          msg.type === "user" &&
          !msg.isMeta &&
          !msg.isSynthetic &&
          !msg.isSidechain &&
          !msg.pending &&
          !msg.parentToolUseId,
      );

  return (
    <ReplacementEventsContext.Provider value={replacementEvents}>
      <div class="message-list" ref={containerRef}>
        <StatusBand status={bandStatus} />
        {bandStatus === "compacting" &&
          compactOutputChars != null &&
          compactOutputChars > 0 && (
            <span class="sb-compact-chars">
              {compactOutputChars.toLocaleString()} chars
            </span>
          )}
        <div class="message-list-inner">
          {historyWindow && historyWindow.start > 0 && (
            <HistoryWindowRow {...historyWindow} />
          )}
          {topLevelMessages.map((msg) => {
            const resolvedBlocks =
              msg.type === "assistant"
                ? ((msg.blockIds ?? [])
                    .map((id) => blocks.get(id))
                    .filter(Boolean) as Block[])
                : [];
            const boundary = historyBoundaryOf(msg, replacementEvents);
            const actionUuid = boundary?.anchor;
            const operationKind =
              boundary?.kind === "user" && msg === firstUserMessage
                ? "first_user"
                : boundary?.kind;
            const isForkable =
              !!operationKind && !!historyOperations?.fork[operationKind];
            const isUndoable =
              !!operationKind && !!historyOperations?.undo[operationKind];
            const setup = msg.setupContext?.length ? (
              <ContextDisclosure records={msg.setupContext} variant="setup" />
            ) : null;
            const isCompaction = msg.type === "compact_boundary";
            return (
              <Fragment key={msg.id}>
                {!isCompaction && setup}
                <MessageView
                  msg={msg}
                  tid={taskTid}
                  resolvedBlocks={resolvedBlocks}
                  childrenByParent={childrenByParent}
                  resolvedBlocksByMsg={resolvedBlocksByMsg}
                  onViewFile={onViewFile}
                  onFork={isForkable ? handleFork : undefined}
                  onUndo={isUndoable ? handleUndo : undefined}
                  undoMenu={
                    isUndoable &&
                    undoPending &&
                    undoPending.anchor === actionUuid
                      ? undoPending
                      : undefined
                  }
                  onUndoSelect={handleUndoSelect}
                  onUndoDismiss={handleUndoDismiss}
                  onUnsend={isUnsendable(msg) ? handleUnsend : undefined}
                  onBackgroundToolCall={handleBackgroundToolCall}
                  onApproveRetry={handleApproveRetry}
                  onEdit={msg.type === "user" ? handleEditMessage : undefined}
                  onEditRaw={handleEditRawEvent}
                  actionUuid={actionUuid}
                  nativeUuidAmbiguous={nativeUuidAmbiguousOf(
                    msg,
                    replacementEvents,
                  )}
                  actionBoundary={
                    boundary
                      ? {
                          kind: boundary.kind,
                          checkpointUuid: boundary.checkpoint_uuid,
                        }
                      : undefined
                  }
                  itemEnrichments={itemEnrichments}
                />
                {isCompaction && setup}
              </Fragment>
            );
          })}
          {subtaskEnd && <SubtaskEndFooter end={subtaskEnd} />}
        </div>
      </div>
    </ReplacementEventsContext.Provider>
  );
}
