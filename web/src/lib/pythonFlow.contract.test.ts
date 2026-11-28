import grammar from "../../node_modules/tree-sitter-python/src/node-types.json";
import { beforeAll, expect, it, vi } from "vitest";
import type { Node } from "web-tree-sitter";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { buildFlowSourceTree, resolveFlowLanguage } from "./contentFlow";
import { analyzePythonScript, pythonNodeTreatment } from "./pythonFlow";
import {
  classifyPythonShape,
  pythonGrammarShapes,
} from "./pythonGrammarShapes";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { ScopeInfo } from "./pythonScope";
import { withTreeSitterTree } from "./treeSitterTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

function analyze(script: string) {
  return withTreeSitterTree("python", script, (root) =>
    analyzePythonScript(root, script),
  );
}

type GrammarType = {
  type: string;
  named: boolean;
  subtypes?: GrammarType[];
};

it("classifies exactly the named statement and expression kinds in the pinned grammar", () => {
  const byName = new Map<string, GrammarType>(
    grammar.filter((node) => node.named).map((node) => [node.type, node]),
  );
  function concreteTypes(name: string): string[] {
    const node = byName.get(name)!;
    return node.subtypes
      ? node.subtypes
          .filter((subtype) => subtype.named)
          .flatMap((subtype) => concreteTypes(subtype.type))
      : [node.type];
  }
  const expected = new Set([
    ...[
      "_simple_statement",
      "_compound_statement",
      "expression",
      "primary_expression",
      "pattern",
    ].flatMap(concreteTypes),
    "keyword_argument",
    "pair",
    "list_splat",
    "dictionary_splat",
    "parenthesized_list_splat",
    "slice",
    "interpolation",
    "format_expression",
    "yield",
    "await",
    "expression_list",
    "conditional_expression",
  ]);
  expect(Object.keys(pythonNodeTreatment).sort()).toEqual([...expected].sort());
  for (const treatment of Object.values(pythonNodeTreatment)) {
    expect(["statement", "expression", "opaque", "syntax"]).toContain(
      treatment,
    );
  }
});

it("classifies each pinned grammar node and field variant exactly once", () => {
  const shapes = [...pythonGrammarShapes()];
  const distinct = new Set(shapes.map((shape) => JSON.stringify(shape)));
  expect(distinct.size).toBe(shapes.length);
  const unsupportedOwners = new Set([
    "_compound_statement",
    "_simple_statement",
    "aliased_import",
    "argument_list",
    "assignment",
    "augmented_assignment",
    "block",
    "case_clause",
    "case_pattern",
    "chevron",
    "class_pattern",
    "comment",
    "complex_pattern",
    "constrained_type",
    "decorator",
    "default_parameter",
    "dict_pattern",
    "dictionary_splat_pattern",
    "dotted_name",
    "elif_clause",
    "else_clause",
    "escape_interpolation",
    "escape_sequence",
    "except_clause",
    "expression",
    "finally_clause",
    "for_in_clause",
    "format_specifier",
    "generic_type",
    "if_clause",
    "import_prefix",
    "keyword_pattern",
    "keyword_separator",
    "lambda_parameters",
    "line_continuation",
    "member_type",
    "module",
    "parameter",
    "parameters",
    "pattern",
    "pattern_list",
    "positional_separator",
    "primary_expression",
    "relative_import",
    "splat_pattern",
    "splat_type",
    "string_content",
    "string_end",
    "string_start",
    "type",
    "type_conversion",
    "type_parameter",
    "typed_default_parameter",
    "typed_parameter",
    "union_pattern",
    "union_type",
    "wildcard_import",
    "with_clause",
    "with_item",
  ]);
  // These three anonymous tokens share a spelling with a treated owner.
  const treatedTokens = new Set(["await", "lambda", "yield"]);
  const expectedUnsupported = shapes.filter((shape) =>
    shape.named
      ? unsupportedOwners.has(shape.node)
      : !treatedTokens.has(shape.node),
  );
  expect(
    shapes.filter(
      (shape) =>
        classifyPythonShape(pythonNodeTreatment, shape) === "unsupported",
    ),
  ).toEqual(expectedUnsupported);
  expect(
    classifyPythonShape(pythonNodeTreatment, {
      node: "call",
      named: true,
      field: "arguments",
      child: { type: "block", named: true },
      multiple: false,
    }),
  ).toBe("unsupported");
});

