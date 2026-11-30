import { toolOutput as toolOutputContext } from "./contentFlow";
import { beforeAll, describe, expect, it } from "vitest";
import {
  loadParsedShellDocument,
  type ParsedShellDocument,
} from "./shellParser";
import { configureTreeSitterAssets } from "./treeSitterRuntime";
import { installedTreeSitterBytes } from "../test-support/treeSitterAssets";
import {
  commandOutput,
  resolveOutputPath,
  shellArgumentWords,
  shellFdTable,
  shellDescriptors,
  type ShellFdBinding,
} from "./shellFdTable";

beforeAll(() => {
  configureTreeSitterAssets(installedTreeSitterBytes);
});

const parsedShellDocumentInvariant = "parsed shell document invariant:";

function ownerIdAt(
  document: ParsedShellDocument,
  source: string,
  searchStart = 0,
): number {
  const commandStart = source.indexOf("cat", searchStart);
  if (commandStart < 0) throw new Error("test command marker missing");
  const owner = document.commands.find(
    (command) => command.name.rawSpan.start === commandStart,
  );
  if (owner === undefined) throw new Error("test command owner missing");
  return owner.id;
}

async function loadDocument(source: string): Promise<ParsedShellDocument> {
  const result = await loadParsedShellDocument(source);
  if (!result.ok)
    throw new Error(
      `expected normalized document: ${source}: ${result.reason}`,
    );
  return result.document;
}

const inheritedStdin = { kind: "inherited-stdin" } as const;
const toolOutput = { kind: "tool-output" } as const;
const discard = { kind: "discard" } as const;

function file(
  path: string,
  mode: "overwrite" | "append" = "overwrite",
): ShellFdBinding {
  return { kind: "file", path, mode };
}

// Numeric expectations identify source bindings by their redirect index.
type ExpectedBinding = readonly [fd: number, binding: ShellFdBinding | number];

async function expectBindings(
  source: string,
  bindings: readonly ExpectedBinding[],
  searchStart = 0,
): Promise<void> {
  const document = await loadDocument(source);
  const expected = new Map<number, ShellFdBinding>([
    [0, inheritedStdin],
    [1, toolOutput],
    [2, toolOutput],
  ]);
  for (const [fd, binding] of bindings) {
    if (typeof binding === "number") {
      const redirect = document.redirects[binding];
      if (redirect === undefined)
        throw new Error("test source redirect missing");
      expected.set(fd, { kind: "source", redirectId: redirect.id });
    } else {
      expected.set(fd, binding);
    }
  }
  expect(
    shellFdTable(
      document,
      ownerIdAt(document, source, searchStart),
      toolOutputContext,
    ),
    source,
  ).toEqual(expected);
}

describe("resolveOutputPath", () => {
  it.each([
    ["", "a/../../dev/stdout", "unsupported-device"],
    ["", "/dev/stdout", "descriptor"],
    ["/dev", "null", "discard"],
    ["/dev", "../tmp/x", "file"],
    ["dev", "null", "unsupported-device"],
    ["sub", "dev/null", "file"],
  ])("resolves cwd %j and operand %j as %s", (cwd, path, kind) => {
    expect(resolveOutputPath(path, "overwrite", cwd).kind).toBe(kind);
  });
});

