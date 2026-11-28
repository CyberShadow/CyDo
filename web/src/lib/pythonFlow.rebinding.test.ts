import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { resolveFlowLanguage } from "./contentFlow";
import { analyzePythonScript } from "./pythonFlow";
import type { pythonBindingKinds } from "./pythonScope";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

type Probe = {
  name: string;
  script: string;
  sources: readonly (readonly [text: string, path: string])[];
  files: Readonly<Record<string, string>>;
  language?: string;
  invalidSyntax?: true;
};

function indent(script: string, depth: number): string {
  return script
    .split("\n")
    .map((line) => "    ".repeat(depth) + line)
    .join("\n");
}

const bindings = {
  assignment: "h = None",
  "augmented-assignment": 'if step:\n    h += ""',
  import: "import os as h",
  "from-import": "from pathlib import Path as h",
  for: "for h in [None]:\n    pass",
  comprehension: "[h for h in [None]]",
  with: "with nullcontext() as h:\n    pass",
  except: "try:\n    raise ValueError\nexcept ValueError as h:\n    pass",
  function: "def h():\n    pass",
  class: "class h:\n    pass",
  walrus: "(h := None)",
  match: "match None:\n    case h:\n        pass",
  "type-alias": "type h = int",
} satisfies Record<(typeof pythonBindingKinds)[number], string>;

const bindingProbes: Probe[] = Object.entries(bindings).map(
  ([kind, binding]) => {
    const isolated = kind === "comprehension";
    // Exception cleanup deletes h. A built-in file object has no += operation.
    const firstIterationOnly =
      kind === "except" || kind === "augmented-assignment";
    return {
      name: `accounts for ${kind} bindings in a repeating loop body`,
      // The identity guard skips the write in CPython once h is rebound.
      // Static attribution at that site still requires a loop-invariant handle.
      script: `from contextlib import nullcontext
with open("stable.md", "w") as stable, open("candidate.md", "w") as h:
    original = h
    for step in ${firstIterationOnly ? "[0]" : "[0, 1]"}:
        stable.write("stable")
        if step and h is original:
            h.write("candidate")
${indent(binding, 2)}
`,
      sources: isolated
        ? [
            ["stable", "stable.md"],
            ["candidate", "candidate.md"],
          ]
        : [["stable", "stable.md"]],
      files: {
        "stable.md": firstIterationOnly ? "stable" : "stablestable",
        "candidate.md": isolated ? "candidate" : "",
      },
    };
  },
);

const handle = 'h = open("body.md", "w")';
const write = 'h.write("body")';

const scopeProbes: Probe[] = [
  {
    name: "uses the closest enclosing function handle in a class body",
    script: `h = open("module.md", "w")
def run():
    ${handle}
    class Outer:
        h = open("class.md", "w")
        class Inner:
            ${write}
run()
`,
    sources: [["body", "body.md"]],
    files: { "body.md": "body", "module.md": "", "class.md": "" },
  },
  {
    name: "falls back to the module for a class-local name before assignment",
    script: `h = open("module.md", "w")
def run():
    ${handle}
    class C:
        ${write}
        h = None
run()
`,
    sources: [["body", "module.md"]],
    files: { "body.md": "", "module.md": "body" },
  },
  {
    name: "propagates a close through a free class-body name to its alias",
    script: `def run():
    ${handle}
    alias = h
    class C:
        ${write}
        h.close()
    try:
        alias.write("closed")
    except ValueError:
        pass
run()
`,
    sources: [["body", "body.md"]],
    files: { "body.md": "body" },
  },
];