it("renders a plain Python leaf for an unknown syntax node type", () => {
  const script = 'open("out.md", "w").write("payload")';
  const root = { type: "synthetic_unknown_node" } as Node;
  expect(buildFlowSourceTree(analyzePythonScript(root, script))).toEqual({
    language: "python",
    text: script,
    segments: [{ kind: "text", span: { start: 0, end: script.length } }],
  });
});

const setup = 's = "payload"\nopen("a.md", "w").write(s)';
const secondWrite = 'open("b.py", "w").write';
const unaffected = 'open("control.md", "w").write("control")';

export const flowThroughCases = [
  ["list display and index", `${secondWrite}([s][0])`],
  ["tuple unpacking", `(t,) = (s,)\n${secondWrite}(t)`],
  ["implicit tuple", `pair = 1, s\n${secondWrite}(pair[1])`],
  ["dictionary value", `${secondWrite}({"key": s}["key"])`],
  [
    "attribute store and load",
    `from types import SimpleNamespace\nobj = SimpleNamespace()\nobj.value = s\n${secondWrite}(obj.value)`,
  ],
  ["subscript store", `items = [None]\nitems[0] = s\n${secondWrite}(items[0])`],
  ["user-function argument", `def save(t):\n    ${secondWrite}(t)\nsave(s)`],
  ["return value", `def identity(t): return t\n${secondWrite}(identity(s))`],
  ["lambda capture", `save = lambda: ${secondWrite}(s)\nsave()`],
  ["def free variable", `def save(): ${secondWrite}(s)\nsave()`],
  ["class binding", `class C:\n    t = s\n${secondWrite}(C.t)`],
  ["comprehension element", `[${secondWrite}(s) for _ in [0]]`],
  ["generator expression", `next(${secondWrite}(s) for _ in [0])`],
  ["set comprehension", `{${secondWrite}(s) for _ in [0]}`],
  ["dictionary comprehension", `{k: ${secondWrite}(s) for k in [0]}`],
  ...[
    ["f-string", 'f"{s}"'],
    ["format specifier", 'f"{1:{s}}"'],
    ["adjacent f-strings", 'f"prefix " f"{s}"'],
    ["template string", 't"{s}"'],
    ["adjacent template strings", 't"prefix " t"{s}"'],
    ["set display", "{s}"],
    ["unary operator", "+s"],
    ["percent formatting", '"%s" % s'],
    ["str.format", '"{}".format(s)'],
    ["str.join", '"".join([s])'],
    ["slice", "s[:]"],
    ["index", "s[0]"],
    ["repetition", "s * 2"],
    ["str.upper", "s.upper()"],
    ["or", "None or s"],
    ["conditional non-text join", "s if True else None"],
    ["walrus", "(t := s)"],
    ["starred arguments", "*[s]"],
    ["keyword unpacking", '**{"text": s}'],
  ].map(([name, expression]) => [name, `${secondWrite}(${expression})`]),
  [
    "global assignment",
    `def remember(t):\n    global saved\n    saved = t\nremember(s)\n${secondWrite}(saved)`,
  ],
  [
    "loop-carried binding",
    `t = ""\nfor _ in [0, 1]:\n    ${secondWrite}(t)\n    t = t + s`,
  ],
  [
    "try handler entry",
    `t = ""\ntry:\n    t = s\n    t = "" if False else t\n    raise ValueError\nexcept ValueError:\n    ${secondWrite}(t)`,
  ],
  [
    "non-handle context manager",
    `from contextlib import nullcontext\nwith nullcontext(s) as t:\n    ${secondWrite}(t)`,
  ],
  [
    "multiply-assigned path",
    'p = "a.md"\np = "b.py"\nopen(p, "w").write(s)',
    "text",
  ],
  ["unknown write receiver", 'files = [open("b.py", "w")]\nfiles[0].write(s)'],
  [
    "sys.stdout.write",
    'import sys\nsys.stdout = open("b.py", "w")\nsys.stdout.write(s)',
  ],
  ["writelines", 'open("b.py", "w").writelines([s])'],
  ["print to stdout", "print(s)"],
  ["print with file", 'print(s, file=open("b.py", "w"))'],
  ["encoded binary write", 'open("b.py", "wb").write(s.encode())'],
  [
    "raise",
    `try:\n    raise ValueError(s)\nexcept ValueError as exc:\n    ${secondWrite}(str(exc))`,
  ],
  [
    "assert message",
    `try:\n    assert False, s\nexcept AssertionError as exc:\n    ${secondWrite}(str(exc))`,
  ],
  ["yield", `def values(): yield s\n${secondWrite}(next(values()))`],
  [
    "await",
    `import asyncio\nasync def identity(t): return t\nasync def save(): ${secondWrite}(await identity(s))\nasyncio.run(save())`,
  ],
  ["default parameter", `def save(t=s): ${secondWrite}(t)\nsave()`],
  [
    "annotation",
    `def save(t: s): pass\n${secondWrite}(save.__annotations__["t"])`,
  ],
  ["erroneous statement", "if s +:\n    pass"],
  [
    "depth-65 expression",
    `${secondWrite}(${"(".repeat(65)}s${")".repeat(65)})`,
  ],
].map(([name, operation, expectedLanguage]) => ({
  name,
  expectedLanguage,
  script: [setup, unaffected, operation].join("\n"),
}));

