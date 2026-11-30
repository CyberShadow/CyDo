import type { OutputSegment, ReadRange, RowsSegment } from "./shellOutput";
import type { ParsedShellCommand, ParsedShellRedirect } from "./shellParser";
import {
  redirectEffect,
  resolveOutputPath,
  type shellArgumentWords,
} from "./shellFdTable";

export type RejectCode =
  | "empty"
  | "unterminated_quote"
  | "unsafe_shell_syntax"
  | "unsupported_command"
  | "unsupported_option"
  | "missing_path"
  | "multiple_paths"
  | "redirection_on_read"
  | "variable_path"
  | "invalid_range"
  | "invalid_heredoc";

export type SimpleCommand = {
  name: string | null;
  literalName: string;
  args: CommandArg[];
  redirects: ParsedShellRedirect[];
};

export type CommandArg =
  | { kind: "flag"; text: string }
  | { kind: "value"; text: string };

export function reject(
  code: RejectCode,
  reason: string,
): {
  ok: false;
  code: RejectCode;
  reason: string;
} {
  return { ok: false, code, reason };
}

export function basename(value: string): string {
  const parts = value.split("/");
  return parts[parts.length - 1] ?? value;
}

const STREAM_COMMANDS = new Set<string>([
  "cat",
  "nl",
  "sed",
  "head",
  "tail",
  "grep",
  "rg",
  "git",
  "diff",
]);

export function isStreamCommand(name: string | null): boolean {
  return name !== null && STREAM_COMMANDS.has(name);
}

export function unsupportedStreamCommand(): ReturnType<typeof reject> {
  return reject(
    "unsupported_command",
    "only cat, nl, sed, head, tail, git, diff, and interpreters are recognized",
  );
}

const OPAQUE_TRANSFORM_COMMANDS = new Set<string>([
  "wc",
  "tr",
  "cut",
  "sort",
  "uniq",
  "column",
  "yes",
  "printf",
  "xargs",
]);

type NlOptions = {
  width?: number;
  separator?: string;
};
export type SliceRange = Exclude<ReadRange, { type: "all" }>;
export type ShellStream = RowsSegment | { kind: "diff" };

export type StageOp =
  | { kind: "identity" }
  | { kind: "slice"; range: SliceRange }
  | {
      kind: "number-lines";
      options: NlOptions;
      lastRowMayBeUnterminated: boolean;
    }
  | { kind: "search"; lineNumbers: boolean; context: boolean }
  | { kind: "opaque"; commandName: string };

type FilterStage = {
  kind: "filter";
  // A null operand reads stdin. An empty list reads stdin implicitly.
  operands: (string | null)[];
  op: StageOp;
  writes?: Exclude<
    ReturnType<typeof resolveOutputPath>,
    { kind: "unsupported-device" | "unsupported-directory" }
  >[];
};

type ParsedStage = { kind: "source"; stream: ShellStream } | FilterStage;

export type ParseResult<T> =
  | { ok: true; value: T }
  | { ok: false; code: RejectCode; reason: string };

function isFileOperand(text: string): boolean {
  return text.length > 0 && text !== "-";
}

function parsePositiveDecimal(text: string): number | undefined {
  if (!/^\d+$/.test(text)) return undefined;
  const number = Number(text);
  return Number.isSafeInteger(number) && number > 0 ? number : undefined;
}

