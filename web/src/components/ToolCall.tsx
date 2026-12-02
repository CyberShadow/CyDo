import {
  TaskIdentity,
  TaskLink,
  TaskLinkCaption,
  useTaskLinks,
} from "./TaskLink";
import { parseCreatedTaskResult } from "../cydoToolResults";
import {
  extractResultText,
  getCydoTaskResultItems,
  unknownToolResultFields,
} from "../toolResultFields";
import { h, Fragment, ComponentChildren } from "preact";
import { memo } from "preact/compat";
import { useState, useEffect, useRef } from "preact/hooks";
import type {
  AgentContextEvent,
  AskUserQuestionResultAnswer,
  ItemPermissionStage,
} from "../protocol";
import type {
  ItemEnrichment,
  NativeTaskRun,
  ToolResult,
  ToolResultContent,
} from "../types";
import { qualifiedToolKey, toolIs } from "../toolIdentity";
import {
  highlightClass,
  type Highlight,
  useHighlight,
  useHighlightRows,
  renderHighlightedSource,
  langFromPath,
  renderHighlightedRow,
} from "../highlight";
import { hasAnsi, renderAnsi } from "../ansi";
import { Markdown } from "./Markdown";
import {
  LocalFileContext,
  LocalFileDocument,
  useLocalFileAccess,
} from "./LocalFileContext";
import { ContextDisclosure } from "./ContextDisclosure";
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
  decodeCodexFileChange,
  getBashEditDiff,
  getBashEditDiffFileChanges,
  getNormalizedFilePaths,
  decodeApplyPatchInput,
} from "../lib/fileChanges";
import type { PatchHunk } from "../lib/patches";
import {
  InputFields,
  arrayOf,
  number,
  object,
  oneOf,
  string,
  text,
} from "../lib/inputFields";
import { shellOutputView } from "../lib/shellOutput";
import { useShellSemantic } from "../lib/shellSemantic";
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
    "agy/run_command",
    "cydo:Bash",
    "cydo:UnsandboxedCommand",
  );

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
    "agy/write_file",
  );

function extractShellInputCommand(
  input: Record<string, unknown>,
): string | null {
  if (typeof input.command === "string") return input.command;
  if (typeof input.cmd === "string") return input.cmd;
  if (typeof input.CommandLine === "string") return input.CommandLine;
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
  input: Record<string, unknown>;
  result?: ToolResult;
  contextRecords?: readonly AgentContextEvent[];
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
  if (
    toolIs(
      name,
      driver,
      toolServer,
      "agy/read_file",
      "agy/edit_file",
      "agy/write_file",
    ) &&
    typeof input.Path === "string"
  ) {
    addPath(input.Path);
  }

  return paths;
}

function EditInput({
  oldString,
  newString,
  filePath,
  result,
}: {
  oldString: string;
  newString: string;
  filePath?: string;
  result?: ToolResult;
}) {
  const format = detectRenderableFormat(filePath);
  const patchHunks = (result?.toolResult as Record<string, unknown> | undefined)
    ?.structuredPatch;
  const originalFile =
    typeof (result?.toolResult as Record<string, unknown> | undefined)
      ?.originalFile === "string"
      ? ((result!.toolResult as Record<string, unknown>).originalFile as string)
      : null;

  return format === "markdown" ? (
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
  );
}

function ExecInput({ script }: { script: string }) {
  const tree = useSourceTree("codex-code-mode", script)?.tree ?? null;
  const { tokens, pending } = useHighlight(
    tree === null ? script : null,
    "javascript",
  );
  return tree !== null ? (
    renderSourceTreeCommand(tree)
  ) : (
    <CodePre class={highlightClass(pending, "write-content")} copyText={script}>
      {renderHighlightedSource(script, tokens)}
    </CodePre>
  );
}