it("exercises operand-carrying expression kinds in the flow-through cases", async () => {
  const required = grammar
    .filter(
      ({ type, named, children, fields }) =>
        named &&
        (pythonNodeTreatment[type] === "expression" ||
          pythonNodeTreatment[type] === "opaque") &&
        (children !== undefined ||
          (fields !== undefined && Object.keys(fields).length > 0)) &&
        type !== "comparison_operator" &&
        type !== "not_operator",
    )
    .map(({ type }) => type);
  const seen = new Set<string>();
  for (const { script } of flowThroughCases) {
    await withTreeSitterTree("python", script, (root) => {
      const pending = [root];
      while (pending.length > 0) {
        const node = pending.pop()!;
        if (node.startPosition.row >= 3) {
          seen.add(node.type);
          if (
            node.type === "string" &&
            /^t/i.test(node.firstNamedChild!.text) &&
            node.namedChildren.some((child) => child.type === "interpolation")
          ) {
            seen.add("template string interpolation");
          }
        }
        pending.push(...node.namedChildren);
      }
    });
  }
  expect(
    [...required, "template string interpolation"].filter(
      (kind) => !seen.has(kind),
    ),
  ).toEqual([]);
});

it.each(flowThroughCases)(
  "does not lose provenance through $name",
  async ({ script, expectedLanguage }) => {
    const flow = await analyze(script);
    expect(
      flow.sources.find((source) => source.value.text === "control")?.sinks,
    ).toEqual([{ kind: "file-fragment", path: "control.md" }]);
    const payload = flow.sources.find(
      (source) => source.value.text === "payload",
    );
    if (expectedLanguage !== undefined) {
      expect(payload && resolveFlowLanguage(payload.sinks).language).toBe(
        expectedLanguage,
      );
    }
    if (payload) {
      expect(payload.sinks).toEqual(
        expect.arrayContaining([
          { kind: "file-fragment", path: "a.md" },
          { kind: "file-fragment", path: "b.py" },
        ]),
      );
      expect(buildFlowSourceTree(flow).segments).not.toContainEqual(
        expect.objectContaining({ kind: "embed", span: payload.span }),
      );
    }
  },
);

export const boundCases = [
  {
    name: "16,000 adjacent literals",
    script: `open("out.rs", "w").write(${'"x " '.repeat(16_000)})`,
    count: 16_000,
  },
  {
    name: "10,000 augmented additions",
    script: `s = ""\n${'s += "x"\n'.repeat(10_000)}open("out.rs", "w").write(s)`,
    count: 10_000,
  },
  {
    name: "101 nested statements",
    script:
      Array.from(
        { length: 101 },
        (_, depth) => " ".repeat(depth) + "if True:\n",
      ).join("") +
      " ".repeat(101) +
      'open("out.rs", "w").write("deep")\nopen("out.rs", "w").write("shallow")',
    count: 0,
  },
  {
    name: "150 chained replacements",
    script: `open("out.rs", "w").write("x"${'.replace("x", "y")'.repeat(150)})`,
    count: 151,
  },
  {
    name: "200-term addition chain",
    script: `open("out.rs", "w").write(${Array(200).fill('"x"').join(" + ")})`,
    count: 200,
  },
];

