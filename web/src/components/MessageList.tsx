import { CydoLogo } from "./CydoLogo";
import {
  markdownSegments,
  messageInset,
  plainSegments,
  proseStyle,
  userMessageInset,
  userTextStyle,
  type HeightModel,
  type Segment,
} from "../messageHeight";
import { usePaneHold } from "../mountedPanes";
import { historyBoundaryOf, nativeUuidAmbiguousOf } from "../historyBoundary";
import {
  Fragment,
  type ComponentChildren,
  type RefObject,
  type TargetedMouseEvent,
} from "preact";
import { TaskLink } from "./TaskLink";
import { ExtraFields } from "./ExtraFields";
import { memo } from "preact/compat";
import {
  useContext,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useMemo,
  useCallback,
} from "preact/hooks";
import type {
  CydoMeta,
  DisplayMessage,
  ItemEnrichment,
  UndoPending,
} from "../types";
import type { SubtaskEnd } from "../subtaskResultParent";
import type {
  AgnosticEvent,
  CydoTaskWaitingEvent,
  TurnEndReason,
  TaskInputState,
} from "../protocol";
import type {
  ConditionWaitView,
  SessionInitEvent,
  TaskStatusFile,
} from "../generated/protocol";
import { McpServerList } from "./McpServerList";
import {
  ConditionWaitSection,
  TaskStatusView,
  TaskWaitingView,
} from "./ToolCall";
import {
  TaskStoreContext,
  useTaskBlocks,
  useToolChildren,
} from "../useTaskStore";
import { useLayoutExternalStore } from "../useLayoutExternalStore";
import { linkView } from "../taskProjections";
import { usePendingOutbox, type PendingOutboxEntry } from "../usePendingOutbox";
import { browserSubmissionMessageId } from "../messageId";
import { submissionIdentities } from "../userText";
import { hasAnsi, renderAnsi, stripAnsi } from "../ansi";
import { ContextDisclosure } from "./ContextDisclosure";
import { AssistantMessage } from "./AssistantMessage";
import { UserImage, UserMessage } from "./UserMessage";
import { MessageBadges, messageBadges } from "./MessageBadges";
import { CopyButton, CodePre } from "./CopyButton";
import { useDevMode } from "../devMode";
import { Markdown } from "./Markdown";
import { encodeLinkLabelText } from "./MdastRenderer";
import { encodeMarkdownDestination } from "../lib/markdownSerialization";
import { TaskDiagnosticView } from "./TaskDiagnosticView";
import { ReplacementEventsContext, SourceView } from "./SourceView";
import {
  expandedSystemMessageHeight,
  selectSystemUserMessageDisplay,
  systemUserMessageHeight,
  type SystemPartDisplay,
} from "../systemUserMessageDisplay";
import { StatusBand } from "./StatusBand";
import { UndoMenu, type UndoSelection } from "./UndoMenu";
import editIcon from "../icons/edit-14.svg?raw";
import viewSourceIcon from "../icons/view-source-14.svg?raw";
import forkIcon from "../icons/fork-14.svg?raw";
import sendNowIcon from "../icons/send-now.svg?raw";
import undoIcon from "../icons/undo-14.svg?raw";
import undoFileRevertIcon from "../icons/undo-file-revert-14.svg?raw";
import sunIcon from "../icons/sun.svg?raw";
import checkIcon from "../icons/check.svg?raw";
import errorIcon from "../icons/error.svg?raw";
import { MessageBox } from "./MessageBox";
import {
  MessageListHeightContext,
  MessageRowContext,
  useListWidth,
} from "../messageHeightCache";
import closeIcon from "../icons/close.svg?raw";

import {
  RowActivationContext,
  useRowActivation,
} from "../messageRowActivation";
import { HistoryWindowRow } from "./HistoryWindowRow";

