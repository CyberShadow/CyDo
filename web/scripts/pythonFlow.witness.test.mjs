import { spawnSync } from "node:child_process";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join, resolve } from "node:path";
import { beforeAll, expect, it, vi } from "vitest";
import { hangTimeout } from "../src/test-support/hangTimeout";
import { installedTreeSitterBytes } from "../src/test-support/treeSitterAssets";
import { resolveFlowLanguage } from "../src/lib/contentFlow";
import { analyzePythonScript } from "../src/lib/pythonFlow";
import { configureTreeSitterAssets } from "../src/lib/treeSitterRuntime";
import { withTreeSitterTree } from "../src/lib/treeSitterTree";

const marker = "WITNESS";
const output = (path = '"actual.py"', value = JSON.stringify(marker)) =>
  `open(${path}, "w").write(${value})`;
const indent = (text) =>
  text
    .split("\n")
    .map((line) => "    " + line)
    .join("\n");

function row(name, script, files = ["actual.py"], required = false) {
  return { name, script, files, required };
}

function parameter(name, signature, args) {
  return row(
    name,
    `def f(${signature}):\n    if False: p = "wrong.md"\n    ${output("p")}\nf(${args})`,
  );
}

const afterWrite = output('"after.py"', '"AFTER_WITNESS"');

function withoutClaim(name, script, files = ["actual.py"]) {
  return {
    ...row(name, script + "\n" + afterWrite, ["after.py", ...files].sort()),
    claims: { WITNESS: [], AFTER_WITNESS: ["after.py"] },
  };
}

function variadicParameter(name, signature, args) {
  // Missing the local parameter would resolve p to pathlib.Path.
  return withoutClaim(
    name,
    `from pathlib import Path as p\ndef f(${signature}):\n    if callable(p): p("wrong.md").write_text("WITNESS")\nf(${args})`,
    [],
  );
}

function classDocFallback(name, firstExpression) {
  return {
    ...row(
      name,
      `__doc__ = "actual.py"\nclass C:\n    ${firstExpression}\n    ${output("__doc__")}`,
    ),
    claims: { WITNESS: ["actual.py"] },
  };
}