describe("shell fd table", () => {
  it("starts with inherited stdin and tool output for stdout and stderr", async () => {
    await expectBindings("cat", []);
  });

  it.each([
    ["cat >out.md", [[1, file("out.md")]]],
    ["cat >>out.md", [[1, file("out.md", "append")]]],
    ["cat >|out.md", [[1, file("out.md")]]],
    [
      "cat &>all.log",
      [
        [1, file("all.log")],
        [2, file("all.log")],
      ],
    ],
    [
      "cat &>>all.log",
      [
        [1, file("all.log", "append")],
        [2, file("all.log", "append")],
      ],
    ],
    [
      "cat >&output.log",
      [
        [1, file("output.log")],
        [2, file("output.log")],
      ],
    ],
    ["cat 1>out.md", [[1, file("out.md")]]],
    ["cat > dev/null", [[1, { kind: "unknown" }]]],
    ["cat > ../../dev/stdout", [[1, { kind: "unknown" }]]],
    ["cat > proc/self/fd/1", [[1, { kind: "unknown" }]]],
    ["cat > sub/f.md", [[1, file("sub/f.md")]]],
    ["cat > ../f.md", [[1, file("../f.md")]]],
    ["cat > out/", [[1, { kind: "unknown" }]]],
    ["cat > out/.", [[1, { kind: "unknown" }]]],
    ["cat >$OUT", [[1, { kind: "unknown" }]]],
    ["cat >first.md >later.py", [[1, file("later.py")]]],
    ["cat >first.py >&2", []],
    ["cat >out.md 1<&0", [[1, inheritedStdin]]],
    ["cat 2>error.log", [[2, file("error.log")]]],
    ['cat >"2"', [[1, file("2")]]],
    [
      'cat &>"2"',
      [
        [1, file("2")],
        [2, file("2")],
      ],
    ],
  ] as const)("binds output redirects for %s", async (source, bindings) => {
    await expectBindings(source, bindings);
  });

  it("uses redirects from only the selected command", async () => {
    const source = "cat >first.md 3>extra; cat >second.py";
    await expectBindings(
      source,
      [[1, file("second.py")]],
      source.indexOf(";") + 1,
    );
  });

  it.each([
    ["cat <in", [[0, { kind: "unknown" }]]],
    ["cat <<EOF\nbody\nEOF", [[0, 0]]],
    ["cat <<<value", [[0, 0]]],
    ["cat <<EOF <in\nbody\nEOF", [[0, { kind: "unknown" }]]],
    ["cat <in <<EOF\nbody\nEOF", [[0, 1]]],
    ["cat <<EOF <&1\nbody\nEOF", [[0, toolOutput]]],
    [
      "cat <<EOF 2<&0\nbody\nEOF",
      [
        [0, 0],
        [2, 0],
      ],
    ],
    ["cat 2<<EOF\nbody\nEOF", [[2, 0]]],
  ] as const)("binds input redirects for %j", async (source, bindings) => {
    await expectBindings(source, bindings);
  });

  it.each([
    [
      "cat 2>f 1>&2",
      [
        [1, file("f")],
        [2, file("f")],
      ],
    ],
    ["cat 1>&2 2>f", [[2, file("f")]]],
    [
      'cat 2>f 1>&"02"',
      [
        [1, file("f")],
        [2, file("f")],
      ],
    ],
    [
      "cat 2>f 1>&'0'2",
      [
        [1, file("f")],
        [2, file("f")],
      ],
    ],
    [
      'cat 3>f 4<&"03" 1>&4',
      [
        [1, file("f")],
        [3, file("f")],
        [4, file("f")],
      ],
    ],
  ] as const)(
    "copies the descriptor binding in effect for %s",
    async (source, bindings) => {
      await expectBindings(source, bindings);
    },
  );

  it.each([
    ["cat 2147483647>out", [[2147483647, file("out")]]],
    ["cat 2147483648>out", [[1, file("out")]]],
    ["cat 2147483648<in", [[0, { kind: "unknown" }]]],
  ] as const)(
    "honors the descriptor limit for %s",
    async (source, bindings) => {
      await expectBindings(source, bindings);
    },
  );

  it.each([
    ["2147483647", []],
    [
      "2147483648",
      [
        {
          kind: "literal",
          value: "2147483648",
          rawSpan: { start: 10, end: 20 },
        },
      ],
    ],
  ] as const)(
    "returns argument words around %s>out in source order",
    async (fd, extraWords) => {
      const document = await loadDocument(`cat first ${fd}>out "$FILE" last`);
      const command = document.commands[0]!;
      const redirects = command.redirectIds.map(
        (id) => document.redirects[id]!,
      );
      expect(shellArgumentWords(command.arguments, redirects)).toMatchObject([
        { kind: "literal", value: "first", rawSpan: { start: 4, end: 9 } },
        ...extraWords,
        { kind: "nonliteral", rawSpan: { start: 25, end: 32 } },
        { kind: "literal", value: "last", rawSpan: { start: 33, end: 37 } },
      ]);
    },
  );

  it.each([
    ["cat >/dev/null", [[1, discard]]],
    ["cat >//dev//null", [[1, discard]]],
    ["cat 1>/dev/null", [[1, discard]]],
    ["cat >|/dev/null", [[1, discard]]],
    [
      "cat &>/dev/null",
      [
        [1, discard],
        [2, discard],
      ],
    ],
    [
      "cat &>>/dev/null",
      [
        [1, discard],
        [2, discard],
      ],
    ],
  ] as const)("discards output for %s", async (source, bindings) => {
    await expectBindings(source, bindings);
  });
});

describe("shell fd table parser boundaries", () => {
  it.each([
    "cat >&-",
    "cat <&-",
    "cat 0>out",
    "cat 0>&1",
    "cat 0<&1",
    "cat 0<<EOF\nbody\nEOF",
    "cat 01>out",
    "cat 02>out",
    "cat 01<<EOF\nbody\nEOF",
    "cat 02<<EOF\nbody\nEOF",
  ])("keeps unsupported native redirect source unsafe: %s", async (source) => {
    await expect(
      loadParsedShellDocument(source),
      source,
    ).resolves.toMatchObject({
      ok: false,
    });
  });
});

