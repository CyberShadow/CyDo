import assert from "node:assert/strict";
import test from "node:test";
import { table, code } from "./report.mjs";
import { declarationInventory } from "./sdk.mjs";

const WIRE = `export {};\ntype StdoutMessage = { type: 'w' };\ntype SDKControlRequestInner = { subtype: 'c' };\ntype SDKControlInitializeResponse = { k: 1 };\n`;

function check(title, body, expectation, { wire = WIRE } = {}) {
  test(title, () => {
    const run = () => declarationInventory(wire + body);
    if (expectation.error) {
      assert.throws(run, { message: expectation.error });
    } else {
      assert.deepEqual(expectation.pick(run()), expectation.value);
    }
  });
}

const ex = (name, value) => ({
  pick: (inventory) => inventory.exported[name],
  value,
});
const err = (line, message) => ({ error: `sdk.d.ts:${line}: ${message}` });
const errMatch = (error) => ({ error });

// Round 1
check(
  "merged interfaces",
  `export interface M { a: 1 }\nexport interface M { b: 2 }`,
  ex("M", ["a", "b"]),
);
check("export list rename", `interface P { x: 1 }\nexport { P as Q };`, {
  pick: (i) => [i.exported.Q, i.exported.P],
  value: [["x"], undefined],
});
check(
  "mapped literal",
  `export type F = { [K in 'a' | 'b']: 1 };`,
  ex("F", ["a", "b"]),
);
check(
  "untyped wire member is a key",
  ``,
  { pick: (i) => i.stdout, value: { w: ["foo", "type"] } },
  { wire: WIRE.replace("{ type: 'w' }", "{ type: 'w'; foo; }") },
);
check(
  "untyped discriminant rejected",
  ``,
  err(2, "unsupported discriminant any"),
  { wire: WIRE.replace("{ type: 'w' }", "{ type; }") },
);
check(
  "cyclic wire alias rejected",
  `type A = B;\ntype B = A;`,
  errMatch(/^sdk\.d\.ts:2: unsupported wire shape/),
  { wire: WIRE.replace("{ type: 'w' }", "A") },
);
check(
  "recursive export ok",
  `export type L = { next: L; v: 1 };`,
  ex("L", ["next", "v"]),
);
// Round 2
check(
  "qualified vs decoy",
  `declare namespace coreTypes { type X = { type: 'real' } }\ntype X = { type: 'decoy' };`,
  { pick: (i) => i.stdout, value: { real: ["type"] } },
  { wire: WIRE.replace("{ type: 'w' }", "coreTypes.X") },
);
check(
  "generic param shadows alias",
  `type T = { decoy: 1 };\nexport type G<T> = T & { a: 1 };`,
  ex("G", ["a", "type: T"]),
);
check(
  "private generic base",
  `interface Base<T> { k: T; base: 1 }\nexport interface C extends Base<string> { c: 1 }`,
  ex("C", ["base", "c", "k"]),
);
check("impossible discriminant rejected", ``, err(2, "impossible wire shape"), {
  wire: WIRE.replace("{ type: 'w' }", "{ type: 'a' } & { type: 'b' }"),
});
check(
  "function/class/enum/namespace/export import",
  `export declare function f(): void;\nexport declare class K { i: 1 }\nexport declare enum E { A, B }\nexport declare namespace N { const v: 1; }\nimport I = N.v;\nexport { I };\nexport import J = N;`,
  {
    pick: (i) => Object.keys(i.exported).sort(),
    value: ["E", "I", "J", "J.v", "K", "N", "N.v", "f", "typeof K"],
  },
);
check("enum members", `export declare enum E { A, B }`, ex("E", ["A", "B"]));
check(
  "reserved-prefix collisions",
  `declare const x: unique symbol;\nexport interface Q { "source: [x]": 1; [x]: 2; "index: string": 3; [k: string]: number }`,
  ex("Q", [
    "index: string",
    "property: index: string",
    "property: source: [x]",
    "source: [x]",
  ]),
);
// Round 3
check(
  "type args applied (alias)",
  `type WithMetadata<T> = T & { metadata: string };\nexport type Session = WithMetadata<{ id: string }>;`,
  ex("Session", ["id", "metadata"]),
);
check(
  "type args applied (heritage)",
  `type Base<T> = T & { common: number };\nexport interface I extends Base<{ before: string }> {}`,
  ex("I", ["before", "common"]),
);
check(
  "mapped generic instantiated",
  `type Flags<K extends string> = { [P in K]: boolean };\nexport type X = Flags<'before'>;`,
  ex("X", ["before"]),
);
check(
  "generic mapped declaration",
  `export type Flags<K extends string> = { [P in K]: boolean };`,
  ex("Flags", ["type: { [P in K]: boolean; }"]),
);
check(
  "local indexed access",
  `interface Events { started: { at: number } }\nexport type Started = Events["started"];`,
  ex("Started", ["at"]),
);
check(
  "typeof local",
  `declare const defaults: { a: number };\nexport type D = typeof defaults;`,
  ex("D", ["a"]),
);
check(
  "class extends ctor variable",
  `declare const Base: new () => { x: 1 };\nexport declare class C extends Base { y: 1 }`,
  ex("C", ["x", "y"]),
);
check(
  "statics not on instance",
  `declare class PrivateBase { static version: 1; constructor(a: 1); inst: 1 }\nexport type Instance = PrivateBase;\nexport interface Child extends PrivateBase {}`,
  {
    pick: (i) => [i.exported.Instance, i.exported.Child],
    value: [["inst"], ["inst"]],
  },
);
check(
  "class static side",
  `export declare class C { static version: 1; constructor(a: 1); inst: 1 }`,
  {
    pick: (i) => [i.exported.C, i.exported["typeof C"]],
    value: [["inst"], ["new: (a: 1): C", "version"]],
  },
);
check(
  "wire spelling equivalence",
  ``,
  { pick: (i) => i.stdout, value: { system: ["first", "second", "type"] } },
  {
    wire: WIRE.replace(
      "{ type: 'w' }",
      `{ type: 'system'; first: number } & { "type"  : "system"; second: string }`,
    ),
  },
);
check(
  "wire payload conflict",
  `type Event<T> = { type: "event"; payload: T };`,
  err(5, "conflicting wire member payload"),
  { wire: WIRE.replace("{ type: 'w' }", "Event<string> & Event<number>") },
);
check(
  "quoted export vs namespace",
  `declare const marker: 1;\nexport { marker as "N.K" };\nexport declare namespace N { interface K { flag: true } }`,
  {
    pick: (i) => [i.exported['"N.K"'], i.exported["N.K"]],
    value: [[], ["flag"]],
  },
);
check(
  "index signature in initialize rejected",
  ``,
  err(5, "unsupported wire index signature: [x: string]: unknown"),
  { wire: WIRE.replace("{ k: 1 }", "{ k: 1;\n[x: string]: unknown }") },
);
check(
  "external opaque in intersection",
  `import type { Ext } from 'pkg';\ntype Base = Ext & { a: 1 };\nexport type Foo = Base & { b: 1 };`,
  ex("Foo", ["a", "b", 'type: import("pkg").Ext']),
);
check(
  "external heritage",
  `import type { Ext } from 'pkg';\nexport interface I extends Ext<string> { a: 1 }`,
  ex("I", ["a", 'type: keyof import("pkg").Ext']),
);
check(
  "unresolvable external member access",
  `import type { Ext } from 'pkg';\nexport type V = Ext['x'];`,
  ex("V", ["type: Ext['x']"]),
);
check(
  "unresolvable mixes private local",
  `import type { Ext } from 'pkg';\ntype Local = { a: 1 };\nexport type V = Local | Ext['x'];`,
  err(7, "unresolvable V names unexported Local"),
);
check(
  "missing global heritage stays opaque",
  `export interface I extends Missing { a: 1 }`,
  ex("I", ["a", "type: keyof Missing"]),
);
check(
  "heritage arity error rejected",
  `interface B<T> { a: T }\nexport interface I extends B { b: 1 }`,
  errMatch(/^sdk\.d\.ts:6: Generic type/),
);
check(
  "mapped over never (accepted limit)",
  `export type E = { [K in never]: 1 };`,
  ex("E", ["type: {}"]),
);
check(
  "cyclic namespace re-export",
  `export declare namespace N { export import Self = N; const v: 1; }`,
  errMatch(/^sdk\.d\.ts:5: cyclic namespace export N.Self/),
);

