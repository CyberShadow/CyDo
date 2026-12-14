import { SuggestionChipContext } from "./SuggestionChip";
import { unknownBlockExtras } from "../toolResultFields";
import { ExtraFields } from "./ExtraFields";
import { Fragment, h } from "preact";
import { memo } from "preact/compat";
import { useContext, useState } from "preact/hooks";
import type { DisplayMessage, Block, ItemEnrichment } from "../types";
import { itemBlockKey } from "../types";
import type { ItemDenier } from "../protocol";
import { Markdown } from "./Markdown";
import { TaskDiagnosticView } from "./TaskDiagnosticView";
import { ToolCall } from "./ToolCall";
import { toolInput } from "../toolInput";
import {
  MessageBadges,
  isSyntheticAssistant,
  messageBadges,
} from "./MessageBadges";
import { UserMessage } from "./UserMessage";
import { hasAnsi, renderAnsi } from "../ansi";
import { StickyScroll } from "./StickyScroll";
import { SourceView } from "./SourceView";
import type { TimelineChildren } from "../lib/timeline";
import { useTaskBlocks, useToolChildren } from "../useTaskStore";
import { useDevMode } from "../devMode";
import { MessageBox } from "./MessageBox";
import viewSourceIcon from "../icons/view-source.svg?raw";

