const assert = require("node:assert/strict");
const { test } = require("node:test");
const { declarationsFromText } = require("./sdk-inventory.cjs");

const ts = require(process.env.CYDO_TEST_TYPESCRIPT);

const controls = `
  type SDKControlRequestInner = SDKControlInitializeRequest | SDKControlInterruptRequest;
  type SDKControlInitializeRequest = { subtype: "initialize"; hooks?: object };
  type SDKControlInitializeResponse =
    { commands: string[] } | { commands: string[]; models: string[] };
  type SDKControlInterruptRequest = { subtype: "interrupt" };
  type ControlResponse = { subtype: "success"; request_id: string; response: object };
  type ControlErrorResponse = { subtype: "error"; request_id: string; error: string };
`;

function extract(stdout) {
  return declarationsFromText(ts, stdout + controls);
}

test("expands stdout aliases, unions, intersections and literal unions", () => {
  const { stdout } = extract(`
    declare namespace coreTypes { type Result = Tags & (Timed | Counted); }
    type StdoutMessage = coreTypes.Result | KeepAlive;
    type Tags = { type: "result"; subtype: Outcome };
    type Outcome = "success" | "error";
    type Timed = { duration_ms: number };
    type Counted = { num_turns: number };
    type KeepAlive = { type: "keep_alive" };
  `);

  assert.deepEqual(stdout, {
    keep_alive: ["type"],
    "result/error": ["duration_ms", "num_turns", "subtype", "type"],
    "result/success": ["duration_ms", "num_turns", "subtype", "type"],
  });
});

test("pairs control requests with their declared response keys", () => {
  const { controls } = extract('type StdoutMessage = { type: "keep_alive" };');

  assert.deepEqual(controls, {
    initialize: {
      request: ["hooks", "subtype"],
      response: ["commands", "models"],
    },
    interrupt: { request: ["subtype"], response: [] },
  });
});

test("extracts success and error envelope keys separately", () => {
  const { controlEnvelope } = extract(
    'type StdoutMessage = { type: "keep_alive" };'
  );

  assert.deepEqual(controlEnvelope, {
    success: ["request_id", "response", "subtype"],
    error: ["error", "request_id", "subtype"],
  });
});

test("rejects unsupported stdout members and discriminants", () => {
  assert.throws(
    () => extract("type StdoutMessage = string;"),
    /Unsupported shape.*string/
  );
  assert.throws(
    () => extract("type StdoutMessage = { type: string };"),
    /Unsupported discriminant.*string/
  );
});

test("intersects overlapping subtype literals", () => {
  const { stdout } = extract(`
    type StdoutMessage = {type:"system"; subtype:"one" | "two"} & {subtype:"two" | "three"};
  `);
  assert.deepEqual(stdout, { "system/two": ["subtype", "type"] });
});

for (const order of ["Narrow & Broad", "Broad & Narrow"]) {
  test(`resolves intersection ${order}`, () => {
    const { stdout } = extract(`
      type Narrow = {type:"only"};
      type Broad = {type:"only" | "other"; field:string};
      type StdoutMessage = ${order};
    `);
    assert.deepEqual(stdout, { only: ["field", "type"] });
  });
}

test("instantiates a generic without falling back to a shadowed alias", () => {
  const { stdout } = extract(`
    type Param = {unrelated:number};
    type Base<Param extends object> = Param;
    type Wide = {type:"only" | "other"};
    type StdoutMessage = Base<{type:"only"}> & Wide;
  `);
  assert.deepEqual(stdout, { only: ["type"] });
});

test("resolves a qualified namespace member", () => {
  const { stdout } = extract(`
    declare namespace ns { type M = {type:"qualified"; field:number}; }
    type StdoutMessage = ns.M;
  `);
  assert.deepEqual(stdout, { qualified: ["field", "type"] });
});

test("rejects a contradictory union member", () => {
  assert.throws(() =>
    extract('type StdoutMessage = {type:"keep"} | ({type:"a"} & {type:"b"});')
  );
});

test("rejects an unresolved name or import used as a shape", () => {
  assert.throws(() => extract('type StdoutMessage = {type:"a"} | Missing;'));
  assert.throws(() =>
    extract(
      'import type { Foo } from "nowhere"; type StdoutMessage = {type:"a"} | Foo;'
    )
  );
});

test("rejects an unresolved heritage base", () => {
  assert.throws(() =>
    extract('interface X extends Missing {type:"a"} type StdoutMessage = X;')
  );
});

for (const [label, shape] of [
  ["index signature", '{type:"a"; [key:string]:unknown}'],
  ["non-literal type", "{type:string}"],
  ["optional subtype", '{type:"a"; subtype?:"b"}'],
  ["slash in type", '{type:"a/b"}'],
]) {
  test(`rejects ${label}`, () => {
    assert.throws(() => extract(`type StdoutMessage = ${shape};`));
  });
}

const rewindControls =
  controls.replace(
    "SDKControlInitializeRequest | SDKControlInterruptRequest",
    "SDKControlInitializeRequest | SDKControlInterruptRequest | SDKControlRewindFilesRequest"
  ) + 'type SDKControlRewindFilesRequest = {subtype:"rewind_files"};';

function extractRewind(query) {
  return declarationsFromText(
    ts,
    'type StdoutMessage = {type:"keep_alive"};' + rewindControls + query
  );
}

test("preserves __proto__ as a stdout kind, control subtype and property", () => {
  const { stdout, controls: operations } = declarationsFromText(
    ts,
    'type StdoutMessage = { type: "__proto__"; "__proto__": string };' +
      controls.replace('subtype: "interrupt"', 'subtype: "__proto__"')
  );
  assert.equal(Object.hasOwn(stdout, "__proto__"), true);
  assert.deepEqual(stdout.__proto__, ["__proto__", "type"]);
  assert.equal(Object.hasOwn(operations, "__proto__"), true);
  assert.deepEqual(operations.__proto__.request, ["subtype"]);
});