it.each(boundCases)(
  "handles $name within the analysis bounds",
  async ({ script, count }) => {
    const { sources } = await analyze(script);
    expect(sources).toHaveLength(count);
    expect(
      sources.every(
        (source) =>
          source.sinks.length === 1 &&
          source.sinks[0]?.kind === "file-fragment" &&
          source.sinks[0].path === "out.rs",
      ),
    ).toBe(true);
  },
);

function budgetScript(writes: number) {
  return (
    `s = ""\n${'s += "x"\n'.repeat(2_000)}` +
    Array.from(
      { length: writes },
      (_, index) => `open("out-${index}.rs", "w").write(s)`,
    ).join("\n")
  );
}

export const budgetCases = [
  {
    name: "one destination for a long provenance chain",
    script: budgetScript(1),
    count: 2_000,
  },
  {
    name: "a literal over the sink cap is not a source",
    script: budgetScript(1_000),
    count: 0,
  },
];

it.each(budgetCases)("$name", async ({ script, count }) => {
  expect((await analyze(script)).sources).toHaveLength(count);
});

function analyzeValid(script: string) {
  return withTreeSitterTree("python", script, (root) => {
    expect(root.hasError).toBe(false);
    return analyzePythonScript(root, script);
  });
}

it.each([
  ['(open("out.md", "w") as h)', ""],
  ['(open("out.md", "w") as h,)', ""],
  ["(h)", 'h = open("out.md", "w")\n'],
  ["(h,)", 'h = open("out.md", "w")\n'],
])("tracks and closes the handle in with %s", async (context, setup) => {
  const script = `${setup}with ${context}:\n    h.write("inside")\nh.write("closed")`;
  const { sources } = await analyzeValid(script);
  expect(sources.map(({ value, sinks }) => [value.text, sinks])).toEqual([
    ["inside", [{ kind: "file-fragment", path: "out.md" }]],
  ]);
});

it.each([
  [
    "context expression",
    (depth: number) =>
      `with ${"(".repeat(depth)}open("out.md", "w")${")".repeat(depth)} as h:\n    h.write("deep")`,
  ],
  [
    "lambda default",
    (depth: number) =>
      `${"(lambda x=".repeat(depth)}open("out.md", "w").write("deep")${": None)".repeat(depth)}`,
  ],
] as const)(
  "enforces the expression depth limit in a %s",
  async (_, script) => {
    expect(
      (await analyzeValid(script(1))).sources.map(({ value }) => value.text),
    ).toEqual(["deep"]);
    expect((await analyzeValid(script(70))).sources).toEqual([]);
  },
);

it.each(
  [
    ["a later class binding", `class C:\n    ${secondWrite}(s)\n    s = ""`],
    [
      "an untaken class binding",
      `class C:\n    if False:\n        s = ""\n    ${secondWrite}(s)`,
    ],
    [
      "an except predecessor of finally",
      `t = ""\ntry:\n    raise ValueError\nexcept ValueError:\n    t = s\nfinally:\n    ${secondWrite}(t)`,
    ],
    [
      "an else predecessor of finally",
      `t = ""\ntry:\n    pass\nexcept ValueError:\n    pass\nelse:\n    t = s\nfinally:\n    ${secondWrite}(t)`,
    ],
    [
      "an except predecessor of a write after finally",
      `t = ""\ntry:\n    raise ValueError\nexcept ValueError:\n    t = s\nfinally:\n    pass\n${secondWrite}(t)`,
    ],
  ].map(([name, operation]) => ({ name, operation })),
)("preserves payload provenance through $name", async ({ operation }) => {
  const flow = await analyzeValid([setup, unaffected, operation].join("\n"));
  expect(
    flow.sources.find(({ value }) => value.text === "control")?.sinks,
  ).toEqual([{ kind: "file-fragment", path: "control.md" }]);
  const payload = flow.sources.find(({ value }) => value.text === "payload");
  if (payload) {
    expect(payload.sinks).toEqual(
      expect.arrayContaining([
        { kind: "file-fragment", path: "a.md" },
        { kind: "file-fragment", path: "b.py" },
      ]),
    );
  }
});