export const bindingWitnessCases = [
  parameter("binder / positional parameter", "p", '"actual.py"'),
  parameter("binder / positional-only parameter", "p, /", '"actual.py"'),
  parameter("binder / keyword-only parameter", "*, p", 'p="actual.py"'),
  parameter("binder / parameter with default", 'p="actual.py"', ""),
  parameter("binder / annotated parameter", "p: str", '"actual.py"'),
  variadicParameter("binder / variadic positional parameter", "*p", "0"),
  variadicParameter("binder / variadic keyword parameter", "**p", "k=0"),
  row(
    "binder / lambda parameter",
    `(lambda p: ${output('"wrong.md" if False else p')})("actual.py")`,
  ),
  row(
    "binder / method parameter",
    `class C:\n    def save(self, p):\n        if False: p = "wrong.md"\n        ${output("p")}\nC().save("actual.py")`,
  ),
  row(
    "binder / generic function parameter",
    `def save[T](p: T):\n    if False: p = "wrong.md"\n    ${output("p")}\nsave("actual.py")`,
  ),
  row(
    "binder / global declaration",
    `p = "actual.py"\ndef save():\n    global p\n    if False: p = "wrong.md"\n    ${output("p")}\nsave()`,
  ),
  row(
    "binder / nonlocal declaration",
    `def outer():\n    p = "actual.py"\n    def save():\n        nonlocal p\n        if False: p = "wrong.md"\n        ${output("p")}\n    save()\nouter()`,
  ),
  withoutClaim(
    "binder / module dunder",
    `p: str\nif False: __annotate__ = "wrong.md"\nif isinstance(__annotate__, str): ${output("__annotate__")}`,
    [],
  ),
  row(
    "binder / implicit class __module__",
    `__name__ = "actual.py"\n__module__ = "wrong.md"\nclass C:\n    ${output("__module__")}`,
  ),
  row(
    "binder / implicit class __qualname__",
    `__qualname__ = "wrong.md"\nclass actual:\n    class py:\n        ${output("__qualname__")}`,
  ),
  row(
    "binder / implicit class __firstlineno__",
    `__firstlineno__ = "wrong.md"\nclass C:\n    assert isinstance(__firstlineno__, int)\n    ${output('str(__firstlineno__) + ".py"')}`,
    ["2.py"],
  ),
  row(
    "binder / class __firstlineno__ does not capture the module literal",
    `__firstlineno__ = "WITNESS"\n${output('"actual.py"', "__firstlineno__")}\nclass C:\n    assert isinstance(__firstlineno__, int)`,
    ["actual.py"],
    true,
  ),
  row(
    "binder / implicit class __doc__ from adjacent literals",
    `__doc__ = "wrong.md"\nclass C:\n    ("actual." r"py")\n    ${output("__doc__")}`,
  ),
  classDocFallback(
    "binder / f-string leaves class __doc__ unset",
    'f"wrong.md"',
  ),
  classDocFallback(
    "binder / class __doc__ falls back after a tuple expression",
    '"wrong.md", "unused"',
  ),
  classDocFallback(
    'binder / "unused", leaves class __doc__ unset',
    '"unused",',
  ),
  classDocFallback(
    'binder / ("unused"), leaves class __doc__ unset',
    '("unused"),',
  ),
  classDocFallback(
    'binder / "un" "used", leaves class __doc__ unset',
    '"un" "used",',
  ),
  row(
    "binder / exception alias is bound in the handler",
    `try: raise ValueError("actual.py")\nexcept ValueError as p:\n    ${output("p.args[0]")}`,
  ),
  row(
    "binder / exception alias clears on normal exit",
    `p = "actual.py"\nclass C:\n    p = "wrong.md"\n    try: raise ValueError()\n    except ValueError as p: pass\n    ${output("p")}`,
  ),
  row(
    "binder / exception alias clears on raise edge",
    `p = "actual.py"\nclass C:\n    p = "wrong.md"\n    try:\n        try: raise ValueError()\n        except ValueError as p: raise TypeError()\n    except TypeError:\n        ${output("p")}`,
  ),
  row(
    "binder / skipped starred alias keeps its prior value",
    `p = "actual.py"\ntry: raise TypeError()\nexcept* ValueError as p: pass\nexcept* TypeError: pass\n${output("p")}`,
  ),
  row(
    "binder / explicit del reveals module binding",
    `p = "actual.py"\nclass C:\n    p = "wrong.md"\n    del p\n    ${output("p")}`,
  ),
  row(
    "binder / import alias reads its slot",
    'from pathlib import Path as open\nopen("actual.py").write_text("WITNESS")',
    ["actual.py"],
    true,
  ),
  row(
    "binder / nonbuiltin free import resolves",
    'from pathlib import Path as P\ndef save():\n    P("actual.py").write_text("WITNESS")\nsave()',
    ["actual.py"],
    true,
  ),
  row("binder / for target", `for p in ["actual.py"]:\n    ${output("p")}`),
  row(
    "binder / with target",
    'with open("actual.py", "w") as h:\n    h.write("WITNESS")',
    ["actual.py"],
    true,
  ),
  row(
    "binder / match capture after failed guard",
    `p = "wrong.md"\nmatch ["actual.py"]:\n    case [p] if False: pass\n${output("p")}`,
  ),
  row("binder / walrus", `(p := "actual.py")\n${output("p")}`),
  row(
    "binder / comprehension walrus",
    `p = "wrong.md"\n[(p := q) for q in ["actual.py"]]\n${output("p")}`,
  ),
  row(
    "binder / comprehension target is opaque",
    `[${output("p")} for p in ["actual.py"]]`,
  ),
  row(
    "binder / type scope and definition bindings",
    `type Alias[T] = list[T]\ndef f[T](path: str): return path\nclass Holder:\n    path = "actual.py"\n${output("f(Holder.path)")}`,
  ),
  row(
    "binder / annotation without value preserves binding",
    'h = open("actual.py", "w")\nh: object\nh.write("WITNESS")',
    ["actual.py"],
    true,
  ),
  row(
    "binder / erroneous statement does not emit a path claim",
    `value = (\n    ${output('"wrong.md"')}\n`,
    [],
  ),
  row(
    "read / module U raises",
    `p: str\ntry:\n    ${output("p")}\nexcept NameError:\n    ${output()}`,
    ["actual.py"],
    true,
  ),
  row(
    "read / module U falls back to a never-bound builtin",
    output(),
    ["actual.py"],
    true,
  ),
  row(
    "read / module M keeps the only bound value",
    `if True: p = "actual.py"\n${output("p")}`,
    ["actual.py"],
    true,
  ),
  row(
    "read / module B",
    `p = "actual.py"\n${output("p")}`,
    ["actual.py"],
    true,
  ),
  row(
    "read / function U raises",
    `def save():\n    p: str\n    try:\n        ${output("p")}\n    except UnboundLocalError:\n        ${output()}\nsave()`,
    ["actual.py"],
    true,
  ),
  row(
    "read / function M keeps the only bound value",
    `def save():\n    if True: p = "actual.py"\n    ${output("p")}\nsave()`,
    ["actual.py"],
    true,
  ),
  row(
    "read / function B",
    `def save():\n    p = "actual.py"\n    ${output("p")}\nsave()`,
    ["actual.py"],
    true,
  ),
  row(
    "read / class U falls back to module B",
    `p = "actual.py"\nclass C:\n    p: str\n    ${output("p")}`,
    ["actual.py"],
    true,
  ),
  row(
    "read / class M with absent module fallback",
    `class C:\n    if True: p = "actual.py"\n    ${output("p")}`,
    ["actual.py"],
    true,
  ),
  withoutClaim(
    "read / class M with bound-unknown module fallback",
    `p = "actual.py".upper().lower()\nclass C:\n    if False: p = "wrong.md"\n    ${output("p")}`,
  ),
  withoutClaim(
    "read / class M with maybe-bound module fallback",
    `if True: p = "actual.py"\nclass C:\n    if False: p = "wrong.md"\n    ${output("p")}`,
  ),
  row(
    "read / class B",
    `class C:\n    p = "actual.py"\n    ${output("p")}`,
    ["actual.py"],
    true,
  ),
];

