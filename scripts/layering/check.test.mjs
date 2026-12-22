import assert from "node:assert/strict";
import { test } from "node:test";
import { checkAppRatchet, checkLayering, scanSource } from "./check.mjs";

const workerPath = "source/cydo/base/worker.d";

function fixture(name, body = "") {
  return scanSource(`source/${name.replaceAll(".", "/")}.d`, `module ${name};\n${body}`);
}

const ignored = [
  ["line comment", "// import cydo.decoy;"],
  ["block comment", "/* import cydo.decoy; */"],
  ["nested comment", "/+ /+ import cydo.inner; +/ import cydo.decoy; +/"],
  ["escaped string", 'enum text = "escaped \\"; import std.decoy;";'],
  ["backtick string", "enum text = `import std.decoy;`;", true],
  ["raw string", 'enum text = r"import std.decoy;";', true],
  ["parenthesis string", 'enum text = q"(() import std.decoy;)";', true],
  ["bracket string", 'enum text = q"[[] import std.decoy;]";', true],
  ["brace string", 'enum text = q"{{} import std.decoy;}";', true],
  ["angle string", 'enum text = q"<<> import std.decoy;>";', true],
  ["heredoc", 'enum text = q"END\nimport std.decoy;\nEND";', true],
  ["token string", "enum text = q{ {} import std.decoy; };", true],
  ["character literal", "enum brace = '{';"],
];

for (const [description, fragment, containsLiteralImport] of ignored) {
  test(`masks a ${description} and preserves source line numbers`, () => {
    const source = `module cydo.base.worker;\n${fragment}\nimport cydo.base.real;`;
    const literalImports = containsLiteralImport
      ? [{ target: "std.decoy", selective: false, line: 2 }]
      : [];
    const { tokens, ...scanned } = scanSource(workerPath, source);
    assert.deepEqual(scanned, {
      name: "cydo.base.worker",
      path: workerPath,
      imports: [{ target: "cydo.base.real", line: fragment.split("\n").length + 2, kind: "prod" }],
      externalImports: [],
      literalImports,
    });
  });
}

for (const literal of ['"import cydo.decoy;"', "q{ import cydo.decoy; }"]) {
  test(`rejects a possible string mixin from ${literal}`, () => {
    assert.throws(() => fixture("cydo.base.worker", `mixin(${literal});`), Error);
  });
}

test("requires a module declaration", () => {
  assert.throws(() => scanSource(workerPath, "// module cydo.decoy;\nimport cydo.base.real;"), /module/i);
});

test("resolves renamed, multi-module, selective and attributed imports", () => {
  const { imports } = fixture("cydo.base.worker", `public static import cydo.first;
private import local = cydo.second, std.stdio, cydo.third : read, aliasName = write;
void work() { import cydo.local; }
package(cydo) import cydo.shared;`);
  assert.deepEqual(imports, [
    { target: "cydo.first", line: 2, kind: "prod" },
    { target: "cydo.second", line: 3, kind: "prod" },
    { target: "cydo.third", line: 3, kind: "prod" },
    { target: "cydo.local", line: 4, kind: "prod" },
    { target: "cydo.shared", line: 5, kind: "prod" },
  ]);
});

test("ignores string imports", () => {
  const { imports } = fixture("cydo.base.worker", 'enum fixture = import("cydo.decoy");\nimport cydo.real;');
  assert.deepEqual(imports, [{ target: "cydo.real", line: 3, kind: "prod" }]);
});

for (const [description, body, kinds] of [
  ["unittest block", "unittest { import cydo.test; }\nimport cydo.prod;", ["test", "prod"]],
  ["version unittest block", "version (unittest) { import cydo.test; } else { import cydo.prod; }", ["test", "prod"]],
  ["single version unittest declaration", "version(unittest) import cydo.test; else import cydo.prod;", ["test", "prod"]],
  ["module-scope version unittest attribute", "import cydo.prod;\nversion (unittest):\nvoid work() { import cydo.test; }", ["prod", "test"]],
  ["other versions", "version (Posix) { import cydo.prod; }", ["prod"]],
]) {
  test(`classifies imports for ${description}`, () => {
    const { imports } = fixture("cydo.base.worker", body);
    assert.deepEqual(
      imports.map(({ target, kind }) => [target, kind]),
      kinds.map((kind) => [`cydo.${kind}`, kind]),
    );
  });
}

const layers = `layer server
  app: cydo.server*
layer base
  worker: cydo.base*`;
const edge = "cydo.base.worker -> cydo.server.app";

function checkUpwardImport(body, allowlist = "") {
  return checkLayering([
    fixture("cydo.base.worker", body),
    fixture("cydo.server.app"),
  ], layers, allowlist);
}

const jsonModule = "cydo.foundation.json";
const restrictedLayers = `layer base
  worker: cydo.base*
layer json
  json: ${jsonModule}
restrict ae.utils.json ae.utils.serialization*: ${jsonModule}`;
const jsonWrapper = fixture(jsonModule, "import ae.utils.json, ae.utils.serialization;");