const loopProbes: Probe[] = [
  {
    name: "preserves a for-body handle until the else assignment",
    script: `${handle}
for _ in [1]:
    ${write}
else:
    h = open("exit.md", "w")
    h.write("exit")
`,
    sources: [
      ["body", "body.md"],
      ["exit", "exit.md"],
    ],
    files: { "body.md": "body", "exit.md": "exit" },
  },
  {
    name: "preserves a while-body handle until the else assignment",
    script: `${handle}
steps = iter([True, False])
while next(steps):
    ${write}
else:
    h = open("exit.md", "w")
    h.write("exit")
`,
    sources: [
      ["body", "body.md"],
      ["exit", "exit.md"],
    ],
    files: { "body.md": "body", "exit.md": "exit" },
  },
  {
    name: "preserves an async for-body handle until the else assignment",
    script: `import asyncio
async def steps():
    yield 1
async def run():
    ${handle}
    async for _ in steps():
        ${write}
    else:
        h = open("exit.md", "w")
        h.write("exit")
asyncio.run(run())
`,
    sources: [
      ["body", "body.md"],
      ["exit", "exit.md"],
    ],
    files: { "body.md": "body", "exit.md": "exit" },
  },
];

// The comparison harness can execute each script in an empty directory and
// compare its files. The frontend suite only needs the installed WASM parser.
const classBranch = (name: string) =>
  `class Writer:
    if True:
        ${name} = open("note.md", "w")
    ${name}.write("PAYLOAD")
    ${name}.close()
`;

const classJoinProbes: Probe[] = [
  {
    name: "keeps a class branch handle when global lookup would raise",
    script: classBranch("writer"),
    sources: [["PAYLOAD", "note.md"]],
    files: { "note.md": "PAYLOAD" },
  },
  {
    name: "joins a class branch handle with a builtin on the other path",
    script: classBranch("len"),
    sources: [],
    files: { "note.md": "PAYLOAD" },
  },
  {
    name: "uses the current module state before a later global binding",
    script: classBranch("writer") + "writer = None",
    sources: [["PAYLOAD", "note.md"]],
    files: { "note.md": "PAYLOAD" },
  },
  {
    name: "leaves an absent global unknown from a deferred class body",
    script:
      "def run():\n" +
      indent(classBranch("writer").trimEnd(), 1) +
      "\nwriter = None\nrun()",
    sources: [],
    files: { "note.md": "PAYLOAD" },
  },
];

const exceptionAliasProbes: Probe[] = [
  {
    name: "keeps the normal handle after except alias cleanup",
    script: `writer = open("note.md", "w")
try:
    pass
except ValueError as writer:
    pass
writer.write("PAYLOAD")
writer.close()
`,
    sources: [["PAYLOAD", "note.md"]] as const,
    files: { "note.md": "PAYLOAD" },
  },
  {
    name: "leaves the except alias unbound after the handler",
    script: `try:
    raise ValueError
except ValueError as writer:
    writer = open("note.md", "w")
try:
    writer.write("UNREACHABLE")
except NameError:
    open("control.md", "w").write("control")
`,
    sources: [["control", "control.md"]] as const,
    files: { "note.md": "", "control.md": "control" },
  },
  {
    name: "clears a nested handler alias before its enclosing handler continues",
    script: `try:
    raise ValueError
except ValueError:
    writer = open("note.md", "w")
    try:
        pass
    except TypeError as writer:
        pass
    writer.write("PAYLOAD")
    writer.close()
`,
    sources: [["PAYLOAD", "note.md"]],
    files: { "note.md": "PAYLOAD" },
  },
];

