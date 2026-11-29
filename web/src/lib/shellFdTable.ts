import {
  unknownOutput,
  type OutputBinding,
  type ProcessOutput,
} from "./contentFlow";
import {
  assertValidParsedShellDocument,
  foldParsedShellUnit,
  type ParsedShellCommand,
  type ParsedShellCommandId,
  type ParsedShellDocument,
  type ParsedShellRedirect,
} from "./shellParser";

export type ShellFdBinding =
  | OutputBinding
  | { kind: "pipe" }
  | { kind: "source"; redirectId: number }
  | { kind: "inherited-stdin" };

const unknown = { kind: "unknown" } as const;
const pipe = { kind: "pipe" } as const;

const maxDescriptor = 2147483647;

function overflowPrefix({ descriptor }: ParsedShellRedirect) {
  return descriptor !== null && Number(descriptor.value) > maxDescriptor
    ? descriptor
    : null;
}

export function shellArgumentWords(
  args: ParsedShellCommand["arguments"],
  redirects: readonly ParsedShellRedirect[],
) {
  const words = args.map(({ word }) => word);
  const prefixes = redirects.flatMap((redirect) => {
    const prefix = overflowPrefix(redirect);
    return prefix === null
      ? []
      : [
          {
            kind: "literal" as const,
            value: prefix.value,
            rawSpan: prefix.rawSpan,
          },
        ];
  });
  return prefixes.length === 0
    ? words
    : [...words, ...prefixes].sort((a, b) => a.rawSpan.start - b.rawSpan.start);
}

function describeRedirect(redirect: ParsedShellRedirect) {
  const { operator } = redirect;
  const descriptor =
    overflowPrefix(redirect) === null
      ? (redirect.descriptor?.value ?? null)
      : null;
  const fd = Number(descriptor ?? (operator.startsWith("<") ? "0" : "1"));
  const path =
    redirect.kind !== "file"
      ? undefined
      : redirect.destination?.kind === "literal"
        ? redirect.destination.value
        : null;
  const duplicates = operator === ">&" || operator === "<&";
  const duplicateFd =
    duplicates && typeof path === "string" && /^\d+$/.test(path)
      ? Number(path)
      : null;
  const combined = operator === "&>" || operator === "&>>";
  return { descriptor, fd, path, duplicates, duplicateFd, combined };
}

export function fileSink(
  path: string,
  mode: "overwrite" | "append",
): OutputBinding {
  return path === "/dev/null"
    ? { kind: "discard" }
    : { kind: "file", path, mode };
}

export function shellFdTable(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
  inherited: ProcessOutput,
): ReadonlyMap<number, ShellFdBinding> {
  return shellDescriptors(document, inherited)(commandId).table;
}

export function commandOutput(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
  inherited: ProcessOutput,
): ProcessOutput {
  return shellDescriptors(document, inherited)(commandId).output;
}

function outputBinding(fd: ShellFdBinding): OutputBinding {
  switch (fd.kind) {
    case "pipe":
    case "source":
    case "inherited-stdin":
      return unknown;
    default:
      return fd;
  }
}

export function shellDescriptors(
  document: ParsedShellDocument,
  inherited: ProcessOutput,
) {
  assertValidParsedShellDocument(document);
  const pipeInputs = new Set<ParsedShellCommandId>();
  const pipeOutputs = new Map<ParsedShellCommandId, "|" | "|&">();
  const context = { degradesInheritedOutput: false };
  foldParsedShellUnit<ParsedShellCommandId | null>(
    document.program,
    (unit, children) => {
      if (unit.kind === "command") {
        const { name } = document.commands[unit.commandId]!;
        context.degradesInheritedOutput ||=
          name.kind === "literal" &&
          ["exec", "eval", "source", "."].includes(name.value);
        return unit.commandId;
      }
      if (unit.kind === "pipeline") {
        for (const [index, id] of children.entries()) {
          if (id === null) continue;
          if (index > 0) pipeInputs.add(id);
          const operator = unit.operators[index]?.text;
          if (operator === "|" || operator === "|&")
            pipeOutputs.set(id, operator);
        }
      }
      return children.at(-1) ?? null;
    },
  );
  const inheritedOutput = context.degradesInheritedOutput
    ? unknownOutput
    : inherited;

  return (commandId: ParsedShellCommandId) => {
    const owner = document.commands[commandId];
    if (owner === undefined || owner.id !== commandId)
      throw new Error("command id invariant");
    return replayRedirects(
      document,
      owner,
      inheritedOutput,
      pipeInputs.has(commandId),
      pipeOutputs.get(commandId),
    );
  };
}

