import { beforeAll, expect, it } from "vitest";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import { buildFlowSourceTree } from "./contentFlow";
import { analyzePythonScript } from "./pythonFlow";
import { prepareEmbedProjection } from "./sourceTree";
import { buildSourceRenderPieces } from "./sourceTreeRenderPlan";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { withTreeSitterTree } from "./treeSitterTree";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

type ExpectedSource = {
  raw: string;
  path?: string | readonly string[];
  text?: string;
  quote?: string;
  anchor?: string;
  block?: boolean;
  language?: string | null;
  offsets?: readonly number[];
};

type FlowCase = {
  name: string;
  script: string;
  sources: readonly ExpectedSource[];
};

const writeFragment = 'open("a.md", "w").write("fragment")';

const existingRegressions: readonly FlowCase[] = [
  ...["exec", "eval", "globals", "locals", "vars"].flatMap((name) => [
    {
      name: `recognizes module builtin ${name} despite an unrelated parameter`,
      script: `def unused(${name}): pass\n${name}("x")\n${writeFragment}`,
      sources: [],
    },
    {
      name: `recognizes function builtin ${name} despite an unrelated parameter`,
      script: `def unused(${name}): pass\ndef run():\n    ref = ${name}\n    ${writeFragment}`,
      sources: [],
    },
    {
      name: `ignores a locally bound ${name}`,
      script: `def run(${name}):\n    ${name}("x")\n    ${writeFragment}`,
      sources: [{ raw: "fragment", path: "a.md" }],
    },
    {
      name: `gates a module binding of ${name} referenced from a function`,
      script: `${name} = callback\ndef run():\n    ${name}("x")\n    ${writeFragment}`,
      sources: [],
    },
  ]),
  ...[
    [
      "import os",
      "os.path.join = replacement",
      'open(os.path.join("a.md"), "w").write("fragment")',
    ],
    [
      "import os",
      "(os.path.join, _) = pair",
      'open(os.path.join("a.md"), "w").write("fragment")',
    ],
    [
      "import os as mod",
      '([(mod).path["join"], _], value) = pair',
      'open(mod.path.join("a.md"), "w").write("fragment")',
    ],
    [
      "from os import path as op",
      "op.join += replacement",
      'open(op.join("a.md"), "w").write("fragment")',
    ],
    [
      "import os as first\nfrom os import path as second",
      "first.path.join = replacement",
      'open(second.join("a.md"), "w").write("fragment")',
    ],
    [
      "import pathlib",
      "pathlib.Path = replacement",
      'pathlib.Path("a.md").write_text("fragment")',
    ],
    [
      'from pathlib import Path\np = Path("a.md")',
      "(p.write_text, _) = pair",
      'p.write_text("fragment")',
    ],
    [
      'from pathlib import Path\np = Path("a.md")',
      "del (p.write_text, unused)",
      'p.write_text("fragment")',
    ],
    [
      'from pathlib import Path\np = Path("a.md")',
      "with manager() as (p.write_text, _): pass",
      'p.write_text("fragment")',
    ],
  ].map(([setup, mutation, write]) => ({
    name: `invalidates the modeled receiver of ${mutation}`,
    script: [setup, mutation, write].join("\n"),
    sources: [],
  })),
  ...(
    [
      ["if condition:\n    f.close()", true],
      ["for item in items:\n    f.close()", true],
      ["while condition:\n    f.close()", true],
      ["try:\n    pass\nfinally:\n    f.close()", false],
      ["with manager():\n    if condition:\n        f.close()", true],
      ["match value:\n    case 1:\n        f.close()", true],
      ["if condition:\n    with f as alias:\n        pass", true],
      ["with ( # comment\n    f) as alias:\n    pass", false],
      ["with f:\n    pass", false],
      ["result = f.close()", false],
    ] as const
  ).map(([body, maybeClosed]) => ({
    name: `${maybeClosed ? "keeps" : "drops"} a write after ${body.split("\n")[0]}`,
    script: ['f = open("a.md", "w")', body, 'f.write("fragment")'].join("\n"),
    sources: maybeClosed ? [{ raw: "fragment" }] : [],
  })),
  {
    name: "ignores comments before a typed parameter",
    script:
      'def unused( # parameter\n    eval: object): pass\neval("x")\n' +
      writeFragment,
    sources: [],
  },
  {
    name: "ignores comments in adjacent literal paths and parenthesized operands",
    script:
      'open(("a" # path\n ".md"), # mode\n "w").write(( # data\n "fragment"))',
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "ignores comments in subscript slices",
    script:
      's = "other"\nopen("a.md", "w").write(s[ # slice\n : ] + "fragment")',
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "ignores comments in destructured mutation targets",
    script:
      'from pathlib import Path\np = Path("a.md")\n(# target\n p.write_text, _) = pair\np.write_text("fragment")',
    sources: [],
  },
  ...["s = s + s", "s += s", 's = s.replace("x", s)'].map((step) => ({
    name: `retains one literal identity through repeated ${step}`,
    script: [
      's = "fragment"',
      ...Array<string>(36).fill(step),
      'open("a.md", "w").write(s)',
    ].join("\n"),
    sources: [{ raw: "fragment", path: "a.md" }],
  })),
  ...(["rs", "md"] as const).map((extension) => {
    const raw = "A\\\rB\n";
    const block = extension === "md";
    return {
      name: `applies escaped block policy to a bare CR continuation in ${extension}`,
      script: `open("a.${extension}", "w").write("""\n${raw}""")`,
      sources: [
        {
          raw: block ? raw : "\n" + raw,
          text: block ? "AB\n" : "\nAB\n",
          path: `a.${extension}`,
          quote: '"""',
          block,
          language: block ? "markdown" : "rust",
        },
      ],
    };
  }),
];