check(
  "same-named imports stay distinct",
  `import type { ZodRawShape as Old } from "zod/v3";
import type { ZodRawShape as New } from "zod/v4";
export type Shapes = Old | New;`,
  ex("Shapes", [
    'type: import("zod/v3").ZodRawShape',
    'type: import("zod/v4").ZodRawShape',
  ]),
);
check("non-module rejected", "", err(1, "sdk.d.ts is not a module"), {
  wire: WIRE.replace("export {};\n", ""),
});

test("report escapes pipes in inline code in table cells", () => {
  assert.equal(
    table(["key"], [[code("x|y")]]),
    '| key |\n| --- |\n| `"x\\|y"` |',
  );
});

test("mapped symbol keys are stable across checker programs and qualified by declaration", () => {
  const source =
    WIRE +
    `
declare const verifierTag: unique symbol;
export type VerifierMapped = Record<typeof verifierTag, string>;
declare namespace A { const tag: unique symbol; interface Fields { [tag]: 1 } }
declare namespace B { const tag: unique symbol; interface Fields { [tag]: 2 } }
export interface Combined extends A.Fields, B.Fields {}
`;
  const first = declarationInventory(source);
  assert.deepEqual(declarationInventory(source), first);
  assert.deepEqual(first.exported.VerifierMapped, ["source: [verifierTag]"]);
  assert.deepEqual(first.exported.Combined, [
    "source: [A.tag]",
    "source: [B.tag]",
  ]);
});

