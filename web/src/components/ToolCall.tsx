import { DisclosureIcon } from "./DisclosureIcon";
import { CydoLogo } from "./CydoLogo";
import { diffLines } from "diff";
import { splitChangeLines } from "./diff/DiffView";
import {
  fixed,
  sized,
  walkHeight,
  type WalkContext,
  type Layout,
} from "../vnodeHeight";
import { fileDiffSourcePreview, type FileDiffSource } from "../lib/fileDiff";
import { DiffWithToggle } from "./diff/DiffWithToggle";
import { blockToolCall } from "../toolInput";
import {
  imageSegment,
  markdownSegments,
  plainSegments,
  preWrappedSegment,
  proseStyle,
  toolHeaderHeight,
  toolResultCap,
  toolResultHeaderHeight,
  type Segment,
} from "../messageHeight";
import { useLayoutExternalStore } from "../useLayoutExternalStore";
import { useTaskStore } from "../useTaskStore";
import { lineageLookup } from "../taskProjections";
import { formatDuration } from "../time";
import { Timestamp } from "./Timestamp";
import {
  findNativeChildTid,
  TaskIdentity,
  TaskLink,
  TaskLinkCaption,
  useTaskRoutes,
} from "./TaskLink";
import { parseCreatedTaskResult } from "../cydoToolResults";
import {
  extractResultText,
  getCydoTaskResultItems,
  unknownToolResultFields,
  thirdPartyMcpStructuredContent,
} from "../toolResultFields";
import { h, Fragment, ComponentChildren } from "preact";
import { memo } from "preact/compat";
import { useState } from "preact/hooks";
import type { AgentContextEvent, ItemPermissionStage } from "../protocol";
import type {
  CarrierWait,
  CollabAgentInput,
  CommandInput,
  ConditionWaitView,
  QuestionEventRef,
  SubAgentActivityInput,
  TaskResourceKind,
  TaskStatusFile,
} from "../generated/protocol";
import type {
  Block,
  ItemEnrichment,
  NativeTaskRun,
  TaskState,
  ToolResult,
  ToolResultContent,
} from "../types";
import { decodeStreamingAskQuestions } from "../askUserQuestion";
import type {
  AskAnswerData,
  AskData,
  AskQuestionData,
} from "../generated/protocol";
import {
  cydoAskQuestionKey,
  nativeAskQuestionKey,
  qualifiedToolKey,
  toolIs,
} from "../toolIdentity";
import {
  highlightClass,
  type Highlight,
  useHighlight,
  useHighlightRows,
  renderHighlightedSource,
  langFromPath,
  renderHighlightedRow,
} from "../highlight";
import { hasAnsi, renderAnsi, stripAnsi } from "../ansi";
import { Markdown } from "./Markdown";
import {
  LocalFileContext,
  LocalFileDocument,
  useLocalFileAccess,
} from "./LocalFileContext";
import { useTidProjection } from "../useTaskStore";
import { ContextDisclosure } from "./ContextDisclosure";
import { CodePre, CopyButton } from "./CopyButton";
import checkIcon from "../icons/check.svg?raw";
import check14Icon from "../icons/check-14.svg?raw";
import close14Icon from "../icons/close-14.svg?raw";
import play14Icon from "../icons/play-14.svg?raw";
import todoPendingIcon from "../icons/todo-pending.svg?raw";
import todoSkippedIcon from "../icons/todo-skipped.svg?raw";
import fileViewerIcon from "../icons/file-viewer.svg?raw";
import errorIcon from "../icons/error.svg?raw";
import pauseIcon from "../icons/pause.svg?raw";
import clockIcon from "../icons/clock.svg?raw";
import { iconHtml } from "../icons/iconHtml";
import questionIcon from "../icons/question.svg?raw";
import { applyClaudeEdit } from "../lib/claudeEdit";
import { FileDiffPreview } from "./file-preview/FileDiffPreview";
import { DiffResult, structuredDiffResult } from "./diff/DiffResult";
import { ResultImages } from "./ResultImages";
import { ResultPre } from "./ResultPre";
import {
  FileContentPreview,
  SvgPreview,
} from "./file-preview/FileContentPreview";
import { OpenInFileViewerButton } from "./file-preview/OpenInFileViewerButton";
import { SourceRenderedToggle } from "./file-preview/SourceRenderedToggle";
import { SourceNodeView } from "./SourceNodeView";
import { PathDisplay } from "./PathDisplay";
import {
  ApplyPatchChanges,
  ApplyPatchFallback,
  FileChangePathDisplay,
  FileChangeRow,
  ViewFileButton,
} from "./FileChangeRow";
import {
  SemanticShellOutput,
  hasSemanticShellOutput,
} from "./SemanticShellOutput";
import { detectRenderableFormat } from "../lib/fileFormats";
import {
  decodeCodexFileChange,
  fileDiffSourceFromChange,
  getBashEditDiff,
  getBashEditDiffFileChanges,
  getNormalizedFilePaths,
  decodeApplyPatchInput,
} from "../lib/fileChanges";
import {
  isHunkContentRow,
  parseUnifiedHunks,
  type PatchHunk,
} from "../lib/patches";
import { parseOpencodePatch } from "../lib/opencodePatch";
import {
  InputFields,
  type Decoder,
  arrayOf,
  boolean,
  number,
  object,
  oneOf,
  string,
  text,
} from "../lib/inputFields";
import { shellOutputView, type ShellOutputView } from "../lib/shellOutput";
import { useShellSemantic, type ShellSemantic } from "../lib/shellSemantic";
import { splitOutputRows } from "../lib/outputPlan";
import type { SourceNode } from "../lib/sourceTree";
import {
  hasProgramStdinBlock,
  isShellCommandWrapperEmbed,
} from "../lib/shellSourceTree";
import { useSourceTree } from "../useSourceTree";

/**
 * Tool Result Rendering Principles
 *
 * 1. Best-effort rendering. If the structured toolResult is missing or not the
 *    shape we expect, fall through to the generic raw renderer. Never show an
 *    empty box when raw data is available.
 *
 * 2. Never discard unknown information. Always let formatToolUseResult() run —
 *    it surfaces unexpected fields as warnings. Custom renderers consume known
 *    fields visually; the knownResultFields mechanism handles the rest.
 *
 * 3. Progressive enhancement. Extract and display recognized fields with nice
 *    formatting (badges, labels, pre blocks). Unrecognized fields render in the
 *    generic key-value style. The two layers compose — custom renderer plus
 *    formatToolUseResult together cover everything.
 *
 * 4. Hide-if-expected, collapse-if-rarely-useful. Fields that always have the
 *    same observed value can be hidden when they match. Fields that are rarely
 *    useful go in a collapsed section. Routinely informative fields display
 *    prominently.
 *
 * Default Visibility Principles
 *
 * Show everything that is new to the user, including what the model
 * generates. Collapse only what is redundant.
 *
 * Each toolViews entry declares a result kind directly or computes it from
 * the call's input and result. Tools without an entry show their input
 * and output. A kind function that cannot decode the call also leaves
 * its result visible.
 *
 * 1. Reclassification first. The shell-semantic parser classifies semantic
 *    reads and diffs as local reads, writes as confirmations, and output
 *    plans as commands. Read-only commandActions classify as local reads.
 *
 * 2. Errors are always visible by default. The result kind governs success.
 *
 * 3. Output visibility on success, by ResultKind:
 *    - confirmation: hidden. The output confirms the action or repeats
 *      harness boilerplate.
 *    - local-read: hidden. The user can re-derive it from the local source.
 *    - folded: hidden. The input view already shows it (principle 5).
 *    - remote: visible. The content comes from a remote source.
 *    - command: visible. The result contains process output.
 *    - agent: visible. The result contains a message from another agent.
 *    - query: visible. The result contains state or answers.
 *
 * 4. Input visibility. Input views consume arguments shown in the title
 *    bar as text, tags, or task chips, and omit explicit defaults. Long
 *    values and argument sets that would crowd the title bar go in the
 *    body. The input starts open when the view renders a body or leaves
 *    fields unconsumed, unless defaultCollapsed keeps a known body closed
 *    (pending AskUserQuestion, whose interactive form shows the questions;
 *    WaitUntil, whose live wait frame already shows the command). If no
 *    view can decode the input, all fields are unconsumed. A click
 *    overrides the live default, and an empty body never draws a band.
 *
 * 5. Folding: when input and output represent two halves of one interaction
 *    (AskUserQuestion: question in input, answer folded back in), only the
 *    merged view is shown. When the interactive form shows the pending
 *    question, defaultCollapsed keeps the input collapsed by default.
 */

/** Check if tool is a file write operation across agents. */
const isFileWriteTool = (
  name: string,
  driver?: string,
  toolServer?: string,
): boolean =>
  toolIs(
    name,
    driver,
    toolServer,
    "claude/Write",
    "codex/fileChange",
    "pi/write",
    "opencode/write",
    "agy/write_file",
  );

// The constraint checks decoder output against the field type and the mapped
// type checks the reverse. Both sides include undefined for decoder failure,
// so required and optional fields are equivalent here.
function defineInputDecoders<Fields>() {
  return <Decoders extends { [K in keyof Fields]-?: Decoder<Fields[K]> }>(
    decoders: Decoders & {
      [K in keyof Fields]-?: [Fields[K] | undefined] extends [
        ReturnType<Decoders[K]>,
      ]
        ? unknown
        : never;
    } & Record<Exclude<keyof Decoders, keyof Fields>, never>,
  ): Decoders => decoders;
}

const defineCommandInputDecoders = defineInputDecoders<CommandInput>();

const shellInputDecoders = defineCommandInputDecoders({ command: string });

function extractShellInputCommand(
  input: Record<string, unknown>,
): string | null {
  const fields = new InputFields(input);
  const commands = fields.withDecoders({
    ...shellInputDecoders,
    cmd: shellInputDecoders.command,
    CommandLine: shellInputDecoders.command,
  });
  return (
    commands.take("command") ??
    commands.take("cmd") ??
    commands.take("CommandLine") ??
    null
  );
}

type ShellActionCommand = {
  command: string;
  isSole: boolean;
  isUnknown: boolean;
};

function extractShellActionCommand(
  result?: ToolResult,
): ShellActionCommand | null {
  const toolResult =
    result?.toolResult != null && typeof result.toolResult === "object"
      ? (result.toolResult as Record<string, unknown>)
      : null;
  const actions = toolResult?.commandActions;
  if (!Array.isArray(actions)) return null;
  for (const action of actions) {
    if (!action || typeof action !== "object" || Array.isArray(action))
      continue;
    const commandAction = action as Record<string, unknown>;
    const cmd = commandAction.command;
    if (typeof cmd === "string" && cmd.trim().length > 0)
      return {
        command: cmd,
        isSole: actions.length === 1,
        isUnknown: commandAction.type === "unknown",
      };
  }
  return null;
}

function extractSemanticShellCommand(
  base: string | null,
  actionCommand?: ShellActionCommand | null,
): string | null {
  if (!actionCommand) return base;
  if (!base) return actionCommand.command;
  const actionLooksLikeShellWrapper =
    /^\s*(?:\S+\/)?(?:ba|z)?sh\s+-[cl]+\s+/i.test(actionCommand.command);
  if (/^\s*(?:\S+\/)?sh\s+-c\s+/i.test(base)) {
    if (actionLooksLikeShellWrapper) return actionCommand.command;
    // Preserve multiline wrappers so semantic parsing sees every command.
    if (base.includes("\n")) return base;
    return actionCommand.command;
  }
  return base;
}

interface Props {
  name: string;
  toolServer?: string;
  toolSource?: string;
  driver?: string;
  toolUseId?: string;
  outlineKey?: string;
  input: Record<string, unknown>;
  ask?: AskData;
  result?: ToolResult;
  contextRecords?: readonly AgentContextEvent[];
  nativeTask?: NativeTaskRun;
  taskTid?: number;
  onBackground?: (toolUseId: string) => void;
  /** Where the permission decision for this call stands, if reported. */
  permission?: ItemPermissionStage;
  streaming?: boolean;
  children?: ComponentChildren;
  onViewFile?: (filePath: string) => void;
  enrichment?: ItemEnrichment;
}

function getToolCallFilePaths(
  name: string,
  driver: string | undefined,
  toolServer: string | undefined,
  input: Record<string, unknown>,
): string[] {
  const paths: string[] = [];
  const seen = new Set<string>();
  const addPath = (path: string | null) => {
    if (!path || seen.has(path)) return;
    seen.add(path);
    paths.push(path);
  };

  if (
    toolIs(
      name,
      driver,
      toolServer,
      "claude/Read",
      "claude/Edit",
      "claude/Write",
    ) &&
    typeof input.file_path === "string"
  ) {
    addPath(input.file_path);
  }
  addPath(
    toolIs(
      name,
      driver,
      toolServer,
      "copilot/view",
      "pi/read",
      "pi/edit",
      "pi/write",
      "opencode/edit",
      "opencode/write",
    ) && typeof input.path === "string"
      ? input.path
      : null,
  );

  addPath(
    toolIs(
      name,
      driver,
      toolServer,
      "agy/read_file",
      "agy/edit_file",
      "agy/write_file",
    ) && typeof input.Path === "string"
      ? input.Path
      : null,
  );

  return paths;
}

function EditInput({
  oldString,
  newString,
  filePath,
  replaceAll,
  result,
}: {
  oldString: string;
  newString: string;
  filePath?: string;
  replaceAll: boolean;
  result?: ToolResult;
}) {
  const { originalFile, structuredPatch } =
    (result?.toolResult as Record<string, unknown> | undefined) ?? {};
  const hunks =
    Array.isArray(structuredPatch) && structuredPatch.length > 0
      ? (structuredPatch as PatchHunk[])
      : undefined;

  const before = typeof originalFile === "string" ? originalFile : null;
  const after =
    before === null
      ? null
      : applyClaudeEdit(before, oldString, newString, replaceAll);

  return (
    <FileDiffPreview
      path={filePath}
      agentReported
      source={
        before !== null && after !== null
          ? { kind: "texts", oldText: before, newText: after, hunks }
          : hunks
            ? { kind: "hunks", hunks }
            : { kind: "fragments", oldText: oldString, newText: newString }
      }
    />
  );
}

function ExecInput({ script }: { script: string }) {
  const { text, analysis } = useSourceTree("codex-code-mode", script, "final");
  const tree = analysis?.tree ?? null;
  const { tokens, pending } = useHighlight(
    tree === null ? text : null,
    "javascript",
  );
  return tree !== null ? (
    renderSourceTreeCommand(tree)
  ) : (
    <CodePre class={highlightClass(pending, "write-content")} copyText={text}>
      {renderHighlightedSource(text, tokens)}
    </CodePre>
  );
}

function useToolShellSemantic(
  command: string | null,
  workdirField: string | undefined,
  input: Record<string, unknown>,
) {
  const agentCwd = useLocalFileAccess()?.agentCwd;
  return useShellSemantic(
    command,
    workdirField === undefined
      ? undefined
      : { agentCwd, workdir: string(input[workdirField]) },
  );
}

function ShellCommandInput({
  displayCommand,
  semanticCommand,
  workdirField,
  input,
  streaming,
}: {
  displayCommand: string;
  semanticCommand: string | null;
  workdirField?: string;
  input: Record<string, unknown>;
  streaming: boolean;
}) {
  const semantic = useToolShellSemantic(semanticCommand, workdirField, input);
  const { text, analysis: parsedSourceTree } = useSourceTree(
    "bash",
    displayCommand,
    streaming ? "streaming" : "final",
  );
  const rootHighlight = useHighlight(text, "bash");
  if (parsedSourceTree) {
    const rendered = renderSourceTreeCommand(
      parsedSourceTree.tree,
      rootHighlight,
    );
    const testId =
      semantic?.ok && semantic.value.kind === "write"
        ? "semantic-shell-write"
        : hasProgramStdinBlock(parsedSourceTree.flow)
          ? "semantic-shell-script"
          : undefined;
    return (
      <div
        class={testId ? "semantic-shell-command" : "shell-command-source-tree"}
        data-testid={testId}
      >
        {rendered}
      </div>
    );
  }

  return (
    <CodePre
      class={highlightClass(rootHighlight.pending, "write-content")}
      copyText={text}
      testId="shell-command-raw"
    >
      {renderHighlightedSource(text, rootHighlight.tokens)}
    </CodePre>
  );
}

function hasWrapperSourceTree(root: SourceNode): boolean {
  if (root.language !== "bash") return false;
  return root.segments.some(
    (segment) =>
      segment.kind === "embed" && isShellCommandWrapperEmbed(segment),
  );
}

function renderSourceTreeCommand(
  root: SourceNode,
  externalRootHighlight?: Highlight,
): h.JSX.Element {
  const sourceTreeView = (
    <SourceNodeView
      root={root}
      copyText={root.text}
      externalRootHighlight={externalRootHighlight}
    />
  );
  return hasWrapperSourceTree(root) ? (
    <div data-testid="semantic-shell-wrapper-input">{sourceTreeView}</div>
  ) : (
    sourceTreeView
  );
}

interface ParsedReadRow {
  prefix: string;
  code: string;
  terminator: string;
}