const roundThreeCases: readonly FlowCase[] = [
  ...["exec", "eval", "globals", "locals", "vars"].flatMap((name) => [
    {
      name: `gates module ${name} before a later binding`,
      script: `ref = ${name}\n${writeFragment}\n${name} = callback`,
      sources: [],
    },
    {
      name: `gates module ${name} after a conditional binding`,
      script: `if condition:\n    ${name} = callback\nref = ${name}\n${writeFragment}`,
      sources: [],
    },
    {
      name: `gates module ${name} following deletion`,
      script: `${name} = callback\ndel ${name}\nref = ${name}\n${writeFragment}`,
      sources: [],
    },
    {
      name: `gates class ${name} even with a class binding`,
      script: `class Wrapper:\n    ref = ${name}\n    ${name} = callback\n${writeFragment}`,
      sources: [],
    },
    {
      name: `gates function ${name} declared global`,
      script: `${name} = callback\ndef run():\n    global ${name}\n    ${name} = callback\n    ref = ${name}\n    ${writeFragment}`,
      sources: [],
    },
  ]),
  ...[
    'alias.close()\n    h.write("fragment")',
    'h.close()\n    alias.write("fragment")',
    'if condition:\n        h.close()\n    alias.write("fragment")',
    'if condition:\n        alias.close()\n    h.write("fragment")',
    'wrapper(h.close(), alias.write("fragment"))',
    'alias.write("fragment" + (h.close() or ""))',
  ].map((body, index) => ({
    name: `${index === 2 || index === 3 ? "keeps" : "drops"} the write through the with handle (case ${index + 1})`,
    script: `h = open("a.md", "w")\nwith h as alias:\n    ${body}`,
    sources: index === 2 || index === 3 ? [{ raw: "fragment" }] : [],
  })),
  {
    name: "records the earlier write before closing in a later argument",
    script:
      'h = open("a.md", "w")\nwith h as alias:\n    wrapper(alias.write("first"), h.close(), alias.write("second"))',
    sources: [{ raw: "first", path: "a.md" }],
  },
  {
    name: "evaluates an assignment RHS before calls in the target",
    script: 'h = open("a.md", "w")\ncontainer[h.close()] = h.write("fragment")',
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "evaluates starred positional arguments before keyword values",
    script:
      'h = open("a.md", "w")\nwrapper(key=h.close(), *(h.write("fragment"),))',
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "evaluates the conditional test before the consequent",
    script: 'h = open("a.md", "w")\nh.write("fragment") if h.close() else None',
    sources: [],
  },
  {
    name: "evaluates the iterable before calls in a loop target",
    script:
      'h = open("a.md", "w")\nfor container[h.close()] in [h.write("fragment")]: pass',
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "applies argument close effects before recording an enclosing write",
    script: 'h = open("a.md", "w")\nh.write("fragment" + (h.close() or ""))',
    sources: [],
  },
  {
    name: "leaves a replacement handle open when the context exits",
    script:
      'h = open("a.md", "w")\nwith h as alias:\n    h = open("b.rs", "w")\nh.write("fragment")',
    sources: [{ raw: "fragment", path: "b.rs", language: "rust" }],
  },
  ...(["rs", "md"] as const).map((extension) => {
    const raw = "A\\qB\n";
    const block = extension === "md";
    return {
      name: `applies Decision 16 to an anonymous backslash in ${extension}`,
      script: `open("a.${extension}", "w").write("""\n${raw}""")`,
      sources: [
        {
          raw: block ? raw : "\n" + raw,
          path: `a.${extension}`,
          quote: '"""',
          block,
          language: block ? "markdown" : "rust",
        },
      ],
    };
  }),
  {
    name: "preserves provenance through 32 doublings of single-assignment constants",
    script: [
      's0 = "x"',
      ...Array.from({ length: 32 }, (_, i) => `s${i + 1} = s${i} + s${i}`),
      'open("a.md", "w").write(s32)',
    ].join("\n"),
    sources: [{ raw: "x", path: "a.md" }],
  },
  ...[1023, 1024].map((length) => {
    const stem = "😀".repeat(length);
    const path = stem + ".md";
    return {
      name: `checks the UTF-8 constant limit with ${length} astral characters`,
      script: `open("${stem}" + ".md", "w").write("fragment")`,
      sources: length === 1023 ? [{ raw: "fragment", path }] : [],
    };
  }),
  {
    name: "caps joined paths while allowing an absolute segment to reset the join",
    script: `import os\nopen(os.path.join("${"x".repeat(4096)}", "b.md"), "w").write("ignored")\nopen(os.path.join("${"x".repeat(4096)}", "b.md", "/a.md"), "w").write("fragment")`,
    sources: [{ raw: "fragment", path: "/a.md" }],
  },
];

const markdownPayload = 'open("a.md", "w").write(s)';
const pythonPayload = 'open("b.py", "w").write(s)';
const payload = 's = "payload"';
const handle = 'h = open("a.md", "w")';
const conflicting: ExpectedSource = {
  raw: "payload",
  path: ["a.md", "b.py"],
  language: null,
};

const roundOne: readonly FlowCase[] = [
  {
    name: "keeps a may-write after a syntactically conditional close",
    script: [handle, "if True: h.close()", 'h.write("fragment")'].join("\n"),
    sources: [{ raw: "fragment" }],
  },
  {
    name: "keeps both sinks after a syntactically conditional close",
    script: [
      payload,
      handle,
      "if True: h.close()",
      "h.write(s)",
      pythonPayload,
    ].join("\n"),
    sources: [conflicting],
  },
  {
    name: "drops a write after an unconditional close",
    script: [handle, "h.close()", 'h.write("fragment")'].join("\n"),
    sources: [],
  },
  {
    name: "closes the original handle at a with-alias exit",
    script: [handle, "with h as alias: pass", 'h.write("fragment")'].join("\n"),
    sources: [],
  },
];

const roundTwo: readonly FlowCase[] = [
  {
    name: "resolves the path after augmented path binding",
    script: 'p = "a.md"\np += ".rs"\nopen(p,"w").write("fragment")',
    sources: [{ raw: "fragment", path: "a.md.rs", language: "rust" }],
  },
  ...(
    [
      [
        "module exec followed by rebinding",
        'exec("pass")\nexec = None\n' + writeFragment,
      ],
      [
        "class exec followed by rebinding",
        'class C:\n    exec("pass")\n    exec = None\n' + writeFragment,
      ],
      [
        "module exec preceded by rebinding",
        'exec = lambda _: None\nexec("pass")\n' + writeFragment,
      ],
      [
        "direct import of a clobbered join",
        'import os\nos.path.join = lambda *_: "x.rs"\nfrom os.path import join as redirected\nopen(redirected("a.md"),"w").write("fragment")',
      ],
      [
        "nested nonlocal",
        'def f():\n    p = "a.md"\n    def change():\n        nonlocal p\n        p = "x.rs"\n    change()\n    open(p,"w").write("fragment")',
      ],
      [
        "global rebinding",
        'p = "a.md"\ndef f():\n    global p\n    p = "x.rs"\nf()\nopen(p,"w").write("fragment")',
      ],
      [
        "comprehension walrus",
        'p = "a.md"\n[(p := x) for x in ["x.rs"]]\nopen(p,"w").write("fragment")',
      ],
      [
        "lambda parameter shadows open",
        '(lambda open: open("a.md","w").write("fragment"))(other)',
      ],
      [
        "deleted and star-unpacked path",
        'p = "a.md"\ndel p\n*p, = ["x.rs"]\nopen(p[0],"w").write("fragment")',
      ],
      [
        "re-import after shadowing",
        'import os.path as op\nop = None\nimport os.path as op\nopen(op.join("x.rs"),"w").write("fragment")',
      ],
      [
        "try/except/finally reopening",
        'h = open("a.md","w")\ntry:\n    h = open("x.rs","w")\n    raise ValueError\nexcept ValueError:\n    h.write("fragment")\nfinally:\n    h.close()',
      ],
      [
        "while/else reopening",
        'h = open("a.md","w")\nwhile condition():\n    h = open("x.rs","w")\nelse:\n    h.write("fragment")',
      ],
      [
        "match path capture",
        'p = "a.md"\nmatch "x.rs":\n    case p:\n        open(p,"w").write("fragment")',
      ],
      [
        "wildcard import with a shadowed builtin",
        "exec = None\nfrom helper import *\n" + writeFragment,
      ],
    ] as const
  ).map(([name, script]) => ({
    name: `omits sources for ${name}`,
    script,
    sources: [],
  })),
  {
    name: "applies a close in an argument before the enclosing handle write",
    script: [handle, 'h.write("probe" + (h.close() or ""))'].join("\n"),
    sources: [],
  },
  {
    name: "keeps replacement provenance through a commented chain",
    script:
      's = ("original".replace( # first\n"original", "first")\n.replace("first", "second"))\nopen("x.rs","w").write(s)',
    sources: [
      {
        raw: "original",
        anchor: '"original".replace',
        path: "x.rs",
        language: "rust",
      },
      { raw: "first", anchor: '"first")', path: "x.rs", language: "rust" },
      { raw: "second", path: "x.rs", language: "rust" },
    ],
  },
  {
    name: "keeps a Rust literal with an escaped CRLF continuation inline",
    script: 'open("x.rs","w").write("""\r\nlet x = \\\r\n1;\r\n""")',
    sources: [
      {
        quote: '"""',
        raw: "\r\nlet x = \\\r\n1;\r\n",
        text: "\nlet x = 1;\n",
        path: "x.rs",
        language: "rust",
      },
    ],
  },
  {
    name: "keeps Markdown with bare CR boundaries inline",
    script: 'open("a.md","w").write("""\r# H\r""")',
    sources: [
      {
        quote: '"""',
        raw: "\r# H\r",
        text: "\n# H\n",
      },
    ],
  },
];

