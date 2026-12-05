type Arity =
  | { kind: "flag" }
  | { kind: "value"; optionLikeValue?: "reject" | "omit"; pattern?: RegExp }
  | { kind: "values"; count: 2 }
  | { kind: "attached"; pattern: RegExp }
  | { kind: "rest" };

type Role =
  | { kind: "program"; repeat: "each" | "reject" }
  | { kind: "side-program" }
  | { kind: "program-file"; stdinValues: readonly string[] }
  | { kind: "operand-programs" };

export type OptionSpec = Readonly<{
  names: readonly string[];
  arity: Arity;
  role?: Role;
  terminates?: true;
  emptyProgram?: "ignore";
}>;

type CommandSyntax = Readonly<{
  clusters: "none" | "getopt" | "expand";
  attachedValues: boolean;
  long: "double" | "single-or-double";
  longEquals: boolean;
  permute: boolean;
  endOfOptions: readonly string[];
  loneDash: "operand" | "ignore" | "reject";
  restAfterEndOfOptions?: true;
  rejectDynamicOptions?: true;
}>;

type OperandLayout =
  | {
      kind: "script";
      stdinValues: readonly string[];
      stdinAfterTerminator?: false;
    }
  | { kind: "program"; index: number }
  | {
      kind: "programs";
      from: number;
      max?: number;
      stdinValues?: readonly string[];
    }
  | { kind: "none"; max?: number; stdinValues?: readonly string[] };

export type CommandSpec = Readonly<{
  language: string;
  syntax: CommandSyntax;
  options: readonly OptionSpec[];
  operands: OperandLayout;
  operandsWithoutSelector?: OperandLayout;
  stdinWhenNoProgram: boolean;
  stdinArgv?: readonly (readonly string[])[];
  programArgvPrefixes?: readonly (readonly string[])[];
}>;

const defaultSyntax = {
  clusters: "none",
  attachedValues: false,
  long: "double",
  longEquals: false,
  permute: false,
  endOfOptions: ["--"],
  loneDash: "reject",
} satisfies CommandSyntax;

const operandSyntax = { ...defaultSyntax, loneDash: "operand" } as const;
const getoptSyntax = { ...operandSyntax, clusters: "getopt" } as const;

const script = { kind: "script", stdinValues: ["-"] } as const;

function flags(...names: string[]): OptionSpec[] {
  return names.map((name) => ({ names: [name], arity: { kind: "flag" } }));
}

function value(...names: string[]): OptionSpec {
  return { names, arity: { kind: "value" } };
}

function program(repeat: "each" | "reject", ...names: string[]): OptionSpec {
  return { ...value(...names), role: { kind: "program", repeat } };
}

function attached(name: string, pattern: RegExp): OptionSpec {
  return { names: [name], arity: { kind: "attached", pattern } };
}

const python: CommandSpec = {
  language: "python",
  syntax: getoptSyntax,
  options: [
    { ...program("reject", "-c"), terminates: true },
    {
      ...value("-m"),
      role: { kind: "program-file", stdinValues: [] },
      terminates: true,
    },
    value("-W"),
    value("-X"),
    ...flags(
      "-b",
      "-B",
      "-d",
      "-E",
      "-i",
      "-I",
      "-O",
      "-P",
      "-q",
      "-s",
      "-S",
      "-u",
      "-v",
      "-x",
    ),
  ],
  operands: script,
  stdinWhenNoProgram: true,
};

const nodeProgram = program("reject", "-e", "--eval", "-pe");
const requiredNonOptionValue = {
  kind: "value",
  optionLikeValue: "reject",
} as const;