function parseOpencodeReadFileResult(content: string) {
  const [header, ...body] = Array.from(splitOutputRows(content));
  const range = header?.text.match(/^Read file .+, lines (\d+)-\d+(?:$| \()/);
  if (!header || !range) return null;
  const start = Number(range[1]);
  const rows: ParsedReadRow[] = [];
  for (const { text, terminator } of body) {
    const prefix = `${start + rows.length}: `;
    if (!text.startsWith(prefix)) break;
    rows.push({ prefix, code: text.slice(prefix.length), terminator });
  }
  if (rows.length === 0) return null;
  return {
    header: header.text,
    rows,
    footer: body
      .slice(rows.length)
      .map(({ text, terminator }) => text + terminator)
      .join(""),
  };
}

const agyShowingLinesRe = /^Showing lines (\d+)-(\d+) of (\d+)$/;
const agyPartialReadRe =
  /^Partial read \(lines (\d+)-(\d+) of (\d+)\)\. Showing bytes (\d+)-(\d+) of (\d+) in this line range(\.|, truncated at the \d+-byte limit\. To read the rest of this line range, call this tool again with the same StartLine and EndLine and ByteOffset=\d+\.)$/;

function isStrictPrefix(text: string, expected: string): boolean {
  return (
    text.length > 0 &&
    text.length < expected.length &&
    expected.startsWith(text)
  );
}

/**
 * Parse Antigravity read_file output, separating its leading range header and
 * optional "(no newline at end of file)" footer from the file content, and
 * stripping only guaranteed "<line>: " gutters.
 * Returns null when the output is not a numbered read (e.g. "File is empty").
 */
function parseAgyReadFileResult(content: string): ParsedReadRow[] | null {
  const firstNl = content.indexOf("\n");
  if (firstNl === -1) return null;
  const headerText = content.slice(0, firstNl);
  const showingMatch = headerText.match(agyShowingLinesRe);
  const partialMatch = showingMatch ? null : headerText.match(agyPartialReadRe);
  if (!showingMatch && !partialMatch) return null;

  const start = Number((showingMatch ?? partialMatch)![1]);
  const end = Number((showingMatch ?? partialMatch)![2]);
  const byteStart = partialMatch ? Number(partialMatch[4]) : 0;
  const truncated = partialMatch !== null && partialMatch[7]!.startsWith(",");

  let body = content.slice(firstNl + 1);
  const noNewlineFooter = "\n(no newline at end of file)";
  if (body.endsWith(noNewlineFooter)) {
    body = body.slice(0, -noNewlineFooter.length);
  }

  const bodyRows = Array.from(splitOutputRows(body));

  if (showingMatch || byteStart === 0) {
    if (truncated && bodyRows.length > 1) {
      const lastIdx = bodyRows.length - 1;
      const last = bodyRows[lastIdx]!;
      if (
        last.terminator === "" &&
        isStrictPrefix(last.text, `${start + lastIdx}: `)
      ) {
        bodyRows.pop();
      }
    }
    return bodyRows.map(({ text, terminator }, i) => {
      const expected = `${start + i}: `;
      const prefix = text.startsWith(expected) ? expected : "";
      return { prefix, code: text.slice(prefix.length), terminator };
    });
  }

  // Partial read with byteStart > 0: agy formats "<line>: <text>" first and
  // then slices by byte offset. Row 0 is genuinely ambiguous between a literal
  // "N: " prefix and a generated gutter at a line boundary, so pass row 0
  // verbatim; rows 1+ always begin after a newline at their generated gutters.
  let row1Line: number | null = null;
  if (bodyRows.length >= 2) {
    const m = bodyRows[1]!.text.match(/^(\d+): /);
    if (m) {
      const n = Number(m[1]);
      if (n > start && n <= end) row1Line = n;
    }
  }
  if (truncated && bodyRows.length > 1) {
    const lastIdx = bodyRows.length - 1;
    const last = bodyRows[lastIdx]!;
    if (last.terminator === "") {
      if (row1Line !== null) {
        if (isStrictPrefix(last.text, `${row1Line + (lastIdx - 1)}: `)) {
          bodyRows.pop();
        }
      } else if (lastIdx === 1 && /^\d+:?$/.test(last.text)) {
        for (let n = start + 1; n <= end; n++) {
          if (isStrictPrefix(last.text, `${n}: `)) {
            bodyRows.pop();
            break;
          }
        }
      }
    }
  }
  return bodyRows.map(({ text, terminator }, i) => {
    if (i === 0) return { prefix: "", code: text, terminator };
    if (row1Line !== null) {
      const expected = `${row1Line + (i - 1)}: `;
      if (text.startsWith(expected)) {
        return {
          prefix: expected,
          code: text.slice(expected.length),
          terminator,
        };
      }
    }
    return { prefix: "", code: text, terminator };
  });
}

function readResultRows(
  content: string,
  stripLineNumberGutter: boolean,
  parsedRows?: ParsedReadRow[],
) {
  // Claude Read uses arrow or tab gutters; Copilot view uses dotted numbers.
  return (
    parsedRows ??
    Array.from(splitOutputRows(content), ({ text, terminator }) => {
      const prefix = stripLineNumberGutter
        ? (text.match(/^(?:[^\S\r\n]*\d+[\u2192\t]|\d+\.[^\S\r\n])/)?.[0] ?? "")
        : "";
      return { prefix, code: text.slice(prefix.length), terminator };
    })
  );
}

function ReadResult({
  content,
  filePath,
  stripLineNumberGutter,
  parsedRows,
}: {
  content: string;
  filePath: string;
  stripLineNumberGutter: boolean;
  parsedRows?: ParsedReadRow[];
}) {
  const format = detectRenderableFormat(filePath);
  const lang = langFromPath(filePath);

  const parsed = readResultRows(content, stripLineNumberGutter, parsedRows);
  const codeOnly = parsed
    .map(({ code, terminator }) => code + terminator)
    .join("");
  const { tokens, pending } = useHighlightRows(
    parsed.map(({ code }) => code),
    lang,
  );

  const sourceView = (
    <CodePre class={highlightClass(pending, "tool-result")} copyText={codeOnly}>
      {parsed.map(({ prefix, code, terminator }, i) => (
        <Fragment key={i}>
          {prefix && <span class="line-number">{prefix}</span>}
          {renderHighlightedRow(tokens, i, code)}
          {terminator}
        </Fragment>
      ))}
    </CodePre>
  );

  if (format === "markdown") {
    return (
      <SourceRenderedToggle
        defaultSource={false}
        sourceView={sourceView}
        renderedView={
          <LocalFileDocument filePath={filePath} agentReported>
            <Markdown text={codeOnly} enableSourceToggle={false} documentMode />
          </LocalFileDocument>
        }
      />
    );
  }

  if (format === "svg") {
    return (
      <SourceRenderedToggle
        defaultSource={false}
        sourceView={sourceView}
        renderedView={<SvgPreview content={codeOnly} />}
      />
    );
  }

  return sourceView;
}

const taskStatus = oneOf("pending", "in_progress", "completed");
type TaskStatus = NonNullable<ReturnType<typeof taskStatus>>;

type TodoStatus = TaskStatus | "skipped" | "failed";

const TASK_STATUS_ICON: Record<TodoStatus, { icon: string; label: string }> = {
  completed: { icon: check14Icon, label: "Completed" },
  in_progress: { icon: play14Icon, label: "In progress" },
  pending: { icon: todoPendingIcon, label: "Pending" },
  skipped: { icon: todoSkippedIcon, label: "Skipped" },
  failed: { icon: close14Icon, label: "Failed" },
};

function renderTaskStatusGlyph(status: TodoStatus): h.JSX.Element {
  const { icon, label } = TASK_STATUS_ICON[status];
  return (
    <span class={`todo-status todo-${status}`}>
      <span
        class="action-icon"
        role="img"
        aria-label={label}
        title={label}
        dangerouslySetInnerHTML={iconHtml(icon)}
      />
    </span>
  );
}

function formatTaskListResult(
  toolResult: Record<string, unknown>,
): h.JSX.Element | null {
  const tasks = Array.isArray(toolResult.tasks)
    ? (toolResult.tasks as Array<Record<string, unknown>>)
    : null;
  if (!tasks || tasks.length === 0) return null;

  return (
    <div class="tool-input-formatted">
      <div class="todo-list">
        {tasks.map((task, i) => {
          const id =
            typeof task.id === "string" || typeof task.id === "number"
              ? String(task.id)
              : null;
          const subject =
            typeof task.subject === "string" ? task.subject : null;
          const status =
            typeof task.status === "string" ? task.status : "pending";
          const owner = typeof task.owner === "string" ? task.owner : null;
          const blockedBy = Array.isArray(task.blockedBy)
            ? (task.blockedBy as unknown[]).map(String).join(", ")
            : null;
          return (
            <div key={i} class={`todo-item todo-${status}`}>
              {renderTaskStatusGlyph(taskStatus(status) ?? "pending")}
              <span class="todo-content">
                {id != null && <span class="tool-subtitle-tag">#{id}</span>}{" "}
                {subject}
                {(owner || blockedBy) && (
                  <span class="field-label">
                    {owner ? ` @${owner}` : ""}
                    {blockedBy ? ` blocked:${blockedBy}` : ""}
                  </span>
                )}
              </span>
            </div>
          );
        })}
      </div>
    </div>
  );
}

function formatTaskGetResult(
  toolResult: Record<string, unknown>,
): h.JSX.Element | null {
  const task =
    toolResult.task != null && typeof toolResult.task === "object"
      ? (toolResult.task as Record<string, unknown>)
      : null;
  if (!task) return null;

  const id =
    typeof task.id === "string" || typeof task.id === "number"
      ? String(task.id)
      : null;
  const subject = typeof task.subject === "string" ? task.subject : null;
  const description =
    typeof task.description === "string" ? task.description : null;
  const status = typeof task.status === "string" ? task.status : "pending";
  const {
    id: _id,
    subject: _s,
    description: _d,
    status: _st,
    ...remaining
  } = task;

  return (
    <div class="tool-input-formatted">
      <div class={`todo-item todo-${status}`}>
        {renderTaskStatusGlyph(taskStatus(status) ?? "pending")}
        <span class="todo-content">
          {id != null && <span class="tool-subtitle-tag">#{id}</span>} {subject}
        </span>
      </div>
      {description && <Markdown text={description} />}
      {Object.keys(remaining).length > 0 && formatGenericInput(remaining)}
    </div>
  );
}

const decodeTaskSpec = object((fields) => ({
  taskType: fields.take("task_type", text),
  description: fields.take("description", text),
  prompt: fields.take("prompt", text),
}));

function TaskSpecsInput({
  tasks,
}: {
  tasks: (NonNullable<ReturnType<typeof decodeTaskSpec>> & {
    index: number;
    childTid: number | undefined;
  })[];
}) {
  return taskSpecsTree(tasks, useTaskRoutes().taskTypes);
}

function taskSpecsTree(
  tasks: Parameters<typeof TaskSpecsInput>[0]["tasks"],
  taskTypes: ReturnType<typeof useTaskRoutes>["taskTypes"],
) {
  return (
    <Fragment>
      {tasks.map(({ taskType, description, prompt, rest, index, childTid }) => (
        <div key={index} class="cydo-task-spec">
          {childTid != null ? (
            <TaskLink
              layout="row"
              tid={childTid}
              title={description}
              taskType={taskType}
              testId="cydo-task-spec-open"
            />
          ) : (
            <div class="task-link task-link-row task-link-pending">
              <TaskIdentity
                taskType={taskType}
                taskTypes={taskTypes}
                title={description ?? ""}
                chevron={false}
              />
            </div>
          )}
          {taskType && subtitleTag(taskType)}
          {prompt && <Markdown text={prompt} />}
          {Object.keys(rest).length > 0 && formatGenericInput(rest)}
        </div>
      ))}
    </Fragment>
  );
}

function AskUserQuestionInput({
  questions,
  answers,
  comment,
}: {
  questions: AskQuestionData[];
  answers: (AskAnswerData | null)[];
  comment?: string;
}) {
  return (
    <Fragment>
      {questions.map(
        ({ question, header, options, multiSelect, extra }, qi) => {
          const answer = answers[qi];
          const joined = answer?.joined ?? undefined;
          const selected = answer?.selectedOptions;
          return (
            <div key={qi} class="ask-question">
              <div class="ask-question-header">{header}</div>
              <Markdown text={question} class="ask-question-text" />
              <div class="ask-options">
                {options.map(
                  ({ label, description, extra: optionFields }, oi) => {
                    const isSelected =
                      selected?.includes(label) ??
                      (joined !== undefined &&
                        (multiSelect
                          ? joined.split(", ").includes(label)
                          : joined === label));
                    return (
                      <div
                        key={oi}
                        class={`ask-option${
                          isSelected ? " ask-option-selected" : ""
                        }`}
                      >
                        <div class="ask-option-label">{label}</div>
                        {description && (
                          <Markdown
                            text={description}
                            class="ask-option-desc"
                          />
                        )}
                        {optionFields &&
                          Object.keys(optionFields).length > 0 &&
                          formatGenericInput(optionFields)}
                      </div>
                    );
                  },
                )}
              </div>
              {joined !== undefined && (
                <div class="ask-answer">
                  <span class="ask-answer-label">Answer:</span>{" "}
                  {options.some(({ label }) => label === joined) ? (
                    joined
                  ) : (
                    <div class="user-text">{joined}</div>
                  )}
                </div>
              )}
              {selected && (selected.length > 0 || answer.customText) && (
                <div class="ask-answer">
                  <span class="ask-answer-label">Answer:</span>{" "}
                  {selected.map((label) => (
                    <span key={label} class="ask-answer-option">
                      {label}
                    </span>
                  ))}
                  {answer.customText && (
                    <div class="user-text">{answer.customText}</div>
                  )}
                </div>
              )}
              {multiSelect && (
                <div class="ask-multi-hint">Multiple selections allowed</div>
              )}
              {extra &&
                Object.keys(extra).length > 0 &&
                formatGenericInput(extra)}
            </div>
          );
        },
      )}
      {comment && (
        <div class="ask-answer ask-comment">
          <span class="ask-answer-label">Notes:</span>{" "}
          <div class="user-text">{comment}</div>
        </div>
      )}
    </Fragment>
  );
}

interface WebSearchLink {
  title: string;
  url: string;
}

interface WebSearchIteration {
  query?: string;
  links: WebSearchLink[];
  body: string;
}

function parseWebSearchResult(content: string): WebSearchIteration[] | null {
  const lines = content.split("\n");

  // Strip trailing REMINDER line
  let end = lines.length;
  for (let i = lines.length - 1; i >= 0; i--) {
    if (lines[i]!.startsWith("REMINDER:")) {
      end = i;
      if (end > 0 && lines[end - 1]!.trim() === "") end--;
      break;
    }
  }

  const iterations: WebSearchIteration[] = [];
  let current: WebSearchIteration | null = null;
  const bodyLines: string[] = [];

  const flushBody = () => {
    if (!current) return;
    // Strip leading/trailing blank lines
    let s = 0,
      e = bodyLines.length;
    while (s < e && bodyLines[s]!.trim() === "") s++;
    while (e > s && bodyLines[e - 1]!.trim() === "") e--;
    current.body = bodyLines.slice(s, e).join("\n");
    bodyLines.length = 0;
  };

  for (let i = 0; i < end; i++) {
    const line = lines[i]!;
    if (line.startsWith("Web search results for query:")) {
      flushBody();
      if (current) iterations.push(current);
      const m = line.match(/^Web search results for query:\s*"(.+)"$/);
      current = { query: m ? m[1] : undefined, links: [], body: "" };
    } else if (line.startsWith("Links: ")) {
      // A bare Links: line also starts a new iteration if there's no current
      if (!current) {
        flushBody();
        current = { links: [], body: "" };
      } else if (current.links.length > 0) {
        // Another Links: block — start a new iteration
        flushBody();
        iterations.push(current);
        current = { links: [], body: "" };
      }
      try {
        const parsed: unknown = JSON.parse(line.slice(7));
        if (Array.isArray(parsed)) {
          current.links = parsed.filter(
            (l: unknown): l is WebSearchLink =>
              typeof l === "object" &&
              l !== null &&
              typeof (l as WebSearchLink).title === "string" &&
              typeof (l as WebSearchLink).url === "string",
          );
        }
      } catch {
        // invalid JSON, skip
      }
    } else {
      if (current) bodyLines.push(line);
    }
  }

  flushBody();
  if (current) iterations.push(current);

  if (iterations.length === 0) return null;
  return iterations;
}

function AgentResult({
  resultText,
  toolResult,
}: {
  resultText: string;
  toolResult: Record<string, unknown> | null;
}) {
  const status = toolResult
    ? typeof toolResult.status === "string"
      ? toolResult.status
      : null
    : null;
  const totalDurationMs = toolResult
    ? typeof toolResult.totalDurationMs === "number"
      ? toolResult.totalDurationMs
      : null
    : null;
  const totalTokens = toolResult
    ? typeof toolResult.totalTokens === "number"
      ? toolResult.totalTokens
      : null
    : null;
  const totalToolUseCount = toolResult
    ? typeof toolResult.totalToolUseCount === "number"
      ? toolResult.totalToolUseCount
      : null
    : null;
  const usage = toolResult?.usage;
  const toolStats = toolResult?.toolStats;

  const hasDetails =
    totalDurationMs != null ||
    totalTokens != null ||
    totalToolUseCount != null ||
    usage != null ||
    toolStats != null;

  return (
    <div class="agent-result">
      <Markdown text={resultText} class="text-content" />
      {hasDetails && (
        <details class="agent-result-details">
          <summary>
            {[
              totalDurationMs != null &&
                `${(totalDurationMs / 1000).toFixed(1)}s`,
              totalTokens != null && `${totalTokens.toLocaleString()} tokens`,
              totalToolUseCount != null && `${totalToolUseCount} tool uses`,
            ]
              .filter(Boolean)
              .join(" · ")}
          </summary>
          <div class="tool-input-formatted">
            {status && (
              <div class="tool-input-field">
                <span class="field-label">status:</span>
                <span class="field-value"> {status}</span>
              </div>
            )}
            {totalDurationMs != null && (
              <div class="tool-input-field">
                <span class="field-label">duration:</span>
                <span class="field-value">
                  {" "}
                  {(totalDurationMs / 1000).toFixed(1)}s
                </span>
              </div>
            )}
            {totalTokens != null && (
              <div class="tool-input-field">
                <span class="field-label">tokens:</span>
                <span class="field-value"> {totalTokens.toLocaleString()}</span>
              </div>
            )}
            {totalToolUseCount != null && (
              <div class="tool-input-field">
                <span class="field-label">tool uses:</span>
                <span class="field-value"> {totalToolUseCount}</span>
              </div>
            )}
            {toolStats != null && typeof toolStats === "object" && (
              <div class="tool-input-field">
                <span class="field-label">tool stats:</span>
                <pre class="field-value-block">
                  {JSON.stringify(toolStats, null, 2)}
                </pre>
              </div>
            )}
            {usage != null && typeof usage === "object" && (
              <div class="tool-input-field">
                <span class="field-label">usage:</span>
                <pre class="field-value-block">
                  {JSON.stringify(usage, null, 2)}
                </pre>
              </div>
            )}
          </div>
        </details>
      )}
    </div>
  );
}

function formatWebSearchResult({
  content,
  toolResult,
}: {
  content: string | null;
  toolResult?: Record<string, unknown> | null;
}) {
  // Try Claude text format first
  const iterations = content ? parseWebSearchResult(content) : null;
  if (iterations) {
    const visibleIterations = iterations.filter(
      ({ query, links, body }) => query?.trim() || links.length > 0 || body,
    );
    if (visibleIterations.length === 0) return null;
    return (
      <div class="tool-result-blocks">
        {visibleIterations.map((iter, i) => (
          <div class="web-search-iteration" key={i}>
            {iter.query && <div class="web-search-query">"{iter.query}"</div>}
            {iter.links.length > 0 && (
              <div class="web-search-links">
                {iter.links.map((link, j) => (
                  <a
                    key={j}
                    class="web-search-link"
                    href={link.url}
                    target="_blank"
                    rel="noopener noreferrer"
                  >
                    {link.title}
                  </a>
                ))}
              </div>
            )}
            {iter.body && <Markdown text={iter.body} class="text-content" />}
          </div>
        ))}
      </div>
    );
  }

  // Codex structured format: toolResult has { query, queries }
  if (toolResult) {
    const queries: string[] = Array.isArray(toolResult.queries)
      ? (toolResult.queries as string[]).filter((query) => query.trim())
      : typeof toolResult.query === "string" && toolResult.query.trim()
        ? [toolResult.query]
        : [];
    if (queries.length > 0) {
      return (
        <div class="tool-result-blocks">
          {queries.map((q, i) => (
            <div class="web-search-iteration" key={i}>
              <div class="web-search-query">"{q}"</div>
            </div>
          ))}
        </div>
      );
    }
  }

  // Fallback: raw text
  return content?.trim() ? (
    <CodePre class="tool-result" copyText={content}>
      {content}
    </CodePre>
  ) : null;
}

export function formatCydoTaskResultItem(item: Record<string, unknown>): {
  fields: Record<string, unknown>;
  text: string | null;
} {
  if (item.status === "error" && "summary" in item)
    return { fields: item, text: null };

  const text =
    typeof item.error === "string"
      ? item.error
      : typeof item.message === "string"
        ? item.message
        : typeof item.summary === "string" && item.summary
          ? item.summary
          : typeof item.result === "string"
            ? item.result
            : typeof item.note === "string"
              ? item.note
              : typeof item.interruption === "string"
                ? item.interruption
                : null;
  const {
    error: _error,
    message: _message,
    summary: _summary,
    result: _result,
    note: _note,
    interruption: _interruption,
    ...rest
  } = item;
  return { fields: rest, text };
}

function genericFieldText(value: unknown): string {
  return text(value) ?? JSON.stringify(value, null, 2);
}

function formatGenericInput(
  input: Record<string, unknown>,
  children?: ComponentChildren,
): h.JSX.Element {
  const entries = Object.entries(input);
  return (
    <div class="tool-input-formatted">
      {entries.map(([k, v]) => {
        const visibleText = text(v);
        const str = genericFieldText(v);
        const isMultiline = str.includes("\n");
        const isPath = k === "cwd" && visibleText !== undefined && !isMultiline;
        return (
          <div key={k} class="tool-input-field">
            <span class="field-label">{k}:</span>
            {isPath ? (
              <PathDisplay path={visibleText} />
            ) : isMultiline ? (
              <pre class="field-value-block">{str}</pre>
            ) : (
              <span class="field-value"> {str}</span>
            )}
          </div>
        );
      })}
      {children}
    </div>
  );
}

function hasStandaloneToolResultArray(toolResult: unknown[]): boolean {
  // Content blocks are already handled by the primary result renderer.
  return toolResult.some(
    (block) =>
      !(typeof block === "object" && block !== null && "type" in block),
  );
}

function formatToolUseResult(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  toolResult: Record<string, unknown> | unknown[],
): h.JSX.Element | null {
  if (Array.isArray(toolResult)) {
    if (!hasStandaloneToolResultArray(toolResult)) return null;
    return (
      <CodePre
        class="tool-result"
        copyText={JSON.stringify(toolResult, null, 2)}
      >
        {JSON.stringify(toolResult, null, 2)}
      </CodePre>
    );
  }

  if (Object.keys(toolResult).length === 0) return null;

  const unknown = unknownToolResultFields(name, toolServer, driver, toolResult);

  const consumed: h.JSX.Element | null = null;

  if (Object.keys(unknown).length === 0) return null;

  return (
    <>
      {consumed}
      {Object.keys(unknown).length > 0 && (
        <div class="unknown-result-fields">{formatGenericInput(unknown)}</div>
      )}
    </>
  );
}

const collabAgentInputDecoders = defineInputDecoders<CollabAgentInput>()({
  prompt: text,
  receiverThreadIds: arrayOf(text),
  model: text,
  reasoningEffort: text,
});

const subAgentActivityInputDecoders =
  defineInputDecoders<SubAgentActivityInput>()({
    kind: text,
    agentPath: text,
    agentThreadId: text,
  });

const childThreadDecoders = defineInputDecoders<
  Pick<CollabAgentInput, "receiverThreadIds"> &
    Pick<SubAgentActivityInput, "agentThreadId">
>()({
  receiverThreadIds: (value: unknown) => {
    if (Array.isArray(value))
      return value.filter((id): id is string => typeof id === "string");
  },
  agentThreadId: string,
});

function childThreadInput(input: Record<string, unknown>) {
  return new InputFields(input).withDecoders(childThreadDecoders);
}

function isCodexCollaboration(
  name: string,
  driver: string | undefined,
  toolServer: string | undefined,
  input: Record<string, unknown>,
): boolean {
  return (
    toolIs(
      name,
      driver,
      toolServer,
      "codex/spawnAgent",
      "codex/sendInput",
      "codex/resumeAgent",
      "codex/closeAgent",
      "codex/sendMessage",
      "codex/followupTask",
      "codex/interruptAgent",
    ) ||
    (toolIs(name, driver, toolServer, "codex/wait") &&
      childThreadInput(input).take("receiverThreadIds") !== undefined)
  );
}

type ToolInputContext = {
  shellWorkdirField?: string;
  streaming: boolean;
  ask?: AskData;
  result?: ToolResult;
  spawnedTids?: ReadonlyMap<number, number>;
};

type ToolInputView = (
  fields: InputFields,
  ctx: ToolInputContext,
  input: Record<string, unknown>,
) => {
  subtitle?: ComponentChildren;
  body?: h.JSX.Element | h.JSX.Element[];
  filePaths?: string[];
  defaultCollapsed?: true;
} | null;

type ResultKind =
  | "confirmation"
  | "local-read"
  | "folded"
  | "remote"
  | "command"
  | "agent"
  | "query";

type ResultKindOf = (call: {
  input: Record<string, unknown>;
  result: ToolResult;
}) => ResultKind | undefined;

type ShellView = {
  /** Process output for semantic rendering; "" when the command printed nothing. */
  stdout(result: ToolResult, mode?: "plain" | "fallback"): string | null;
  /** The result reports that the command moved to the background, not its output. */
  backgrounded?(result: ToolResult): boolean;
  /**
   * Each call starts in this input directory, resolved against the agent's
   * session cwd, or in the session cwd when the field is absent. Tools with a
   * persistent shell cwd must leave this undeclared.
   */
  workdirField?: string;
};

type ToolView = {
  input?: ToolInputView;
  result: ResultKind | ResultKindOf;
  shell?: ShellView;
};

const resultKindVisible: Readonly<Record<ResultKind, boolean>> = {
  confirmation: false,
  "local-read": false,
  folded: false,
  remote: true,
  command: true,
  agent: true,
  query: true,
};

function subtitleText(value: ComponentChildren) {
  return <span class="tool-subtitle">{value}</span>;
}

function subtitleTag(value: ComponentChildren) {
  return <span class="tool-subtitle-tag">{value}</span>;
}

/** Trailing options use only the room remaining after the primary arguments. */
function subtitleTags(...labels: (string | false | undefined)[]) {
  const shown = labels.filter((label): label is string => !!label);
  return shown.length === 0 ? undefined : (
    <span class="tool-subtitle-tags">
      {shown.map((label, index) => (
        <span key={index} class="tool-subtitle-tag">
          {label}
        </span>
      ))}
    </span>
  );
}

const fitsSubtitle = (value: string) =>
  value.length <= 80 && !value.includes("\n");

const textSubtitle =
  (key: string): ToolInputView =>
  (fields) => {
    const value = fields.take(key, text);
    return value === undefined ? null : { subtitle: subtitleText(value) };
  };

const markdownView =
  (key: string, subtitleKey?: string, consume?: string): ToolInputView =>
  (fields) => {
    const value = fields.take(key, text);
    if (consume !== undefined) fields.take(consume, number);
    const caption =
      subtitleKey === undefined ? undefined : fields.take(subtitleKey, text);
    return {
      subtitle: caption && subtitleText(caption),
      body: value ? <Markdown text={value} /> : undefined,
    };
  };

const answerView: ToolInputView = (fields) => {
  const qid = fields.take("qid", number);
  const message = fields.take("message", text);
  return {
    subtitle: qid === undefined ? undefined : subtitleTag(`Q${qid}`),
    body: message ? <Markdown text={message} /> : undefined,
  };
};

const fileChangeView: ToolInputView = (fields) => {
  const changes = fields.take("changes", (raw) => {
    if (!Array.isArray(raw)) return undefined;
    const parsed = [];
    const unparsed = [];
    for (const item of raw) {
      const decoded = decodeCodexFileChange(item);
      if (decoded === undefined) unparsed.push(item);
      else parsed.push(decoded);
    }
    return parsed.length > 0 ? { parsed, unparsed } : undefined;
  });
  if (changes === undefined) return null;
  const { parsed, unparsed } = changes;
  const { change: first, rest, kindRest } = parsed[0]!;
  const single = parsed.length === 1 && unparsed.length === 0;
  const paths = getNormalizedFilePaths(parsed.map(({ change }) => change));
  const hasBody =
    !single ||
    fileDiffSourceFromChange(first, false) !== null ||
    Object.keys(rest).length > 0 ||
    Object.keys(kindRest).length > 0;
  return {
    filePaths: paths,
    subtitle: single ? (
      <Fragment>
        {subtitleTag(first.label)}
        <FileChangePathDisplay path={first.path} />
      </Fragment>
    ) : paths.length > 1 ? (
      subtitleText(`${paths.length} files`)
    ) : undefined,
    body: hasBody ? (
      <Fragment>
        {unparsed.length > 0 && formatGenericInput({ changes: unparsed })}
        <div class="filechange-list">
          {parsed.map(({ change, diff, rest, kindRest }, i) => (
            <FileChangeRow
              key={i}
              change={change}
              source={diff}
              showMeta={!single}
            >
              {Object.keys(kindRest).length > 0 && (
                <div class="tool-input-field">
                  <span class="field-label">kind:</span>
                  {formatGenericInput(kindRest)}
                </div>
              )}
              {Object.keys(rest).length > 0 && formatGenericInput(rest)}
            </FileChangeRow>
          ))}
        </div>
      </Fragment>
    ) : undefined,
  };
};

const applyPatchView: ToolInputView = (fields) => {
  const decoded = decodeApplyPatchInput(fields);
  if (decoded === undefined) return null;
  const { patchText, changes } = decoded;
  const paths = getNormalizedFilePaths(changes);
  return {
    filePaths: paths,
    subtitle:
      paths.length === 1 ? (
        <PathDisplay path={paths[0]!} />
      ) : paths.length > 1 ? (
        subtitleText(`${paths.length} files`)
      ) : undefined,
    body: (
      <ApplyPatchChanges
        patchText={patchText}
        alwaysShowMeta={false}
        changes={changes}
      />
    ),
  };
};

const opencodePatchView: ToolInputView = (fields) => {
  const patchText = fields.take("patchText", string);
  if (patchText === undefined) return null;
  const changes = parseOpencodePatch(patchText);
  const paths = getNormalizedFilePaths(changes);
  const single = changes.length === 1 ? changes[0] : undefined;
  return {
    filePaths: paths,
    subtitle: single ? (
      <Fragment>
        {subtitleTag(single.label)}
        <FileChangePathDisplay path={single.path} />
      </Fragment>
    ) : paths.length > 1 ? (
      subtitleText(`${paths.length} files`)
    ) : undefined,
    body: (
      <ApplyPatchChanges
        patchText={patchText}
        alwaysShowMeta={false}
        changes={changes}
      />
    ),
  };
};

const execView: ToolInputView = (fields) => {
  const script = fields.take("input", text);
  return script === undefined ? null : { body: <ExecInput script={script} /> };
};

const waitView: ToolInputView = (fields) => {
  const cellId = fields.take("cell_id", text);
  if (cellId === undefined) return null;
  const yieldTime = fields.take("yield_time_ms", number);
  const terminate = fields.take("terminate", boolean);
  const maxTokens = fields.take("max_tokens", number);
  return {
    subtitle: (
      <Fragment>
        {subtitleTag(`cell ${cellId}`)}
        {subtitleTags(
          timeoutLabel(yieldTime),
          terminate && "terminate",
          maxTokens !== undefined && `max ${maxTokens}`,
        )}
      </Fragment>
    ),
  };
};

const codexSubAgentActivityView: ToolInputView = (fields) => {
  const activity = fields.withDecoders(subAgentActivityInputDecoders);
  const kind = activity.take("kind");
  const agentPath = activity.take("agentPath");
  activity.take("agentThreadId");
  const caption = [kind, agentPath].filter(Boolean).join(" ");
  return { subtitle: caption && subtitleText(caption) };
};

const codexCollaborationView: ToolInputView = (fields) => {
  const collaboration = fields.withDecoders(collabAgentInputDecoders);
  const prompt = collaboration.take("prompt");
  collaboration.take("receiverThreadIds");
  const model = collaboration.take("model");
  const reasoningEffort = collaboration.take("reasoningEffort");
  return {
    subtitle: (
      <Fragment>
        {prompt && subtitleText(prompt.split("\n", 1)[0])}
        {subtitleTags(
          model && `model ${model}`,
          reasoningEffort && `effort ${reasoningEffort}`,
        )}
      </Fragment>
    ),
    body:
      prompt && !fitsSubtitle(prompt) ? <Markdown text={prompt} /> : undefined,
  };
};

/** `wait` is both the code-mode cell wait and the collaboration wait. */
const codexWaitView: ToolInputView = (fields, ctx, input) =>
  childThreadInput(input).take("receiverThreadIds") !== undefined
    ? codexCollaborationView(fields, ctx, input)
    : waitView(fields, ctx, input);

const editView =
  (
    pathField: string,
    oldField: string,
    newField: string,
    replaceAllField: string,
  ): ToolInputView =>
  (fields, { result }) => {
    const oldString = fields.take(oldField, string);
    const newString = fields.take(newField, string);
    if (oldString === undefined || newString === undefined) return null;
    const filePath = fields.take(pathField, text);
    const replaceAll = fields.take(replaceAllField, boolean);
    const nativeEdit =
      pathField === "path" && result && !result.isError
        ? (
            result.toolResult as
              | { files?: Array<{ file: string; patch: string }> }
              | undefined
          )?.files?.[0]
        : undefined;
    return {
      filePaths: nativeEdit ? [nativeEdit.file] : undefined,
      subtitle: (
        <Fragment>
          {nativeEdit ? (
            <PathDisplay path={nativeEdit.file} />
          ) : (
            filePath && <PathDisplay path={filePath} />
          )}
          {replaceAll && subtitleTag("all")}
        </Fragment>
      ),
      body: nativeEdit ? (
        <FileDiffPreview
          path={nativeEdit.file}
          source={{
            kind: "patch",
            patchText: nativeEdit.patch,
            hunks: parseUnifiedHunks(nativeEdit.patch),
          }}
          agentReported
        />
      ) : (
        <EditInput
          oldString={oldString}
          newString={newString}
          replaceAll={replaceAll === true}
          filePath={filePath}
          result={result}
        />
      ),
    };
  };

const writeView =
  (pathField: "file_path" | "path"): ToolInputView =>
  (fields, _ctx, input) => {
    const filePath = fields.take(pathField, text);
    const content = fields.take("content", text);
    if (filePath === undefined || typeof input.content !== "string")
      return null;
    return {
      subtitle: <PathDisplay path={filePath} />,
      body: content ? (
        <FileContentPreview
          filePath={filePath}
          agentReported
          content={content}
          defaultSource={false}
        />
      ) : undefined,
    };
  };

const decodePiEdit = object((fields) => {
  const oldText = fields.take("oldText", string);
  const newText = fields.take("newText", string);
  if (oldText === undefined || newText === undefined) return undefined;
  return { oldText, newText };
});

const piEditView: ToolInputView = (fields, { result }) => {
  const path = fields.take("path", text);
  const edits = fields.take("edits", arrayOf(decodePiEdit, { nonEmpty: true }));
  if (path === undefined || edits === undefined) return null;
  return {
    subtitle: <PathDisplay path={path} />,
    body: edits.map(({ oldText, newText, rest }, index) => (
      <div key={index} class="pi-edit">
        <EditInput
          oldString={oldText}
          newString={newText}
          filePath={path}
          replaceAll={false}
          result={result}
        />
        {Object.keys(rest).length > 0 && formatGenericInput(rest)}
      </div>
    )),
  };
};

const decodeTodo = object((fields) => {
  const content = fields.take("content", text);
  const status = fields.take("status", taskStatus);
  if (content === undefined) return undefined;
  return { content, status };
});

function renderTodoList(
  items: {
    content: string;
    status: TodoStatus | undefined;
    rest: Record<string, unknown>;
  }[],
) {
  return (
    <div class="todo-list">
      {items.map(({ status, content, rest }, i) => (
        <div key={i}>
          <div class={status ? `todo-item todo-${status}` : "todo-item"}>
            {status && renderTaskStatusGlyph(status)}
            <span class="todo-content">{content}</span>
          </div>
          {Object.keys(rest).length > 0 && formatGenericInput(rest)}
        </div>
      ))}
    </div>
  );
}

const todoView: ToolInputView = (fields) => {
  const todos = fields.take("todos", arrayOf(decodeTodo, { nonEmpty: true }));
  return todos === undefined ? null : { body: renderTodoList(todos) };
};

const askQuestionView: ToolInputView = (fields, { ask, result, streaming }) => {
  const questions = fields.take("questions", (value) =>
    ask !== undefined
      ? (ask.questions ?? undefined)
      : streaming
        ? decodeStreamingAskQuestions(value)
        : undefined,
  );
  if (questions === undefined) return null;
  const caption =
    questions.length === 1
      ? questions[0]!.header
      : `${questions.length} questions`;
  return {
    defaultCollapsed: result === undefined ? true : undefined,
    subtitle: caption && subtitleText(caption),
    body:
      questions.length > 0 || ask?.comment ? (
        <AskUserQuestionInput
          questions={questions}
          answers={ask?.answers ?? []}
          comment={ask?.comment ?? undefined}
        />
      ) : undefined,
  };
};

const taskPromptView =
  (typeKeys: string[], agent = false): ToolInputView =>
  (fields) => {
    const prompt = fields.take("prompt", text);
    if (prompt === undefined) return null;
    const taskType = typeKeys
      .map((key) => fields.take(key, text))
      .find(Boolean);
    const description = fields.take("description", text);
    const firstLine = prompt.split("\n", 1)[0]!;
    const caption =
      description ??
      (agent
        ? firstLine.length > 80
          ? firstLine.slice(0, 80) + "…"
          : firstLine
        : undefined);
    const model = agent ? fields.take("model", text) : undefined;
    const effort = agent
      ? (fields.take("effort", text) ?? fields.take("reasoning_effort", text))
      : undefined;
    const isolation = agent ? fields.take("isolation", text) : undefined;
    const background = agent && fields.take("run_in_background", boolean);
    return {
      subtitle: (
        <Fragment>
          {taskType && subtitleTag(taskType)}
          {caption && subtitleText(caption)}
          {subtitleTags(
            model && `model ${model}`,
            effort && `effort ${effort}`,
            isolation && `isolation ${isolation}`,
            background && "background",
          )}
        </Fragment>
      ),
      body:
        agent && caption === prompt && fitsSubtitle(prompt) ? undefined : (
          <Markdown text={prompt} />
        ),
    };
  };

const webFetchView =
  (opencode = false): ToolInputView =>
  (fields) => {
    const url = fields.take("url", text);
    const destination = url && webFetchDestination(url);
    const prompt = fields.take("prompt", text);
    const format = opencode
      ? fields.take("format", oneOf("text", "markdown", "html"))
      : undefined;
    const timeout = opencode ? fields.take("timeout", number) : undefined;
    return {
      subtitle: (
        <Fragment>
          {url &&
            (destination ? (
              <a
                class="tool-subtitle"
                href={destination.href}
                target="_blank"
                rel="noopener noreferrer"
                onClick={(event) => {
                  event.stopPropagation();
                }}
              >
                {url}
              </a>
            ) : (
              subtitleText(url)
            ))}
          {format && format !== "markdown" && subtitleTag(format)}
          {timeout !== undefined && timeoutTag(timeout * 1000)}
        </Fragment>
      ),
      body: prompt ? <Markdown text={prompt} /> : undefined,
    };
  };

function webFetchDestination(raw: string) {
  try {
    const url = new URL(raw);
    return url.protocol === "http:" || url.protocol === "https:"
      ? url
      : undefined;
  } catch {
    return undefined;
  }
}

function timeoutLabel(timeout: number | undefined) {
  if (timeout === undefined) return undefined;
  return timeout >= 1000 ? `${timeout / 1000}s` : `${timeout}ms`;
}

function timeoutTag(timeout: number | undefined) {
  const label = timeoutLabel(timeout);
  return label === undefined ? undefined : subtitleTag(label);
}

const shellView =
  (variant?: "bash" | "opencode" | "unsandboxed" | "wait"): ToolInputView =>
  (fields, { result, streaming, shellWorkdirField }, input) => {
    const action = extractShellActionCommand(result);
    let semanticBase: string | null = null;
    const commandDecoder = (raw: unknown) => {
      const command = text(raw);
      semanticBase ??= command ?? null;
      if (!action?.isSole || !action.isUnknown || action.command === command)
        return command;
      return undefined;
    };
    const commandDecoders = defineCommandInputDecoders({
      command: commandDecoder,
    });
    const commands = fields.withDecoders({
      ...commandDecoders,
      cmd: commandDecoders.command,
    });
    const command = commands.take("command") ?? commands.take("cmd");
    const displayCommand = command ?? action?.command;
    if (displayCommand === undefined) return null;
    const description = fields.take("description", text);
    const timeout =
      variant === undefined ? undefined : fields.take("timeout", number);
    const interval =
      variant === "wait" ? fields.take("interval", number) : undefined;
    const blocking = variant === "wait" && fields.take("blocking", boolean);
    const background =
      (variant === "bash" || variant === "opencode") &&
      fields.take(
        variant === "bash" ? "run_in_background" : "background",
        boolean,
      );
    const workdir =
      shellWorkdirField === undefined
        ? undefined
        : fields.take(shellWorkdirField, text);
    return {
      defaultCollapsed: variant === "wait" ? true : undefined,
      subtitle: (
        <Fragment>
          {description && subtitleText(description)}
          {workdir !== undefined && <PathDisplay path={workdir} />}
          {background && subtitleTag("background")}
          {variant === "wait"
            ? subtitleTags(
                blocking && "blocking",
                interval === undefined || interval === 0
                  ? "default interval"
                  : `${blocking ? "retry " : ""}every ${formatDuration(interval)}`,
                timeout !== undefined &&
                  timeout !== 0 &&
                  `timeout ${formatDuration(timeout)}`,
              )
            : timeoutTag(
                variant === "unsandboxed" && timeout !== undefined
                  ? timeout * 1000
                  : timeout,
              )}
        </Fragment>
      ),
      body: (
        <ShellCommandInput
          displayCommand={displayCommand}
          streaming={streaming}
          semanticCommand={extractSemanticShellCommand(semanticBase, action)}
          workdirField={shellWorkdirField}
          input={input}
        />
      ),
    };
  };

const readView =
  (pathField: "file_path" | "path", relativeOffsets = false): ToolInputView =>
  (fields) => {
    const path = fields.take(pathField, text);
    if (path === undefined) return null;
    const requestedOffset = fields.take("offset", number);
    const offset =
      relativeOffsets && requestedOffset === 0 ? 1 : requestedOffset;
    const limit = fields.take("limit", number);
    const range =
      relativeOffsets && offset !== undefined && offset < 0
        ? `(${-offset} from end${limit === undefined ? "" : `, up to ${limit} lines`})`
        : offset !== undefined
          ? `(${offset}–${limit === undefined ? "" : offset + limit - 1})`
          : limit !== undefined
            ? `(first ${limit} lines)`
            : undefined;
    return {
      subtitle: (
        <Fragment>
          <PathDisplay path={path} />
          {range && subtitleText(range)}
        </Fragment>
      ),
    };
  };

const decodeRange = arrayOf(number);
const copilotView: ToolInputView = (fields) => {
  const path = fields.take("path", text);
  if (path === undefined) return null;
  const range = fields.take("view_range", (raw) => {
    const decoded = decodeRange(raw);
    return decoded?.length === 1 || decoded?.length === 2 ? decoded : undefined;
  });
  return {
    subtitle: (
      <Fragment>
        <PathDisplay path={path} />
        {range && subtitleText(`(${range[0]}–${range[1] ?? ""})`)}
      </Fragment>
    ),
  };
};

function searchFlagLabels(
  fields: InputFields,
  driver: "claude" | "copilot" | "opencode" | "pi",
) {
  if (driver === "opencode") {
    const include = fields.take("include", text);
    const literal = fields.take("literal", boolean);
    const caseSensitive = fields.take("caseSensitive", boolean);
    const hidden = fields.take("hidden", boolean);
    const limit = fields.take("limit", number);
    return [
      include && `include ${include}`,
      literal && "literal",
      caseSensitive === false && "-i",
      hidden && "hidden",
      limit !== undefined && `limit ${limit}`,
    ];
  }
  const pi = driver === "pi";
  const outputMode = pi
    ? undefined
    : fields.take(
        "output_mode",
        oneOf("files_with_matches", "content", "count"),
      );
  const ignoreCase = fields.take(pi ? "ignoreCase" : "-i", boolean);
  const lineNumbers = !pi && fields.take("-n", boolean);
  const literal = pi && fields.take("literal", boolean);
  const multiline = !pi && fields.take("multiline", boolean);
  const tags: [string, string][] = pi
    ? [
        ["context", "-C"],
        ["limit", "limit"],
      ]
    : [
        ["-A", "-A"],
        ["-B", "-B"],
        ["-C", "-C"],
        ["context", "-C"],
        ["type", "type"],
        ["head_limit", "head"],
        ["offset", "offset"],
      ];
  return [
    outputMode && outputMode !== "files_with_matches" && outputMode,
    ignoreCase && "-i",
    lineNumbers && "-n",
    literal && "literal",
    ...tags.map(([field, label]) => {
      const value =
        field === "type"
          ? fields.take(field, text)
          : fields.take(field, number);
      return value === undefined ? undefined : `${label} ${value}`;
    }),
    multiline && "multiline",
  ];
}

const fileSearchView =
  (
    driver: "claude" | "copilot" | "opencode" | "pi",
    patternOptional = false,
  ): ToolInputView =>
  (fields) => {
    const pattern = fields.take("pattern", text);
    if (pattern === undefined && !patternOptional) return null;
    const glob = fields.take("glob", text);
    const path =
      fields.take("path", text) ??
      (driver === "copilot"
        ? fields.take(
            "paths",
            (raw) =>
              text(raw) ?? arrayOf(text, { nonEmpty: true })(raw)?.join(", "),
          )
        : undefined);
    return {
      subtitle: (
        <Fragment>
          {pattern && <code class="tool-subtitle-pattern">{pattern}</code>}
          {glob && (
            <Fragment>
              {" in "}
              <code class="tool-subtitle-pattern">{glob}</code>
            </Fragment>
          )}
          {path && (
            <Fragment>
              {pattern && " in "}
              <PathDisplay path={path} />
            </Fragment>
          )}
          {subtitleTags(...searchFlagLabels(fields, driver))}
        </Fragment>
      ),
    };
  };

const sendMessageView: ToolInputView = (fields) => {
  const type = fields.take("type", text);
  const recipient = fields.take("recipient", text);
  const content = fields.take("content", text);
  return {
    subtitle: (
      <Fragment>
        {type && subtitleTag(type)}
        {recipient && subtitleText(` → ${recipient}`)}
      </Fragment>
    ),
    body: content ? <Markdown text={content} /> : undefined,
  };
};

const emptyOrText = (value: unknown) => (value === "" ? value : text(value));

const skillView: ToolInputView = (fields) => {
  const skill = fields.take("skill", text);
  const args = fields.take("args", emptyOrText);
  const inlineArgs = args && fitsSubtitle(args);
  const caption = [skill, inlineArgs ? args : undefined]
    .filter(Boolean)
    .join(" ");
  return {
    subtitle: caption && subtitleText(caption),
    body:
      args && !inlineArgs ? <pre class="write-content">{args}</pre> : undefined,
  };
};

const toolSearchView: ToolInputView = (fields) => {
  const query = fields.take("query", text);
  if (query === undefined) return null;
  const maxResults = fields.take("max_results", number);
  return {
    subtitle: (
      <Fragment>
        {subtitleText(query)}
        {subtitleTags(maxResults !== undefined && `max ${maxResults}`)}
      </Fragment>
    ),
  };
};

const taskCreateView: ToolInputView = (fields, { result }) => {
  const subject = fields.take("subject", text);
  const description = fields.take("description", text);
  const activeForm = fields.take("activeForm", text);
  const taskResult =
    result && !result.isError && result.toolResult != null
      ? (result.toolResult as Record<string, unknown>)
      : null;
  const task = taskResult?.task;
  const id =
    task !== null && typeof task === "object" && "id" in task
      ? (text(task.id) ?? number(task.id))
      : undefined;
  const identity = (
    <Fragment>
      {id !== undefined && subtitleTag(`#${id}`)}{" "}
      {subject && subtitleText(subject)}
    </Fragment>
  );
  return {
    subtitle: identity,
    body:
      activeForm || description ? (
        <Fragment>
          {activeForm && (
            <div class="tool-input-field">
              <span class="field-label">activeForm:</span>{" "}
              <span class="field-value">{activeForm}</span>
            </div>
          )}
          {description && <Markdown text={description} />}
        </Fragment>
      ) : undefined,
  };
};

const deletedStatus = oneOf("deleted");
const taskUpdateView: ToolInputView = (fields) => {
  const id = fields.take("taskId", text) ?? fields.take("task_id", text);
  const status = fields.take(
    "status",
    (raw) => taskStatus(raw) ?? deletedStatus(raw),
  );
  const subject = fields.take("subject", text);
  const description = fields.take("description", text);
  const activeForm = fields.take("activeForm", text);
  return {
    subtitle: (
      <Fragment>
        {id !== undefined && subtitleText(`#${id}`)}
        {status && subtitleText(` → ${status}`)}
      </Fragment>
    ),
    body:
      subject || activeForm || description ? (
        <Fragment>
          {subject && (
            <div class="tool-input-field">
              <span class="field-value">{subject}</span>
            </div>
          )}
          {activeForm && (
            <div class="tool-input-field">
              <span class="field-label">activeForm:</span>{" "}
              <span class="field-value">{activeForm}</span>
            </div>
          )}
          {description && <Markdown text={description} />}
        </Fragment>
      ) : undefined,
  };
};

const taskOutputView: ToolInputView = (fields) => {
  const id = fields.take("task_id", text);
  if (id === undefined) return null;
  const block = fields.take("block", boolean);
  const timeout = fields.take("timeout", number);
  return {
    subtitle: (
      <Fragment>
        {subtitleText(id)}
        {block === false && subtitleTag("non-blocking")}
        {timeoutTag(timeout)}
      </Fragment>
    ),
  };
};

const taskStopView: ToolInputView = (fields) => {
  const id = fields.take("task_id", text) ?? fields.take("shell_id", text);
  return id === undefined ? null : { subtitle: subtitleText(id) };
};

const taskGetView: ToolInputView = (fields) => {
  const id = fields.take("taskId", text);
  return id === undefined ? null : { subtitle: subtitleText(`#${id}`) };
};

const taskListView: ToolInputView = (_fields, { result }) => {
  const taskResult =
    result && !result.isError && result.toolResult != null
      ? (result.toolResult as Record<string, unknown>)
      : null;
  const tasks = taskResult?.tasks;
  return Array.isArray(tasks)
    ? { subtitle: subtitleText(`${tasks.length} tasks`) }
    : null;
};

const taskSpecsView: ToolInputView = (fields, { spawnedTids }) => {
  const tasks = fields.take("tasks", arrayOf(decodeTaskSpec));
  if (tasks === undefined) return null;
  const caption =
    (tasks.length === 1 && tasks[0]!.description) || `${tasks.length} tasks`;
  const rows = tasks.flatMap((task, index) => {
    const childTid = spawnedTids?.get(index);
    return childTid !== undefined ||
      task.taskType ||
      task.description ||
      task.prompt ||
      Object.keys(task.rest).length > 0
      ? [{ ...task, index, childTid }]
      : [];
  });
  return {
    subtitle: subtitleText(caption),
    body: rows.length > 0 ? <TaskSpecsInput tasks={rows} /> : undefined,
  };
};

const createTaskView: ToolInputView = (fields, { result }) => {
  const title = fields.take("title", emptyOrText) || undefined;
  const prompt = fields.take("prompt", text);
  const createdTask =
    result && !result.isError
      ? (parseCreatedTaskResult(result.toolResult) ??
        parseCreatedTaskResult(extractResultText(result.content)))
      : undefined;
  const requestedEntry = fields.take("entry_point", emptyOrText);
  fields.take("project", oneOf(""));
  const start = fields.take("start", boolean);
  const entryPoint = createdTask?.entry_point ?? requestedEntry;
  const status = createdTask?.status ?? (start ? "started" : "draft");
  const bodyTitle = createdTask ? title : undefined;
  const bodyPrompt =
    prompt && (createdTask || title || !fitsSubtitle(prompt))
      ? prompt
      : undefined;
  return {
    subtitle: (
      <Fragment>
        <span class="tool-subtitle">
          {entryPoint && subtitleTag(entryPoint)}{" "}
          {!createdTask && (title ?? prompt?.split("\n", 1)[0])}{" "}
          {subtitleTag(status)}
        </span>
        {createdTask && (
          <TaskLink
            layout="chip"
            tid={createdTask.tid}
            testId="cydo-create-task-open"
          />
        )}
      </Fragment>
    ),
    body:
      bodyTitle || bodyPrompt ? (
        <Fragment>
          {bodyTitle && (
            <div class="tool-input-field">
              <span class="field-value">{bodyTitle}</span>
            </div>
          )}
          {bodyPrompt && <Markdown text={bodyPrompt} />}
        </Fragment>
      ) : undefined,
  };
};

const agyRunCommandView: ToolInputView = (fields, { streaming }, input) => {
  const command = fields.take("CommandLine", text);
  if (command === undefined) return null;
  const summary = fields.take("toolSummary", text);
  const isDaemon = fields.take("IsDaemon", boolean);
  const unsandboxed = fields.take("BypassSandbox", boolean);
  const timeoutSeconds = fields.take("NotificationTimeoutSeconds", number);
  fields.take("WaitMsBeforeAsync", number);
  return {
    subtitle: (
      <Fragment>
        {summary && subtitleText(summary)}
        {isDaemon && subtitleTag("daemon")}
        {unsandboxed && subtitleTag("unsandboxed")}
        {timeoutTag(
          timeoutSeconds !== undefined ? timeoutSeconds * 1000 : undefined,
        )}
      </Fragment>
    ),
    body: (
      <ShellCommandInput
        displayCommand={command}
        semanticCommand={command}
        input={input}
        streaming={streaming}
      />
    ),
  };
};

const agyReadFileView: ToolInputView = (fields) => {
  const path = fields.take("Path", text);
  if (path === undefined) return null;
  const start = fields.take("StartLine", number);
  const end = fields.take("EndLine", number);
  const byteOffset = fields.take("ByteOffset", number);
  const range =
    start !== undefined || end !== undefined
      ? `(${start ?? 1}–${end ?? ""})`
      : undefined;
  return {
    subtitle: (
      <Fragment>
        <PathDisplay path={path} />
        {range && subtitleText(range)}
        {byteOffset !== undefined && subtitleText(`(byte ${byteOffset}+)`)}
      </Fragment>
    ),
  };
};

const agyWriteFileView: ToolInputView = (fields, _ctx, input) => {
  const path = fields.take("Path", text);
  const content = fields.take("Content", text);
  if (path === undefined || typeof input.Content !== "string") return null;
  const append = fields.take("Append", boolean);
  const overwrite = fields.take("Overwrite", boolean);
  return {
    subtitle: (
      <Fragment>
        <PathDisplay path={path} />
        {append && subtitleTag("append")}
        {overwrite && subtitleTag("overwrite")}
      </Fragment>
    ),
    body: content ? (
      <FileContentPreview
        filePath={path}
        content={content}
        defaultSource={false}
      />
    ) : undefined,
  };
};

const decodeAgyEdit = object((fields) => {
  const target = fields.take("Target", string);
  const replacement = fields.take("Replacement", string);
  if (target === undefined || replacement === undefined) return undefined;
  return { target, replacement };
});

const agyEditFileView: ToolInputView = (fields, { result }) => {
  const path = fields.take("Path", text);
  const target = fields.take("Target", string);
  const replacement = fields.take("Replacement", string);
  const edits =
    target !== undefined && replacement !== undefined
      ? [{ target, replacement }]
      : fields.take("Edits", arrayOf(decodeAgyEdit, { nonEmpty: true }));
  if (edits === undefined) return null;
  return {
    subtitle: path ? <PathDisplay path={path} /> : undefined,
    body: (
      <Fragment>
        {edits.map((edit, i) => (
          <EditInput
            key={i}
            oldString={edit.target}
            newString={edit.replacement}
            replaceAll={false}
            filePath={path}
            result={i === 0 ? result : undefined}
          />
        ))}
      </Fragment>
    ),
  };
};

const agyStepStatus = oneOf(
  "pending",
  "in_progress",
  "done",
  "skipped",
  "failed",
);

const decodeAgyStep = object((fields) => {
  const title = fields.take("title", text);
  const status = fields.take("status", agyStepStatus);
  if (title === undefined) return undefined;
  return {
    content: title,
    status: status === "done" ? ("completed" as const) : status,
  };
});

const agyUpdateStepsView: ToolInputView = (fields) => {
  const steps = fields.take(
    "steps",
    arrayOf(decodeAgyStep, { nonEmpty: true }),
  );
  return steps === undefined ? null : { body: renderTodoList(steps) };
};

const decodeAgyQuestion = object((fields) => {
  const question = fields.take("question", text);
  const options = fields.take("options", arrayOf(text, { nonEmpty: true }));
  const multiSelect = fields.take("is_multi_select", boolean);
  if (question === undefined || options === undefined) return undefined;
  return { question, options, multiSelect };
});

const agyAskQuestionView: ToolInputView = (fields) => {
  const decoded = fields.take(
    "questions",
    arrayOf(decodeAgyQuestion, { nonEmpty: true }),
  );
  if (decoded === undefined) return null;
  const questions: AskQuestionData[] = decoded.map(
    ({ question, options, multiSelect, rest }) => ({
      question,
      header: null,
      options: options.map((label) => ({ label })),
      multiSelect: multiSelect ?? null,
      ...(Object.keys(rest).length > 0 ? { extra: rest } : {}),
    }),
  );
  return {
    subtitle:
      questions.length > 1 && subtitleText(`${questions.length} questions`),
    body: <AskUserQuestionInput questions={questions} answers={[]} />,
  };
};

const agyInvokeSubagentView: ToolInputView = (fields) => {
  const prompt = fields.take("Prompt", text);
  if (prompt === undefined) return null;
  const typeName = fields.take("TypeName", text);
  const role = fields.take("Role", text);
  const workspace = fields.take(
    "Workspace",
    oneOf("inherit", "branch", "share"),
  );
  const model = fields.take("Model", oneOf("flash_lite", "flash", "pro"));
  return {
    subtitle: (
      <Fragment>
        {typeName && subtitleTag(typeName)}
        {role && subtitleText(role)}
        {workspace &&
          workspace !== "inherit" &&
          subtitleTag(`${workspace} workspace`)}
        {model && subtitleTag(`model ${model}`)}
      </Fragment>
    ),
    body: <Markdown text={prompt} />,
  };
};

const agySendMessageView: ToolInputView = (fields) => {
  const recipient = fields.take("Recipient", text);
  const message = fields.take("Message", text);
  return {
    subtitle: recipient && subtitleText(` → ${recipient}`),
    body: message ? <Markdown text={message} /> : undefined,
  };
};

const agyManageTaskView: ToolInputView = (fields) => {
  const action = fields.take(
    "Action",
    oneOf("list", "kill", "status", "send_input"),
  );
  const taskId = fields.take("TaskId", text);
  const input = fields.take("Input", text);
  return {
    subtitle: (
      <Fragment>
        {action && subtitleTag(action)}
        {taskId && subtitleText(taskId)}
      </Fragment>
    ),
    body: input ? <pre class="write-content">{input}</pre> : undefined,
  };
};

const agyManageSubagentsView: ToolInputView = (fields) => {
  const action = fields.take("Action", oneOf("list", "kill", "kill_all"));
  const ids = fields.take("ConversationIds", arrayOf(text, { nonEmpty: true }));
  return {
    subtitle: (
      <Fragment>
        {action && subtitleTag(action)}
        {ids && subtitleText(ids.join(", "))}
      </Fragment>
    ),
  };
};

const agyScheduleView: ToolInputView = (fields) => {
  const prompt = fields.take("Prompt", text);
  if (prompt === undefined) return null;
  const duration = fields.take("DurationSeconds", number);
  const cron = fields.take("CronExpression", text);
  const max = fields.take("MaxIterations", number);
  const daemon = fields.take("IsDaemon", boolean);
  const exact = fields.take("ExactTiming", boolean);
  const condition = fields.take("TimerCondition", text);
  return {
    subtitle: (
      <Fragment>
        {duration !== undefined && subtitleTag(`${duration}s`)}
        {cron && subtitleText(cron)}
        {max !== undefined && subtitleTag(`max ${max}`)}
        {daemon && subtitleTag("daemon")}
        {exact && subtitleTag("exact")}
        {condition &&
          condition !== "never" &&
          subtitleTag(`cancel on ${condition}`)}
      </Fragment>
    ),
    body: <Markdown text={prompt} />,
  };
};

const agyGenerateImageView: ToolInputView = (fields) => {
  const prompt = fields.take("Prompt", text);
  const imageName = fields.take("ImageName", text);
  if (prompt === undefined || imageName === undefined) return null;
  const paths = fields.take("ImagePaths", arrayOf(text, { nonEmpty: true }));
  const ratio = fields.take(
    "AspectRatio",
    oneOf("2:3", "3:2", "3:4", "4:3", "9:16", "16:9"),
  );
  return {
    subtitle: (
      <Fragment>
        {subtitleText(imageName)}
        {ratio && subtitleTag(ratio)}
      </Fragment>
    ),
    body: (
      <Fragment>
        <Markdown text={prompt} />
        {paths?.map((path, i) => (
          <div class="tool-input-field" key={i}>
            <span class="field-label">image:</span> <PathDisplay path={path} />
          </div>
        ))}
      </Fragment>
    ),
  };
};

const agyDefineSubagentView: ToolInputView = (fields) => {
  const name = fields.take("Name", text);
  if (name === undefined) return null;
  const description = fields.take("Description", text);
  const prompt = fields.take("SystemPrompt", text);
  const write = fields.take("EnableWriteTools", boolean);
  const mcp = fields.take("EnableMCPTools", boolean);
  const subagents = fields.take("EnableSubagentTools", boolean);
  return {
    subtitle: (
      <Fragment>
        {subtitleTag(name)}
        {description && subtitleText(description)}
        {write && subtitleTag("write")}
        {mcp && subtitleTag("MCP")}
        {subagents && subtitleTag("subagents")}
      </Fragment>
    ),
    body: prompt ? <Markdown text={prompt} /> : undefined,
  };
};

function byAction(field: string, queries: readonly string[]): ResultKindOf {
  return ({ input }) => {
    const action = new InputFields(input).take(field, string);
    if (action === undefined) return undefined;
    return queries.includes(action) ? "query" : "confirmation";
  };
}

const strReplaceEditorKind: ResultKindOf = ({ input }) => {
  const command = new InputFields(input).take(
    "command",
    oneOf("view", "create", "str_replace", "insert"),
  );
  if (command === undefined) return undefined;
  return command === "view" ? "local-read" : "confirmation";
};

const workflowResultStatus = object((fields) => {
  const status = fields.take("status", text);
  return status === undefined ? undefined : { status };
});

const workflowResultKind: ResultKindOf = ({ result }) => {
  const decoded = workflowResultStatus(result.toolResult);
  if (decoded === undefined) return undefined;
  return decoded.status === "async_launched" ? "confirmation" : "agent";
};

const waitUntilResultStatus = object((fields) => ({
  status: fields.take("status", oneOf("armed")),
}));

const waitUntilResultKind: ResultKindOf = ({ result }) =>
  waitUntilResultStatus(result.toolResult)?.status === "armed"
    ? "confirmation"
    : undefined;

const decodeAgentState = object((fields) => {
  const status = fields.take("status", string);
  const message = fields.take("message", string);
  return status === undefined ? undefined : { status, message };
});

export const decodeAgentsStates = object((fields) => {
  const states = fields.take(
    "agentsStates",
    object(() => ({})),
  );
  if (states === undefined) return undefined;
  const agents = [];
  for (const [threadId, value] of Object.entries(states.rest)) {
    const state = decodeAgentState(value);
    if (state === undefined || Object.hasOwn(state.rest, "message"))
      return undefined;
    agents.push({
      threadId,
      status: state.status,
      message: state.message ?? null,
    });
  }
  return { agents };
});

export const codexAgentStatesKind: ResultKindOf = ({ result }) => {
  const decoded = decodeAgentsStates(result.toolResult);
  if (decoded === undefined) return undefined;
  return decoded.agents.some(({ message }) => message !== null)
    ? "agent"
    : "confirmation";
};

const shellResultText: ShellView["stdout"] = (result, mode) =>
  mode === "plain"
    ? displayedResultText(result.content)
    : extractResultText(result.content);

const codexShellStdout: ShellView["stdout"] = (result, mode) => {
  if (mode !== undefined) return shellResultText(result, mode);
  const tr = result.toolResult as Record<string, unknown> | undefined;
  const fromToolResult =
    (typeof tr?.stdout === "string" && tr.stdout) ||
    (typeof tr?.aggregatedOutput === "string" && tr.aggregatedOutput) ||
    (typeof tr?.aggregated_output === "string" && tr.aggregated_output) ||
    (typeof tr?.formattedOutput === "string" && tr.formattedOutput) ||
    (typeof tr?.formatted_output === "string" && tr.formatted_output) ||
    null;
  return fromToolResult ?? shellResultText(result);
};

const opencodeShellResult = object((fields) => ({
  status: fields.take("status", oneOf("completed", "running")),
  exit: fields.take("exit", number),
}));

// Unverified tools stay unregistered. For OpenCode, see the classification
// in the tool-call default expansion plan's per-tool audit.
export const toolViews: Readonly<Record<string, ToolView>> = {
  "agy/run_command": {
    input: agyRunCommandView,
    result: "command",
    shell: { stdout: shellResultText },
  },
  "agy/read_file": { input: agyReadFileView, result: "local-read" },
  "agy/write_file": { input: agyWriteFileView, result: "confirmation" },
  "agy/edit_file": { input: agyEditFileView, result: "confirmation" },
  "agy/search_web": { input: textSubtitle("query"), result: "remote" },
  "agy/update_steps": { input: agyUpdateStepsView, result: "confirmation" },
  "agy/ask_question": { input: agyAskQuestionView, result: "confirmation" },
  "agy/invoke_subagent": { input: agyInvokeSubagentView, result: "agent" },
  "agy/send_message": { input: agySendMessageView, result: "confirmation" },
  "agy/manage_task": {
    input: agyManageTaskView,
    result: byAction("Action", ["list", "status"]),
  },
  "agy/manage_subagents": {
    input: agyManageSubagentsView,
    result: byAction("Action", ["list"]),
  },
  "agy/schedule": { input: agyScheduleView, result: "confirmation" },
  "agy/generate_image": { input: agyGenerateImageView, result: "remote" },
  "agy/define_subagent": {
    input: agyDefineSubagentView,
    result: "confirmation",
  },
  "codex/fileChange": { input: fileChangeView, result: "confirmation" },
  "codex/apply_patch": { input: applyPatchView, result: "confirmation" },
  "codex/exec": { input: execView, result: "command" },
  "codex/wait": {
    input: codexWaitView,
    result: (call) =>
      childThreadInput(call.input).take("receiverThreadIds") !== undefined
        ? codexAgentStatesKind(call)
        : "command",
  },
  "codex/subAgentActivity": {
    input: codexSubAgentActivityView,
    result: "confirmation",
  },
  "codex/spawnAgent": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/sendInput": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/resumeAgent": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/closeAgent": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/sendMessage": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/followupTask": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/interruptAgent": {
    input: codexCollaborationView,
    result: codexAgentStatesKind,
  },
  "codex/listAgents": { result: "query" },
  "codex/webSearch": { input: textSubtitle("query"), result: "remote" },
  "codex/commandExecution": {
    input: shellView(),
    result: "command",
    shell: { stdout: codexShellStdout },
  },
  "codex/local_shell_call": {
    input: shellView(),
    result: "command",
    shell: { stdout: codexShellStdout },
  },
  "codex/exec_command": {
    input: shellView(),
    result: "command",
    shell: {
      stdout(result, mode) {
        const text = shellResultText(result, mode);
        return mode === undefined && text != null
          ? parseExecCommandOutput(text)
          : text;
      },
    },
  },
  "claude/Edit": {
    input: editView("file_path", "old_string", "new_string", "replace_all"),
    result: "confirmation",
  },
  "claude/Write": { input: writeView("file_path"), result: "confirmation" },
  "claude/TodoWrite": { input: todoView, result: "confirmation" },
  [nativeAskQuestionKey]: { input: askQuestionView, result: "folded" },
  "claude/ExitPlanMode": {
    input: markdownView("plan"),
    result: "confirmation",
  },
  "claude/Task": {
    input: taskPromptView(["subagent_type", "agent_type"]),
    result: "agent",
  },
  "claude/Agent": {
    input: taskPromptView(["subagent_type", "agent_type", "agentType"], true),
    result: "agent",
  },
  "claude/WebSearch": { input: textSubtitle("query"), result: "remote" },
  "claude/WebFetch": { input: webFetchView(), result: "remote" },
  "claude/Bash": {
    input: shellView("bash"),
    result: "command",
    shell: {
      stdout(result, mode) {
        if (mode === "fallback") return shellResultText(result, mode);
        const tr = result.toolResult;
        if (tr != null && typeof tr === "object")
          return "stdout" in tr && typeof tr.stdout === "string"
            ? tr.stdout
            : null;
        return mode === "plain" ? shellResultText(result, mode) : null;
      },
      backgrounded(result) {
        const { toolResult } = result;
        return (
          toolResult != null &&
          typeof toolResult === "object" &&
          "backgroundTaskId" in toolResult &&
          typeof toolResult.backgroundTaskId === "string" &&
          this.stdout(result) === ""
        );
      },
    },
  },
  "claude/Read": { input: readView("file_path"), result: "local-read" },
  "claude/Glob": { input: fileSearchView("claude"), result: "local-read" },
  "claude/Grep": { input: fileSearchView("claude"), result: "local-read" },
  "claude/SendMessage": { input: sendMessageView, result: "confirmation" },
  "claude/ToolSearch": { input: toolSearchView, result: "local-read" },
  "claude/Skill": { input: skillView, result: "confirmation" },
  "claude/TaskCreate": { input: taskCreateView, result: "confirmation" },
  "claude/TaskUpdate": { input: taskUpdateView, result: "confirmation" },
  "claude/TaskOutput": { input: taskOutputView, result: "command" },
  "claude/TaskStop": { input: taskStopView, result: "confirmation" },
  "claude/TaskGet": { input: taskGetView, result: "query" },
  "claude/TaskList": { input: taskListView, result: "query" },
  "claude/TeamCreate": {
    input: textSubtitle("team_name"),
    result: "confirmation",
  },
  "claude/EnterWorktree": {
    input: textSubtitle("name"),
    result: "confirmation",
  },
  "claude/NotebookEdit": { result: "confirmation" },
  "claude/TeamDelete": { result: "confirmation" },
  "claude/EnterPlanMode": { result: "confirmation" },
  "claude/CronCreate": { result: "confirmation" },
  "claude/ReportFindings": { result: "confirmation" },
  "claude/ScheduleWakeup": { result: "confirmation" },
  "claude/PushNotification": { result: "confirmation" },
  "claude/CronList": { result: "query" },
  "claude/ListAgents": { result: "query" },
  "claude/Monitor": { result: "confirmation" },
  "claude/PowerShell": { result: "command" },
  "claude/Workflow": { result: workflowResultKind },
  "claude/ListMcpResourcesTool": { result: "remote" },
  "claude/ReadMcpResourceTool": { result: "remote" },
  "claude/ReadMcpResourceDirTool": { result: "remote" },
  "claude/LSP": { result: "local-read" },
  "claude/CronDelete": { input: textSubtitle("id"), result: "confirmation" },
  "claude/ExitWorktree": {
    input: textSubtitle("action"),
    result: "confirmation",
  },
  "claude/RemoteTrigger": {
    result: byAction("action", ["list", "get", "list_runs", "get_run_log"]),
  },
  "opencode/subagent": { input: taskPromptView(["agent"]), result: "agent" },
  "copilot/task": {
    input: taskPromptView(["subagent_type", "agent_type"]),
    result: "agent",
  },
  "copilot/bash": {
    input: shellView(),
    result: "command",
    shell: { stdout: shellResultText },
  },
  "copilot/view": { input: copilotView, result: "local-read" },
  "copilot/glob": { input: fileSearchView("copilot"), result: "local-read" },
  "copilot/grep": { input: fileSearchView("copilot"), result: "local-read" },
  "copilot/report_intent": {
    input: textSubtitle("intent"),
    result: "confirmation",
  },
  "copilot/edit": { result: "confirmation" },
  "copilot/create": { result: "confirmation" },
  "copilot/apply_patch": { result: "confirmation" },
  "copilot/exit_plan_mode": { result: "confirmation" },
  "copilot/run_dynamic_workflow": { result: "confirmation" },
  "copilot/send_inbox": { result: "confirmation" },
  "copilot/write_agent": { result: "confirmation" },
  "copilot/task_complete": { result: "confirmation" },
  "copilot/update_todo": { result: "confirmation" },
  "copilot/read_bash": { result: "command" },
  "copilot/list_bash": { result: "query" },
  "copilot/ask_user": { result: "query" },
  "copilot/dynamic_workflows_manage": { result: "query" },
  "copilot/list_agents": { result: "query" },
  "copilot/sql": { result: "query" },
  "copilot/fetch_copilot_cli_documentation": { result: "remote" },
  "copilot/web_fetch": { result: "remote" },
  "copilot/lexical_code_search": { result: "remote" },
  "copilot/semantic_code_search": { result: "remote" },
  "copilot/read_inbox": { result: "agent" },
  "copilot/read_agent": { result: "agent" },
  "copilot/generic_tool_search": { result: "local-read" },
  "copilot/tool_search_tool": { result: "local-read" },
  "copilot/str_replace_editor": { result: strReplaceEditorKind },
  "copilot/stop_bash": {
    input: textSubtitle("shellId"),
    result: "confirmation",
  },
  "copilot/context_board": {
    result: byAction("command", ["get", "get_board"]),
  },
  "copilot/manage_schedule": { result: byAction("action", ["list"]) },
  "copilot/skill": { input: skillView, result: "confirmation" },
  "opencode/shell": {
    input: shellView("opencode"),
    result: "command",
    shell: {
      // OpenCode recommends this over cd in tool/plugin/shell.ts:68-71.
      workdirField: "workdir",
      stdout(result, mode) {
        const text = shellResultText(result, mode);
        if (mode !== undefined) return text;
        const info = opencodeShellResult(result.toolResult);
        // OpenCode's placeholder comes from shell/result.ts:16 and tool/plugin/shell.ts:131.
        return info?.status === "completed" &&
          info.exit === 0 &&
          text === "(no output, exit code 0)"
          ? ""
          : text;
      },
      backgrounded(result) {
        const { toolResult } = result;
        return (
          toolResult != null &&
          typeof toolResult === "object" &&
          "status" in toolResult &&
          toolResult.status === "running"
        );
      },
    },
  },
  "opencode/read": { input: readView("path", true), result: "local-read" },
  "opencode/write": { input: writeView("path"), result: "confirmation" },
  "opencode/edit": {
    input: editView("path", "oldString", "newString", "replaceAll"),
    result: "confirmation",
  },
  "opencode/patch": { input: opencodePatchView, result: "confirmation" },
  "opencode/glob": { input: fileSearchView("opencode"), result: "local-read" },
  "opencode/grep": { input: fileSearchView("opencode"), result: "local-read" },
  "opencode/skill": { input: textSubtitle("id"), result: "local-read" },
  "opencode/todowrite": {
    input: (fields) => {
      const todos = fields.take("todos", (raw) =>
        Array.isArray(raw) ? raw : undefined,
      );
      // Keep the generic preview collapsed until OpenCode gets a todo view.
      return todos === undefined
        ? null
        : { body: formatGenericInput({ todos }), defaultCollapsed: true };
    },
    result: "confirmation",
  },
  "opencode/webfetch": { input: webFetchView(true), result: "remote" },
  "opencode/websearch": { input: textSubtitle("query"), result: "remote" },
  "opencode/execute": {
    input: (fields) => {
      const code = fields.take("code", text);
      return code === undefined ? null : { body: <ExecInput script={code} /> };
    },
    result: "command",
  },
  "pi/bash": {
    input: shellView(),
    result: "command",
    shell: { stdout: shellResultText },
  },
  "pi/read": { input: readView("path"), result: "local-read" },
  "pi/write": { input: writeView("path"), result: "confirmation" },
  "pi/edit": { input: piEditView, result: "confirmation" },
  "pi/grep": { input: fileSearchView("pi"), result: "local-read" },
  "pi/find": { input: fileSearchView("pi"), result: "local-read" },
  "pi/ls": { input: fileSearchView("pi", true), result: "local-read" },
  "pi/powershell": { result: "command" },
  "cydo:Bash": {
    input: shellView(),
    result: "command",
    shell: { stdout: shellResultText },
  },
  "cydo:UnsandboxedCommand": {
    input: shellView("unsandboxed"),
    result: "command",
    shell: { stdout: shellResultText },
  },
  "cydo:WaitUntil": { input: shellView("wait"), result: waitUntilResultKind },
  [cydoAskQuestionKey]: { input: askQuestionView, result: "folded" },
  "cydo:CreateWorktree": { result: "confirmation" },
  "cydo:CreateTask": { input: createTaskView, result: "confirmation" },
  "cydo:Ask": {
    input: markdownView("message", undefined, "tid"),
    result: "agent",
  },
  "cydo:Answer": { input: answerView, result: "agent" },
  "cydo:Request": { input: markdownView("message", "to"), result: "agent" },
  "cydo:Task": { input: taskSpecsView, result: "agent" },
  "cydo:Handoff": {
    input: markdownView("prompt", "continuation"),
    result: "confirmation",
  },
  "cydo:SwitchMode": {
    input: textSubtitle("continuation"),
    result: "confirmation",
  },
};

export function toolInputView(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  input: Record<string, unknown>,
  ctx: ToolInputContext,
): {
  subtitle: ComponentChildren | null;
  body: h.JSX.Element | undefined;
  inputOpen: boolean;
  filePaths?: string[];
} {
  const key = qualifiedToolKey(name, toolServer, driver);
  const fields = new InputFields(input);
  const view = toolViews[key];
  const decoded = view?.input?.(
    fields,
    { ...ctx, shellWorkdirField: view.shell?.workdirField },
    input,
  );
  const rest = decoded ? fields.rest() : input;
  const body =
    decoded?.body === undefined && Object.keys(rest).length === 0
      ? undefined
      : formatGenericInput(rest, decoded?.body);
  return {
    subtitle: decoded?.subtitle ?? null,
    filePaths: decoded?.filePaths,
    body,
    inputOpen:
      body !== undefined &&
      (!decoded?.defaultCollapsed || Object.keys(rest).length > 0),
  };
}

/**
 * Parse Codex exec_command output format: key-value metadata lines followed
 * by "Output:\n" and the actual command output. Returns just the output
 * portion, or the original string if the marker is not found.
 */
function parseExecCommandOutput(text: string): string {
  const outputMarker = text.indexOf("Output:\n");
  if (outputMarker === -1) return text;
  return text.slice(outputMarker + "Output:\n".length);
}

/** Extract and render image blocks from tool result content. */
function renderResultImages(
  content: ToolResultContent | null | undefined,
): h.JSX.Element | null {
  if (!Array.isArray(content)) return null;
  const images: Array<{ data: string; mediaType: string }> = [];
  for (const block of content) {
    if (block.type !== "image") continue;
    const b = block as Record<string, unknown>;
    const src = b.source as Record<string, unknown> | undefined;
    if (
      src &&
      typeof src.data === "string" &&
      typeof src.media_type === "string"
    )
      images.push({ data: src.data, mediaType: src.media_type });
    else if (typeof b.data === "string" && typeof b.media_type === "string")
      images.push({
        data: b.data,
        mediaType: b.media_type,
      });
  }
  if (images.length === 0) return null;
  return (
    <ResultImages
      srcs={images.map((img) => `data:${img.mediaType};base64,${img.data}`)}
    />
  );
}

/**
 * Content-aware result renderer with source/rendered toggle.
 * Detects SVG via content sniffing and provides a rendered preview toggle.
 * Falls through to plain ResultPre for unrecognized content.
 */
function SmartResultPre({
  content,
  isError,
}: {
  content: string;
  isError?: boolean;
}) {
  const format = detectRenderableFormat(null, content);
  const trimmed = content.trimStart();
  const isJson =
    !format &&
    (trimmed.startsWith("{") || trimmed.startsWith("[")) &&
    (() => {
      try {
        JSON.parse(content);
        return true;
      } catch {
        return false;
      }
    })();
  const highlightLang = format === "svg" ? "xml" : isJson ? "json" : null;
  const { tokens, pending } = useHighlight(content, highlightLang);

  if (!format) {
    return (
      <ResultPre
        content={content}
        isError={isError}
        class={highlightClass(pending)}
      >
        {tokens
          ? renderHighlightedSource(content, tokens)
          : hasAnsi(content)
            ? renderAnsi(content)
            : content}
      </ResultPre>
    );
  }

  return (
    <SourceRenderedToggle
      defaultSource={true}
      sourceView={
        <ResultPre
          content={content}
          isError={isError}
          class={highlightClass(pending)}
        >
          {renderHighlightedSource(content, tokens)}
        </ResultPre>
      }
      renderedView={<SvgPreview content={content} />}
    />
  );
}

function displayedResultText(content: ToolResultContent): string {
  if (!Array.isArray(content))
    return typeof content === "string"
      ? content
      : JSON.stringify(content, null, 2);
  return content
    .filter((block) => block.type === "text" && block.text)
    .map((block) => block.text!)
    .join("\n");
}

function renderResultContent(
  content: ToolResultContent | null | undefined,
  isError?: boolean,
): h.JSX.Element | null {
  return content == null
    ? null
    : renderResultText(
        displayedResultText(content),
        Array.isArray(content),
        isError,
      );
}

function renderResultText(
  text: string | null,
  smart: boolean,
  isError?: boolean,
): h.JSX.Element | null {
  if (!text?.trim()) return null;
  return smart ? (
    <SmartResultPre content={text} isError={isError} />
  ) : (
    <ResultPre content={text} isError={isError} />
  );
}

function renderThirdPartyMcpResult(
  result: ToolResult,
  payload: Record<string, unknown> | undefined,
): h.JSX.Element | null {
  if (extractResultText(result.content)?.trim())
    return renderResultContent(result.content, result.isError);
  return payload && Object.keys(payload).length > 0
    ? formatGenericInput(payload)
    : null;
}

/**
 * Render TaskOutput result using the same label: value pattern as
 * formatGenericInput. Flattens the nested `task` object into top-level
 * fields so they display like any other tool result.
 */
function formatTaskOutputResult(
  toolResult: Record<string, unknown>,
): h.JSX.Element | null {
  const retrievalStatus =
    typeof toolResult.retrieval_status === "string"
      ? toolResult.retrieval_status
      : null;
  const task =
    toolResult.task != null && typeof toolResult.task === "object"
      ? (toolResult.task as Record<string, unknown>)
      : null;

  // Principle 1: fall back to raw rendering if nothing meaningful to show
  if (!retrievalStatus && !task) return null;

  // Flatten: pull task fields to top level, skip task_id (already in subtitle)
  const fields: Record<string, unknown> = {};
  if (task) {
    if (typeof task.task_type === "string") fields.task_type = task.task_type;
    if (typeof task.status === "string") fields.status = task.status;
    // Principle 4: hide retrieval_status when "complete" (expected value)
    if (retrievalStatus && retrievalStatus !== "complete")
      fields.retrieval = retrievalStatus;
    if (typeof task.description === "string")
      fields.description = task.description;
    if (typeof task.exitCode === "number") fields.exit_code = task.exitCode;
  } else if (retrievalStatus) {
    fields.retrieval = retrievalStatus;
  }

  const output =
    task && typeof task.output === "string" && task.output.trim()
      ? task.output
      : null;

  if (!output && Object.keys(fields).length === 0) return null;
  return formatGenericInput(
    fields,
    output ? (
      <ResultPre content={output} class="field-value-block" />
    ) : undefined,
  );
}

/**
 * Render commandExecution result metadata: exit code (when non-zero) and duration.
 */
function commandExecutionResultFields(toolResult: Record<string, unknown>) {
  const fields: Record<string, unknown> = {};
  if (typeof toolResult.exitCode === "number" && toolResult.exitCode !== 0)
    fields.exit_code = toolResult.exitCode;
  if (typeof toolResult.durationMs === "number")
    fields.duration_ms = `${toolResult.durationMs}ms`;
  return fields;
}

function formatCommandExecutionResult(
  toolResult: Record<string, unknown>,
): h.JSX.Element | null {
  const fields = commandExecutionResultFields(toolResult);
  return Object.keys(fields).length ? formatGenericInput(fields) : null;
}

/**
 * Render Bash result supplemental fields: stderr (when non-empty), interrupted (when true),
 * and returnCodeInterpretation (when present).
 */
function bashResultFields(toolResult: Record<string, unknown>) {
  const fields: Record<string, unknown> = {};
  if (typeof toolResult.stderr === "string" && toolResult.stderr.trim())
    fields.stderr = toolResult.stderr;
  if (toolResult.interrupted === true) fields.interrupted = true;
  if (
    typeof toolResult.returnCodeInterpretation === "string" &&
    toolResult.returnCodeInterpretation.trim()
  )
    fields.returnCodeInterpretation = toolResult.returnCodeInterpretation;
  return fields;
}

function formatBashResult(
  toolResult: Record<string, unknown>,
  onViewFile?: (filePath: string) => void,
): h.JSX.Element | null {
  const fields = bashResultFields(toolResult);
  const bashEditDiff = getBashEditDiff(toolResult);
  const renderDiff = bashEditDiff !== null && !bashEditDiff.skipped;
  const changes = renderDiff ? getBashEditDiffFileChanges(bashEditDiff) : [];
  const omittedPaths = renderDiff
    ? (bashEditDiff.changedFiles ?? []).filter(
        (path) => !bashEditDiff.files.some((file) => file.filePath === path),
      )
    : [];
  const hasOmittedFiles = renderDiff && bashEditDiff.moreFiles > 0;
  const hasIncompleteDiff =
    renderDiff &&
    bashEditDiff.unavailable === true &&
    (changes.length > 0 || hasOmittedFiles);
  const metadata =
    hasOmittedFiles || hasIncompleteDiff ? (
      <div>
        <div>
          {hasOmittedFiles && (
            <span>{bashEditDiff.moreFiles} more changed files not shown</span>
          )}
          {hasIncompleteDiff && <span> diff may be incomplete</span>}
        </div>
        {omittedPaths.map((path) => (
          <div class="filechange-meta" key={path}>
            <PathDisplay path={path} />
          </div>
        ))}
      </div>
    ) : null;
  const children =
    changes.length > 0 || metadata ? (
      <div class="filechange-list">
        {changes.map((change, index) => (
          <FileChangeRow
            key={index}
            change={change}
            showMeta={true}
            onViewFile={onViewFile}
          />
        ))}
        {metadata}
      </div>
    ) : null;
  if (Object.keys(fields).length === 0 && !children) return null;
  return formatGenericInput(fields, children ?? undefined);
}

/**
 * Render TaskStop result: show task_type and command using standard field layout.
 */
function formatTaskStopResult(
  toolResult: Record<string, unknown>,
): h.JSX.Element | null {
  const fields: Record<string, unknown> = {};
  if (typeof toolResult.task_type === "string")
    fields.task_type = toolResult.task_type;
  if (typeof toolResult.message === "string")
    fields.message = toolResult.message;
  if (typeof toolResult.command === "string")
    fields.command = toolResult.command;

  // Principle 1: fall back to raw rendering if nothing meaningful to show
  if (Object.keys(fields).length === 0) return null;

  return formatGenericInput(fields);
}

function hasReadOnlyCommandActions(result?: ToolResult): boolean {
  const toolResult =
    result?.toolResult != null && typeof result.toolResult === "object"
      ? (result.toolResult as Record<string, unknown>)
      : null;
  const commandActions = toolResult?.commandActions;
  return (
    Array.isArray(commandActions) &&
    commandActions.length > 0 &&
    commandActions.every(
      (action) =>
        action != null &&
        typeof action === "object" &&
        !Array.isArray(action) &&
        ((action as Record<string, unknown>).type === "read" ||
          (action as Record<string, unknown>).type === "listFiles" ||
          (action as Record<string, unknown>).type === "search"),
    )
  );
}

export function resolveResultKind(
  view: ToolView | undefined,
  input: Record<string, unknown>,
  result: ToolResult | undefined,
): ResultKind | undefined {
  const declared = view?.result;
  return typeof declared === "function"
    ? result && declared({ input, result })
    : declared;
}

export function operationResultKind(
  declared: ResultKind | undefined,
  shell: { output?: ShellOutputView["kind"]; write: boolean } | null,
  backgroundNotice: boolean,
  result: ToolResult | undefined,
): ResultKind | undefined {
  if (backgroundNotice) return declared;
  if (shell?.output === "plan") return "command";
  if (shell?.output === "git-object" || shell?.output === "diff")
    return "local-read";
  if (shell?.write) return "confirmation";
  if (hasReadOnlyCommandActions(result)) return "local-read";
  return declared;
}

function harnessToolResult(
  toolServer: string | undefined,
  result: ToolResult | undefined,
): ToolResult | undefined {
  // A third-party MCP result belongs to the server, so none of its
  // fields are inputs to harness result classification.
  return toolServer && toolServer !== "cydo" ? undefined : result;
}

function shellBackgroundNotice(
  key: string,
  result: ToolResult | undefined,
): string | null {
  return result && toolViews[key]?.shell?.backgrounded?.(result)
    ? extractResultText(result.content)
    : null;
}

export function toolResultDefaultOpen({
  name,
  toolServer,
  driver,
  input,
  result,
  shell,
}: {
  name: string;
  toolServer: string | undefined;
  driver: string | undefined;
  input: Record<string, unknown>;
  result: ToolResult | undefined;
  shell: { output?: ShellOutputView["kind"]; write: boolean } | null;
}): boolean {
  const key = qualifiedToolKey(name, toolServer, driver);
  const harnessResult = harnessToolResult(toolServer, result);
  const kind = operationResultKind(
    resolveResultKind(toolViews[key], input, harnessResult),
    shell,
    !!shellBackgroundNotice(key, harnessResult),
    harnessResult,
  );
  return (
    result?.isError === true || kind === undefined || resultKindVisible[kind]
  );
}

const toolHeightMemo = new WeakMap<Block, Segment[] | null>();
const toolTextStyle = {
  lineHeight: 18,
  charWidth: 7.3,
  inset: 24,
  blankLine: 18,
};
const patchTextStyle = { ...toolTextStyle, lineHeight: 16.8, inset: 82 };

const toolResultChrome = 17;
const toolResultContentCap = toolResultCap - toolResultChrome;

function cydoTaskResultItems(key: string, result: ToolResult | undefined) {
  return key === "cydo:Task" ||
    key === "cydo:Ask" ||
    key === "cydo:Answer" ||
    key === "cydo:Request"
    ? getCydoTaskResultItems(result)
    : null;
}

function cydoTaskItemFields(fields: Record<string, unknown>) {
  const { task_type, description, tid, ...rest } = fields;
  const tidVal =
    typeof tid === "number" ? tid : typeof tid === "string" ? Number(tid) : NaN;
  return {
    taskType: typeof task_type === "string" ? task_type : undefined,
    desc: typeof description === "string" ? description : undefined,
    tid: Number.isFinite(tidVal) ? tidVal : null,
    rest,
  };
}

export function toolCallHeightSegments(
  block: Block,
  nestedCount: number,
): Segment[] | null {
  let base = toolHeightMemo.get(block);
  if (base === undefined) {
    base = baseToolHeightSegments(block);
    toolHeightMemo.set(block, base);
  }
  if (base === null || nestedCount === 0) return base;
  return [
    ...base,
    {
      kind: "capped",
      model: { inset: 0, segments: [{ kind: "fixed", px: nestedCount * 118 }] },
      chrome: 16,
      cap: "half-viewport",
    },
  ];
}

export function toolDenialText(
  by: NonNullable<Block["denial"]>["by"],
  reason: string | undefined,
) {
  const headline = {
    classifier: "Blocked by the auto mode classifier",
    settingsRule: "Blocked by a deny rule in the agent's settings",
    backgroundAgent:
      "Blocked: this call needs approval, which the agent could not ask for",
  }[by];
  return reason ? `${headline}: ${reason}` : headline;
}

function toolAuxiliaryHeight(block: Block): Segment[] {
  const segments: Segment[] = [];
  if (block.denial) {
    segments.push({ kind: "fixed", px: 17 });
    // The usual classifier row leaves room for the nowrap retry button and gap.
    const inset =
      toolTextStyle.inset + (block.denial.by === "classifier" ? 121 : 0);
    segments.push(
      preWrappedSegment(toolDenialText(block.denial.by, block.denial.reason), {
        lineHeight: 16,
        charWidth: 6.2,
        blankLine: 16,
        inset,
      }),
    );
  }
  for (const stream of [block.stdin, block.result ? undefined : block.output]) {
    if (stream)
      segments.push({
        kind: "capped",
        model: {
          inset: 0,
          segments: plainSegments(
            stripAnsi(stream),
            toolTextStyle,
            toolResultContentCap,
          ),
        },
        chrome: toolResultChrome,
        cap: toolResultContentCap,
      });
  }
  return segments;
}

export function resultTaskCaption(
  tool: string,
  status: unknown,
): string | undefined {
  switch (status) {
    case "answered":
      return "Answered by";
    case "question":
      return "Question from";
    case "success":
    case "error":
      return tool === "cydo:Task" ? undefined : "Task result from";
    default:
      return undefined;
  }
}

export function resultQuestionEvent(
  tool: string,
  status: unknown,
  qid: unknown,
): QuestionEventRef | undefined {
  if (typeof qid !== "number") return undefined;
  switch (status) {
    case "answered":
      return { qid, event: "answer_sent" };
    case "question":
      return { qid, event: "question_sent" };
    case "delivered":
      return { qid, event: "answer_received" };
    case "open":
    case "ready":
      return { qid, event: "question_received" };
    case "in_progress":
    case "complete":
      switch (tool) {
        case "cydo:Answer":
          return { qid, event: "answer_received" };
        case "cydo:Ask":
        case "cydo:Request":
          return { qid, event: "question_received" };
      }
      return undefined;
    default:
      return undefined;
  }
}

export function callTarget(
  name: string,
  driver: string | undefined,
  toolServer: string | undefined,
  input: Record<string, unknown> | undefined,
  enrichment?: ItemEnrichment,
): { tid: number; event?: QuestionEventRef } | undefined {
  switch (qualifiedToolKey(name, toolServer, driver)) {
    case "cydo:Ask":
    case "cydo:Request": {
      const tid =
        name === "Ask" && typeof input?.tid === "number" && input.tid !== -1
          ? input.tid
          : enrichment?.targetTid;
      const qid = enrichment?.qid;
      return tid === undefined
        ? undefined
        : {
            tid,
            event:
              qid === undefined
                ? undefined
                : { qid, event: "question_received" },
          };
    }
    case "cydo:Answer": {
      const tid = enrichment?.targetTid;
      const qid = input?.qid;
      return tid === undefined
        ? undefined
        : {
            tid,
            event:
              typeof qid === "number"
                ? { qid, event: "answer_received" }
                : undefined,
          };
    }
    default:
      return undefined;
  }
}

export function ToolCallLabel({
  name,
  toolServer,
}: {
  name: string;
  toolServer?: string;
}) {
  return (
    <>
      {toolServer === "cydo" && <CydoLogo />}
      {toolServer !== undefined && toolServer !== "cydo" && (
        <span class="tool-server" title={`MCP server ${toolServer}`}>
          {toolServer}
        </span>
      )}
      <span class="tool-name">{name}</span>
    </>
  );
}

function addsCarrierWaitDetails(
  toolKey: string,
  waiting: CarrierWait,
  { spawnedTids, targetTid }: ItemEnrichment,
): boolean {
  const { batches, questions, queued_events } = waiting;
  if (queued_events > 0) return true;
  switch (toolKey) {
    case "cydo:Task": {
      if (batches.length !== 1 || questions.length !== 0) return true;
      const spawned = new Set(spawnedTids?.values());
      return !batches[0]!.running.every((tid) => spawned.has(tid));
    }
    case "cydo:Ask":
    case "cydo:Request":
      return (
        batches.length !== 0 ||
        questions.length !== 1 ||
        questions[0]!.target_tid !== targetTid
      );
    default:
      return true;
  }
}

const taskDirectory = (task: TaskState) => task.effectiveCwd;

function TaskResultMarkdown({
  tid,
  text,
}: {
  tid: number | null;
  text: string;
}) {
  const baseDir = useTidProjection(tid, taskDirectory);
  return (
    <LocalFileContext.Provider
      value={
        tid !== null && baseDir
          ? { tid, baseDir, ancestorPaths: [] }
          : { unavailableReason: "The child task's directory is unavailable" }
      }
    >
      <Markdown text={text} class="text-content" />
    </LocalFileContext.Provider>
  );
}

export function CarrierWaitSection({
  waiting,
  caller,
}: {
  waiting: CarrierWait;
  caller: "call" | "answer" | "task";
}) {
  const { batches, questions, queued_events } = waiting;
  return (
    <div class="tool-result-section tool-waiting" data-testid="cydo-waiting">
      {caller !== "task" && (
        <div class="tool-result-label">
          {caller === "answer"
            ? "Answer delivered, still waiting on"
            : "Waiting on"}
        </div>
      )}
      <div class="tool-result-container">
        {batches.map(({ batch_id, running, finished }) => (
          <div key={batch_id} data-testid="cydo-waiting-running">
            <TaskLinkCaption
              caption={`Sub-tasks · ${finished} of ${finished + running.length} finished`}
            >
              <div class="tool-waiting-links">
                {running.map((tid) => (
                  <TaskLink
                    key={tid}
                    layout="row"
                    tid={tid}
                    testId="cydo-waiting-task-link"
                  />
                ))}
              </div>
            </TaskLinkCaption>
          </div>
        ))}
        {questions.map(({ qid, target_tid }) => (
          <div key={qid} data-testid="cydo-waiting-question">
            <TaskLinkCaption caption={`Question ${qid} — answer from`}>
              <TaskLink
                layout="row"
                tid={target_tid}
                event={{ qid, event: "question_received" }}
                testId="cydo-waiting-task-link"
              />
            </TaskLinkCaption>
          </div>
        ))}
        {queued_events > 0 && (
          <div class="tool-waiting-note" data-testid="cydo-waiting-queued">
            {queued_events} queued {queued_events === 1 ? "event" : "events"}
            {caller !== "task" && " this call does not take"}
          </div>
        )}
        {batches.length === 0 &&
          questions.length === 0 &&
          queued_events === 0 && (
            <div class="tool-waiting-note">
              No outstanding sub-tasks or questions; waiting for incoming
              questions
            </div>
          )}
      </div>
    </div>
  );
}

export function ToolSpinner({
  title,
  answered,
}: {
  title: string;
  answered: boolean;
}) {
  return (
    <svg
      class={`tool-icon-spinner${answered ? " tool-icon-answered" : ""}`}
      width="16"
      height="16"
      viewBox="0 0 16 16"
    >
      <title>{title}</title>
      <circle
        cx="8"
        cy="8"
        r="6"
        fill="none"
        stroke-width="2"
        stroke="var(--border)"
      />
      <circle
        cx="8"
        cy="8"
        r="6"
        fill="none"
        stroke-width="2"
        stroke="var(--accent)"
        stroke-dasharray="12 26"
        stroke-linecap="round"
      />
    </svg>
  );
}

function ClockIcon({ title }: { title: string }) {
  return (
    <span
      class="action-icon"
      title={title}
      dangerouslySetInnerHTML={iconHtml(clockIcon)}
    />
  );
}

function TaskWaitingFrame({
  testId,
  icon,
  title,
  subtitle,
  actions,
  children,
}: {
  testId: string;
  icon: ComponentChildren;
  title: string;
  subtitle?: ComponentChildren;
  actions?: ComponentChildren;
  children: ComponentChildren;
}) {
  return (
    <div class="message task-waiting" data-testid={testId}>
      <div class="task-waiting-header">
        <span class="tool-icon">{icon}</span>
        <span class="tool-name">{title}</span>
        {subtitle}
        {actions}
      </div>
      {children}
    </div>
  );
}

export function TaskStatusView({ status }: { status: TaskStatusFile }) {
  const access = useLocalFileAccess();
  return (
    <TaskWaitingFrame
      testId="task-status"
      icon={
        <span
          class="action-icon"
          dangerouslySetInnerHTML={{ __html: fileViewerIcon }}
        />
      }
      title="Status"
      subtitle={
        <>
          <PathDisplay path={status.path} />
          {access && (
            <OpenInFileViewerButton path={status.path} access={access} />
          )}
        </>
      }
    >
      <div class="tool-input-formatted">
        {status.problem != null ? (
          <div class="tool-waiting-note">
            STATUS.md is not shown: {status.problem}
          </div>
        ) : (
          <Markdown
            text={status.text!}
            class="text-content"
            stableBlocks
            suggestions
          />
        )}
      </div>
    </TaskWaitingFrame>
  );
}

export function TaskWaitingView({ waiting }: { waiting: CarrierWait }) {
  return (
    <TaskWaitingFrame
      testId="task-waiting"
      icon={<ToolSpinner title="Waiting" answered={false} />}
      title="Waiting on"
    >
      <CarrierWaitSection waiting={waiting} caller="task" />
    </TaskWaitingFrame>
  );
}

export function ConditionWaitSection({
  wait,
  paused,
  waking,
  disconnected,
  onCheck,
}: {
  wait: ConditionWaitView;
  paused?: boolean;
  waking: boolean;
  disconnected?: boolean;
  onCheck?: () => void;
}) {
  const {
    description,
    command,
    interval_seconds,
    next_check_at,
    last_check_at,
    deadline_at,
    blocking,
    checking_since,
    check_count,
    consecutive_errors,
    last_check,
  } = wait;
  const running = checking_since != null;
  const checking = running && !blocking;
  const watching = running && blocking;
  const reason = paused
    ? "Paused"
    : waking
      ? "Waking…"
      : checking
        ? "Checking…"
        : undefined;
  const disabled = !!reason || !!disconnected;
  const status = reason ?? (watching ? "Watching" : undefined);
  const checkTitle =
    reason ??
    (disconnected
      ? "Disconnected"
      : watching
        ? "Restart the command"
        : "Run the condition check now");
  const icon = paused ? (
    <span
      class="action-icon"
      title="Paused"
      dangerouslySetInnerHTML={{ __html: pauseIcon }}
    />
  ) : checking || waking ? (
    <ToolSpinner title={checking ? "Checking…" : "Waking…"} answered={false} />
  ) : (
    <ClockIcon title={watching ? "Watching" : "Waiting for next check"} />
  );
  // Only the deadline times out a blocking command, and that run is not counted.
  const stoppedByDeadline = blocking && !!last_check?.timed_out;
  const lastErrorDetail =
    !stoppedByDeadline && consecutive_errors > 0 && last_check
      ? last_check.launch_error ||
        (last_check.timed_out
          ? "timed out"
          : last_check.signal
            ? `signal ${last_check.signal}`
            : `exit code ${last_check.exit_code}`)
      : undefined;
  const hasOutput =
    last_check != null &&
    (last_check.output.length > 0 || last_check.truncated);
  return (
    <TaskWaitingFrame
      testId="condition-wait"
      icon={icon}
      title="Waiting until"
      subtitle={
        <Fragment>
          {subtitleText(description)}
          {subtitleTag(
            `${blocking ? "retry " : ""}every ${formatDuration(interval_seconds)}`,
          )}
          {status && (
            <span class="tool-subtitle-tag" role="status">
              {status}
            </span>
          )}
        </Fragment>
      }
      actions={
        onCheck && (
          <span class="task-waiting-actions">
            <button
              type="button"
              class="btn btn-background"
              disabled={disabled}
              title={checkTitle}
              onClick={onCheck}
            >
              Check now
            </button>
          </span>
        )
      }
    >
      <div class="tool-input-formatted">
        {watching && (
          <div class="tool-input-field">
            <span class="field-label">watching since:</span>
            <span class="field-value">
              {" "}
              <Timestamp ms={checking_since} />
            </span>
          </div>
        )}
        {next_check_at != null && (
          <div class="tool-input-field">
            <span class="field-label">next check:</span>
            <span class="field-value">
              {" "}
              <Timestamp ms={next_check_at} />
            </span>
          </div>
        )}
        {last_check_at != null && last_check && (
          <div class="tool-input-field" data-testid="condition-wait-last-check">
            <span class="field-label">last check:</span>
            <span class="field-value">
              {" "}
              <Timestamp ms={last_check_at} /> —{" "}
              {stoppedByDeadline
                ? "timed out"
                : `#${check_count}, ${last_check.outcome === "unmet" ? "not met" : last_check.outcome}`}
            </span>
          </div>
        )}
        {deadline_at != null && (
          <div class="tool-input-field">
            <span class="field-label">deadline:</span>
            <span class="field-value">
              {" "}
              <Timestamp ms={deadline_at} />
            </span>
          </div>
        )}
        {lastErrorDetail && (
          <div class="tool-input-field" data-testid="condition-wait-error">
            <span class="field-label">last error:</span>
            <span class="field-value tool-waiting-error">
              {" "}
              {lastErrorDetail} ({consecutive_errors} consecutive{" "}
              {consecutive_errors === 1 ? "error" : "errors"})
            </span>
          </div>
        )}
        <ShellCommandInput
          displayCommand={command}
          semanticCommand={command}
          input={{ command }}
          streaming={false}
        />
      </div>
      {hasOutput && (
        <details
          class="tool-result-section"
          open={last_check.outcome === "error"}
        >
          <summary class="tool-result-header">
            Last output{last_check.truncated ? " (truncated)" : ""}
          </summary>
          <div class="tool-result-container">
            <CodePre
              class={`tool-result${last_check.outcome === "error" ? " error" : ""}`}
              copyText={last_check.output}
            >
              {last_check.output}
            </CodePre>
          </div>
        </details>
      )}
    </TaskWaitingFrame>
  );
}

function NativeSubagentLink({
  taskTid,
  toolUseId,
  testId,
}: {
  taskTid: number;
  toolUseId: string;
  testId: string;
}) {
  const store = useTaskStore();
  const tid = useLayoutExternalStore(store.subscribeIndex("lineage"), () =>
    lineageLookup(store.index("lineage"))
      .toolUseChildren.get(taskTid)
      ?.get(toolUseId),
  );
  return tid === undefined ? null : (
    <TaskLink layout="chip" tid={tid} testId={testId} />
  );
}

type NativeChildKind = Extract<
  TaskResourceKind,
  "codex_thread" | "opencode_session"
>;

function useNativeChildTid(
  taskTid: number | undefined,
  kind: NativeChildKind,
  resourceId: string,
) {
  const store = useTaskStore();
  return useLayoutExternalStore(store.subscribeIndex("lineage"), () => {
    if (taskTid === undefined) return undefined;
    return findNativeChildTid(
      store.index("lineage"),
      taskTid,
      kind,
      resourceId,
    );
  });
}

function NativeChildLink({
  taskTid,
  resourceId,
  kind,
}: {
  taskTid: number;
  resourceId: string;
  kind: NativeChildKind;
}) {
  const childTid = useNativeChildTid(taskTid, kind, resourceId);
  return childTid === undefined ? null : (
    <TaskLink
      layout="chip"
      tid={childTid}
      testId={
        kind === "codex_thread" ? "codex-child-open" : "opencode-child-open"
      }
    />
  );
}

const codexStateCaptions = new Map([
  ["completed", resultTaskCaption("codex/wait", "success")!],
  ["errored", "Error from"],
  ["running", "Running"],
  ["pendingInit", "Starting"],
  ["interrupted", "Interrupted"],
  ["shutdown", "Closed"],
  ["notFound", "Not found"],
]);

function CodexAgentStatesResult({
  taskTid,
  threadId,
  status,
  message,
}: {
  taskTid: number | undefined;
  threadId: string;
  status: string;
  message: string | null;
}) {
  const childTid = useNativeChildTid(taskTid, "codex_thread", threadId);
  return (
    <div class="cydo-task-spec">
      <TaskLinkCaption caption={codexStateCaptions.get(status) ?? status}>
        {childTid === undefined ? (
          <code>{threadId}</code>
        ) : (
          <TaskLink
            layout="row"
            tid={childTid}
            testId="codex-child-result-open"
          />
        )}
      </TaskLinkCaption>
      {message !== null && (
        <TaskResultMarkdown tid={childTid ?? null} text={message} />
      )}
    </div>
  );
}

function toolInputFileList(
  viewPaths: string[],
  onViewFile: NonNullable<Props["onViewFile"]>,
) {
  if (viewPaths.length < 2) return null;
  return (
    <div class="tool-input-formatted">
      {viewPaths.map((path) => (
        <div key={path} class="tool-input-field">
          <span class="field-label">file:</span>
          <button
            class="tool-subtitle-path"
            onClick={(e) => {
              e.stopPropagation();
              onViewFile(path);
            }}
            type="button"
          >
            {path}
          </button>
        </div>
      ))}
    </div>
  );
}

export function toolResultView(
  {
    name,
    toolServer,
    driver,
    input,
    result,
  }: Pick<Props, "name" | "toolServer" | "driver" | "input" | "result">,
  {
    semantic,
    localFileAccess,
    taskTid,
    onViewFile,
  }: {
    semantic: ShellSemantic | null;
    localFileAccess: ReturnType<typeof useLocalFileAccess>;
    taskTid?: number;
    onViewFile?: Props["onViewFile"];
  },
) {
  const qKey = qualifiedToolKey(name, toolServer, driver);
  const isOpencodeRead = toolIs(name, driver, toolServer, "opencode/read");
  const filePath =
    toolIs(name, driver, toolServer, "claude/Read") &&
    typeof input.file_path === "string"
      ? input.file_path
      : (isOpencodeRead ||
            toolIs(name, driver, toolServer, "copilot/view", "pi/read")) &&
          typeof input.path === "string"
        ? input.path
        : toolIs(name, driver, toolServer, "agy/read_file") &&
            typeof input.Path === "string"
          ? input.Path
          : null;
  const structuredMcpResult = thirdPartyMcpStructuredContent(
    toolServer,
    driver,
    result?.toolResult,
  );
  const shell = toolViews[qKey]?.shell;
  const resultText =
    result && !shell ? extractResultText(result.content) : null;
  const codexAgents = isCodexCollaboration(name, driver, toolServer, input)
    ? decodeAgentsStates(result?.toolResult)?.agents
    : undefined;
  const cydoTaskItems = cydoTaskResultItems(qKey, result);
  const opencodeRead =
    isOpencodeRead && resultText != null && !result!.isError
      ? parseOpencodeReadFileResult(resultText)
      : null;
  const readRows =
    opencodeRead?.rows ??
    (toolIs(name, driver, toolServer, "agy/read_file") &&
    resultText != null &&
    !result!.isError
      ? parseAgyReadFileResult(resultText)
      : null);
  const useReadHighlight =
    ((toolIs(
      name,
      driver,
      toolServer,
      "claude/Read",
      "copilot/view",
      "pi/read",
    ) &&
      resultText?.trim() &&
      !result!.isError) ||
      readRows !== null) &&
    Boolean(filePath);
  const isExecCommand = qKey === "codex/exec_command";
  const useWebSearchResult =
    toolIs(name, driver, toolServer, "claude/WebSearch", "codex/webSearch") &&
    result != null &&
    !result.isError &&
    (resultText != null ||
      (result.toolResult != null && typeof result.toolResult === "object"));
  const useMarkdownFetch =
    toolIs(name, driver, toolServer, "claude/WebFetch") ||
    (toolIs(name, driver, toolServer, "opencode/webfetch") &&
      (input.format === undefined || input.format === "markdown"));
  let webFetchUrl: URL | undefined;
  if (useMarkdownFetch && result && !result.isError) {
    if (typeof input.url !== "string")
      throw new Error("WebFetch requires a URL string");
    webFetchUrl = new URL(input.url);
    if (webFetchUrl.protocol !== "http:" && webFetchUrl.protocol !== "https:")
      throw new Error("WebFetch requires an HTTP(S) URL");
  }
  const useOpencodeSearchResult =
    toolIs(name, driver, toolServer, "opencode/websearch") && !result?.isError;
  const useAgentResult =
    toolIs(name, driver, toolServer, "claude/Agent") &&
    result != null &&
    !result.isError &&
    resultText != null &&
    resultText.trim() !== "";
  const useTaskOutputResult =
    toolIs(name, driver, toolServer, "claude/TaskOutput") &&
    result &&
    !result.isError &&
    result.toolResult != null &&
    typeof result.toolResult === "object";
  const useTaskStopResult =
    toolIs(name, driver, toolServer, "claude/TaskStop") &&
    result &&
    !result.isError &&
    result.toolResult != null &&
    typeof result.toolResult === "object";
  const useTaskListResult =
    toolIs(name, driver, toolServer, "claude/TaskList") &&
    result &&
    !result.isError &&
    result.toolResult != null &&
    typeof result.toolResult === "object";
  const useTaskGetResult =
    toolIs(name, driver, toolServer, "claude/TaskGet") &&
    result &&
    !result.isError &&
    result.toolResult != null &&
    typeof result.toolResult === "object";
  const useCommandExecutionResult =
    toolIs(
      name,
      driver,
      toolServer,
      "codex/commandExecution",
      "agy/run_command",
    ) &&
    result != null &&
    result.toolResult != null &&
    typeof result.toolResult === "object";
  const useBashResult =
    toolIs(name, driver, toolServer, "claude/Bash") &&
    result != null &&
    result.toolResult != null &&
    typeof result.toolResult === "object";
  const bashResult = useBashResult
    ? (result.toolResult as Record<string, unknown>)
    : null;
  const backgroundNotice = shellBackgroundNotice(
    qKey,
    harnessToolResult(toolServer, result),
  );
  const output = semantic?.output;
  const viewResult = output ? shellOutputView(output) : undefined;
  if (viewResult && !viewResult.ok) throw new Error(viewResult.reason);
  const view = viewResult?.value;
  const semanticShellRead = view?.kind === "git-object" ? view : null;
  const semanticOutputPlan = view?.kind === "plan" ? view.plan : undefined;
  const shellStdout =
    shell &&
    result &&
    ((!result.isError && (isExecCommand || view)) || semanticOutputPlan)
      ? shell.stdout(result)
      : null;
  const semanticOutputStdout =
    semanticOutputPlan && !result?.isError ? shellStdout : null;
  const semanticOutputElement =
    semanticOutputPlan != null &&
    semanticOutputStdout != null &&
    hasSemanticShellOutput(semanticOutputStdout, semanticOutputPlan) ? (
      <LocalFileContext.Provider value={localFileAccess}>
        <SemanticShellOutput
          stdout={semanticOutputStdout}
          outputPlan={semanticOutputPlan}
          search={view?.kind === "plan" && view.search}
        />
      </LocalFileContext.Provider>
    ) : null;
  const shouldRenderSemanticOutput = semanticOutputElement != null;
  const semanticPlanFallbackOutput =
    semanticOutputPlan != null && result != null && !shouldRenderSemanticOutput
      ? (shellStdout ?? shell?.stdout(result, "fallback"))
      : null;
  const taskOutputElement = useTaskOutputResult
    ? formatTaskOutputResult(result.toolResult as Record<string, unknown>)
    : null;
  const taskStopElement = useTaskStopResult
    ? formatTaskStopResult(result.toolResult as Record<string, unknown>)
    : null;
  const taskListElement = useTaskListResult
    ? formatTaskListResult(result.toolResult as Record<string, unknown>)
    : null;
  const taskGetElement = useTaskGetResult
    ? formatTaskGetResult(result.toolResult as Record<string, unknown>)
    : null;
  const commandExecutionElement = useCommandExecutionResult
    ? formatCommandExecutionResult(result.toolResult as Record<string, unknown>)
    : null;
  const bashElement = bashResult
    ? formatBashResult(bashResult, onViewFile)
    : null;
  const resultImagesElement =
    result &&
    (!useReadHighlight ||
      isOpencodeRead ||
      toolIs(name, driver, toolServer, "pi/read"))
      ? renderResultImages(result.content)
      : null;

  const execCommandOutput =
    isExecCommand && !result?.isError ? shellStdout : null;
  const primaryResultElement = result ? (
    backgroundNotice?.trim() ? (
      <SmartResultPre content={backgroundNotice} isError={result.isError} />
    ) : shouldRenderSemanticOutput ? (
      semanticOutputElement
    ) : semanticPlanFallbackOutput?.trim() ? (
      <ResultPre
        content={semanticPlanFallbackOutput}
        isError={result.isError}
      />
    ) : shellStdout?.trim() && semanticShellRead != null ? (
      <div data-testid="semantic-shell-read">
        <ReadResult
          content={shellStdout}
          filePath={semanticShellRead.filePath}
          stripLineNumberGutter={driver !== "pi"}
        />
      </div>
    ) : shellStdout?.trim() && view?.kind === "diff" ? (
      <div data-testid="semantic-shell-diff">
        <DiffResult content={shellStdout} />
      </div>
    ) : codexAgents?.length ? (
      <div class="tool-input-formatted">
        {codexAgents.map((agent) => (
          <CodexAgentStatesResult
            key={agent.threadId}
            taskTid={taskTid}
            {...agent}
          />
        ))}
      </div>
    ) : cydoTaskItems ? (
      <div class="tool-input-formatted">
        {cydoTaskItems.map((item, i) => {
          if (
            typeof item !== "object" ||
            item === null ||
            Array.isArray(item)
          ) {
            const fallbackText = typeof item === "string" ? item : String(item);
            return (
              <div key={i} class="cydo-task-spec">
                <div class="tool-input-field">
                  <span class="field-label">result:</span>
                  <span class="field-value"> {fallbackText}</span>
                </div>
              </div>
            );
          }
          const { fields, text } = formatCydoTaskResultItem(
            item as Record<string, unknown>,
          );
          const {
            taskType,
            desc,
            tid: tidVal,
            rest,
          } = cydoTaskItemFields(fields);
          const caption = resultTaskCaption(qKey, fields.status);
          const row =
            tidVal !== null ? (
              <TaskLink
                layout="row"
                tid={tidVal}
                event={resultQuestionEvent(qKey, fields.status, fields.qid)}
                testId="cydo-task-spec-open"
              />
            ) : null;
          return (
            <div key={i} class="cydo-task-spec">
              {row ? (
                caption ? (
                  <TaskLinkCaption caption={caption}>{row}</TaskLinkCaption>
                ) : (
                  row
                )
              ) : (
                <div class="cydo-task-spec-header">
                  <div class="cydo-task-spec-title">
                    {taskType && (
                      <span class="tool-subtitle-tag">{taskType}</span>
                    )}
                    {desc && <span class="field-value"> {desc}</span>}
                  </div>
                </div>
              )}
              {Object.entries(rest)
                .filter(([key]) => !row || key !== "title")
                .map(([k, v]) => (
                  <div key={k} class="tool-input-field">
                    <span class="field-label">{k}:</span>{" "}
                    <span class="field-value">{String(v)}</span>
                  </div>
                ))}
              {text &&
                (qKey === "cydo:Task" ? (
                  <TaskResultMarkdown tid={row ? tidVal : null} text={text} />
                ) : (
                  <Markdown text={text} class="text-content" />
                ))}
            </div>
          );
        })}
      </div>
    ) : execCommandOutput?.trim() ? (
      <ResultPre content={execCommandOutput} />
    ) : execCommandOutput !== null ||
      (!opencodeRead && readRows?.length === 0) ? null : useReadHighlight ? (
      <LocalFileContext.Provider value={localFileAccess}>
        {opencodeRead && <div class="text-content">{opencodeRead.header}</div>}
        <ReadResult
          content={resultText!}
          filePath={filePath!}
          stripLineNumberGutter={driver !== "pi"}
          parsedRows={readRows ?? undefined}
        />
        {opencodeRead?.footer && (
          <div class="text-content">{opencodeRead.footer}</div>
        )}
      </LocalFileContext.Provider>
    ) : useWebSearchResult ? (
      formatWebSearchResult({
        content: resultText,
        toolResult:
          result.toolResult != null && typeof result.toolResult === "object"
            ? (result.toolResult as Record<string, unknown>)
            : null,
      })
    ) : useOpencodeSearchResult && resultText?.trim() ? (
      <div class="tool-result-blocks">
        <Markdown text={resultText} class="text-content" />
      </div>
    ) : webFetchUrl && resultText?.trim() ? (
      <LocalFileContext.Provider value={{ webUrl: webFetchUrl }}>
        <div class="tool-result-blocks">
          <Markdown text={resultText} class="text-content" />
        </div>
      </LocalFileContext.Provider>
    ) : taskOutputElement ? (
      taskOutputElement
    ) : taskStopElement ? (
      taskStopElement
    ) : taskListElement ? (
      taskListElement
    ) : taskGetElement ? (
      taskGetElement
    ) : bashResult ? (
      renderResultText(shell!.stdout(result, "plain"), true, result.isError)
    ) : useAgentResult ? (
      <AgentResult
        resultText={resultText}
        toolResult={
          result.toolResult != null && typeof result.toolResult === "object"
            ? (result.toolResult as Record<string, unknown>)
            : null
        }
      />
    ) : toolServer && toolServer !== "cydo" ? (
      renderThirdPartyMcpResult(result, structuredMcpResult)
    ) : resultImagesElement ? null : shell ? (
      renderResultText(
        shell.stdout(result, "plain"),
        Array.isArray(result.content),
        result.isError,
      )
    ) : (
      renderResultContent(result.content, result.isError)
    )
  ) : null;
  const toolUseResultElement =
    result?.toolResult != null && typeof result.toolResult === "object"
      ? formatToolUseResult(
          name,
          toolServer,
          driver,
          result.toolResult as Record<string, unknown> | unknown[],
        )
      : null;
  const hasResultContent = Boolean(
    resultImagesElement ||
    primaryResultElement ||
    commandExecutionElement ||
    bashElement ||
    toolUseResultElement,
  );

  return {
    hasContent: hasResultContent,
    outputKind: view?.kind,
    body: (
      <LocalFileContext.Provider value={null}>
        <div class="tool-result-container">
          {resultImagesElement}
          {primaryResultElement}
        </div>
        {commandExecutionElement}
        {bashElement}
        {toolUseResultElement}
      </LocalFileContext.Provider>
    ),
  };
}

const resultTextStyle = {
  ...toolTextStyle,
  lineHeight: 16,
  blankLine: 16,
  charWidth: 7.2,
  inset: 0,
};
const uiTextStyle = { ...resultTextStyle, lineHeight: 15, charWidth: 6.2 };
export const toolHostLayout: Record<string, Layout> = {
  // Native Claude, Codex and OpenCode child links resolve in the renderer.
  // Chip wrapping can add a line until the row's measured height is cached.
  "tool-header-model": {
    chrome: 30,
    inset: 48,
    preWrap: true,
    text: { lineHeight: 18, blankLine: 18 },
  },
  "tool-input-formatted": {
    chrome: 17,
    inset: 24,
    text: uiTextStyle,
    markdown: { ...proseStyle, lineHeight: 19.2, charWidth: 6.4, blankLine: 6 },
  },
  "tool-input-field": { chrome: 4 },
  "field-value-block": {
    chrome: 16,
    inset: 32,
    preWrap: true,
    text: resultTextStyle,
  },
  "tool-result-container": {
    chrome: 17,
    inset: 24,
    cap: 383,
    text: resultTextStyle,
  },
  "tool-result": { chrome: 17, inset: 24, cap: 383, preWrap: true },
  "tool-result-blocks": { chrome: 17, inset: 24, cap: 383 },
  "git-commit-message": { preWrap: true },
  "cydo-task-spec": {
    chrome: 18,
    followingChrome: 17,
    inset: 26,
    preWrap: true,
  },
  "task-link-caption": { chrome: 5 },
  "task-link-row": { chrome: 4 },
  "ask-question": { chrome: 4, followingChrome: 25 },
  "ask-question-header": { chrome: 4 },
  "ask-options": { rowGap: 4 },
  "ask-option": { chrome: 14, inset: 22 },
  "ask-option-label": { chrome: 2 },
  "ask-answer": { chrome: 6 },
  "todo-list": { chrome: 4 },
  "todo-item": { chrome: 4, inset: 24, text: { charWidth: 5.7 } },
  "filechange-list": { chrome: 6, rowGap: 8, toggleInset: 22 },
  "filechange-change": { chrome: 18, inset: 18 },
  "filechange-meta": { chrome: 2, flowGap: 4 },
  "tool-subtitle-path": {
    nowrap: true,
    ellipsis: true,
    flowItem: { text: { lineHeight: 17, charWidth: 8 } },
  },
  "tool-subtitle-tag": {
    flowOnly: true,
    flowItem: {
      chrome: 2,
      inset: 10,
      text: { lineHeight: 15, charWidth: 6.2 },
    },
  },
  "tool-path-wrap": { flowOnly: true, flowItem: { inset: 24, minHeight: 20 } },
  "web-search-link": {
    chrome: 6,
    inset: 18,
    nowrap: true,
    ellipsis: true,
    maxInlineWidth: 400,
  },
  "web-search-links": { chrome: 17, flowGap: 6 },
  "web-search-iteration": { chrome: 12 },
  "web-search-query": { chrome: 4 },
  "agent-result-details": { chrome: 6 },
  "write-content": { preWrap: true, text: resultTextStyle },
  "user-text": { preWrap: true },
};

function walkResultText(content: string, ctx: WalkContext) {
  return plainSegments(content, { ...resultTextStyle }, ctx.cap);
}

function walkPreview(
  content: string,
  path: string | undefined,
  ctx: WalkContext,
) {
  const format = detectRenderableFormat(path, content);
  if (format === "svg") return [imageSegment({})];
  if (format === "markdown")
    return markdownSegments(content, proseStyle, "document", ctx.cap);
  // The final newline terminates the last display row.
  return walkResultText(content.replace(/\r?\n$/, ""), ctx);
}

function walkDiff(
  source: FileDiffSource,
  path: string | undefined,
  ctx: WalkContext,
): Segment[] {
  if (source.kind === "content")
    return [fixed(16), ...walkPreview(source.content, path, ctx)];
  const preview = fileDiffSourcePreview(source);
  const followsFileMeta = ctx.previousHostClasses?.includes("filechange-meta");
  if (preview.kind === "patch") {
    ctx.visitHost?.("pre", ["write-content"]);
    const newline = preview.patchText.indexOf("\n");
    const first =
      newline === -1 ? preview.patchText : preview.patchText.slice(0, newline);
    // The copy control floats beside the first line of the source preview.
    return [
      fixed(followsFileMeta ? 6 : 0),
      preWrappedSegment(first, { ...resultTextStyle, inset: 28 }),
      ...(newline === -1
        ? []
        : [
            preWrappedSegment(
              preview.patchText.slice(newline + 1),
              resultTextStyle,
            ),
          ]),
    ];
  }
  ctx.visitHost?.("div", ["diff-view"]);
  ctx.visitHost?.("div", ["diff-header"]);
  const style = { ...patchTextStyle, inset: 58 };
  if (preview.kind === "hunks")
    return [
      fixed(
        followsFileMeta
          ? 2 + preview.hunks.length * (style.lineHeight + 2)
          : 36 + Math.max(0, preview.hunks.length - 1) * (style.lineHeight + 2),
      ),
      ...preview.hunks.flatMap((hunk) =>
        plainSegments(
          hunk.lines.filter(isHunkContentRow).join("\n"),
          style,
          ctx.cap,
        ),
      ),
    ];
  return [
    fixed(36),
    ...plainSegments(
      diffLines(preview.oldText, preview.newText)
        .flatMap((change) =>
          splitChangeLines(change.value).map((line) => "  " + line),
        )
        .join("\n"),
      style,
      ctx.cap,
    ),
  ];
}

const toolHeightComponents = new Map([
  sized(ToolCallLabel, { expand: ToolCallLabel }),
  sized(CydoLogo, { none: true }),
  sized(Fragment, { transparent: true }),
  sized(LocalFileContext.Provider, { transparent: true }),
  sized(AskUserQuestionInput, { expand: AskUserQuestionInput }),
  sized(EditInput, { expand: EditInput }),
  sized(FileChangeRow, { expand: FileChangeRow }),
  sized(ApplyPatchChanges, { expand: ApplyPatchChanges }),
  sized(ApplyPatchFallback, {
    expand: ({ patchText }) => <pre class="write-content">{patchText}</pre>,
  }),
  sized(TaskLinkCaption, { expand: TaskLinkCaption }),
  sized(AgentResult, { expand: AgentResult }),
  sized(DiffWithToggle, {
    model: ({ children, defaultSource, rawText }, ctx) => {
      const content = defaultSource
        ? walkResultText(rawText, ctx)
        : walkToolTree(children, { ...ctx, inDiffToggle: true });
      return content && [fixed(26), ...content];
    },
  }),
  sized(CopyButton, { none: true }),
  sized(ViewFileButton, { none: true }),
  sized(PathDisplay, { expand: PathDisplay }),
  sized(FileChangePathDisplay, { expand: FileChangePathDisplay }),
  sized(Markdown, {
    model: ({ text, class: className, documentMode }, ctx) => [
      ...(className === "ask-question-text" ? [fixed(8)] : []),
      ...markdownSegments(
        text,
        className === "ask-option-desc"
          ? { ...proseStyle, lineHeight: 19.5, charWidth: 6.2 }
          : ctx.resultContainer || className === "ask-question-text"
            ? { ...uiTextStyle, blankLine: 8 }
            : (ctx.markdown ?? proseStyle),
        documentMode ? "document" : "chat",
        ctx.cap,
      ),
    ],
  }),
  sized(TaskResultMarkdown, {
    model: ({ text }, ctx) =>
      markdownSegments(text, uiTextStyle, "chat", ctx.cap),
  }),
  sized(ShellCommandInput, {
    model: ({ displayCommand }) => [
      preWrappedSegment(displayCommand, resultTextStyle),
    ],
  }),
  sized(ExecInput, {
    model: ({ script }) => [preWrappedSegment(script, resultTextStyle)],
  }),
  sized(CodePre, {
    expand: ({ class: className, copyText, children }) => (
      <pre class={className}>
        {typeof children === "string" ? children : copyText}
      </pre>
    ),
  }),
  sized(ResultPre, {
    expand: ({ content, class: className, isError }) => (
      <pre
        class={`tool-result${isError ? " error" : ""}${className ? ` ${className}` : ""}`}
      >
        {stripAnsi(content)}
      </pre>
    ),
  }),
  sized(SmartResultPre, {
    expand: ({ content }) => (
      <pre class="tool-result">{stripAnsi(content)}</pre>
    ),
  }),
  sized(FileDiffPreview, {
    model: ({ source, path }, ctx) => walkDiff(source, path, ctx),
  }),
  sized(FileContentPreview, {
    model: (
      { content, filePath, renderedView, sourceContent, defaultSource },
      ctx,
    ) => {
      if (!defaultSource && renderedView)
        return walkToolTree(renderedView, ctx);
      if (
        !defaultSource &&
        detectRenderableFormat(filePath, content) === "markdown"
      ) {
        return [
          fixed(22),
          ...markdownSegments(
            content,
            {
              ...proseStyle,
              lineHeight: 19.2,
              charWidth: 6.1,
              inset: 16,
              blankLine: 6,
            },
            "document",
            ctx.cap,
          ),
        ];
      }
      return defaultSource
        ? walkResultText(sourceContent ?? content, ctx)
        : walkPreview(content, filePath, ctx);
    },
  }),
  sized(TaskSpecsInput, { expand: ({ tasks }) => taskSpecsTree(tasks, []) }),
  sized(TaskLink, {
    model: ({ layout }, ctx) => [
      fixed(layout === "row" ? 26 : ctx.style.lineHeight),
    ],
  }),
  sized(TaskIdentity, {
    model: () => [fixed(16)],
  }),
  sized(CodexAgentStatesResult, {
    model: ({ message }, ctx) => [
      fixed(42),
      ...(message
        ? markdownSegments(message, uiTextStyle, "chat", ctx.cap)
        : []),
    ],
  }),
  sized(ReadResult, {
    model: ({ content, filePath, stripLineNumberGutter, parsedRows }, ctx) => {
      const rendered = detectRenderableFormat(filePath);
      if (!rendered && !parsedRows)
        return walkToolTree(<pre class="tool-result">{content}</pre>, ctx);
      const text = readResultRows(content, stripLineNumberGutter, parsedRows)
        .map(
          ({ prefix, code, terminator }) =>
            (rendered ? "" : prefix) + code + terminator,
        )
        .join("");
      return rendered
        ? walkPreview(text, filePath, ctx)
        : walkToolTree(<pre class="tool-result">{text}</pre>, ctx);
    },
  }),
  sized(DiffResult, {
    model: ({ content }, ctx) =>
      walkToolTree(
        structuredDiffResult(content) ?? <ResultPre content={content} />,
        ctx,
      ),
  }),
  sized(ContextDisclosure, {
    model: (_props, ctx) => {
      ctx.visitHost?.("details", [
        "context-disclosure",
        "context-disclosure-footer",
      ]);
      ctx.visitHost?.("summary", []);
      // The closed summary ellipsizes. Footer padding and border add 7px.
      return [fixed(23)];
    },
  }),
  sized(ResultImages, {
    model: ({ srcs }) => srcs.map(() => imageSegment({})),
  }),
]);

export function walkToolTree(
  node: ComponentChildren,
  ctx: WalkContext = { style: resultTextStyle },
): Segment[] | null {
  return walkHeight(node, toolHeightComponents, toolHostLayout, ctx, (name) => {
    if (import.meta.env.MODE === "test")
      throw new Error(`no height model for <${name}>`);
  });
}

export const toolHeightRegistry = toolHeightComponents;

const noViewFileAction = () => {};

function baseToolHeightSegments(block: Block): Segment[] | null {
  if (!block.name) return [];
  const call = blockToolCall(block);
  const { name, toolServer, driver, input, result } = call;
  const view = toolInputView(name, toolServer, driver, input, call);
  const paths = view.inputOpen
    ? (view.filePaths ?? getToolCallFilePaths(name, driver, toolServer, input))
    : [];
  const rv =
    result &&
    toolResultView(call, {
      semantic: null,
      localFileAccess: null,
      onViewFile: noViewFileAction,
    });
  const resultOpen =
    rv?.hasContent && toolResultDefaultOpen({ ...call, shell: null });
  const inputParts = view.inputOpen
    ? walkToolTree(
        <>
          <div class="tool-header-model">
            <ToolCallLabel name={name} toolServer={toolServer} />{" "}
            {view.subtitle}
          </div>
          {!toolIs(name, driver, toolServer, "codex/fileChange") &&
            toolInputFileList(paths, noViewFileAction)}
          {view.body}
        </>,
      )
    : [fixed(toolHeaderHeight + 10)];
  const resultParts = walkToolTree(
    <>
      {resultOpen && rv.body}
      {block.type === "tool_use" && !!block.contextRecords?.length && (
        <ContextDisclosure records={block.contextRecords} variant="footer" />
      )}
    </>,
  );
  if (inputParts === null || resultParts === null) return null;
  return [
    ...inputParts,
    ...(rv?.hasContent ? [fixed(toolResultHeaderHeight)] : []),
    ...resultParts,
    ...toolAuxiliaryHeight(block),
  ];
}

export const ToolCall = memo(
  function ToolCall({
    name,
    toolServer,
    driver,
    toolUseId,
    outlineKey,
    input,
    ask,
    result,
    contextRecords,
    nativeTask: taskRun,
    taskTid,
    onBackground,
    permission,
    streaming,
    children,
    onViewFile,
    enrichment,
  }: Props) {
    const localFileAccess = useLocalFileAccess();
    const qKey = qualifiedToolKey(name, toolServer, driver);
    const copilotChildFailed =
      qKey === "copilot/task" &&
      (taskRun?.status === "failed" || taskRun?.status === "killed");
    const nativeTask =
      taskRun?.foreground && !copilotChildFailed ? undefined : taskRun;
    const target = callTarget(name, driver, toolServer, input, enrichment);
    const subagentLinkTestId =
      qKey === "agy/invoke_subagent"
        ? "agy-subagent-open"
        : qKey === "claude/Task" || qKey === "claude/Agent"
          ? "claude-subagent-open"
          : qKey === "copilot/task"
            ? "copilot-subagent-open"
            : undefined;
    const [requested, setRequested] = useState(false);
    const [inputOpenOverride, setInputOpenOverride] = useState<boolean | null>(
      null,
    );
    const [resultOpenOverride, setResultOpenOverride] = useState<
      boolean | null
    >(null);
    const inputView = toolInputView(name, toolServer, driver, input, {
      ask,
      result,
      spawnedTids: enrichment?.spawnedTids,
      streaming: streaming ?? false,
    });
    const inputOpen = inputOpenOverride ?? inputView.inputOpen;
    const childThreads = childThreadInput(input);
    const activityThreadId = childThreads.take("agentThreadId");
    const childThreadIds = toolIs(
      name,
      driver,
      toolServer,
      "codex/subAgentActivity",
    )
      ? activityThreadId === undefined
        ? []
        : [activityThreadId]
      : isCodexCollaboration(name, driver, toolServer, input)
        ? (childThreads.take("receiverThreadIds") ?? [])
        : [];
    const childSessionId = toolIs(name, driver, toolServer, "opencode/subagent")
      ? result?.toolResult &&
        typeof result.toolResult === "object" &&
        "sessionID" in result.toolResult
        ? result.toolResult.sessionID
        : input.sessionID
      : undefined;
    const viewPaths = onViewFile
      ? (inputView.filePaths ??
        getToolCallFilePaths(name, driver, toolServer, input))
      : [];

    const shell = toolViews[qKey]?.shell;
    const shellActionCommand =
      shell !== undefined
        ? extractShellActionCommand(harnessToolResult(toolServer, result))
        : null;
    const semanticCommand =
      shell !== undefined
        ? extractSemanticShellCommand(
            extractShellInputCommand(input),
            shellActionCommand,
          )
        : null;
    const shellSemantic = useToolShellSemantic(
      semanticCommand,
      shell?.workdirField,
      input,
    );
    const semantic = shellSemantic?.ok === true ? shellSemantic.value : null;
    const resultView = toolResultView(
      { name, toolServer, driver, input, result },
      { semantic, localFileAccess, taskTid, onViewFile },
    );
    const resultOpen =
      resultOpenOverride ??
      toolResultDefaultOpen({
        name,
        toolServer,
        driver,
        input,
        result,
        shell: semantic && {
          output: resultView.outputKind,
          write: semantic.kind === "write",
        },
      });

    const taskFailed =
      nativeTask?.status === "failed" ||
      nativeTask?.status === "killed" ||
      nativeTask?.status === "stopped";
    const taskFinished = taskFailed || nativeTask?.status === "completed";
    return (
      <div
        data-outline-key={outlineKey}
        id={toolUseId ? `tool-${toolUseId}` : undefined}
        class={`tool-call${streaming ? " streaming" : ""}${
          (nativeTask ? taskFailed : result?.isError) ? " tool-error" : ""
        }`}
      >
        <div
          class="tool-header"
          aria-expanded={inputOpen}
          onClick={(e) => {
            if ((e.target as Element).closest("a")) return;
            setInputOpenOverride(!inputOpen);
          }}
        >
          <span class="tool-icon">
            {nativeTask ? (
              taskFinished ? (
                <span
                  class="action-icon"
                  title={
                    nativeTask.error ??
                    nativeTask.summary ??
                    `Task ${nativeTask.status}`
                  }
                  dangerouslySetInnerHTML={{
                    __html: taskFailed ? errorIcon : checkIcon,
                  }}
                />
              ) : (
                <ClockIcon title="Running in background" />
              )
            ) : result ? (
              result.isError ? (
                <span
                  class="action-icon"
                  dangerouslySetInnerHTML={{ __html: errorIcon }}
                />
              ) : (
                <span
                  class="action-icon"
                  dangerouslySetInnerHTML={{ __html: checkIcon }}
                />
              )
            ) : permission === "asked" ? (
              <span
                class="action-icon tool-icon-asked"
                title="Awaiting a permission decision"
                dangerouslySetInnerHTML={{ __html: questionIcon }}
              />
            ) : (
              <ToolSpinner
                title={
                  permission === "answered"
                    ? "Permission decision sent; awaiting the agent"
                    : "Running"
                }
                answered={permission === "answered"}
              />
            )}
          </span>
          <ToolCallLabel name={name} toolServer={toolServer} />
          {inputView.subtitle}
          {toolUseId !== undefined &&
            taskTid !== undefined &&
            subagentLinkTestId !== undefined && (
              <NativeSubagentLink
                taskTid={taskTid}
                toolUseId={toolUseId}
                testId={subagentLinkTestId}
              />
            )}
          {taskTid !== undefined &&
            childThreadIds.map((threadId) => (
              <NativeChildLink
                key={threadId}
                taskTid={taskTid}
                resourceId={threadId}
                kind="codex_thread"
              />
            ))}
          {taskTid !== undefined && typeof childSessionId === "string" && (
            <NativeChildLink
              taskTid={taskTid}
              resourceId={childSessionId}
              kind="opencode_session"
            />
          )}
          {target !== undefined && (
            <TaskLink
              layout="chip"
              tid={target.tid}
              event={target.event}
              testId="cydo-call-target-open"
            />
          )}
          {(toolIs(
            name,
            driver,
            toolServer,
            "claude/Edit",
            "pi/edit",
            "opencode/edit",
            "agy/edit_file",
            "agy/read_file",
          ) ||
            toolIs(
              name,
              driver,
              toolServer,
              "codex/apply_patch",
              "opencode/patch",
            ) ||
            isFileWriteTool(name, driver, toolServer)) &&
            viewPaths.length > 0 &&
            onViewFile && (
              <ViewFileButton path={viewPaths[0]!} onViewFile={onViewFile} />
            )}
          {onBackground && (
            <button
              class="btn btn-background"
              disabled={requested}
              title="Move to the background: the agent continues while this keeps running"
              onClick={(e) => {
                e.stopPropagation();
                setRequested(true);
                onBackground(toolUseId!);
              }}
            >
              Background
            </button>
          )}
        </div>
        {inputOpen &&
          !toolIs(name, driver, toolServer, "codex/fileChange") &&
          onViewFile &&
          toolInputFileList(viewPaths, onViewFile)}
        {inputOpen && inputView.body}
        {children}
        {!result &&
          enrichment?.waiting &&
          addsCarrierWaitDetails(qKey, enrichment.waiting, enrichment) && (
            <CarrierWaitSection
              waiting={enrichment.waiting}
              caller={qKey === "cydo:Answer" ? "answer" : "call"}
            />
          )}
        {result && resultView.hasContent && (
          <div class="tool-result-section" data-testid="tool-result">
            <div
              class="tool-result-header"
              onClick={() => {
                setResultOpenOverride(!resultOpen);
              }}
            >
              <DisclosureIcon open={resultOpen} />
              Result
            </div>
            {resultOpen && resultView.body}
          </div>
        )}
        {contextRecords?.length ? (
          <ContextDisclosure records={contextRecords} variant="footer" />
        ) : null}
      </div>
    );
  },
  (prev, next) =>
    prev.name === next.name &&
    prev.toolServer === next.toolServer &&
    prev.toolSource === next.toolSource &&
    prev.driver === next.driver &&
    prev.toolUseId === next.toolUseId &&
    prev.input === next.input &&
    prev.result === next.result &&
    prev.contextRecords === next.contextRecords &&
    prev.enrichment === next.enrichment &&
    prev.nativeTask === next.nativeTask &&
    prev.taskTid === next.taskTid &&
    prev.onBackground === next.onBackground &&
    prev.permission === next.permission &&
    prev.streaming === next.streaming &&
    prev.children === next.children &&
    prev.onViewFile === next.onViewFile,
);