const roundThree: readonly FlowCase[] = [
  {
    name: "resolves the path after class-private path rebinding",
    script:
      'class C:\n    __p = "wrong.md"\n    _C__p = "actual.py"\n    open(__p,"w").write("payload")',
    sources: [{ raw: "payload", path: "actual.py", language: "python" }],
  },
  {
    name: "resolves the path after NFKC path rebinding",
    script: 'p = "wrong.md"\nｐ = "actual.py"\nopen(p,"w").write("payload")',
    sources: [{ raw: "payload", path: "actual.py", language: "python" }],
  },
  ...(
    [
      ...["ｅｘｅｃ", "ｅxec"].map(
        (name) =>
          [
            `normalized ${name} reference`,
            `p = "a.md"\n${name}("p = 'b.py'")\nopen(p,"w").write("payload")`,
          ] as const,
      ),
      [
        "NFKC builtin rebinding",
        'real_open = open\nｏpen = lambda *_: real_open("actual.py","w")\nopen("a.md","w").write("payload")',
      ],
      [
        "a default closes the handle",
        [handle, "def f(x=h.close()): pass", 'h.write("fragment")'].join("\n"),
      ],
      [
        "a class base closes the handle",
        [handle, "class C(h.close()): pass", 'h.write("fragment")'].join("\n"),
      ],
    ] as const
  ).map(([name, script]) => ({
    name: `omits sources when ${name}`,
    script,
    sources: [],
  })),
  {
    name: "resolves an NFKC spelling of write",
    script: [payload, handle, "h.ｗｒｉｔｅ(s)"].join("\n"),
    sources: [{ raw: "payload" }],
  },
  ...(
    [
      ["a normalized method name", "h.ｗｒｉｔｅ(s)"],
      ["a conditional expression write", "h.close() if False else h.write(s)"],
      ["an and operand close", "False and h.close()\nh.write(s)"],
      ["an or operand close", "True or h.close()\nh.write(s)"],
      ["a comparison chain close", "2 < 1 < h.close()\nh.write(s)"],
      [
        "a conditional expression close",
        "h.close() if False else None\nh.write(s)",
      ],
      [
        "closing a rebound alias",
        'alias = h\nif True:\n    alias = open("unused.rs","w")\n    alias.close()\nh.write(s)',
      ],
      ["a parenthesized method", '(open("a.md","w").write)(s)'],
      ["a parenthesized builtin", '(open)("a.md","w").write(s)'],
      ["a function default write", "def f(x=h.write(s)): pass"],
      ["a class base write", "class C(base(h.write(s))): pass"],
      ["a decorator write", "@decorate(h.write(s))\ndef f(): pass"],
      [
        "a metaclass keyword write",
        "class C(metaclass=factory(h.write(s))): pass",
      ],
    ] as const
  ).map(([name, operation]) => ({
    name: `keeps conflicting sinks through ${name}`,
    script: [
      payload,
      handle,
      operation,
      name === "closing a rebound alias"
        ? pythonPayload.replace("b.py", "c.py")
        : pythonPayload,
    ].join("\n"),
    sources: [
      name === "closing a rebound alias"
        ? { ...conflicting, path: ["a.md", "c.py"] }
        : conflicting,
    ],
  })),
  {
    name: "renders Markdown when the other sink has an untyped extension",
    script: [payload, markdownPayload, 'open("notes.txt","w").write(s)'].join(
      "\n",
    ),
    sources: [{ raw: "payload", path: ["a.md", "notes.txt"] }],
  },
];

const contract: readonly FlowCase[] = [
  ...(
    [
      ["membership test", 'if s in "prefixpayload": pass'],
      ["comparison", 's == "other"'],
      ["assert test", "assert s"],
      ["not", "not s"],
      ["builtin len", "len(s)"],
      ["str.index", '"prefixpayload".index(s)'],
      ["str.startswith", '"payload suffix".startswith(s)'],
      ["discarded expression and docstring", 'def f():\n    "docstring"\ns'],
      ["delete after write", "del s"],
      ["str.replace old argument", '"prefixpayload".replace(s, "x")'],
      ["str.strip chars argument", '"prefixpayload".strip(s)'],
    ] as const
  ).map(([name, operation]) => ({
    name: `preserves Markdown after an inert ${name}`,
    script: [payload, markdownPayload, operation].join("\n"),
    sources: [{ raw: "payload" }],
  })),
  ...(
    [
      [
        "loop write before close",
        'for _ in [0]:\n    h.write("fragment")\n    h.close()',
        true,
      ],
      [
        "loop write after close",
        'for _ in [0]:\n    h.close()\n    h.write("fragment")',
        false,
      ],
      [
        "write after closing via a plain alias",
        'g = h\ng.close()\nh.write("fragment")',
        false,
      ],
      [
        "write after closing via a container alias",
        'items = [h]\nitems[0].close()\nh.write("fragment")',
        true,
      ],
    ] as const
  ).map(([name, operation, kept]) => ({
    name,
    script: [handle, operation].join("\n"),
    sources: kept ? [{ raw: "fragment" }] : [],
  })),
  {
    name: "opens a fresh Rust handle after a Markdown context exits",
    script:
      'with open("x.md","w") as h:\n    h.write("first")\nh = open("x.rs","w")\nh.write("second")',
    sources: [
      { raw: "first", path: "x.md" },
      { raw: "second", path: "x.rs", language: "rust" },
    ],
  },
  {
    name: "keeps both conditional-expression text branches",
    script: 's = "first" if condition else "second"\n' + markdownPayload,
    sources: [{ raw: "first" }, { raw: "second" }],
  },
  {
    name: "keeps an equal-value join",
    script: [
      payload,
      "s2 = s",
      "if condition: s2 = s",
      'open("a.md","w").write(s2)',
    ].join("\n"),
    sources: [{ raw: "payload" }],
  },
  ...(
    [
      [
        "an unresolved conditional path",
        [
          payload,
          markdownPayload,
          'p = "a.md" if condition else "b.md"',
          'open(p,"w").write(s)',
        ].join("\n"),
      ],
      ["Python 2 print", 'print "x"\n' + writeFragment],
      ["Python 2 exec", 'exec "code"\n' + writeFragment],
      [
        "eval in a module-level comprehension",
        '[eval("1") for _ in [0]]\n' + writeFragment,
      ],
      [
        "a script-defined special method",
        "class W:\n    __radd__ = callback\n" + writeFragment,
      ],
      [
        "decorator close before a default write",
        [
          handle,
          "@decorate(h.close())",
          'def f(x=h.write("fragment")): pass',
        ].join("\n"),
      ],
      ...[
        'open(s, "w")',
        "from pathlib import Path\nPath(s)",
        "import os\nos.path.join(s)",
      ].map(
        (operation) =>
          [
            `text retained by ${operation.split("\n").at(-1)}`,
            [payload, markdownPayload, operation].join("\n"),
          ] as const,
      ),
    ] as const
  ).map(([name, script]) => ({
    name: `omits sources for ${name}`,
    script,
    sources: [],
  })),
  ...(
    [
      [
        "an eval parameter local to a lambda",
        "(lambda eval: eval(1))(callback)",
      ],
      ["a class with __init__", "class W:\n    def __init__(self): pass"],
    ] as const
  ).map(([name, setup]) => ({
    name: `keeps sources with ${name}`,
    script: setup + "\n" + writeFragment,
    sources: [{ raw: "fragment" }],
  })),
  {
    name: "joins text at the match exit",
    script: [
      payload,
      'match value:\n    case 0: s = "changed"',
      markdownPayload,
    ].join("\n"),
    sources: [{ raw: "payload" }, { raw: "changed" }],
  },
];

