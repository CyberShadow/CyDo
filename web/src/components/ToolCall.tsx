import {
  TaskIdentity,
  TaskLink,
  TaskLinkCaption,
  useTaskLinks,
} from "./TaskLink";
import { parseCreatedTaskResult } from "../cydoToolResults";
import { h, Fragment, ComponentChildren } from "preact";
import { memo } from "preact/compat";
import { useState, useMemo, useEffect, useRef } from "preact/hooks";
import { marked } from "marked";
import type { ItemPermissionStage } from "../protocol";
import type {
  ItemEnrichment,
  NativeTaskRun,
  ToolResult,
  ToolResultContent,
} from "../types";
import { qualifiedToolKey, toolIs } from "../toolIdentity";
import { sanitizeHtml } from "../sanitize";
import {
  useHighlight,
  useHighlightRows,
  renderHighlightedSource,
  langFromPath,
  renderHighlightedRow,
} from "../highlight";
import { hasAnsi, renderAnsi } from "../ansi";
import { Markdown } from "./Markdown";
import { LocalFileContext, useLocalFileAccess } from "./LocalFileContext";
import { CodePre } from "./CopyButton";
import checkIcon from "../icons/check.svg?raw";
import errorIcon from "../icons/error.svg?raw";
import questionIcon from "../icons/question.svg?raw";
import { DiffView, HunkDiffView } from "./diff/DiffView";
import { DiffResult } from "./diff/DiffResult";
import { ResultImages } from "./ResultImages";
import { ResultPre } from "./ResultPre";
import {
  FileContentPreview,
  SvgPreview,
} from "./file-preview/FileContentPreview";
import { MarkdownDiffPreview } from "./file-preview/MarkdownDiffPreview";
import { SvgDiffPreview } from "./file-preview/SvgDiffPreview";
import { SourceRenderedToggle } from "./file-preview/SourceRenderedToggle";
import { SourceNodeView } from "./SourceNodeView";
import { PathDisplay } from "./PathDisplay";
import {
  ApplyPatchChanges,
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
  getApplyPatchFileChanges,
  getBashEditDiff,
  getBashEditDiffFileChanges,
  getNormalizedFilePaths,
  parseCodexFileChanges,
} from "../lib/fileChanges";
import { parsePatchTextFromInput, type PatchHunk } from "../lib/patches";
import { shellOutputView } from "../lib/shellOutput";
import {
  useShellSemantic,
  type ShellScriptExecSemantic,
} from "../lib/shellSemantic";
import { splitOutputRows } from "../lib/outputPlan";
import type { SourceNode } from "../lib/sourceTree";
import { isShellCommandWrapperEmbed } from "../lib/shellSourceTree";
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
 * 1. Reclassification first. Treat the *classified* operation, not the raw
 *    tool name. Codex commandActions and our shell-semantic parser can
 *    downgrade a generic shell call into a file read/write/diff; the rules
 *    below apply to the classified kind.
 *
 * 2. Errors are always visible. Any "hide" rule below is conditional on
 *    success. Failed tool calls (result.isError) show their output regardless
 *    of category.
 *
 * 3. Output visibility on success:
 *    - Mutations (file edit/write, patch apply, semantic-shell write,
 *      status-update tools): hidden — output is just a confirmation.
 *    - Local reads (file reads, listings via Glob/Grep, semantic-shell
 *      read/diff): hidden — user can re-derive from the local source.
 *    - Remote/novel content (WebSearch, WebFetch): visible — content can't
 *      be locally re-derived.
 *    - Commands (shell stdout/stderr) and sub-agent results: visible.
 *
 * 4. Input visibility: visible by default, collapsed when the meaningful
 *    args are already surfaced in the subtitle/header so re-displaying them
 *    in the input section would be redundant.
 *
 * 5. Folding: when input and output represent two halves of one interaction
 *    (AskUserQuestion: question in input, answer folded back in), only the
 *    merged view is shown.
 */

/** Check if tool is a shell command executor across agents. */
const isShellTool = (
  name: string,
  driver?: string,
  toolServer?: string,
): boolean =>
  toolIs(
    name,
    driver,
    toolServer,
    "claude/Bash",
    "copilot/bash",
    "codex/commandExecution",
    "codex/local_shell_call",
    "codex/exec_command",
    "cydo:Bash",
    "cydo:UnsandboxedCommand",
  );

/** Check if tool is a file write operation across agents. */
const isFileWriteTool = (
  name: string,
  driver?: string,
  toolServer?: string,
): boolean =>
  toolIs(name, driver, toolServer, "claude/Write", "codex/fileChange");

const isFileSearchTool = (
  name: string,
  driver?: string,
  toolServer?: string,
): boolean =>
  toolIs(
    name,
    driver,
    toolServer,
    "claude/Glob",
    "claude/Grep",
    "copilot/glob",
    "copilot/grep",
  );

/** Extract plain text from tool result content, regardless of shape. */
function extractResultText(
  content: ToolResultContent | null | undefined,
): string | null {
  if (content == null) return null;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return null;
  const texts = content
    .filter((b) => b.type === "text" && b.text)
    .map((b) => b.text!);
  return texts.length > 0 ? texts.join("") : null;
}

function extractShellInputCommand(
  input: Record<string, unknown>,
): string | null {
  if (typeof input.command === "string") return input.command;
  if (typeof input.cmd === "string") return input.cmd;
  return null;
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

function extractShellDisplayCommand(
  input: Record<string, unknown>,
  actionCommand?: ShellActionCommand | null,
): string | null {
  const base = extractShellInputCommand(input);
  if (!actionCommand) return base;
  if (!base) return actionCommand.command;
  // Only Codex's sole unknown action is a lossless full-command fallback.
  if (actionCommand.isSole && actionCommand.isUnknown)
    return actionCommand.command;
  return base;
}

function extractSemanticShellCommand(
  input: Record<string, unknown>,
  actionCommand?: ShellActionCommand | null,
): string | null {
  const base = extractShellInputCommand(input);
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
  input: Record<string, unknown>;
  result?: ToolResult;
  nativeTask?: NativeTaskRun;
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
    toolIs(name, driver, toolServer, "copilot/view") &&
      typeof input.path === "string"
      ? input.path
      : null,
  );

  if (toolIs(name, driver, toolServer, "codex/fileChange")) {
    const parsed = parseCodexFileChanges(input);
    for (const path of getNormalizedFilePaths(parsed.changes)) addPath(path);
  }

  if (toolIs(name, driver, toolServer, "codex/apply_patch")) {
    const rows = getApplyPatchFileChanges(input);
    for (const path of getNormalizedFilePaths(rows)) addPath(path);
  }

  return paths;
}

function EditInput({
  input,
  result,
}: {
  input: Record<string, unknown>;
  result?: ToolResult;
}) {
  const oldString = input.old_string as string;
  const newString = input.new_string as string;
  const filePath =
    typeof input.file_path === "string" ? input.file_path : undefined;
  const format = detectRenderableFormat(filePath);
  const { file_path, old_string, new_string, replace_all, ...remaining } =
    input;
  const patchHunks = (result?.toolResult as Record<string, unknown> | undefined)
    ?.structuredPatch;
  const originalFile =
    typeof (result?.toolResult as Record<string, unknown> | undefined)
      ?.originalFile === "string"
      ? ((result!.toolResult as Record<string, unknown>).originalFile as string)
      : null;

  return formatGenericInput(
    {
      ...remaining,
      ...(replace_all === false || (!filePath && "replace_all" in input)
        ? { replace_all }
        : {}),
    },
    format === "markdown" ? (
      <MarkdownDiffPreview
        oldText={oldString}
        newText={newString}
        filePath={filePath}
      />
    ) : format === "svg" ? (
      <SvgDiffPreview
        oldText={oldString}
        newText={newString}
        filePath={filePath}
        originalFile={originalFile}
      />
    ) : Array.isArray(patchHunks) && patchHunks.length > 0 ? (
      <HunkDiffView hunks={patchHunks as PatchHunk[]} filePath={filePath} />
    ) : (
      <DiffView oldStr={oldString} newStr={newString} filePath={filePath} />
    ),
  );
}

function WriteInput({ input }: { input: Record<string, unknown> }) {
  const content = input.content as string;
  const filePath =
    typeof input.file_path === "string" ? input.file_path : undefined;
  const { file_path, content: _content, ...remaining } = input;
  return formatGenericInput(
    remaining,
    <FileContentPreview
      filePath={filePath}
      content={content}
      defaultSource={false}
    />,
  );
}

function getSingleFileChangeHeaderSubtitle(
  input: Record<string, unknown>,
): h.JSX.Element | null {
  const { changes, unparsed } = parseCodexFileChanges(input);
  if (changes.length !== 1 || unparsed.length > 0) return null;

  const change = changes[0]!;
  if (!change.path) return null;

  return (
    <Fragment>
      <span class="tool-subtitle-tag">{change.label}</span>
      <FileChangePathDisplay path={change.path} />
    </Fragment>
  );
}