const sparseBindings = Array.from(
  { length: 32_000 },
  (_, i) => `p${i} = None`,
).join("\n");
const sparseDeletes = Array.from(
  { length: 1_000 },
  (_, i) => `del p${i * 32}`,
).join("\n");
function nestedLoops(body) {
  for (let i = 0; i < 18; i++) body = "for loop in [0]:\n" + indent(body);
  return body;
}

const deletingRegion = nestedLoops(sparseDeletes + "\ndel p");
bindingWitnessCases.push(
  withoutClaim(
    "binder / degraded deletion still exposes the class fallback",
    'p = "WITNESS"\n' +
      output('"first.md"', "p") +
      "\nclass C:\n" +
      indent(
        [
          sparseBindings,
          'p = "LOCAL"',
          deletingRegion,
          output('"later.py"', "p"),
        ].join("\n"),
      ),
    ["first.md", "later.py"],
  ),
);

bindingWitnessCases.push(
  row(
    "read / later aliases do not replace the class builtin fallback",
    'from pathlib import Path\nPath("claimed.md").touch()\n' +
      'class C:\n    try:\n        open("claimed.md").write_text("WITNESS")\n' +
      '    except AttributeError:\n        Path("actual.py").write_text("WITNESS")\n' +
      "from pathlib import Path as open",
  ),
);

function analyzeWithTightTryBudget(root, script) {
  const prototype = Object.getPrototypeOf(root);
  const { get } = Object.getOwnPropertyDescriptor(prototype, "descendantCount");
  // Exhaust the try's own budget before its handler can run.
  const count = vi
    .spyOn(prototype, "descendantCount", "get")
    .mockImplementation(function () {
      return this.type === "try_statement" ? 1 : get.call(this);
    });
  try {
    return analyzePythonScript(root, script);
  } finally {
    count.mockRestore();
  }
}