const exceptionGroupProbes: Probe[] = [
  {
    name: "keeps the parameter value across a skipped starred-handler rebind",
    script: `def save(p):
    try:
        raise ExceptionGroup("group", [ValueError()])
    except* TypeError:
        p = "wrong.md"
    except* ValueError:
        open(p, "w").write("WITNESS")
save("actual.py")`,
    sources: [],
    files: { "actual.py": "WITNESS" },
  },
  {
    name: "reads the module fallback after clearing a class starred alias",
    script: `p = "actual.py"
class Example:
    try:
        raise ExceptionGroup("group", [TypeError(), ValueError()])
    except* TypeError as p:
        pass
    except* ValueError:
        open(p, "w").write("WITNESS")`,
    sources: [["WITNESS", "actual.py"]],
    files: { "actual.py": "WITNESS" },
  },
  {
    name: "preserves the file binding across 500 skipped starred clauses",
    script:
      'p = "out.md"\ntry: raise ExceptionGroup("g", [ValueError()])\n' +
      'except* TypeError: p = "out.md"\n'.repeat(500) +
      'except* ValueError:\n    open(p, "w").write("DEEP")\n',
    sources: [["DEEP", "out.md"]],
    files: { "out.md": "DEEP" },
  },

  {
    name: "joins an explicit class deletion on entry to a starred handler",
    script: `p = "actual.py"
class Example:
    p = "wrong.md"
    try:
        p = "wrong.md"
        del p
        raise ExceptionGroup("group", [ValueError()])
    except* ValueError:
        open(p, "w").write("print(42)")`,
    sources: [],
    files: { "actual.py": "print(42)" },
  },
  {
    name: "joins a class deletion before an earlier starred handler raises",
    script: `p = "actual.py"
try:
    class Example:
        p = "wrong.md"
        try:
            raise ExceptionGroup("group", [ValueError(), TypeError()])
        except* ValueError:
            p = "wrong.md"
            del p
            raise RuntimeError()
            p = "wrong.md"
        except* TypeError:
            open(p, "w").write("print(42)")
except RuntimeError:
    pass`,
    sources: [],
    files: { "actual.py": "print(42)" },
  },
  {
    name: "joins the suppressed with exit inside a starred handler",
    script: `from contextlib import suppress
try:
    raise ExceptionGroup("group", [ValueError(), TypeError()])
except* ValueError:
    with suppress(RuntimeError):
        p = "actual.py"
        raise RuntimeError()
        p = "wrong.md"
    open(p, "w").write("print(42)")
except* TypeError:
    pass`,
    sources: [],
    files: { "actual.py": "print(42)" },
  },

  {
    name: "joins starred handlers that rebind a Markdown handle to Python",
    script: `h = open("a.md", "w")
try:
    raise ExceptionGroup("group", [ValueError(), TypeError()])
except* ValueError:
    h = open("b.py", "w")
except* TypeError:
    h.write("review payload")
    h.close()
`,
    sources: [],
    files: { "a.md": "", "b.py": "review payload" },
  },
  {
    name: "joins starred handlers that rebind a Markdown handle to Rust",
    script: `handle = open("notes.md", "w")
try:
    raise ExceptionGroup("group", [ValueError(), TypeError()])
except* ValueError:
    handle = open("main.rs", "w")
except* TypeError:
    handle.write("witness fragment")
handle.close()
`,
    sources: [],
    files: { "notes.md": "", "main.rs": "witness fragment" },
  },
  {
    name: "keeps a Markdown write in a later starred handler",
    script: `h = open("a.md", "w")
s = "payload"
try:
    raise ExceptionGroup("group", [ValueError(), TypeError()])
except* ValueError:
    pass
except* TypeError:
    h.write(s)
h.close()
`,
    sources: [["payload", "a.md"]],
    files: { "a.md": "payload" },
  },
  {
    name: "keeps both sinks when a starred handler may close the Markdown file",
    script: `h = open("a.md", "w")
s = "payload"
p = "actual.py"
try:
    raise ExceptionGroup("group", [TypeError()])
except* ValueError:
    h.close()
    p = "wrong.md"
except* TypeError:
    h.write(s)
    open(p, "w").write("print(42)")
h.close()
open("b.py", "w").write(s)
`,
    sources: [
      ["payload", "a.md"],
      ["payload", "b.py"],
    ],
    files: { "a.md": "payload", "b.py": "payload", "actual.py": "print(42)" },
    language: "text",
  },
  {
    name: "joins a path rebound by an earlier starred handler",
    script: `p = "a.md"
s = "payload"
try:
    raise ExceptionGroup("group", [ValueError(), TypeError()])
except* ValueError:
    p = "b.rs"
except* TypeError:
    open(p, "w").write(s)
`,
    sources: [],
    files: { "b.rs": "payload" },
  },
  {
    name: "keeps the prior handle when a starred alias binding is skipped",
    script: `e = open("a.md", "w")
s = "payload"
try:
    raise ExceptionGroup("group", [TypeError()])
except* ValueError as e:
    pass
except* TypeError:
    e.write(s)
e.close()
`,
    sources: [["payload", "a.md"]],
    files: { "a.md": "payload" },
  },
  {
    name: "joins a path rebound before a starred handler raises",
    // W3 only: the handler can raise before restoring the original path.
    script: `p = "a.md"
s = "payload"
try:
    try:
        raise ExceptionGroup("group", [ValueError(), TypeError()])
    except* ValueError:
        p = "b.rs"
        if True:
            raise RuntimeError()
        p = "a.md"
    except* TypeError:
        open(p, "w").write(s)
except RuntimeError:
    pass
`,
    sources: [],
    files: { "b.rs": "payload" },
  },
  {
    name: "joins the try body and starred handler paths in finally",
    script: `p = "a.md"
s = "payload"
try:
    raise ExceptionGroup("group", [ValueError()])
except* ValueError:
    p = "b.rs"
finally:
    open(p, "w").write(s)
`,
    sources: [],
    files: { "b.rs": "payload" },
  },
  {
    name: "omits sources for mixed except and except* clauses",
    script: `open("a.md", "w").write("payload")
try:
    pass
except ValueError:
    pass
except* TypeError:
    pass
`,
    sources: [],
    files: {},
    invalidSyntax: true,
  },
  {
    name: "omits sources for a bare except* clause",
    script: `open("a.md", "w").write("payload")
try:
    pass
except*:
    pass
`,
    sources: [],
    files: {},
    invalidSyntax: true,
  },
];