export function parseCatOrTeeStage(
  executable: string,
  args: (string | null)[],
  cwd: string,
): ParseResult<FilterStage> | null {
  switch (executable) {
    case "cat": {
      const operands: (string | null)[] = [];
      let options = true;
      let numberLines = false;
      for (const arg of args) {
        if (arg === null) return reject("variable_path", "dynamic cat operand");
        if (arg === "-") {
          operands.push(null);
        } else if (options && arg === "--") {
          options = false;
        } else if (options && arg.startsWith("-")) {
          if (arg !== "-n" && arg !== "--number")
            return reject(
              "unsupported_option",
              `unsupported cat option ${arg}`,
            );
          numberLines = true;
        } else if (arg.length === 0) {
          return reject("missing_path", 'invalid cat file operand ""');
        } else {
          operands.push(arg);
        }
      }
      return {
        ok: true,
        value: {
          kind: "filter",
          operands,
          op: numberLines
            ? {
                kind: "number-lines",
                options: {},
                lastRowMayBeUnterminated: true,
              }
            : { kind: "identity" },
        },
      };
    }
    case "tee": {
      let mode: "overwrite" | "append" = "overwrite";
      let options = true;
      const paths: (string | null)[] = [];
      for (const arg of args) {
        if (options && arg === "--") {
          options = false;
        } else if (options && (arg === "-a" || arg === "--append")) {
          mode = "append";
        } else if (
          options &&
          arg !== null &&
          arg.startsWith("-") &&
          arg !== "-"
        ) {
          return reject("unsupported_option", `unsupported tee option ${arg}`);
        } else {
          paths.push(arg);
        }
      }
      const writes: NonNullable<FilterStage["writes"]> = [];
      for (const path of paths) {
        const target =
          path === null
            ? ({ kind: "unknown" } as const)
            : resolveOutputPath(path, mode, cwd);
        if (target.kind === "unsupported-directory") {
          return reject(
            "unsupported_command",
            "unsupported tee directory operand",
          );
        }
        if (target.kind === "unsupported-device") {
          return reject(
            "unsupported_command",
            "unsupported tee device operand",
          );
        }
        writes.push(target);
      }
      return {
        ok: true,
        value: {
          kind: "filter",
          operands: [],
          op: { kind: "identity" },
          writes,
        },
      };
    }
    default:
      return null;
  }
}

function parseLineCountArgs(
  cmd: SimpleCommand,
  requireFile: boolean,
  tool: "head" | "tail",
): ParseResult<{
  count: number | undefined;
  fromStart: boolean;
  filePath?: string;
}> {
  let count: number | undefined;
  let fromStart = false;
  let filePath: string | undefined;
  let options = true;

  for (let i = 0; i < cmd.args.length; i++) {
    const { text, kind } = cmd.args[i]!;
    if (options && text === "--") {
      options = false;
      continue;
    }
    if (!options || kind === "value") {
      if (!isFileOperand(text)) {
        return reject(
          "missing_path",
          `invalid ${tool} file operand ${JSON.stringify(text)}`,
        );
      }
      if (filePath !== undefined) {
        return reject(
          "multiple_paths",
          `unexpected ${tool} file operand ${text}`,
        );
      }
      filePath = text;
      continue;
    }

    const legacy = i === 0 ? /^-(\d+)$/.exec(text) : null;
    let numberText: string | undefined;
    if (legacy) {
      numberText = legacy[1]!;
    } else if (text === "-n") {
      numberText = cmd.args[++i]?.text;
      if (numberText === undefined) {
        return reject("unsupported_option", `${tool} -n requires a line count`);
      }
    } else if (text.startsWith("-n")) {
      numberText = text.slice(2);
    }
    if (numberText === undefined) {
      return reject("unsupported_option", `unsupported ${tool} option ${text}`);
    }
    if (count !== undefined) {
      return reject(
        "unsupported_option",
        `unexpected ${tool} line count option ${text}`,
      );
    }
    const plus = numberText.startsWith("+");
    count = parsePositiveDecimal(plus ? numberText.slice(1) : numberText);
    if (count === undefined) {
      return reject(
        "unsupported_option",
        `${tool} line count must be a positive safe decimal integer: ${JSON.stringify(text === "-n" ? numberText : text)}`,
      );
    }
    fromStart = tool === "tail" && plus;
  }

  if (requireFile && filePath === undefined) {
    return reject("missing_path", "expected one file path");
  }
  return { ok: true, value: { count, fromStart, filePath } };
}

function parseHeadArgs(
  cmd: SimpleCommand,
  requireFile: boolean,
): ParseResult<{ count: number | undefined; filePath?: string }> {
  return parseLineCountArgs(cmd, requireFile, "head");
}