function FileChangeInput({ input }: { input: Record<string, unknown> }) {
  const { changes, unparsed } = parseCodexFileChanges(input);
  if (changes.length === 0) return formatGenericInput(input);
  const showRowMeta =
    changes.length > 1 || unparsed.length > 0 || !changes[0]!.path;

  const { changes: _changes, ...remaining } = input;
  if (unparsed.length > 0) {
    remaining.changes = unparsed;
  }
  return formatGenericInput(
    remaining,
    <div class="filechange-list">
      {changes.map((change, i) => {
        const raw = change.raw as Record<string, unknown>;
        const { path, file_path, kind, op, ...fields } = raw;
        if ("path" in raw && path !== change.path) fields.path = path;
        if (
          "file_path" in raw &&
          (typeof path === "string" || file_path !== change.path)
        )
          fields.file_path = file_path;
        if (kind && typeof kind === "object" && !Array.isArray(kind)) {
          const { type, ...kindFields } = kind as Record<string, unknown>;
          if (typeof type !== "string" && "type" in kind)
            kindFields.type = type;
          if (Object.keys(kindFields).length > 0) fields.kind = kindFields;
          if ("op" in raw && typeof type === "string") fields.op = op;
        } else if ("kind" in raw) {
          if (typeof kind !== "string") fields.kind = kind;
          if ("op" in raw && typeof kind === "string") fields.op = op;
        }
        const renderedText: Record<string, string | undefined> = {
          old_string: change.oldText,
          oldString: change.oldText,
          new_string: change.newText,
          newString: change.newText,
          content: change.content,
          patchText: change.patchText,
          diff: change.patchText ?? change.content,
        };
        const remainingFields = Object.fromEntries(
          Object.entries(fields).filter(
            ([key, value]) =>
              renderedText[key] === undefined || renderedText[key] !== value,
          ),
        );
        return (
          <Fragment key={i}>
            <FileChangeRow change={change} showMeta={showRowMeta} />
            {Object.keys(remainingFields).length > 0 &&
              formatGenericInput(remainingFields)}
          </Fragment>
        );
      })}
    </div>,
  );
}

function ApplyPatchInput({ input }: { input: Record<string, unknown> }) {
  const patchText = parsePatchTextFromInput(input);
  if (!patchText) return formatGenericInput(input);

  const patchField = ["input", "patchText", "patch", "diff"].find(
    (key) => input[key] === patchText,
  )!;
  const { [patchField]: _patch, ...remaining } = input;

  return formatGenericInput(
    remaining,
    <ApplyPatchChanges patchText={patchText} alwaysShowMeta={false} />,
  );
}

function ExecInput({ input }: { input: Record<string, unknown> }) {
  const script = input.input as string;
  const tree = useSourceTree("codex-code-mode", script);
  const tokens = useHighlight(tree === null ? script : null, "javascript");
  const { input: _consumed, ...remaining } = input;
  return formatGenericInput(
    remaining,
    tree !== null ? (
      renderSourceTreeCommand(tree)
    ) : (
      <CodePre class="write-content" copyText={script}>
        {renderHighlightedSource(script, tokens)}
      </CodePre>
    ),
  );
}

function formatWaitDuration(milliseconds: number): string {
  const rounded = (value: number) => Math.round(value * 10) / 10;
  const roundedMilliseconds = rounded(milliseconds);
  if (roundedMilliseconds < 1000) return `${roundedMilliseconds}ms`;
  const seconds = rounded(milliseconds / 1000);
  if (seconds < 60) return `${seconds}s`;
  const minutes = rounded(milliseconds / 60_000);
  if (minutes < 60) return `${minutes}m`;
  return `${rounded(milliseconds / 3_600_000)}h`;
}

function WaitInput({ input }: { input: Record<string, unknown> }) {
  const { yield_time_ms, ...remaining } = input;
  return formatGenericInput({
    ...remaining,
    ...("yield_time_ms" in input && {
      yield_time_ms:
        typeof yield_time_ms === "number"
          ? formatWaitDuration(yield_time_ms)
          : yield_time_ms,
    }),
  });
}

function ShellCommandInput({
  input,
  result,
}: {
  input: Record<string, unknown>;
  result?: ToolResult;
}) {
  const actionCommand = extractShellActionCommand(result);
  const displayCommand = extractShellDisplayCommand(input, actionCommand);
  const semanticCommand = extractSemanticShellCommand(input, actionCommand);
  const semantic = useShellSemantic(semanticCommand);
  const parsedSourceTree = useSourceTree("bash", displayCommand);
  const isHeredocWrite =
    semantic?.ok === true && semantic.value.kind === "write";
  const isScriptExec =
    semantic?.ok === true && semantic.value.kind === "script-exec";
  // All useHighlight calls must be unconditional (hooks rules).
  const tokens = useHighlight(displayCommand ?? "", "bash");
  const { command, cmd, ...remaining } = input;
  if ("command" in input && (!displayCommand || command !== displayCommand))
    remaining.command = command;
  if ("cmd" in input && (!displayCommand || cmd !== displayCommand))
    remaining.cmd = cmd;

  // Heredoc write: render header/content/footer
  if (isHeredocWrite) {
    if (displayCommand && parsedSourceTree) {
      return formatGenericInput(
        remaining,
        <div class="semantic-shell-command" data-testid="semantic-shell-write">
          {renderSourceTreeCommand(parsedSourceTree)}
        </div>,
      );
    }
  }

  // Heredoc script-exec: render header/script-content/footer
  if (
    isScriptExec &&
    (semantic as { ok: true; value: ShellScriptExecSemantic }).value
      .scriptSource.type === "heredoc"
  ) {
    if (displayCommand && parsedSourceTree) {
      return formatGenericInput(
        remaining,
        <div class="semantic-shell-command" data-testid="semantic-shell-script">
          {renderSourceTreeCommand(parsedSourceTree)}
        </div>,
      );
    }
  }

  if (displayCommand && parsedSourceTree) {
    return formatGenericInput(
      remaining,
      renderSourceTreeCommand(parsedSourceTree),
    );
  }

  return formatGenericInput(
    remaining,
    displayCommand ? (
      <CodePre class="write-content" copyText={displayCommand}>
        {renderHighlightedSource(displayCommand, tokens)}
      </CodePre>
    ) : undefined,
  );
}

function hasWrapperSourceTree(root: SourceNode): boolean {
  if (root.language !== "bash") return false;
  return root.segments.some(
    (segment) =>
      segment.kind === "embed" && isShellCommandWrapperEmbed(segment),
  );
}

function renderSourceTreeCommand(root: SourceNode): h.JSX.Element {
  const sourceTreeView = <SourceNodeView root={root} copyText={root.text} />;
  return hasWrapperSourceTree(root) ? (
    <div data-testid="semantic-shell-wrapper-input">{sourceTreeView}</div>
  ) : (
    sourceTreeView
  );
}

