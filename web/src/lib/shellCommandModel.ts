import {
  basename,
  resolveInterpreter,
  parseCatOrTeeStage,
  supportsInterpreterFlag,
  usesInterpreterStdin,
  type ParsedShellInterpreter,
  type ParsedShellInvocationPrefix,
} from "./shellStreamModel";
import { toolOutput, type StreamSink } from "./contentFlow";
import type { SourceProjection, SourceSpan } from "./sourceTree";
import {
  foldParsedShellUnit,
  type ParsedShellCommand,
  type ParsedShellCommandId,
  type ParsedShellDocument,
  type ParsedShellOperator,
  type ParsedShellUnit,
} from "./shellParser";
import {
  bindOutputPath,
  outputBinding,
  shellDescriptors,
  shellArgumentWords,
  type ShellFdBinding,
} from "./shellFdTable";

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

function statementOperators(statement: ParsedShellUnit): ParsedShellOperator[] {
  const operators: ParsedShellOperator[] = [];
  foldParsedShellUnit(statement, (unit) => {
    if (unit.kind === "list" || unit.kind === "pipeline")
      for (const operator of unit.operators) operators.push(operator);
  });
  return operators.sort((a, b) => a.span.start - b.span.start);
}

export function suppressedCommands(
  document: ParsedShellDocument,
): ReadonlySet<number> {
  const { children, boundaries } = document.program;
  const spans: SourceSpan[] = [];
  const commands: Array<{ id: number; start: number }> = [];
  for (const statement of children) {
    suppressCompoundOperators(
      statement.span,
      statementOperators(statement),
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
  suppressed = suppressedCommands(document),
): readonly ShellInvocation[] {
  const drafts: ShellInvocation[] = [];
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
      !supportsInterpreterFlag(resolved, flag.value)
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

export function stdinConsumerSinks(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
  descriptorsFor = shellDescriptors(document, toolOutput).forCommand,
  descriptors = descriptorsFor(commandId),
  suppressed = suppressedCommands(document),
): readonly StreamSink[] {
  return descriptorSinks(
    document,
    commandId,
    0,
    descriptorsFor,
    descriptors,
    suppressed,
  );
}

export function descriptorSinks(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
  fd: 0 | 1,
  descriptorsFor: ReturnType<typeof shellDescriptors>["forCommand"],
  descriptors: ReturnType<typeof descriptorsFor>,
  suppressed: ReadonlySet<number>,
): readonly StreamSink[] {
  const sinks: StreamSink[] = [];
  for (;;) {
    const { table, output, stdoutWithoutPipe, routablePipe } = descriptors;
    const pipeConsumer = (binding: ShellFdBinding) => {
      if (binding !== routablePipe || binding.consumerId === undefined) {
        return undefined;
      }
      const next = descriptorsFor(binding.consumerId);
      if (next.table.get(0) === binding) {
        return { id: binding.consumerId, descriptors: next };
      }
    };

    const outgoing = table.get(1)!;
    const stdoutConsumer = pipeConsumer(outgoing);
    let next = stdoutConsumer;
    if (fd === 0) {
      const owner = document.commands[commandId]!;
      if (owner.name.kind !== "literal") break;
      const stdin = table.get(0)!;
      const source =
        stdin.kind === "source" ? document.redirects[stdin.redirectId]! : null;
      const heredoc = source?.kind === "heredoc" ? source : null;
      const redirects = owner.redirectIds.map((id) => document.redirects[id]!);
      const argv = shellArgumentWords(owner.arguments, redirects);
      const resolved = resolveInterpreter(owner, argv, document.source);
      if (resolved !== null) {
        if (
          (heredoc?.header.arguments.length ?? 0) === 0 &&
          usesInterpreterStdin(argv, resolved) &&
          !suppressed.has(commandId)
        ) {
          sinks.push({
            kind: "program",
            language: resolved.interpreter.language,
            channel: "stdin",
            output,
          });
          return sinks;
        }
        break;
      }

      const args = shellArgumentWords(
        [...owner.arguments, ...(heredoc?.header.arguments ?? [])],
        redirects,
      );
      const stage = parseCatOrTeeStage(
        basename(owner.name.value),
        args.map((word) => (word.kind === "literal" ? word.value : null)),
        "",
      );
      if (
        !stage?.ok ||
        stage.value.op.kind !== "identity" ||
        stage.value.operands.some((operand) => operand !== null)
      ) {
        break;
      }
      for (const target of stage.value.writes ?? []) {
        const binding = bindOutputPath(target, table);
        const consumer =
          binding === outgoing ? stdoutConsumer : pipeConsumer(binding);
        if (consumer !== undefined) next = consumer;
        else sinks.push(outputBinding(binding));
      }
    }
    if (stdoutConsumer === undefined)
      sinks.push(next === undefined ? output.stdout : stdoutWithoutPipe);
    if (next === undefined) return sinks;
    commandId = next.id;
    descriptors = next.descriptors;
    fd = 0;
  }
  sinks.push(unknownSink);
  return sinks;
}
