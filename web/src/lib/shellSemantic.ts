import {
  basename,
  classifyStepListMember,
  parseSedArgs,
  parseStage,
  reject,
  rejectRedirectEffect,
  isStreamCommand,
  unsupportedStreamCommand,
  type CommandArg,
  type ParseResult,
  type RejectCode,
  type ShellStream,
  type SimpleCommand,
  type SliceRange,
  type StageOp,
} from "./shellStreamModel";
import { useState, useEffect } from "preact/hooks";
import {
  rowsLanguage,
  rowsLanguageMismatch,
  shellOutputView,
  type FileOrigin,
  type OutputSegment,
  type ReadRange,
  type RowsSegment,
} from "./shellOutput";
import {
  assertValidParsedShellDocument,
  foldParsedShellUnit,
  loadParsedShellDocument,
  type ParsedShellCommand,
  type ParsedShellDocument,
  type ParsedShellHeredocRedirect,
  type ParsedShellRedirect,
  type ParsedShellUnit,
} from "./shellParser";
import {
  ownsWholeCommand,
  shellInvocations,
  type ShellInvocation,
} from "./shellCommandModel";
import { shellArgumentWords, shellDescriptors } from "./shellFdTable";
import { isFileWriteFlow, toolOutput } from "./contentFlow";
import { analyzeShellDocument } from "./shellSourceTree";

export type { RejectCode } from "./shellStreamModel";

// GNU Bash 5.3 Reference Manual, §§5.1–5.2 (Bourne Shell Variables and
// Bash Variables). The setup check also excludes the whole LC_* family.
const bashSpecialVariables = new Set([
  "BASH",
  "BASHOPTS",
  "BASHPID",
  "BASH_ALIASES",
  "BASH_ARGC",
  "BASH_ARGV",
  "BASH_ARGV0",
  "BASH_CMDS",
  "BASH_COMMAND",
  "BASH_COMPAT",
  "BASH_ENV",
  "BASH_EXECUTION_STRING",
  "BASH_LINENO",
  "BASH_LOADABLES_PATH",
  "BASH_MONOSECONDS",
  "BASH_REMATCH",
  "BASH_SOURCE",
  "BASH_SUBSHELL",
  "BASH_TRAPSIG",
  "BASH_VERSINFO",
  "BASH_VERSION",
  "BASH_XTRACEFD",
  "CDPATH",
  "CHILD_MAX",
  "COLUMNS",
  "COMPREPLY",
  "COMP_CWORD",
  "COMP_KEY",
  "COMP_LINE",
  "COMP_POINT",
  "COMP_TYPE",
  "COMP_WORDBREAKS",
  "COMP_WORDS",
  "COPROC",
  "DIRSTACK",
  "EMACS",
  "ENV",
  "EPOCHREALTIME",
  "EPOCHSECONDS",
  "EUID",
  "EXECIGNORE",
  "FCEDIT",
  "FIGNORE",
  "FUNCNAME",
  "FUNCNEST",
  "GLOBIGNORE",
  "GLOBSORT",
  "GROUPS",
  "HISTCMD",
  "HISTCONTROL",
  "HISTFILE",
  "HISTFILESIZE",
  "HISTIGNORE",
  "HISTSIZE",
  "HISTTIMEFORMAT",
  "HOME",
  "HOSTFILE",
  "HOSTNAME",
  "HOSTTYPE",
  "IFS",
  "IGNOREEOF",
  "INPUTRC",
  "INSIDE_EMACS",
  "LANG",
  "LC_ALL",
  "LC_COLLATE",
  "LC_CTYPE",
  "LC_MESSAGES",
  "LC_NUMERIC",
  "LC_TIME",
  "LINENO",
  "LINES",
  "MACHTYPE",
  "MAIL",
  "MAILCHECK",
  "MAILPATH",
  "MAPFILE",
  "OLDPWD",
  "OPTARG",
  "OPTERR",
  "OPTIND",
  "OSTYPE",
  "PATH",
  "PIPESTATUS",
  "POSIXLY_CORRECT",
  "PPID",
  "PROMPT_COMMAND",
  "PROMPT_DIRTRIM",
  "PS0",
  "PS1",
  "PS2",
  "PS3",
  "PS4",
  "PWD",
  "RANDOM",
  "READLINE_ARGUMENT",
  "READLINE_LINE",
  "READLINE_MARK",
  "READLINE_POINT",
  "REPLY",
  "SECONDS",
  "SHELL",
  "SHELLOPTS",
  "SHLVL",
  "SRANDOM",
  "TIMEFORMAT",
  "TMOUT",
  "TMPDIR",
  "UID",
  "_",
  "histchars",
]);

// Public types
// ---------------------------------------------------------------------------

export interface ShellSourceSpan {
  start: number;
  end: number;
  rawText: string;
}

export interface ShellHeredocWriteSemantic {
  kind: "write";
  command: string;
  output?: OutputSegment[];
}

export interface ShellOutputSemantic {
  kind: "output";
  command: string;
  output: OutputSegment[];
}

export type ShellSemantic = ShellOutputSemantic | ShellHeredocWriteSemantic;

export type ShellSemanticResult =
  | { ok: true; value: ShellSemantic }
  | { ok: false; code: RejectCode; reason: string };

// ---------------------------------------------------------------------------
type ShellAST =
  | { type: "simple"; command: SimpleCommand }
  | { type: "pipeline"; stages: SimpleCommand[] }
  | { type: "list"; op: "&&" | ";"; left: ShellAST; right: ShellAST }
  | { type: "unsupported"; reason: string };