export const pythonRebindingProbes: readonly Probe[] = [
  ...bindingProbes,
  ...scopeProbes,
  ...classJoinProbes,
  ...exceptionAliasProbes,
  ...exceptionGroupProbes,
  ...loopProbes,
];

it.each(pythonRebindingProbes)(
  "$name",
  async ({ script, sources, language, invalidSyntax }) => {
    const actual = await withTreeSitterTree("python", script, (root) => {
      if (!invalidSyntax) expect(root.hasError).toBe(false);
      return analyzePythonScript(root, script).sources;
    });
    expect(
      actual.flatMap(({ value, sinks }) =>
        sinks.map((sink) => ({ text: value.text, sink })),
      ),
    ).toEqual(
      sources.map(([text, path]) => ({
        text,
        sink: { kind: "file-fragment", path },
      })),
    );
    if (language !== undefined) {
      expect(
        actual.map(({ sinks }) => resolveFlowLanguage(sinks).language),
      ).toEqual([language]);
    }
  },
);

it("preserves writes inside and after 400 distinct-slot starred handlers", async () => {
  const handlers = Array.from(
    { length: 400 },
    (_, index) => `except* ValueError:\n    p${index} = "unused.txt"\n`,
  ).join("");
  const script =
    "try:\n    raise TypeError()\n" +
    handlers +
    'except* TypeError:\n    open("caught.py", "w").write("CAUGHT")\n' +
    'open("actual.py", "w").write("print(42)")\n';
  const flow = await withTreeSitterTree("python", script, (root) =>
    analyzePythonScript(root, script),
  );
  expect(flow.sources.map(({ value, sinks }) => [value.text, sinks])).toEqual([
    ["CAUGHT", [{ kind: "file-fragment", path: "caught.py" }]],
    ["print(42)", [{ kind: "file-fragment", path: "actual.py" }]],
  ]);
});