function parseTailArgs(
  cmd: SimpleCommand,
  requireFile: boolean,
): ParseResult<{ range: ReadRange; filePath?: string }> {
  const parsed = parseLineCountArgs(cmd, requireFile, "tail");
  if (!parsed.ok) return parsed;
  const { count, fromStart, filePath } = parsed.value;
  const range: ReadRange =
    count === undefined
      ? { type: "all" }
      : fromStart
        ? { type: "tail", startLine: count }
        : { type: "tail-count", count };
  return { ok: true, value: { range, filePath } };
}

export function parseSedArgs(
  cmd: SimpleCommand,
  requireFile: boolean,
): ParseResult<{ start: number; end: number; filePath?: string }> {
  const [first] = cmd.args;
  if (first?.text !== "-n") {
    return reject(
      "unsupported_option",
      first
        ? `unsupported sed argument ${first.text} before -n`
        : "sed requires -n",
    );
  }
  const marked = cmd.args[1]?.text === "--";
  const exprIndex = marked ? 2 : 1;
  const exprArg = cmd.args[exprIndex];
  if (!exprArg) return reject("missing_path", "sed requires an expression");
  if (!marked && exprArg.kind === "flag") {
    return reject(
      "unsupported_option",
      `unsupported sed option ${exprArg.text}`,
    );
  }
  const match = /^(\d+),(\d+)p$/.exec(exprArg.text);
  if (!match)
    return reject(
      "invalid_range",
      `unsupported sed expression ${exprArg.text}`,
    );
  const start = parsePositiveDecimal(match[1]!);
  const end = parsePositiveDecimal(match[2]!);
  if (start === undefined || end === undefined) {
    return reject(
      "invalid_range",
      `sed line numbers must be positive safe decimal integers: ${exprArg.text}`,
    );
  }
  if (end < start) {
    return reject(
      "invalid_range",
      `sed end line must be >= start line: ${exprArg.text}`,
    );
  }

  const pathMarked = !marked && cmd.args[exprIndex + 1]?.text === "--";
  const pathIndex = exprIndex + (pathMarked ? 2 : 1);
  const path = cmd.args[pathIndex];
  if (path && !marked && !pathMarked && path.kind === "flag") {
    return reject("unsupported_option", `unsupported sed option ${path.text}`);
  }
  const extra = cmd.args[pathIndex + 1];
  if (extra) {
    if (!marked && !pathMarked && extra.kind === "flag") {
      return reject(
        "unsupported_option",
        `unsupported sed option ${extra.text}`,
      );
    }
    return reject(
      "multiple_paths",
      `unexpected sed file operand ${extra.text}`,
    );
  }
  if (path && !isFileOperand(path.text)) {
    return reject(
      "missing_path",
      `invalid sed file operand ${JSON.stringify(path.text)}`,
    );
  }
  if (requireFile && !path) {
    return reject("missing_path", "sed requires a file path");
  }
  return { ok: true, value: { start, end, filePath: path?.text } };
}

// GNU nl parses the field width as a positive C int.
const MAX_NL_WIDTH = 2_147_483_647;

function parseNlArgs(
  cmd: SimpleCommand,
  requireFile: boolean,
): ParseResult<{ options: NlOptions; operands: string[] }> {
  const operands: string[] = [];
  const options: NlOptions = {};
  let parseOptions = true;

  for (let i = 0; i < cmd.args.length; i++) {
    const arg = cmd.args[i]!;
    if (parseOptions && arg.text === "--") {
      parseOptions = false;
      continue;
    }
    if (!parseOptions || arg.kind === "value") {
      if (!isFileOperand(arg.text)) {
        return reject(
          "missing_path",
          `invalid nl file operand ${JSON.stringify(arg.text)}`,
        );
      }
      operands.push(arg.text);
      continue;
    }

    const flag = arg.text;
    if (flag === "-ba") continue;
    if (flag === "-w") {
      const next = cmd.args[++i];
      if (!next) return reject("unsupported_option", "nl -w requires a width");
      const width = parsePositiveDecimal(next.text);
      if (width === undefined || width > MAX_NL_WIDTH) {
        return reject(
          "unsupported_option",
          `nl -w width must be a decimal integer from 1 to ${MAX_NL_WIDTH}: ${JSON.stringify(next.text)}`,
        );
      }
      options.width = width;
      continue;
    }
    if (flag === "-s") {
      const next = cmd.args[++i];
      if (!next) {
        return reject("unsupported_option", "nl -s requires a separator");
      }
      if (/[\r\n]/.test(next.text)) {
        return reject(
          "unsupported_option",
          "nl -s separator must not contain a line terminator",
        );
      }
      if (next.text === "") {
        return reject(
          "unsupported_option",
          "nl -s separator must not be empty",
        );
      }
      if (/^\d/.test(next.text)) {
        return reject(
          "unsupported_option",
          "nl -s separator must not start with a digit",
        );
      }
      options.separator = next.text;
      continue;
    }
    return reject("unsupported_option", `unsupported nl option ${flag}`);
  }

  if (requireFile && operands.length === 0) {
    return reject("missing_path", "expected one file path");
  }
  return { ok: true, value: { options, operands } };
}

