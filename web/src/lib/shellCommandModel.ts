import type { StreamSink } from "./contentFlow";
import type { SourceProjection, SourceSpan } from "./sourceTree";
import {
  foldParsedShellUnit,
  type ParsedShellCommand,
  type ParsedShellCommandId,
  type ParsedShellDocument,
  type ParsedShellRedirectId,
  type ParsedShellOperator,
  type ParsedShellUnit,
} from "./shellParser";
import { fileSink, shellArgumentWords, shellFdTable } from "./shellFdTable";

type ParsedShellEnvironmentAssignment = Readonly<{
  argumentIndex: number;
  name: string;
  value: string;
}>;

type ParsedShellInvocationPrefix =
  | Readonly<{ kind: "direct" }>
  | Readonly<{
      kind: "env";
      assignments: readonly ParsedShellEnvironmentAssignment[];
    }>;

type ParsedShellInterpreter = Readonly<{
  location:
    | Readonly<{ kind: "command_name" }>
    | Readonly<{ kind: "argument"; index: number }>;
  basename: string;
  language: string;
}>;

type ParsedShellPayloadQuoteKind = "single" | "double" | "projected";

type ParsedShellPayload = Readonly<{
  text: string;
  rawSpan: SourceSpan;
  contentSpan: SourceSpan;
  projection: SourceProjection & Readonly<{ span: SourceSpan }>;
  quoteKind: ParsedShellPayloadQuoteKind | null;
}>;

