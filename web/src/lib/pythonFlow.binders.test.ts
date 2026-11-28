import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { buildFlowSourceTree } from "./contentFlow";
import { analyzePythonScript } from "./pythonFlow";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

function indent(body: string) {
  return body
    .split("\n")
    .map((line) => `    ${line}`)
    .join("\n");
}

type Suite = (body: string) => string;

const contexts = {
  module: (body) => body,
  function: (body) => `def run():\n${indent(body)}\nrun()`,
  class: (body) => `class Context:\n${indent(body)}`,
  loop: (body) => `for _ in [0]:\n${indent(body)}`,
} satisfies Record<string, Suite>;

const nestingShapes = {
  "if False": (dead) => `if False:\n${indent(dead)}`,
  "elif False": (dead) => `if False:\n    pass\nelif False:\n${indent(dead)}`,
  "if True / else": (dead) => `if True:\n    pass\nelse:\n${indent(dead)}`,
  "for empty": (dead) => `for _ in []:\n${indent(dead)}`,
  "while False": (dead) => `while False:\n${indent(dead)}`,
  "break before rebind": (dead) => `for _ in [0]:\n    break\n${indent(dead)}`,
  "loop else without break": (dead) =>
    `for _ in []:\n${indent(dead)}\nelse:\n    pass`,
  "raise in while / else": (dead) =>
    `try:\n    while True:\n        raise ValueError\n    else:\n${indent(indent(dead))}\nexcept ValueError:\n    pass`,
} satisfies Record<string, Suite>;

type Join = {
  name: string;
  render: (target: string, rebind: string, write: string) => string;
};

function beforeWrite(name: string, suite: Suite): Join {
  return {
    name,
    render: (_, rebind, write) => `${suite(rebind)}\n${write}`,
  };
}

const firstEight = Object.entries(nestingShapes);
const tryRaise: Suite = (dead) =>
  `try:\n    raise ValueError\n${indent(dead)}\nexcept ValueError:\n    pass`;

const joins: Join[] = [
  ...firstEight.map(([name, suite]) =>
    name === "loop else without break"
      ? {
          name,
          render: (_: string, rebind: string, write: string) =>
            `for _ in []:\n${indent(rebind)}\nelse:\n${indent(write)}`,
        }
      : beforeWrite(name, suite),
  ),
  beforeWrite("raise before rebind", tryRaise),
  {
    name: "write inside handler",
    render: (_, rebind, write) =>
      `try:\n    raise ValueError\n${indent(rebind)}\nexcept ValueError:\n${indent(write)}`,
  },
  beforeWrite(
    "suppressed raise",
    (dead) =>
      `with suppress(ValueError):\n    raise ValueError\n${indent(dead)}`,
  ),
  beforeWrite(
    "skipped except*",
    (dead) =>
      `try:\n    raise TypeError\nexcept* ValueError:\n${indent(dead)}\nexcept* TypeError:\n    pass`,
  ),
  {
    name: "skipped except* alias",
    render: (target, rebind, write) =>
      `try:\n    raise TypeError\nexcept* ValueError as ${target}:\n${indent(rebind)}\nexcept* TypeError:\n    pass\n${write}`,
  },
  beforeWrite(
    "nonmatching case",
    (dead) => `match 0:\n    case 1:\n${indent(indent(dead))}`,
  ),
  {
    name: "untaken deletion",
    render: (target, _, write) => `if False:\n    del ${target}\n${write}`,
  },
  beforeWrite(
    "untaken rebind in finally",
    (dead) =>
      `try:\n    pass\nfinally:\n        if False:\n${indent(indent(indent(dead)))}`,
  ),
  ...firstEight.flatMap(([outerName, outer]) =>
    firstEight.map(([innerName, inner]) =>
      beforeWrite(`${outerName} > ${innerName}`, (dead) => outer(inner(dead))),
    ),
  ),
];

type Fixture = {
  actual: string;
  wrong: string;
  marker: string;
};