const node: CommandSpec = {
  language: "javascript",
  syntax: { ...operandSyntax, longEquals: true },
  options: [
    { ...nodeProgram, arity: requiredNonOptionValue },
    {
      ...nodeProgram,
      names: ["-p", "--print"],
      arity: { kind: "value", optionLikeValue: "omit" },
    },
    { names: ["--input-type"], arity: requiredNonOptionValue },
    { names: ["-r", "--require"], arity: requiredNonOptionValue },
    { names: ["--import"], arity: requiredNonOptionValue },
    ...flags(
      "--no-warnings",
      "--experimental-strip-types",
      "--experimental-vm-modules",
      "--experimental-websocket",
      "--enable-source-maps",
    ),
  ],
  operands: script,
  stdinWhenNoProgram: true,
};

const rProgram: OptionSpec = {
  ...program("each", "-e"),
  arity: { kind: "value", pattern: /^\s*[^-\s]/ },
};

const shell: CommandSpec = {
  language: "bash",
  syntax: {
    ...defaultSyntax,
    endOfOptions: ["--", "-"],
    rejectDynamicOptions: true,
  },
  options: [
    {
      names: ["-c", "-lc", "-cl"],
      arity: { kind: "flag" },
      role: { kind: "operand-programs" },
    },
    ...flags("-l"),
  ],
  operands: { kind: "programs", from: 0, max: 1 },
  operandsWithoutSelector: { kind: "script", stdinValues: [] },
  stdinWhenNoProgram: true,
  stdinArgv: [[], ["-"]],
  programArgvPrefixes: [
    ["-c"],
    ["-lc"],
    ["-cl"],
    ["-l", "-c"],
    ["-c", "-l"],
    ["-c", "--"],
  ],
};

export const PROGRAM_COMMANDS: Readonly<Record<string, CommandSpec>> = {
  python,
  python3: python,
  node,
  nodejs: node,
  perl: {
    language: "perl",
    syntax: getoptSyntax,
    options: [
      program("each", "-e", "-E"),
      value("-I"),
      value("-M"),
      value("-m"),
      attached("-0", /^(?!x)[0-7]{0,3}/),
      attached("-l", /^(?!0x)(?:0[0-7]{0,3}|[0-7]{0,3})/),
      attached("-i", /^.*/s),
      attached("-F", /^.*/s),
      ...flags(
        "-a",
        "-c",
        "-n",
        "-p",
        "-s",
        "-t",
        "-T",
        "-U",
        "-w",
        "-W",
        "-X",
      ),
    ],
    operands: script,
    stdinWhenNoProgram: true,
  },
  ruby: {
    language: "ruby",
    syntax: getoptSyntax,
    options: [
      program("each", "-e"),
      value("-r"),
      value("-I"),
      ...flags("-n", "-p", "-l", "-a", "-w"),
    ],
    operands: script,
    stdinWhenNoProgram: true,
  },
  lua: {
    language: "lua",
    syntax: { ...operandSyntax, attachedValues: true },
    options: [
      { ...program("each", "-e"), arity: requiredNonOptionValue },
      { ...value("-l"), arity: requiredNonOptionValue },
    ],
    operands: { ...script, stdinAfterTerminator: false },
    stdinWhenNoProgram: true,
  },
  php: {
    language: "php",
    syntax: { ...getoptSyntax, restAfterEndOfOptions: true },
    options: [program("reject", "-r"), value("-d"), ...flags("-n")],
    operands: { kind: "script", stdinValues: [] },
    stdinWhenNoProgram: true,
  },
  R: {
    language: "r",
    syntax: { ...defaultSyntax, endOfOptions: [], loneDash: "ignore" },
    options: [
      rProgram,
      ...flags(
        "--vanilla",
        "--no-echo",
        "--quiet",
        "-q",
        "--slave",
        "--no-save",
        "--no-restore",
      ),
    ],
    operands: { kind: "none", max: 0 },
    stdinWhenNoProgram: true,
  },
  Rscript: {
    language: "r",
    syntax: { ...operandSyntax, endOfOptions: [] },
    options: [rProgram, ...flags("--vanilla", "--verbose")],
    operands: script,
    stdinWhenNoProgram: false,
  },
  bash: shell,
  sh: shell,
  zsh: shell,
};