it("resolves equal reaching definitions", async () => {
  const flow = await analyzeValid(`if condition:
    p = "a.md"
else:
    p = "a.md"
open(p, "w").write("payload")`);
  expect(flow.sources.map(({ value, sinks }) => [value.text, sinks])).toEqual([
    ["payload", [{ kind: "file-fragment", path: "a.md" }]],
  ]);
});

it.each([
  [
    "except",
    '    raise ValueError\nexcept ValueError:\n    h = open("second.rs", "w")',
  ],
  [
    "else",
    '    pass\nexcept ValueError:\n    pass\nelse:\n    h = open("second.rs", "w")',
  ],
])("accounts for a handle reopened by %s before finally", async (_, arms) => {
  const script = [
    unaffected,
    'h = open("first.md", "w")',
    "try:",
    arms,
    "finally:",
    '    h.write("payload")',
  ].join("\n");
  const { sources } = await analyzeValid(script);
  expect(sources.find(({ value }) => value.text === "control")?.sinks).toEqual([
    { kind: "file-fragment", path: "control.md" },
  ]);
  const payload = sources.find(({ value }) => value.text === "payload");
  if (payload) {
    expect(payload.sinks).toContainEqual({
      kind: "file-fragment",
      path: "second.rs",
    });
  }
});

it.each([
  "def f[eval](x: eval): pass",
  "class C[eval]:\n    x: eval",
  "type F[eval] = eval",
])(
  "keeps the builtin gate local to the type parameter in %s",
  async (declaration) => {
    const { sources } = await analyzeValid(
      [declaration, unaffected].join("\n"),
    );
    expect(sources.map(({ value }) => value.text)).toEqual(["control"]);
  },
);

it.each([
  ["a generic alias named open", `type open[T] = T\n${unaffected}`],
  [
    "a generic alias named for a class special method",
    `class C:\n    type __abc__[T] = T\n${unaffected}`,
  ],
  [
    "a generic alias replacing a string path",
    'p = "a.md"\ntype p[T] = T\nopen(p, "w").write("payload")',
  ],
  ["classic octal", `${unaffected}\nx = 0755`],
  ["a Unicode raw prefix", `${unaffected}\nx = ur"abc"`],
  ["a raw Unicode prefix", `${unaffected}\nx = ru"abc"`],
  ["tuple parameters", `${unaffected}\ndef f((x, y)):\n    pass`],
])("omits fragments for %s", async (_, script) => {
  expect((await analyzeValid(script)).sources).toEqual([]);
});

it.each(["from a import *", 'exec "pass"', 'print "pass"'])(
  "gates %s in a recovery region",
  async (syntax) => {
    const script = `${unaffected}\nif x:\n    ${syntax}\n    a(`;
    await withTreeSitterTree("python", script, (root) => {
      expect(root.hasError).toBe(true);
      expect(analyzePythonScript(root, script).sources).toEqual([]);
    });
  },
);

it("analyzes a 3,000-call postfix spine without looking up AST parents", async () => {
  const script = `open("out.rs", "w").write("payload"${'.replace("x", "y")'.repeat(3_000)})`;
  await withTreeSitterTree("python", script, (root) => {
    expect(root.hasError).toBe(false);
    const parent = vi.spyOn(
      Object.getPrototypeOf(root) as Node,
      "parent",
      "get",
    );
    try {
      const { sources } = analyzePythonScript(root, script);
      expect(sources).toHaveLength(3_001);
      expect(parent.mock.calls.length).toBe(0);
    } finally {
      parent.mockRestore();
    }
  });
}, 30_000);

const independentWrite = 'open("actual.py", "w").write("INDEPENDENT")';
const innerWrite = 'open("inner.py", "w").write("INNER")';

function generatedLines(length: number, line: (index: number) => string) {
  return Array.from({ length }, (_, index) => line(index)).join("\n") + "\n";
}

function nestedStatements(depth: number, head: string, body: string) {
  const indent = " ".repeat(depth);
  return (
    generatedLines(depth, (index) => " ".repeat(index) + head) +
    body
      .trimEnd()
      .split("\n")
      .map((line) => indent + line)
      .join("\n") +
    "\n"
  );
}