const loopElseCases: readonly FlowCase[] = [
  {
    name: "uses only the else rebinding after a while loop without a break",
    script: `while condition:
    s = "changed"
else:
    s = "finished"`,
    sources: [{ raw: "finished", path: "a.md" }],
  },
  {
    name: "uses only the else rebinding after a for loop without a break",
    script: `for item in items:
    s = "changed"
else:
    s = "finished"`,
    sources: [{ raw: "finished", path: "a.md" }],
  },
  {
    name: "uses only the else rebinding after a break in a nested loop body",
    script: `for item in items:
    for inner in item:
        s = "changed"
        break
else:
    s = "finished"`,
    sources: [{ raw: "finished", path: "a.md" }],
  },
  {
    name: "joins text at the loop exit after a break in the outer loop body",
    script: `for item in items:
    s = "changed"
    break
else:
    s = "finished"`,
    sources: [
      { raw: "payload", path: "a.md" },
      { raw: "changed", path: "a.md" },
      { raw: "finished", path: "a.md" },
    ],
  },
  {
    name: "joins text at the loop exit after a break in a nested loop else",
    script: `for item in items:
    for inner in item:
        pass
    else:
        s = "changed"
        break
else:
    s = "finished"`,
    sources: [
      { raw: "payload", path: "a.md" },
      { raw: "changed", path: "a.md" },
      { raw: "finished", path: "a.md" },
    ],
  },
  {
    name: "uses only the else rebinding after a break inside a nested function",
    script: `for item in items:
    def nested():
        while condition:
            break
    s = "changed"
else:
    s = "finished"`,
    sources: [{ raw: "finished", path: "a.md" }],
  },
  {
    name: "prunes a nested function with a bare break in CPython-invalid input",
    script: `for item in items:
    def nested():
        break
    s = "changed"
else:
    s = "finished"`,
    sources: [{ raw: "finished", path: "a.md" }],
  },
];

const reachingDefinitions: readonly FlowCase[] = [
  {
    name: "keeps a bound parameter on the untaken conditional path",
    script: `def save(p):
    if False: p = "wrong.md"
    open(p, "w").write("WITNESS")
save("actual.py")`,
    sources: [],
  },
  {
    name: "keeps a bound parameter on the ordinary exception edge path",
    script: `def save(p):
    try:
        raise ValueError()
        p = "wrong.md"
    except ValueError:
        open(p, "w").write("WITNESS")
save("actual.py")`,
    sources: [],
  },
  {
    name: "keeps a bound parameter on the zero-iteration loop path",
    script: `def save(p):
    for item in []: p = "wrong.md"
    open(p, "w").write("WITNESS")
save("actual.py")`,
    sources: [],
  },
  {
    name: "keeps a bound parameter on the suppressed exception path",
    script: `from contextlib import suppress
def save(p):
    with suppress(ValueError):
        raise ValueError()
        p = "wrong.md"
    open(p, "w").write("WITNESS")
save("actual.py")`,
    sources: [],
  },
  {
    name: "joins a class deletion with a local path at exception entry",
    script: `p = "actual.py"
class Example:
    p = "wrong.md"
    try:
        p = "wrong.md"
        del p
        raise ValueError()
    except ValueError:
        open(p, "w").write("print(42)")`,
    sources: [],
  },
  {
    name: "joins a class deletion when a try else raises into finally",
    script: `p = "actual.py"
try:
    class Example:
        p = "wrong.md"
        try:
            pass
        except TypeError:
            pass
        else:
            del p
            raise ValueError()
            p = "wrong.md"
        finally:
            open(p, "w").write("print(42)")
except ValueError:
    pass`,
    sources: [],
  },
  {
    name: "joins a deletion-only class history at the loop else entry",
    script: `p = "actual.py"
class Example:
    p = "wrong.md"
    p = "wrong.md"
    for i in [0]:
        del p
    else:
        open(p, "w").write("print(42)")`,
    sources: [],
  },
  {
    name: "joins the earlier path when a with body may exit by suppression",
    script: `from contextlib import suppress
with suppress(ValueError):
    p = "actual.py"
    raise ValueError()
    p = "wrong.md"
open(p, "w").write("print(42)")`,
    sources: [],
  },
  {
    name: "joins the earlier path when a later manager fails to enter",
    script: `from contextlib import suppress
p = "actual.py"
with suppress(FileNotFoundError), open("missing"):
    p = "wrong.md"
open(p, "w").write("print(42)")`,
    sources: [],
  },

  {
    name: "resolves equal paths from both branches",
    script: `if condition:
    p = "a.md"
else:
    p = "a.md"
open(p, "w").write("fragment")`,
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "omits sources for different paths with the same extension",
    script: `if condition:
    p = "a.md"
else:
    p = "b.md"
open(p, "w").write("fragment")`,
    sources: [],
  },
  {
    name: "omits sources for a path rebound on a previous loop iteration",
    script: `p = "a.md"
for _ in [0, 1]:
    open(p, "w").write("fragment")
    p = "b.rs"`,
    sources: [],
  },
  {
    name: "omits sources when a handler can see paths from before and after a rebind",
    script: `p = "a.md"
try:
    check()
    p = "b.rs"
    check()
except ValueError:
    open(p, "w").write("fragment")`,
    sources: [],
  },
  {
    name: "resolves a path rebound after deletion in the same scope",
    script: `p = "b.rs"
del p
p = "a.md"
open(p, "w").write("fragment")`,
    sources: [{ raw: "fragment", path: "a.md" }],
  },
  {
    name: "omits sources for a path rebound through global",
    script: `p = "a.md"
def save():
    global p
    p = "b.rs"
    open(p, "w").write("fragment")`,
    sources: [],
  },
  {
    name: "omits sources for a deferred class reading a rebound module path",
    script: `p = "a.md"
p = "b.rs"
def save():
    class C:
        open(p, "w").write("fragment")`,
    sources: [],
  },
  {
    name: "omits sources for a twice-imported os alias",
    script: `import os as filesystem
import os as filesystem
open(filesystem.path.join("a.md"), "w").write("fragment")`,
    sources: [],
  },
];