function parseRgArgs(
  cmd: SimpleCommand,
  requireFile: boolean,
): ParseResult<{ filePath?: string; lineNumbers: boolean; context: boolean }> {
  const toolName = cmd.name === "grep" ? "grep" : "rg";
  let lineNumberFlag: "-n" | "--line-number" | undefined;
  let context = false;
  const values: string[] = [];
  for (let i = 0; i < cmd.args.length; i++) {
    const { kind, text } = cmd.args[i]!;
    if (kind === "value") {
      values.push(text);
      continue;
    }
    if (text === "-n" || text === "--line-number") {
      lineNumberFlag = text;
      continue;
    }
    const contextOption =
      /^(?:-[ABC](\d*)|--(?:after-context|before-context|context)(?:=(\d+))?)$/.exec(
        text,
      );
    if (contextOption) {
      const count = contextOption[1] || contextOption[2] || cmd.args[++i]?.text;
      if (
        count !== undefined &&
        /^\d+$/.test(count) &&
        Number.isSafeInteger(Number(count))
      ) {
        context = true;
        continue;
      }
    }
    return reject(
      "unsupported_option",
      `unsupported ${toolName} option ${text}`,
    );
  }
  const hasLineNumbers = lineNumberFlag !== undefined;
  const expectedCount = requireFile ? 2 : 1;
  if (values.length > expectedCount) {
    return reject(
      "multiple_paths",
      `unexpected ${toolName} operand ${values[expectedCount]!}`,
    );
  }
  if (values.length < expectedCount) {
    const invocation = lineNumberFlag
      ? `${toolName} ${lineNumberFlag}`
      : toolName;
    return reject(
      "missing_path",
      requireFile
        ? `${invocation} requires exactly one pattern and one file operand`
        : `${invocation} requires exactly one pattern`,
    );
  }

  const pattern = values[0]!;
  const filePath = values[1];
  if (!pattern)
    return reject("variable_path", `${toolName} pattern must be non-empty`);
  if (requireFile) {
    if (filePath === undefined || !isFileOperand(filePath))
      return reject(
        "variable_path",
        `${toolName} file operand must name a file`,
      );
    if (filePath === "." || filePath === ".." || filePath.endsWith("/")) {
      return reject(
        "unsupported_command",
        `${toolName} target must be a file path`,
      );
    }
  }

  if (!hasLineNumbers && toolName === "rg") {
    return reject(
      "unsupported_option",
      requireFile
        ? "rg without -n/--line-number is not planned: its output depends on whether the operand is a directory"
        : "rg without -n/--line-number is not planned",
    );
  }
  if (!hasLineNumbers && context) {
    return reject(
      "unsupported_option",
      `${toolName} context lines require -n/--line-number`,
    );
  }

  return {
    ok: true,
    value: { filePath, lineNumbers: hasLineNumbers, context },
  };
}