const assignments = generatedLines(1_000, (index) => `p${index} = "x"`);

export const persistentStateCases = [
  {
    name: "17 nested managers keep an inner write and the independent write",
    script:
      "from contextlib import nullcontext\n" +
      nestedStatements(17, "with nullcontext():", assignments + innerWrite) +
      independentWrite,
    values: ["INNER", "INDEPENDENT"],
  },
  {
    name: "100 nested ifs keep an inner write and the independent write",
    script:
      nestedStatements(100, "if True:", assignments + innerWrite) +
      independentWrite,
    values: ["INNER", "INDEPENDENT"],
  },
  {
    name: "1,000 match cases share their capture entry",
    script:
      `match [0]:\n case [capture]: ${innerWrite}\n` +
      generatedLines(999, (index) => ` case [p${index}]: q${index} = 0`) +
      independentWrite,
    values: ["INNER", "INDEPENDENT"],
  },
  {
    name: "clobber checks visit the modeled name's prefixes",
    script:
      "import os\n" +
      generatedLines(3_000, (index) => `os.x${index} = 1`) +
      'open(os.path.join("inner.py"), "w").write("INNER")\n' +
      'os.path.join("dir", "file.py")\n'.repeat(2_999) +
      independentWrite,
    values: ["INNER", "INDEPENDENT"],
  },
  {
    name: "1,000 elif arms keep the first arm's write",
    script:
      `v = 0\nif v == 0: ${innerWrite}\n` +
      generatedLines(999, (index) => `elif v == ${index + 1}: q${index} = 1`) +
      independentWrite,
    values: ["INNER", "INDEPENDENT"],
  },
  {
    name: "a 1,200-operand and expression keeps the independent write",
    script:
      Array.from({ length: 1_200 }, () => "x").join(" and ") +
      "\n" +
      independentWrite,
    values: ["INDEPENDENT"],
  },
  {
    name: "an exhausted statement degrades between independent writes",
    script:
      'open("before.py", "w").write("BEFORE")\ns = "SPECULATIVE"\n' +
      nestedStatements(
        100,
        "for _ in [0]:",
        generatedLines(1_000, (index) => `del p${index}`) +
          'open("speculative.py", "w").write(s)',
      ) +
      independentWrite,
    values: ["BEFORE", "INDEPENDENT"],
  },
  {
    name: "1,000 rebinding writes keep the unrelated sentinel",
    script:
      'open("sentinel.md", "w").write("WITNESS")\ns = ""\n' +
      's += "x"\n'.repeat(2_000) +
      generatedLines(
        1_000,
        (index) => `p = "out-${index}.rs"\nopen(p, "w").write(s)`,
      ),
    values: ["WITNESS"],
  },
  ...[
    ['"text"', "0", "s.upper()"],
    ["s.upper()", "0", '"text"'],
  ].map(([first, second, third]) => ({
    name: `keeps non-text provenance in the mixed join starting with ${first}`,
    script:
      `s = "SHARED"\nif flag: x = ${first}\nelif other: x = ${second}\nelse: x = ${third}\n` +
      'open("actual.py", "w").write(s)',
    values: ["SHARED"],
  })),
];

it.each(persistentStateCases)("$name", async ({ script, values }) => {
  const { sources } = await analyzeValid(script);
  expect(sources.map(({ value }) => value.text)).toEqual(values);
});

it("keeps exactly 64 distinct sinks and suppresses the literal at 65", async () => {
  const script = (count: number) =>
    's = "PAYLOAD"\n' +
    generatedLines(count, (index) => `open("out-${index}.rs", "w").write(s)`);
  const { sources } = await analyzeValid(script(64));
  expect(sources).toHaveLength(1);
  expect(sources[0]!.sinks).toHaveLength(64);
  expect((await analyzeValid(script(65))).sources).toEqual([]);
});

it("propagates an internal missing-slot error", async () => {
  const missing = vi.spyOn(ScopeInfo.prototype, "boundIn");
  missing.mockImplementationOnce(function* () {
    yield "missing";
  });
  try {
    await expect(analyzeValid("for item in [0]: pass")).rejects.toThrow(
      "Python census missing slot for missing",
    );
  } finally {
    missing.mockRestore();
  }
});