const bindingModelCases: readonly FlowCase[] = [
  {
    name: "seeds even a module dunder outside the builtin-name set",
    script: `if False:
    __extra_dunder__ = "wrong.md"
open(__extra_dunder__, "w").write("WITNESS")`,
    sources: [],
  },
  {
    name: "keeps the entry handle on a skipped conditional rebind",
    script: `def save(h):
    if False:
        h = open("wrong.md", "w")
    h.write("WITNESS")
save(open("actual.py", "w"))`,
    sources: [],
  },
  {
    name: "keeps the entry handle on a skipped loop rebind",
    script: `def save(h):
    for _ in []:
        h = open("wrong.md", "w")
    h.write("WITNESS")
save(open("actual.py", "w"))`,
    sources: [],
  },
  {
    name: "keeps the entry handle when a try rebind is bypassed",
    script: `def save(h):
    try:
        raise ValueError()
        h = open("wrong.md", "w")
    except ValueError:
        h.write("WITNESS")
save(open("actual.py", "w"))`,
    sources: [],
  },
  {
    name: "keeps the earlier handle on a suppressed with exit",
    script: `from contextlib import suppress
h = open("actual.py", "w")
with suppress(ValueError):
    raise ValueError()
    h = open("wrong.md", "w")
h.write("WITNESS")`,
    sources: [],
  },
  {
    name: "joins the class loop summary with the module fallback",
    script: `p = "x = 1"
open("b.py", "w").write(p)
class C:
    for i in [0]:
        open("a.md", "w").write(p)
        p = "other"`,
    sources: [],
  },
  {
    name: "keeps the entry handle when a with-body rebind is bypassed",
    script: `from contextlib import suppress
def save(h):
    with suppress(ValueError):
        raise ValueError()
        h = open("wrong.md", "w")
    h.write("WITNESS")
save(open("actual.py", "w"))`,
    sources: [],
  },
  {
    name: "uses the class value when the missing module fallback raises",
    script: `class Example:
    if True:
        p = "actual.md"
    open(p, "w").write("WITNESS")`,
    sources: [{ raw: "WITNESS", path: "actual.md" }],
  },
  {
    name: "joins a bound-unknown module fallback into a class read",
    script: `p = object()
class Example:
    if True:
        p = "wrong.md"
    open(p, "w").write("WITNESS")`,
    sources: [],
  },
  {
    name: "keeps a nonlocal Path store from acquiring a modeled path",
    script: `from pathlib import Path
def outer():
    p = Path("actual.py")
    def save():
        nonlocal p
        try:
            p.extra = 1
        except AttributeError:
            pass
        p.write_text("WITNESS")
    save()
outer()`,
    sources: [],
  },
];