bindingWitnessCases.push(
  {
    ...row(
      "read / class-local deletion exposes the module binding on the next iteration",
      [
        'p = "WITNESS"',
        output('"first.md"', "p"),
        "class C:",
        '    p = "LOCAL"',
        "    for i in (1, 2):",
        '        open("loop.py", "a").write(p)',
        '        p = "LOCAL"',
        "        del p",
        afterWrite,
      ].join("\n"),
      ["after.py", "first.md", "loop.py"],
    ),
    contents: { "loop.py": "LOCALWITNESS" },
    claims: { WITNESS: [], AFTER_WITNESS: ["after.py"] },
  },
  {
    ...row(
      "budget / degraded try invalidates a class fallback exposed by del",
      [
        'p = "WITNESS"',
        output('"first.md"', "p"),
        "class C:",
        indent(
          [
            'p = "LOCAL"',
            "try:",
            indent("pass\n".repeat(64) + "raise ValueError()"),
            "except ValueError:",
            indent("del p\n" + output('"inside.py"', "p")),
          ].join("\n"),
        ),
        afterWrite,
      ].join("\n"),
      ["after.py", "first.md", "inside.py"],
    ),
    analyze: analyzeWithTightTryBudget,
    claims: { WITNESS: [], AFTER_WITNESS: ["after.py"] },
  },
  {
    ...row(
      "budget / an opaque attribute name preserves a same-named variable",
      [
        's = "WITNESS"',
        output('"first.md"', "s"),
        "class C:",
        indent(
          [
            sparseBindings,
            nestedLoops(
              sparseDeletes +
                "\nif False: object().s\n" +
                output('"inner.py"', '"INNER_WITNESS"'),
            ),
            afterWrite,
          ].join("\n"),
        ),
      ].join("\n"),
      ["after.py", "first.md", "inner.py"],
    ),
    claims: {
      WITNESS: ["first.md"],
      INNER_WITNESS: [],
      AFTER_WITNESS: ["after.py"],
    },
  },
  ...["if True:", "try:"].map((header) => ({
    ...row(
      `budget / preserves the sibling write inside ${header}`,
      [
        sparseBindings,
        header,
        indent(
          nestedLoops(
            sparseDeletes + "\n" + output('"inner.py"', '"INNER_WITNESS"'),
          ) +
            "\n" +
            output('"sibling.md"'),
        ),
        ...(header === "try:" ? ["except ValueError: pass"] : []),
        afterWrite,
      ].join("\n"),
      ["after.py", "inner.py", "sibling.md"],
    ),
    claims: {
      WITNESS: ["sibling.md"],
      INNER_WITNESS: [],
      AFTER_WITNESS: ["after.py"],
    },
  })),
);

bindingWitnessCases.push(
  ...[
    ["del", "del p"],
    ["except-as", "try: raise ValueError()\nexcept ValueError as p: pass"],
    ["except*-as", "try: raise ValueError()\nexcept* ValueError as p: pass"],
    ["augmented assignment after del", 'del p\np += "!"'],
  ].map(([name, statement]) => {
    const readsFallback = name === "augmented assignment after del";
    return {
      ...row(
        `budget / degraded class ${name}`,
        [
          'p = "WITNESS"',
          output('"first.md"', "p"),
          "class C:",
          indent(
            [
              'p = "LOCAL"',
              "try:",
              indent("pass\n".repeat(64) + "raise TypeError()"),
              "except TypeError:",
              indent(statement),
            ].join("\n"),
          ),
          // Observe the stored value outside the recovered region.
          ...(readsFallback ? [output('"inside.py"', "C.p")] : []),
          afterWrite,
        ].join("\n"),
        readsFallback
          ? ["after.py", "first.md", "inside.py"]
          : ["after.py", "first.md"],
      ),
      ...(readsFallback ? { contents: { "inside.py": "WITNESS!" } } : {}),
      analyze: analyzeWithTightTryBudget,
      claims: {
        AFTER_WITNESS: ["after.py"],
        WITNESS: readsFallback ? [] : ["first.md"],
      },
    };
  }),
);

bindingWitnessCases.push({
  ...row(
    "budget / degraded class import alias",
    [
      'p = "WITNESS"',
      output('"first.md"', "p"),
      "class C:",
      indent(
        [
          "try:",
          indent("pass\n".repeat(64) + "raise TypeError()"),
          "except TypeError:",
          indent(
            "from os import path as p\n" +
              output('"inner.py"', '"INNER_WITNESS"'),
          ),
        ].join("\n"),
      ),
      afterWrite,
    ].join("\n"),
    ["after.py", "first.md", "inner.py"],
  ),
  analyze: analyzeWithTightTryBudget,
  claims: {
    AFTER_WITNESS: ["after.py"],
    INNER_WITNESS: [],
    WITNESS: ["first.md"],
  },
});