function ShellCommandInput({
  displayCommand,
  semanticCommand,
}: {
  displayCommand: string;
  semanticCommand: string | null;
}) {
  const semantic = useShellSemantic(semanticCommand);
  const parsedSourceTree = useSourceTree("bash", displayCommand);
  const rootHighlight = useHighlight(displayCommand, "bash");
  if (parsedSourceTree) {
    if (parsedSourceTree.tree.text !== displayCommand)
      throw new Error(
        "Bash source tree text does not match the highlighted command",
      );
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
      copyText={displayCommand}
      testId="shell-command-raw"
    >
      {renderHighlightedSource(displayCommand, rootHighlight.tokens)}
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
          <LocalFileDocument filePath={filePath}>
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

const TASK_STATUS_GLYPH: Record<TaskStatus, string> = {
  completed: "\u2713",
  in_progress: "\u25B6",
  pending: "\u25CB",
};

function renderTaskStatusGlyph(status: TaskStatus): h.JSX.Element {
  return (
    <span class={`todo-status todo-${status}`}>
      {TASK_STATUS_GLYPH[status]}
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
  spawnedTids,
}: {
  tasks: NonNullable<ReturnType<typeof decodeTaskSpec>>[];
  spawnedTids?: ReadonlyMap<number, number>;
}) {
  const { taskTypes } = useTaskLinks();
  return (
    <Fragment>
      {tasks.map(({ taskType, description, prompt, rest }, i) => {
        const childTid = spawnedTids?.get(i);
        return (
          <div key={i} class="cydo-task-spec">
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
        );
      })}
    </Fragment>
  );
}

const decodeAskOptionObject = object((fields) => {
  const label = fields.take("label", text);
  if (label === undefined) return undefined;
  return { label, description: fields.take("description", text) };
});

const decodeAskOption = (raw: unknown) => {
  if (typeof raw === "string") {
    const label = text(raw);
    return label === undefined
      ? undefined
      : { label, description: undefined, rest: {} as Record<string, unknown> };
  }
  return decodeAskOptionObject(raw);
};

const decodeAskQuestion = object((fields) => {
  const question = fields.take("question", text);
  const options = fields.take(
    "options",
    arrayOf(decodeAskOption, { nonEmpty: true }),
  );
  if (question === undefined || options === undefined) return undefined;
  return {
    question,
    options,
    header: fields.take("header", text),
    multiSelect:
      fields.take("multiSelect", oneOf(true)) ??
      fields.take("is_multi_select", oneOf(true)),
  };
});

type AskQuestions = NonNullable<ReturnType<typeof decodeAskQuestion>>[];
type AskAnswer = { joined: string } | AskUserQuestionResultAnswer | undefined;

function nativeAskAnswers(
  questions: AskQuestions,
  result?: ToolResult,
): AskAnswer[] {
  const tur = result?.toolResult as Record<string, unknown> | undefined;
  const answers =
    tur?.answers && typeof tur.answers === "object"
      ? new Map(Object.entries(tur.answers))
      : undefined;
  return questions.map(({ question }) => {
    const joined: unknown = answers?.get(question);
    return typeof joined === "string" ? { joined } : undefined;
  });
}

function legacyAskAnswers(questions: string[], body: string) {
  const answers = new Map<string, string>();

  if (questions.length > 0) {
    for (const question of questions) {
      const marker = `"${question}"="`;
      const start = body.indexOf(marker);
      if (start < 0) continue;
      const valueStart = start + marker.length;
      for (let i = valueStart; i < body.length; i++) {
        if (body[i] !== '"') continue;
        const next = body[i + 1];
        if (next === "." || next === undefined) {
          answers.set(question, body.slice(valueStart, i));
          break;
        }
      }
    }
    if (answers.size > 0) return answers;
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
    answers.set(key, value);

    cursor = valueEnd + 1;
    if (body[cursor] === ".") cursor++;
    if (body[cursor] === " ") cursor++;
  }
  return answers;
}

const decodeAskAnswer = object((fields) => {
  const question = fields.take("question", text);
  const selectedOptions = fields.take("selectedOptions", arrayOf(string));
  const customText = fields.take("customText", string);
  if (question === undefined || selectedOptions === undefined) return undefined;
  return { question, selectedOptions, customText };
});

const decodeAskResult = object((fields) => {
  if (fields.take("type", oneOf("ask_user_question_answers")) === undefined)
    return undefined;
  const answers = fields.take("answers", arrayOf(decodeAskAnswer));
  if (
    answers === undefined ||
    answers.some(({ rest }) => Object.hasOwn(rest, "customText"))
  )
    return undefined;
  return { answers };
});

function cydoAskAnswers(
  questions: AskQuestions,
  result?: ToolResult,
): AskAnswer[] {
  if (!result || result.isError) return [];
  const resultText = extractResultText(result.content);
  if (resultText == null) return [];
  const prefix = "User has answered your questions: ";
  if (resultText.startsWith(prefix)) {
    const answers = legacyAskAnswers(
      questions.map(({ question }) => question),
      resultText.slice(prefix.length),
    );
    return questions.map(({ question }) => {
      const joined = answers.get(question);
      return joined === undefined ? undefined : { joined };
    });
  }

  let value: unknown;
  try {
    value = JSON.parse(resultText);
  } catch {
    return [];
  }
  const answers = decodeAskResult(value)?.answers;
  if (
    answers?.length !== questions.length ||
    answers.some(({ question }, i) => question !== questions[i]!.question)
  )
    return [];
  return answers;
}

function AskUserQuestionInput({
  questions,
  answers,
}: {
  questions: AskQuestions;
  answers: AskAnswer[];
}) {
  return (
    <Fragment>
      {questions.map(({ question, header, options, multiSelect, rest }, qi) => {
        const answer = answers[qi];
        const joined = answer && "joined" in answer ? answer.joined : undefined;
        const structured =
          answer && "selectedOptions" in answer ? answer : undefined;
        return (
          <div key={qi} class="ask-question">
            <div class="ask-question-header">{header}</div>
            <Markdown text={question} class="ask-question-text" />
            <div class="ask-options">
              {options.map(({ label, description, rest: optionFields }, oi) => {
                const isSelected =
                  structured?.selectedOptions.includes(label) ??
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
                      <Markdown text={description} class="ask-option-desc" />
                    )}
                    {Object.keys(optionFields).length > 0 &&
                      formatGenericInput(optionFields)}
                  </div>
                );
              })}
            </div>
            {joined !== undefined && (
              <div class="ask-answer">
                <span class="ask-answer-label">Answer:</span>{" "}
                {options.some(({ label }) => label === joined) ? (
                  joined
                ) : (
                  <Markdown text={joined} />
                )}
              </div>
            )}
            {structured &&
              (structured.selectedOptions.length > 0 ||
                structured.customText) && (
                <div class="ask-answer">
                  <span class="ask-answer-label">Answer:</span>{" "}
                  {structured.selectedOptions.map((label) => (
                    <span key={label} class="ask-answer-option">
                      {label}
                    </span>
                  ))}
                  {structured.customText && (
                    <Markdown text={structured.customText} />
                  )}
                </div>
              )}
            {multiSelect && (
              <div class="ask-multi-hint">Multiple selections allowed</div>
            )}
            {Object.keys(rest).length > 0 && formatGenericInput(rest)}
          </div>
        );
      })}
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
        const str =
          typeof v === "string" && v !== "" ? v : JSON.stringify(v, null, 2);
        const isMultiline = str.includes("\n");
        const isPath =
          k === "cwd" && typeof v === "string" && v !== "" && !isMultiline;
        return (
          <div key={k} class="tool-input-field">
            <span class="field-label">{k}:</span>
            {isPath ? (
              <PathDisplay path={v} />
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

type ToolInputContext = {
  result?: ToolResult;
  spawnedTids?: ReadonlyMap<number, number>;
};

type ToolInputView = (
  fields: InputFields,
  ctx: ToolInputContext,
  input: Record<string, unknown>,
) => {
  subtitle?: ComponentChildren;
  body?: ComponentChildren;
  filePaths?: string[];
} | null;

function subtitleText(value: ComponentChildren) {
  return <span class="tool-subtitle">{value}</span>;
}

function subtitleTag(value: ComponentChildren) {
  return <span class="tool-subtitle-tag">{value}</span>;
}

const textSubtitle =
  (key: string): ToolInputView =>
  (fields) => {
    const value = fields.take(key, text);
    return value === undefined ? null : { subtitle: subtitleText(value) };
  };

const markdownView =
  (key: string, subtitleKey?: string): ToolInputView =>
  (fields) => {
    const value = fields.take(key, text);
    const caption =
      subtitleKey === undefined ? undefined : fields.take(subtitleKey, text);
    return {
      subtitle: caption && subtitleText(caption),
      body: value && <Markdown text={value} />,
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
  const first = parsed[0]!.change;
  const single = parsed.length === 1 && unparsed.length === 0;
  const paths = getNormalizedFilePaths(parsed.map(({ change }) => change));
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
    body: (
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
    ),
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

const execView: ToolInputView = (fields) => {
  const script = fields.take("input", text);
  return script === undefined ? null : { body: <ExecInput script={script} /> };
};

const waitView: ToolInputView = (fields) => {
  const cellId = fields.take("cell_id", text);
  return cellId === undefined
    ? null
    : { subtitle: subtitleTag(`cell ${cellId}`) };
};

const editView: ToolInputView = (fields, { result }) => {
  const oldString =
    fields.take("old_string", string) ?? fields.take("Target", string);
  const newString =
    fields.take("new_string", string) ?? fields.take("Replacement", string);
  if (oldString === undefined || newString === undefined) return null;
  const filePath = fields.take("file_path", text) ?? fields.take("Path", text);
  const replaceAll = fields.take("replace_all", oneOf(true));
  return {
    subtitle: (
      <Fragment>
        {filePath && <PathDisplay path={filePath} />}
        {replaceAll && subtitleTag("all")}
      </Fragment>
    ),
    body: (
      <EditInput
        oldString={oldString}
        newString={newString}
        filePath={filePath}
        result={result}
      />
    ),
  };
};

const writeView: ToolInputView = (fields) => {
  const filePath = fields.take("file_path", text) ?? fields.take("Path", text);
  const content =
    fields.take("content", string) ?? fields.take("Content", string);
  if (filePath === undefined || content === undefined) return null;
  const overwrite = fields.take("Overwrite", oneOf(true));
  const append = fields.take("Append", oneOf(true));
  return {
    subtitle: (
      <Fragment>
        <PathDisplay path={filePath} />
        {overwrite && subtitleTag("overwrite")}
        {append && subtitleTag("append")}
      </Fragment>
    ),
    body: (
      <FileContentPreview
        filePath={filePath}
        content={content}
        defaultSource={false}
      />
    ),
  };
};

const decodeTodo = object((fields) => {
  const content = fields.take("content", text) ?? fields.take("title", text);
  const status = fields.take("status", (raw) => {
    if (raw === "done") return "completed" as const;
    if (raw === "skipped" || raw === "failed") return "pending" as const;
    return taskStatus(raw);
  });
  if (content === undefined) return undefined;
  return { content, status };
});

const todoView: ToolInputView = (fields) => {
  const todos =
    fields.take("todos", arrayOf(decodeTodo, { nonEmpty: true })) ??
    fields.take("steps", arrayOf(decodeTodo, { nonEmpty: true }));
  if (todos === undefined) return null;
  return {
    body: (
      <div class="todo-list">
        {todos.map(({ status, content, rest }, i) => (
          <div key={i}>
            <div class={status ? `todo-item todo-${status}` : "todo-item"}>
              {status && renderTaskStatusGlyph(status)}
              <span class="todo-content">{content}</span>
            </div>
            {Object.keys(rest).length > 0 && formatGenericInput(rest)}
          </div>
        ))}
      </div>
    ),
  };
};

const askQuestionView =
  (lookup: typeof nativeAskAnswers): ToolInputView =>
  (fields, { result }) => {
    const questions = fields.take("questions", arrayOf(decodeAskQuestion));
    if (questions === undefined) return null;
    const caption =
      questions.length === 1
        ? questions[0]!.header
        : `${questions.length} questions`;
    return {
      subtitle: caption && subtitleText(caption),
      body: (
        <AskUserQuestionInput
          questions={questions}
          answers={lookup(questions, result)}
        />
      ),
    };
  };

const taskPromptView =
  (typeKey: string, alternativeKey: string, agent = false): ToolInputView =>
  (fields) => {
    const prompt = fields.take("prompt", text) ?? fields.take("Prompt", text);
    if (prompt === undefined) return null;
    const taskType =
      fields.take(typeKey, text) ?? fields.take(alternativeKey, text);
    const role = typeKey === "TypeName" ? fields.take("Role", text) : undefined;
    const description =
      role ??
      (agent
        ? prompt.length > 80
          ? prompt.slice(0, 80) + "…"
          : prompt
        : fields.take("description", text));
    return {
      subtitle: (
        <Fragment>
          {taskType && subtitleTag(taskType)}
          {description && subtitleText(description)}
        </Fragment>
      ),
      body: <Markdown text={prompt} />,
    };
  };

const agyManageTaskView: ToolInputView = (fields) => {
  const action = fields.take("Action", text);
  if (action === undefined) return null;
  const taskId = fields.take("TaskId", text);
  return {
    subtitle: (
      <Fragment>
        {subtitleText(action)}
        {taskId && subtitleTag(taskId)}
      </Fragment>
    ),
  };
};

const webFetchView: ToolInputView = (fields) => {
  const url = fields.take("url", text) ?? fields.take("Url", text);
  if (url === undefined) return null;
  const prompt = fields.take("prompt", text);
  return {
    subtitle: (
      <a
        class="tool-subtitle"
        href={url}
        target="_blank"
        rel="noopener noreferrer"
        onClick={(event) => {
          event.stopPropagation();
        }}
      >
        {url}
      </a>
    ),
    body: prompt && <Markdown text={prompt} />,
  };
};

function timeoutTag(timeout: number | undefined) {
  if (timeout === undefined) return undefined;
  return subtitleTag(timeout >= 1000 ? `${timeout / 1000}s` : `${timeout}ms`);
}

const shellView =
  (variant?: "bash" | "unsandboxed" | "agy"): ToolInputView =>
  (fields, { result }) => {
    const action = extractShellActionCommand(result);
    let semanticBase: string | null = null;
    const commandDecoder = (raw: unknown) => {
      const command = text(raw);
      semanticBase ??= command ?? null;
      if (!action?.isSole || !action.isUnknown || action.command === command)
        return command;
      return undefined;
    };
    const command =
      fields.take("command", commandDecoder) ??
      fields.take("cmd", commandDecoder) ??
      fields.take("CommandLine", commandDecoder);
    const displayCommand = command ?? action?.command;
    if (displayCommand === undefined) return null;
    const description =
      fields.take("description", text) ?? fields.take("toolSummary", text);
    const timeout =
      variant === "agy"
        ? fields.take("NotificationTimeoutSeconds", number)
        : variant === undefined
          ? undefined
          : fields.take("timeout", number);
    if (variant === "agy") fields.take("WaitMsBeforeAsync", number);
    const isDaemon = variant === "agy" && fields.take("IsDaemon", oneOf(true));
    const resultBackground =
      typeof (result?.toolResult as Record<string, unknown> | undefined)
        ?.backgroundTaskId === "string";
    const background =
      (variant === "bash" && fields.take("run_in_background", oneOf(true))) ||
      resultBackground;
    return {
      subtitle: (
        <Fragment>
          {description && subtitleText(description)}
          {isDaemon && subtitleTag("daemon")}
          {background && subtitleTag("background")}
          {variant === "unsandboxed" || variant === "agy"
            ? timeout !== undefined && subtitleTag(`Timeout: ${timeout} s`)
            : timeoutTag(timeout)}
        </Fragment>
      ),
      body: (
        <ShellCommandInput
          displayCommand={displayCommand}
          semanticCommand={extractSemanticShellCommand(semanticBase, action)}
        />
      ),
    };
  };

const readView: ToolInputView = (fields) => {
  const path = fields.take("file_path", text) ?? fields.take("Path", text);
  if (path === undefined) return null;
  const offset = fields.take("offset", number);
  const limit = fields.take("limit", number);
  const startLine = fields.take("StartLine", number);
  const endLine = fields.take("EndLine", number);
  fields.take("ByteOffset", number);
  const range =
    startLine !== undefined || endLine !== undefined
      ? `(${startLine ?? 1}–${endLine ?? ""})`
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

const pathSubtitle =
  (key: string): ToolInputView =>
  (fields) => {
    const path = fields.take(key, text);
    return path === undefined
      ? null
      : { subtitle: <PathDisplay path={path} /> };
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

const fileSearchView: ToolInputView = (fields) => {
  const pattern =
    fields.take("pattern", text) ??
    fields.take("Query", text) ??
    fields.take("Pattern", text);
  if (pattern === undefined) return null;
  const glob = fields.take("glob", text);
  const path =
    fields.take("path", text) ??
    fields.take("SearchPath", text) ??
    fields.take("SearchDirectory", text);
  return {
    subtitle: (
      <Fragment>
        <code class="tool-subtitle-pattern">{pattern}</code>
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
    ),
  };
};

const sendMessageView: ToolInputView = (fields) => {
  const type = fields.take("type", text);
  const recipient =
    fields.take("recipient", text) ?? fields.take("Recipient", text);
  const content = fields.take("content", text) ?? fields.take("Message", text);
  return {
    subtitle: (
      <Fragment>
        {type && subtitleTag(type)}
        {recipient && subtitleText(` → ${recipient}`)}
      </Fragment>
    ),
    body: content && <Markdown text={content} />,
  };
};

const skillView: ToolInputView = (fields) => {
  const skill = fields.take("skill", text);
  const args = fields.take("args", text);
  return {
    subtitle: skill && subtitleText(skill),
    body: args && <pre class="write-content">{args}</pre>,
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
    body: (
      <Fragment>
        <div class="tool-input-field">{identity}</div>
        {activeForm && (
          <div class="tool-input-field">
            <span class="field-label">→</span>{" "}
            <span class="field-value">{activeForm}</span>
          </div>
        )}
        {description && <Markdown text={description} />}
      </Fragment>
    ),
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
    body: (
      <Fragment>
        <div class="tool-input-field">
          {id !== undefined && subtitleTag(`#${id}`)}{" "}
          {status === "deleted" ? (
            <span class="field-value">(deleted)</span>
          ) : (
            status && renderTaskStatusGlyph(status)
          )}
          {subject && <span class="field-value">{subject}</span>}
        </div>
        {activeForm && (
          <div class="tool-input-field">
            <span class="field-label">→</span>{" "}
            <span class="field-value">{activeForm}</span>
          </div>
        )}
        {description && <Markdown text={description} />}
      </Fragment>
    ),
  };
};

const taskOutputView: ToolInputView = (fields) => {
  const id = fields.take("task_id", text);
  if (id === undefined) return null;
  const block = fields.take("block", oneOf(false));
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
  return {
    subtitle: subtitleText(caption),
    body: <TaskSpecsInput tasks={tasks} spawnedTids={spawnedTids} />,
  };
};

const createTaskView: ToolInputView = (fields, { result }, input) => {
  const title = fields.take("title", text);
  const prompt = fields.take("prompt", text);
  const createdTask =
    result && !result.isError
      ? (parseCreatedTaskResult(result.toolResult) ??
        parseCreatedTaskResult(extractResultText(result.content)))
      : undefined;
  const entryPoint = createdTask?.entry_point ?? text(input.entry_point);
  const status =
    createdTask?.status ?? (input.start === true ? "started" : "draft");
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
    body: (
      <Fragment>
        {createdTask && title && (
          <div class="tool-input-field">
            <span class="field-value">{title}</span>
          </div>
        )}
        {prompt && <Markdown text={prompt} />}
      </Fragment>
    ),
  };
};

export const toolInputViews: Readonly<Record<string, ToolInputView>> = {
  "codex/fileChange": fileChangeView,
  "codex/apply_patch": applyPatchView,
  "codex/exec": execView,
  "codex/wait": waitView,
  "codex/webSearch": textSubtitle("query"),
  "codex/commandExecution": shellView(),
  "codex/local_shell_call": shellView(),
  "codex/exec_command": shellView(),
  "claude/Edit": editView,
  "claude/Write": writeView,
  "claude/TodoWrite": todoView,
  "claude/AskUserQuestion": askQuestionView(nativeAskAnswers),
  "claude/ExitPlanMode": markdownView("plan"),
  "claude/Task": taskPromptView("subagent_type", "agent_type"),
  "claude/Agent": taskPromptView("agent_type", "agentType", true),
  "claude/WebSearch": textSubtitle("query"),
  "claude/WebFetch": webFetchView,
  "claude/Bash": shellView("bash"),
  "claude/Read": readView,
  "claude/Glob": fileSearchView,
  "claude/Grep": fileSearchView,
  "claude/SendMessage": sendMessageView,
  "claude/Skill": skillView,
  "claude/TaskCreate": taskCreateView,
  "claude/TaskUpdate": taskUpdateView,
  "claude/TaskOutput": taskOutputView,
  "claude/TaskStop": taskStopView,
  "claude/TaskGet": taskGetView,
  "claude/TaskList": taskListView,
  "claude/TeamCreate": textSubtitle("team_name"),
  "claude/EnterWorktree": textSubtitle("name"),
  "copilot/task": taskPromptView("subagent_type", "agent_type"),
  "copilot/bash": shellView(),
  "copilot/view": copilotView,
  "copilot/glob": fileSearchView,
  "copilot/grep": fileSearchView,
  "copilot/report_intent": textSubtitle("intent"),
  "agy/run_command": shellView("agy"),
  "agy/read_file": readView,
  "agy/edit_file": editView,
  "agy/write_file": writeView,
  "agy/grep_search": fileSearchView,
  "agy/find_by_name": fileSearchView,
  "agy/list_dir": pathSubtitle("DirectoryPath"),
  "agy/update_steps": todoView,
  "agy/ask_question": askQuestionView(nativeAskAnswers),
  "agy/invoke_subagent": taskPromptView("TypeName", "type_name", true),
  "agy/send_message": sendMessageView,
  "agy/search_web": textSubtitle("query"),
  "agy/read_url_content": webFetchView,
  "agy/manage_task": agyManageTaskView,
  "agy/manage_subagents": textSubtitle("Action"),
  "cydo:Bash": shellView(),
  "cydo:UnsandboxedCommand": shellView("unsandboxed"),
  "cydo:AskUserQuestion": askQuestionView(cydoAskAnswers),
  "cydo:CreateTask": createTaskView,
  "cydo:Ask": markdownView("message"),
  "cydo:Answer": markdownView("message"),
  "cydo:Request": markdownView("message", "to"),
  "cydo:Task": taskSpecsView,
  "cydo:Handoff": markdownView("prompt", "continuation"),
  "cydo:SwitchMode": textSubtitle("continuation"),
};

export function toolInputView(
  name: string,
  toolServer: string | undefined,
  driver: string | undefined,
  input: Record<string, unknown>,
  ctx: ToolInputContext,
): {
  subtitle: ComponentChildren | null;
  body: h.JSX.Element;
  filePaths?: string[];
} {
  const key = qualifiedToolKey(name, toolServer, driver);
  const fields = new InputFields(input);
  const decoded = Object.hasOwn(toolInputViews, key)
    ? toolInputViews[key]!(fields, ctx, input)
    : null;
  if (!decoded) return { subtitle: null, body: formatGenericInput(input) };
  return {
    subtitle: decoded.subtitle ?? null,
    filePaths: decoded.filePaths,
    body: formatGenericInput(fields.rest(), decoded.body),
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
  "agy/run_command",
  "agy/edit_file",
  "agy/write_file",
  "agy/update_steps",
  "agy/ask_question",
  "agy/invoke_subagent",
  "agy/send_message",
  "agy/read_url_content",
]);
const defaultExpandedResults = new Set([
  "claude/Bash",
  "copilot/bash",
  "agy/run_command",
  "agy/invoke_subagent",
  "agy/search_web",
  "agy/read_url_content",
  "agy/manage_task",
  "agy/manage_subagents",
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
    contextRecords,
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
    const inputView = toolInputView(name, toolServer, driver, input, {
      result,
      spawnedTids: enrichment?.spawnedTids,
    });
    const viewPaths = onViewFile
      ? (inputView.filePaths ??
        getToolCallFilePaths(name, driver, toolServer, input))
      : [];

    const filePath =
      toolIs(name, driver, toolServer, "claude/Read") &&
      typeof input.file_path === "string"
        ? input.file_path
        : toolIs(name, driver, toolServer, "copilot/view") &&
            typeof input.path === "string"
          ? input.path
          : toolIs(name, driver, toolServer, "agy/read_file") &&
              typeof input.Path === "string"
            ? input.Path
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
      toolIs(
        name,
        driver,
        toolServer,
        "claude/Read",
        "copilot/view",
        "agy/read_file",
      ) &&
      filePath &&
      resultText != null &&
      !result!.isError;
    const useExecCommandResult =
      toolIs(name, driver, toolServer, "codex/exec_command") &&
      resultText != null &&
      !result!.isError;
    const useWebSearchResult =
      toolIs(
        name,
        driver,
        toolServer,
        "claude/WebSearch",
        "codex/webSearch",
        "agy/search_web",
      ) &&
      result != null &&
      !result.isError &&
      (resultText != null ||
        (result.toolResult != null && typeof result.toolResult === "object"));
    let webFetchUrl: URL | null = null;
    if (
      toolIs(
        name,
        driver,
        toolServer,
        "claude/WebFetch",
        "agy/read_url_content",
      ) &&
      result &&
      !result.isError
    ) {
      const rawUrl =
        typeof input.url === "string"
          ? input.url
          : typeof input.Url === "string"
            ? input.Url
            : null;
      if (rawUrl === null) {
        throw new Error("WebFetch requires a URL string");
      }
      webFetchUrl = new URL(rawUrl);
      if (
        webFetchUrl.protocol !== "http:" &&
        webFetchUrl.protocol !== "https:"
      ) {
        throw new Error("WebFetch requires an HTTP(S) URL");
      }
    }
    const useAgentResult =
      toolIs(name, driver, toolServer, "claude/Agent", "agy/invoke_subagent") &&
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
    const bashBackgroundNotice =
      bashResult?.stdout === "" &&
      typeof bashResult.backgroundTaskId === "string"
        ? resultText
        : null;
    const shellActionCommand = isShellTool(name, driver, toolServer)
      ? extractShellActionCommand(result)
      : null;
    const semanticCommand = isShellTool(name, driver, toolServer)
      ? extractSemanticShellCommand(
          extractShellInputCommand(input),
          shellActionCommand,
        )
      : null;
    const shellSemantic = useShellSemantic(semanticCommand);
    const semantic = shellSemantic?.ok === true ? shellSemantic.value : null;
    const output = semantic?.output;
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
          aria-expanded={inputOpen}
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
          {inputView.subtitle}
          {targetTid !== undefined && (
            <TaskLink
              layout="chip"
              tid={targetTid}
              testId="cydo-call-target-open"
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
        {inputOpen && inputView.body}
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
                    <LocalFileContext.Provider value={localFileAccess}>
                      <ReadResult content={resultText} filePath={filePath} />
                    </LocalFileContext.Provider>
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
    prev.onBackground === next.onBackground &&
    prev.permission === next.permission &&
    prev.streaming === next.streaming &&
    prev.children === next.children &&
    prev.onViewFile === next.onViewFile,
);