function checkRestrictedImports(body) {
  return checkLayering([fixture("cydo.base.worker", body), jsonWrapper], restrictedLayers, "");
}

for (const [description, body, line, targets] of [
  ["selective", "import ae.utils.json : jsonParse;", 2, ["ae.utils.json"]],
  ["renamed", "import j = ae.utils.json;", 2, ["ae.utils.json"]],
  ["static", "static import ae.utils.json;", 2, ["ae.utils.json"]],
  ["multi-module", "import std.stdio, ae.utils.json, ae.utils.serialization;", 2,
    ["ae.utils.json", "ae.utils.serialization"]],
  ["scoped", "void work() {\n  import ae.utils.json;\n}", 3, ["ae.utils.json"]],
  ["unittest", "unittest {\n  import ae.utils.json;\n}", 3, ["ae.utils.json"]],
  ["serialization submodule", "import ae.utils.serialization.store;", 2, ["ae.utils.serialization.store"]],
  ["json_slice submodule", "import ae.utils.serialization.json_slice;", 2, ["ae.utils.serialization.json_slice"]],
]) {
  test(`reports restricted ${description} imports at their source line`, () => {
    const result = checkRestrictedImports(body);
    assert.deepEqual(result.diagnostics, targets.map((target) =>
      `${workerPath}:${line}: layering: cydo.base.worker imports ${target}, which only ${jsonModule} may import`));
  });
}

test("allows restricted imports from the JSON wrapper", () => {
  assert.deepEqual(checkLayering([fixture("cydo.base.worker"), jsonWrapper], restrictedLayers, "").diagnostics, []);
});

test("ignores unrelated ae imports", () => {
  assert.deepEqual(checkRestrictedImports("import ae.utils.jsonrpc, ae.net.jsonrpc.codec;").diagnostics, []);
});

test("applies restrict rules to imports between cydo modules", () => {
  const rules = `layer base
  worker: cydo.base*
restrict cydo.base.spawn: cydo.base.allowed`;
  const modules = ["spawn", "allowed", "worker"].map((name) =>
    fixture(`cydo.base.${name}`, name === "spawn" ? "" : "import cydo.base.spawn : run;"));
  assert.deepEqual(checkLayering(modules, rules, "").diagnostics, [
    `${workerPath}:2: layering: cydo.base.worker imports cydo.base.spawn, which only cydo.base.allowed may import`,
  ]);
});

test("reports an unmatched restrict pattern at its config line", () => {
  const result = checkLayering([
    fixture("cydo.base.worker"),
    fixture(jsonModule, "import ae.utils.json;"),
  ], restrictedLayers, "");
  assert.deepEqual(result.diagnostics, [
    "scripts/layering/layers.txt:5: layering: unmatched restrict pattern ae.utils.serialization*",
  ]);
});

for (const body of [
  'mixin(q{ import ae.utils.json : jsonParse; });',
  'mixin("import ae.utils.json" ~ ";");',
  'mixin("import ae.utils.json : " ~ "jsonParse;");',
  'mixin(format!"import ae.utils.json : %s;"(symbol));',
  'mixin("import j = ae.utils.json" ~ suffix);',
  'mixin("import std.algorithm, ae.utils.json : " ~ symbol);',
  'mixin("import ae.utils.json, " ~ nextImport);',
  'mixin("import ae.utils.serialization." ~ submodule);',
]) {
  test("reports a restricted import in " + body, () => {
    const target = body.includes("serialization") ? "ae.utils.serialization" : "ae.utils.json";
    const result = checkRestrictedImports("\n" + body);
    assert.deepEqual(result.diagnostics, [
      `${workerPath}:3: layering: literal contains a restricted import of ${target}`,
    ]);
  });
}

test("checks restricted imports in tools with an implicit module name", () => {
  const path = "tools/reference-parity/app.d";
  const worker = fixture("cydo.base.worker");
  const tool = scanSource(path, "import cydo.foundation.json : jsonParse;\n");
  assert.deepEqual(checkLayering([worker, jsonWrapper, tool], restrictedLayers, "").diagnostics, []);

  const importingTool = scanSource(path, [
    "import ae.utils.json : jsonParse;",
    'mixin("import ae.utils.serialization.store" ~ ";");',
  ].join("\n"));
  assert.deepEqual(checkLayering([worker, jsonWrapper, importingTool], restrictedLayers, "").diagnostics, [
    `${path}:1: layering: app imports ae.utils.json, which only ${jsonModule} may import`,
    `${path}:2: layering: literal contains a restricted import of ae.utils.serialization.store`,
  ]);
});

test("places modules using the longest matching pattern", () => {
  const result = checkLayering([
    fixture("cydo.base.worker", "import cydo.base.peer;"),
    fixture("cydo.base.peer"),
  ], `layer upper
  broad: cydo.base*
layer lower
  narrow: cydo.base.worker`, "");
  assert.equal(result.violations, "prod cydo.base.worker -> cydo.base.peer\n");
  assert.match(result.diagnostics.join("\n"), /lower\/narrow.*upper\/broad/);
});