export function rejectRedirectEffect(
  cmd: Pick<SimpleCommand, "name" | "redirects">,
  cwd: string,
): ReturnType<typeof reject> | null {
  for (const redirect of cmd.redirects) {
    switch (redirectEffect(redirect, cwd)) {
      case "stdin":
        return reject(
          "redirection_on_read",
          `${cmd.name} input redirection replaces the pipeline input`,
        );
      case "stdout":
        return reject(
          "redirection_on_read",
          `${cmd.name} output redirection diverts the command output`,
        );
      case "stderr-into-stdout":
        return reject(
          "redirection_on_read",
          `${cmd.name} stderr redirection mixes diagnostics into the output`,
        );
    }
  }
  return null;
}

export function parseStage(
  cmd: SimpleCommand,
  position: "first" | "later",
  gitSource: (command: SimpleCommand) => ParseResult<ShellStream>,
  cwd: string,
): ParseResult<ParsedStage> {
  const name = cmd.name;
  if (!name) return reject("empty", "empty command");

  const first = position === "first";
  const redirectRejection = rejectRedirectEffect(cmd, cwd);
  if (redirectRejection) return redirectRejection;

  function validateFilter(stage: FilterStage): ParseResult<ParsedStage> {
    if (first && stage.writes !== undefined) {
      return reject(
        "unsafe_shell_syntax",
        "pipeline has no recognized file-reading, search, or diff stage",
      );
    }
    if (stage.writes?.some((target) => target.kind === "descriptor")) {
      return reject("unsafe_shell_syntax", "tee device operand aliases output");
    }
    if (first && stage.operands.includes(null)) {
      return reject("missing_path", 'invalid cat file operand "-"');
    }
    if (first && stage.operands.length === 0) {
      return reject("missing_path", "expected one file path");
    }
    if (!first && stage.operands.some((operand) => operand !== null)) {
      return reject("unsafe_shell_syntax", "pipeline has multiple read stages");
    }
    return { ok: true, value: stage };
  }

  function filter(op: StageOp, operands: string[]): ParseResult<ParsedStage> {
    return validateFilter({ kind: "filter", operands, op });
  }

  const streamFilter = parseCatOrTeeStage(
    name,
    cmd.args.map(({ text }) => text),
    cwd,
  );
  if (streamFilter !== null) {
    return streamFilter.ok ? validateFilter(streamFilter.value) : streamFilter;
  }

  switch (name) {
    case "head": {
      const parsed = parseHeadArgs(cmd, first);
      if (!parsed.ok) return parsed;
      const { count = 10, filePath } = parsed.value;
      return filter(
        { kind: "slice", range: { type: "head", count } },
        filePath === undefined ? [] : [filePath],
      );
    }
    case "tail": {
      const parsed = parseTailArgs(cmd, first);
      if (!parsed.ok) return parsed;
      const { range, filePath } = parsed.value;
      const sliceRange: SliceRange =
        range.type === "all" ? { type: "tail-count", count: 10 } : range;
      return filter(
        { kind: "slice", range: sliceRange },
        filePath === undefined ? [] : [filePath],
      );
    }
    case "sed": {
      const parsed = parseSedArgs(cmd, first);
      if (!parsed.ok) return parsed;
      const { start, end, filePath } = parsed.value;
      return filter(
        {
          kind: "slice",
          range: { type: "lines", start, end },
        },
        filePath === undefined ? [] : [filePath],
      );
    }
    case "nl": {
      const parsed = parseNlArgs(cmd, first);
      if (!parsed.ok) return parsed;
      return filter(
        {
          kind: "number-lines",
          options: parsed.value.options,
          lastRowMayBeUnterminated: false,
        },
        parsed.value.operands,
      );
    }
    case "grep":
    case "rg": {
      const parsed = parseRgArgs(cmd, first);
      if (!parsed.ok) return parsed;
      return filter(
        {
          kind: "search",
          lineNumbers: parsed.value.lineNumbers,
          context: parsed.value.context,
        },
        parsed.value.filePath === undefined ? [] : [parsed.value.filePath],
      );
    }
    case "git":
    case "diff": {
      if (!first)
        return reject(
          "unsafe_shell_syntax",
          "pipeline has multiple diff stages",
        );
      const source =
        name === "diff"
          ? ({ ok: true, value: { kind: "diff" } } as const)
          : gitSource(cmd);
      return source.ok
        ? { ok: true, value: { kind: "source", stream: source.value } }
        : source;
    }
  }

  if (
    OPAQUE_TRANSFORM_COMMANDS.has(name) ||
    (name === "awk" &&
      cmd.args.every((a) => a.kind === "flag" || a.text.startsWith("{")))
  ) {
    if (first) {
      return reject(
        "unsafe_shell_syntax",
        "pipeline has no recognized file-reading, search, or diff stage",
      );
    }
    return {
      ok: true,
      value: {
        kind: "filter",
        operands: [],
        op: { kind: "opaque", commandName: name },
      },
    };
  }

  return first
    ? unsupportedStreamCommand()
    : reject(
        "unsafe_shell_syntax",
        `pipeline stage "${name}" is not a recognized formatting command`,
      );
}