export const pythonFlowCases: readonly FlowCase[] = [
  ...bindingModelCases,
  ...loopElseCases.map(({ name, script, sources }) => ({
    name,
    script: [payload, script, markdownPayload].join("\n"),
    sources,
  })),
  {
    name: "joins the path before a loop else when the enclosing manager can suppress",
    script: `from contextlib import suppress
p = "actual.py"
with suppress(ValueError):
    while True:
        raise ValueError()
    else:
        p = "wrong.md"
open(p, "w").write("print(42)")`,
    sources: [],
  },

  {
    name: "keeps uncertainty when finally break overrides continue",
    script: `p = "actual.py"
for item in [1]:
    try:
        continue
    finally:
        break
else:
    p = "wrong.md"
open(p, "w").write("WITNESS")`,
    sources: [],
  },
  {
    name: "keeps uncertainty when finally continue overrides break",
    script: `p = "wrong.py"
for item in [1]:
    try:
        break
    finally:
        continue
else:
    p = "actual.md"
open(p, "w").write("WITNESS")`,
    sources: [],
  },

  ...reachingDefinitions,
  {
    name: "evaluates all subjects before entering a match arm",
    script: [
      'h = open("a.md", "w")',
      "match 0, h.close():",
      "    case _:",
      '        h.write("fragment")',
    ].join("\n"),
    sources: [],
  },
  {
    name: "invalidates captures in every position of an unparenthesized match pattern",
    script: [
      'h = open("a.md", "w")',
      'match "ignored", open("actual.rs", "w"):',
      "    case _, h:",
      '        h.write("fragment")',
    ].join("\n"),
    sources: [],
  },
  {
    name: "invalidates a modeled import targeted by a starred with binding",
    script: [
      "import os.path as path",
      "from contextlib import nullcontext",
      "with nullcontext([None]) as (_, *path.join):",
      "    pass",
      'open(path.join("a.md"), "w").write("fragment")',
    ].join("\n"),
    sources: [],
  },
  ...[
    ["backtick repr", "`unused`"],
    ["the <> operator", "1 <> 2"],
    ["a long integer suffix", "123L"],
    ["comma-form raise", "raise ValueError, 'failure'"],
  ].map(([name, syntax]) => ({
    name: `disables the script for Python 2 ${name}`,
    script: [writeFragment, syntax].join("\n"),
    sources: [],
  })),
  ...existingRegressions,
  ...roundOne,
  ...roundTwo,
  ...roundThree,
  ...contract,
  ...roundThreeCases,
  {
    name: "traces the inserted note and separator in the motivating splice",
    script: `p = 'plan.md'; s = open(p).read()
note = """
## Section

- List item 1
"""
i = s.index("## Section")
s = s[:i] + note.lstrip("\\n") + "\\n" + s[i:]
open(p, 'w').write(s)`,
    sources: [
      {
        raw: "## Section\n\n- List item 1\n",
        path: "plan.md",
        quote: '"""',
        block: true,
      },
      {
        raw: "\\n",
        path: "plan.md",
        text: "\n",
        anchor: '+ "\\n" +',
        offsets: [0, 2],
      },
    ],
  },
  {
    name: "traces the escaped note in the splice probe",
    script: `p = 'plan.md'; s = open(p).read()
note = "\\n## Section\\n\\n- List item 1\\n"
i = s.index("## Section")
s = s[:i] + note.lstrip("\\n") + "\\n" + s[i:]
open(p, 'w').write(s)`,
    sources: [
      {
        raw: "\\n## Section\\n\\n- List item 1\\n",
        path: "plan.md",
        text: "\n## Section\n\n- List item 1\n",
      },
      {
        raw: "\\n",
        path: "plan.md",
        text: "\n",
        anchor: '+ "\\n" +',
        offsets: [0, 2],
      },
    ],
  },
  {
    name: "traces replacement text into Rust",
    script: `from pathlib import Path
p = Path("src/a.rs")
NEW = "fn replacement() {}"
p.write_text(p.read_text().replace("old", NEW))`,
    sources: [
      { raw: "fn replacement() {}", path: "src/a.rs", language: "rust" },
    ],
  },
  {
    name: "traces concatenation through a with-bound handle",
    script: `p = "a.md"
head = "# Heading"
body = "Body paragraph"
with open(p, "w") as f:
    f.write(head + body)`,
    sources: [{ raw: "# Heading" }, { raw: "Body paragraph" }],
  },
  {
    name: "resolves append mode and encoding keywords",
    script: `p = "a.md"
x = "# Appended"
open(p, mode="a", encoding="utf-8").write(x)`,
    sources: [{ raw: "# Appended" }],
  },
  {
    name: "resolves Path.open",
    script: `from pathlib import Path
p = "a.md"
Path(p).open("w").write("# Heading")`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "joins Path components with division",
    script: `from pathlib import Path
(Path("d") / "a.md").write_text("# Heading")`,
    sources: [{ raw: "# Heading", path: "d/a.md" }],
  },
  {
    name: "resolves a joined path via import os",
    script: `import os
open(os.path.join("d", "a.md"), "w").write("# Heading")`,
    sources: [{ raw: "# Heading", path: "d/a.md" }],
  },
  {
    name: "resolves a joined path via import os.path",
    script: `import os.path
open(os.path.join("d", "a.md"), "w").write("# Heading")`,
    sources: [{ raw: "# Heading", path: "d/a.md" }],
  },
  {
    name: "resolves a joined path via from os import path",
    script: `from os import path
open(path.join("d", "a.md"), "w").write("# Heading")`,
    sources: [{ raw: "# Heading", path: "d/a.md" }],
  },
  {
    name: "resolves a joined path via from os.path import join as j",
    script: `from os.path import join as j
open(j("d", "a.md"), "w").write("# Heading")`,
    sources: [{ raw: "# Heading", path: "d/a.md" }],
  },
  {
    name: "resolves a qualified Path via an import alias",
    script: `import pathlib as pl
pl.Path("a.md").write_text("# Heading")`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "traces an appended literal through augmented assignment",
    script: `from pathlib import Path
p = Path("guide.md")
body = p.read_text()
body += "\\n\\n## Cleanup\\n\\n- Remove the temporary workspace after review."
p.write_text(body)`,
    sources: [
      {
        raw: "\\n\\n## Cleanup\\n\\n- Remove the temporary workspace after review.",
        path: "guide.md",
        text: "\n\n## Cleanup\n\n- Remove the temporary workspace after review.",
      },
    ],
  },
  {
    name: "traces the receiver through strip",
    script: 'open("a.md", "w").write(" # Heading ".strip())',
    sources: [{ raw: " # Heading " }],
  },
  {
    name: "traces the receiver through lstrip",
    script: 'open("a.md", "w").write(" # Heading ".lstrip("\\n"))',
    sources: [{ raw: " # Heading " }],
  },
  {
    name: "traces the receiver through rstrip",
    script: 'open("a.md", "w").write(" # Heading ".rstrip())',
    sources: [{ raw: " # Heading " }],
  },
  {
    name: "preserves separate spans for adjacent literals",
    script: 'open("a.md", "w").write(("a" "b"))',
    sources: [{ raw: "a" }, { raw: "b" }],
  },
  {
    name: "resolves a mode bound once",
    script: `mode = "w"
open("a.md", mode).write("# Heading")`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "traces a write using function-local bindings",
    script: `def save():
    p = "a.md"
    x = "# Heading"
    open(p, "w").write(x)`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "traces a write in an if body",
    script: `if condition:
    open("a.md", "w").write("# Heading")`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "traces a write in a for body",
    script: `for row in rows:
    open("a.md", "w").write("# Heading")`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "deduplicates repeated sinks and renders compatible fan-out",
    script: `x = """
# Shared
"""
open("a.md", "w").write(x)
open("b.md", "w").write(x)
open("a.md", "w").write(x)`,
    sources: [
      {
        raw: "# Shared\n",
        path: ["a.md", "b.md"],
        quote: '"""',
        block: true,
        language: "markdown",
      },
    ],
  },
  {
    name: "keeps conflicting fan-out as Python text",
    script: `x = """
# Shared
"""
open("a.md", "w").write(x)
open("b.py", "w").write(x)`,
    sources: [
      {
        raw: "\n# Shared\n",
        path: ["a.md", "b.py"],
        quote: '"""',
        block: false,
        language: null,
      },
    ],
  },
  {
    name: "keeps an untyped destination as Python text",
    script: `x = """
# Shared
"""
open("notes.txt", "w").write(x)`,
    sources: [
      {
        raw: "\n# Shared\n",
        path: ["notes.txt"],
        quote: '"""',
        block: false,
        language: null,
      },
    ],
  },
  {
    name: "renders a line-bounded triple-single-quoted string as a block",
    script: `x = '''
A
'''
open("a.md", "w").write(x)`,
    sources: [{ raw: "A\n", quote: "'''", anchor: "'''\nA\n'''", block: true }],
  },
  {
    name: "rebases a CRLF block after its opening break",
    script: 'x = """\r\nA\r\n"""\nopen("a.md", "w").write(x)',
    sources: [
      {
        raw: "A\r\n",
        quote: '"""',
        anchor: '"""\r\nA\r\n"""',
        block: true,
        text: "A\n",
        offsets: [0, 1, 3],
      },
    ],
  },
  {
    name: "renders decoded Markdown and projects through its escape",
    script: `x = """
A\\tB
"""
open("a.md", "w").write(x)`,
    sources: [
      {
        raw: "A\\tB\n",
        quote: '"""',
        anchor: '"""\nA\\tB\n"""',
        block: true,
        text: "A\tB\n",
        offsets: [0, 1, 3, 4, 5],
      },
    ],
  },
  {
    name: "renders line-bounded unescaped Rust as rich code",
    script: `x = """
fn main() {}
"""
open("a.rs", "w").write(x)`,
    sources: [
      {
        raw: "fn main() {}\n",
        path: "a.rs",
        quote: '"""',
        anchor: '"""\nfn main() {}\n"""',
        block: true,
        language: "rust",
      },
    ],
  },
  {
    name: "keeps line-bounded Rust with escapes inline",
    script: `x = """
fn main() { println!(\\"hi\\"); }
"""
open("a.rs", "w").write(x)`,
    sources: [
      {
        raw: '\nfn main() { println!(\\"hi\\"); }\n',
        path: "a.rs",
        quote: '"""',
        anchor: '"""\nfn main() { println!(\\"hi\\"); }\n"""',
        language: "rust",
        text: '\nfn main() { println!("hi"); }\n',
      },
    ],
  },
  {
    name: "keeps text on the opening quote line inline",
    script: `x = '''A
'''
open("a.md", "w").write(x)`,
    sources: [{ raw: "A\n", quote: "'''", anchor: "'''A\n'''" }],
  },
  {
    name: "keeps text on the closing quote line inline",
    script: `x = '''
A'''
open("a.md", "w").write(x)`,
    sources: [{ raw: "\nA", quote: "'''", anchor: "'''\nA'''" }],
  },
  {
    name: "keeps an indented closing quote inline",
    script: `x = '''
A
  '''
open("a.md", "w").write(x)`,
    sources: [{ raw: "\nA\n  ", quote: "'''", anchor: "'''\nA\n  '''" }],
  },
  {
    name: "keeps a final continuation inline",
    script: `x = '''
A\\
'''
open("a.md", "w").write(x)`,
    sources: [
      {
        raw: "\nA\\\n",
        quote: "'''",
        anchor: "'''\nA\\\n'''",
        text: "\nA",
        offsets: [0, 1, 4],
      },
    ],
  },
  {
    name: "keeps a triple-quoted literal containing only one break inline",
    script: `x = '''
'''
open("a.md", "w").write(x)`,
    sources: [{ raw: "\n", quote: "'''", anchor: "'''\n'''" }],
  },
  {
    name: "keeps escaped line breaks in a single-quoted literal inline",
    script: `x = '\\nA\\n'
open("a.md", "w").write(x)`,
    sources: [
      {
        raw: "\\nA\\n",
        quote: "'",
        anchor: "'\\nA\\n'",
        text: "\nA\n",
        offsets: [0, 2, 3, 5],
      },
    ],
  },
  {
    name: "omits sources for an unimported Path",
    script: 'Path("a.md").write_text("# Heading")',
    sources: [],
  },
  {
    name: "omits sources for a Path imported from another module",
    script: `from mylib import Path
Path("a.md").write_text("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for open shadowed by a function",
    script: `def open(*args):
    pass
open("a.md", "w").write("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for open shadowed by a parameter in another body",
    script: `def other(open):
    pass
open("a.md", "w").write("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for open shadowed by an assignment",
    script: `open = custom_open
open("a.md", "w").write("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for open mentioned in an error recovery node",
    script: `open("a.md", "w").write("# Heading")
open =`,
    sources: [],
  },
  {
    name: "resolves the write with a path assigned twice",
    script: `p = "b.md"
p = "a.md"
open(p, "w").write("# Heading")`,
    sources: [{ raw: "# Heading", path: "a.md" }],
  },
  {
    name: "traces a write to a path assigned inside an if",
    script: `if condition:
    p = "a.md"
open(p, "w").write("# Heading")`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "omits sources for a path taken from a parameter",
    script: `def save(p):
    open(p, "w").write("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for an f-string path",
    script: 'open(f"{stem}.md", "w").write("# Heading")',
    sources: [],
  },
  {
    name: "omits sources for a path using Path.home()",
    script: `from pathlib import Path
(Path.home() / "a.md").write_text("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for rb mode",
    script: 'open("a.md", "rb").write("# Heading")',
    sources: [],
  },
  {
    name: "omits sources for wb mode",
    script: 'open("a.md", "wb").write("# Heading")',
    sources: [],
  },
  {
    name: "omits sources for r mode",
    script: 'open("a.md", "r").write("# Heading")',
    sources: [],
  },
  {
    name: "resolves the write with a mode assigned twice",
    script: `mode = "a"
mode = "w"
open("a.md", mode).write("# Heading")`,
    sources: [{ raw: "# Heading", path: "a.md" }],
  },
  {
    name: "omits sources for bytes written in binary mode",
    script: 'open("a.md", "wb").write(b"bytes")',
    sources: [],
  },
  {
    name: "omits sources for an f-string",
    script: `x = "# Heading"
open("a.md", "w").write(f"Heading {x}")`,
    sources: [],
  },
  {
    name: "omits sources for percent formatting",
    script: `x = "# Heading"
open("a.md", "w").write("%s" % x)`,
    sources: [],
  },
  {
    name: "omits sources for format",
    script: `x = "# Heading"
open("a.md", "w").write("{}".format(x))`,
    sources: [],
  },
  {
    name: "omits sources for join",
    script: `x = "# Heading"
open("a.md", "w").write("".join([x, "footer"]))`,
    sources: [],
  },
  {
    name: "omits sources for content reassigned in a loop",
    script: `s = "# Heading"
for row in rows:
    s = row
open("a.md", "w").write(s)`,
    sources: [],
  },
  {
    name: "keeps the original provenance after conditional augmentation",
    script: `s = "# Heading"
if condition:
    s += row
open("a.md", "w").write(s)`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "keeps both literals after conditional augmentation",
    script: `s = "# Heading"
if condition:
    s += "more"
open("a.md", "w").write(s)`,
    sources: [{ raw: "# Heading" }, { raw: "more" }],
  },
  {
    name: "omits sources for a handle used after its with block",
    script: `with open("a.md", "w") as f:
    pass
f.write("# Heading")`,
    sources: [],
  },
  {
    name: "omits sources for deleted content",
    script: `s = "# Heading"
del s
open("a.md", "w").write(s)`,
    sources: [],
  },
  {
    name: "omits sources for content named in a global declaration",
    script: `def save():
    global s
    s = "# Heading"
    open("a.md", "w").write(s)`,
    sources: [],
  },
  {
    name: "omits sources for walrus-bound content",
    script: `(s := "# Heading")
open("a.md", "w").write(s)`,
    sources: [],
  },
  {
    name: "omits sources for a script referencing unbound exec",
    script: `open("a.md", "w").write("# Heading")
exec("pass")`,
    sources: [],
  },
  {
    name: "omits sources for a script with a wildcard import",
    script: `open("a.md", "w").write("# Heading")
from helpers import *`,
    sources: [],
  },
  {
    name: "omits sources for a module-level path used inside a function",
    script: `p = "a.md"
def save():
    open(p, "w").write("# Heading")`,
    sources: [],
  },
  {
    name: "traces a write inside a lambda",
    script: 'save = lambda: open("a.md", "w").write("# Heading")',
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "omits sources for a write inside a comprehension",
    script: '[open("a.md", "w").write("# Heading") for row in rows]',
    sources: [],
  },
  {
    name: "omits sources for print with a file keyword",
    script: `f = open("a.md", "w")
print("# Heading", file=f)`,
    sources: [],
  },
  {
    name: "omits sources for an unknown keyword to open",
    script: 'open("a.md", "w", opener=custom).write("# Heading")',
    sources: [],
  },
  {
    name: "omits empty fragments while retaining the nonempty operand",
    script: 'open("a.md", "w").write("" + "# Heading" + \'\')',
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "keeps a complete write before a truncated triple-quoted tail",
    script: `open("a.md", "w").write("# Heading")
f.write("""unfinished`,
    sources: [{ raw: "# Heading" }],
  },
  {
    name: "skips a write with a missing closing parenthesis",
    script: `f = open("a.md", "w")
f.write("# Earlier")
f.write("# Broken"`,
    sources: [{ raw: "# Earlier" }],
  },
  {
    name: "invalidates names in a malformed statement before later writes",
    script: `s = "# Stale"
f = open("a.md", "w")
f.write(s + "# Broken"
x = "later"
)
open("b.md", "w").write(s)
open("c.md", "w").write("# Recovered")`,
    sources: [{ raw: "# Recovered", path: "c.md" }],
  },
  {
    name: "recovers later writes and invalidates the target of a malformed assignment",
    script: `note = '# Stale'
note = """abc
open('a.md','w').write(note)
x = 'later'
open('b.md','w').write('# Recovered')
`,
    sources: [{ raw: "# Recovered", path: "b.md", quote: "'" }],
  },
  {
    name: "traces replacements through combined Path and os.path joins",
    script: `import pathlib as lib
import os
p = lib.Path(os.path.join("docs", "plans")) / "current.md"
body = p.read_text()
with p.open("w") as file:
    file.write(body.replace("TOKEN", "A replacement sentence long enough to measure."))`,
    sources: [
      {
        raw: "A replacement sentence long enough to measure.",
        path: "docs/plans/current.md",
      },
    ],
  },
  {
    name: "invalidates content after successive branch and loop mutations",
    script: `s = 'initial'
if condition:
    s = compute()
open("x.md", "w").write(s)
for row in rows:
    s += row
open("y.md", "w").write(s)`,
    sources: [],
  },
  {
    name: "treats formatting and joining of external results as holes",
    script: `from textwrap import dedent
text = dedent("one\\n two")
open("a.md", "w").write(f"Heading {text}")
open("b.md", "w").write("%s" % text)
open("c.md", "w").write("Heading {0}".format(text))
open("d.md", "w").write("\\n".join([text, "footer"]))`,
    sources: [],
  },
  {
    name: "traces replacement and trim payloads and a write to a rebound path",
    script: `s = "abc"
open("x.py", "w").write(s.replace("absent", "This replacement does not occur."))
open("x.py", "w").write(s.rstrip("Only the receiver contributes content."))
open("x.py", "wb").write(b'bytes')
p = 'a.md'
p = 'b.md'
open(p, 'w').write('content')`,
    sources: [
      { raw: "abc", path: "x.py", language: "python" },
      {
        raw: "This replacement does not occur.",
        path: "x.py",
        language: "python",
      },
      { raw: "content", path: "b.md", quote: "'" },
    ],
  },
  {
    name: "traces a replacement built from an existing heading and appended text",
    script: `p = "guide.md"
body = open(p).read()
heading = "## Setup"
addition = "\\n\\nCheck that the workspace is ready before continuing."
with open(p, "w") as out:
    out.write(body.replace(heading, heading + addition))`,
    sources: [
      { raw: "## Setup", path: "guide.md" },
      {
        raw: "\\n\\nCheck that the workspace is ready before continuing.",
        path: "guide.md",
        text: "\n\nCheck that the workspace is ready before continuing.",
      },
    ],
  },
  {
    name: "traces a revision passed directly into Path.write_text",
    script: `from pathlib import Path
p = Path("guide.md")
p.write_text(p.read_text().replace("<!-- revision -->", "## Revision\\n\\n- Review the configuration before rollout."))`,
    sources: [
      {
        raw: "## Revision\\n\\n- Review the configuration before rollout.",
        path: "guide.md",
        text: "## Revision\n\n- Review the configuration before rollout.",
      },
    ],
  },
  {
    name: "traces an inserted checklist between slices of the original file",
    script: `from pathlib import Path
p = Path("guide.md")
body = p.read_text()
offset = body.index("## Reference")
note = "\\n## Checklist\\n\\n- Confirm the destination before saving.\\n\\n"
p.write_text(body[:offset] + note.lstrip("\\n") + body[offset:])`,
    sources: [
      {
        raw: "\\n## Checklist\\n\\n- Confirm the destination before saving.\\n\\n",
        path: "guide.md",
        text: "\n## Checklist\n\n- Confirm the destination before saving.\n\n",
      },
    ],
  },
];

it.each(pythonFlowCases)("$name", async ({ script, sources }) => {
  const flow = await withTreeSitterTree("python", script, (root) =>
    analyzePythonScript(root, script),
  );
  expect(flow).toMatchObject({ language: "python", text: script });
  expect(flow.sources).toHaveLength(sources.length);

  const tree = buildFlowSourceTree(flow);
  const embeds = tree.segments.filter((segment) => segment.kind === "embed");
  const richPieces = buildSourceRenderPieces(tree).filter(
    (piece) => piece.kind === "rich",
  );
  let embedCount = 0;
  let richCount = 0;

  for (const [index, expected] of sources.entries()) {
    const {
      raw,
      path = "a.md",
      text = raw,
      quote = '"',
      block = false,
      language = "markdown",
      offsets,
    } = expected;
    const anchor = expected.anchor ?? quote + (block ? "\n" : "") + raw + quote;
    const anchorStart = script.indexOf(anchor);
    expect(anchorStart).toBeGreaterThanOrEqual(0);
    expect(script.indexOf(anchor, anchorStart + 1)).toBe(-1);
    const rawStart = anchor.indexOf(raw, anchor.indexOf(quote) + quote.length);
    expect(rawStart).toBeGreaterThanOrEqual(0);
    const start = anchorStart + rawStart;
    const span = { start, end: start + raw.length };
    const paths = typeof path === "string" ? [path] : path;
    const source = flow.sources[index]!;

    expect(source).toMatchObject({
      span,
      layout: block ? "block" : "inline",
      origin: {
        language: "python",
        construct: "string-literal",
        attributes: { prefix: "", quote },
      },
      value: { text },
      child: null,
    });
    expect(source.sinks).toHaveLength(paths.length);
    expect(source.sinks).toEqual(
      expect.arrayContaining(
        paths.map((path) => ({ kind: "file-fragment", path })),
      ),
    );

    if (language === null) {
      expect(tree.segments).toContainEqual({
        kind: "text",
        span: { start: 0, end: script.length },
      });
      continue;
    }

    const embed = embeds[embedCount++];
    expect(embed).toMatchObject({ span, content: { language, text } });
    expect(embed!.document).toBeUndefined();
    expect(embed!.presentation).toEqual(block ? { kind: "rich" } : undefined);

    const project = prepareEmbedProjection(embed!)?.();
    expect(project).toBeDefined();
    expect(project!(0)).toBe(start);
    expect(project!(text.length)).toBe(span.end);
    if (offsets) {
      expect(offsets.map((_, offset) => project!(offset))).toEqual(
        offsets.map((offset) => start + offset),
      );
    }

    if (block) {
      expect(richPieces[richCount++]).toMatchObject({
        mode: language === "markdown" ? "rich-markdown" : "rich-code",
        text,
        sourceText: raw,
        sourceSpan: span,
      });
    }
  }

  expect(embeds).toHaveLength(embedCount);
  expect(richPieces).toHaveLength(richCount);
});

it("drops recovered definitions under a malformed module root", async () => {
  const script =
    'f"def example():\n    if enabled:\n        open("example.md", "w").write("fragment")\nif True:\n\t[';
  await withTreeSitterTree("python", script, (root) => {
    expect(root.type).toBe("ERROR");
    expect(analyzePythonScript(root, script).sources).toEqual([]);
  });
});
