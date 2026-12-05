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

export type SubcommandGroup = Readonly<{
  commands: Readonly<Record<string, CommandSpec | SubcommandGroup>>;
}>;

export type CommandSpec = Readonly<{
  language: string;
  syntax: CommandSyntax;
  options: readonly OptionSpec[];
  operands: OperandLayout;
  operandsWithoutSelector?: OperandLayout;
  stdinWhenNoProgram: boolean;
  stdinArgv?: readonly (readonly string[])[];
  subcommands?: Readonly<{ globalOptions: readonly OptionSpec[] | null }> &
    SubcommandGroup;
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

function pair(...names: string[]): OptionSpec {
  return { names, arity: { kind: "values", count: 2 } };
}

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

const jq: CommandSpec = {
  language: "jq",
  syntax: { ...getoptSyntax, permute: true },
  options: [
    ...flags(
      "-n",
      "--null-input",
      "-R",
      "--raw-input",
      "-s",
      "--slurp",
      "-c",
      "--compact-output",
      "-r",
      "--raw-output",
      "--raw-output0",
      "-j",
      "--join-output",
      "-a",
      "--ascii-output",
      "-S",
      "--sort-keys",
      "-C",
      "--color-output",
      "-M",
      "--monochrome-output",
      "--tab",
      "--unbuffered",
      "--stream",
      "--stream-errors",
      "--seq",
      "--args",
      "--jsonargs",
      "-e",
      "--exit-status",
    ),
    {
      names: ["-f", "--from-file"],
      arity: { kind: "flag" },
      role: { kind: "program-file", stdinValues: [] },
    },
    value("-L", "--library-path"),
    value("--indent"),
    pair("--arg"),
    pair("--argjson"),
    pair("--slurpfile"),
    pair("--rawfile"),
  ],
  operands: { kind: "program", index: 0 },
  stdinWhenNoProgram: false,
};

const ghBase: CommandSpec = {
  language: "jq",
  syntax: { ...getoptSyntax, longEquals: true, permute: true },
  options: [],
  operands: { kind: "none" },
  stdinWhenNoProgram: false,
};

function ghCommand(...options: OptionSpec[]): CommandSpec {
  return { ...ghBase, options: [program("reject", "-q", "--jq"), ...options] };
}

const gh: CommandSpec = {
  ...ghBase,
  subcommands: {
    globalOptions: null,
    commands: {
      api: ghCommand(
        attached("--allow-escape-sequences", /^(?:true|false)$/),
        value("--cache"),
        value("-F", "--field"),
        value("-H", "--header"),
        value("--hostname"),
        attached("-i", /^=(?:true|false)$|^/),
        attached("--include", /^(?:true|false)$/),
        value("--input"),
        value("-X", "--method"),
        attached("--paginate", /^(?:true|false)$/),
        value("-p", "--preview"),
        value("-f", "--raw-field"),
        attached("--silent", /^(?:true|false)$/),
        attached("--slurp", /^(?:true|false)$/),
        value("-t", "--template"),
        attached("--verbose", /^(?:true|false)$/),
      ),
      run: {
        commands: {
          view: ghCommand(
            value("-a", "--attempt"),
            attached("--exit-status", /^(?:true|false)$/),
            value("-j", "--job"),
            value("--json"),
            attached("--log", /^(?:true|false)$/),
            attached("--log-failed", /^(?:true|false)$/),
            value("-t", "--template"),
            attached("-v", /^=(?:true|false)$|^/),
            attached("--verbose", /^(?:true|false)$/),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
          list: ghCommand(
            attached("-a", /^=(?:true|false)$|^/),
            attached("--all", /^(?:true|false)$/),
            value("-b", "--branch"),
            value("-c", "--commit"),
            value("--created"),
            value("-e", "--event"),
            value("--json"),
            value("-L", "--limit"),
            value("-s", "--status"),
            value("-t", "--template"),
            value("-u", "--user"),
            value("-w", "--workflow"),
            value("-R", "--repo"),
          ),
        },
      },
      pr: {
        commands: {
          view: ghCommand(
            attached("-c", /^=(?:true|false)$|^/),
            attached("--comments", /^(?:true|false)$/),
            value("--json"),
            value("-t", "--template"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
          list: ghCommand(
            value("--app"),
            value("-a", "--assignee"),
            value("-A", "--author"),
            value("-B", "--base"),
            attached("-d", /^=(?:true|false)$|^/),
            attached("--draft", /^(?:true|false)$/),
            value("-H", "--head"),
            value("--json"),
            value("-l", "--label"),
            value("-L", "--limit"),
            value("-S", "--search"),
            value("-s", "--state"),
            value("-t", "--template"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
          checks: ghCommand(
            attached("--fail-fast", /^(?:true|false)$/),
            value("-i", "--interval"),
            value("--json"),
            attached("--required", /^(?:true|false)$/),
            value("-t", "--template"),
            attached("--watch", /^(?:true|false)$/),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
        },
      },
      issue: {
        commands: {
          view: ghCommand(
            attached("-c", /^=(?:true|false)$|^/),
            attached("--comments", /^(?:true|false)$/),
            value("--json"),
            value("-t", "--template"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
          list: ghCommand(
            value("--app"),
            value("-a", "--assignee"),
            value("-A", "--author"),
            value("--json"),
            value("-l", "--label"),
            value("-L", "--limit"),
            value("--mention"),
            value("-m", "--milestone"),
            value("-S", "--search"),
            value("-s", "--state"),
            value("-t", "--template"),
            value("--type"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
        },
      },
      search: {
        commands: {
          issues: ghCommand(
            value("--app"),
            attached("--archived", /^(?:true|false)$/),
            value("--assignee"),
            value("--author"),
            value("--closed"),
            value("--commenter"),
            value("--comments"),
            value("--created"),
            attached("--include-prs", /^(?:true|false)$/),
            value("--interactions"),
            value("--involves"),
            value("--json"),
            value("--label"),
            value("--language"),
            value("-L", "--limit"),
            attached("--locked", /^(?:true|false)$/),
            value("--match"),
            value("--mentions"),
            value("--milestone"),
            attached("--no-assignee", /^(?:true|false)$/),
            attached("--no-label", /^(?:true|false)$/),
            attached("--no-milestone", /^(?:true|false)$/),
            attached("--no-project", /^(?:true|false)$/),
            value("--order"),
            value("--owner"),
            value("--project"),
            value("--reactions"),
            value("-R", "--repo"),
            value("--search-type"),
            value("--sort"),
            value("--state"),
            value("--team-mentions"),
            value("-t", "--template"),
            value("--updated"),
            value("--visibility"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
          ),
          prs: ghCommand(
            value("--app"),
            attached("--archived", /^(?:true|false)$/),
            value("--assignee"),
            value("--author"),
            value("-B", "--base"),
            value("--checks"),
            value("--closed"),
            value("--commenter"),
            value("--comments"),
            value("--created"),
            attached("--draft", /^(?:true|false)$/),
            value("-H", "--head"),
            value("--interactions"),
            value("--involves"),
            value("--json"),
            value("--label"),
            value("--language"),
            value("-L", "--limit"),
            attached("--locked", /^(?:true|false)$/),
            value("--match"),
            value("--mentions"),
            attached("--merged", /^(?:true|false)$/),
            value("--merged-at"),
            value("--milestone"),
            attached("--no-assignee", /^(?:true|false)$/),
            attached("--no-label", /^(?:true|false)$/),
            attached("--no-milestone", /^(?:true|false)$/),
            attached("--no-project", /^(?:true|false)$/),
            value("--order"),
            value("--owner"),
            value("--project"),
            value("--reactions"),
            value("-R", "--repo"),
            value("--review"),
            value("--review-requested"),
            value("--reviewed-by"),
            value("--sort"),
            value("--state"),
            value("--team-mentions"),
            value("-t", "--template"),
            value("--updated"),
            value("--visibility"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
          ),
          code: ghCommand(
            value("--extension"),
            value("--filename"),
            value("--json"),
            value("--language"),
            value("-L", "--limit"),
            value("--match"),
            value("--owner"),
            value("-R", "--repo"),
            value("--size"),
            value("-t", "--template"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
          ),
        },
      },
      repo: {
        commands: {
          view: ghCommand(
            value("-b", "--branch"),
            value("--json"),
            value("-t", "--template"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
          ),
        },
      },
      release: {
        commands: {
          view: ghCommand(
            value("--json"),
            value("-t", "--template"),
            attached("-w", /^=(?:true|false)$|^/),
            attached("--web", /^(?:true|false)$/),
            value("-R", "--repo"),
          ),
        },
      },
    },
  },
};

export const PROGRAM_COMMANDS: Readonly<Record<string, CommandSpec>> = {
  jq,
  gh,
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