test("rejects equally specific matches in different components", () => {
  assert.throws(() => checkLayering([fixture("cydo.base.worker")], `layer base
  first: cydo.base*
  second: cydo.base*`, ""), Error);
});

test("rejects an unplaced module", () => {
  assert.throws(() => checkLayering([
    fixture("cydo.base.worker"),
    fixture("cydo.server.app"),
  ], "layer base\n  worker: cydo.base*", ""), /cydo\.server\.app/);
});

test("rejects an unmatched pattern", () => {
  assert.throws(() => checkLayering([fixture("cydo.base.worker")], `layer base
  worker: cydo.base*
  unused: cydo.missing*`, ""), /cydo\.missing/);
});

test("rejects an unknown internal import target", () => {
  assert.throws(() => checkUpwardImport("import cydo.base.missing;"), /cydo\.base\.missing/);
});

test("reports a new violation with its source location, placements and fixes", () => {
  const result = checkUpwardImport("\nunittest { import cydo.server.app; }");
  assert.equal(result.violations, `test ${edge}\n`);
  assert.equal(result.newViolations, 1);
  const diagnostic = result.diagnostics.join("\n");
  assert.ok(diagnostic.startsWith(`${workerPath}:3: layering: `));
  assert.match(diagnostic, /cydo\.base\.worker \(base\/worker, unittest\).*cydo\.server\.app \(server\/app\)/);
  assert.match(diagnostic.replaceAll("\n", " "), /Fix:.*move the needed declaration down.*invert the dependency.*move this unittest/);
});

test("reports a stale entry by physical line number", () => {
  const result = checkUpwardImport("", `# Previous exceptions\n\nprod ${edge}\n`);
  assert.equal(result.staleEntries, 1);
  assert.match(result.diagnostics.join("\n"), /stale.*delete line 3\b/i);
});