// Layer 3: Classifier
// ---------------------------------------------------------------------------

function openFile(origin: FileOrigin): RowsSegment {
  return {
    kind: "rows",
    source: { kind: "file", origin, range: { type: "all" } },
    numbering: null,
  };
}

type IntervalRange = Exclude<SliceRange, { type: "tail-count" }>;
type LineInterval = { start: number; end: number | null };

function toInterval(range: IntervalRange): LineInterval {
  switch (range.type) {
    case "head":
      return { start: 1, end: range.count };
    case "tail":
      return { start: range.startLine, end: null };
    case "lines":
      return { start: range.start, end: range.end };
  }
}

function fromInterval({ start, end }: LineInterval): IntervalRange {
  if (end === null) return { type: "tail", startLine: start };
  if (start === 1) return { type: "head", count: end };
  return { type: "lines", start, end };
}

function applySlice(
  input: ReadRange,
  applied: SliceRange,
): ParseResult<ReadRange | "unchanged" | "unpositioned"> {
  if (
    input.type === "all" ||
    (input.type === "tail" && input.startLine === 1)
  ) {
    return { ok: true, value: applied };
  }

  const base = input.type === "tail-count" ? null : toInterval(input);
  const rowBound =
    input.type === "tail-count"
      ? input.count
      : base!.end === null
        ? Infinity
        : base!.end - base!.start + 1;
  const slice = applied.type === "tail-count" ? null : toInterval(applied);
  if (
    slice === null
      ? applied.type === "tail-count" && applied.count >= rowBound
      : slice.start === 1 && (slice.end === null || slice.end >= rowBound)
  ) {
    return { ok: true, value: "unchanged" };
  }

  if (input.type === "tail-count") {
    if (applied.type === "tail-count") {
      return {
        ok: true,
        value: {
          type: "tail-count",
          count: Math.min(input.count, applied.count),
        },
      };
    }
    return { ok: true, value: "unpositioned" };
  }
  if (applied.type === "tail-count") {
    return { ok: true, value: "unpositioned" };
  }

  const { start: baseStart, end: baseEnd } = toInterval(input);
  const { start: sliceStart, end: sliceEnd } = toInterval(applied);
  const offset = baseStart - 1;
  const start = offset + sliceStart;
  const end =
    sliceEnd === null
      ? baseEnd
      : Math.min(baseEnd ?? Infinity, offset + sliceEnd);
  if (
    !Number.isSafeInteger(start) ||
    (end !== null && !Number.isSafeInteger(end))
  ) {
    return reject(
      "unsafe_shell_syntax",
      "line range exceeds integer precision",
    );
  }
  if (end !== null && start > end) {
    return reject("unsafe_shell_syntax", "slice selects no lines of its input");
  }
  return { ok: true, value: fromInterval({ start, end }) };
}

function applyStage(
  stream: ShellStream,
  op: StageOp,
  rowBound: number,
): ParseResult<ShellStream> {
  const unchanged = { ok: true, value: stream } as const;
  switch (op.kind) {
    case "identity":
      return unchanged;
    case "slice": {
      if (stream.kind === "diff" || stream.numbering?.kind === "grep")
        return unchanged;

      const keepsFirstRow =
        op.range.type === "tail-count"
          ? op.range.count >= rowBound
          : toInterval(op.range).start === 1;
      const numbering =
        stream.numbering?.startsAtOne && !keepsFirstRow
          ? { ...stream.numbering, startsAtOne: false }
          : stream.numbering;
      const source = stream.source;
      if (source.kind === "unpositioned") {
        return { ok: true, value: { ...stream, numbering } };
      }
      const range = applySlice(source.range, op.range);
      if (!range.ok) return range;
      if (range.value === "unchanged") {
        return { ok: true, value: { ...stream, numbering } };
      }
      return {
        ok: true,
        value: {
          ...stream,
          numbering,
          source:
            range.value === "unpositioned"
              ? { kind: "unpositioned", language: rowsLanguage(source) }
              : { ...source, range: range.value },
        },
      };
    }
    case "number-lines": {
      if (stream.kind === "diff") return unchanged;
      if (stream.numbering?.kind === "grep") {
        return reject(
          "unsafe_shell_syntax",
          "nl numbering of search output is not supported",
        );
      }
      if (stream.numbering) {
        return reject(
          "unsafe_shell_syntax",
          "nested nl numbering is not supported",
        );
      }
      return {
        ok: true,
        value: {
          ...stream,
          numbering: {
            kind: "nl",
            startsAtOne: true,
            lastRowMayBeUnterminated: op.lastRowMayBeUnterminated,
            width: op.options.width ?? 6,
            separator: op.options.separator ?? "\t",
          },
        },
      };
    }
    case "search":
      if (stream.kind === "diff") {
        return reject(
          "unsafe_shell_syntax",
          "search over diff output is not supported",
        );
      }
      if (stream.numbering?.kind === "grep") {
        return reject(
          "unsafe_shell_syntax",
          "search over search output is not supported",
        );
      }
      if (stream.numbering) {
        return reject(
          "unsafe_shell_syntax",
          "search over nl-numbered output is not supported",
        );
      }
      if (!op.lineNumbers) {
        if (stream.source.kind === "unpositioned") return unchanged;
        return {
          ok: true,
          value: {
            ...stream,
            source: {
              kind: "unpositioned",
              language: rowsLanguage(stream.source),
            },
          },
        };
      }
      return {
        ok: true,
        value: {
          ...stream,
          numbering: {
            kind: "grep",
            context: op.context,
          },
        },
      };
    case "opaque":
      return stream.kind === "diff"
        ? unchanged
        : reject(
            "unsafe_shell_syntax",
            `${op.commandName} output is not planned`,
          );
  }
}

