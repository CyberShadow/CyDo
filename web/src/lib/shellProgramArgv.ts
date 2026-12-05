import type { ParsedShellCommand } from "./shellParser";
import { basename } from "./shellStreamModel";
import type { shellArgumentWords } from "./shellFdTable";
import {
  PROGRAM_COMMANDS,
  type CommandSpec,
  type OptionSpec,
  type SubcommandGroup,
} from "./shellProgramSpecs";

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

type ProgramInvocation = Readonly<{
  prefix: ParsedShellInvocationPrefix;
  interpreter: ParsedShellInterpreter;
  interpreterIndex: number | null;
  spec: CommandSpec;
}>;

type ArgumentWords = ReturnType<typeof shellArgumentWords>;

export function resolveInvocation(
  command: ParsedShellCommand,
  args: ArgumentWords,
  source: string,
): ProgramInvocation | null {
  if (command.name.kind !== "literal") return null;
  const commandBasename = basename(command.name.value);
  if (commandBasename !== "env") {
    if (!Object.hasOwn(PROGRAM_COMMANDS, commandBasename)) return null;
    const info = PROGRAM_COMMANDS[commandBasename]!;
    return {
      prefix: { kind: "direct" },
      interpreter: {
        location: { kind: "command_name" },
        basename: commandBasename,
        language: info.language,
      },
      interpreterIndex: null,
      spec: info,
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
  if (!Object.hasOwn(PROGRAM_COMMANDS, interpreterBasename)) return null;
  const info = PROGRAM_COMMANDS[interpreterBasename]!;
  return {
    prefix: { kind: "env", assignments },
    interpreter: {
      location: { kind: "argument", index },
      basename: interpreterBasename,
      language: info.language,
    },
    interpreterIndex: index,
    spec: info,
  };
}

type Resolution =
  | { kind: "rejected"; reason: string }
  | {
      kind: "resolved";
      programs: readonly { argumentIndex: number }[];
      stdin: boolean;
    };

type OptionToken = { option: OptionSpec; attached?: string };

function optionTokens(spec: CommandSpec, word: string): OptionToken[] | null {
  const { options, syntax } = spec;
  const byName = (name: string) =>
    options.find((option) => option.names.includes(name));
  const exact = byName(word);
  if (exact) return [{ option: exact }];
  const equals = word.indexOf("=");
  if (word.startsWith("--") || syntax.long === "single-or-double") {
    if (equals === -1) return null;
    const option = byName(word.slice(0, equals));
    if (!option || (!syntax.longEquals && option.arity.kind !== "attached"))
      return null;
    if (
      option.arity.kind === "flag" ||
      option.arity.kind === "values" ||
      option.arity.kind === "rest"
    )
      return null;
    return [{ option, attached: word.slice(equals + 1) }];
  }

  if (syntax.clusters === "none") {
    if (!syntax.attachedValues) return null;
    const option = byName(word.slice(0, 2));
    return option &&
      (option.arity.kind === "value" || option.arity.kind === "attached")
      ? [{ option, attached: word.slice(2) }]
      : null;
  }

  const tokens: OptionToken[] = [];
  for (let index = 1; index < word.length; index++) {
    const option = byName("-" + word.charAt(index));
    if (!option) return null;
    const rest = word.slice(index + 1);
    if (option.arity.kind === "values" && rest) return null;
    if (option.arity.kind === "value" && rest) {
      // Legacy Nix splits letters into separate short options before consuming values.
      if (syntax.clusters === "legacy" && /^[A-Za-z]/.test(rest)) {
        tokens.push({ option, attached: "-" + rest.charAt(0) });
        index++;
        continue;
      }
      tokens.push({ option, attached: rest });
      break;
    }
    if (option.arity.kind === "attached" && syntax.clusters === "getopt") {
      const match = option.arity.pattern.exec(rest)?.[0];
      if (match === undefined) return null;
      tokens.push({ option, attached: match });
      index += match.length;
    } else {
      tokens.push({ option });
    }
  }
  return tokens;
}

function optionValueCount(arity: OptionSpec["arity"]): number {
  return arity.kind === "value" ? 1 : arity.kind === "values" ? arity.count : 0;
}

function validOptionValue(
  { arity }: OptionSpec,
  attached: string | undefined,
  word: ArgumentWords[number] | undefined,
): boolean {
  if (arity.kind !== "value" || arity.pattern === undefined) return true;
  const value = attached ?? (word?.kind === "literal" ? word.value : undefined);
  return value === undefined || arity.pattern.test(value);
}

function resolveArgv(
  spec: CommandSpec,
  argv: ArgumentWords,
  start: number,
): Resolution {
  const operands: number[] = [];
  const programs: number[] = [];
  const seenPrograms = new Set<NonNullable<OptionSpec["role"]>>();
  let optionsEnded = false;
  let selector = false;
  let displaced = false;
  let stdin = false;
  const matchesLiteral = (index: number, values: readonly string[]) => {
    const word = argv[index];
    return word?.kind === "literal" && values.includes(word.value);
  };
  const reject = (reason: string): Resolution => ({ kind: "rejected", reason });

  for (let index = start; index < argv.length; index++) {
    const word = argv[index]!;
    if (optionsEnded || (!spec.syntax.permute && operands.length > 0)) {
      operands.push(index);
      continue;
    }
    if (word.kind !== "literal") {
      if (spec.syntax.rejectDynamicOptions)
        return reject("non-literal word at option-capable position");
      operands.push(index);
      continue;
    }
    if (spec.syntax.endOfOptions.includes(word.value)) {
      if (spec.syntax.restAfterEndOfOptions) break;
      optionsEnded = true;
      continue;
    }
    if (word.value === "-") {
      if (spec.syntax.loneDash === "ignore") continue;
      if (spec.syntax.loneDash === "reject") return reject("unknown option");
    }
    if (word.value === "-" || !word.value.startsWith("-")) {
      operands.push(index);
      continue;
    }
    const tokens = optionTokens(spec, word.value);
    if (!tokens) return reject("unknown option");
    for (const { option, attached } of tokens) {
      const { arity, role } = option;
      if (arity.kind === "rest") {
        if (index + 1 >= argv.length) return reject("missing option value");
        index = argv.length;
        break;
      }
      if (
        arity.kind === "attached" &&
        attached !== undefined &&
        arity.pattern.exec(attached)?.[0] !== attached
      ) {
        return reject("invalid attached option value");
      }
      const optionValue = index + 1;
      if (
        attached === undefined &&
        arity.kind === "value" &&
        arity.optionLikeValue
      ) {
        const next = argv[optionValue];
        if (
          next === undefined ||
          (next.kind === "literal" && next.value.startsWith("-"))
        ) {
          if (arity.optionLikeValue === "omit") continue;
          return reject("missing option value");
        }
      }
      if (attached === undefined) {
        index += optionValueCount(arity);
        if (index >= argv.length) return reject("missing option value");
      }
      if (!validOptionValue(option, attached, argv[optionValue]))
        return reject("invalid option value");
      if (role?.kind === "program" || role?.kind === "side-program") {
        if (
          attached === "" ||
          (attached === undefined && matchesLiteral(optionValue, [""]))
        ) {
          if (option.emptyProgram === "ignore") continue;
          return reject("empty program value");
        }
        if (attached !== undefined) return reject("attached program value");
        if (role.kind === "program") {
          if (role.repeat === "reject" && seenPrograms.has(role))
            return reject(role.reason ?? "repeated program option");
          seenPrograms.add(role);
          displaced = true;
        }
        programs.push(optionValue);
      } else if (role?.kind === "program-file") {
        if (arity.kind === "value") {
          const word = argv[optionValue];
          const fileValue =
            attached ?? (word?.kind === "literal" ? word.value : undefined);
          if (fileValue?.trim() === "") return reject("empty program file");
        }
        if (role.repeat === "reject") {
          if (seenPrograms.has(role))
            return reject("repeated program-file option");
          seenPrograms.add(role);
        }
        displaced = true;
        stdin ||=
          arity.kind === "value" &&
          (attached === undefined
            ? matchesLiteral(optionValue, role.stdinValues)
            : role.stdinValues.includes(attached));
      } else if (role?.kind === "operand-programs") {
        selector = true;
      }
      optionsEnded ||= option.terminates === true;
    }
  }

  if (
    selector &&
    spec.programArgvPrefixes &&
    !spec.programArgvPrefixes.some(
      (words) =>
        words.length === (operands[0] ?? argv.length) - start &&
        words.every((word, index) => matchesLiteral(start + index, [word])),
    )
  )
    return reject("unsupported program option sequence");

  const layout = selector
    ? spec.operands
    : (spec.operandsWithoutSelector ?? spec.operands);
  let noProgram = !displaced;
  if (!displaced || spec.programsAlongsideOptions) {
    switch (layout.kind) {
      case "script": {
        const first = operands[0];
        if (first !== undefined) {
          stdin ||=
            (!optionsEnded || layout.stdinAfterTerminator !== false) &&
            matchesLiteral(first, layout.stdinValues);
          noProgram = stdin;
        }
        break;
      }
      case "program": {
        const operand = operands[layout.index];
        if (operand !== undefined) {
          programs.push(operand);
          noProgram = false;
        }
        break;
      }
      case "none":
      case "programs": {
        const ordinary = operands.filter(
          (index) => !matchesLiteral(index, layout.stdinValues ?? []),
        );
        if (layout.max !== undefined && ordinary.length > layout.max)
          return reject("too many operands");
        stdin ||= ordinary.length < operands.length;
        if (layout.kind === "programs") {
          const selected = ordinary.slice(layout.from);
          programs.push(...selected);
          noProgram &&= selected.length === 0;
        }
        break;
      }
    }
  }
  const stdinArgv =
    spec.stdinArgv?.some(
      (values) =>
        argv.length - start === values.length &&
        values.every((value, index) => matchesLiteral(start + index, [value])),
    ) ?? true;
  return {
    kind: "resolved",
    programs: programs.flatMap((argumentIndex) => {
      const argument = argv[argumentIndex]!;
      return argument.kind === "literal" && "projection" in argument
        ? [{ argumentIndex }]
        : [];
    }),
    stdin: stdin || (spec.stdinWhenNoProgram && noProgram && stdinArgv),
  };
}

export function resolveProgramCommand(
  command: ParsedShellCommand,
  argv: ArgumentWords,
  source: string,
) {
  const invocation = resolveInvocation(command, argv, source);
  if (!invocation) return null;
  const { spec, interpreterIndex, ...result } = invocation;
  const posixlyCorrect = ({ name }: { name: string }) =>
    name === "POSIXLY_CORRECT";
  if (
    spec.syntax.permute &&
    (command.assignments.some(posixlyCorrect) ||
      (result.prefix.kind === "env" &&
        result.prefix.assignments.some(posixlyCorrect)))
  )
    return {
      ...result,
      resolution: {
        kind: "rejected",
        reason: "POSIXLY_CORRECT assignment",
      } satisfies Resolution,
    };
  let start = (interpreterIndex ?? -1) + 1;
  if (spec.subcommands?.globalOptions) {
    const global = { ...spec, options: spec.subcommands.globalOptions };
    while (start < argv.length) {
      const word = argv[start]!;
      if (
        word.kind !== "literal" ||
        !word.value.startsWith("-") ||
        word.value === "-"
      )
        break;
      const tokens = optionTokens(global, word.value);
      if (tokens === null) {
        return {
          ...result,
          resolution: {
            kind: "rejected",
            reason: "unknown global option",
          } satisfies Resolution,
        };
      }
      start++;
      for (const { option, attached } of tokens) {
        if (!validOptionValue(option, attached, argv[start])) {
          return {
            ...result,
            resolution: {
              kind: "rejected",
              reason: "invalid global option value",
            } satisfies Resolution,
          };
        }
        if (attached === undefined) start += optionValueCount(option.arity);
      }
      if (start > argv.length) {
        return {
          ...result,
          resolution: {
            kind: "rejected",
            reason: "missing global option value",
          } satisfies Resolution,
        };
      }
    }
  }
  let commandSpec = spec;
  let group: SubcommandGroup | undefined = spec.subcommands;
  while (group !== undefined) {
    const word = argv[start++];
    const found: CommandSpec | SubcommandGroup | undefined =
      word?.kind === "literal" && Object.hasOwn(group.commands, word.value)
        ? group.commands[word.value]
        : undefined;
    if (found === undefined) {
      return {
        ...result,
        resolution: {
          kind: "rejected",
          reason: "unknown subcommand",
        } satisfies Resolution,
      };
    }
    if ("commands" in found) {
      group = found;
    } else {
      commandSpec = found;
      group = undefined;
    }
  }
  return { ...result, resolution: resolveArgv(commandSpec, argv, start) };
}