function ReadResult({
  content,
  filePath,
}: {
  content: string;
  filePath: string;
}) {
  const format = detectRenderableFormat(filePath);
  const lang = langFromPath(filePath);

  // Claude Read uses arrow or tab gutters; Copilot view uses dotted numbers.
  const parsed = Array.from(
    splitOutputRows(content),
    ({ text, terminator }) => {
      const prefix =
        text.match(/^(?:[^\S\r\n]*\d+[\u2192\t]|\d+\.[^\S\r\n])/)?.[0] ?? "";
      return { prefix, code: text.slice(prefix.length), terminator };
    },
  );

  const codeOnly = parsed
    .map(({ code, terminator }) => code + terminator)
    .join("");
  const tokens = useHighlightRows(
    parsed.map(({ code }) => code),
    lang,
  );

  const sourceView = (
    <CodePre class="tool-result" copyText={codeOnly}>
      {parsed.map(({ prefix, code, terminator }, i) => (
        <Fragment key={i}>
          {prefix && <span class="line-number">{prefix}</span>}
          {renderHighlightedRow(tokens, i, code)}
          {terminator}
        </Fragment>
      ))}
    </CodePre>
  );

  const renderedMdHtml = useMemo(
    () =>
      format === "markdown"
        ? sanitizeHtml(marked.parse(codeOnly, { async: false }))
        : null,
    [codeOnly, format],
  );

  if (format === "markdown") {
    return (
      <SourceRenderedToggle
        defaultSource={false}
        sourceView={sourceView}
        renderedView={
          <div
            class="markdown"
            dangerouslySetInnerHTML={{ __html: renderedMdHtml! }}
          />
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

interface TodoItem {
  content: string;
  status: string;
  activeForm?: string;
}

type TaskStatus = "pending" | "in_progress" | "completed";

const TASK_STATUS_GLYPH: Record<TaskStatus, string> = {
  completed: "\u2713",
  in_progress: "\u25B6",
  pending: "\u25CB",
};

function renderTaskStatusGlyph(status: string): h.JSX.Element {
  const known = (
    status in TASK_STATUS_GLYPH ? status : "pending"
  ) as TaskStatus;
  return (
    <span class={`todo-status todo-${known}`}>{TASK_STATUS_GLYPH[known]}</span>
  );
}

function formatTodoWriteInput(input: Record<string, unknown>): h.JSX.Element {
  const { todos, ...remaining } = input;
  return formatGenericInput(
    remaining,
    <div class="todo-list">
      {(todos as TodoItem[]).map(({ status, content, ...fields }, i) => (
        <Fragment key={i}>
          <div class={`todo-item todo-${status}`}>
            {renderTaskStatusGlyph(status)}
            <span class="todo-content">{content}</span>
          </div>
          {Object.keys(fields).length > 0 && formatGenericInput(fields)}
        </Fragment>
      ))}
    </div>,
  );
}

function formatTaskCreateInput(
  input: Record<string, unknown>,
  result: ToolResult | undefined,
): h.JSX.Element {
  const subject = typeof input.subject === "string" ? input.subject : null;
  const description =
    typeof input.description === "string" ? input.description : null;
  const activeForm =
    typeof input.activeForm === "string" ? input.activeForm : null;
  const taskResult =
    result && !result.isError && result.toolResult != null
      ? (result.toolResult as Record<string, unknown>)
      : null;
  const taskObj =
    taskResult?.task != null && typeof taskResult.task === "object"
      ? (taskResult.task as Record<string, unknown>)
      : null;
  const taskId =
    taskObj != null &&
    (typeof taskObj.id === "string" || typeof taskObj.id === "number")
      ? String(taskObj.id)
      : null;

  const { subject: _s, description: _d, activeForm: _a, ...remaining } = input;

  return (
    <div class="tool-input-formatted">
      <div class="tool-input-field">
        {taskId != null && <span class="tool-subtitle-tag">#{taskId}</span>}{" "}
        {subject && <span class="field-value">{subject}</span>}
      </div>
      {activeForm && (
        <div class="tool-input-field">
          <span class="field-label">\u2192</span>{" "}
          <span class="field-value">{activeForm}</span>
        </div>
      )}
      {description && <Markdown text={description} />}
      {Object.keys(remaining).length > 0 && formatGenericInput(remaining)}
    </div>
  );
}

function formatTaskUpdateInput(input: Record<string, unknown>): h.JSX.Element {
  const taskId =
    typeof input.taskId === "string" || typeof input.taskId === "number"
      ? String(input.taskId)
      : null;
  const status = typeof input.status === "string" ? input.status : null;
  const isDeleted = status === "deleted";
  const { taskId: _tid, status: _st, ...remaining } = input;

  return (
    <div class="tool-input-formatted">
      <div class="tool-input-field">
        {taskId != null && <span class="tool-subtitle-tag">#{taskId}</span>}{" "}
        {isDeleted ? (
          <span class="field-value">(deleted)</span>
        ) : status != null ? (
          renderTaskStatusGlyph(status)
        ) : null}
      </div>
      {Object.keys(remaining).length > 0 && formatGenericInput(remaining)}
    </div>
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
              {renderTaskStatusGlyph(status)}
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
        {renderTaskStatusGlyph(status)}
        <span class="todo-content">
          {id != null && <span class="tool-subtitle-tag">#{id}</span>} {subject}
        </span>
      </div>
      {description && <Markdown text={description} />}
      {Object.keys(remaining).length > 0 && formatGenericInput(remaining)}
    </div>
  );
}

function TaskSpecsInput({
  input,
  spawnedTids,
}: {
  input: Record<string, unknown>;
  spawnedTids?: ReadonlyMap<number, number>;
}) {
  const { taskTypes } = useTaskLinks();
  const { tasks, ...remaining } = input;
  return formatGenericInput(
    remaining,
    (tasks as Array<Record<string, unknown>>).map((task, i) => {
      const {
        task_type,
        description: rawDescription,
        prompt: rawPrompt,
        ...fields
      } = task;
      const taskType = typeof task_type === "string" ? task_type : null;
      const description =
        typeof rawDescription === "string" ? rawDescription : null;
      const prompt = typeof rawPrompt === "string" ? rawPrompt : null;
      const childTid = spawnedTids?.get(i);
      return (
        <div key={i} class="cydo-task-spec">
          {childTid != null ? (
            <TaskLink
              layout="row"
              tid={childTid}
              title={description ?? undefined}
              taskType={taskType ?? undefined}
              testId="cydo-task-spec-open"
            />
          ) : (
            <div class="task-link task-link-row task-link-pending">
              <TaskIdentity
                taskType={taskType ?? undefined}
                taskTypes={taskTypes}
                title={description ?? ""}
                chevron={false}
              />
            </div>
          )}
          {prompt && <Markdown text={prompt} />}
          {Object.keys(fields).length > 0 && formatGenericInput(fields)}
        </div>
      );
    }),
  );
}

interface AskQuestion {
  question: string;
  header: string;
  options: Array<{ label: string; description: string }>;
  multiSelect?: boolean;
}

function getAskAnswers(
  input: Record<string, unknown>,
  result?: ToolResult,
): Record<string, string> | null {
  // Built-in AskUserQuestion: answers in toolResult
  const tur = result?.toolResult as Record<string, unknown> | undefined;
  if (tur?.answers && typeof tur.answers === "object") {
    return tur.answers as Record<string, string>;
  }
  // MCP AskUserQuestion: parse from result text
  // Format: User has answered your questions: "Q"="A". "Q2"="A2".
  if (result) {
    const text = extractResultText(result.content);
    if (text == null) return null;
    const prefix = "User has answered your questions: ";
    if (text.startsWith(prefix)) {
      const answers: Record<string, string> = {};
      const body = text.slice(prefix.length);

      const questions = Array.isArray(input.questions) ? input.questions : null;
      if (questions) {
        for (const q of questions) {
          const question =
            q &&
            typeof q === "object" &&
            typeof (q as AskQuestion).question === "string"
              ? (q as AskQuestion).question
              : null;
          if (question == null) continue;
          const marker = `"${question}"="`;
          const start = body.indexOf(marker);
          if (start < 0) continue;
          const valueStart = start + marker.length;
          for (let i = valueStart; i < body.length; i++) {
            if (body[i] !== '"') continue;
            const next = body[i + 1];
            if (next === "." || next === undefined) {
              answers[question] = body.slice(valueStart, i);
              break;
            }
          }
        }
        if (Object.keys(answers).length > 0) return answers;
      }

      let cursor = 0;
      while (cursor < body.length) {
        const start = body.indexOf('"', cursor);
        if (start < 0) break;
        const keyValueSep = body.indexOf('"="', start + 1);
        if (keyValueSep < 0) break;

        const key = body.slice(start + 1, keyValueSep);
        const valueStart = keyValueSep + 3;
        let valueEnd = -1;
        for (let i = valueStart; i < body.length; i++) {
          if (body[i] !== '"') continue;
          const next = body[i + 1];
          if (next === "." || next === undefined) {
            valueEnd = i;
            break;
          }
        }
        if (valueEnd < 0) break;

        const value = body.slice(valueStart, valueEnd);
        answers[key] = value;

        cursor = valueEnd + 1;
        if (body[cursor] === ".") cursor++;
        if (body[cursor] === " ") cursor++;
      }
      if (Object.keys(answers).length > 0) return answers;
    }
  }
  return null;
}

function AskUserQuestionInput({
  input,
  result,
}: {
  input: Record<string, unknown>;
  result?: ToolResult;
}) {
  const { questions, ...remaining } = input;
  const answers = getAskAnswers(input, result);

  return formatGenericInput(
    remaining,
    (questions as AskQuestion[]).map(
      ({ question, header, options, multiSelect, ...fields }, qi) => {
        const answer = answers?.[question];
        return (
          <div key={qi} class="ask-question">
            <div class="ask-question-header">{header}</div>
            <div class="ask-question-text">{question}</div>
            <div class="ask-options">
              {options.map(({ label, description, ...optionFields }, oi) => {
                const isSelected =
                  answer != null &&
                  ((multiSelect ?? false)
                    ? answer.split(", ").some((a) => a === label)
                    : answer === label);
                return (
                  <div
                    key={oi}
                    class={`ask-option${
                      isSelected ? " ask-option-selected" : ""
                    }`}
                  >
                    <div class="ask-option-label">{label}</div>
                    <Markdown text={description} class="ask-option-desc" />
                    {Object.keys(optionFields).length > 0 &&
                      formatGenericInput(optionFields)}
                  </div>
                );
              })}
            </div>
            {answer != null && (
              <div class="ask-answer">
                <span class="ask-answer-label">Answer:</span> {answer}
              </div>
            )}
            {multiSelect && (
              <div class="ask-multi-hint">Multiple selections allowed</div>
            )}
            {multiSelect === false && formatGenericInput({ multiSelect })}
            {Object.keys(fields).length > 0 && formatGenericInput(fields)}
          </div>
        );
      },
    ),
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

function WebSearchResult({
  content,
  toolResult,
}: {
  content: string | null;
  toolResult?: Record<string, unknown> | null;
}) {
  // Try Claude text format first
  const iterations = content ? parseWebSearchResult(content) : null;
  if (iterations) {
    return (
      <div class="tool-result-blocks">
        {iterations.map((iter, i) => (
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
      ? (toolResult.queries as string[])
      : typeof toolResult.query === "string"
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
  return (
    <CodePre class="tool-result" copyText={content ?? ""}>
      {content ?? ""}
    </CodePre>
  );
}

export function parseCydoTaskResultPayload(payload: unknown): unknown[] | null {
  const parsedObj =
    !Array.isArray(payload) && typeof payload === "object" && payload !== null
      ? (payload as Record<string, unknown>)
      : null;
  if (parsedObj?.structuredContent !== undefined) {
    const structuredItems = parseCydoTaskResultPayload(
      parsedObj.structuredContent,
    );
    if (structuredItems) return structuredItems;
  }
  const arr: unknown[] | null = Array.isArray(payload)
    ? payload
    : Array.isArray(parsedObj?.tasks)
      ? parsedObj.tasks
      : parsedObj != null &&
          [
            "status",
            "tid",
            "qid",
            "title",
            "message",
            "summary",
            "error",
            "note",
            "output_file",
            "worktree",
            "commits",
          ].some((key) => key in parsedObj)
        ? [parsedObj]
        : null;
  return arr && arr.length > 0 ? arr : null;
}

export function parseCydoTaskResult(content: string): unknown[] | null {
  try {
    return parseCydoTaskResultPayload(JSON.parse(content) as unknown);
  } catch {
    return null;
  }
}

export function getCydoTaskResultItems(
  result: ToolResult | undefined,
): unknown[] | null {
  if (!result) return null;
  const structuredItems = parseCydoTaskResultPayload(result.toolResult);
  if (structuredItems) return structuredItems;
  const resultText = extractResultText(result.content);
  return resultText != null ? parseCydoTaskResult(resultText) : null;
}

export function formatCydoTaskResultItem(item: Record<string, unknown>): {
  fields: Record<string, unknown>;
  text: string | null;
} {
  const text =
    typeof item.error === "string"
      ? item.error
      : typeof item.message === "string"
        ? item.message
        : typeof item.summary === "string"
          ? item.summary
          : typeof item.result === "string"
            ? item.result
            : typeof item.note === "string"
              ? item.note
              : null;
  const {
    error: _error,
    message: _message,
    summary,
    result: _result,
    note: _note,
    ...rest
  } = item;
  return { fields: rest, text };
}

function formatGenericInput(
  input: Record<string, unknown>,
  children?: ComponentChildren,
): h.JSX.Element {
  const entries = Object.entries(input);
  return (
    <div class="tool-input-formatted">
      {entries.map(([k, v]) => {
        const str = typeof v === "string" ? v : JSON.stringify(v, null, 2);
        const isMultiline = str.includes("\n");
        return (
          <div key={k} class="tool-input-field">
            <span class="field-label">{k}:</span>
            {isMultiline ? (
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

// Map qualified tool key → set of known (ignored + consumed) toolResult field names.
const knownResultFields: Record<string, Set<string>> = {
  "claude/Bash": new Set([
    "stdout",
    "stderr",
    "interrupted",
    "returnCodeInterpretation",
    "isImage",
    "noOutputExpected",
    "backgroundTaskId",
    "backgroundedByUser",
    "assistantAutoBackgrounded",
    "persistedOutputPath",
    "persistedOutputSize",
    // Claude 2.1.26x reports a commit a Bash call produced; CyDo derives
    // commit state from the repository itself, so this is informational.
    "gitOperation",
    "bashEditDiff",
    // Claude 2.1.3xx: the timeout after which a foreground command was moved
    // to the background (alongside backgroundTaskId).
    "timedOutAfterMs",
  ]),
  "codex/commandExecution": new Set([
    "exitCode",
    "status",
    "durationMs",
    "command",
    "cwd",
    "processId",
    "commandActions",
  ]),
  "codex/local_shell_call": new Set([]),
  "codex/exec_command": new Set([]),
  "codex/wait": new Set([]),
  "claude/Read": new Set(["type", "file"]),
  "claude/Edit": new Set([
    "filePath",
    "oldString",
    "newString",
    "replaceAll",
    "originalFile",
    "structuredPatch",
    "userModified",
  ]),
  "claude/Write": new Set([
    "type",
    "filePath",
    "content",
    "originalFile",
    "structuredPatch",
  ]),
  "codex/fileChange": new Set([]),
  "claude/Glob": new Set(["filenames", "numFiles", "truncated", "durationMs"]),
  "claude/Grep": new Set([
    "mode",
    "filenames",
    "numFiles",
    "content",
    "numLines",
    "numMatches",
    "appliedLimit",
    "appliedOffset",
  ]),
  "claude/TodoWrite": new Set(["oldTodos", "newTodos"]),
  "claude/WebSearch": new Set(["query", "results", "durationSeconds"]),
  "codex/webSearch": new Set(["query", "queries"]),
  "claude/WebFetch": new Set([
    "url",
    "code",
    "codeText",
    "result",
    "bytes",
    "durationMs",
  ]),
  "claude/AskUserQuestion": new Set(["questions", "answers", "annotations"]),
  "cydo:AskUserQuestion": new Set(["questions", "answers"]),
  "claude/Task": new Set([
    "status",
    "prompt",
    "agentId",
    "content",
    "totalDurationMs",
    "totalTokens",
    "totalToolUseCount",
    "usage",
    "isAsync",
    "description",
    "outputFile",
    "canReadOutputFile",
    "teammate_id",
    "agent_id",
    "agent_type",
    "agentType",
    "toolStats",
    "resolvedModel",
    "model",
    "name",
    "color",
    "team_name",
    "plan_mode_required",
    "is_splitpane",
    "tmux_pane_id",
    "tmux_session_name",
    "tmux_window_name",
    // Claude 2.1.26x subagent accounting.
    "harnessNoteCount",
    "harnessTailCount",
    "harnessSectionHash",
    // Claude 2.1.3xx: names of the tools the subagent called, and whether
    // SendMessage can resume it. Informational for CyDo.
    "toolsUsed",
    "canContinueAgent",
  ]),
  "claude/Agent": new Set([
    "status",
    "prompt",
    "agentId",
    "content",
    "totalDurationMs",
    "totalTokens",
    "totalToolUseCount",
    "usage",
    "isAsync",
    "description",
    "outputFile",
    "canReadOutputFile",
    "teammate_id",
    "agent_id",
    "agent_type",
    "agentType",
    "toolStats",
    "resolvedModel",
    "model",
    "name",
    "color",
    "team_name",
    "plan_mode_required",
    "is_splitpane",
    "tmux_pane_id",
    "tmux_session_name",
    "tmux_window_name",
    // Claude 2.1.26x subagent accounting.
    "harnessNoteCount",
    "harnessTailCount",
    "harnessSectionHash",
    // Claude 2.1.3xx: names of the tools the subagent called, and whether
    // SendMessage can resume it. Informational for CyDo.
    "toolsUsed",
    "canContinueAgent",
  ]),
  "claude/TaskCreate": new Set(["task"]),
  "claude/TaskGet": new Set(["task"]),
  "claude/TaskList": new Set(["tasks"]),
  "claude/TaskOutput": new Set(["retrieval_status", "task"]),
  "claude/TaskStop": new Set(["message", "task_id", "task_type", "command"]),
  "claude/TaskUpdate": new Set([
    "success",
    "taskId",
    "updatedFields",
    "statusChange",
    "error",
  ]),
  "claude/TeamCreate": new Set([
    "team_name",
    "team_file_path",
    "lead_agent_id",
  ]),
  "claude/TeamDelete": new Set(["success", "message", "team_name"]),
  "claude/SendMessage": new Set([
    "success",
    "message",
    "request_id",
    "target",
    "routing",
  ]),
  "claude/Skill": new Set(["success", "commandName", "allowedTools"]),
  "claude/EnterPlanMode": new Set(["message"]),
  "claude/ExitPlanMode": new Set([
    "plan",
    "filePath",
    "isAgent",
    "hasTaskTool",
  ]),
  "claude/NotebookEdit": new Set([]),
  "cydo:Task": new Set([
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:Ask": new Set([
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:Request": new Set([
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:Answer": new Set([
    "tasks",
    "content",
    "structuredContent",
    "status",
    "tid",
    "qid",
    "summary",
    "error",
    "title",
    "message",
    "note",
    "output_file",
    "worktree",
    "commits",
  ]),
  "cydo:SwitchMode": new Set(["message"]),
  "cydo:Handoff": new Set(["message"]),
};

function formatToolUseResult(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  toolResult: Record<string, unknown> | unknown[],
): h.JSX.Element | null {
  if (Array.isArray(toolResult)) {
    if (toolResult.length === 0) return null;
    // Skip structured content blocks — already rendered by renderResultContent
    if (
      toolResult.every(
        (b) => typeof b === "object" && b !== null && "type" in b,
      )
    )
      return null;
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

  const known = knownResultFields[qualifiedToolKey(name, toolServer, driver)];
  const unknown: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(toolResult)) {
    if (!known?.has(k)) unknown[k] = v;
  }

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

export function getHeaderSubtitle(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  input: Record<string, unknown>,
  result?: ToolResult,
): h.JSX.Element | null {
  if (
    toolIs(name, driver, toolServer, "cydo:Request") &&
    typeof input.to === "string"
  ) {
    return <span class="tool-subtitle">{input.to}</span>;
  }
  const viewPaths = getToolCallFilePaths(name, driver, toolServer, input);
  const filePath = typeof input.file_path === "string" ? input.file_path : null;

  if (toolIs(name, driver, toolServer, "claude/Edit") && filePath) {
    return (
      <Fragment>
        <PathDisplay path={filePath} />
        {input.replace_all && <span class="tool-subtitle-tag">all</span>}
      </Fragment>
    );
  }
  if (isFileWriteTool(name, driver, toolServer) && filePath) {
    return <PathDisplay path={filePath} />;
  }
  if (toolIs(name, driver, toolServer, "codex/fileChange")) {
    const singleFileSubtitle = getSingleFileChangeHeaderSubtitle(input);
    if (singleFileSubtitle) return singleFileSubtitle;
    if (viewPaths.length > 1) {
      return <span class="tool-subtitle">{viewPaths.length} files</span>;
    }
  }
  if (toolIs(name, driver, toolServer, "codex/apply_patch")) {
    if (viewPaths.length === 1) {
      return <PathDisplay path={viewPaths[0]!} />;
    }
    if (viewPaths.length > 1) {
      return <span class="tool-subtitle">{viewPaths.length} files</span>;
    }
  }
  if (
    toolIs(name, driver, toolServer, "codex/wait") &&
    typeof input.cell_id === "string"
  ) {
    return <span class="tool-subtitle-tag">cell {input.cell_id}</span>;
  }
  if (toolIs(name, driver, toolServer, "claude/Read") && filePath) {
    const offset = typeof input.offset === "number" ? input.offset : null;
    const limit = typeof input.limit === "number" ? input.limit : null;
    const range =
      offset != null && limit != null
        ? `(${offset}\u2013${offset + limit - 1})`
        : offset != null
          ? `(${offset}\u2013)`
          : limit != null
            ? `(1\u2013${limit})`
            : null;
    return (
      <Fragment>
        <PathDisplay path={filePath} />
        {range && <span class="tool-subtitle">{range}</span>}
      </Fragment>
    );
  }
  if (
    toolIs(name, driver, toolServer, "copilot/view") &&
    typeof input.path === "string"
  ) {
    const vr = Array.isArray(input.view_range) ? input.view_range : null;
    const range =
      vr && vr.length === 2
        ? `(${vr[0]}\u2013${vr[1]})`
        : vr && vr.length === 1
          ? `(${vr[0]}\u2013)`
          : null;
    return (
      <Fragment>
        <PathDisplay path={input.path} />
        {range && <span class="tool-subtitle">{range}</span>}
      </Fragment>
    );
  }
  if (
    isFileSearchTool(name, driver, toolServer) &&
    typeof input.pattern === "string"
  ) {
    const glob = typeof input.glob === "string" ? input.glob : null;
    const path = typeof input.path === "string" ? input.path : null;
    return (
      <Fragment>
        <code class="tool-subtitle-pattern">{input.pattern}</code>
        {glob && (
          <Fragment>
            {" in "}
            <code class="tool-subtitle-pattern">{glob}</code>
          </Fragment>
        )}
        {path && (
          <Fragment>
            {" in "}
            <PathDisplay path={path} />
          </Fragment>
        )}
      </Fragment>
    );
  }
  if (
    toolIs(
      name,
      driver,
      toolServer,
      "claude/AskUserQuestion",
      "cydo:AskUserQuestion",
    ) &&
    Array.isArray(input.questions)
  ) {
    const questions = input.questions as AskQuestion[];
    if (questions.length === 1) {
      return <span class="tool-subtitle">{questions[0]!.header}</span>;
    }
    return <span class="tool-subtitle">{questions.length} questions</span>;
  }
  if (
    toolIs(name, driver, toolServer, "claude/WebSearch", "codex/webSearch") &&
    typeof input.query === "string"
  ) {
    return <span class="tool-subtitle">{input.query}</span>;
  }
  if (
    toolIs(name, driver, toolServer, "claude/WebFetch") &&
    typeof input.url === "string"
  ) {
    return (
      <a
        class="tool-subtitle"
        href={input.url}
        target="_blank"
        rel="noopener noreferrer"
        onClick={(e) => {
          e.stopPropagation();
        }}
      >
        {input.url}
      </a>
    );
  }
  if (toolIs(name, driver, toolServer, "claude/Bash")) {
    const description =
      typeof input.description === "string" ? input.description : null;
    const timeout = typeof input.timeout === "number" ? input.timeout : null;
    const timeoutStr =
      timeout != null
        ? timeout >= 1000
          ? `${timeout / 1000}s`
          : `${timeout}ms`
        : null;
    const background = input.run_in_background === true;
    if (description || timeoutStr || background) {
      return (
        <Fragment>
          {description && <span class="tool-subtitle">{description}</span>}
          {background && <span class="tool-subtitle-tag">background</span>}
          {timeoutStr && <span class="tool-subtitle-tag">{timeoutStr}</span>}
        </Fragment>
      );
    }
  }
  if (toolIs(name, driver, toolServer, "cydo:UnsandboxedCommand")) {
    return (
      <Fragment>
        {typeof input.description === "string" && (
          <span class="tool-subtitle">{input.description}</span>
        )}
        {typeof input.cwd === "string" && <PathDisplay path={input.cwd} />}
        {typeof input.timeout === "number" && (
          <span class="tool-subtitle-tag">Timeout: {input.timeout} s</span>
        )}
      </Fragment>
    );
  }
  if (
    isShellTool(name, driver, toolServer) &&
    typeof input.description === "string"
  ) {
    return <span class="tool-subtitle">{input.description}</span>;
  }
  if (
    toolIs(name, driver, toolServer, "copilot/report_intent") &&
    typeof input.intent === "string"
  ) {
    return <span class="tool-subtitle">{input.intent}</span>;
  }
  if (
    toolIs(name, driver, toolServer, "claude/Task", "copilot/task") &&
    typeof input.description === "string"
  ) {
    const subdriver =
      typeof input.subagent_type === "string"
        ? input.subagent_type
        : typeof input.agent_type === "string"
          ? input.agent_type
          : null;
    return (
      <Fragment>
        {subdriver && <span class="tool-subtitle-tag">{subdriver}</span>}
        <span class="tool-subtitle">{input.description}</span>
      </Fragment>
    );
  }
  if (
    toolIs(name, driver, toolServer, "claude/Agent") &&
    typeof input.prompt === "string"
  ) {
    const agentType =
      typeof input.agent_type === "string"
        ? input.agent_type
        : typeof input.agentType === "string"
          ? input.agentType
          : null;
    return (
      <Fragment>
        {agentType && <span class="tool-subtitle-tag">{agentType}</span>}
        <span class="tool-subtitle">
          {input.prompt.length > 80
            ? input.prompt.slice(0, 80) + "…"
            : input.prompt}
        </span>
      </Fragment>
    );
  }
  // --- CyDo MCP tools ---
  if (
    toolIs(name, driver, toolServer, "cydo:SwitchMode") &&
    typeof input.continuation === "string"
  ) {
    return <span class="tool-subtitle">{input.continuation}</span>;
  }
  if (
    toolIs(name, driver, toolServer, "cydo:Handoff") &&
    typeof input.continuation === "string"
  ) {
    return <span class="tool-subtitle">{input.continuation}</span>;
  }
  if (toolIs(name, driver, toolServer, "cydo:Task")) {
    const tasks = input.tasks as
      | Array<{ task_type?: string; description?: string }>
      | undefined;
    if (Array.isArray(tasks)) {
      if (tasks.length === 1 && tasks[0]!.description) {
        return <span class="tool-subtitle">{tasks[0]!.description}</span>;
      }
      return <span class="tool-subtitle">{tasks.length} tasks</span>;
    }
  }
  // --- Claude Code built-in tools ---
  if (toolIs(name, driver, toolServer, "claude/SendMessage")) {
    const type = typeof input.type === "string" ? input.type : null;
    const recipient =
      typeof input.recipient === "string" ? input.recipient : null;
    if (type && recipient) {
      return (
        <span class="tool-subtitle">
          {type} → {recipient}
        </span>
      );
    }
    if (type) {
      return <span class="tool-subtitle">{type}</span>;
    }
  }
  if (toolIs(name, driver, toolServer, "claude/TaskCreate")) {
    const taskResult =
      result && !result.isError && result.toolResult != null
        ? (result.toolResult as Record<string, unknown>)
        : null;
    const taskObj =
      taskResult?.task != null && typeof taskResult.task === "object"
        ? (taskResult.task as Record<string, unknown>)
        : null;
    const taskId =
      taskObj != null &&
      (typeof taskObj.id === "string" || typeof taskObj.id === "number")
        ? String(taskObj.id)
        : null;
    const subject = typeof input.subject === "string" ? input.subject : null;
    if (subject || taskId != null) {
      return (
        <Fragment>
          {taskId != null && <span class="tool-subtitle-tag">#{taskId}</span>}
          {subject && <span class="tool-subtitle">{subject}</span>}
        </Fragment>
      );
    }
  }
  if (toolIs(name, driver, toolServer, "claude/TaskGet")) {
    const taskId =
      typeof input.taskId === "string" || typeof input.taskId === "number"
        ? String(input.taskId)
        : null;
    if (taskId != null) {
      return <span class="tool-subtitle">#{taskId}</span>;
    }
  }
  if (toolIs(name, driver, toolServer, "claude/TaskList")) {
    const taskResult =
      result && !result.isError && result.toolResult != null
        ? (result.toolResult as Record<string, unknown>)
        : null;
    const tasks = taskResult?.tasks;
    const count = Array.isArray(tasks) ? tasks.length : null;
    if (count != null) {
      return <span class="tool-subtitle">{count} tasks</span>;
    }
  }
  if (toolIs(name, driver, toolServer, "claude/TaskUpdate")) {
    const rawId = input.task_id ?? input.taskId;
    const idStr =
      typeof rawId === "string" || typeof rawId === "number"
        ? String(rawId)
        : null;
    const status = typeof input.status === "string" ? input.status : null;
    if (idStr !== null && status) {
      return (
        <span class="tool-subtitle">
          #{idStr} → {status}
        </span>
      );
    }
  }
  if (toolIs(name, driver, toolServer, "claude/TaskOutput")) {
    const taskId = typeof input.task_id === "string" ? input.task_id : null;
    if (taskId) {
      const timeout = typeof input.timeout === "number" ? input.timeout : null;
      const timeoutStr =
        timeout != null
          ? timeout >= 1000
            ? `${timeout / 1000}s`
            : `${timeout}ms`
          : null;
      return (
        <Fragment>
          <span class="tool-subtitle">{taskId}</span>
          {input.block === false && (
            <span class="tool-subtitle-tag">non-blocking</span>
          )}
          {timeoutStr && <span class="tool-subtitle-tag">{timeoutStr}</span>}
        </Fragment>
      );
    }
  }
  if (toolIs(name, driver, toolServer, "claude/TaskStop")) {
    const taskId =
      typeof input.task_id === "string" && input.task_id
        ? input.task_id
        : typeof input.shell_id === "string"
          ? input.shell_id
          : null;
    if (taskId) {
      return <span class="tool-subtitle">{taskId}</span>;
    }
  }
  if (
    toolIs(name, driver, toolServer, "claude/Skill") &&
    typeof input.skill === "string"
  ) {
    return <span class="tool-subtitle">{input.skill}</span>;
  }
  if (
    toolIs(name, driver, toolServer, "claude/TeamCreate") &&
    typeof input.team_name === "string"
  ) {
    return <span class="tool-subtitle">{input.team_name}</span>;
  }
  if (toolIs(name, driver, toolServer, "claude/EnterWorktree")) {
    const wName = typeof input.name === "string" ? input.name : null;
    if (wName) {
      return <span class="tool-subtitle">{wName}</span>;
    }
  }
  return null;
}

export function formatInput(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  input: Record<string, unknown>,
  result?: ToolResult,
  spawnedTids?: ReadonlyMap<number, number>,
): h.JSX.Element {
  if (
    toolIs(name, driver, toolServer, "codex/fileChange") &&
    Array.isArray(input.changes)
  ) {
    return <FileChangeInput input={input} />;
  }
  if (toolIs(name, driver, toolServer, "codex/apply_patch")) {
    return <ApplyPatchInput input={input} />;
  }
  if (
    toolIs(name, driver, toolServer, "codex/exec") &&
    typeof input.input === "string"
  ) {
    return <ExecInput input={input} />;
  }
  if (toolIs(name, driver, toolServer, "codex/wait")) {
    return <WaitInput input={input} />;
  }
  if (
    toolIs(name, driver, toolServer, "claude/Edit") &&
    "old_string" in input &&
    "new_string" in input
  ) {
    return <EditInput input={input} result={result} />;
  }
  if (
    isFileWriteTool(name, driver, toolServer) &&
    "file_path" in input &&
    "content" in input
  ) {
    return <WriteInput input={input} />;
  }
  if (
    toolIs(name, driver, toolServer, "claude/TodoWrite") &&
    Array.isArray(input.todos)
  ) {
    return formatTodoWriteInput(input);
  }
  if (
    toolIs(
      name,
      driver,
      toolServer,
      "claude/AskUserQuestion",
      "cydo:AskUserQuestion",
    ) &&
    Array.isArray(input.questions)
  ) {
    return <AskUserQuestionInput input={input} result={result} />;
  }
  if (
    toolIs(name, driver, toolServer, "claude/ExitPlanMode") &&
    typeof input.plan === "string"
  ) {
    const { plan, ...remaining } = input;
    return formatGenericInput(remaining, <Markdown text={plan} />);
  }
  if (
    toolIs(name, driver, toolServer, "claude/Task", "copilot/task") &&
    typeof input.prompt === "string"
  ) {
    const { prompt, description, subagent_type, agent_type, ...remaining } =
      input;
    if (typeof description !== "string") {
      if ("description" in input) remaining.description = description;
      if ("subagent_type" in input) remaining.subagent_type = subagent_type;
      if ("agent_type" in input) remaining.agent_type = agent_type;
    } else if (typeof subagent_type === "string") {
      if ("agent_type" in input) remaining.agent_type = agent_type;
    } else if ("subagent_type" in input) {
      remaining.subagent_type = subagent_type;
    }
    return formatGenericInput(remaining, <Markdown text={prompt} />);
  }
  if (
    toolIs(name, driver, toolServer, "claude/Agent") &&
    typeof input.prompt === "string"
  ) {
    const { prompt, agent_type, agentType, ...remaining } = input;
    if (typeof agent_type === "string" && "agentType" in input)
      remaining.agentType = agentType;
    if (typeof agent_type !== "string" && "agent_type" in input)
      remaining.agent_type = agent_type;
    return formatGenericInput(remaining, <Markdown text={prompt} />);
  }
  if (
    toolIs(name, driver, toolServer, "claude/WebSearch", "codex/webSearch") &&
    typeof input.query === "string"
  ) {
    const { query, ...remaining } = input;
    return formatGenericInput(remaining);
  }
  if (
    toolIs(name, driver, toolServer, "claude/WebFetch") &&
    typeof input.url === "string"
  ) {
    const { url, prompt, ...remaining } = input;
    if ("prompt" in input && typeof prompt !== "string")
      remaining.prompt = prompt;
    return formatGenericInput(
      remaining,
      typeof prompt === "string" ? <Markdown text={prompt} /> : undefined,
    );
  }
  if (
    isShellTool(name, driver, toolServer) &&
    (typeof input.command === "string" || typeof input.cmd === "string")
  ) {
    const { description, timeout, run_in_background, cwd, ...remaining } =
      input;
    const bash = toolIs(name, driver, toolServer, "claude/Bash");
    const unsandboxed = toolIs(
      name,
      driver,
      toolServer,
      "cydo:UnsandboxedCommand",
    );
    if ("description" in input && typeof description !== "string")
      remaining.description = description;
    if (
      "timeout" in input &&
      !((bash || unsandboxed) && typeof timeout === "number")
    )
      remaining.timeout = timeout;
    if ("run_in_background" in input && !(bash && run_in_background === true))
      remaining.run_in_background = run_in_background;
    if ("cwd" in input && !(unsandboxed && typeof cwd === "string"))
      remaining.cwd = cwd;
    return <ShellCommandInput input={remaining} result={result} />;
  }
  if (
    toolIs(name, driver, toolServer, "claude/Read") &&
    typeof input.file_path === "string"
  ) {
    const { file_path, offset, limit, ...remaining } = input;
    if ("offset" in input && typeof offset !== "number")
      remaining.offset = offset;
    if ("limit" in input && typeof limit !== "number") remaining.limit = limit;
    return formatGenericInput(remaining);
  }
  if (
    toolIs(name, driver, toolServer, "copilot/view") &&
    typeof input.path === "string"
  ) {
    const { path, view_range, ...remaining } = input;
    if (
      "view_range" in input &&
      !(
        Array.isArray(view_range) &&
        (view_range.length === 1 || view_range.length === 2)
      )
    )
      remaining.view_range = view_range;
    return formatGenericInput(remaining);
  }
  if (
    isFileSearchTool(name, driver, toolServer) &&
    typeof input.pattern === "string"
  ) {
    const { pattern, glob, path, ...remaining } = input;
    if ("glob" in input && typeof glob !== "string") remaining.glob = glob;
    if ("path" in input && typeof path !== "string") remaining.path = path;
    return formatGenericInput(remaining);
  }
  // --- CyDo MCP tools ---
  if (
    toolIs(name, driver, toolServer, "cydo:CreateTask") &&
    typeof input.prompt === "string"
  ) {
    const { prompt, ...remaining } = input;
    return formatGenericInput(remaining, <Markdown text={prompt} />);
  }
  if (
    toolIs(
      name,
      driver,
      toolServer,
      "cydo:Ask",
      "cydo:Answer",
      "cydo:Request",
    ) &&
    typeof input.message === "string"
  ) {
    const { message, ...remaining } = input;
    return formatGenericInput(remaining, <Markdown text={message} />);
  }
  if (
    toolIs(name, driver, toolServer, "cydo:Task") &&
    Array.isArray(input.tasks)
  ) {
    return <TaskSpecsInput input={input} spawnedTids={spawnedTids} />;
  }
  if (toolIs(name, driver, toolServer, "cydo:Handoff")) {
    const { continuation, prompt: handoffPrompt, ...remaining } = input;
    if ("continuation" in input && typeof continuation !== "string")
      remaining.continuation = continuation;
    if ("prompt" in input && typeof handoffPrompt !== "string")
      remaining.prompt = handoffPrompt;
    return formatGenericInput(
      remaining,
      typeof handoffPrompt === "string" ? (
        <Markdown text={handoffPrompt} />
      ) : undefined,
    );
  }
  // --- Claude Code built-in tools ---
  if (toolIs(name, driver, toolServer, "claude/SendMessage")) {
    const { type, recipient, content, ...remaining } = input;
    if (!(typeof type === "string" && type) && "type" in input)
      remaining.type = type;
    if (
      !(typeof type === "string" && type && typeof recipient === "string") &&
      "recipient" in input
    )
      remaining.recipient = recipient;
    if (typeof content !== "string" && "content" in input)
      remaining.content = content;
    return formatGenericInput(
      remaining,
      typeof content === "string" ? <Markdown text={content} /> : undefined,
    );
  }
  if (toolIs(name, driver, toolServer, "claude/Skill")) {
    const { skill, args: skillArgs, ...remaining } = input;
    if ("skill" in input && typeof skill !== "string") remaining.skill = skill;
    if ("args" in input && typeof skillArgs !== "string")
      remaining.args = skillArgs;
    return formatGenericInput(
      remaining,
      typeof skillArgs === "string" ? (
        <pre class="write-content">{skillArgs}</pre>
      ) : undefined,
    );
  }
  if (
    toolIs(name, driver, toolServer, "claude/TaskCreate") &&
    typeof input.subject === "string"
  ) {
    return formatTaskCreateInput(input, result);
  }
  if (toolIs(name, driver, toolServer, "claude/TaskUpdate")) {
    return formatTaskUpdateInput(input);
  }
  if (toolIs(name, driver, toolServer, "claude/TaskOutput")) {
    const { task_id, block, timeout, ...remaining } = input;
    if (typeof task_id !== "string" || !task_id)
      return formatGenericInput(input);
    if (block !== false && "block" in input) remaining.block = block;
    if (typeof timeout !== "number" && "timeout" in input)
      remaining.timeout = timeout;
    return formatGenericInput(remaining);
  }
  if (toolIs(name, driver, toolServer, "claude/TaskStop")) {
    if (typeof input.task_id === "string" && input.task_id) {
      const { task_id, ...remaining } = input;
      return formatGenericInput(remaining);
    }
    if (typeof input.shell_id === "string" && input.shell_id) {
      const { shell_id, ...remaining } = input;
      return formatGenericInput(remaining);
    }
  }
  return formatGenericInput(input);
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

function extractShellOutput(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  result: ToolResult | undefined,
): string | null {
  if (!result) return null;
  if (toolIs(name, driver, toolServer, "claude/Bash")) {
    const tr = result.toolResult as Record<string, unknown> | undefined;
    return typeof tr?.stdout === "string" ? tr.stdout : null;
  }
  if (
    toolIs(
      name,
      driver,
      toolServer,
      "codex/commandExecution",
      "codex/local_shell_call",
    )
  ) {
    const tr = result.toolResult as Record<string, unknown> | undefined;
    const fromToolResult =
      (typeof tr?.stdout === "string" && tr.stdout) ||
      (typeof tr?.aggregatedOutput === "string" && tr.aggregatedOutput) ||
      (typeof tr?.aggregated_output === "string" && tr.aggregated_output) ||
      (typeof tr?.formattedOutput === "string" && tr.formattedOutput) ||
      (typeof tr?.formatted_output === "string" && tr.formatted_output) ||
      null;
    if (fromToolResult != null) return fromToolResult;
  }
  if (toolIs(name, driver, toolServer, "codex/exec_command")) {
    const text = extractResultText(result.content);
    return text != null ? parseExecCommandOutput(text) : null;
  }
  return extractResultText(result.content);
}

function ExecCommandResult({ content }: { content: string }) {
  const output = parseExecCommandOutput(content);
  return <ResultPre content={output} />;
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
  const tokens = useHighlight(content, highlightLang);

  if (!format) {
    return (
      <ResultPre content={content} isError={isError}>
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
        <ResultPre content={content} isError={isError}>
          {renderHighlightedSource(content, tokens)}
        </ResultPre>
      }
      renderedView={<SvgPreview content={content} />}
    />
  );
}

function renderResultContent(
  content: ToolResultContent | null | undefined,
  isError?: boolean,
): h.JSX.Element {
  if (content == null) {
    return <pre class={`tool-result ${isError ? "error" : ""}`}>{""}</pre>;
  }
  if (!Array.isArray(content)) {
    // Unexpected shape (string or object) — render defensively
    const json =
      typeof content === "string" ? content : JSON.stringify(content, null, 2);
    return <ResultPre content={json} isError={isError} />;
  }
  // Standard path: extract text from content blocks, render as monospace
  const text = content
    .filter((block) => block.type === "text" && block.text)
    .map((block) => block.text!)
    .join("\n");

  return <SmartResultPre content={text} isError={isError} />;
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
function formatCommandExecutionResult(
  toolResult: Record<string, unknown>,
): h.JSX.Element | null {
  const fields: Record<string, unknown> = {};
  if (typeof toolResult.exitCode === "number" && toolResult.exitCode !== 0)
    fields.exit_code = toolResult.exitCode;
  if (typeof toolResult.durationMs === "number")
    fields.duration_ms = `${toolResult.durationMs}ms`;
  if (Object.keys(fields).length === 0) return null;
  return formatGenericInput(fields);
}

/**
 * Render Bash result supplemental fields: stderr (when non-empty), interrupted (when true),
 * and returnCodeInterpretation (when present).
 */
function formatBashResult(
  toolResult: Record<string, unknown>,
  onViewFile?: (filePath: string) => void,
): h.JSX.Element | null {
  const fields: Record<string, unknown> = {};
  if (typeof toolResult.stderr === "string" && toolResult.stderr.length > 0)
    fields.stderr = toolResult.stderr;
  if (toolResult.interrupted === true) fields.interrupted = true;
  if (
    typeof toolResult.returnCodeInterpretation === "string" &&
    toolResult.returnCodeInterpretation.length > 0
  )
    fields.returnCodeInterpretation = toolResult.returnCodeInterpretation;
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
      <div class="tool-input-field">
        {hasOmittedFiles && (
          <span>{bashEditDiff.moreFiles} more changed files not shown</span>
        )}
        {hasIncompleteDiff && <span> diff may be incomplete</span>}
        {omittedPaths.map((path) => (
          <PathDisplay key={path} path={path} />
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

const defaultExpandedTools = new Set([
  "claude/Edit",
  "claude/Write",
  "codex/fileChange",
  "codex/apply_patch",
  "codex/exec",
  "claude/Bash",
  "codex/commandExecution",
  "codex/local_shell_call",
  "codex/exec_command",
  "claude/ExitPlanMode",
  "claude/TodoWrite",
  "claude/AskUserQuestion",
  "claude/WebFetch",
  "claude/Task",
  "claude/Agent",
  "cydo:Task",
  "copilot/task",
  "cydo:Ask",
  "cydo:Answer",
  "cydo:Request",
  "cydo:Handoff",
  "cydo:AskUserQuestion",
  "cydo:UnsandboxedCommand",
  "cydo:Bash", // CyDo MCP Bash tool (used by Copilot/Codex)
  "claude/SendMessage",
  "claude/TaskCreate",
  "claude/TaskUpdate",
  "claude/NotebookEdit",
  "copilot/bash",
]);
const defaultExpandedResults = new Set([
  "claude/Bash",
  "copilot/bash",
  "cydo:UnsandboxedCommand",
  "cydo:Bash", // Copilot calls CyDo's cydo-Bash MCP tool, which arrives as name="Bash", toolServer="cydo"
  "codex/commandExecution",
  "codex/local_shell_call",
  "codex/exec_command",
  "codex/exec",
  "codex/wait",
  "claude/Task",
  "claude/Agent",
  "cydo:Task",
  "copilot/task",
  "cydo:Ask",
  "cydo:Answer",
  "cydo:Request",
  "claude/WebSearch",
  "codex/webSearch",
  "claude/WebFetch",
  "claude/TaskOutput",
  "claude/TaskGet",
  "claude/TaskList",
  "CronList",
]);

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

function defaultResultExpanded(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  result?: ToolResult,
): boolean {
  if (result?.isError) return true;
  if (
    toolIs(name, driver, toolServer, "codex/commandExecution") &&
    hasReadOnlyCommandActions(result)
  )
    return false;
  return defaultExpandedResults.has(qualifiedToolKey(name, toolServer, driver));
}

const askToolNames = new Set([
  "claude/AskUserQuestion",
  "cydo:AskUserQuestion",
]);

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

export function callTargetTid(
  name: string,
  driver: string | undefined,
  toolServer: string | undefined,
  input: Record<string, unknown> | undefined,
  enrichment?: ItemEnrichment,
): number | undefined {
  switch (qualifiedToolKey(name, toolServer, driver)) {
    case "cydo:Ask":
      if (typeof input?.tid === "number" && input.tid !== -1) return input.tid;
      return enrichment?.targetTid;
    case "cydo:Answer":
    case "cydo:Request":
      return enrichment?.targetTid;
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
      {toolServer === "cydo" && (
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
      )}
      {toolServer !== undefined && toolServer !== "cydo" && (
        <span class="tool-server" title={`MCP server ${toolServer}`}>
          {toolServer}
        </span>
      )}
      <span class="tool-name">{name}</span>
    </>
  );
}

export const ToolCall = memo(
  function ToolCall({
    name,
    toolServer,
    driver,
    toolUseId,
    input,
    result,
    nativeTask,
    onBackground,
    permission,
    streaming,
    children,
    onViewFile,
    enrichment,
  }: Props) {
    const localFileAccess = useLocalFileAccess();
    // Collapse pending AskUserQuestion input — the interactive form shows the same content
    const qKey = qualifiedToolKey(name, toolServer, driver);
    const targetTid = callTargetTid(
      name,
      driver,
      toolServer,
      input,
      enrichment,
    );
    const isAsk = askToolNames.has(qKey);
    const [requested, setRequested] = useState(false);
    const [inputOpen, setInputOpen] = useState(
      isAsk ? !!result : defaultExpandedTools.has(qKey),
    );
    // Auto-expand when result arrives for ask tools
    useEffect(() => {
      if (isAsk && result) setInputOpen(true);
    }, [isAsk, !!result]);
    const [resultOpenOverride, setResultOpenOverride] = useState<
      boolean | null
    >(null);
    const userToggledInput = useRef(false);
    const isCreateTask = toolIs(name, driver, toolServer, "cydo:CreateTask");
    const createdTask =
      isCreateTask && result && !result.isError
        ? (parseCreatedTaskResult(result.toolResult) ??
          parseCreatedTaskResult(extractResultText(result.content)))
        : undefined;
    const entryPoint = createdTask?.entry_point ?? input.entry_point;
    const createTaskTitle =
      typeof input.title === "string" && input.title
        ? input.title
        : typeof input.prompt === "string"
          ? input.prompt.split("\n", 1)[0]
          : undefined;
    const subtitle = isCreateTask ? (
      <span class="tool-subtitle">
        {typeof entryPoint === "string" && entryPoint && (
          <span class="tool-subtitle-tag">{entryPoint}</span>
        )}{" "}
        {!createdTask && createTaskTitle}{" "}
        <span class="tool-subtitle-tag">
          {createdTask?.status ?? (input.start === true ? "started" : "draft")}
        </span>
      </span>
    ) : (
      getHeaderSubtitle(name, toolServer, driver, input, result)
    );
    const viewPaths = onViewFile
      ? getToolCallFilePaths(name, driver, toolServer, input)
      : [];

    const filePath =
      toolIs(name, driver, toolServer, "claude/Read") &&
      typeof input.file_path === "string"
        ? input.file_path
        : toolIs(name, driver, toolServer, "copilot/view") &&
            typeof input.path === "string"
          ? input.path
          : null;
    const resultText = result ? extractResultText(result.content) : null;
    const cydoTaskItems = toolIs(
      name,
      driver,
      toolServer,
      "cydo:Task",
      "cydo:Ask",
      "cydo:Answer",
      "cydo:Request",
    )
      ? getCydoTaskResultItems(result)
      : null;
    const useReadHighlight =
      toolIs(name, driver, toolServer, "claude/Read", "copilot/view") &&
      filePath &&
      resultText != null &&
      !result!.isError;
    const useExecCommandResult =
      toolIs(name, driver, toolServer, "codex/exec_command") &&
      resultText != null &&
      !result!.isError;
    const useWebSearchResult =
      toolIs(name, driver, toolServer, "claude/WebSearch", "codex/webSearch") &&
      result != null &&
      !result.isError &&
      (resultText != null ||
        (result.toolResult != null && typeof result.toolResult === "object"));
    let webFetchUrl: URL | null = null;
    if (
      toolIs(name, driver, toolServer, "claude/WebFetch") &&
      result &&
      !result.isError
    ) {
      if (typeof input.url !== "string") {
        throw new Error("WebFetch requires a URL string");
      }
      webFetchUrl = new URL(input.url);
      if (
        webFetchUrl.protocol !== "http:" &&
        webFetchUrl.protocol !== "https:"
      ) {
        throw new Error("WebFetch requires an HTTP(S) URL");
      }
    }
    const useAgentResult =
      toolIs(name, driver, toolServer, "claude/Agent") &&
      result != null &&
      !result.isError &&
      resultText != null;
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
      toolIs(name, driver, toolServer, "codex/commandExecution") &&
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
    const bashBackgroundNotice =
      bashResult?.stdout === "" &&
      typeof bashResult.backgroundTaskId === "string"
        ? resultText
        : null;
    const shellActionCommand = isShellTool(name, driver, toolServer)
      ? extractShellActionCommand(result)
      : null;
    const semanticCommand = isShellTool(name, driver, toolServer)
      ? extractSemanticShellCommand(input, shellActionCommand)
      : null;
    const shellSemantic = useShellSemantic(semanticCommand);
    const semantic = shellSemantic?.ok === true ? shellSemantic.value : null;
    const output =
      semantic && semantic.kind !== "script-exec" ? semantic.output : undefined;
    const viewResult = output ? shellOutputView(output) : undefined;
    if (viewResult && !viewResult.ok) throw new Error(viewResult.reason);
    const view = viewResult?.value;
    const semanticShellRead = view?.kind === "git-object" ? view : null;
    const useSemanticShellRead =
      semanticShellRead != null && result != null && !result.isError;
    const useSemanticShellDiff =
      view?.kind === "diff" && result != null && !result.isError;
    const semanticShellStdout = useSemanticShellRead
      ? extractShellOutput(name, toolServer, driver, result)
      : null;
    const semanticShellDiffStdout = useSemanticShellDiff
      ? extractShellOutput(name, toolServer, driver, result)
      : null;
    const semanticOutputPlan = view?.kind === "plan" ? view.plan : undefined;
    const semanticOutputStdout =
      semanticOutputPlan && result != null && !result.isError
        ? extractShellOutput(name, toolServer, driver, result)
        : null;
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
      semanticOutputPlan != null &&
      result != null &&
      !shouldRenderSemanticOutput
        ? (extractShellOutput(name, toolServer, driver, result) ?? resultText)
        : null;
    const semanticResultDefault = bashBackgroundNotice
      ? null
      : view?.kind === "plan"
        ? true
        : view?.kind === "git-object" ||
            view?.kind === "diff" ||
            semantic?.kind === "write"
          ? false
          : null;
    const resultOpen =
      resultOpenOverride ??
      (semanticResultDefault === true || !result?.isError
        ? semanticResultDefault
        : null) ??
      defaultResultExpanded(name, toolServer, driver, result);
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
      ? formatCommandExecutionResult(
          result.toolResult as Record<string, unknown>,
        )
      : null;
    const bashElement = bashResult
      ? formatBashResult(bashResult, onViewFile)
      : null;
    const resultImagesElement =
      !useReadHighlight && result ? renderResultImages(result.content) : null;

    const hasResultContent =
      result != null &&
      (() => {
        if (resultText != null && resultText.length > 0) return true;
        if (
          result.toolResult != null &&
          typeof result.toolResult === "object"
        ) {
          if (
            Array.isArray(result.toolResult)
              ? result.toolResult.length > 0
              : Object.keys(result.toolResult).length > 0
          )
            return true;
        }
        if (typeof result.content === "string" && result.content.length > 0)
          return true;
        if (Array.isArray(result.content) && result.content.length > 0)
          return true;
        if (cydoTaskItems) return true;
        if (taskOutputElement) return true;
        if (taskStopElement) return true;
        if (taskListElement) return true;
        if (taskGetElement) return true;
        if (commandExecutionElement) return true;
        if (bashElement) return true;
        return false;
      })();

    const taskFailed =
      nativeTask?.status === "failed" ||
      nativeTask?.status === "killed" ||
      nativeTask?.status === "stopped";
    const taskFinished = taskFailed || nativeTask?.status === "completed";
    return (
      <div
        id={toolUseId ? `tool-${toolUseId}` : undefined}
        class={`tool-call${streaming ? " streaming" : ""}${
          (nativeTask ? taskFailed : result?.isError) ? " tool-error" : ""
        }`}
      >
        <div
          class="tool-header"
          onClick={(e) => {
            if ((e.target as Element).closest("a")) return;
            userToggledInput.current = true;
            setInputOpen(!inputOpen);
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
                <span class="action-icon" title="Running in background">
                  <svg
                    width="16"
                    height="16"
                    viewBox="0 0 16 16"
                    fill="none"
                    stroke="currentColor"
                    stroke-width="1.5"
                    aria-hidden="true"
                  >
                    <circle cx="8" cy="8" r="6" />
                    <path d="M8 4.5V8l2.5 1.5" />
                  </svg>
                </span>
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
              <svg
                class={`tool-icon-spinner${
                  permission === "answered" ? " tool-icon-answered" : ""
                }`}
                width="16"
                height="16"
                viewBox="0 0 16 16"
              >
                <title>
                  {permission === "answered"
                    ? "Permission decision sent; awaiting the agent"
                    : "Running"}
                </title>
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
            )}
          </span>
          <ToolCallLabel name={name} toolServer={toolServer} />
          {subtitle}
          {targetTid !== undefined && (
            <TaskLink
              layout="chip"
              tid={targetTid}
              testId="cydo-call-target-open"
            />
          )}
          {createdTask && (
            <TaskLink
              layout="chip"
              tid={createdTask.tid}
              testId="cydo-create-task-open"
            />
          )}
          {(toolIs(name, driver, toolServer, "claude/Edit") ||
            toolIs(name, driver, toolServer, "codex/apply_patch") ||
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
          viewPaths.length > 1 &&
          onViewFile && (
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
          )}
        {inputOpen &&
          formatInput(
            name,
            toolServer,
            driver,
            input,
            result,
            enrichment?.spawnedTids,
          )}
        {children}
        {result && hasResultContent && (
          <div class="tool-result-section">
            <div
              class="tool-result-header"
              onClick={() => {
                setResultOpenOverride(!resultOpen);
              }}
            >
              {resultOpen ? "\u25BC" : "\u25B6"} Result
            </div>
            {resultOpen && (
              <LocalFileContext.Provider value={null}>
                <div class="tool-result-container">
                  {!useReadHighlight && resultImagesElement}
                  {bashBackgroundNotice ? (
                    <SmartResultPre
                      content={bashBackgroundNotice}
                      isError={result.isError}
                    />
                  ) : shouldRenderSemanticOutput ? (
                    semanticOutputElement
                  ) : semanticPlanFallbackOutput ? (
                    <ResultPre
                      content={semanticPlanFallbackOutput}
                      isError={result.isError}
                    />
                  ) : semanticShellStdout != null &&
                    semanticShellRead != null ? (
                    <div data-testid="semantic-shell-read">
                      <ReadResult
                        content={semanticShellStdout}
                        filePath={semanticShellRead.filePath}
                      />
                    </div>
                  ) : semanticShellDiffStdout != null ? (
                    <div data-testid="semantic-shell-diff">
                      <DiffResult content={semanticShellDiffStdout} />
                    </div>
                  ) : cydoTaskItems ? (
                    <div class="tool-input-formatted">
                      {cydoTaskItems.map((item, i) => {
                        if (
                          typeof item !== "object" ||
                          item === null ||
                          Array.isArray(item)
                        ) {
                          const fallbackText =
                            typeof item === "string" ? item : String(item);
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
                        const taskType =
                          typeof fields.task_type === "string"
                            ? fields.task_type
                            : null;
                        const desc =
                          typeof fields.description === "string"
                            ? fields.description
                            : null;
                        const tidVal =
                          typeof fields.tid === "number"
                            ? fields.tid
                            : typeof fields.tid === "string"
                              ? Number(fields.tid)
                              : null;
                        const {
                          task_type,
                          description,
                          tid: _tid,
                          ...rest
                        } = fields;
                        const caption = resultTaskCaption(qKey, fields.status);
                        const row =
                          tidVal != null && Number.isFinite(tidVal) ? (
                            <TaskLink
                              layout="row"
                              tid={tidVal}
                              testId="cydo-task-spec-open"
                            />
                          ) : null;
                        return (
                          <div key={i} class="cydo-task-spec">
                            {row ? (
                              caption ? (
                                <TaskLinkCaption caption={caption}>
                                  {row}
                                </TaskLinkCaption>
                              ) : (
                                row
                              )
                            ) : (
                              <div class="cydo-task-spec-header">
                                <div class="cydo-task-spec-title">
                                  {taskType && (
                                    <span class="tool-subtitle-tag">
                                      {taskType}
                                    </span>
                                  )}
                                  {desc && (
                                    <span class="field-value"> {desc}</span>
                                  )}
                                </div>
                              </div>
                            )}
                            {Object.entries(rest)
                              .filter(([key]) => !row || key !== "title")
                              .map(([k, v]) => (
                                <div key={k} class="tool-input-field">
                                  <span class="field-label">{k}:</span>
                                  <span class="field-value"> {String(v)}</span>
                                </div>
                              ))}
                            {text && (
                              <Markdown text={text} class="text-content" />
                            )}
                          </div>
                        );
                      })}
                    </div>
                  ) : useExecCommandResult ? (
                    <ExecCommandResult content={resultText} />
                  ) : useReadHighlight ? (
                    <ReadResult content={resultText} filePath={filePath} />
                  ) : useWebSearchResult ? (
                    <WebSearchResult
                      content={resultText}
                      toolResult={
                        result.toolResult != null &&
                        typeof result.toolResult === "object"
                          ? (result.toolResult as Record<string, unknown>)
                          : null
                      }
                    />
                  ) : webFetchUrl ? (
                    <LocalFileContext.Provider value={{ webUrl: webFetchUrl }}>
                      <div class="tool-result-blocks">
                        <Markdown
                          text={resultText ?? ""}
                          class="text-content"
                        />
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
                    bashResult.stdout &&
                    !useSemanticShellRead &&
                    !useSemanticShellDiff ? (
                      <SmartResultPre
                        content={bashResult.stdout as string}
                        isError={result.isError}
                      />
                    ) : null
                  ) : useAgentResult ? (
                    <AgentResult
                      resultText={resultText}
                      toolResult={
                        result.toolResult != null &&
                        typeof result.toolResult === "object"
                          ? (result.toolResult as Record<string, unknown>)
                          : null
                      }
                    />
                  ) : resultImagesElement ? null : (
                    renderResultContent(result.content, result.isError)
                  )}
                </div>
                {commandExecutionElement}
                {bashElement}
                {result.toolResult != null &&
                  typeof result.toolResult === "object" &&
                  formatToolUseResult(
                    name,
                    toolServer,
                    driver,
                    result.toolResult as Record<string, unknown> | unknown[],
                  )}
              </LocalFileContext.Provider>
            )}
          </div>
        )}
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
    prev.enrichment === next.enrichment &&
    prev.nativeTask === next.nativeTask &&
    prev.onBackground === next.onBackground &&
    prev.permission === next.permission &&
    prev.streaming === next.streaming &&
    prev.children === next.children &&
    prev.onViewFile === next.onViewFile,
);