const standardQuery =
  "export interface Query { rewindFiles(): Promise<RewindFilesResult>; }";
const rewindResult =
  "type RewindFilesResult = {canRewind:boolean; skippedLinks?:number};";

test("pairs rewind_files with Query.rewindFiles's declared response", () => {
  assert.deepEqual(
    extractRewind(standardQuery + rewindResult).controls.rewind_files.response,
    ["canRewind", "skippedLinks"]
  );
});

for (const [label, query] of [
  [
    "generic Query",
    "interface Query<Result> { rewindFiles(): Promise<Result> } type Result = {wrong:1};",
  ],
  [
    "generic rewindFiles",
    "interface Query { rewindFiles<T>(): Promise<T> } type T = {wrongTopLevelKey:true};",
  ],
  [
    "merged Query",
    standardQuery +
      rewindResult +
      "interface Query { rewindFiles(x:number): Promise<{wrong:1}> }",
  ],
  [
    "local Promise",
    "type Promise<T> = {wrong:T};" + standardQuery + rewindResult,
  ],
  [
    "unresolved Query base",
    "interface Query extends Missing { rewindFiles(): Promise<RewindFilesResult> }" +
      rewindResult,
  ],
]) {
  test(`rejects rewindFiles with ${label}`, () => {
    assert.throws(() => extractRewind(query));
  });
}

const heartbeat = 'type StdoutMessage = {type:"keep_alive"};';
const contradiction = '({tag:"a"; aOnly:1} & {tag:"b"; bOnly:2})';
for (const [label, source, diagnostic] of [
  [
    "duplicate stdout alias",
    'export type StdoutMessage = {type:"one"}; export type StdoutMessage = {type:"two"};',
    /TS2300.*StdoutMessage/,
  ],
  [
    "duplicate response alias",
    heartbeat + "type SDKControlInitializeResponse = {second:1};",
    /TS2300.*SDKControlInitializeResponse/,
  ],
  [
    "transitive unresolved base",
    'interface Base extends Missing { inherited:1 } interface Leaf extends Base { type:"ok" } type StdoutMessage = Leaf;',
    /TS2304.*Missing/,
  ],
  [
    "mapped unresolved base",
    'interface Base extends Missing { type:"ok" } type StdoutMessage = Required<Base>;',
    /TS2304.*Missing/,
  ],
  [
    "invalid Pick",
    'interface Base {type:"ok"} type StdoutMessage = Pick<Base, "type" | "missing">;',
    /TS2344/,
  ],
  [
    "allowlisted import determining mapped keys",
    'import type { External } from "zod/v4"; type StdoutMessage = {type:"ok"} & Pick<External, "field">;',
    /Unresolved shape dependency.*External/,
  ],
  [
    "allowlisted inline import determining mapped keys",
    'type StdoutMessage = {type:"ok"} & Pick<import("zod/v4").External, "field">;',
    /Unresolved shape dependency.*External/,
  ],
  [
    "allowlisted global determining keys through a property value",
    'type Holder = { value: AbortSignal }; type StdoutMessage = {type:"ok"} & Pick<Holder["value"], "field">;',
    /Unresolved shape dependency.*AbortSignal/,
  ],
  [
    "contradictory paired response",
    heartbeat +
      controls.replace(
        "{ commands: string[] } | { commands: string[]; models: string[] }",
        "{ok:boolean} | " + contradiction
      ),
    /Unsupported shape.*never/,
  ],
  [
    "contradictory envelope",
    heartbeat +
      controls.replace(
        '{ subtype: "success"; request_id: string; response: object }',
        "{ok:boolean} | " + contradiction
      ),
    /Unsupported shape.*never/,
  ],
]) {
  test(`rejects ${label}`, () => {
    const fullSource = source.includes("type SDKControlRequestInner")
      ? source
      : source + controls;
    assert.throws(() => declarationsFromText(ts, fullSource), diagnostic);
  });
}

test("rejects a contradictory rewind payload", () => {
  assert.throws(
    () =>
      extractRewind(
        standardQuery +
          "type RewindFilesResult = {ok:boolean} | " +
          contradiction +
          ";"
      ),
    /Unsupported shape.*never/
  );
});

test("tolerates an allowlisted global in an uninspected property value", () => {
  const { stdout } = extract(
    'type StdoutMessage = {type:"heartbeat"; signal:AbortSignal};'
  );
  assert.deepEqual(stdout, { heartbeat: ["signal", "type"] });
});

test("requires computed keys to resolve to string or number literals", () => {
  assert.throws(
    () =>
      extract(`
      type K = keyof AbortSignal;
      declare const key: K & "invented";
      type StdoutMessage = {type:"ok"; [key]:1};
    `),
    /Unresolved shape dependency AbortSignal/
  );
  assert.throws(
    () =>
      extract(
        'declare const key: unique symbol; type StdoutMessage = {type:"ok"; [key]:1};'
      ),
    /Unsupported computed key/
  );
  const { stdout } = extract(
    'declare const key: 42; type StdoutMessage = {type:"ok"; [key]:1; ["field"]:2};'
  );
  assert.deepEqual(stdout, { ok: ["42", "field", "type"] });
});

test("rejects a mapped key source reached through generic indexed access", () => {
  assert.throws(
    () =>
      extract(`
      type At<T, K extends keyof T> = T[K];
      type Holder = {value:AbortSignal};
      type StdoutMessage = {type:"ok"} & Pick<At<Holder, "value">, "ghost">;
    `),
    /Unresolved key type At<Holder, "value">/
  );
});
