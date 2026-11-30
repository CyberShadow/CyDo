#!/usr/bin/env node
"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const checker = path.resolve(
  process.argv[2] ?? path.join(__dirname, "e2e-browser-fidelity.cjs"),
);
const tsDir = path.resolve(process.argv[3] ?? "web/node_modules/typescript");
const repo = fs.mkdtempSync(path.join(os.tmpdir(), "e2e-fidelity-"));
function write(name, text) {
  fs.mkdirSync(path.dirname(path.join(repo, name)), { recursive: true });
  fs.writeFileSync(path.join(repo, name), text);
}
function run(command, args, env = process.env) {
  const result = spawnSync(command, args, { cwd: repo, encoding: "utf8", env });
  if (result.error) throw result.error;
  return result;
}
function git(...args) {
  const result = run("git", args);
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trim();
}
function runChecker(baseline = "HEAD", revision) {
  const env = { ...process.env, NIX_REMOTE: `local?root=${repo}/nix-store` };
  if (revision) env.CYDO_FIDELITY_REV = revision;
  else delete env.CYDO_FIDELITY_REV;
  return run(
    process.execPath,
    [checker, ".", baseline, "amendments.json", "session-lifecycle"],
    env,
  );
}
function check(label, pattern, baseline, revision) {
  const r = runChecker(baseline, revision);
  assert.equal(r.status, pattern ? 1 : 0, r.stdout + r.stderr);
  if (pattern) assert.match(r.stdout + r.stderr, pattern);
  console.log(`PASS ${label}`);
}

const firstAnswer = '  await assistantText(page, "first Answer");';
const askResult = '  await assistantText(page, "later Ask result");';
const first = `test("history survives page reload", async ({ page }) => {
  await assistantText(page, /unknown question id/i);
  await assistantText(page, \`raw  \${page}\`);
  await assistantText(page, 15_000);
  await assistantText(page, 'a');
${firstAnswer}
${askResult}
  for (; false; ) await assistantText(page, 0);
});
`;
const second = `test("session stop shows resume button", async ({ page }) => {
  await assistantText(page, /unknown question id/i);
  await assistantText(page, \`raw  \${page}\`);
  await assistantText(page, 15000);
  await assistantText(page, "a");
${firstAnswer}
${askResult}
  for (; false; ) await assistantText(page, 0);
  await assistantText(page, "second");
});
`;
const imports = `import { test, expect, assistantText, observeSelectionHistory } from "./fixtures";
const configured = test.extend({
  cydoConfig: async ({ agentType }, use) => {
    await use(\`default_agent: \${agentType}\`);
  },
});
`;
const helpers = `export { test, expect } from "@playwright/test";
export const observeSelectionHistory = () => [1, 2, 1];
export const otherObserver = () => [1, 1];
enum Reply { Delivered = 1 }
const reply = (page: unknown, matched: unknown) => {
  return Boolean(page && matched);
};
export function assistantText(page: unknown, matched: unknown) {
  return reply(page, matched) && Reply.Delivered;
}
export function lastAssistantText() {
  return true;
}
`;
const spec = "tests/ui/session-lifecycle.spec.ts";
const relay = "tests/codex-steer-relay.mjs";
const relayBody = "if (frame.method === 'resume') forward(frame);\n";
const toolFields = "web/src/toolResultFields.ts";
const parser = "export function parseCydoTaskResultPayload() { return [1]; }\n";
let helperHashes = {};
const fixture = "tests/harness-ui/fixtures.ts";
const reexport = "tests/ui/fixtures.ts";
const title = "history survives page reload";
const taggedSpec = "tests/harness-ui/session-lifecycle.spec.ts";
const taggedTitle = "agent-tag control";
const tagged = first
  .replace(title, taggedTitle)
  .replace("unknown question id", "tagged question id")
  .replace('", async', '", { tag: "@claude-only" }, async');
const codexTitle = "Codex subset control";
const codexTagged = second
  .replace("session stop shows resume button", codexTitle)
  .replace('", async', '", { tag: "@codex-only" }, async');
