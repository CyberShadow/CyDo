import {
  unknownOutput,
  type OutputBinding,
  type ProcessOutput,
} from "./contentFlow";
import { resolvePosixPath } from "./localFileLinks";
import {
  assertValidParsedShellDocument,
  foldParsedShellUnit,
  type ParsedShellCommand,
  type ParsedShellCommandId,
  type ParsedShellDocument,
  type ParsedShellRedirect,
} from "./shellParser";

type PipeBinding = Readonly<{
  kind: "pipe";
  consumerId: ParsedShellCommandId | undefined;
}>;

export type ShellFdBinding =
  | OutputBinding
  | PipeBinding
  | { kind: "source"; redirectId: number }
  | { kind: "inherited-stdin" };

const unknown = { kind: "unknown" } as const;
type OutgoingPipe = {
  binding: PipeBinding;
  operator: "|" | "|&";
};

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

export function resolveOutputPath(
  path: string,
  mode: "overwrite" | "append",
  cwd: string,
):
  | OutputBinding
  | { kind: "descriptor"; fd: 1 | 2 }
  | { kind: "unsupported-device" }
  | { kind: "unsupported-directory" } {
  if (/(?:\/|(?:^|\/)\.{1,2})$/.test(path)) {
    return { kind: "unsupported-directory" };
  }
  // For a relative-to-unknown cwd, checking from / conservatively identifies
  // a path that could name a device.
  const normalized = resolvePosixPath("/" + cwd, path);
  const absolute = path.startsWith("/") || cwd.startsWith("/");
  let device: OutputBinding | { kind: "descriptor"; fd: 1 | 2 };
  switch (normalized) {
    case "/dev/null":
      device = { kind: "discard" };
      break;
    case "/dev/stdout":
    case "/dev/fd/1":
      device = { kind: "descriptor", fd: 1 };
      break;
    case "/dev/stderr":
    case "/dev/fd/2":
      device = { kind: "descriptor", fd: 2 };
      break;
    default:
      return normalized.startsWith("/dev/") || normalized.startsWith("/proc/")
        ? { kind: "unsupported-device" }
        : { kind: "file", path, mode };
  }
  return absolute ? device : { kind: "unsupported-device" };
}

export function bindOutputPath(
  target: Exclude<
    ReturnType<typeof resolveOutputPath>,
    { kind: "unsupported-device" | "unsupported-directory" }
  >,
  table: ReadonlyMap<number, ShellFdBinding>,
): ShellFdBinding {
  return target.kind === "descriptor" ? table.get(target.fd)! : target;
}

export function shellFdTable(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
  inherited: ProcessOutput,
): ReadonlyMap<number, ShellFdBinding> {
  return shellDescriptors(document, inherited).forCommand(commandId).table;
}

export function commandOutput(
  document: ParsedShellDocument,
  commandId: ParsedShellCommandId,
  inherited: ProcessOutput,
): ProcessOutput {
  return shellDescriptors(document, inherited).forCommand(commandId).output;
}

export function outputBinding(fd: ShellFdBinding): OutputBinding {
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
  // Non-semantic flow analysis uses an unknown directory.
  directoryFor: (commandId: ParsedShellCommandId) => string = () => "",
) {
  assertValidParsedShellDocument(document);
  const pipeInputs = new Map<ParsedShellCommandId, PipeBinding>();
  const pipeOutputs = new Map<ParsedShellCommandId, OutgoingPipe>();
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
          const operator = unit.operators[index]?.text;
          if (operator !== "|" && operator !== "|&") continue;
          const next = children[index + 1] ?? undefined;
          const target = unit.children[index + 1]!;
          const simple =
            target.kind === "command" ||
            (target.kind === "redirected_statement" &&
              target.body.kind === "command");
          const binding: PipeBinding = {
            kind: "pipe",
            consumerId: simple ? next : undefined,
          };
          if (next !== undefined) pipeInputs.set(next, binding);
          if (id !== null) pipeOutputs.set(id, { operator, binding });
        }
      }
      return children.at(-1) ?? null;
    },
  );
  const inheritedOutput = context.degradesInheritedOutput
    ? unknownOutput
    : inherited;

  return {
    hasOutgoingPipe: (commandId: ParsedShellCommandId) =>
      pipeOutputs.has(commandId),
    forCommand: (commandId: ParsedShellCommandId) => {
      const owner = document.commands[commandId];
      if (owner === undefined || owner.id !== commandId)
        throw new Error("command id invariant");
      return replayRedirects(
        document,
        owner,
        inheritedOutput,
        pipeInputs.get(commandId),
        pipeOutputs.get(commandId),
        directoryFor(commandId),
      );
    },
  };
}

function replayRedirects(
  document: ParsedShellDocument,
  owner: ParsedShellCommand,
  inherited: ProcessOutput,
  pipeIn: PipeBinding | undefined,
  pipeOut: OutgoingPipe | undefined,
  cwd: string,
) {
  const redirects = owner.redirectIds
    .map((id) => document.redirects[id]!)
    .sort((a, b) => a.span.start - b.span.start || a.span.end - b.span.end);
  const table = new Map<number, ShellFdBinding>([
    [0, pipeIn ?? { kind: "inherited-stdin" }],
    [1, pipeOut?.binding ?? inherited.stdout],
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
    const target =
      typeof path === "string" && (!duplicates || both)
        ? resolveOutputPath(
            path,
            redirect.operator.endsWith(">>") ? "append" : "overwrite",
            cwd,
          )
        : null;
    const binding =
      target === null ||
      target.kind === "unsupported-device" ||
      target.kind === "unsupported-directory" ||
      (redirect.operator === "<" && target.kind !== "descriptor")
        ? unknown
        : bindOutputPath(target, table);
    if (both) {
      table.set(1, binding);
      table.set(2, binding);
    } else {
      table.set(fd, binding);
    }
  }
  if (pipeOut?.operator === "|&") table.set(2, table.get(1)!);
  const ambiguousStdout = stdoutRedirects > 1;
  const stdoutWithoutPipe = ambiguousStdout
    ? unknown
    : outputBinding(table.get(1)!);
  const output: ProcessOutput = {
    stdout: pipeOut === undefined ? stdoutWithoutPipe : unknown,
    stderr: outputBinding(table.get(2)!),
  };
  return {
    cwd,
    table,
    output,
    stdoutWithoutPipe,
    routablePipe: ambiguousStdout ? undefined : pipeOut?.binding,
  };
}

export function redirectEffect(
  redirect: ParsedShellRedirect,
  cwd: string,
): "stdin" | "stdout" | "stderr-into-stdout" | null {
  const { descriptor, fd, path, duplicates, duplicateFd, combined } =
    describeRedirect(redirect);
  if (combined) return "stdout";
  // Keep the read classifier's existing per-redirect rejection policy.
  const readFd = descriptor ?? String(fd);
  if (readFd === "0") return "stdin";
  if (readFd === "1") return "stdout";
  const outputEffect = readFd === "2" ? "stderr-into-stdout" : "stdout";
  if (duplicateFd === 1) return outputEffect;
  if (duplicates || path === undefined) return null;
  if (path === null) return outputEffect;
  switch (resolveOutputPath(path, "overwrite", cwd).kind) {
    case "descriptor":
    case "unsupported-device":
    case "unsupported-directory":
      return outputEffect;
    case "file":
      return path.startsWith("/") ? outputEffect : null;
    default:
      return null;
  }
}