test("requires a production exception to be downgraded when only test sites remain", () => {
  const result = checkUpwardImport("unittest { import cydo.server.app; }", `prod ${edge}\n`);
  assert.match(result.diagnostics.join("\n"), /downgrade to `?test\b/i);
});

test("a test exception covers test imports while leaving production imports exposed", () => {
  const body = "unittest { import cydo.server.app; }";
  const allowlist = `test ${edge}\n`;
  const covered = checkUpwardImport(body, allowlist);
  assert.deepEqual(covered.diagnostics, []);
  const uncovered = checkUpwardImport(`${body}\nimport cydo.server.app;`, allowlist);
  assert.equal(uncovered.violations, `prod ${edge}\n`);
  assert.equal(uncovered.newViolations, 1);
  assert.match(uncovered.diagnostics.join("\n"), /worker\.d:3: layering:/);
  assert.doesNotMatch(uncovered.diagnostics.join("\n"), /worker\.d:2: layering:/);
});

test("rejects imports between sibling components in the same layer", () => {
  const result = checkLayering([
    fixture("cydo.base.worker", "import cydo.base.peer;"),
    fixture("cydo.base.peer"),
  ], `layer base
  worker: cydo.base.worker
  peer: cydo.base.peer`, "");
  assert.equal(result.violations, "prod cydo.base.worker -> cydo.base.peer\n");
  assert.equal(result.newViolations, 1);
});

test("allows cycles within a component", () => {
  const result = checkLayering([
    fixture("cydo.base.worker", "import cydo.base.peer;"),
    fixture("cydo.base.peer", "import cydo.base.worker;"),
  ], "layer base\n  base: cydo.base*", "");
  assert.equal(result.violations, "");
  assert.deepEqual(result.diagnostics, []);
});

for (const [label, ending] of [
  ["CR", "\r"],
  ["CRLF", "\r\n"],
  ["LF", "\n"],
  ["line separator", "\u2028"],
  ["paragraph separator", "\u2029"],
]) {
  test("terminates comments and counts lines with " + label, () => {
    const source = ["module cydo.base.worker;", "// comment", "import cydo.high;"].join(ending);
    assert.deepEqual(scanSource(workerPath, source).imports, [
      { target: "cydo.high", line: 3, kind: "prod" },
    ]);
  });

  test("masks a Unicode heredoc with " + label, () => {
    const source = [
      "module cydo.Étage;",
      'enum text = q"ÉOF',
      'only at the start of a line: ÉOF"',
      "import std.decoy;",
      'ÉOF";',
      "import cydo.É;",
    ].join(ending);
    const module = scanSource(workerPath, source);
    assert.equal(module.name, "cydo.Étage");
    assert.deepEqual(module.imports, [{ target: "cydo.É", line: 6, kind: "prod" }]);
  });
}

test("places and allowlists modules with Unicode identifier letters", () => {
  const edge = "prod cydo.Étage -> cydo.É";
  const result = checkLayering([
    fixture("cydo.Étage", "import cydo.É;"),
    fixture("cydo.É"),
  ], "layer upper\n  high: cydo.É\nlayer lower\n  low: cydo.Étage", edge);
  assert.equal(result.violations, edge + "\n");
  assert.deepEqual(result.diagnostics, []);
});

for (const [description, declaration, testSites] of [
  ["contracts", "void f() in {} out(result) {} do { import cydo.high; }", 1],
  ["attribute expression", "@({ return 1; }()) void g() { import cydo.high; }", 1],
  ["initializer expressions", "enum xs = [() { import cydo.high; return 1; }(), () { import cydo.high; return 2; }()];", 2],
  ["top-level initializer body", "enum f = () { import cydo.high; return 1; };", 1],
]) {
  test("classifies the whole single unittest declaration with " + description, () => {
    const { imports } = fixture("cydo.base.worker",
      "version (unittest) " + declaration + "\nvoid after() { import cydo.high; }");
    assert.deepEqual(imports.map(({ kind }) => kind), [...Array(testSites).fill("test"), "prod"]);
  });
}

test("masks a heredoc whose delimiter is a single Unicode letter", () => {
  const { imports } = fixture("cydo.base.worker",
    'enum text = q"É\nimport std.decoy; É"\nÉ";\nimport cydo.high;');
  assert.deepEqual(imports, [{ target: "cydo.high", line: 5, kind: "prod" }]);
});

test("ignores shebangs and line directives between declaration tokens", () => {
  const { name, imports } = scanSource(workerPath, [
    "#!/usr/bin/env rdmd # module cydo.decoy;",
    "module # /* comment */ line 42",
    "cydo.base.#line __LINE__",
    "worker;",
    "import",
    '#line 60 "elsewhere.d"',
    "cydo.high;",
  ].join("\n"));
  assert.equal(name, "cydo.base.worker");
  assert.deepEqual(imports, [{ target: "cydo.high", line: 5, kind: "prod" }]);
});

for (const literal of [
  'q{ import  cydo.high; }',
  'q{ import\ncydo.high; }',
  'q{ import /+ outer /+ inner +/ +/ cydo /* next */ .high; }',
  'q{ import // comment\ncydo.high; }',
  'q"END\nimport/**/cydo.high;\nEND"',
  'q"(import /+ comment +/ cydo.high;)"',
  'q"😀import/**/cydo.high;😀"',
  'r"import /* comment */ cydo.high;"',
  'r"import #line 42\ncydo.high;"',
  "\x60import\tcydo.high;\x60",
  '"import\\tcydo.high;"',
  'x"696d706f7274096379646f2e686967683b"',
]) {
  test("rejects import tokens in " + JSON.stringify(literal), () => {
    assert.throws(() => fixture("cydo.base.worker", "mixin(" + literal + ");"), /layering: literal/);
  });
}

test("does not mistake identifier prefixes or commented-out imports for import tokens", () => {
  const { imports } = fixture("cydo.base.worker",
    'enum text = q{ reimport cydo.high; import cydoOther.high; /+ import cydo.high; +/ };');
  assert.deepEqual(imports, []);
});

for (const declaration of [
  "void f() in {} body { import cydo.high; }",
  "void f() out {} body { import cydo.high; }",
  "int f() out(result) {} body { import cydo.high; return 1; }",
  "int f() in (true) out(result; result > 0) do { import cydo.high; return 1; }",
  "@safe { import cydo.high; }",
  "private { import cydo.high; }",
]) {
  test("ends the unittest context after " + declaration, () => {
    const { imports } = fixture("cydo.base.worker",
      "version(unittest) " + declaration + "\nimport cydo.high;");
    assert.deepEqual(imports.map(({ kind }) => kind), ["test", "prod"]);
  });
}

test("extends a conditional colon attribute to the end of its scope", () => {
  const { imports } = fixture("cydo.base.worker", [
    "struct Example {",
    "version(unittest) @safe private:",
    "import cydo.high;",
    "import cydo.other;",
    "}",
    "import cydo.high;",
  ].join("\n"));
  assert.deepEqual(imports.map(({ kind }) => kind), ["test", "test", "prod"]);
});

test("supports Unicode digits, combining marks and supplementary letters in identifiers", () => {
  const edge = "prod cydo.É١ -> cydo.𐐀e\u0301";
  const importer = fixture("cydo.É١", [
    'enum text = q"É١',
    'content with an embedded É١"',
    'É١";',
    'enum other = q"😀a😀";',
    "import cydo.𐐀e\u0301;",
  ].join("\n"));
  assert.deepEqual(importer.imports, [{ target: "cydo.𐐀e\u0301", line: 6, kind: "prod" }]);
  const result = checkLayering([importer, fixture("cydo.𐐀e\u0301")],
    "layer upper\n  high: cydo.𐐀e\u0301\nlayer lower\n  low: cydo.É١", edge);
  assert.deepEqual(result.diagnostics, []);
  assert.equal(result.violations, edge + "\n");
});

for (const [description, body, kinds] of [
  ["R3 class base list",
    "version (unittest) class Helper : Object { void f() { import cydo.s1; } }\nimport cydo.s2;",
    ["test", "prod"]],
  ["R3 attributed class base list (task_runner.d:2808 shape)",
    "version (unittest) private final class Helper : Object {}\nimport cydo.s1;",
    ["prod"]],
  ["R3 enum base type",
    "version (unittest) enum Mode : int { off }\nimport cydo.s1;",
    ["prod"]],
  ["R3 anonymous enum base type",
    "version (unittest) enum : int { off }\nimport cydo.s1;",
    ["prod"]],
  ["interface base list",
    "interface J {}\nversion (unittest) interface I : J {}\nimport cydo.s1;",
    ["prod"]],
  ["ternary initializer",
    "version (unittest) enum x = true ? 1 : 2;\nimport cydo.s1;",
    ["prod"]],
  ["selective import",
    "version (unittest) import cydo.s1 : a;\nimport cydo.s2;",
    ["test", "prod"]],
  ["struct initializer",
    "struct S { int a; }\nversion (unittest) S s = { a: 1 };\nimport cydo.s1;",
    ["prod"]],
  ["statement label",
    "void f() { version (unittest) l: f(); import cydo.s1; }",
    ["prod"]],
  ["R3 nested static if, both elses",
    "version (unittest) static if (false) {} else { import cydo.s1; } else { import cydo.s2; }\nimport cydo.s3;",
    ["test", "prod", "prod"]],
  ["nested version, both elses",
    "version (unittest) version (linux) { import cydo.s1; } else { import cydo.s2; } else { import cydo.s3; }\nimport cydo.s4;",
    ["test", "test", "prod", "prod"]],
  ["else version unittest",
    "version (none) {} else version (unittest) import cydo.s1;\nimport cydo.s2;",
    ["test", "prod"]],
  ["statement if, both elses",
    "void f() { bool a; version (unittest) if (a) {} else { import cydo.s1; } else { import cydo.s2; } import cydo.s3; }",
    ["test", "prod", "prod"]],
  ["R2 legacy body",
    "version (unittest) void f() in {} body { import cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["R2 attribute colon across lines",
    "version(unittest)\n@safe:\nimport cydo.s1;\nimport cydo.s2;",
    ["test", "test"]],
  ["UDA and parameterized attributes colon",
    "struct U {}\nstruct S { version (unittest) @U @(1) extern(C) align(4) private:\nimport cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["else colon",
    "version (unittest) {} else:\nimport cydo.s1;",
    ["prod"]],
  ["version unittest colon in aggregate",
    "struct S { version (unittest):\nimport cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["block contract without body",
    "interface I { version (unittest) void f() in {}\nvoid g(); }\nimport cydo.s1;",
    ["prod"]],
  ["expression contract then body",
    "version (unittest) int f(int x) in (x > 0) { import cydo.s1; return x; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["out block contract then do",
    "version (unittest) int f() out (r) { import cydo.s1; } do { import cydo.s2; return 1; }\nimport cydo.s3;",
    ["test", "test", "prod"]],
  ["out expression contract then body",
    "version (unittest) int f() out (r; r > 0) { import cydo.s1; return 1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["R1 in/do contracts",
    "version (unittest) void f() in {} out {} do { import cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["R1 UDA lambda",
    "version (unittest) @({ return 1; }()) void g() { import cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["R1 lambdas in initializer",
    "version (unittest) enum xs = [() { import cydo.s1; return 1; }(), () { import cydo.s2; return 2; }()];\nimport cydo.s3;",
    ["test", "test", "prod"]],
  ["multiple declarators",
    "version (unittest) auto f = () { import cydo.s1; }, g = () { import cydo.s2; };\nimport cydo.s3;",
    ["test", "test", "prod"]],
  ["template constraint",
    "version (unittest) struct S(T) if (is(T == int)) { void m() { import cydo.s1; } }\nimport cydo.s2;",
    ["test", "prod"]],
  ["statement single import",
    "void f() { version (unittest) import cydo.s1; import cydo.s2; }",
    ["test", "prod"]],
  ["statement block and else",
    "void f() { version (unittest) { import cydo.s1; } else { import cydo.s2; } import cydo.s3; }",
    ["test", "prod", "prod"]],
  ["statement while then do-while",
    "void f() { bool a; version (unittest) while (a) {} do { import cydo.s1; } while (a); }",
    ["prod"]],
  ["function then else",
    "version (unittest) void f() {} else { import cydo.s1; }",
    ["prod"]],
  ["static if colon",
    "version (unittest) static if (true):\nimport cydo.s1;",
    ["test"]],
  ["debug condition with else",
    "version (unittest) debug import cydo.s1; else import cydo.s2; else import cydo.s3;\nimport cydo.s4;",
    ["test", "test", "prod", "prod"]],
  ["static import",
    "version (unittest) static import cydo.s1;\nimport cydo.s2;",
    ["test", "prod"]],
  ["mixin template",
    "version (unittest) mixin template M() { void m() { import cydo.s1; } }\nimport cydo.s2;",
    ["test", "prod"]],
  ["statement if then do-while",
    "void f() { bool a; version (unittest) if (a) {} do { import cydo.s1; } while (a); }",
    ["prod"]],
  ["case statement",
    "void f(int x) { switch (x) { version (unittest) case 1: import cydo.s1; break; default: import cydo.s2; break; } }",
    ["test", "prod"]],
  ["shortened function body lambda",
    "version (unittest) auto f() => () { import cydo.s1; return 1; }();\nimport cydo.s2;",
    ["test", "prod"]],
  ["variable then import",
    "version (unittest) int x = 1;\nimport cydo.s1;",
    ["prod"]],
  ["unittest with attributes",
    "@safe unittest { import cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
  ["const type constructor",
    "version (unittest) const(int) x = 1;\nimport cydo.s1;",
    ["prod"]],
  ["static foreach",
    "version (unittest) static foreach (i; 0 .. 1) { void m() { import cydo.s1; } }\nimport cydo.s2;",
    ["test", "prod"]],
  ["try catch",
    "void f() { version (unittest) try {} catch (Exception e) { import cydo.s1; } import cydo.s2; }",
    ["test", "prod"]],
  ["anonymous class in initializer",
    "void f() { version (unittest) auto o = new class Object { void m() { import cydo.s1; } }; import cydo.s2; }",
    ["test", "prod"]],
  ["deprecated attribute block",
    "version (unittest) deprecated(\"x\") { void m() { import cydo.s1; } }\nimport cydo.s2;",
    ["test", "prod"]],
  ["extern block colon in prod",
    "extern (C):\nversion (unittest) void m() { import cydo.s1; }\nimport cydo.s2;",
    ["test", "prod"]],
]) {
  test("classifies import sites by grammar extent for " + description, () => {
    assert.deepEqual(fixture("cydo.base.worker", body).imports.map(({ kind }) => kind), kinds);
  });
}

for (const declaration of ["class Helper : Object {}", "enum Mode : int { off }"]) {
  test("reports a production violation after " + declaration, () => {
    const result = checkUpwardImport(
      "version (unittest) " + declaration + "\nimport cydo.server.app;",
      "test " + edge + "\n",
    );
    assert.equal(result.violations, "prod " + edge + "\n");
    assert.equal(result.newViolations, 1);
    assert.match(result.diagnostics.join("\n"), /production/);
  });
}

test("reports unbalanced declaration delimiters", () => {
  for (const body of ["}", "void f() {", "enum x = (1;", "enum x = (1];"]) {
    assert.throws(() => fixture("cydo.base.worker", body), /layering/);
  }
});

for (const literal of [
  'q"(enum url = "https://x"; import cydo.server.app;)"',
  'q"(enum marker = "/*"; import cydo.server.app;)"',
  "q{ import a = cydo.server.app; }",
  "q{ import std.algorithm, cydo.server.app; }",
  'q"(static import std.algorithm, aliasName = cydo.server.app : run;)"',
  "q{ import cydo; }",
]) {
  test("finds internal import declarations in " + literal, () => {
    assert.throws(() => fixture("cydo.base.worker", "mixin(" + literal + ");"),
      /layering: literal contains an internal import/);
  });
}

test("permits prose and JSON-like literal payloads", () => {
  const { imports } = fixture("cydo.base.worker", [
    'enum prose = "This isn\'t D, but mentions import cydo.high;";',
    'enum json = q"({"text":"import json", "path":"/.cydo/"})";',
    "import cydo.high;",
  ].join("\n"));
  assert.deepEqual(imports, [{ target: "cydo.high", line: 4, kind: "prod" }]);
});

test("rejects an unterminated literal inside a token string", () => {
  assert.throws(() => fixture("cydo.base.worker", 'enum broken = q{ "unterminated };'),
    /unterminated comment or literal/);
});

for (const [description, body] of [
  ["static foreach unittest", "static foreach (x; [false, true]) unittest { import cydo.high; }"],
  ["static foreach reverse conditional", "static foreach_reverse (x; [false, true]) version(unittest) import cydo.high;"],
  ["statement static foreach conditional", "void f() { static foreach (x; [false, true]) version(unittest) import cydo.high; }"],
  ["scope guard", "void f() { scope(exit) version(unittest) import cydo.high; }"],
  ["with", "void f() { with (Object) version(unittest) import cydo.high; }"],
  ["synchronized", "void f(Object o) { synchronized (o) version(unittest) import cydo.high; }"],
  ["foreach", "void f() { foreach (x; [false, true]) version(unittest) import cydo.high; }"],
  ["while", "void f() { while (false) version(unittest) import cydo.high; }"],
]) {
  test("dispatches the governed item after " + description, () => {
    const { imports } = fixture("cydo.base.worker", body + "\nimport cydo.other;");
    assert.deepEqual(imports.map(({ kind }) => kind), ["test", "prod"]);
  });
}

test("scans imports inside module attributes as production", () => {
  const { imports } = scanSource(workerPath, [
    '@({ import cydo.high; return 1; }())',
    'deprecated(({ import cydo.other; return "old"; })())',
    "module cydo.base.worker;",
  ].join("\n"));
  assert.deepEqual(imports, [
    { target: "cydo.high", line: 1, kind: "prod" },
    { target: "cydo.other", line: 2, kind: "prod" },
  ]);
});

for (const [description, body] of [
  ["concatenated selective suffix", 'mixin("import cydo.high : " ~ symbol ~ ";");'],
  ["formatted selective suffix", 'mixin(format!"import cydo.high : %s;"(symbol));'],
  ["truncated alias target", 'mixin("import shortName = cydo.high" ~ suffix);'],
  ["truncated later target", 'mixin("import std.algorithm, cydo.high : " ~ symbol);'],
]) {
  test("finds literal imports with a " + description, () => {
    assert.throws(() => fixture("cydo.base.worker", body), /layering: literal/);
  });
}

for (const [description, body] of [
  ["case and default", [
    "void f(int x) { switch (x) {",
    "case 0: version (unittest) import cydo.high; import cydo.other; break;",
    "default: version (unittest) import cydo.high; import cydo.other; break;",
    "} }",
  ].join("\n")],
  ["case with a ternary", [
    "void f(int x) { switch (x) {",
    "case true ? 0 : 1: version (unittest) import cydo.high; import cydo.other; break;",
    "default: break;",
    "} }",
  ].join("\n")],
  ["case range", [
    "void f(int x) { switch (x) {",
    "case 0: .. case 2: version (unittest) import cydo.high; import cydo.other; break;",
    "default: break;",
    "} }",
  ].join("\n")],
  ["do with a conditional body", [
    "void f() {",
    "do version (unittest) { import cydo.high; } while (false);",
    "import cydo.other;",
    "}",
  ].join("\n")],
  ["do with a conditional condition", [
    "void f() {",
    "version (unittest) do {} while (() { import cydo.high; return false; }());",
    "import cydo.other;",
    "}",
  ].join("\n")],
]) {
  test("classifies imports after " + description, () => {
    const { imports } = fixture("cydo.base.worker", body);
    assert.ok(imports.some(({ target }) => target === "cydo.high"));
    assert.ok(imports.some(({ target }) => target === "cydo.other"));
    for (const { target, kind } of imports) {
      assert.equal(kind, target === "cydo.high" ? "test" : "prod");
    }
  });
}

const appRatchet = "max-lines 120\nmax-test-seams 5\n";

function appSource(body, lines = 120) {
  const sourceLines = ["module cydo.server.app;", ...body];
  return sourceLines.join("\n") + "\n".repeat(lines - sourceLines.length + 1);
}

test("reports a unittest block in app.d on its source line", () => {
  const source = appSource(["", "unittest {}"]);
  const diagnostics = checkAppRatchet(source, appRatchet);
  assert.match(diagnostics.join("\n"), /source\/cydo\/server\/app\.d:3: layering: unittest block in app\.d/);
});

for (const [description, fragment] of [
  ["comment", "// unittest {}"],
  ["string", 'enum example = "unittest {}";'],
]) {
  test("ignores a unittest block in an app.d " + description, () => {
    assert.deepEqual(checkAppRatchet(appSource([fragment]), appRatchet), []);
  });
}

function appWithSeams(count) {
  const seams = Array.from({ length: count }, (_, index) => `  version (unittest) void seam${index}() {}`);
  return appSource(["class App {", ...seams, "}"]);
}

test("accepts app.d with exactly the recorded test seam count", () => {
  assert.deepEqual(checkAppRatchet(appWithSeams(5), appRatchet), []);
});

test("reports app.d with one test seam above the recorded maximum", () => {
  const diagnostics = checkAppRatchet(appWithSeams(6), appRatchet);
  assert.match(diagnostics.join("\n"), /version \(unittest\)/);
});

for (const [description, lines] of [
  ["exactly the recorded line count", 120],
  ["100 lines below the recorded maximum", 20],
]) {
  test("accepts app.d with " + description, () => {
    assert.deepEqual(checkAppRatchet(appSource([], lines), appRatchet), []);
  });
}

test("reports app.d one line above the recorded maximum", () => {
  const diagnostics = checkAppRatchet(appSource([], 121), appRatchet);
  assert.match(diagnostics.join("\n"), /app\.d grew to 121 lines/);
});

test("requires lowering the recorded maximum when app.d shrinks by 101 lines", () => {
  const diagnostics = checkAppRatchet(appSource([], 19), appRatchet);
  assert.match(diagnostics.join("\n"), /lower the recorded maximum/);
});

test("rejects a malformed app.d ratchet file", () => {
  assert.throws(
    () => checkAppRatchet(appSource([]), "max-lines 120\nmax-test-seams five\n"),
    { name: "Error", message: /invalid ratchet/ },
  );
});

const selectiveLayers = restrictedLayers +
  "\nrestrict-selective ae.utils.jsonrpc ae.net.jsonrpc* ae.net.http.responseex: " + jsonModule +
  "\nrestrict-symbols ae.utils.jsonrpc ae.net.jsonrpc: parseRequest parseRequests parseResponse parseResponses";
const selectiveImports = ["ae.utils.jsonrpc", "ae.net.jsonrpc", "ae.net.jsonrpc.codec", "ae.net.http.responseex"];
const selectiveFixtures = selectiveImports.map((target) => "import " + target + " : Symbol;").join("\n");

function checkSelectiveImports(body) {
  return checkLayering([
    fixture("cydo.base.worker", selectiveFixtures + "\n" + body),
    jsonWrapper,
  ], selectiveLayers, "").diagnostics;
}

test("permits selective RPC imports and renaming individual symbols", () => {
  const body = selectiveImports.map((target) => "import " + target + " : Alias = Symbol, Other;").join("\n");
  assert.deepEqual(checkSelectiveImports(body), []);
});

for (const [description, body, line] of [
  ["whole-module", "import ae.utils.jsonrpc;", 6],
  ["static", "static import ae.net.jsonrpc;", 6],
  ["renamed module", "import rpc = ae.net.jsonrpc.binding;", 6],
  ["renamed selective", "import rpc = ae.net.jsonrpc.http : Symbol;", 6],
  ["multi-module", "import std.stdio, ae.net.http.responseex, std.range : empty;", 6],
  ["scoped", "void work() {\n  import ae.net.jsonrpc.codec;\n}", 7],
  ["unittest", "unittest {\n  import ae.net.jsonrpc.ndjson;\n}", 7],
]) {
  test("requires selective RPC imports for " + description, () => {
    const target = body.match(/ae\.[\w.]+/)[0];
    assert.deepEqual(checkSelectiveImports(body), [
      workerPath + ":" + line + ": layering: cydo.base.worker imports " + target +
        ", which requires an unrenamed selective import outside " + jsonModule,
    ]);
  });
}

test("allows a selective RPC import in a literal and rejects a module binding", () => {
  assert.deepEqual(checkSelectiveImports('mixin("import ae.net.jsonrpc : Symbol;");'), []);
  assert.deepEqual(checkSelectiveImports('mixin("import rpc = ae.net.jsonrpc;");'), [
    workerPath + ":6: layering: literal contains a restricted import of ae.net.jsonrpc",
  ]);
});

for (const target of ["ae.utils.jsonrpc", "ae.net.jsonrpc"]) {
  for (const symbol of ["parseRequest", "parseRequests", "parseResponse", "parseResponses"]) {
    test("rejects " + symbol + " from " + target, () => {
      assert.deepEqual(checkSelectiveImports("import " + target + " : " + symbol + ";"), [
        workerPath + ":6: layering: cydo.base.worker imports restricted symbol " + symbol + " from " + target,
      ]);
    });
  }
}

test("reports the imported symbol in a renamed RPC selective binding", () => {
  assert.deepEqual(checkSelectiveImports(
    "unittest {\n  import ae.utils.jsonrpc : Req = JsonRpcRequest, P = parseRequest;\n}",
  ), [
    workerPath + ":7: layering: cydo.base.worker imports restricted symbol parseRequest from ae.utils.jsonrpc",
  ]);
});

test("rejects a borrowing helper imported in a mixin literal", () => {
  assert.deepEqual(checkSelectiveImports('mixin("import ae.net.jsonrpc : P = parseResponse;");'), [
    workerPath + ":6: layering: cydo.base.worker imports restricted symbol parseResponse from ae.net.jsonrpc",
  ]);
});

test("allows safe RPC symbols and only checks their original names", () => {
  assert.deepEqual(checkSelectiveImports(
    "import ae.utils.jsonrpc : parseRequest = JsonRpcRequest, formatBatch;\n" +
    "import ae.net.jsonrpc : Response = JsonRpcResponse;",
  ), []);
});

test("rejects a forbidden identifier in code and ignores it in comments and strings", () => {
  const check = (body) => checkLayering([fixture("cydo.base.worker", body)],
    "layer base\n  worker: cydo.base*\nforbid-identifier serveJson", "").diagnostics;
  assert.deepEqual(check('// serveJson\nenum a = "serveJson";\nint serveJsonLater;'), []);
  assert.deepEqual(check("void work() {\n  response.serveJson(1);\n}"), [
    workerPath + ":3: layering: cydo.base.worker uses forbidden identifier serveJson",
  ]);
});