function decodePrintfEscapes(raw: string): string | null {
  if (raw.includes("%")) return null;
  let decoded = "";
  for (let i = 0; i < raw.length; i++) {
    const ch = raw[i]!;
    if (ch !== "\\") {
      decoded += ch;
      continue;
    }
    const next = raw[i + 1];
    if (!next) return null;
    if (next === "n") decoded += "\n";
    else if (next === "t") decoded += "\t";
    else if (next === "r") decoded += "\r";
    else if (next === "\\") decoded += "\\";
    else return null;
    i++;
  }
  return decoded;
}

function classifyPrintfListMember(cmd: SimpleCommand): OutputSegment[] | null {
  const valueArgs = cmd.args.filter((a) => a.kind === "value");
  if (valueArgs.length !== 1) return null;
  const raw = valueArgs[0]!.text;
  const decoded = decodePrintfEscapes(raw);
  if (decoded === null) return null;
  return [{ kind: "literal", text: decoded }];
}

function classifyWcSummary(cmd: SimpleCommand): OutputSegment[] | null {
  const flags = cmd.args.filter((a) => a.kind === "flag");
  const values = cmd.args.filter((a) => a.kind === "value");
  if (flags.length !== 1 || flags[0]!.text !== "-l") return null;
  if (values.length !== 1) return null;
  return [{ kind: "summary-line" }];
}

function classifyEchoListMember(cmd: SimpleCommand): OutputSegment[] | null {
  // Reject flags: -n (no trailing newline) and -e (interpret escapes) change output.
  if (cmd.args.some((a) => a.kind === "flag")) return null;
  const valueArgs = cmd.args.filter((a) => a.kind === "value");
  // POSIX: echo joins args with single spaces and appends a newline.
  const text = valueArgs.map((v) => v.text).join(" ") + "\n";
  return [{ kind: "literal", text }];
}

export function classifyStepListMember(
  cmd: SimpleCommand,
  cwd: string,
): ParseResult<OutputSegment[]> {
  if (cmd.name === "printf" || cmd.name === "wc" || cmd.name === "echo") {
    const redirectRejection = rejectRedirectEffect(cmd, cwd);
    if (redirectRejection) return redirectRejection;
  }
  const output = stepListOutput(cmd);
  return output === null
    ? reject(
        "unsupported_command",
        `unsupported command in list: ${cmd.name ?? "(unnamed)"}`,
      )
    : { ok: true, value: output };
}

function stepListOutput(cmd: SimpleCommand): OutputSegment[] | null {
  switch (cmd.name) {
    case "printf":
      return classifyPrintfListMember(cmd);
    case "wc":
      return classifyWcSummary(cmd);
    case "echo":
      return classifyEchoListMember(cmd);
    default:
      return null;
  }
}

type ParsedShellEnvironmentAssignment = Readonly<{
  argumentIndex: number;
  name: string;
  value: string;
}>;

export type ParsedShellInvocationPrefix =
  | Readonly<{ kind: "direct" }>
  | Readonly<{
      kind: "env";
      assignments: readonly ParsedShellEnvironmentAssignment[];
    }>;

export type ParsedShellInterpreter = Readonly<{
  location:
    | Readonly<{ kind: "command_name" }>
    | Readonly<{ kind: "argument"; index: number }>;
  basename: string;
  language: string;
}>;