function shallowArrayEqual<T>(a: T[], b: T[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/** Wrapper for nested subagent messages — adds a "view source" toggle
 *  with full Raw/Abstract tabs (same as top-level messages). */
function NestedMessageWrapper({
  msg,
  tid,
  children,
}: {
  msg: DisplayMessage;
  tid: number;
  children: h.JSX.Element;
}) {
  const [showSource, setShowSource] = useState(false);
  const hasSource = msg.rawSource != null;
  return (
    <div class={`message-wrapper${showSource ? " show-source" : ""}`}>
      {hasSource && (
        <div class="message-actions">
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
        </div>
      )}
      {showSource ? (
        <SourceView msg={msg} tid={tid} />
      ) : (
        <>
          <MessageBadges badges={messageBadges(msg)} />
          {children}
        </>
      )}
    </div>
  );
}

type Props = {
  message: DisplayMessage;
  resolvedBlocks: Block[];
  onViewFile?: (filePath: string) => void;
  taskEnding?: boolean;
  onBackgroundToolCall?: (toolUseId: string) => void;
  /** Overrule an auto mode classifier denial; absent when not possible. */
  retryDisabledReason?: string;
  onApproveRetry?: (toolName: string, input: unknown) => void;
  sessionId?: number | null;
  semanticSelectors?: boolean;
  topLevelSuggestionActions?: boolean;
  itemEnrichments?: Map<string, ItemEnrichment>;
} & (
  | { taskUuid: string; childrenByTool?: TimelineChildren }
  | { taskUuid?: undefined; childrenByTool?: undefined }
);

const denierHeadlines: Record<ItemDenier, string> = {
  classifier: "Blocked by the auto mode classifier",
  settingsRule: "Blocked by a deny rule in the agent's settings",
  backgroundAgent:
    "Blocked: this call needs approval, which the agent could not ask for",
};

/** A tool call the agent refused without asking anyone. A classifier denial
 *  may be overruled: a person approves the call once for the agent to retry. */
function ToolDenial({
  by,
  reason,
  onApprove,
  disabledReason,
}: {
  by: ItemDenier;
  reason?: string;
  onApprove?: () => void;
  disabledReason?: string;
}) {
  const [approved, setApproved] = useState(false);
  return (
    <div class="tool-denial">
      <span class="tool-denial-reason">
        {denierHeadlines[by]}
        {reason ? `: ${reason}` : ""}
      </span>
      {by === "classifier" && onApprove && (
        <button
          class="btn approve-retry-btn"
          disabled={approved || disabledReason !== undefined}
          title={disabledReason}
          onClick={() => {
            setApproved(true);
            onApprove();
          }}
        >
          {approved ? "Approved" : "Approve & retry"}
        </button>
      )}
    </div>
  );
}

export const AssistantMessage = memo(
  function AssistantMessage({
    message,
    resolvedBlocks,
    taskUuid,
    childrenByTool,
    onViewFile,
    taskEnding,
    onBackgroundToolCall,
    onApproveRetry,
    retryDisabledReason,
    sessionId,
    semanticSelectors = true,
    topLevelSuggestionActions = false,
    itemEnrichments,
  }: Props) {
    const suggestionActions = useContext(SuggestionChipContext);
    const devMode = useDevMode();
    const isStreaming = message.streaming === true;
    const isSynthetic = isSyntheticAssistant(message);
    const blocksToRender = resolvedBlocks;
    const assistantTextAttrs: {
      "data-testid"?: string;
      "data-block-type"?: string;
    } = semanticSelectors
      ? {
          "data-testid": "assistant-text",
          "data-block-type": "assistant-text",
        }
      : {};
    return (
      <MessageBox
        class={`assistant-message${isStreaming ? " streaming" : ""}${
          isSynthetic ? " synthetic-message" : ""
        }${message.retracted ? " retracted-message" : ""}`}
      >
        {blocksToRender.map((block, i) => {
          const itemId = block.itemId;

          const blockExtraEl = (
            <ExtraFields extras={unknownBlockExtras(block.extras)} />
          );

          if (block.type === "thinking") {
            return (
              <Fragment key={itemId}>
                <div
                  class={`thinking-block${block.narration ? " narration" : ""}`}
                  {...(block.narration
                    ? { "data-testid": "assistant-narration" }
                    : {})}
                >
                  {block.narration && (
                    <span
                      class="meta-badge summary"
                      title="A summary the agent wrote of its progress, not its reasoning"
                    >
                      summary
                    </span>
                  )}
                  {block.text.trim() === "" ? (
                    <div
                      class={`thinking-text thinking-dots${block.completed ? "" : " thinking-dots-active"}`}
                      aria-label="thinking"
                      data-testid="thinking-dots"
                    />
                  ) : (
                    <Markdown
                      text={block.text}
                      class={block.narration ? "text-content" : "thinking-text"}
                    />
                  )}
                </div>
                {blockExtraEl}
              </Fragment>
            );
          }

          if (block.type === "command_output") {
            return (
              <pre
                key={itemId}
                class="text-content command-output"
                {...assistantTextAttrs}
              >
                <span>{block.text}</span>
              </pre>
            );
          }

          if (block.type === "text") {
            // Keep Markdown mounted through completion to preserve source view,
            // link expansion, selection, and focus.
            return (
              <div
                key={itemId}
                data-outline-key={itemBlockKey(message.id, itemId)}
              >
                {block.text ? (
                  <SuggestionChipContext.Provider
                    value={topLevelSuggestionActions ? suggestionActions : null}
                  >
                    <Markdown
                      text={block.text}
                      suggestions
                      streaming={!block.completed}
                      class={`text-content${block.completed ? "" : " streaming-text"}`}
                      {...assistantTextAttrs}
                    />
                  </SuggestionChipContext.Provider>
                ) : !block.completed ? (
                  <div
                    class="text-content streaming-text"
                    {...assistantTextAttrs}
                  >
                    <span class="cursor" />
                  </div>
                ) : null}
                {blockExtraEl}
              </div>
            );
          }

          if (block.type === "tool_use") {
            if (!block.name && !block.completed) {
              // Tool name not yet arrived
              return (
                <div key={itemId} class="tool-streaming">
                  <span class="tool-label">Tool call building...</span>
                  <pre>{block.text}</pre>
                  {blockExtraEl}
                </div>
              );
            }
            if (block.name) {
              const nested = childrenByTool?.get(block.itemId);
              const enrichment = itemEnrichments?.get(
                itemBlockKey(message.id, block.itemId),
              );
              const nativeForeground =
                block.nativeTask?.foreground === true &&
                block.nativeTask.status === "running";
              const cydoBlocked =
                !taskEnding && enrichment?.waiting !== undefined;
              const onBackground =
                block.result === undefined && (nativeForeground || cydoBlocked)
                  ? onBackgroundToolCall
                  : undefined;
              return (
                <Fragment key={itemId}>
                  <ToolCall
                    name={block.name}
                    toolServer={block.toolServer}
                    toolSource={block.toolSource}
                    driver={block.driver}
                    toolUseId={block.itemId}
                    outlineKey={itemBlockKey(message.id, itemId)}
                    streaming={!block.completed}
                    input={toolInput(block)}
                    ask={
                      block.ask || block.input != null
                        ? {
                            questions: block.ask?.questions,
                            answers:
                              block.completed && !block.denial
                                ? block.ask?.answers
                                : undefined,
                            comment:
                              block.completed && !block.denial
                                ? block.ask?.comment
                                : undefined,
                          }
                        : undefined
                    }
                    result={block.completed ? block.result : undefined}
                    contextRecords={block.contextRecords}
                    nativeTask={block.nativeTask}
                    taskTid={sessionId ?? undefined}
                    onBackground={onBackground}
                    permission={block.permission}
                    onViewFile={onViewFile}
                    enrichment={enrichment}
                  >
                    {block.denial !== undefined && (
                      <ToolDenial
                        by={block.denial.by}
                        reason={block.denial.reason}
                        disabledReason={retryDisabledReason}
                        onApprove={
                          onApproveRetry &&
                          (() => {
                            onApproveRetry(block.name!, block.input ?? {});
                          })
                        }
                      />
                    )}
                    {block.stdin && (
                      <StickyScroll
                        as="pre"
                        class="tool-result streaming-stdin"
                      >
                        {block.stdin}
                      </StickyScroll>
                    )}
                    {typeof block.output === "string" &&
                      block.output &&
                      !block.result && (
                        <StickyScroll
                          as="pre"
                          class="tool-result streaming-output"
                        >
                          {hasAnsi(block.output)
                            ? renderAnsi(block.output)
                            : block.output}
                        </StickyScroll>
                      )}
                    {nested && nested.length > 0 && block.completed && (
                      <StickyScroll as="div" class="sub-agent-messages">
                        {nested.map((child) => {
                          if (
                            child.type === "assistant" &&
                            taskUuid !== undefined
                          ) {
                            return (
                              <NestedMessageWrapper
                                key={child.id}
                                msg={child}
                                tid={sessionId ?? 0}
                              >
                                <NestedAssistantMessage
                                  message={child}
                                  taskUuid={taskUuid}
                                  onViewFile={onViewFile}
                                  taskEnding={taskEnding}
                                  onBackgroundToolCall={onBackgroundToolCall}
                                  onApproveRetry={onApproveRetry}
                                  retryDisabledReason={retryDisabledReason}
                                  sessionId={sessionId}
                                  semanticSelectors={false}
                                  itemEnrichments={itemEnrichments}
                                />
                              </NestedMessageWrapper>
                            );
                          }
                          if (child.type === "user") {
                            return (
                              <NestedMessageWrapper
                                key={child.id}
                                msg={child}
                                tid={sessionId ?? 0}
                              >
                                <UserMessage message={child} />
                              </NestedMessageWrapper>
                            );
                          }
                          return null;
                        })}
                      </StickyScroll>
                    )}
                  </ToolCall>
                  {blockExtraEl}
                </Fragment>
              );
            }
            return null;
          }

          if (block.type === "diagnostic") {
            return (
              <div key={itemId} class={`content-block ${block.type}`}>
                <TaskDiagnosticView
                  severity={block.severity}
                  subject={block.subject}
                  body={block.text}
                  hookOutput={block.hookOutput}
                />
              </div>
            );
          }

          if (block.type === "unrecognized") {
            if (!devMode) return null;
            return (
              <div key={itemId} class={`content-block ${block.type}`}>
                <div class="unknown-block">
                  <div class="unknown-block-label">Unrecognized agent data</div>
                  <pre>{block.text}</pre>
                </div>
                {blockExtraEl}
              </div>
            );
          }

          // Unknown block type
          if (!devMode) return null;
          return (
            <div key={i} class="unknown-block">
              <div class="unknown-block-label">
                Unknown block type:{" "}
                {block.type === "other" ? block.itemType : block.type}
              </div>
              <pre>{JSON.stringify(block, null, 2)}</pre>
              {blockExtraEl}
            </div>
          );
        })}
        <ExtraFields extras={message.extraFields} />
      </MessageBox>
    );
  },
  (prev, next) =>
    prev.message === next.message &&
    shallowArrayEqual(prev.resolvedBlocks, next.resolvedBlocks) &&
    prev.childrenByTool === next.childrenByTool &&
    prev.itemEnrichments === next.itemEnrichments &&
    prev.taskUuid === next.taskUuid &&
    prev.onViewFile === next.onViewFile &&
    prev.taskEnding === next.taskEnding &&
    prev.onBackgroundToolCall === next.onBackgroundToolCall &&
    prev.onApproveRetry === next.onApproveRetry &&
    prev.retryDisabledReason === next.retryDisabledReason &&
    prev.sessionId === next.sessionId &&
    prev.semanticSelectors === next.semanticSelectors &&
    prev.topLevelSuggestionActions === next.topLevelSuggestionActions,
);

const NestedAssistantMessage = memo(function NestedAssistantMessage(
  props: Omit<
    Props,
    "resolvedBlocks" | "childrenByTool" | "topLevelSuggestionActions"
  > & {
    taskUuid: string;
  },
) {
  const resolvedBlocks = useTaskBlocks(props.taskUuid, props.message.blockIds);
  const childrenByTool = useToolChildren(props.taskUuid, resolvedBlocks);
  return (
    <AssistantMessage
      {...props}
      resolvedBlocks={resolvedBlocks}
      childrenByTool={childrenByTool}
    />
  );
});