function writeInventory(titles, includeTagged = false, moved = false) {
  write(
    "e2e-browser-inventory.json",
    JSON.stringify({
      helperHashes,
      amendmentHelpers: {
        observers: {
          [fixture + ":observeSelectionHistory"]:
            "b4cf9cdbdee6770a1a721eb0988e63a1e8fa4b69b2101c8e729df6c24dafbcb5",
        },
      },
      specInputs: { [spec]: [relay] },
      stems: {
        "session-lifecycle": {
          ui: {
            ...(moved ? { moved: [{ title, tags: [] }] } : { context: [0, 1] }),
            registrations: titles.map((title) => ({ title, tags: [] })),
          },
          ...(includeTagged
            ? {
                "harness-ui": {
                  context: [0, 1],
                  registrations: [
                    { title: taggedTitle, tags: ["@claude-only"] },
                  ],
                },
              }
            : {}),
        },
      },
    }),
  );
}
function amendment(
  code,
  body = first.replace("  for (;", `  ${code}\n  for (;`),
) {
  write(spec, imports + body);
  const entry = {
    stem: "session-lifecycle",
    title,
    reason: "Reviewed positive control",
    sha256: "",
  };
  write("amendments.json", JSON.stringify([entry]));
  const result = runChecker();
  const match = result.stdout.match(/amendment syntax hash ([a-f0-9]{64})/);
  assert.ok(match, result.stdout + result.stderr);
  entry.sha256 = match[1];
  write("amendments.json", JSON.stringify([entry]));
  return entry;
}

