import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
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
    name: "disables starred handlers that rebind a Markdown handle to Python",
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
    name: "disables starred handlers that rebind a Markdown handle to Rust",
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
];

export const pythonRebindingProbes: readonly Probe[] = [
  ...bindingProbes,
  ...scopeProbes,
  ...classJoinProbes,
  ...exceptionAliasProbes,
  ...exceptionGroupProbes,
  ...loopProbes,
];

it.each(pythonRebindingProbes)("$name", async ({ script, sources }) => {
  const actual = await withTreeSitterTree("python", script, (root) => {
    expect(root.hasError).toBe(false);
    return analyzePythonScript(root, script).sources.map(
      ({ value, sinks }) => ({
        text: value.text,
        sinks,
      }),
    );
  });
  expect(actual).toEqual(
    sources.map(([text, path]) => ({
      text,
      sinks: [{ kind: "file-fragment", path }],
    })),
  );
});