interface Props {
  onScrollStateChange?: (scrolledUp: boolean) => void;
  isActive?: boolean;
  containerRef: RefObject<HTMLDivElement>;
  historyWindow?: Parameters<typeof HistoryWindowRow>[0] & { start: number };
  userBeforeWindow?: boolean;
  taskTid: number;
  messages: DisplayMessage[];
  replacementEvents: Map<number, AgnosticEvent>;
  historyOperations?: import("../protocol").HistoryOperations | null;
  taskUuid: string;
  isProcessing: boolean;
  bandStatus: string;
  compactOutputChars?: number | null;
  browseOnlyReason?: string;
  onFork?: (sid: number, anchor: string) => void;
  onUndo?: (tid: number, anchor: string) => void;
  undoPending?: UndoPending | null;
  fileRevertRefusal?: string;
  onUndoConfirm?: (
    tid: number,
    ...selection: Parameters<UndoSelection>
  ) => void;
  onUndoDismiss?: (tid: number) => void;
  /** Withdraw a queued, not yet consumed message (by its send nonce). */
  onUnsend?: (tid: number, nonce: string) => void;
  onSendNow?: (tid: number, nonce: string) => void;
  pendingSendNow?: ReadonlySet<string>;
  onRecall?: (tid: number, id: string) => void;
  taskEnding?: boolean;
  onBackgroundToolCall?: (tid: number, toolUseId: string) => void;
  /** Overrule an auto mode classifier denial (live tasks only). */
  approveRetryDisabledReason?: string;
  onApproveRetry?: (tid: number, toolName: string, input: unknown) => void;
  onEditMessage?: (tid: number, uuid: string, content: string) => void;
  onEditRawEvent?: (tid: number, seq: number, content: string) => void;
  onViewFile?: (filePath: string) => void;
  itemEnrichments?: Map<string, ItemEnrichment>;
  conditionWait?: ConditionWaitView;
  statusFile?: TaskStatusFile | null;
  conditionPaused?: boolean;
  conditionWaking?: boolean;
  conditionDisconnected?: boolean;
  onCheckConditionWait?: (tid: number) => void;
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
  const defaultExpanded =
    Boolean(d.deferredToolUse) || (d.isError && !interrupted);
  const [expanded, setExpanded] = useState(defaultExpanded);
  const height = useMemo<HeightModel>(
    () => ({
      inset: userMessageInset,
      segments: [
        { kind: "fixed", px: 40 },
        {
          kind: "fixed",
          px:
            22 *
            [
              d.invalidConfigFile,
              d.invalidConfigFile?.backup_path,
              d.deferredToolUse,
              d.modelUsage && Object.keys(d.modelUsage).length,
              d.permissionDenials?.length,
              d.errors?.length,
            ].filter(Boolean).length,
        },
        ...(d.result
          ? [
              { kind: "fixed", px: 8 } as const,
              ...plainSegments(d.result, {
                ...userTextStyle,
                lineHeight: 22.5,
                blankLine: 22.5,
              }),
            ]
          : []),
      ],
    }),
    [d],
  );
  const rowId = useContext(MessageRowContext);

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
    // The opening click lands on the divider before this box mounts.
    <MessageRowContext.Provider value={defaultExpanded ? rowId : null}>
      <MessageBox
        class={`result-message ${tone}`}
        height={height}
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
          {d.deferredToolUse && (
            <span>Paused on: {d.deferredToolUse.name}</span>
          )}
        </div>
        {d.invalidConfigFile && (
          <div
            class="result-meta"
            onClick={(e) => {
              e.stopPropagation();
            }}
          >
            <Markdown
              class="result-config-link"
              text={`Config file: ${configFileLink(d.invalidConfigFile.path)}`}
            />
            {d.invalidConfigFile.backup_path && (
              <Markdown
                class="result-config-link"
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
            open={d.isError && !interrupted}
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
      </MessageBox>
    </MessageRowContext.Provider>
  );
}

function SummaryMessageView({ message }: { message: DisplayMessage }) {
  const text = message.content
    .filter((b): b is { type: "text"; text: string } => b.type === "text")
    .map((b) => b.text)
    .join("\n");

  const height = useMemo<HeightModel>(
    () => ({
      inset: messageInset,
      segments: [
        { kind: "fixed", px: 24 },
        ...markdownSegments(text, proseStyle, "chat"),
      ],
    }),
    [text],
  );
  return (
    <MessageBox class="summary-message" height={height}>
      <div class="summary-header">Session Summary</div>
      <Markdown text={text} class="summary-text" />
    </MessageBox>
  );
}

const statusHeight: HeightModel = {
  inset: messageInset,
  segments: [{ kind: "fixed", px: 18 }],
};
const rateLimitHeight: HeightModel = {
  inset: messageInset,
  segments: [{ kind: "fixed", px: 40 }],
};

function RateLimitMessageView({ message }: { message: DisplayMessage }) {
  const info = message.rateLimitInfo!;
  const resetsAt = info.resetsAt
    ? new Date(info.resetsAt * 1000).toLocaleString()
    : null;

  return (
    <MessageBox class="rate-limit-message" height={rateLimitHeight}>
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
    </MessageBox>
  );
}

function CompactBoundaryMessageView({ message }: { message: DisplayMessage }) {
  const cm = message.compactMetadata;
  return (
    <MessageBox class="compact-boundary-message" height={statusHeight}>
      <span class="compact-label">Context Compacted</span>
      {cm?.trigger && <span class="compact-detail">[{cm.trigger}]</span>}
      {cm?.preTokens && (
        <span class="compact-detail">
          {cm.preTokens.toLocaleString()} tokens before
        </span>
      )}
    </MessageBox>
  );
}

function SystemUserMessage({ message }: { message: DisplayMessage }) {
  const metas = message.cydoMetas!;
  const store = useContext(TaskStoreContext);
  const subscribe = useMemo(() => {
    const tids = new Set(metas.map((meta) => meta.tid));
    tids.delete(undefined);
    return (listener: () => void) => {
      const unsubscribes = [...tids].map((tid) =>
        store!.subscribeTid(tid!)(listener),
      );
      return () => {
        for (const unsubscribe of unsubscribes) unsubscribe();
      };
    };
  }, [metas, store]);
  const cachedStatuses = useRef<readonly (string | undefined)[]>([]);
  const statuses = useLayoutExternalStore(subscribe, () => {
    const next = metas.map(({ tid }) =>
      tid === undefined ? undefined : store!.projectTid(tid, linkView)?.label,
    );
    if (
      next.length !== cachedStatuses.current.length ||
      next.some((status, index) => status !== cachedStatuses.current[index])
    )
      cachedStatuses.current = next;
    return cachedStatuses.current;
  });
  const { displays, height, imageBlocks } = useMemo(() => {
    const displays = metas.map(selectSystemUserMessageDisplay);
    // Session-start attachments stay alongside the rendered prompt.
    const imageBlocks = message.content.filter(
      (b): b is { type: "image"; data: string; media_type: string } =>
        b.type === "image" &&
        typeof (b as Record<string, unknown>).data === "string",
    );
    const height = systemUserMessageHeight(
      displays,
      metas,
      imageBlocks,
      statuses,
    );
    return { displays, height, imageBlocks };
  }, [message.content, metas, statuses]);

  const images = imageBlocks.length > 0 && (
    <div class="user-images">
      {imageBlocks.map((img, i) => (
        <UserImage key={i} {...img} />
      ))}
    </div>
  );

  if (metas.length === 1) {
    const text = message.content
      .filter((b): b is { type: "text"; text: string } => b.type === "text")
      .map((b) => b.text)
      .join("\n");
    return (
      <SystemMessagePart
        meta={metas[0]!}
        display={displays[0]!}
        text={text}
        pending={message.pending}
        images={images}
        height={height}
      />
    );
  }

  return (
    <MessageBox
      height={height}
      class={`user-message multipart-user-message${message.pending ? " pending" : ""}`}
    >
      {images}
      <div class="user-content-items">
        {metas.map((meta, index) => {
          if (meta.text === undefined)
            throw new Error("Missing text for a bundled system message");
          return (
            <SystemMessagePart
              key={index}
              meta={meta}
              display={displays[index]!}
              text={meta.text}
              pending={message.pending}
              multipart
            />
          );
        })}
      </div>
    </MessageBox>
  );
}

function SystemMessagePart({
  meta,
  display,
  text,
  pending,
  multipart,
  images,
  height,
}: {
  meta: CydoMeta;
  display: SystemPartDisplay;
  text: string;
  pending?: boolean;
  multipart?: boolean;
  images?: ComponentChildren;
  height?: HeightModel;
}) {
  const [showFull, setShowFull] = useState(false);
  const pendingClass = pending ? " pending" : "";
  const severityClass = meta.severity === "error" ? " severity-error" : "";

  const taskLink = meta.tid !== undefined && (
    <TaskLink
      tid={meta.tid}
      event={meta.source_event ?? undefined}
      layout="chip"
      testId="system-message-task-link"
    />
  );
  const toggleFull = (event: TargetedMouseEvent<HTMLDivElement>) => {
    if (event.target instanceof Element && event.target.closest(".task-link"))
      return;
    setShowFull(!showFull);
  };
  const header = taskLink ? (
    <span class="system-user-heading-with-chip">
      <span class="system-user-heading">{meta.label}</span>
      {taskLink}
    </span>
  ) : (
    meta.label
  );

  if (!display) {
    // Nudge-style: collapsed divider or expanded full text
    if (!showFull) {
      const divider = (
        <>
          <hr />
          <CydoLogo class="result-divider-icon system-user-icon cydo-tool-logo" />
          <span class="system-user-label">{header}</span>
          <hr />
        </>
      );
      const dividerClass = `result-divider system-user-message${severityClass}${pendingClass}`;
      return height ? (
        <MessageBox class={dividerClass} height={height} onClick={toggleFull}>
          {divider}
        </MessageBox>
      ) : (
        <div class={dividerClass} onClick={toggleFull}>
          {divider}
        </div>
      );
    }
    const expanded = (
      <>
        <div class="system-user-header">{header}</div>
        {images}
        <pre class="system-user-pre">{text}</pre>
      </>
    );
    return multipart ? (
      <div
        class={`user-content-item system-user-message system-user-expanded${pendingClass}`}
        onClick={toggleFull}
      >
        {expanded}
      </div>
    ) : (
      <MessageBox
        class={`user-message system-user-expanded${pendingClass}`}
        height={expandedSystemMessageHeight(height, text)}
        onClick={toggleFull}
      >
        {expanded}
      </MessageBox>
    );
  }

  // Template-style: default view shows label + vars (task_description etc.)
  // Keep "user-message" class for backward compatibility with existing selectors.
  const { body, otherVars } = display;

  const children = (
    <>
      <div class="system-user-header">
        <CydoLogo />
        {header}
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
    </>
  );
  const classes = `system-user-message${severityClass}${pendingClass}`;
  return multipart ? (
    <div class={`user-content-item ${classes}`}>{children}</div>
  ) : (
    <MessageBox class={`user-message ${classes}`} height={height}>
      {children}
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
  const raw = message.rawSource as SessionInitEvent;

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
      {raw.mcp_servers && raw.mcp_servers.length > 0 && (
        <details class="init-details">
          <summary>MCP servers ({raw.mcp_servers.length})</summary>
          <McpServerList servers={raw.mcp_servers} />
        </details>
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
  const lifecycle = message.taskLifecycle!;
  const isStarted = lifecycle.type === "task/started";
  const label = isStarted ? "Task started" : `Task ${lifecycle.status}`;
  const taskType = isStarted ? lifecycle.task_type : undefined;
  const description =
    (isStarted ? lifecycle.description : lifecycle.summary) ||
    lifecycle.task_id;

  return (
    <MessageBox
      height={statusHeight}
      class={`task-lifecycle-message${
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
    </MessageBox>
  );
}

function ControlResponseView({ message }: { message: DisplayMessage }) {
  const raw = message.rawSource as
    | { response?: { subtype?: string } }
    | undefined;
  const subtype = raw?.response?.subtype ?? "unknown";
  return (
    <MessageBox class="control-response-message" height={statusHeight}>
      <span class="control-response-label">Control response</span>
      <span class="control-response-subtype">{subtype}</span>
    </MessageBox>
  );
}

function SystemTextMessage({
  message,
  devMode,
}: {
  message: DisplayMessage;
  devMode: boolean;
}) {
  const { subtype } = message;
  const { text, headline, details, height } = useMemo(() => {
    const text = message.content
      .filter(
        (block): block is { type: "text"; text: string } =>
          block.type === "text",
      )
      .map((block) => block.text)
      .join("\n");
    const [headline = "Protocol parse error", ...rest] =
      subtype === "parse_error" ? text.split("\n") : [];
    const details = rest.join("\n").trim();
    const preStyle = { ...userTextStyle, charWidth: 7.3 };
    const segments: Segment[] =
      subtype === "stderr"
        ? [
            { kind: "fixed", px: 20 },
            ...plainSegments(stripAnsi(text), preStyle),
          ]
        : [
            { kind: "fixed", px: 24 },
            ...plainSegments(
              subtype === "parse_error" ? headline : text,
              preStyle,
            ),
          ];
    if (details) {
      segments.push({ kind: "fixed", px: 18 });
      if (devMode)
        segments.push(
          { kind: "fixed", px: 24 },
          ...plainSegments(details, preStyle),
        );
    }
    return {
      text,
      headline,
      details,
      height: { inset: userMessageInset, segments },
    };
  }, [message, subtype, devMode]);

  if (subtype === "stderr") {
    return (
      <MessageBox class="stderr-message" height={height}>
        <span class="stderr-badge">stderr</span>
        <pre class="stderr-content">
          {hasAnsi(text) ? renderAnsi(text) : text}
        </pre>
      </MessageBox>
    );
  }
  if (subtype === "parse_error") {
    if (!devMode && headline.startsWith("Unrecognized agent data")) return null;
    return (
      <MessageBox class="system-message" height={height}>
        <pre>{headline}</pre>
        {details && (
          <details
            open={devMode}
            data-message-default-open={devMode ? "" : undefined}
          >
            <summary>Details</summary>
            <pre>{details}</pre>
          </details>
        )}
      </MessageBox>
    );
  }
  return (
    <MessageBox class="system-message" height={height}>
      <pre>{text}</pre>
    </MessageBox>
  );
}

const MessageView = memo(
  function MessageView({
    msg,
    tid,
    taskUuid,
    onViewFile,
    browseOnlyReason,
    onFork,
    onUndo,
    undoMenu,
    fileRevertRefusal,
    onUndoSelect,
    onUndoDismiss,
    onUnsend,
    onSendNow,
    sendNowPending,
    onRecall,
    taskEnding,
    onBackgroundToolCall,
    approveRetryDisabledReason,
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
    taskUuid: string;
    onViewFile?: (filePath: string) => void;
    browseOnlyReason?: string;
    onFork?: (anchor: string) => void;
    onUndo?: (anchor: string) => void;
    undoMenu?: UndoPending;
    fileRevertRefusal?: string;
    onUndoSelect?: UndoSelection;
    onUndoDismiss?: () => void;
    onUnsend?: (nonce: string) => void;
    onSendNow?: (nonce: string) => void;
    sendNowPending?: boolean;
    onRecall?: (tid: number, id: string) => void;
    taskEnding?: boolean;
    onBackgroundToolCall?: (toolUseId: string) => void;
    approveRetryDisabledReason?: string;
    onApproveRetry?: (toolName: string, input: unknown) => void;
    onEdit?: (uuid: string, content: string) => void;
    onEditRaw?: (seq: number, content: string) => void;
    actionUuid?: string;
    nativeUuidAmbiguous: boolean;
    actionBoundary?: ReturnType<typeof historyBoundaryOf>;
    itemEnrichments?: Map<string, ItemEnrichment>;
  }) {
    const resolvedBlocks = useTaskBlocks(
      taskUuid,
      msg.type === "assistant" ? msg.blockIds : undefined,
    );
    const childrenByTool = useToolChildren(taskUuid, resolvedBlocks);
    const devMode = useDevMode();
    const [showSource, setShowSource] = useState(false);
    const [editing, setEditing] = useState(false);
    usePaneHold(editing);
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
    }${actionBoundary?.checkpoint_uuid ? " (file checkpoint available)" : ""}`;

    const unsendLabel =
      "Un-send this queued message, restoring it to the composer";

    const sendNowLabel =
      "Send now: deliver queued messages now; the current reply or tool may be interrupted";

    if (msg.subtype === "metadata" && !devMode) return null;

    let inner;
    let badgeRow = null;
    switch (msg.type) {
      case "user": {
        inner = msg.cydoMetas ? (
          <SystemUserMessage message={msg} />
        ) : (
          <UserMessage message={msg} tid={tid} />
        );
        const badges = messageBadges(msg);
        badgeRow = (
          <MessageBadges
            badges={
              msg.cydoMetas
                ? badges.filter((badge) => badge.nativeOrigin)
                : badges
            }
          />
        );
        break;
      }
      case "diagnostic": {
        const body = msg.content
          .filter((block) => block.type === "text")
          .map((block) => block.text)
          .join("\n");
        inner = <TaskDiagnosticView {...msg.diagnostic!} body={body} />;
        break;
      }
      case "assistant":
        badgeRow = <MessageBadges badges={messageBadges(msg)} />;
        inner = (
          <AssistantMessage
            topLevelSuggestionActions
            message={msg}
            resolvedBlocks={resolvedBlocks}
            taskUuid={taskUuid}
            childrenByTool={childrenByTool}
            onViewFile={onViewFile}
            taskEnding={taskEnding}
            onBackgroundToolCall={onBackgroundToolCall}
            approveRetryDisabledReason={approveRetryDisabledReason}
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
        } else if (msg.subtype === "task_waiting") {
          inner = (
            <TaskWaitingView
              waiting={(msg.rawSource as CydoTaskWaitingEvent).waiting}
            />
          );
        } else if (msg.subtype === "task_lifecycle") {
          inner = <TaskLifecycleView message={msg} />;
        } else if (msg.subtype === "control_response") {
          inner = <ControlResponseView message={msg} />;
        } else {
          inner = <SystemTextMessage message={msg} devMode={devMode} />;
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
          {userCopyText && !msg.cydoMetas && <CopyButton text={userCopyText} />}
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
          {onRecall && msg.outboxRow?.recallable && (
            <button
              type="button"
              class="msg-action-btn"
              aria-label="Return to composer"
              title="Return to composer"
              onClick={() => {
                onRecall(tid, msg.nonce!);
              }}
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: undoIcon }}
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
          {onSendNow && msg.nonce && (
            <button
              class="msg-action-btn send-now-btn"
              onClick={() => {
                onSendNow(msg.nonce!);
              }}
              aria-label={sendNowLabel}
              title={sendNowLabel}
              disabled={sendNowPending}
              aria-busy={sendNowPending || undefined}
            >
              <span
                class="action-icon"
                dangerouslySetInnerHTML={{ __html: sendNowIcon }}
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
                  __html: actionBoundary?.checkpoint_uuid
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
                conversationDisabledReason={browseOnlyReason}
                fileRevertRefusal={fileRevertRefusal}
                onDismiss={onUndoDismiss}
                onRefresh={() => {
                  onUndo(undoMenu.anchor);
                }}
              />
            )}
        </div>
        {editing && onEdit ? (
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
          <MessageRowContext.Provider value={msg.id}>
            {badgeRow}
            {inner}
            {msg.contextRecords?.length ? (
              <ContextDisclosure records={msg.contextRecords} variant="line" />
            ) : null}
            {msg.type !== "assistant" &&
              msg.type !== "result" &&
              (msg.type !== "user" || msg.cydoMetas) && (
                <ExtraFields extras={msg.extraFields} />
              )}
          </MessageRowContext.Provider>
        )}
        {uuid && onFork && (
          <div class="message-actions message-actions-bottom">
            <button
              class="msg-action-btn fork-btn"
              data-fork-tid={tid}
              data-fork-anchor={uuid}
              disabled={browseOnlyReason !== undefined}
              onClick={() => {
                onFork(uuid);
              }}
              title={browseOnlyReason ?? "Fork session after this point"}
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
    prev.taskUuid === next.taskUuid &&
    prev.tid === next.tid &&
    prev.onViewFile === next.onViewFile &&
    prev.browseOnlyReason === next.browseOnlyReason &&
    prev.onFork === next.onFork &&
    prev.onUndo === next.onUndo &&
    prev.undoMenu === next.undoMenu &&
    prev.fileRevertRefusal === next.fileRevertRefusal &&
    prev.onUndoSelect === next.onUndoSelect &&
    prev.onUndoDismiss === next.onUndoDismiss &&
    prev.onUnsend === next.onUnsend &&
    prev.onSendNow === next.onSendNow &&
    prev.sendNowPending === next.sendNowPending &&
    prev.onRecall === next.onRecall &&
    prev.taskEnding === next.taskEnding &&
    prev.onBackgroundToolCall === next.onBackgroundToolCall &&
    prev.approveRetryDisabledReason === next.approveRetryDisabledReason &&
    prev.onApproveRetry === next.onApproveRetry &&
    prev.onEdit === next.onEdit &&
    prev.onEditRaw === next.onEditRaw &&
    prev.actionBoundary?.kind === next.actionBoundary?.kind &&
    prev.actionBoundary?.checkpoint_uuid ===
      next.actionBoundary?.checkpoint_uuid &&
    prev.actionUuid === next.actionUuid &&
    prev.nativeUuidAmbiguous === next.nativeUuidAmbiguous &&
    prev.itemEnrichments === next.itemEnrichments,
);

/** A provisional submission awaiting the agent's replay, including queued messages. */
function isUnsendable(msg: DisplayMessage): boolean {
  return (
    msg.type === "user" &&
    msg.isProvisional === true &&
    msg.nonce !== undefined &&
    (msg.ackState === 3 || msg.ackState === 2)
  );
}

function isScrolledUp(el: HTMLElement) {
  return el.scrollTop < -1;
}

const outboxPlaceholders = new WeakMap<PendingOutboxEntry, DisplayMessage>();

function outboxPlaceholder(
  entry: PendingOutboxEntry,
  inputState: TaskInputState,
): DisplayMessage {
  const label =
    entry.state === "sealing"
      ? undefined
      : entry.state === "sending"
        ? "Sending…"
        : inputState === "stopped" || inputState === "starting"
          ? "Starting…"
          : "Queued";
  const cached = outboxPlaceholders.get(entry);
  if (cached && cached.outboxRow?.label === label) return cached;
  const placeholder: DisplayMessage = {
    id: browserSubmissionMessageId(entry.id),
    type: "user",
    content: [{ type: "text", text: entry.text }],
    ackState: 4,
    nonce: entry.id,
    outboxRow: {
      label,
      images: entry.images,
      recallable: entry.state === "queued",
    },
  };
  outboxPlaceholders.set(entry, placeholder);
  return placeholder;
}

export function MessageList({
  containerRef,
  onScrollStateChange,
  isActive = true,
  taskTid,
  messages,
  replacementEvents,
  userBeforeWindow,
  historyWindow,
  historyOperations,
  taskUuid,
  bandStatus,
  compactOutputChars,
  browseOnlyReason,
  onFork,
  onUndo,
  undoPending,
  fileRevertRefusal,
  onUndoConfirm,
  onUndoDismiss,
  onUnsend,
  onSendNow,
  pendingSendNow,
  onRecall,
  taskEnding,
  onBackgroundToolCall,
  approveRetryDisabledReason,
  onApproveRetry,
  onEditMessage,
  onEditRawEvent,
  onViewFile,
  itemEnrichments,
  conditionWait,
  statusFile,
  conditionPaused,
  conditionWaking,
  conditionDisconnected,
  onCheckConditionWait,
  subtaskEnd,
}: Props) {
  const innerRef = useRef<HTMLDivElement>(null);
  const anchoringSuspended = useRef(false);
  const reportScroll = useRef(onScrollStateChange);
  // A hidden pane can report zero without losing its scroll position.
  reportScroll.current = isActive ? onScrollStateChange : undefined;
  const sampleScroll = useCallback(() => {
    const el = containerRef.current!;
    const up = isScrolledUp(el);
    el.style.overflowAnchor =
      !anchoringSuspended.current && up ? "auto" : "none";
    reportScroll.current?.(up);
  }, [containerRef]);
  const { list, width } = useListWidth(
    containerRef,
    onScrollStateChange && {
      contentRef: innerRef,
      onResize: sampleScroll,
    },
  );
  const activation = useRowActivation(containerRef);
  const heightContext = useMemo(
    () => (width === 0 ? null : { taskUuid, list, width }),
    [taskUuid, list, width],
  );
  const { items: pending, inputState } = usePendingOutbox(taskTid);

  // Compose outbox entries at render time: show synthetic ack-4 placeholders
  // for sends whose identity is absent from the timeline.
  const composedMessages = useMemo(() => {
    if (pending.length === 0) return messages;
    const existingIdentities = new Set(
      messages.flatMap((message) =>
        message.type === "user" ? submissionIdentities(message) : [],
      ),
    );
    const extras = pending
      .filter((entry) => !existingIdentities.has(entry.id))
      .map((entry) => outboxPlaceholder(entry, inputState));
    return extras.length === 0 ? messages : [...messages, ...extras];
  }, [messages, pending, inputState]);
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

  const handleSendNow = useMemo(
    () =>
      onSendNow &&
      ((nonce: string) => {
        onSendNow(taskTid, nonce);
      }),
    [onSendNow, taskTid],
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
  const handleEditMessage = useMemo(
    () =>
      onEditMessage
        ? (uuid: string, content: string) => {
            onEditMessage(taskTid, uuid, content);
          }
        : undefined,
    [onEditMessage, taskTid],
  );
  const handleEditRawEvent = useMemo(
    () =>
      onEditRawEvent
        ? (seq: number, content: string) => {
            onEditRawEvent(taskTid, seq, content);
          }
        : undefined,
    [onEditRawEvent, taskTid],
  );

  const historyExpanding = historyWindow?.expanding === true;

  // On session switch, scroll to bottom (scrollTop 0 = bottom in column-reverse).
  const prevTaskTid = useRef(taskTid);
  useLayoutEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    if (prevTaskTid.current !== taskTid) {
      prevTaskTid.current = taskTid;
      el.scrollTop = 0;
    }
    if (historyExpanding) {
      anchoringSuspended.current = true;
      el.style.overflowAnchor = "none";
    }
  });

  useLayoutEffect(() => {
    if (isActive) sampleScroll();
  }, [isActive, sampleScroll, onScrollStateChange, taskTid]);

  useLayoutEffect(
    () => () => {
      onScrollStateChange?.(false);
    },
    [onScrollStateChange, taskTid],
  );

  // Publishing expanded history remounts the message rows. Keep anchoring
  // off in the publishing commit and restore the policy in this effect.
  useEffect(() => {
    const el = containerRef.current;
    if (!el) return;
    anchoringSuspended.current = historyExpanding;
    sampleScroll();
    el.addEventListener("scroll", sampleScroll, { passive: true });
    return () => {
      el.removeEventListener("scroll", sampleScroll);
    };
  }, [containerRef, historyExpanding, sampleScroll]);

  const rows = useMemo(() => {
    const topLevelMessages = composedMessages.filter((m) => !m.parentToolUseId);
    const waiting = topLevelMessages.findIndex(
      (m) => m.subtype === "task_waiting",
    );
    if (waiting >= 0)
      topLevelMessages.push(...topLevelMessages.splice(waiting, 1));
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

    return topLevelMessages.map((msg) => {
      const boundary = historyBoundaryOf(msg, replacementEvents);
      const operationKind =
        boundary?.kind === "user" && msg === firstUserMessage
          ? "first_user"
          : boundary?.kind;
      return {
        msg,
        boundary,
        isForkable:
          !msg.retracted &&
          !!operationKind &&
          !!historyOperations?.fork[operationKind],
        isUndoable:
          !msg.retracted &&
          !!operationKind &&
          !!historyOperations?.undo[operationKind] &&
          !(
            operationKind === "first_user" &&
            historyOperations.undo.first_user === "jsonl" &&
            boundary?.anchor.startsWith("line:")
          ),
        isUnsendable: isUnsendable(msg),
      };
    });
  }, [
    composedMessages,
    userBeforeWindow,
    replacementEvents,
    historyOperations,
  ]);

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
        <MessageListHeightContext.Provider value={heightContext}>
          <RowActivationContext.Provider value={activation}>
            <div class="message-list-inner" ref={innerRef}>
              {historyWindow && historyWindow.start > 0 && (
                <HistoryWindowRow {...historyWindow} />
              )}
              {rows.map(
                ({ msg, boundary, isForkable, isUndoable, isUnsendable }) => {
                  const actionUuid = boundary?.anchor;
                  const setup = msg.setupContext?.length ? (
                    <ContextDisclosure
                      records={msg.setupContext}
                      variant="setup"
                    />
                  ) : null;
                  const isCompaction = msg.type === "compact_boundary";
                  return (
                    <Fragment key={msg.id}>
                      {!isCompaction && setup}
                      <MessageView
                        msg={msg}
                        tid={taskTid}
                        taskUuid={taskUuid}
                        browseOnlyReason={browseOnlyReason}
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
                        fileRevertRefusal={
                          isUndoable ? fileRevertRefusal : undefined
                        }
                        onUndoSelect={handleUndoSelect}
                        onUndoDismiss={handleUndoDismiss}
                        onUnsend={isUnsendable ? handleUnsend : undefined}
                        onSendNow={isUnsendable ? handleSendNow : undefined}
                        sendNowPending={
                          isUnsendable &&
                          pendingSendNow?.has(`${taskTid}:${msg.nonce}`)
                        }
                        onRecall={onRecall}
                        taskEnding={taskEnding}
                        onBackgroundToolCall={handleBackgroundToolCall}
                        approveRetryDisabledReason={approveRetryDisabledReason}
                        onApproveRetry={handleApproveRetry}
                        onEdit={
                          msg.type === "user" ? handleEditMessage : undefined
                        }
                        onEditRaw={handleEditRawEvent}
                        actionUuid={actionUuid}
                        nativeUuidAmbiguous={nativeUuidAmbiguousOf(
                          msg,
                          replacementEvents,
                        )}
                        actionBoundary={boundary}
                        itemEnrichments={itemEnrichments}
                      />
                      {isCompaction && setup}
                    </Fragment>
                  );
                },
              )}
              {conditionWait && (
                <ConditionWaitSection
                  wait={conditionWait}
                  paused={conditionPaused}
                  waking={conditionWaking === true}
                  disconnected={conditionDisconnected}
                  onCheck={
                    onCheckConditionWait &&
                    (() => {
                      onCheckConditionWait(taskTid);
                    })
                  }
                />
              )}
              {statusFile && <TaskStatusView status={statusFile} />}
              {subtaskEnd && <SubtaskEndFooter end={subtaskEnd} />}
            </div>
          </RowActivationContext.Provider>
        </MessageListHeightContext.Provider>
      </div>
    </ReplacementEventsContext.Provider>
  );
}