try {
  git("init", "-q");
  write(
    "tests/e2e/session-lifecycle.spec.ts",
    imports + first + second + tagged + codexTagged,
  );
  write("tests/e2e/fixtures.ts", helpers);
  write(relay, relayBody);
  git("add", "tests/e2e", relay);
  const relayEntry =
    '  "ui/session-lifecycle.spec.ts" = [ "codex-steer-relay.mjs" ];';
  const fixtureFlake = (outputs) => `{ outputs = { self }: ${outputs}; }\n`;
  const exported = (value) =>
    `{ legacyPackages.x86_64-linux.e2eSpecInputs = ${value}; }`;
  const flake = (entries) => fixtureFlake(exported(`{\n${entries}\n}`));
  write("flake.nix", flake(relayEntry));
  git("add", "flake.nix");
  git(
    "-c",
    "user.name=Checker",
    "-c",
    "user.email=checker@example.test",
    "commit",
    "-qm",
    "Master fixtures",
  );
  write("amendments.json", "[]");
  write("tests/default-agent.json", '"claude"\n');
  writeInventory([title]);
  fs.mkdirSync(path.join(repo, "web/node_modules"), { recursive: true });
  fs.symlinkSync(tsDir, path.join(repo, "web/node_modules/typescript"), "dir");
  write(fixture, helpers);
  write(reexport, 'export * from "../harness-ui/fixtures";\n');

  write(spec, imports + first);
  check("baseline through the UI re-export");
  write("flake.nix", flake(`# ${relayEntry}\n/* ${relayEntry} */`));
  check(
    "commented-out spec input is missing",
    /FAIL INPUT .*missing .*codex-steer-relay/,
  );
  const replacement = relayEntry.replace(
    "codex-steer-relay.mjs",
    "wrong-relay.mjs",
  );
  write(
    "flake.nix",
    flake(`/* ${relayEntry} */\n# ${relayEntry}\n${replacement}`),
  );
  check(
    "active replacement wins over commented old entries",
    /FAIL INPUT .*unreviewed input .*wrong-relay/,
  );
  write("flake.nix", `/*\n${flake(relayEntry)}*/\n${flake(replacement)}`);
  check(
    "active table wins over a block-commented table",
    /FAIL INPUT .*unreviewed input .*wrong-relay/,
  );
  write(
    "flake.nix",
    fixtureFlake(`let extraSpecInputs = { ${relayEntry} }; in
    (let extraSpecInputs = { ${replacement} }; in ${exported("extraSpecInputs")})`),
  );
  check(
    "inner evaluated table wins over outer shadow",
    /FAIL INPUT .*unreviewed input .*wrong-relay/,
  );
  write("spec-inputs.nix", `{ extraSpecInputs = { ${replacement} }; }\n`);
  git("add", "spec-inputs.nix");
  write(
    "flake.nix",
    fixtureFlake(
      `let inherit (import ./spec-inputs.nix) extraSpecInputs; in ${exported("extraSpecInputs")}`,
    ),
  );
  check(
    "evaluated map follows inherited import",
    /FAIL INPUT .*unreviewed input .*wrong-relay/,
  );
  write("flake.nix", fixtureFlake("{}"));
  check(
    "missing evaluated input attribute fails",
    /Cannot evaluate spec inputs/,
  );
  write(
    "flake.nix",
    fixtureFlake(exported('(throw "input evaluation failed")')),
  );
  check("input evaluation error fails", /input evaluation failed/);
  write("flake.nix", flake(relayEntry));
  write(relay, relayBody.replace("===", "!=="));
  check("changed spec-local relay", /FAIL INPUT .*codex-steer-relay/);
  write(relay, relayBody);

  const wrapper = fixture + ":assistantText";
  const wrapped =
    'import { parseCydoTaskResultPayload } from "../../web/src/toolResultFields";\n' +
    helpers.replace(
      "return reply(page, matched) && Reply.Delivered;",
      "return parseCydoTaskResultPayload();",
    );
  write(fixture, wrapped);
  write(toolFields, parser);
  helperHashes[wrapper] = "";
  writeInventory([title]);
  const pinOutput = runChecker().stdout;
  for (const match of pinOutput.matchAll(
    /FAIL HELPER [^:]+: (\S+) differs from its approved hash \(actual ([a-f0-9]{64})\)/g,
  ))
    helperHashes[match[1]] = match[2];
  assert.deepEqual(Object.keys(helperHashes).sort(), [
    wrapper,
    toolFields + ":parseCydoTaskResultPayload",
  ]);
  writeInventory([title]);
  check("baseline with reviewed wrapper and transitive pin");
  write(toolFields, parser.replace("[1]", "[]"));
  check(
    "changed pinned implementation preserves wrapper",
    /FAIL HELPER .*parseCydoTaskResultPayload differs/,
  );
  write(fixture, helpers);
  helperHashes = {};
  writeInventory([title]);

  write(spec, imports + first.replace("unknown question", "unknown  question"));
  check("whitespace inside a regex", /FAIL EDITED/);
  write(spec, imports + first.replace("raw  ", "raw "));
  check("whitespace inside a template", /FAIL EDITED/);
  write(spec, imports + first.replace("for (; false; )", "for (;; false)"));
  check("for loop condition and update stay distinct", /FAIL EDITED/);
  write(spec, imports + first);
  write(fixture, helpers.replace("Delivered = 1", "Delivered = 2"));
  check(
    "changed enum member reached by the registration",
    /FAIL HELPER .*Reply differs/,
  );
  write(fixture, helpers.replace("return Boolean", "return\n  Boolean"));
  check("newline after return", /FAIL HELPER .*reply differs/);
  write(fixture, helpers.replace("Boolean(page && matched)", "true"));
  check("weakened transitive helper", /FAIL HELPER .*reply differs/);
  write(fixture, helpers);
  write(
    spec,
    imports.replace("assistantText,", "lastAssistantText as assistantText,") +
      first,
  );
  check("aliased spec import", /FAIL IMPORT/);
  write(spec, imports + first);
  write(
    reexport,
    'export { test, observeSelectionHistory, lastAssistantText as assistantText } from "../harness-ui/fixtures";\n',
  );
  check("aliased UI re-export", /FAIL HELPER .*assistantText differs/);
  write(reexport, 'export * from "../harness-ui/fixtures";\n');
  write(spec, imports + first.replace("15_000", "15000"));
  check("equal numeric spelling preserves fidelity");
  writeInventory([title, "session stop shows resume button"]);
  write(spec, imports + first + second);
  check(
    "equal numeric spelling counts as a subset",
    /SUBSET .*history survives page reload/,
  );
  write(spec, imports + first);
  write(taggedSpec, imports + codexTagged);
  writeInventory([title], true);
  const scopeInventory = fs.readFileSync(
    path.join(repo, "e2e-browser-inventory.json"),
    "utf8",
  );
  write(
    "e2e-browser-inventory.json",
    scopeInventory
      .replace(taggedTitle, codexTitle)
      .replace("@claude-only", "@codex-only"),
  );
  check("Claude UI registration is outside the Codex subset");
  write("tests/default-agent.json", '"codex"\n');
  check(
    "Codex UI registration is a subset of a Codex-only browser case",
    /SUBSET .*history survives page reload/,
  );
  const historicalDefault = git("rev-parse", "HEAD");
  for (const [agent, label] of [
    [null, "historical default"],
    ["codex", "Codex default"],
  ]) {
    if (agent === null)
      fs.unlinkSync(path.join(repo, "tests/default-agent.json"));
    else write("tests/default-agent.json", JSON.stringify(agent) + "\n");
    git("add", "tests");
    git(
      "-c",
      "user.name=Checker",
      "-c",
      "user.email=checker@example.test",
      "commit",
      "-qm",
      label,
    );
    if (agent === null) {
      const result = runChecker(historicalDefault, "HEAD");
      assert.equal(result.status, 0, result.stdout + result.stderr);
      assert.match(result.stdout, /Using historical Claude default/);
      console.log(
        "PASS pinned revision without a default uses historical Claude",
      );
    }
  }
  write("tests/default-agent.json", '"claude"\n');
  check(
    "pinned Codex registration keeps its scope with a Claude checkout",
    /SUBSET .*history survives page reload/,
    historicalDefault,
    "HEAD",
  );
  git("reset", "--mixed", historicalDefault);
  write(
    taggedSpec,
    imports +
      codexTagged.replace(
        'tag: "@codex-only"',
        'tag: "@codex-only", "tag": "@claude-only"',
      ),
  );
  check("duplicate tag properties fail", /Duplicate tag properties/);
  write("tests/default-agent.json", '"claude"\n');
  fs.unlinkSync(path.join(repo, taggedSpec));
  writeInventory([title]);
  write(spec, imports);
  check("deleted K registration", /FAIL INVENTORY .*missing/);
  writeInventory([], false, true);
  write(spec, imports + first);
  check(
    "restored moved-only spec",
    /FAIL INVENTORY .*unexpected ui spec after port/,
  );
  writeInventory([title]);
  write(spec, imports + first + second);
  check("extra registration", /FAIL INVENTORY .*unexpected/);
  write(
    spec,
    imports
      .replace("test,", "test as run,")
      .replace("= test.extend", "= run.extend") + first.replace(/^test/, "run"),
  );
  check("registration alias resolves and fails", /FAIL EDITED .*registration/);
  for (const [label, mutation] of [
    ["beforeEach skip", "test.beforeEach(() => test.skip(true));"],
    ["describe.configure retries", "test.describe.configure({ retries: 1 });"],
    ["test.use", 'test.use({ baseURL: "http://example.test" });'],
    ["describe wrapper", 'test.describe("wrapper", () => { ' + first + " });"],
    ["unresolved registration form", 'unresolved("test", async () => {});'],
    ["namespace import", 'import * as extra from "./fixtures";'],
    ["default import", 'import extra from "./fixtures";'],
  ]) {
    write(
      spec,
      imports + mutation + (label === "describe wrapper" ? "" : first),
    );
    check(label, /FAIL CONTEXT/);
  }
  write(
    spec,
    imports.replace("default_agent: ${agentType}", "default_agent: claude") +
      first,
  );
  check("hard-coded spec-local fixture change", /FAIL CONTEXT/);
  write(spec, imports + first);
  writeInventory([title], true);
  write(taggedSpec, imports + tagged);
  check("baseline tagged registration");
  write(
    taggedSpec,
    imports +
      tagged.replace(
        'tag: "@claude-only"',
        'annotation: { type: "@claude-only" }',
      ),
  );
  check("annotation is not a tag", /FAIL OPTIONS/);
  fs.unlinkSync(path.join(repo, taggedSpec));
  writeInventory([title]);

  amendment(
    "const trace = observeSelectionHistory();\n  expect(trace).toBeDefined();",
  );
  check("reviewed amendment with bound observer");
  const amendedSpec = fs.readFileSync(path.join(repo, spec), "utf8");
  write(spec, imports + first);
  check("deleted required amendment", /required amendment is missing/);
  write(spec, amendedSpec);
  write(
    reexport,
    'export { test, expect, assistantText, otherObserver as observeSelectionHistory } from "../harness-ui/fixtures";\n',
  );
  check(
    "swapped observer export changes fingerprint",
    /FAIL EDITED .*amendment syntax hash/,
  );
  write(reexport, 'export * from "../harness-ui/fixtures";\n');
  const observer = "  const trace = observeSelectionHistory();";
  const poll = "  await expect.poll(() => trace.length).toBe(3);";
  const positioned = first.replace(
    askResult,
    `${observer}\n${poll}\n${askResult}`,
  );
  amendment("", positioned);
  check("reviewed observer and poll positions");
  write(
    spec,
    imports +
      positioned.replace(`${poll}\n${askResult}`, `${askResult}\n${poll}`),
  );
  check(
    "completed-child poll moved after the later Ask result",
    /FAIL EDITED .*amendment syntax hash/,
  );
  write(
    spec,
    imports +
      positioned.replace(
        `${firstAnswer}\n${observer}`,
        `${observer}\n${firstAnswer}`,
      ),
  );
  check(
    "queued observer moved before the first Answer",
    /FAIL EDITED .*amendment syntax hash/,
  );
  amendment("observeSelectionHistory();\n  expect(true).toBe(true);");
  check("standalone pinned observer alongside an assertion");

  const missingReason = amendment("expect(true).toBe(true);");
  delete missingReason.reason;
  write("amendments.json", JSON.stringify([missingReason]));
  check("updated hash without a reason", /requires a non-empty reason/);
  for (const [label, code] of [
    ["return", "return;"],
    ["test.skip", "test.skip(true);"],
    ["locator.clear", 'await expect(page.locator("x").clear()).toBeDefined();'],
    ["mouse.wheel", "await expect(page.mouse.wheel(0, 1)).toBeDefined();"],
    ["unused declaration", "const unused = 1;"],
    [
      "poll callback default",
      "await expect.poll((value = page.reload()) => true).toBe(true);",
    ],
    [
      "map callback default",
      "expect([undefined].map((value = page.reload()) => true)).toEqual([true]);",
    ],
    [
      "destructuring callback default",
      "await expect.poll(({value = page.reload()}) => true).toBe(true);",
    ],
    [
      "object-literal count",
      "await expect(({ count() { return page.reload(); } }).count()).toBeDefined();",
    ],
    ["evaluate", "await expect(page.evaluate(() => true)).toBe(true);"],
    ["non-local assignment", "expect((page = null)).toBeNull();"],
  ]) {
    amendment(`expect(true).toBe(true);\n  ${code}`);
    check(
      `${label} with reviewed fingerprint is still rejected`,
      /not read-only/,
    );
  }
  write("amendments.json", "[]");
  write(spec, imports + first);
  writeInventory([title]);
  const legacy = git("rev-parse", "HEAD");
  git("rm", "-r", "tests/e2e");
  git("add", spec, fixture, reexport);
  git(
    "-c",
    "user.name=Checker",
    "-c",
    "user.email=checker@example.test",
    "commit",
    "-qm",
    "classified source",
  );
  check("resolves a source revision with tests already classified");
  write(spec, imports + first.replace(firstAnswer, askResult));
  check("checks classified source bodies for fidelity", /FAIL EDITED/);
  const newTitle = "post-pin master registration";
  const lateImport =
    'import { lastAssistantText as restartableBackend } from "./fixtures";\n';
  const setup = imports + first + lateImport;
  const reason = "// Claude-only: runs in the default-agent UI lane.";
  const added = `// A post-pin test keeps this leading comment.
${reason}
test("${newTitle}", () => {
    expect(restartableBackend()).toBe(true);
  });
`;
  write(spec, setup + added);
  git("add", spec);
  git(
    "-c",
    "user.name=Checker",
    "-c",
    "user.email=checker@example.test",
    "commit",
    "-qm",
    "Post-pin master addition",
  );
  writeInventory([title, newTitle]);
  const inventoryPath = path.join(repo, "e2e-browser-inventory.json");
  const inventory = JSON.parse(fs.readFileSync(inventoryPath, "utf8"));
  inventory.currentMaster = git("rev-parse", "HEAD");
  write("e2e-browser-inventory.json", JSON.stringify(inventory));
  check(
    "post-pin master registration and setup stay verbatim",
    undefined,
    legacy,
  );
  const setupStatement = imports.indexOf("const configured");
  write(
    spec,
    imports.slice(0, setupStatement) +
      first +
      imports.slice(setupStatement) +
      lateImport +
      added,
  );
  check(
    "moving setup across a registration fails",
    /setup or registration order differs from current master/,
    legacy,
  );
  write(spec, imports + first + added + lateImport);
  check(
    "moving an import below a registration fails",
    /setup or registration order differs from current master/,
    legacy,
  );
  write(spec, setup + added.replace("toBe(true)", "toBe(false)"));
  check(
    "edited post-pin master registration fails",
    /current master addition must stay verbatim/,
    legacy,
  );
  for (const [label, edited] of [
    ["removed capability reason", added.replace(reason + "\n", "")],
    ["edited leading comment", added.replace("leading comment", "comment")],
    [
      "renamed fixture in registration",
      added.replace("restartableBackend", "backend"),
    ],
  ]) {
    write(spec, setup + edited);
    check(label, /current master addition must stay verbatim/, legacy);
  }
  write(spec, setup.replace("restartableBackend", "backend") + added);
  check(
    "renamed fixture in setup",
    /setup or registration order differs from current master/,
    legacy,
  );
  write(spec, setup + "const extra = 0;\n" + added);
  check(
    "edited post-pin master setup fails",
    /setup or registration order differs from current master/,
    legacy,
  );
} finally {
  // The local Nix store makes copied flake directories read-only.
  const store = path.join(repo, "nix-store");
  if (fs.existsSync(store)) {
    const result = run("chmod", ["-R", "u+w", store]);
    assert.equal(result.status, 0, result.stderr);
  }
  fs.rmSync(repo, { recursive: true, force: true });
}