const INTERPRETERS: Readonly<
  Record<string, Readonly<{ flags: readonly string[]; language: string }>>
> = {
  sh: { flags: ["-c", "-lc", "-cl"], language: "bash" },
  bash: { flags: ["-c", "-lc", "-cl"], language: "bash" },
  zsh: { flags: ["-c", "-lc", "-cl"], language: "bash" },
  python: { flags: ["-c"], language: "python" },
  python3: { flags: ["-c"], language: "python" },
  node: { flags: ["-e"], language: "javascript" },
  nodejs: { flags: ["-e"], language: "javascript" },
  ruby: { flags: ["-e"], language: "ruby" },
  perl: { flags: ["-e"], language: "perl" },
  lua: { flags: ["-e"], language: "lua" },
  php: { flags: ["-r"], language: "php" },
  Rscript: { flags: ["-e"], language: "r" },
  R: { flags: ["-e"], language: "r" },
};

type ResolvedInterpreter = Readonly<{
  prefix: ParsedShellInvocationPrefix;
  interpreter: ParsedShellInterpreter;
  interpreterIndex: number | null;
}>;

type ArgumentWords = ReturnType<typeof shellArgumentWords>;

export function resolveInterpreter(
  command: ParsedShellCommand,
  args: ArgumentWords,
  source: string,
): ResolvedInterpreter | null {
  if (command.name.kind !== "literal") return null;
  const commandBasename = basename(command.name.value);
  if (commandBasename !== "env") {
    if (!Object.hasOwn(INTERPRETERS, commandBasename)) return null;
    const info = INTERPRETERS[commandBasename]!;
    return {
      prefix: { kind: "direct" },
      interpreter: {
        location: { kind: "command_name" },
        basename: commandBasename,
        language: info.language,
      },
      interpreterIndex: null,
    };
  }

  const assignments: ParsedShellEnvironmentAssignment[] = [];
  let index = 0;
  while (index < args.length) {
    const argument = args[index]!;
    if (argument.kind !== "literal") {
      const raw = source.slice(argument.rawSpan.start, argument.rawSpan.end);
      if (/^(?:['"])?[A-Za-z_][A-Za-z0-9_]*=.*$/.test(raw)) return null;
      break;
    }
    const assignmentName = argument.value.match(
      /^([A-Za-z_][A-Za-z0-9_]*)=.*$/,
    )?.[1];
    if (assignmentName === undefined) break;
    assignments.push({
      argumentIndex: index,
      name: assignmentName,
      value: argument.value.slice(assignmentName.length + 1),
    });
    index++;
  }
  if (index === 0) return null;
  const interpreterArgument = args[index];
  if (interpreterArgument === undefined) return null;
  if (interpreterArgument.kind !== "literal") return null;
  if (interpreterArgument.value.startsWith("-")) return null;
  const interpreterBasename = basename(interpreterArgument.value);
  if (!Object.hasOwn(INTERPRETERS, interpreterBasename)) return null;
  const info = INTERPRETERS[interpreterBasename]!;
  return {
    prefix: { kind: "env", assignments },
    interpreter: {
      location: { kind: "argument", index },
      basename: interpreterBasename,
      language: info.language,
    },
    interpreterIndex: index,
  };
}

export function supportsInterpreterFlag(
  resolved: ResolvedInterpreter,
  flag: string,
): boolean {
  return INTERPRETERS[resolved.interpreter.basename]!.flags.includes(flag);
}

export function usesInterpreterStdin(
  argv: ArgumentWords,
  resolved: ResolvedInterpreter,
): boolean {
  let args = argv.slice((resolved.interpreterIndex ?? -1) + 1);
  const last = args.at(-1);
  if (last?.kind === "literal" && last.value === "-") args = args.slice(0, -1);
  if (args.length === 0) return true;
  const word = args[0]!;
  return (
    args.length === 1 &&
    (resolved.interpreter.basename === "python" ||
      resolved.interpreter.basename === "python3") &&
    word.kind === "literal" &&
    word.value === "-u"
  );
}