function buildPipelineStream(
  stages: SimpleCommand[],
  cdPath: string,
): ParseResult<ShellStream> {
  if (stages.length === 0) return reject("empty", "empty pipeline");
  const gitSource = (cmd: SimpleCommand) => classifyGitCommand(cmd, cdPath);
  let rowBound = Infinity;
  function applyPipelineStage(stream: ShellStream, op: StageOp) {
    const inputRowBound = rowBound;
    if (
      op.kind === "slice" &&
      stream.kind === "rows" &&
      stream.numbering?.kind !== "grep"
    ) {
      if (op.range.type === "tail-count") {
        rowBound = Math.min(rowBound, op.range.count);
      } else {
        const { start, end } = toInterval(op.range);
        if (start > rowBound) {
          return reject(
            "unsafe_shell_syntax",
            "slice selects no lines of its input",
          );
        }
        rowBound = Math.min(rowBound, end ?? Infinity) - (start - 1);
      }
    }
    return applyStage(stream, op, inputRowBound);
  }
  const first = parseStage(stages[0]!, "first", gitSource, cdPath);
  if (!first.ok) return first;
  const source = first.value;
  let stream: ShellStream;
  if (source.kind === "source") {
    stream = source.stream;
  } else {
    const rows = openFile({
      kind: "worktree",
      filePath: resolveAgainstCd(cdPath, source.operands[0]!),
    });
    let input = rows;
    if (source.operands.length > 1) {
      const language = rowsLanguage(rows.source);
      for (let index = 1; index < source.operands.length; index++) {
        const next = openFile({
          kind: "worktree",
          filePath: resolveAgainstCd(cdPath, source.operands[index]!),
        });
        const mismatch = rowsLanguageMismatch(
          language,
          rowsLanguage(next.source),
        );
        if (mismatch) return reject("unsupported_command", mismatch.reason);
      }
      input = { ...rows, source: { kind: "unpositioned", language } };
    }
    const opened = applyPipelineStage(input, source.op);
    if (!opened.ok) return opened;
    stream = opened.value;
  }
  for (let index = 1; index < stages.length; index++) {
    const parsed = parseStage(stages[index]!, "later", gitSource, cdPath);
    if (!parsed.ok) return parsed;
    if (parsed.value.kind !== "filter")
      throw new Error("Expected a pipeline filter");
    const next = applyPipelineStage(stream, parsed.value.op);
    if (!next.ok) return next;
    stream = next.value;
  }
  return { ok: true, value: stream };
}

function classifyPipeline(
  stages: SimpleCommand[],
  command: string,
  cdPath: string,
): ParseResult<ShellOutputSemantic> {
  const stream = buildPipelineStream(stages, cdPath);
  return stream.ok
    ? { ok: true, value: { kind: "output", command, output: [stream.value] } }
    : stream;
}

function resolveAgainstCd(
  cdPath: string,
  path: string,
  kind: "file" | "directory" = "file",
): string {
  const joined = path.startsWith("/") || !cdPath ? path : `${cdPath}/${path}`;
  const absolute = joined.startsWith("/");
  const parts: string[] = [];
  for (const part of joined.split("/")) {
    if (part === "" || part === ".") continue;
    // Logical cd collapses .., but file operands may cross symlinks.
    if (kind === "directory" && part === "..") {
      const previous = parts.at(-1);
      if (previous !== undefined && previous !== "..") {
        parts.pop();
        continue;
      }
      if (absolute) continue;
    }
    parts.push(part);
  }
  return (absolute ? "/" : "") + parts.join("/");
}

function isGitObjectRead(segment: OutputSegment): boolean {
  return (
    segment.kind === "rows" &&
    segment.source.kind === "file" &&
    segment.source.origin.kind === "git-object" &&
    segment.numbering?.kind !== "grep"
  );
}

function classifyGenericList(
  document: ParsedShellDocument,
  ast: ShellAST,
  originalCommand: string,
  cwd: string,
): ShellSemanticResult {
  const members: SimpleCommand[][] = [];
  const pending = [ast];
  while (pending.length > 0) {
    const node = pending.pop()!;
    if (node.type === "list") {
      pending.push(node.right, node.left);
    } else if (node.type === "simple") {
      members.push([node.command]);
    } else if (node.type === "pipeline") {
      members.push(node.stages);
    } else {
      return reject("unsafe_shell_syntax", "unsupported list structure");
    }
  }

  const isCd = (member: SimpleCommand[]) =>
    member.length === 1 && member[0]!.name === "cd";
  const singleMember = members.filter((member) => !isCd(member)).length === 1;
  let cdPath = cwd;
  let singleResult: ShellSemanticResult | undefined;
  const output: OutputSegment[] = [];

  for (const member of members) {
    const cmd = member[0]!;
    if (isCd(member)) {
      const parsed = parseCdArgs(cmd);
      if (!parsed.ok) return parsed;
      cdPath = resolveAgainstCd(cdPath, parsed.value, "directory");
      continue;
    }

    if (singleMember) {
      const result = classifyPipeline(member, originalCommand, cdPath);
      if (!result.ok) return result;
      const value = result.value;
      if (isGitObjectRead(value.output[0]!)) {
        return reject(
          "unsafe_shell_syntax",
          "git object paths are not relative to cd",
        );
      }
      singleResult = result;
      continue;
    }

    let memberOutput: OutputSegment[];
    if (member.length === 1 && !isStreamCommand(cmd.name)) {
      const result = classifyStepListMember(document, cmd, cdPath);
      if (!result.ok) return result;
      memberOutput = result.value;
    } else {
      const result = classifyPipeline(member, originalCommand, cdPath);
      if (!result.ok) return result;
      if (result.value.output[0]!.kind === "diff") {
        return reject(
          "unsupported_command",
          "diff output cannot be combined with other list output",
        );
      }
      memberOutput = result.value.output;
    }

    output.push(...memberOutput);
  }

  if (singleResult) return singleResult;

  if (!output.some((s) => s.kind === "rows")) {
    return reject(
      "unsupported_command",
      "list must contain at least one file-content or search command",
    );
  }

  return {
    ok: true,
    value: {
      kind: "output",
      command: originalCommand,
      output,
    },
  };
}