function replayRedirects(
  document: ParsedShellDocument,
  owner: ParsedShellCommand,
  inherited: ProcessOutput,
  pipeIn: boolean,
  pipeOut: "|" | "|&" | undefined,
) {
  const redirects = owner.redirectIds
    .map((id) => document.redirects[id]!)
    .sort((a, b) => a.span.start - b.span.start || a.span.end - b.span.end);
  for (const redirect of redirects) {
    if (redirect.kind !== "heredoc") continue;
    const continuation = redirect.header.continuation;
    if (
      continuation?.kind === "pipeline" &&
      continuation.unit.kind === "pipeline"
    ) {
      const operator = continuation.unit.operators[0]!.text;
      if (operator === "|" || operator === "|&") pipeOut = operator;
    }
  }

  const table = new Map<number, ShellFdBinding>([
    [0, pipeIn ? pipe : { kind: "inherited-stdin" }],
    [1, pipeOut ? pipe : inherited.stdout],
    [2, inherited.stderr],
  ]);
  let stdoutRedirects = 0;
  for (const redirect of redirects) {
    const { fd, path, duplicates, duplicateFd, combined } =
      describeRedirect(redirect);
    if (redirect.kind !== "file") {
      table.set(fd, { kind: "source", redirectId: redirect.id });
      continue;
    }
    const both =
      combined ||
      (redirect.operator === ">&" &&
        duplicateFd === null &&
        fd === 1 &&
        path !== "-");
    if ((fd === 1 || both) && !redirect.operator.startsWith("<"))
      stdoutRedirects++;
    if (duplicateFd !== null) {
      table.set(fd, table.get(duplicateFd) ?? unknown);
      continue;
    }
    const binding =
      typeof path === "string" && (!duplicates || both)
        ? path === "/dev/stdout"
          ? table.get(1)!
          : path === "/dev/stderr"
            ? table.get(2)!
            : redirect.operator === "<"
              ? unknown
              : fileSink(
                  path,
                  redirect.operator.endsWith(">>") ? "append" : "overwrite",
                )
        : unknown;
    if (both) {
      table.set(1, binding);
      table.set(2, binding);
    } else {
      table.set(fd, binding);
    }
  }
  if (pipeOut === "|&") table.set(2, table.get(1)!);
  const output: ProcessOutput = {
    stdout:
      pipeOut !== undefined || stdoutRedirects > 1
        ? unknown
        : outputBinding(table.get(1)!),
    stderr: outputBinding(table.get(2)!),
  };
  return { table, output };
}

export function redirectEffect(
  redirect: ParsedShellRedirect,
): "stdin" | "stdout" | "stderr-into-stdout" | null {
  const { descriptor, fd, path, duplicates, duplicateFd, combined } =
    describeRedirect(redirect);
  if (combined) return "stdout";
  // Keep the read classifier's existing per-redirect rejection policy.
  const readFd = descriptor ?? String(fd);
  if (readFd === "0") return "stdin";
  if (readFd === "1") return "stdout";
  if (
    duplicateFd === 1 ||
    (!duplicates &&
      (path === null ||
        (path !== undefined && path.startsWith("/") && path !== "/dev/null")))
  )
    return readFd === "2" ? "stderr-into-stdout" : "stdout";
  return null;
}