export type ShellInvocation = Readonly<{
  kind: "inline";
  id: number;
  commandId: ParsedShellCommandId;
  prefix: ParsedShellInvocationPrefix;
  interpreter: ParsedShellInterpreter;
  payload: ParsedShellPayload;
  flagArgumentIndex: number;
  payloadArgumentIndex: number;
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

function basename(value: string): string {
  const parts = value.split("/");
  return parts[parts.length - 1] ?? value;
}

type ResolvedInterpreter = Readonly<{
  prefix: ParsedShellInvocationPrefix;
  interpreter: ParsedShellInterpreter;
  interpreterIndex: number | null;
}>;

type ArgumentWords = ReturnType<typeof shellArgumentWords>;

function resolveInterpreter(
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

function invocationPayload(
  word: Extract<ParsedShellCommand["name"], { kind: "literal" }>,
): ParsedShellPayload {
  return {
    text: word.value,
    rawSpan: word.rawSpan,
    contentSpan: word.projection.span,
    projection: word.projection,
    quoteKind: word.quoteKind,
  };
}

function suppressCompoundOperators(
  span: SourceSpan,
  operators: readonly ParsedShellOperator[],
  suppressedSpans: SourceSpan[],
): void {
  let pipelineStart = span.start;
  let suppressPipeline = false;
  let suppressListPrefix = false;
  let listEnd = span.start;
  for (const operator of operators) {
    if (operator.kind === "and" || operator.kind === "or") {
      if (suppressPipeline)
        suppressedSpans.push({
          start: pipelineStart,
          end: operator.span.start,
        });
      if (suppressListPrefix) listEnd = operator.span.start;
      pipelineStart = operator.span.end;
      suppressPipeline = false;
      suppressListPrefix = operator.kind === "or";
    } else if (operator.kind === "pipe_stderr") {
      suppressPipeline = true;
    }
  }
  if (suppressPipeline)
    suppressedSpans.push({ start: pipelineStart, end: span.end });
  if (suppressListPrefix) listEnd = span.end;
  if (listEnd > span.start)
    suppressedSpans.push({ start: span.start, end: listEnd });
}

function statementOperators(
  document: ParsedShellDocument,
  statement: ParsedShellUnit,
): ParsedShellOperator[] {
  const operators: ParsedShellOperator[] = [];
  const redirectIds = new Set<ParsedShellRedirectId>();
  foldParsedShellUnit(statement, (unit) => {
    if (unit.kind === "list" || unit.kind === "pipeline")
      for (const operator of unit.operators) operators.push(operator);
    if (unit.kind === "redirected_statement" || unit.kind === "command") {
      const ids =
        unit.kind === "command"
          ? document.commands[unit.commandId]!.redirectIds
          : unit.redirectIds;
      for (const id of ids) redirectIds.add(id);
    }
  });
  for (const id of redirectIds) {
    const redirect = document.redirects[id]!;
    if (redirect.kind !== "heredoc" || redirect.header.continuation === null)
      continue;
    const continuation = redirect.header.continuation;
    if (continuation.kind === "right") operators.push(continuation.operator);
    const pending = [continuation.unit];
    while (pending.length > 0) {
      const unit = pending.pop()!;
      if (unit.kind === "redirected_statement") pending.push(unit.body);
      if (unit.kind === "list" || unit.kind === "pipeline") {
        for (const operator of unit.operators) operators.push(operator);
        for (const child of unit.children) pending.push(child);
      }
    }
  }
  return operators.sort((a, b) => a.span.start - b.span.start);
}

function suppressedCommands(
  document: ParsedShellDocument,
): ReadonlySet<number> {
  const { children, boundaries } = document.program;
  const spans: SourceSpan[] = [];
  const commands: Array<{ id: number; start: number }> = [];
  for (const statement of children) {
    suppressCompoundOperators(
      statement.span,
      statementOperators(document, statement),
      spans,
    );
    foldParsedShellUnit(statement, (unit) => {
      if (unit.kind === "command")
        commands.push({ id: unit.commandId, start: unit.span.start });
    });
  }
  let preceding = -1;
  for (const boundary of boundaries) {
    if (boundary.kind !== "background" && boundary.kind !== "case") continue;
    while (
      preceding + 1 < children.length &&
      children[preceding + 1]!.span.end <= boundary.span.start
    )
      preceding++;
    if (preceding >= 0) spans.push(children[preceding]!.span);
  }
  spans.sort((a, b) => a.start - b.start);
  commands.sort((a, b) => a.start - b.start);
  const suppressed = new Set<number>();
  let index = 0;
  let end = -1;
  for (const command of commands) {
    while (index < spans.length && spans[index]!.start <= command.start)
      end = Math.max(end, spans[index++]!.end);
    if (command.start < end) suppressed.add(command.id);
  }
  return suppressed;
}

export function shellInvocations(
  document: ParsedShellDocument,
): readonly ShellInvocation[] {
  const drafts: ShellInvocation[] = [];
  const suppressed = suppressedCommands(document);
  for (const command of document.commands) {
    if (suppressed.has(command.id)) continue;
    const commandRedirectRecords = command.redirectIds.map(
      (id) => document.redirects[id]!,
    );
    const argv = shellArgumentWords(command.arguments, commandRedirectRecords);
    const resolved = resolveInterpreter(command, argv, document.source);
    if (resolved === null) continue;
    const firstArgumentIndex = (resolved.interpreterIndex ?? -1) + 1;
    const effectiveArguments = argv.slice(firstArgumentIndex);
    const args = effectiveArguments;
    if (args.length === 0) continue;
    const flag = args[0]!;
    if (
      flag.kind !== "literal" ||
      !INTERPRETERS[resolved.interpreter.basename]!.flags.includes(flag.value)
    ) {
      continue;
    }
    if (args.length !== 2) continue;
    const payloadArgument = args[1]!;
    if (
      payloadArgument.kind !== "literal" ||
      !("projection" in payloadArgument)
    )
      continue;
    if (commandRedirectRecords.some((redirect) => redirect.kind !== "file")) {
      continue;
    }
    const payload = invocationPayload(payloadArgument);
    const invocation: ShellInvocation = {
      kind: "inline",
      id: drafts.length,
      commandId: command.id,
      prefix: resolved.prefix,
      interpreter: resolved.interpreter,
      payload,
      flagArgumentIndex: firstArgumentIndex,
      payloadArgumentIndex: firstArgumentIndex + 1,
    };
    drafts.push(invocation);
  }
  return drafts;
}

function directCommandId(unit: ParsedShellUnit): number | null {
  if (unit.kind === "command") return unit.commandId;
  if (unit.kind === "redirected_statement" && unit.body.kind === "command")
    return unit.body.commandId;
  return null;
}

export function ownsWholeCommand(
  document: ParsedShellDocument,
  invocation: ShellInvocation,
): boolean {
  if (invocation.interpreter.language !== "bash") return false;
  const command = document.commands[invocation.commandId]!;
  if (
    document.program.children.length !== 1 ||
    document.program.boundaries.length !== 0
  )
    return false;
  const soleUnit = document.program.children[0]!;
  const soleCommandId = directCommandId(soleUnit);
  if (soleCommandId !== invocation.commandId) return false;
  return command.redirectIds.every((redirectId) => {
    const redirect = document.redirects[redirectId]!;
    return (
      redirect.kind === "file" &&
      redirect.span.start >= invocation.payload.rawSpan.end
    );
  });
}

const unknownSink = { kind: "unknown" } as const;

function usesInterpreterStdin(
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

export function stdinConsumerSinks(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
): readonly StreamSink[] {
  const owner = document.commands[commandId]!;
  if (owner.name.kind !== "literal") return [unknownSink];
  const fds = shellFdTable(document, commandId);
  const stdin = fds.get(0)!;
  const source =
    stdin.kind === "source" ? document.redirects[stdin.redirectId]! : null;
  const heredoc = source?.kind === "heredoc" ? source : null;
  const redirects = owner.redirectIds.map((id) => document.redirects[id]!);
  const argv = shellArgumentWords(owner.arguments, redirects);
  const resolved = resolveInterpreter(owner, argv, document.source);
  if (resolved !== null) {
    return (heredoc?.header.arguments.length ?? 0) === 0 &&
      usesInterpreterStdin(argv, resolved) &&
      !suppressedCommands(document).has(commandId)
      ? [
          {
            kind: "program",
            language: resolved.interpreter.language,
            channel: "stdin",
          },
        ]
      : [unknownSink];
  }
  const executable = basename(owner.name.value);
  if (
    heredoc?.header.continuation ||
    (executable !== "cat" && executable !== "tee")
  )
    return [unknownSink];
  const output = fds.get(1)!;
  const stdout =
    output.kind === "source" || output.kind === "inherited-stdin"
      ? unknownSink
      : output;
  const args = shellArgumentWords(
    [...owner.arguments, ...(heredoc?.header.arguments ?? [])],
    redirects,
  );
  if (executable === "cat") {
    return args.every((word) => word.kind === "literal" && word.value === "-")
      ? [stdout]
      : [unknownSink];
  }

  let mode: "overwrite" | "append" = "overwrite";
  let options = true;
  const paths: (string | null)[] = [];
  for (const word of args) {
    if (word.kind !== "literal") {
      paths.push(null);
    } else if (options && word.value === "--") {
      options = false;
    } else if (options && (word.value === "-a" || word.value === "--append")) {
      mode = "append";
    } else if (options && word.value.startsWith("-") && word.value !== "-") {
      return [unknownSink];
    } else {
      paths.push(word.value);
    }
  }
  return [
    ...paths.map((path) =>
      path === null ? unknownSink : fileSink(path, mode),
    ),
    stdout,
  ];
}