check(
  "mapped symbol keys are rejected in wire shapes",
  `
declare const tag: unique symbol;
type Phantom = { [K in typeof tag]: number };
`,
  errMatch(/^sdk\.d\.ts:2: unsupported wire member source: \[tag\]/),
  {
    wire: WIRE.replace("{ type: 'w' }", "{ type: 'w' } & Phantom"),
  },
);

check(
  "an imported computed name must resolve as a value",
  "import { dispose } from 'pkg';\nexport interface I { [dispose](): void; keep: 1 }",
  errMatch(/^sdk\.d\.ts:6: .*only refers to a type/),
);

check(
  "opaque bases retain both brands and a real external field",
  `
import type { A, B } from "pkg";
export interface I extends A, B { local: 1; external: 1 }
`,
  ex("I", [
    "external",
    "local",
    'type: keyof import("pkg").A',
    'type: keyof import("pkg").B',
  ]),
);

check(
  "bare keyof and unfiltered homomorphic mappings preserve an opaque brand",
  `
import type { Ext } from "pkg";
export type Keys = keyof Ext;
export type View = { [K in keyof Ext]: boolean };
`,
  {
    pick: ({ exported }) => [exported.Keys, exported.View],
    value: Array.from({ length: 2 }, () => ['type: keyof import("pkg").Ext']),
  },
);

for (const expression of [
  "Record<keyof Ext, number>",
  "Pick<Ext, keyof Ext>",
  "Extract<Ext, {name: string}>",
  "{ [K in keyof Ext as Uppercase<K>]: number }",
  "{ [K in keyof Ext as `prefix${K}`]: number }",
  "{ [K in keyof Ext & string]: boolean }",
]) {
  check(
    `opaque key computation is rejected: ${expression}`,
    `import type { Ext } from "pkg";\nexport type View = ${expression};`,
    err(6, "unsupported computed keys on an opaque external type"),
  );
}

check(
  "a conditional shape cannot select a branch from stub members",
  'import type { Ext } from "pkg";\nexport type View = Ext extends {name: string} ? {named: 1} : {unnamed: 1};',
  err(6, "unsupported conditional keys on an opaque external type"),
);

check(
  "a wire Pick must not lose fields from an opaque external",
  'import type { Ext } from "pkg";',
  err(2, "unsupported computed keys on an opaque external type"),
  {
    wire: WIRE.replace(
      "{ type: 'w' }",
      "{ type: 'w' } & Pick<Ext, Extract<keyof Ext, string>>",
    ),
  },
);

test("opaque call and construct arguments are qualified by their source module", () => {
  const source =
    WIRE +
    `
import type { A } from "one";
export interface I { (a: A): void; new (a: A): I }
`;
  const first = declarationInventory(source).exported.I;
  const second = declarationInventory(source.replace('"one"', '"two"')).exported
    .I;
  assert.deepEqual(first, [
    'call: (a: import("one").A): void',
    'new: (a: import("one").A): I',
  ]);
  assert.deepEqual(
    second,
    first.map((key) => key.replace('"one"', '"two"')),
  );
});