const builtinScript = [
  's = "WITNESS"',
  output('"actual.py"', "s"),
  'p = "unused.md"',
  'p = "claimed.md"',
  "if False: Path(p).write_text(s)",
].join("\n");

bindingWitnessCases.push(
  row(
    "read / later aliases do not replace the module builtin fallback",
    "from pathlib import Path\n" +
      builtinScript +
      "\nfrom os.path import join as open",
  ),
  row(
    "read / later aliases do not replace the free function builtin fallback",
    "from pathlib import Path\ndef save():\n" +
      indent(builtinScript) +
      "\nsave()\nfrom os.path import join as open",
  ),
);

function findPython() {
  const python =
    process.env.CYDO_TEST_PYTHON ??
    process.env.PATH?.split(delimiter)
      .map((dir) => resolve(dir, "python3"))
      .find(existsSync);
  if (!python)
    throw new Error(
      "No Python found for Python flow witnesses. Set CYDO_TEST_PYTHON or put python3 on PATH.",
    );
  const check = spawnSync(
    python,
    [
      "-I",
      "-c",
      "import sys; assert sys.implementation.name == 'cpython' and sys.version_info >= (3, 14)",
    ],
    { env: {}, encoding: "utf8", timeout: hangTimeout },
  );
  if (check.error || check.status !== 0)
    throw new Error(
      `Python flow witnesses require CPython 3.14 or newer at ${python} (status: ${check.status}, signal: ${check.signal}, error: ${check.error}, stderr: ${check.stderr})`,
      { cause: check.error },
    );
  return python;
}

let python;
beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
  python = findPython();
});

const pathLanguage = (path) => (path.endsWith(".py") ? "python" : "markdown");

it.each(bindingWitnessCases)(
  "$name",
  async ({
    script,
    files,
    required,
    contents,
    claims,
    analyze = analyzePythonScript,
  }) => {
    const cwd = mkdtempSync(join(tmpdir(), "cydo-python-witness-"));
    try {
      const run = spawnSync(python, ["-I", "-"], {
        cwd,
        env: {},
        input: script,
        encoding: "utf8",
        timeout: hangTimeout,
      });
      expect(run.error).toBeUndefined();
      if (files.length === 0) {
        expect(run.status).not.toBe(0);
        expect(run.stderr).toContain("SyntaxError");
      } else expect(run.status, run.stderr).toBe(0);
      const written = readdirSync(cwd)
        .filter((file) =>
          readFileSync(join(cwd, file), "utf8").includes(marker),
        )
        .sort();
      expect(written).toEqual(files);
      for (const [file, expected] of Object.entries(contents ?? {})) {
        expect(readFileSync(join(cwd, file), "utf8"), file).toBe(expected);
      }
      const flow = await withTreeSitterTree("python", script, (root) =>
        analyze(root, script),
      );
      if (claims !== undefined) {
        for (const [literal, paths] of Object.entries(claims)) {
          const sinks = flow.sources
            .filter(({ value }) => value.text === literal)
            .flatMap((source) => source.sinks);
          expect(sinks.map((sink) => sink.path).sort(), literal).toEqual(paths);
        }
        return;
      }
      const sources = flow.sources.filter(
        (source) => source.value.text === marker,
      );
      if (required) expect(sources.length).toBeGreaterThan(0);
      if (files.length === 0) expect(sources).toEqual([]);
      for (const { sinks } of sources) {
        const paths = new Set(
          sinks.flatMap((sink) =>
            sink.kind === "file-fragment" ? [sink.path] : [],
          ),
        );
        const language = resolveFlowLanguage(sinks).language;
        const actualLanguages = new Set(written.map(pathLanguage));
        expect(written.every((file) => paths.has(file))).toBe(true);
        if (language !== "text")
          expect(actualLanguages).toEqual(new Set([language]));
      }
    } finally {
      rmSync(cwd, { recursive: true, force: true });
    }
  },
);