type Binder = {
  name: string;
  render: (fixture: Fixture, join: Join, context: Suite) => string;
};

function writePath(path: string, marker: string) {
  return `open(${path}, "w").write(${JSON.stringify(marker)})`;
}

function pathJoin(
  { wrong, marker }: Fixture,
  join: Join,
  read = "p",
  target = "p",
) {
  return join.render(target, `${target} = ${wrong}`, writePath(read, marker));
}

function parameter(
  name: string,
  signature: string,
  argument: string,
  read = "p",
): Binder {
  return {
    name,
    render: (fixture, join, context) => {
      const { actual } = fixture;
      return context(
        `def f(${signature.replace("ACTUAL", actual)}):\n${indent(pathJoin(fixture, join, read))}\nf(${argument.replace("ACTUAL", actual)})`,
      );
    },
  };
}

const binders: Binder[] = [
  parameter("positional parameter", "p", "ACTUAL"),
  parameter("positional-only parameter", "p, /", "ACTUAL"),
  parameter("keyword-only parameter", "*, p", "p=ACTUAL"),
  parameter("defaulted parameter", "p=ACTUAL", ""),
  parameter("typed parameter", "p: str", "ACTUAL"),
  parameter("variadic positional parameter", "*p", "ACTUAL", "p[0]"),
  parameter("variadic keyword parameter", "**p", "k=ACTUAL", 'p["k"]'),
  {
    name: "method parameter",
    render: (fixture, join, context) =>
      context(
        `class Writer:\n    def write(self, p):\n${indent(indent(pathJoin(fixture, join)))}\nWriter().write(${fixture.actual})`,
      ),
  },
  {
    name: "generic parameter",
    render: (fixture, join, context) =>
      context(
        `def f[T](p: T):\n${indent(pathJoin(fixture, join))}\nf(${fixture.actual})`,
      ),
  },
  {
    name: "handle parameter",
    render: ({ actual, wrong, marker }, join, context) =>
      context(
        `def f(p):\n${indent(join.render("p", `p = open(${wrong}, "w")`, `p.write(${JSON.stringify(marker)})`))}\nwith open(${actual}, "w") as handle:\n    f(handle)`,
      ),
  },
  {
    name: "global",
    render: (fixture, join, context) =>
      `p = ${fixture.actual}\n${context(`def f():\n    global p\n${indent(pathJoin(fixture, join))}\nf()`)}`,
  },
  {
    name: "nonlocal",
    render: (fixture, join, context) =>
      context(
        `def outer():\n    p = ${fixture.actual}\n    def f():\n        nonlocal p\n${indent(indent(pathJoin(fixture, join)))}\n    f()\nouter()`,
      ),
  },
  {
    name: "class with module fallback",
    render: (fixture, join, context) =>
      `p = ${fixture.actual}\n${context(`class Writer:\n${indent(pathJoin(fixture, join))}`)}`,
  },
  {
    name: "class exception alias with module fallback",
    render: (fixture, join, context) =>
      `p = ${fixture.actual}\n${context(`class Writer:\n    try:\n        raise ValueError\n    except ValueError as p:\n        pass\n${indent(pathJoin(fixture, join))}`)}`,
  },
  {
    name: "for target",
    render: (fixture, join, context) =>
      context(
        `for p in [${fixture.actual}]:\n${indent(pathJoin(fixture, join))}`,
      ),
  },
  {
    name: "with handle",
    render: ({ actual, wrong, marker }, join, context) =>
      context(
        `with open(${actual}, "w") as p:\n${indent(join.render("p", `p = open(${wrong}, "w")`, `p.write(${JSON.stringify(marker)})`))}`,
      ),
  },
  {
    name: "match capture",
    render: (fixture, join, context) =>
      context(
        `match ${fixture.actual}:\n    case p:\n${indent(indent(pathJoin(fixture, join)))}`,
      ),
  },
  {
    name: "walrus",
    render: (fixture, join, context) =>
      context(`(p := ${fixture.actual})\n${pathJoin(fixture, join)}`),
  },
  {
    name: "comprehension target",
    // Statement joins belong to the enclosing scope. The write reads the
    // comprehension's own binding of the same name.
    render: (fixture, join, context) =>
      context(
        join.render(
          "p",
          `p = ${fixture.wrong}`,
          `[${writePath("p", fixture.marker)} for p in [${fixture.actual}]]`,
        ),
      ),
  },
  {
    name: "module __name__",
    render: (fixture, join, context) =>
      context(
        `global __name__\n${pathJoin(fixture, join, `__name__.replace("__main__", ${fixture.actual})`, "__name__")}`,
      ),
  },
];