check(
  "a merged class inventories its instance, static and namespace sides separately",
  `
export declare class VerifierClient { request(): void; static create(): VerifierClient; }
export declare namespace VerifierClient {
  interface Options { timeout: number }
  const version: string;
}
`,
  {
    pick: ({ exported }) => exported,
    value: {
      VerifierClient: ["request"],
      "typeof VerifierClient": ["create", "new: (): VerifierClient"],
      "VerifierClient.Options": ["timeout"],
      "VerifierClient.version": [],
    },
  },
);

check(
  "a merged enum keeps namespace declarations out of its keys",
  `
export declare enum Mode { Read, Write }
export declare namespace Mode {
  function parse(text: string): Mode;
  interface Options { strict: boolean }
}
`,
  {
    pick: ({ exported }) => exported,
    value: {
      Mode: ["Read", "Write"],
      "Mode.Options": ["strict"],
      "Mode.parse": [],
    },
  },
);

check(
  "a merged function keeps its namespace declarations on their own entries",
  `
export declare function read(): void;
export declare namespace read { interface Options { strict: boolean } }
`,
  {
    pick: ({ exported }) => exported,
    value: { read: [], "read.Options": ["strict"] },
  },
);

check(
  "an unresolvable alias may name another export through a resolved alias",
  `
import type { Ext } from 'pkg';
declare namespace N { class P { a: 1 } }
import Published = N.P;
export { Published };
export type E = Published | Ext['x'];
`,
  {
    pick: ({ exported }) => [exported.Published, exported.E],
    value: [["a"], ["type: Published | Ext['x']"]],
  },
);

check(
  "impossible generic intersections contribute no export keys",
  `
type Started = { state: "started"; startedAt: string };
type Ended = { state: "ended"; endedAt: string };
type Result<T> = T & Started;
export type Impossible = Result<Ended>;
export type Mixed = Result<Ended> | { state: "idle"; since: string };
`,
  {
    pick: ({ exported }) => [exported.Impossible, exported.Mixed],
    value: [[], ["since", "state"]],
  },
);

test("emitted private fields on a base and subclass retain stable, distinct keys", () => {
  const source =
    WIRE +
    `
declare class Base { #private; }
export declare class Client extends Base { #private; }
`;
  const result = declarationInventory(source);
  assert.deepEqual(result.exported.Client, [
    "source: Base.#private",
    "source: Client.#private",
  ]);
  assert.deepEqual(declarationInventory(source), result);
});

check(
  "base namespace values stay on the derived static side",
  `
declare class Base {}
declare namespace Base { const version: string }
export declare class Client extends Base {}
export declare namespace Client { const local: string }
`,
  {
    pick: ({ exported }) => exported,
    value: {
      Client: [],
      "typeof Client": ["new: (): Client", "version"],
      "Client.local": [],
    },
  },
);

check(
  "relative imports are rejected at the import",
  `
import type { Payload } from "./payload.js";
export interface Message { payload: Payload; }
`,
  err(6, "unsupported relative import ./payload.js"),
);

check(
  "invalid compiler stubs report the import line",
  "import type { object as ObjectType } from 'pkg';\nexport type Schema = ObjectType;",
  err(
    5,
    "unsupported external declaration: Interface name cannot be 'object'.",
  ),
);

for (const factory of ["object", "strictObject"]) {
  check(
    `imported Zod ${factory} type query is rejected at its use`,
    `import * as z from 'zod/v4';\nexport declare const WorkspaceSettingsSchema: ReturnType<typeof z.${factory}>;`,
    err(6, `unsupported external type query typeof z.${factory}`),
  );
}

check(
  "external class bases are rejected at the heritage clause",
  "import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';\nexport declare class TracedTransport extends StdioClientTransport { traceId: string }",
  err(6, "unsupported external class heritage"),
);

check(
  "external implementations are rejected at the heritage clause",
  "import type { Transport as McpTransport } from '@modelcontextprotocol/sdk/shared/transport.js';\nexport declare class TracedTransport implements McpTransport { traceId: string }",
  err(6, "unsupported external class heritage"),
);