describe("shell fd table invariants", () => {
  it("fails fast for an unknown command ID", async () => {
    const document = await loadDocument("cat >out.py");
    expect(() => shellFdTable(document, 999, toolOutputContext)).toThrow(
      "command id invariant",
    );
  });

  it("validates command and redirect ownership before applying redirects", async () => {
    const document = await loadDocument("cat 2>out.py");
    const ownerId = ownerIdAt(document, document.source);
    const redirect = document.redirects[0];
    if (redirect === undefined) throw new Error("test redirect missing");

    for (const malformed of [
      {
        ...document,
        commands: document.commands.map((command) =>
          command.id === ownerId ? { ...command, redirectIds: [] } : command,
        ),
      },
      {
        ...document,
        redirects: document.redirects.map((candidate) => ({
          ...candidate,
          ownerId: ownerId + 1,
        })),
      },
    ] as const)
      expect(() => shellFdTable(malformed, ownerId, toolOutputContext)).toThrow(
        parsedShellDocumentInvariant,
      );
  });

  it("validates native numeric descriptor provenance before applying redirects", async () => {
    const document = await loadDocument("cat 2>out");
    const redirect = document.redirects[0];
    const descriptor = redirect?.descriptor;
    if (redirect?.kind !== "file" || descriptor?.kind !== "number")
      throw new Error("test numeric descriptor is incomplete");
    expect(() =>
      shellFdTable(
        {
          ...document,
          redirects: [
            {
              ...redirect,
              descriptor: {
                kind: "number",
                rawSpan: descriptor.rawSpan,
                value: "1",
              },
            },
          ],
        },
        redirect.ownerId,
        toolOutputContext,
      ),
    ).toThrow("parsed shell document invariant: redirect descriptor value");
  });
});

describe("command output context", () => {
  const inherited = {
    stdout: { kind: "file", path: "stdout.md", mode: "append" },
    stderr: { kind: "file", path: "stderr.md", mode: "overwrite" },
  } as const;
  const unknown = { kind: "unknown" } as const;
  const pipe = (consumerId: number) => ({ kind: "pipe", consumerId });

  it.each([
    ["cat", 0, inherited.stdout],
    ["true; cat", 1, inherited.stdout],
    ["cat | true", 0, unknown],
    ["true | cat >f | true", 1, unknown],
    ["true | cat", 1, inherited.stdout],
    ["cat <<EOF | true\nx\nEOF", 0, unknown],
    ["cat >f", 0, file("f")],
    ["cat >>f", 0, file("f", "append")],
    ["cat >/dev/null", 0, discard],
    ["cat 2>e 1>&2", 0, file("e")],
    ["cat >a >b", 0, unknown],
    ["exec >f; cat", 1, unknown],
    ["cat >/dev/stdout", 0, inherited.stdout],
    ["cat >//dev/stdout", 0, inherited.stdout],
    ["cat >/./dev/stdout", 0, inherited.stdout],
    ["cat 2>e >/dev/stderr", 0, file("e")],
    ["cat 2>e >/dev/../dev/stderr", 0, file("e")],
    ["cat 1>&2", 0, inherited.stderr],
    ["cat 1</dev/stderr <<EOF\nx\nEOF", 0, inherited.stderr],
    ["cat 1</dev/stdout", 0, inherited.stdout],
  ] as const)("resolves stdout for %s stage %s", async (source, id, stdout) => {
    const document = await loadDocument(source);
    expect(commandOutput(document, id, inherited).stdout).toEqual(stdout);
  });

  it("binds each stage's open pipe ends before replaying redirects", async () => {
    const document = await loadDocument("cat | cat >f | cat");
    const first = shellFdTable(document, 0, inherited);
    const middle = shellFdTable(document, 1, inherited);
    const last = shellFdTable(document, 2, inherited);
    expect([first.get(0), first.get(1)]).toEqual([inheritedStdin, pipe(1)]);
    expect([middle.get(0), middle.get(1)]).toEqual([pipe(1), file("f")]);
    expect([last.get(0), last.get(1)]).toEqual([pipe(2), inherited.stdout]);
  });

  it("duplicates final stdout onto stderr for |&", async () => {
    const document = await loadDocument("cat 2>e |& cat");
    expect(shellFdTable(document, 0, inherited).get(2)).toEqual(pipe(1));
    const redirected = await loadDocument("cat >f 2>e |& cat");
    expect(shellFdTable(redirected, 0, inherited).get(2)).toEqual(file("f"));
  });
});

it("preserves the input pipe through /dev/stdout while MULTIOS obscures stdout", async () => {
  const document = await loadDocument(
    "cat <<EOF | cat 1>&0 </dev/stdout >x.md\nx\nEOF",
  );
  const { forCommand } = shellDescriptors(document, toolOutputContext);
  const producer = forCommand(0);
  const pipe = producer.table.get(1)!;
  expect(pipe).toEqual({ kind: "pipe", consumerId: 1 });
  if (pipe.kind !== "pipe") throw new Error("expected outgoing pipe");
  const consumer = forCommand(pipe.consumerId!);
  expect(consumer.table.get(0)).toBe(pipe);
  expect(consumer.output.stdout).toEqual({ kind: "unknown" });
});

it.each([
  [
    "cat 1>out.md 2>/dev/fd/1",
    [
      [1, file("out.md")],
      [2, file("out.md")],
    ],
  ],
  [
    "cat 2>/dev/null 1>/dev/fd/2",
    [
      [1, discard],
      [2, discard],
    ],
  ],
] as const)(
  "binds redirect aliases to the current descriptor in %s",
  async (source, bindings) => {
    await expectBindings(source, bindings);
  },
);

it.each(["/dev/tty", "/proc/self/fd/1", "//proc/self/fd/1"])(
  "gives a redirect to %s an unknown binding",
  async (target) => {
    await expectBindings(`cat >${target}`, [[1, { kind: "unknown" }]]);
  },
);