const polarities = [
  {
    actualPath: "actual.py",
    wrongPath: "wrong.md",
    actualLanguage: "python",
    wrongLanguage: "markdown",
  },
  {
    actualPath: "actual.md",
    wrongPath: "wrong.py",
    actualLanguage: "markdown",
    wrongLanguage: "python",
  },
] as const;

function makeCase(
  binder: string,
  join: string,
  context: string,
  polarity: (typeof polarities)[number],
  render: (fixture: Fixture) => string,
) {
  const { actualPath, wrongPath } = polarity;
  const name = `${binder} / ${join} / ${context} / ${actualPath}`;
  const marker = `BINDER_${name.replaceAll(/[^a-zA-Z0-9]+/g, "_")}`;
  const script = render({
    actual: JSON.stringify(actualPath),
    wrong: JSON.stringify(wrongPath),
    marker,
  });
  return {
    name,
    binder,
    join,
    context,
    ...polarity,
    marker,
    script: `${script.includes("with suppress(") ? "from contextlib import suppress\n" : ""}${script}\n`,
  };
}

const negativeCases = [
  ...binders.flatMap(({ name, render }) =>
    joins.flatMap((join) =>
      Object.entries(contexts).flatMap(([contextName, context]) =>
        polarities.map((polarity) =>
          makeCase(name, join.name, contextName, polarity, (fixture) =>
            render(fixture, join, context),
          ),
        ),
      ),
    ),
  ),
  // Lambda bodies can only express the conditional-expression join.
  ...Object.entries(contexts).flatMap(([name, context]) =>
    polarities.map((polarity) =>
      makeCase(
        "lambda parameter",
        "conditional expression",
        name,
        polarity,
        ({ actual, wrong, marker }) =>
          context(
            `(lambda p: ${writePath(`(${wrong} if False else p)`, marker)})(${actual})`,
          ),
      ),
    ),
  ),
];

async function markerLanguages(script: string, marker: string) {
  return withTreeSitterTree("python", script, (root) => {
    expect(root.hasError).toBe(false);
    const tree = buildFlowSourceTree(analyzePythonScript(root, script));
    return tree.segments.flatMap((segment) =>
      segment.kind === "embed" && segment.content.text.includes(marker)
        ? [segment.content.language]
        : [],
    );
  });
}

// The skipped starred handlers become precise in C3.
const positiveCases = joins
  .filter(
    ({ name }) =>
      name !== "skipped except*" && name !== "skipped except* alias",
  )
  .flatMap((join) =>
    Object.entries(contexts).flatMap(([name, context]) =>
      polarities.map((polarity) =>
        makeCase("local", join.name, name, polarity, (fixture) =>
          context(
            `def write():\n    p = ${fixture.actual}\n${indent(pathJoin({ ...fixture, wrong: fixture.actual }, join))}\nwrite()`,
          ),
        ),
      ),
    ),
  );

export const binderCases = [...negativeCases, ...positiveCases];

it.each(negativeCases)(
  "$name preserves the marker's language",
  async ({ script, marker, actualLanguage }) => {
    for (const language of await markerLanguages(script, marker)) {
      expect(["text", actualLanguage]).toContain(language);
    }
  },
);

it.each(positiveCases)(
  "$name renders the marker in its actual language",
  async ({ script, marker, actualLanguage }) => {
    expect(await markerLanguages(script, marker)).toEqual([actualLanguage]);
  },
);
