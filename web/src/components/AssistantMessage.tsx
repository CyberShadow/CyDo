import { Fragment, h } from "preact";
import { memo } from "preact/compat";
import { useState } from "preact/hooks";
import type { DisplayMessage, Block, ItemEnrichment } from "../types";
import { itemBlockKey } from "../types";
import type { ItemDenier } from "../protocol";
import { Markdown } from "./Markdown";
import { TaskDiagnosticView } from "./TaskDiagnosticView";
import { ToolCall } from "./ToolCall";
import { UserMessage } from "./UserMessage";
import { hasAnsi, renderAnsi } from "../ansi";
import { StickyScroll } from "./StickyScroll";
import { SourceView } from "./SourceView";
import { useDevMode } from "../devMode";
import viewSourceIcon from "../icons/view-source.svg?raw";

function shallowArrayEqual<T>(a: T[], b: T[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/** Best-effort parse of an incomplete JSON string by closing open delimiters.
 *
 * Returns a valid object for any non-empty input (never null). When the input
 * ends mid-value, falls back to the last structurally complete position. */
function tryParsePartialJson(partial: string): Record<string, unknown> {
  if (!partial) return {};
  try {
    return JSON.parse(partial) as Record<string, unknown>;
  } catch {}

  let s = partial;

  // Phase 1: Close any open string.
  // If the string ends with an odd number of backslashes, complete the
  // dangling escape sequence so the closing quote isn't consumed by it.
  let inString = false;
  for (let i = 0; i < s.length; i++) {
    if (s[i] === "\\" && inString) {
      i++;
      continue;
    }
    if (s[i] === '"') inString = !inString;
  }
  if (inString) {
    let trailingBs = 0;
    for (let j = s.length - 1; j >= 0; j--) {
      if (s[j] === "\\") trailingBs++;
      else break;
    }
    if (trailingBs % 2 === 1) s += "\\";
    s += '"';
  }

  // Phase 2: Walk through tracking brackets and recording "clean boundary"
  // snapshots — positions where truncating + closing brackets yields valid JSON.
  const snapshots: Array<{ pos: number; stack: string[] }> = [];
  const stack: string[] = [];
  inString = false;
  for (let i = 0; i < s.length; i++) {
    if (s[i] === "\\" && inString) {
      i++;
      continue;
    }
    if (s[i] === '"') {
      inString = !inString;
      continue;
    }
    if (inString) continue;
    if (s[i] === "{" || s[i] === "[") {
      stack.push(s[i] === "{" ? "}" : "]");
      snapshots.push({ pos: i + 1, stack: [...stack] });
    } else if (s[i] === "}" || s[i] === "]") {
      stack.pop();
      snapshots.push({ pos: i + 1, stack: [...stack] });
    } else if (s[i] === ",") {
      snapshots.push({ pos: i, stack: [...stack] });
    }
  }

  // Phase 3: Try parsing with computed closers, then fall back to snapshots
  const closers = [...stack].reverse().join("");
  try {
    return JSON.parse(s + closers) as Record<string, unknown>;
  } catch {}
  for (let i = snapshots.length - 1; i >= 0; i--) {
    const snap = snapshots[i]!;
    const c = [...snap.stack].reverse().join("");
    try {
      return JSON.parse(s.slice(0, snap.pos) + c) as Record<string, unknown>;
    } catch {}
  }

  return {};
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
  if (!hasSource) return children;
  return (
    <div class={`message-wrapper${showSource ? " show-source" : ""}`}>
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
      {showSource ? <SourceView msg={msg} tid={tid} /> : children}
    </div>
  );
}

interface Props {
  message: DisplayMessage;
  resolvedBlocks: Block[];
  resolvedBlocksByMsg?: Map<string, Block[]>;
  childrenByParent?: Map<string, DisplayMessage[]>;
  onViewFile?: (filePath: string) => void;
  onBackgroundToolCall?: (toolUseId: string) => void;
  /** Overrule an auto mode classifier denial; absent when not possible. */
  onApproveRetry?: (toolName: string, input: unknown) => void;
  sessionId?: number | null;
  semanticSelectors?: boolean;
  itemEnrichments?: Map<string, ItemEnrichment>;
}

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
}: {
  by: ItemDenier;
  reason?: string;
  onApprove?: () => void;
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
          class="approve-retry-btn"
          disabled={approved}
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
    resolvedBlocksByMsg,
    childrenByParent,
    onViewFile,
    onBackgroundToolCall,
    onApproveRetry,
    sessionId,
    semanticSelectors = true,
    itemEnrichments,
  }: Props) {
    const devMode = useDevMode();
    const isStreaming = message.streaming === true;
    const isSynthetic = message.model === "<synthetic>";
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
      <div
        class={`message assistant-message${isStreaming ? " streaming" : ""}${
          isSynthetic ? " synthetic-message" : ""
        }${message.retracted ? " retracted-message" : ""}`}
      >
        {(message.isSidechain || isSynthetic || message.retracted) && (
          <div class="message-meta">
            {message.isSidechain && (
              <span class="meta-badge sidechain">sub-agent</span>
            )}
            {isSynthetic && <span class="meta-badge synthetic">synthetic</span>}
            {message.retracted && (
              <span
                class="meta-badge retracted"
                title="Withdrawn by the agent: the model no longer sees this response"
              >
                retracted
              </span>
            )}
          </div>
        )}
        {blocksToRender.map((block, i) => {
          const itemId = block.itemId;

          const blockExtras = { ...(block.extras ?? {}) };
          const caller = blockExtras.caller;
          if (
            caller &&
            typeof caller === "object" &&
            (caller as Record<string, unknown>).type === "direct"
          ) {
            delete blockExtras.caller;
          }
          const blockExtraEl =
            devMode && Object.keys(blockExtras).length > 0 ? (
              <div class="unknown-extra-fields">
                {Object.entries(blockExtras).map(([k, v]) => (
                  <div key={k} class="tool-input-field">
                    <span class="field-label">{k}:</span>
                    <span class="field-value">
                      {" "}
                      {typeof v === "string" ? v : JSON.stringify(v)}
                    </span>
                  </div>
                ))}
              </div>
            ) : null;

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
            return (
              <Fragment key={itemId}>
                {block.completed ? (
                  <Markdown
                    text={block.text}
                    class="text-content"
                    {...assistantTextAttrs}
                  />
                ) : (
                  <div
                    class="text-content streaming-text"
                    {...assistantTextAttrs}
                  >
                    {block.text ? (
                      <Markdown text={block.text} />
                    ) : (
                      <span class="cursor" />
                    )}
                  </div>
                )}
                {blockExtraEl}
              </Fragment>
            );
          }

          if (block.type === "tool_use") {
            if (!block.name && !block.completed) {
              // Tool name not yet arrived
              return (
                <div key={itemId} class="tool-streaming">
                  <span class="tool-label">Tool call building...</span>
                  <pre>{block.text}</pre>
                </div>
              );
            }
            if (block.name) {
              const nested = childrenByParent?.get(block.itemId);
              return (
                <Fragment key={itemId}>
                  <ToolCall
                    name={block.name}
                    toolServer={block.toolServer}
                    toolSource={block.toolSource}
                    driver={block.driver}
                    toolUseId={block.itemId}
                    streaming={!block.completed}
                    input={
                      block.completed
                        ? ((block.input as
                            | Record<string, unknown>
                            | undefined) ?? {})
                        : ((block.input as
                            | Record<string, unknown>
                            | undefined) ?? tryParsePartialJson(block.text))
                    }
                    result={block.completed ? block.result : undefined}
                    nativeTask={
                      block.nativeTask?.foreground
                        ? undefined
                        : block.nativeTask
                    }
                    onBackground={
                      block.nativeTask?.foreground === true &&
                      block.nativeTask.status === "running" &&
                      block.result === undefined
                        ? onBackgroundToolCall
                        : undefined
                    }
                    permission={block.permission}
                    onViewFile={onViewFile}
                    enrichment={itemEnrichments?.get(
                      itemBlockKey(message.id, block.itemId),
                    )}
                  >
                    {block.denial !== undefined && (
                      <ToolDenial
                        by={block.denial.by}
                        reason={block.denial.reason}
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
                          if (child.type === "assistant") {
                            return (
                              <NestedMessageWrapper
                                key={child.id}
                                msg={child}
                                tid={sessionId ?? 0}
                              >
                                <AssistantMessage
                                  message={child}
                                  resolvedBlocks={
                                    resolvedBlocksByMsg?.get(child.id) ?? []
                                  }
                                  resolvedBlocksByMsg={resolvedBlocksByMsg}
                                  childrenByParent={childrenByParent}
                                  onViewFile={onViewFile}
                                  onBackgroundToolCall={onBackgroundToolCall}
                                  onApproveRetry={onApproveRetry}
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
              </div>
            );
          }

          // Unknown block type
          if (!devMode) return null;
          return (
            <div key={i} class="unknown-block">
              <div class="unknown-block-label">
                Unknown block type: {block.type}
              </div>
              <pre>{JSON.stringify(block, null, 2)}</pre>
              {blockExtraEl}
            </div>
          );
        })}
        {devMode &&
          message.extraFields &&
          Object.keys(message.extraFields).length > 0 && (
            <div class="unknown-extra-fields">
              {Object.entries(message.extraFields).map(([k, v]) => (
                <div key={k} class="tool-input-field">
                  <span class="field-label">{k}:</span>
                  <span class="field-value">
                    {" "}
                    {typeof v === "string" ? v : JSON.stringify(v)}
                  </span>
                </div>
              ))}
            </div>
          )}
      </div>
    );
  },
  (prev, next) =>
    prev.message === next.message &&
    shallowArrayEqual(prev.resolvedBlocks, next.resolvedBlocks) &&
    prev.childrenByParent === next.childrenByParent &&
    prev.itemEnrichments === next.itemEnrichments &&
    prev.resolvedBlocksByMsg === next.resolvedBlocksByMsg &&
    prev.onViewFile === next.onViewFile &&
    prev.onBackgroundToolCall === next.onBackgroundToolCall &&
    prev.onApproveRetry === next.onApproveRetry &&
    prev.sessionId === next.sessionId &&
    prev.semanticSelectors === next.semanticSelectors,
);