function isPlainGitRevision(revision: string): boolean {
  const ref = revision.split(/[~^]/, 1)[0]!;
  const ancestry = revision.slice(ref.length);
  return (
    ref !== "@" &&
    !ref.includes("@{") &&
    !ref.endsWith(".") &&
    !/[^!-~\u0080-\u{10ffff}]|[:?*[\\]/u.test(ref) &&
    ref
      .split("/")
      .every(
        (part) =>
          part.length > 0 && !part.startsWith(".") && !part.endsWith(".lock"),
      ) &&
    /^(?:[~^]\d+)*$/u.test(ancestry)
  );
}

function classifyGitCommand(
  cmd: SimpleCommand,
  cdPath: string,
): ParseResult<ShellStream> {
  const valueArgs = cmd.args.filter((a) => a.kind === "value");
  const subcommand = valueArgs[0]?.text;

  if (!subcommand)
    return reject("unsupported_command", "bare git without subcommand");

  if (subcommand === "diff") {
    return {
      ok: true,
      value: { kind: "diff" },
    };
  }

  if (subcommand === "show") {
    const showArgs = valueArgs.slice(1);
    const colonArg = showArgs.find((a) => a.text.includes(":"));
    if (colonArg && showArgs.length > 1) {
      return reject(
        "multiple_paths",
        "git show object reads require exactly one object operand",
      );
    }
    const marker = cmd.args.findIndex(
      (arg) => arg.text === "--" || arg.text === "--end-of-options",
    );
    if (
      (colonArg && (cmd.args.length !== 2 || cmd.args[0]?.text !== "show")) ||
      (marker !== -1 &&
        cmd.args.slice(marker + 1).some((arg) => arg.text.includes(":")))
    ) {
      return reject(
        "unsupported_option",
        "git show object reads do not support options or operand separators",
      );
    }
    if (colonArg) {
      const colonIdx = colonArg.text.indexOf(":");
      const revision = colonArg.text.slice(0, colonIdx);
      const filePath = colonArg.text.slice(colonIdx + 1);
      if (cdPath && (filePath.startsWith("./") || filePath.startsWith("../"))) {
        return reject(
          "unsafe_shell_syntax",
          "cwd-relative git object paths under cd are not supported",
        );
      }
      const validPath =
        filePath === ""
          ? revision === "HEAD"
          : !/^[!(]|[\^*?[]/.test(filePath) &&
            filePath.split("/").every((part) => part !== "" && part !== ".");
      if (
        colonArg.text.includes("..") ||
        (revision !== "" && !isPlainGitRevision(revision)) ||
        (revision === "" && /^[0-3]:/.test(filePath)) ||
        !validPath
      ) {
        return reject(
          "unsupported_command",
          "unsupported git show object specification",
        );
      }
      return {
        ok: true,
        value: openFile({ kind: "git-object", filePath }),
      };
    }
    return {
      ok: true,
      value: { kind: "diff" },
    };
  }

  if (subcommand === "log") {
    const flags = cmd.args.filter((a) => a.kind === "flag").map((a) => a.text);
    if (flags.includes("-p") || flags.includes("--patch")) {
      return {
        ok: true,
        value: { kind: "diff" },
      };
    }
    return reject(
      "unsupported_command",
      "git log without -p/--patch is not diff-producing",
    );
  }

  return reject(
    "unsupported_command",
    `unsupported git subcommand: ${subcommand}`,
  );
}

function commandForId(
  document: ParsedShellDocument,
  commandId: number,
): ParsedShellCommand {
  return document.commands[commandId]!;
}

function redirectForId(
  document: ParsedShellDocument,
  redirectId: number,
): ParsedShellRedirect {
  return document.redirects[redirectId]!;
}

function adaptCommand(
  document: ParsedShellDocument,
  commandId: number,
): SimpleCommand | null {
  const command = commandForId(document, commandId);
  if (command.assignments.length > 0 || command.name.kind !== "literal")
    return null;
  const redirects = command.redirectIds.map((id) =>
    redirectForId(document, id),
  );
  const args: CommandArg[] = [];
  for (const word of shellArgumentWords(command.arguments, redirects)) {
    if (word.kind !== "literal") return null;
    args.push({
      kind: word.value.startsWith("-") ? "flag" : "value",
      text: word.value,
    });
  }
  return {
    commandId,
    name: basename(command.name.value),
    literalName: command.name.value,
    args,
    redirects,
  };
}

function directCommandId(unit: ParsedShellUnit): number | null {
  if (unit.kind === "command") return unit.commandId;
  if (unit.kind === "redirected_statement" && unit.body.kind === "command")
    return unit.body.commandId;
  return null;
}

function directCommand(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
): SimpleCommand | null {
  const commandId = directCommandId(unit);
  return commandId === null ? null : adaptCommand(document, commandId);
}

function listAST(children: readonly ShellAST[], op: "&&" | ";"): ShellAST {
  if (children.length === 0)
    return { type: "unsupported", reason: "empty command list" };
  let result = children[0]!;
  for (let i = 1; i < children.length; i++)
    result = {
      type: "list",
      op,
      left: result,
      right: children[i]!,
    };
  return result;
}

function flattenAndUnits(unit: ParsedShellUnit): ParsedShellUnit[] | null {
  const pending = [unit];
  const flattened: ParsedShellUnit[] = [];
  while (pending.length > 0) {
    const current = pending.pop()!;
    if (current.kind === "assignments" || directCommandId(current) !== null) {
      flattened.push(current);
      continue;
    }
    if (
      current.kind !== "list" ||
      current.operators.length !== current.children.length - 1 ||
      current.operators.some((operator) => operator.kind !== "and")
    )
      return null;
    for (let index = current.children.length - 1; index >= 0; index--)
      pending.push(current.children[index]!);
  }
  return flattened;
}

function adaptUnit(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
): ShellAST {
  return foldParsedShellUnit<ShellAST>(unit, (current, children) =>
    adaptUnitFromChildren(document, current, children),
  );
}

function adaptUnitFromChildren(
  document: ParsedShellDocument,
  unit: ParsedShellUnit,
  children: readonly ShellAST[],
): ShellAST {
  if (unit.kind === "command") {
    const command = adaptCommand(document, unit.commandId);
    return command === null
      ? { type: "unsupported", reason: "nonliteral command" }
      : { type: "simple", command };
  }

  if (unit.kind === "redirected_statement") {
    return children[0]!;
  }

  if (unit.kind === "pipeline") {
    if (
      unit.operators.length !== unit.children.length - 1 ||
      unit.operators.some((operator) => operator.kind !== "pipe")
    )
      return { type: "unsupported", reason: "unsupported pipeline operator" };
    const stages: SimpleCommand[] = [];
    for (const [index, child] of children.entries()) {
      if (
        child.type !== "simple" ||
        directCommandId(unit.children[index]!) === null
      )
        return { type: "unsupported", reason: "unsupported pipeline stage" };
      stages.push(child.command);
    }
    return { type: "pipeline", stages };
  }

  if (unit.kind === "list") {
    if (
      unit.operators.length !== unit.children.length - 1 ||
      unit.operators.some((operator) => operator.kind !== "and")
    )
      return { type: "unsupported", reason: "unsupported list structure" };
    return listAST(children, "&&");
  }

  if (unit.kind === "program") {
    if (unit.children.length === 0)
      return { type: "unsupported", reason: "empty command list" };
    if (unit.boundaries.length !== unit.children.length - 1)
      return { type: "unsupported", reason: "malformed program boundaries" };
    if (
      unit.boundaries.some(
        (boundary) =>
          boundary.kind !== "newline" && boundary.kind !== "semicolon",
      )
    )
      return { type: "unsupported", reason: "unsupported program boundary" };
    return unit.children.length === 1 ? children[0]! : listAST(children, ";");
  }

  if (unit.kind === "assignments")
    return { type: "unsupported", reason: "assignment" };
  return { type: "unsupported", reason: "opaque shell unit" };
}

function parseCdArgs(command: SimpleCommand): ParseResult<string> {
  for (const { kind, text } of command.args) {
    if (kind === "flag") {
      return reject("unsupported_option", `unsupported cd option ${text}`);
    }
  }
  const [target, extra] = command.args;
  if (!target?.text) {
    return reject("unsafe_shell_syntax", "cd target must be a literal path");
  }
  if (extra) {
    return reject("multiple_paths", `unexpected cd operand ${extra.text}`);
  }
  if (command.redirects.length > 0) {
    return reject(
      "unsafe_shell_syntax",
      `unsupported cd redirection ${command.redirects[0]!.operator}`,
    );
  }
  return { ok: true, value: target.text };
}

function oneEligibleInvocation(
  document: ParsedShellDocument,
): ShellInvocation | null {
  if (document.program.children.length !== 1) return null;
  const soleCommand = directCommandId(document.program.children[0]!);
  if (
    soleCommand === null ||
    commandForId(document, soleCommand).assignments.length > 0
  )
    return null;
  return (
    shellInvocations(document).find(
      (invocation) =>
        invocation.interpreter.language === "bash" &&
        invocation.commandId === soleCommand,
    ) ?? null
  );
}

type HeredocWriteContext = {
  stepsByUnit: readonly (readonly ParsedShellUnit[] | null)[];
  trailing: readonly ParsedShellUnit[];
};

function withoutBareTerminalColonNoop(
  document: ParsedShellDocument,
): Pick<
  Extract<ParsedShellUnit, { kind: "program" }>,
  "children" | "boundaries"
> | null {
  const { children, boundaries } = document.program;
  if (children.length < 2 || boundaries.length !== children.length) return null;
  const colonUnit = children.at(-1);
  const beforeColon = boundaries.at(-2);
  const terminal = boundaries.at(-1);
  if (
    colonUnit === undefined ||
    beforeColon === undefined ||
    terminal === undefined ||
    colonUnit.kind !== "command" ||
    (beforeColon.kind !== "newline" && beforeColon.kind !== "semicolon") ||
    beforeColon.span.end !== colonUnit.span.start ||
    terminal.kind !== "semicolon" ||
    terminal.text !== ";" ||
    terminal.span.start !== colonUnit.span.end
  )
    return null;
  const command = document.commands[colonUnit.commandId]!;
  if (
    command.name.kind !== "literal" ||
    command.name.value !== ":" ||
    command.assignments.length !== 0 ||
    command.arguments.length !== 0 ||
    command.redirectIds.length !== 0
  )
    return null;
  return {
    children: children.slice(0, -1),
    boundaries: boundaries.slice(0, -2),
  };
}

function heredocWriteContext(
  document: ParsedShellDocument,
  heredocs: readonly ParsedShellHeredocRedirect[],
): HeredocWriteContext | null {
  const suffixless = withoutBareTerminalColonNoop(document);
  const { children, boundaries } = suffixless ?? document.program;
  if (boundaries.length !== children.length - 1) return null;
  if (
    boundaries.some(
      (boundary) =>
        boundary.kind !== "newline" && boundary.kind !== "semicolon",
    )
  )
    return null;
  const stepsByUnit: (ParsedShellUnit[] | null)[] = [];
  let nextWriter = 0;
  for (const [index, unit] of children.entries()) {
    const { ownerId } = heredocs[nextWriter]!;
    if (commandForId(document, ownerId).span.start >= unit.span.end) {
      stepsByUnit.push(flattenAndUnits(unit));
      continue;
    }
    const body = unit.kind === "redirected_statement" ? unit.body : unit;
    const steps = flattenAndUnits(body);
    const owner = steps?.at(-1);
    if (
      steps === null ||
      owner === undefined ||
      directCommandId(owner) !== ownerId
    )
      return null;
    stepsByUnit.push(steps);
    nextWriter++;
    if (nextWriter === heredocs.length)
      return { stepsByUnit, trailing: children.slice(index + 1) };
  }
  return null;
}

function trailingHeredocWriteOutput(
  document: ParsedShellDocument,
  units: readonly ParsedShellUnit[],
  filePaths: ReadonlySet<string>,
  cdPath: string,
): OutputSegment[] {
  if (units.length !== 1) return [];
  const unit = units[0]!;
  if (unit.kind === "list") {
    if (
      unit.children.length !== 2 ||
      unit.operators.length !== 1 ||
      unit.operators[0]!.kind !== "and"
    )
      return [];
    const commands = unit.children.map((child) =>
      directCommand(document, child),
    );
    if (commands.some((command) => command === null)) return [];
    const readback = parseLsReadbackCommands(
      commands as SimpleCommand[],
      cdPath,
    );
    return readback?.ok && filePaths.has(readback.value.filePath)
      ? structuredReadbackOutput(readback.value)
      : [];
  }
  return [];
}

function isMkdirSetup(command: SimpleCommand): boolean {
  return (
    command.name === "mkdir" &&
    command.args.length === 2 &&
    command.args[0]!.kind === "flag" &&
    command.args[0]!.text === "-p" &&
    command.args[1]!.kind === "value" &&
    command.redirects.length === 0
  );
}

function parseLsReadbackCommands(
  commands: readonly SimpleCommand[],
  cdPath: string,
): ParseResult<{ filePath: string; sedStart: number; sedEnd: number }> | null {
  if (commands.length !== 2) return null;
  const ls = commands[0]!;
  const sed = commands[1]!;
  if (
    ls.name !== "ls" ||
    ls.args.length !== 2 ||
    ls.args[0]!.kind !== "flag" ||
    ls.args[0]!.text !== "-l" ||
    ls.args[1]!.kind !== "value" ||
    ls.redirects.length > 0 ||
    sed.name !== "sed" ||
    sed.redirects.length > 0
  )
    return null;
  const parsed = parseSedArgs(sed, true);
  if (!parsed.ok) return parsed;
  const filePath = resolveAgainstCd(cdPath, ls.args[1]!.text);
  if (filePath !== resolveAgainstCd(cdPath, parsed.value.filePath!))
    return null;
  return {
    ok: true,
    value: { filePath, sedStart: parsed.value.start, sedEnd: parsed.value.end },
  };
}

function structuredReadbackOutput(readback: {
  filePath: string;
  sedStart: number;
  sedEnd: number;
}): OutputSegment[] {
  return [
    { kind: "summary-line" },
    {
      kind: "rows",
      source: {
        kind: "file",
        origin: { kind: "worktree", filePath: readback.filePath },
        range: {
          type: "lines",
          start: readback.sedStart,
          end: readback.sedEnd,
        },
      },
      numbering: null,
    },
  ];
}

function classifyLsReadbackAST(
  ast: ShellAST,
  originalCommand: string,
  cwd: string,
): ShellSemanticResult | null {
  if (
    ast.type !== "list" ||
    ast.op !== "&&" ||
    ast.left.type !== "simple" ||
    ast.right.type !== "simple"
  )
    return null;
  const readback = parseLsReadbackCommands(
    [ast.left.command, ast.right.command],
    cwd,
  );
  if (readback === null || !readback.ok) return readback;
  return {
    ok: true,
    value: {
      kind: "output",
      command: originalCommand,
      output: structuredReadbackOutput(readback.value),
    },
  };
}

function classifyHeredocWrite(
  document: ParsedShellDocument,
  heredocs: readonly ParsedShellHeredocRedirect[],
  originalCommand: string,
  cwd: string,
): ShellSemanticResult {
  let cdPath = cwd;
  const writerDirectories = new Map(
    heredocs.map(({ ownerId }) => [ownerId, cwd]),
  );
  const directoryFor = (commandId: number) =>
    writerDirectories.get(commandId) ?? cdPath;
  const descriptors = shellDescriptors(document, toolOutput, directoryFor);
  if (heredocs.some(({ ownerId }) => descriptors.hasOutgoingPipe(ownerId)))
    return reject("unsupported_command", "unsupported heredoc command");
  const context = heredocWriteContext(document, heredocs);
  function validateSetup(stepsByUnit: HeredocWriteContext["stepsByUnit"]) {
    const rejectSetup = () =>
      reject(
        "invalid_heredoc",
        "only leading setup commands are supported before a heredoc write",
      );
    for (const steps of stepsByUnit) {
      if (steps === null) return rejectSetup();
      for (const step of steps) {
        if (step.kind === "assignments") {
          if (
            step.assignments.some(
              ({ name, nameKind, operator, value }) =>
                operator !== "=" ||
                nameKind !== "identifier" ||
                bashSpecialVariables.has(name) ||
                name.startsWith("LC_") ||
                (value !== null && value.kind !== "literal"),
            )
          )
            return rejectSetup();
          continue;
        }
        const commandId = directCommandId(step);
        if (commandId !== null && writerDirectories.has(commandId)) {
          writerDirectories.set(commandId, cdPath);
          continue;
        }
        const command = directCommand(document, step);
        if (command?.literalName === "cd") {
          const parsed = parseCdArgs(command);
          if (!parsed.ok) return parsed;
          cdPath = resolveAgainstCd(cdPath, parsed.value, "directory");
        } else if (command === null || !isMkdirSetup(command)) {
          return rejectSetup();
        }
      }
    }
    return null;
  }

  const setupRejection = context && validateSetup(context.stepsByUnit);
  const sources = analyzeShellDocument(
    document,
    toolOutput,
    descriptors.forCommand,
  ).sources.filter(({ origin }) => origin.construct === "heredoc-body");
  if (sources.some(({ sinks }) => !isFileWriteFlow(sinks)))
    return reject("unsupported_command", "unsupported heredoc command");

  if (context === null)
    return reject("unsafe_shell_syntax", "unsupported heredoc structure");
  if (setupRejection) return setupRejection;

  let echoes = false;
  const filePaths = new Set<string>();
  for (const [index, { ownerId }] of heredocs.entries()) {
    for (const sink of sources[index]!.sinks) {
      if (sink.kind === "tool-output") echoes = true;
      if (sink.kind === "file")
        filePaths.add(resolveAgainstCd(directoryFor(ownerId), sink.path));
    }
  }

  const hasSubstitution = (word: ParsedShellCommand["name"] | null) =>
    word?.kind === "nonliteral" &&
    (word.nodeTypes.includes("command_substitution") ||
      word.nodeTypes.includes("process_substitution"));
  for (const { ownerId } of heredocs) {
    const writer = commandForId(document, ownerId);
    if (
      writer.arguments.some(({ word }) => hasSubstitution(word)) ||
      writer.redirectIds.some((id) => {
        const redirect = redirectForId(document, id);
        switch (redirect.kind) {
          case "file":
            return hasSubstitution(redirect.destination);
          case "herestring":
            return hasSubstitution(redirect.value);
          case "heredoc":
            return redirect.header.arguments.some(({ word }) =>
              hasSubstitution(word),
            );
        }
      })
    )
      return reject(
        "unsupported_command",
        "command substitution in a heredoc writer",
      );
  }
  if (
    heredocs.some(
      ({ delimiter }, index) =>
        !delimiter.quoted && /[$`\\]/.test(sources[index]!.value.text),
    )
  )
    return reject(
      "unsupported_command",
      "unquoted heredoc body is not literal",
    );

  const output = echoes
    ? []
    : trailingHeredocWriteOutput(document, context.trailing, filePaths, cdPath);
  return {
    ok: true,
    value: {
      kind: "write",
      command: originalCommand,
      output: output.length > 0 ? output : undefined,
    },
  };
}

async function classifyInlineInvocation(
  document: ParsedShellDocument,
  invocation: ShellInvocation,
  originalCommand: string,
  cwd: string,
): Promise<ShellSemanticResult> {
  const command = commandForId(document, invocation.commandId);
  const wrapperRejection = rejectRedirectEffect(
    {
      name:
        invocation.prefix.kind === "env"
          ? "env"
          : invocation.interpreter.basename,
      redirects: command.redirectIds.map((id) => redirectForId(document, id)),
    },
    cwd,
  );
  const child = await loadParsedShellDocument(invocation.payload.text);
  if (!child.ok)
    return reject(
      "unsupported_command",
      "shell wrapper payload failed to parse",
    );
  return classifyNormalizedDocument(
    child.document,
    originalCommand,
    cwd,
    false,
    wrapperRejection,
  );
}

function classifyNormalizedAST(
  document: ParsedShellDocument,
  ast: ShellAST,
  originalCommand: string,
  cwd: string,
  wrapperRejection: ReturnType<typeof rejectRedirectEffect>,
): ShellSemanticResult {
  if (ast.type === "unsupported")
    return reject("unsupported_command", ast.reason);
  if (ast.type === "simple") {
    const name = ast.command.name;
    if (!name) return reject("empty", "empty command");
    if (isStreamCommand(name)) {
      return (
        wrapperRejection ??
        classifyPipeline([ast.command], originalCommand, cwd)
      );
    }
    return unsupportedStreamCommand();
  }
  if (ast.type === "pipeline")
    return (
      wrapperRejection ?? classifyPipeline(ast.stages, originalCommand, cwd)
    );
  return (
    classifyLsReadbackAST(ast, originalCommand, cwd) ??
    wrapperRejection ??
    classifyGenericList(document, ast, originalCommand, cwd)
  );
}

async function classifyNormalizedDocument(
  document: ParsedShellDocument,
  originalCommand: string,
  cwd: string,
  allowWholeCommand: boolean,
  wrapperRejection: ReturnType<typeof rejectRedirectEffect> = null,
): Promise<ShellSemanticResult> {
  // An inline wrapper requires a sole command with only file redirects.
  const heredocs = document.redirects.filter(
    (redirect) => redirect.kind === "heredoc",
  );
  if (heredocs.length > 0)
    return classifyHeredocWrite(document, heredocs, originalCommand, cwd);
  assertValidParsedShellDocument(document);
  const invocation = allowWholeCommand ? oneEligibleInvocation(document) : null;
  if (invocation !== null) {
    if (!ownsWholeCommand(document, invocation))
      return reject(
        "unsupported_command",
        "unsupported shell wrapper structure",
      );
    return classifyInlineInvocation(document, invocation, originalCommand, cwd);
  }
  return classifyNormalizedAST(
    document,
    adaptUnit(document, document.program),
    originalCommand,
    cwd,
    wrapperRejection,
  );
}

// OpenCode environment/path.ts interprets rooted local, workspace and machine
// qualifiers when the machines flag is enabled. The frontend lacks that context.
function isOpenCodeEnvironmentPath(path: string): boolean {
  const colon = path.indexOf(":");
  if (colon <= 1) return false;
  const prefix = path.slice(0, colon);
  const target = path.slice(colon + 1);
  if (target.startsWith("//")) return false;
  const machine = prefix !== "local" && /^[a-z][a-z0-9-]{1,62}$/.test(prefix);
  if (machine && /^(?:[A-Za-z]:[\\/]|\\)/.test(target)) return true;
  return (
    (prefix === "local" || /^wrk_[A-Za-z0-9_-]+$/.test(prefix) || machine) &&
    (target.startsWith("/") || target.startsWith("~"))
  );
}

/**
 * A tool that starts each call in its workdir or in the agent's session cwd.
 * An absent start means the shell's starting directory is unknown.
 */
export type ShellStart = {
  readonly agentCwd: string | undefined;
  readonly workdir: string | undefined;
};

export function shellStartDirectory(
  start: ShellStart | undefined,
): ParseResult<string> {
  if (start === undefined) return { ok: true, value: "" };
  const { agentCwd, workdir = "" } = start;
  if (agentCwd !== undefined && !agentCwd.startsWith("/"))
    throw new Error("Shell agent cwd must be absolute");

  // OpenCode expands only these home-relative forms before launching the shell.
  if (workdir === "~" || workdir.startsWith("~/"))
    return reject(
      "unsafe_shell_syntax",
      "working directory needs the agent home",
    );

  if (isOpenCodeEnvironmentPath(workdir))
    return reject(
      "unsafe_shell_syntax",
      "working directory names an environment",
    );

  return {
    ok: true,
    value: resolveAgainstCd(agentCwd ?? "", workdir, "directory"),
  };
}

export async function parseShellSemantic(
  command: string,
  start?: ShellStart,
): Promise<ShellSemanticResult> {
  if (!command.trim()) return reject("empty", "empty command");
  const cwd = shellStartDirectory(start);
  if (!cwd.ok) return cwd;
  const parsed = await loadParsedShellDocument(command);
  if (!parsed.ok) {
    if (parsed.reason === "invalid_heredoc")
      return reject(
        "invalid_heredoc",
        "shell parser rejected heredoc: " + parsed.issue,
      );
    if (parsed.reason === "unsafe_shell_syntax")
      return reject(
        "unsafe_shell_syntax",
        "shell parser rejected syntax: " + parsed.issue,
      );
    return reject("unsafe_shell_syntax", "shell parser initialization failed");
  }
  const result = await classifyNormalizedDocument(
    parsed.document,
    command,
    cwd.value,
    true,
  );
  if (result.ok && result.value.output) {
    const view = shellOutputView(result.value.output);
    if (!view.ok) return reject("unsupported_command", view.reason);
  }
  return result;
}

export function useShellSemantic(
  command: string | null,
  start?: ShellStart,
): ShellSemanticResult | null {
  const hasStart = start !== undefined;
  const agentCwd = start?.agentCwd;
  const workdir = start?.workdir;
  const [state, setState] = useState<{
    command: string | null;
    hasStart: boolean;
    agentCwd: string | undefined;
    workdir: string | undefined;
    result: ShellSemanticResult | null;
  }>({
    command: null,
    hasStart: false,
    agentCwd: undefined,
    workdir: undefined,
    result: null,
  });

  useEffect(() => {
    const key = { command, hasStart, agentCwd, workdir };
    setState({ ...key, result: null });
    if (command === null) return;

    let active = true;
    void parseShellSemantic(
      command,
      hasStart ? { agentCwd, workdir } : undefined,
    ).then(
      (result) => {
        if (active) setState({ ...key, result });
      },
      () => {
        if (active) setState({ ...key, result: null });
      },
    );
    return () => {
      active = false;
    };
  }, [command, hasStart, agentCwd, workdir]);

  return state.command === command &&
    state.hasStart === hasStart &&
    state.agentCwd === agentCwd &&
    state.workdir === workdir
    ? state.result
    : null;
}
