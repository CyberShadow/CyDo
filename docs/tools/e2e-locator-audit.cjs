#!/usr/bin/env node
// Audit the locator transcriptions of browser registrations marked as moved.
// Use nix develop to supply the same CSS tokenizer as the locator adapter.
"use strict";

const { createHash } = require("node:crypto");
const { execFileSync } = require("node:child_process");
const { readdirSync } = require("node:fs");
const path = require("node:path");
const ts = require("../../web/node_modules/typescript");

const repo = path.resolve(__dirname, "../..");
const master = "52f0d388";
const defaultTestAgent = require("../../tests/default-agent.json");
const inventory = require("./e2e-browser-inventory.json");
const ledger = require("./e2e-locator-ledger.json");
const amendments = require("./e2e-browser-amendments.json");
const registrations = [];
const masterSites = new Map();
const tags = new Map();
const usedTags = new Set();
const usedLedger = new Set();
const transcriptTextReads = new Set();
const coveredTranscriptTextReads = new Set();
const runtimeWaivers = require("../../web/src/headless/rescopeLedger.json");
const waiverReferences = new Map(
  Object.keys(runtimeWaivers).map((id) => [id, []]),
);
const errors = [];
const agents = ["claude", "codex", "copilot", "pi", "opencode"];
const reads = new Set(["count", "isVisible", "textContent", "getAttribute"]);
const interactions = new Set(["click", "fill", "press", "pressSequentially"]);
const visibility = /:visible\b/;
let tokenizeCss;

const roots = [
  "tests/harness",
  "tests/backend",
  "tests/lib",
  "tests/harness-ui",
  "tests/ui",
].flatMap((dir) =>
  readdirSync(path.join(repo, dir))
    .filter((file) => file.endsWith(".ts"))
    .map((file) => `${dir}/${file}`),
);
const host = ts.createCompilerHost({});
host.getCurrentDirectory = () => repo;
const program = ts.createProgram(
  roots,
  {
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.Bundler,
    jsx: ts.JsxEmit.Preserve,
    noLib: true,
    types: [],
  },
  host,
);
const checker = program.getTypeChecker();

function parse(relativePath, rev) {
  if (!rev) return program.getSourceFile(relativePath);
  const text = execFileSync("git", ["show", `${rev}:${relativePath}`], {
    cwd: repo,
    encoding: "utf8",
  });
  return ts.createSourceFile(relativePath, text, ts.ScriptTarget.Latest, true);
}

function relative(file) {
  return path.relative(repo, path.resolve(repo, file.fileName));
}

function declaration(call) {
  return checker.getResolvedSignature(call)?.declaration;
}

function rootedInToolResult(node) {
  if (!node || !ts.isCallExpression(node)) return false;
  const target = declaration(node);
  if (
    target &&
    ts.isFunctionDeclaration(target) &&
    target.name?.text === "toolResult" &&
    relative(target.getSourceFile()) === "web/src/headless/renderedTools.ts"
  )
    return true;
  return (
    ts.isPropertyAccessExpression(node.expression) &&
    rootedInToolResult(node.expression.expression)
  );
}

function visits(node, visit) {
  visit(node);
  ts.forEachChild(node, (child) => visits(child, visit));
}

function name(node) {
  if (ts.isIdentifier(node)) return node.text;
  if (ts.isPropertyAccessExpression(node)) return node.name.text;
}

function line(node, file = node.getSourceFile()) {
  return file.getLineAndCharacterOfPosition(node.getStart(file)).line + 1;
}

function registration(file, title) {
  let result;
  visits(file, (node) => {
    if (!ts.isCallExpression(node)) return;
    const [label] = node.arguments;
    if (
      label &&
      ts.isStringLiteralLike(label) &&
      label.text === title &&
      ["test", "harnessTest"].includes(name(node.expression))
    )
      result = node;
  });
  return result;
}

function functions(file) {
  const helpers = new Map();
  for (const node of file?.statements ?? []) {
    if (ts.isFunctionDeclaration(node) && node.name && node.body)
      helpers.set(node.name.text, node.body);
  }
  return helpers;
}

function expectChain(node) {
  if (ts.isCallExpression(node))
    return (
      name(node.expression) === "expect" ||
      (ts.isPropertyAccessExpression(node.expression) &&
        node.expression.expression.getText() === "expect") ||
      expectChain(node.expression)
    );
  return ts.isPropertyAccessExpression(node) && expectChain(node.expression);
}

function enclosingStatement(node) {
  while (!ts.isStatement(node)) node = node.parent;
  return node;
}

function expectedSite(node) {
  if (!ts.isCallExpression(node)) return false;
  const method = name(node.expression);
  return (
    reads.has(method) ||
    interactions.has(method) ||
    method === "toPass" ||
    (method?.startsWith("to") && expectChain(node.expression)) ||
    (method === "waitFor" &&
      ts.isPropertyAccessExpression(node.expression) &&
      node.expression.expression.getText() !== "client")
  );
}

function key(node) {
  return `${path.basename(node.getSourceFile().fileName)}:${line(node)}`;
}

function addSites(body, helpers, found, expanded, classified = false) {
  visits(body, (node) => {
    if (!ts.isCallExpression(node)) return;
    const helper =
      ts.isIdentifier(node.expression) && helpers.get(node.expression.text);
    const helperName = helper && node.expression.text;
    const calledFixture =
      helper &&
      (/^(?:enterSession|sendMessage|killSession|endSession|taskPane)$/.test(
        helperName,
      ) ||
        /^(?:open\w*Task|waitForSidebarTask|extractLatestQuestionQid|expectVisibleToolCall|activeTid|sidebarTids)$/.test(
          helperName,
        ));
    if (
      expectedSite(node) ||
      (classified &&
        ["evaluateAll", "allTextContents"].includes(name(node.expression))) ||
      (calledFixture &&
        !/^(?:assistantText|lastAssistantText|activeStatusBand|responseTimeout)$/.test(
          helperName,
        ))
    ) {
      const site = key(node);
      const previous = found.get(site);
      // Keep the entire outer chain when its matcher, read or called helper
      // starts on the same line. The one tag then covers both operations.
      if (!previous || node.end > previous.end) found.set(site, node);
    }
    if (helper && !expanded.has(helper)) {
      expanded.add(helper);
      addSites(helper, helpers, found, expanded, classified);
    }
  });
}

function readTags(file) {
  const declarations = [];
  visits(file, (node) => {
    if (ts.isStatement(node) && !ts.isBlock(node)) declarations.push(node);
  });
  const pattern =
    /\/\/\s*(?:(strengthen|rescope):\s*(S[1-4]|V1)\s+)?master\s+((?:[\w-]+\.spec|fixtures)\.ts:\d+)\b[^\n]*/g;
  for (const match of file.text.matchAll(pattern)) {
    const [, kind, rule, site] = match;
    const commentLine =
      file.getLineAndCharacterOfPosition(match.index).line + 1;
    const preceding = declarations.filter(
      (node) =>
        node.end <= match.index &&
        file.getLineAndCharacterOfPosition(node.end).line + 1 === commentLine &&
        file.text.slice(node.end, match.index).trim() === "",
    );
    const following = declarations.find(
      (node) =>
        node.getStart(file) >= match.index + match[0].length &&
        file.text
          .slice(match.index + match[0].length, node.getStart(file))
          .split("\n")
          .every((text) => text.trim() === "" || text.trim().startsWith("//")),
    );
    const statement = preceding[0] ?? following;
    if (!statement) {
      errors.push(`Unbound master tag at ${file.fileName}:${commentLine}`);
      continue;
    }
    const entries = tags.get(site) ?? [];
    entries.push({ kind, rule, site, file, statement, commentLine });
    tags.set(site, entries);
  }
}

function format(text) {
  return text
    .replace(/\s+/g, " ")
    .replaceAll("|", "\\|")
    .replaceAll("`", "\\`");
}

function normalized(text) {
  return text
    .replace(/\b(?:page|view|parentView|childView|welcome)\b/g, "view")
    .replace(/\[style\*=\\?['"]display: contents\\?['"]\]/g, "${view.pane}")
    .replace(/,\s*\{\s*timeout(?::[^{}]+)?\s*,?\s*\}/g, "")
    .replace(/\{\s*timeout(?::[^{}]+)?\s*,?\s*\}/g, "")
    .replace(/\s+|[;'"`]/g, "");
}

function tagLocation({ file, statement }) {
  return `${relative(file)}:${line(statement)}`;
}

function agentSet(title, browserKind, masterTags, nodeRegistration) {
  const from = (values, only, except) => {
    const allowed = values.filter(only);
    return (allowed.length ? allowed : values).filter(
      (agent) => !except(agent),
    );
  };
  const original = from(
    browserKind === "ui" ? ["claude"] : agents,
    (agent) => masterTags.includes(`@${agent}-only`),
    (agent) => masterTags.includes(`@no-${agent}`),
  );
  const options = nodeRegistration.arguments[1];
  const restrictions = new Map();
  if (options && ts.isObjectLiteralExpression(options)) {
    for (const property of options.properties) {
      if (
        ts.isPropertyAssignment(property) &&
        ts.isArrayLiteralExpression(property.initializer)
      )
        restrictions.set(
          property.name.getText(),
          property.initializer.elements.map((element) =>
            ts.isStringLiteralLike(element) ? element.text : element.getText(),
          ),
        );
    }
  }
  const isBackend = nodeRegistration
    .getSourceFile()
    .fileName.includes("/backend/");
  const target = from(
    isBackend ? [defaultTestAgent] : agents,
    (agent) => restrictions.get("only")?.includes(agent),
    (agent) => restrictions.get("except")?.includes(agent),
  );
  // An untagged UI-to-backend port preserves the default-agent lane.
  const required =
    browserKind === "ui" && isBackend && masterTags.length === 0
      ? [defaultTestAgent]
      : original;
  if (required.some((agent) => !target.includes(agent)))
    errors.push(
      `Agent coverage narrowed for ${title}: ${original} → ${target}`,
    );
  return `${original.join(", ")} → ${target.join(", ")}`;
}

const nodeHelpers = [
  "tests/lib/rendered-fixtures.ts",
  "tests/lib/project-memory.ts",
  "tests/lib/session-lifecycle.ts",
];
const nodeFiles = new Map(
  nodeHelpers.map((file) => [file, parse(file)]).filter(([, file]) => file),
);
const masterFixtures = functions(parse("tests/e2e/fixtures.ts", master));

for (const [spec, kinds] of Object.entries(inventory.stems)) {
  const moved = Object.entries(kinds).flatMap(([kind, group]) =>
    [
      ...(group.moved ?? []),
      ...(group.mirrored ?? []).map((entry) => ({ ...entry, mirrored: true })),
    ].map((entry) => ({ ...entry, kind })),
  );
  if (!moved.length) continue;
  const pinned = inventory.classifiedSources?.[spec];
  const kindsAtSource = new Set(
    moved.map(({ kind }) => (pinned ? kind : "e2e")),
  );
  const sources = new Map(
    [...kindsAtSource].map((kind) => {
      const file = parse(`tests/${kind}/${spec}.spec.ts`, pinned ?? master);
      const fixtures = pinned
        ? functions(parse(`tests/${kind}/fixtures.ts`, pinned))
        : masterFixtures;
      return [
        kind,
        { file, helpers: new Map([...fixtures, ...functions(file)]) },
      ];
    }),
  );
  for (const { title, kind, tags: originalTags, mirrored } of moved) {
    const { file: masterFile, helpers } = sources.get(pinned ? kind : "e2e");
    const nodePath = `tests/${kind === "ui" ? "backend" : "harness"}/${spec}.test.ts`;
    if (!nodeFiles.has(nodePath)) nodeFiles.set(nodePath, parse(nodePath));
    const nodeFile = nodeFiles.get(nodePath);
    const old = registration(masterFile, title);
    const current = nodeFile && registration(nodeFile, title);
    if (!old || !current) {
      errors.push(`Cannot pair ${kind}/${spec}: ${title}`);
      continue;
    }
    const sites = new Map();
    addSites(old, helpers, sites, new Set(), Boolean(pinned));
    for (const [site, statement] of sites) masterSites.set(site, statement);
    let mirror;
    if (mirrored) {
      const browserPath = `tests/${kind}/${spec}.spec.ts`;
      const browser = parse(browserPath);
      const restored = browser && registration(browser, title);
      if (!restored)
        errors.push(`Missing browser mirror ${browserPath}: ${title}`);
      else mirror = `${browserPath}:${line(restored)}`;
    }
    registrations.push({
      title,
      sites,
      current,
      mirror,
      spec,
      kind,
      pinned,
      originalTags,
      agents: agentSet(title, kind, originalTags, current),
    });
  }
}

const portCount = registrations.length;
const movedCount = Object.values(inventory.stems)
  .flatMap(Object.values)
  .reduce((count, group) => count + (group.moved?.length ?? 0), 0);
if (
  nodeFiles
    .get("tests/lib/project-memory.ts")
    .text.includes("master project-memory.spec.ts:27")
) {
  const file = parse("tests/e2e/project-memory.spec.ts", master);
  const helper = functions(file).get("expectSubtaskResult");
  const masterChecks = new Map();
  addSites(helper, new Map(), masterChecks, new Set());
  const sites = [
    "tests/harness/project-memory.test.ts",
    "tests/backend/project-memory.test.ts",
  ];
  for (const nodePath of sites) {
    const nodeFile = parse(nodePath);
    nodeFiles.set(nodePath, nodeFile);
    for (const statement of nodeFile.statements) {
      if (
        !ts.isExpressionStatement(statement) ||
        !ts.isCallExpression(statement.expression)
      )
        continue;
      const current = statement.expression;
      const title = current.arguments[0].text;
      const old = registration(file, title);
      const tags =
        old.arguments[1] && ts.isObjectLiteralExpression(old.arguments[1])
          ? (old.arguments[1].getText().match(/@[\w-]+/g) ?? [])
          : [];
      const checks = new Map(masterChecks);
      visits(old, (node) => {
        if (expectedSite(node) && /\.nth\(1\)/.test(node.getText()))
          checks.set(key(node), node);
      });
      for (const [key, statement] of checks) masterSites.set(key, statement);
      const kind = nodePath.includes("/backend/") ? "ui" : "harness-ui";
      registrations.push({
        title,
        sites: checks,
        current,
        agents: agentSet(title, kind, tags, current),
      });
    }
  }
}

for (const file of nodeFiles.values()) if (file) readTags(file);

const coveredNodes = new WeakMap();
function reachedNodes(current) {
  let visited = coveredNodes.get(current);
  if (!visited) {
    visited = new Set();
    const visit = (node) => {
      if (visited.has(node) || ts.isFunctionLike(node)) return;
      visited.add(node);
      if (ts.isCallExpression(node)) {
        const target = declaration(node);
        if (
          target?.body &&
          relative(target.getSourceFile()).startsWith("tests/")
        )
          visit(target.body);
        if (
          target &&
          relative(target.getSourceFile()) === "web/src/headless/client.ts" &&
          name(node.expression) === "waitFor"
        ) {
          const predicate = node.arguments[1];
          if (predicate && ts.isFunctionLike(predicate)) visit(predicate.body);
        }
      }
      ts.forEachChild(node, visit);
    };
    visit(current.arguments.at(-1).body);
    coveredNodes.set(current, visited);
  }
  return visited;
}

function selectorHasVisible(text) {
  if (!tokenizeCss) {
    const core = process.env.CYDO_PLAYWRIGHT_CORE;
    if (!core)
      throw new Error("CYDO_PLAYWRIGHT_CORE is required (run in nix develop)");
    ({ tokenize: tokenizeCss } = require(
      path.join(core, "lib/utils/isomorphic/cssTokenizer.js"),
    ));
  }
  const tokens = tokenizeCss(text);
  return tokens.some(
    (token, index) =>
      token.tokenType === ":" &&
      ["IDENT", "FUNCTION"].includes(tokens[index + 1]?.tokenType) &&
      tokens[index + 1].value.toLowerCase() === "visible",
  );
}

function selectorText(node, seen = new Set()) {
  if (!node || seen.has(node)) return;
  seen.add(node);
  if (ts.isStringLiteralLike(node)) return node.text;
  if (ts.isTemplateExpression(node))
    return (
      node.head.text +
      node.templateSpans
        .map(
          ({ expression, literal }) =>
            (selectorText(expression, new Set(seen)) ?? "x") + literal.text,
        )
        .join("")
    );
  if (ts.isIdentifier(node)) {
    const target = checker.getSymbolAtLocation(node)?.valueDeclaration;
    if (target && ts.isVariableDeclaration(target))
      return selectorText(target.initializer, seen);
  }
}

function containsVisibleLocator(root) {
  const seen = new Set();
  const inspect = (node) => {
    if (!node || seen.has(node) || ts.isFunctionLike(node)) return false;
    seen.add(node);
    if (ts.isCallExpression(node)) {
      const selector = node.arguments[0];
      if (name(node.expression) === "locator") {
        const text = selectorText(selector);
        if (text !== undefined && selectorHasVisible(text)) return true;
      }
      const target = declaration(node);
      if (
        target?.body &&
        relative(target.getSourceFile()).startsWith("tests/") &&
        inspect(target.body)
      )
        return true;
    }
    if (ts.isIdentifier(node)) {
      const symbol = checker.getSymbolAtLocation(node);
      const target = symbol?.valueDeclaration;
      if (
        target &&
        ts.isVariableDeclaration(target) &&
        inspect(target.initializer)
      )
        return true;
    }
    return !!ts.forEachChild(node, inspect);
  };
  return inspect(root);
}

for (const file of program.getSourceFiles()) {
  if (
    file.scriptKind === ts.ScriptKind.JSON ||
    file.isDeclarationFile ||
    !/^(?:tests|web\/src)\//.test(relative(file))
  )
    continue;
  visits(file, (node) => {
    if (isTranscriptTextRead(node)) transcriptTextReads.add(node);
    if (ts.isStringLiteralLike(node))
      waiverReferences.get(node.text)?.push(node);
  });
}

function viewOf(tag, reached) {
  let owner = tag.statement.parent;
  while (owner && !ts.isFunctionLike(owner)) owner = owner.parent;
  if (owner) {
    for (const call of reached) {
      if (!ts.isCallExpression(call) || declaration(call) !== owner) continue;
      const arg = call.arguments[0];
      const target =
        arg && ts.isIdentifier(arg)
          ? checker.getSymbolAtLocation(arg)?.valueDeclaration
          : undefined;
      const initializer =
        target && ts.isVariableDeclaration(target) ? target.initializer : arg;
      if (
        initializer &&
        ts.isCallExpression(initializer) &&
        name(initializer.expression) === "welcomeView"
      )
        return "welcome";
    }
  }
  return /\bwelcome\w*\b/i.test(tag.statement.getText()) ? "welcome" : "task";
}

function entriesAt(site, title) {
  return ledger.filter(
    (entry) =>
      (entry.site === site || entry.alternateSites?.includes(site)) &&
      (!entry.registration || entry.registration === title),
  );
}

if (process.argv.includes("--extract")) {
  console.log(
    JSON.stringify(
      registrations.map(({ title, current, sites, agents }) => ({
        title,
        agents,
        file: current.getSourceFile().fileName,
        sites: [...sites].map(([site, node]) => ({
          site,
          operation: name(node.expression),
          code: node.getText(),
        })),
      })),
      null,
      2,
    ),
  );
  process.exit(0);
}

console.log(
  "| Registration | Master site | Master chain | View | Node site | Node chain | Kind | Agents | Hidden-pane note |",
);
console.log("| --- | --- | --- | --- | --- | --- | --- | --- | --- |");

const classifiedBrowserSources = new Map();

function isTranscriptTextRead(node) {
  if (!ts.isCallExpression(node) || name(node.expression) !== "allTextContents")
    return false;
  const target = declaration(node);
  return (
    target && relative(target.getSourceFile()) === "web/src/headless/locator.ts"
  );
}

function previewCapabilityFromPhase(tag, current, site) {
  const assertion = tag.statement.expression;
  if (
    !assertion ||
    !ts.isCallExpression(assertion) ||
    assertion.expression.getText() !== "assert.equal" ||
    assertion.arguments.length !== 2 ||
    assertion.arguments[1].kind !== ts.SyntaxKind.FalseKeyword
  )
    return false;
  const [operand] = assertion.arguments;
  if (
    !ts.isPropertyAccessExpression(operand) ||
    operand.name.text !== "canRevertFiles" ||
    !ts.isIdentifier(operand.expression)
  )
    return false;
  const binding = checker.getSymbolAtLocation(
    operand.expression,
  )?.valueDeclaration;

  const body = current.arguments.at(-1).body;
  const previews = [];
  let stop, reload;
  for (const statement of body.statements) {
    if (ts.isVariableStatement(statement)) {
      for (const variable of statement.declarationList.declarations) {
        const initializer = variable.initializer;
        if (!initializer || !ts.isAwaitExpression(initializer)) continue;
        const call = initializer.expression;
        if (
          !ts.isCallExpression(call) ||
          name(call.expression) !== "previewUndo"
        )
          continue;
        const target = declaration(call);
        if (
          target &&
          relative(target.getSourceFile()) ===
            "tests/harness/history-actions.ts"
        )
          previews.push({ variable, statement, call });
      }
    } else if (
      ts.isExpressionStatement(statement) &&
      ts.isAwaitExpression(statement.expression)
    ) {
      const call = statement.expression.expression;
      if (!ts.isCallExpression(call)) continue;
      if (name(call.expression) === "stopTask") stop = { statement, call };
      if (call.expression.getText() === "client.reloadHistory")
        reload = { statement, call };
    }
  }
  if (!stop || !reload || stop.statement.end > reload.statement.pos)
    return false;
  const preview = previews.find(
    ({ statement }) => statement.end === tag.statement.pos,
  );
  if (!preview || preview.variable !== binding) return false;
  const taskArgs = [
    preview.call.arguments[1],
    stop.call.arguments[1],
    reload.call.arguments[0],
  ];
  const task = taskArgs[0] && checker.getSymbolAtLocation(taskArgs[0]);
  if (
    !task ||
    !taskArgs.every((arg) => arg && checker.getSymbolAtLocation(arg) === task)
  )
    return false;
  if (site === "undo.spec.ts:181")
    return tag.statement.end <= stop.statement.pos;
  return (
    site === "undo.spec.ts:195" && preview.statement.pos >= reload.statement.end
  );
}

function assertionFingerprint(node) {
  if (ts.isAwaitExpression(node) || ts.isExpressionStatement(node))
    return assertionFingerprint(node.expression);
  if (ts.isReturnStatement(node) && node.expression)
    return [
      "equal",
      assertionFingerprint(node.expression),
      [ts.SyntaxKind.TrueKeyword, "true"],
    ];
  if (ts.isIdentifier(node))
    return [
      "identifier",
      /^(?:page|assistantView)$/.test(node.text) ? "view" : node.text,
    ];
  if (ts.isStringLiteralLike(node)) return ["string", node.text];
  if (ts.isCallExpression(node)) {
    const [left, right, message] = node.arguments;
    const callee = node.expression;
    if (ts.isPropertyAccessExpression(callee)) {
      const receiver = callee.expression;
      const method = callee.name.text;
      if (
        receiver.getText() === "assert" &&
        method === "ok" &&
        node.arguments.length === 1
      ) {
        if (
          ts.isBinaryExpression(left) &&
          left.operatorToken.kind === ts.SyntaxKind.GreaterThanToken
        )
          return [
            "greater",
            assertionFingerprint(left.left),
            assertionFingerprint(left.right),
          ];
        return [
          "equal",
          assertionFingerprint(left),
          [ts.SyntaxKind.TrueKeyword, "true"],
        ];
      }
      if (receiver.getText() === "assert" && method === "deepEqual")
        return ["deep", ...node.arguments.map(assertionFingerprint)];
      if (method === "equal" && receiver.getText() === "assert")
        return [
          "equal",
          ...[left, right, message].filter(Boolean).map(assertionFingerprint),
        ];
      if (
        ts.isCallExpression(receiver) &&
        receiver.expression.getText() === "expect"
      ) {
        const [actual, diagnostic] = receiver.arguments;
        if (method === "toEqual" || method === "toBeGreaterThan")
          return [
            method === "toEqual" ? "deep" : "greater",
            assertionFingerprint(actual),
            assertionFingerprint(left),
          ];
        if (method === "toBe" || method === "toHaveLength") {
          const value = assertionFingerprint(actual);
          return [
            "equal",
            method === "toHaveLength"
              ? [
                  ts.SyntaxKind.PropertyAccessExpression,
                  value,
                  ["identifier", "length"],
                ]
              : value,
            ...[left, diagnostic].filter(Boolean).map(assertionFingerprint),
          ];
        }
        if (method === "toPass" && ts.isArrowFunction(actual))
          return [
            "retry",
            ts.isBlock(actual.body)
              ? actual.body.statements.map(assertionFingerprint)
              : [assertionFingerprint(actual.body)],
          ];
      }
      if (
        method === "waitFor" &&
        receiver.getText() === "client" &&
        right &&
        (ts.isArrowFunction(right) || ts.isFunctionExpression(right)) &&
        ts.isBlock(right.body)
      ) {
        const [attempt, condition] = right.body.statements;
        if (
          right.body.statements.length === 2 &&
          condition &&
          ts.isReturnStatement(condition) &&
          ts.isVariableStatement(attempt) &&
          attempt.declarationList.declarations.length === 1
        ) {
          const [window] = attempt.declarationList.declarations;
          if (
            window.name.getText() === "replayFrames" &&
            window.initializer?.getText() === "frames.slice(reconnectStart)"
          )
            return ["retry", [assertionFingerprint(condition)]];
        }
        if (
          right.body.statements.length === 1 &&
          attempt &&
          ts.isTryStatement(attempt)
        ) {
          const statements = [...attempt.tryBlock.statements];
          const last = statements.pop();
          if (
            last &&
            ts.isReturnStatement(last) &&
            last.expression?.kind === ts.SyntaxKind.TrueKeyword
          )
            return ["retry", statements.map(assertionFingerprint)];
        }
      }
    }
    return [
      ts.SyntaxKind.CallExpression,
      assertionFingerprint(callee),
      ...node.arguments
        .filter(
          (arg) =>
            !(
              ts.isObjectLiteralExpression(arg) &&
              arg.properties.length === 1 &&
              arg.properties[0].name?.getText() === "timeout"
            ),
        )
        .map(assertionFingerprint),
    ];
  }
  if (ts.isPropertyAccessExpression(node))
    return [
      node.kind,
      assertionFingerprint(node.expression),
      assertionFingerprint(node.name),
    ];
  const children = node
    .getChildren()
    .filter(
      (child) =>
        child.kind !== ts.SyntaxKind.CommaToken &&
        child.kind !== ts.SyntaxKind.SemicolonToken,
    );
  return children.length
    ? [node.kind, ...children.map(assertionFingerprint)]
    : [node.kind, node.getText()];
}

// Pin complete classified Node callbacks alongside the master-site comparisons.
// The inventory determines which registrations require an entry.
const translatedCallbacks = {
  "all agents publish canonical boundary replacements without duplicate transcript messages":
    {
      callback:
        "8c795e2b97b251ca621f7ae2102d26a20eb52abc820ad03f2e50c2aa5c72deb6",
      helpers: {
        retrySocketAssertion:
          "f8c6eb673cc3f29809064de04d1219b825d55119b892c0b1922c9184bb84af6b",
        userPrompt:
          "90d0e0a328e2e47129e93a63c429ea831119cde726ca7520b208fa0eebcbe624",
      },
    },
  "non-Codex live idle undo removes selected user or assistant history": {
    callback:
      "e3e36efb218c1833e34b0e3daaea81f140d5d517afed4bc0236c7be54eedd306",
    helpers: {
      assertTurnPresence:
        "010f5a44e590f4706cada49e3646ae69aa8b4c9b05cffb9236ed8254c06fe5ba",
      readVisibleTurnTexts:
        "763221264a07ee42d1f9f683b570005503f8800e1c164b289108081aba8c61f1",
      retrySocketAssertion:
        "f8c6eb673cc3f29809064de04d1219b825d55119b892c0b1922c9184bb84af6b",
      uniqueNormalized:
        "9ccf980e107a238e2295a1fd4fd6fb4df23ce585ff82e0fa487f0a81feaa6ba1",
      userPrompt:
        "90d0e0a328e2e47129e93a63c429ea831119cde726ca7520b208fa0eebcbe624",
    },
  },
  "offline assistant undo retains its prompt": {
    callback:
      "67ef7f496b007cd2a94036d238d01f332c47650d5ecdc82a963344259e780222",
    helpers: {},
  },
  "undo removes preceding queue-operation lines from steering message": {
    callback:
      "ce71c78419291f863412e475f7dd5620fa1d7ba0a0595485a590df5d44fd6bb1",
    helpers: {},
  },
};
const translationImports = {
  assistantText: [
    "tests/lib/rendered-fixtures.ts",
    "db0feef39c05fe982eb4696f628b6dd1e48c19f68b9ed66eb6a860d24a9b27c8",
  ],
  stopTask: [
    "tests/lib/session-lifecycle.ts",
    "30c953946c05a9bdc46e0027884e7fff73e4b0833c81fae244a9946986a34f1d",
  ],
  assistantUndoAnchor: [
    "tests/harness/history-actions.ts",
    "e358254e958585e77864664c57d485b3adc7acf72c119dd663270fda0eb3f7b2",
  ],
  confirmConversationUndo: [
    "tests/harness/history-actions.ts",
    "26effee839b8c771d66409df0b703d5b5b366285da01cca2e2d1caa34eac9b03",
  ],
  previewUndo: [
    "tests/harness/history-actions.ts",
    "2f030c15099da93de3cf8990c106647f7ceed5cccef6f6f71f2151913ad0e6d2",
  ],
  replayPayload: [
    "tests/harness/history-actions.ts",
    "5dac0b6814a35a1db4b5d2860df575b1aa3f6ec3da7a375b1d2dd7b14c3e0e06",
  ],
  taskFrames: [
    "tests/harness/history-actions.ts",
    "6c69f2b918f9705b2ea34fc047846be12965feb849c07a2b52bf9b55027d4982",
  ],
  waitForUserHistoryAnchor: [
    "tests/harness/history-actions.ts",
    "c3a7a28baa48681fa5f9935ae66a555e6e14f3b0d92991098f1044d58888ab89",
  ],
  expect: [
    "web/src/headless/locator.ts",
    "bf5516f081103ac320b22f5aeb9bac5752fb215fe3025f67c1f141879512dc7f",
  ],
  messageListView: [
    "web/src/headless/render.tsx",
    "4eb35e1f6d6ed642a63a4972abd539466fcbb6dafe6602530f088183c0d626b4",
  ],
  taskView: [
    "web/src/headless/render.tsx",
    "005b9acb2dd684062d8b63a749092f6f54051621048e4820cd50c105e9048020",
  ],
};
const translationPrinter = ts.createPrinter({ removeComments: true });

function translationFingerprint(node) {
  return (
    node &&
    createHash("sha256")
      .update(
        translationPrinter.printNode(
          ts.EmitHint.Unspecified,
          node,
          node.getSourceFile(),
        ),
      )
      .digest("hex")
  );
}

function directHarnessRegistration(call) {
  const registrar = "tests/lib/harness.ts";
  const binding = checker.getSymbolAtLocation(call.expression);
  const imported = binding?.declarations?.[0];
  if (
    !ts.isIdentifier(call.expression) ||
    !imported ||
    !ts.isImportSpecifier(imported)
  )
    return false;
  const importDeclaration = imported.parent.parent.parent;
  const module = checker.getSymbolAtLocation(importDeclaration.moduleSpecifier);
  const target = declaration(call);
  return (
    module?.declarations?.some(
      (source) => ts.isSourceFile(source) && relative(source) === registrar,
    ) &&
    target &&
    ts.isFunctionDeclaration(target) &&
    target.name?.text === "harnessTest" &&
    relative(target.getSourceFile()) === registrar
  );
}

function auditTranslationImports(node, title) {
  visits(node, (call) => {
    if (!ts.isCallExpression(call) || !ts.isIdentifier(call.expression)) return;
    const name = call.expression.text;
    const binding = checker.getSymbolAtLocation(call.expression);
    const imported = binding && binding.flags & ts.SymbolFlags.Alias;
    const expected = Object.hasOwn(translationImports, name)
      ? translationImports[name]
      : undefined;
    if (!expected) {
      if (imported)
        errors.push(`Unbound translated import ${name} in ${title}`);
      return;
    }
    const target = declaration(call);
    if (
      !imported ||
      !target ||
      relative(target.getSourceFile()) !== expected[0] ||
      translationFingerprint(target) !== expected[1]
    )
      errors.push(`Translated import ${name} differs in ${title}`);
  });
}

function sameAssertion(master, port) {
  return (
    JSON.stringify(assertionFingerprint(master)) ===
    JSON.stringify(assertionFingerprint(port))
  );
}

function composerOrBrowserInteraction(node, ruling) {
  const source = node.getText();
  switch (ruling) {
    case "nav":
      return /New task|\.btn-banner-(?:stop|archive)/.test(source);
    case "composer":
      return /input-textarea|\binput[.)]|\bsendBtn[.)]/.test(source);
    case "menu":
      return /undo-btn|name: "Undo"|Undo conversation|keyboard\.press\(["']Escape|expect\((?:endedMenu|menu)\)/.test(
        source,
      );
    default:
      return false;
  }
}

function retainedCoverage(
  entry,
  site,
  title,
  spec,
  kind,
  pinned,
  originalTags,
  node,
) {
  const match = /^tests\/(harness-ui|ui)\/([\w-]+)\.spec\.ts:(\d+)$/.exec(
    entry.coveredBy,
  );
  if (!match) return false;
  const [, targetKind, targetSpec, targetLine] = match;
  if (inventory.classifiedSources[targetSpec] !== pinned) return false;
  const downgraded = kind === "harness-ui" && targetKind === "ui";
  if (
    targetKind !== kind &&
    (!downgraded ||
      targetSpec !== spec ||
      !composerOrBrowserInteraction(node, entry.ruling))
  )
    return false;
  if (entry.ruling === "menu" && targetSpec !== spec) return false;

  const browserPath = `tests/${targetKind}/${targetSpec}.spec.ts`;
  const browser = parse(browserPath);
  if (!browser) return false;
  const sourcePath = `tests/${kind}/${targetSpec}.spec.ts`;
  if (!classifiedBrowserSources.has(sourcePath))
    classifiedBrowserSources.set(sourcePath, parse(sourcePath, pinned));
  const source = classifiedBrowserSources.get(sourcePath);
  if (downgraded) {
    const record = inventory.stems[spec].ui?.registrations.find(
      (item) => item.title === title && item.tags.length === 0,
    );
    const target = record && registration(browser, title);
    const original = registration(source, title);
    return Boolean(
      target &&
      original &&
      line(target) === Number(targetLine) &&
      target.arguments.length === 2 &&
      target.arguments.at(-1).getText() ===
        original.arguments.at(-1).getText() &&
      !amendments.some((item) => item.stem === spec && item.title === title),
    );
  }
  return inventory.stems[targetSpec][kind]?.registrations.some((record) => {
    const target = registration(browser, record.title);
    const original = registration(source, record.title);
    if (
      !target ||
      !original ||
      line(target) !== Number(targetLine) ||
      amendments.some(
        (item) => item.stem === targetSpec && item.title === record.title,
      )
    )
      return false;
    const { tagChange } = record;
    let expected = original.getText();
    if (tagChange) {
      if (
        !tagChange.reason?.trim() ||
        originalTags.length !== 1 ||
        tagChange.from !== originalTags[0] ||
        record.tags.length !== 1
      )
        return false;
      const options = original.arguments[1].getText();
      const retagged = options.replace(
        JSON.stringify(tagChange.from),
        JSON.stringify(record.tags[0]),
      );
      if (retagged === options) return false;
      expected = expected.replace(options, retagged);
    } else if (JSON.stringify(record.tags) !== JSON.stringify(originalTags)) {
      return false;
    }
    if (target.getText() !== expected) return false;
    if (targetSpec === spec && record.title === title) return true;
    if (entry.ruling === "menu" || !site.startsWith("fixtures.ts:"))
      return false;

    const fixturePath = `tests/${kind}/fixtures.ts`;
    const fixture = parse(fixturePath);
    const originalFixture = parse(fixturePath, pinned);
    if (fixture.text !== originalFixture.text) return false;
    const covered = new Map();
    addSites(
      original,
      new Map([...functions(originalFixture), ...functions(source)]),
      covered,
      new Set(),
      true,
    );
    return covered.has(site);
  });
}

for (const {
  title,
  sites,
  current,
  agents,
  mirror,
  spec,
  kind,
  pinned,
  originalTags,
} of registrations) {
  const canonical =
    pinned &&
    spec === "undo-claude-live-middle" &&
    title ===
      "all agents publish canonical boundary replacements without duplicate transcript messages";
  const callback = current.arguments[2];
  if (pinned) {
    if (!directHarnessRegistration(current)) {
      errors.push(
        `Classified port must directly import harnessTest in ${title}`,
      );
      continue;
    }
    if (
      current.arguments.length !== 3 ||
      !(ts.isArrowFunction(callback) || ts.isFunctionExpression(callback)) ||
      !ts.isBlock(callback.body)
    ) {
      errors.push(
        `Classified port must pass its fingerprinted callback in ${title}`,
      );
      continue;
    }
    auditTranslationImports(callback, title);
    const translation = Object.hasOwn(translatedCallbacks, title)
      ? translatedCallbacks[title]
      : undefined;
    if (!translation) {
      errors.push(`Missing callback fingerprint for classified port ${title}`);
    } else {
      if (translationFingerprint(callback) !== translation.callback)
        errors.push(`Translated callback differs in ${title}`);
      const helpers = current
        .getSourceFile()
        .statements.filter(ts.isFunctionDeclaration);
      for (const [name, fingerprint] of Object.entries(translation.helpers)) {
        const helper = helpers.find((helper) => helper.name?.text === name);
        if (translationFingerprint(helper) !== fingerprint)
          errors.push(`Translated helper ${name} differs in ${title}`);
        if (helper) auditTranslationImports(helper, title);
      }
    }
  }
  if (canonical) {
    const declarations = callback.body.statements
      .filter(ts.isVariableStatement)
      .flatMap((statement) => [...statement.declarationList.declarations]);
    const source = (name) =>
      declarations
        .find((entry) => entry.name.getText() === name)
        ?.initializer?.getText();
    if (
      source("frames") !== "client.rawFrames as readonly any[]" ||
      source("liveCodexFrames") !==
        'agentType === "codex" ? frames.slice() : null' ||
      source("reconnectStart") !== "frames.length"
    )
      errors.push(`Canonical socket source differs in ${title}`);
  }
  const reached = reachedNodes(current);
  const visibleTags = [...tags.values()]
    .flat()
    .filter((tag) => tag.kind !== "strengthen" && reached.has(tag.statement));
  for (const node of reached) {
    if (
      isTranscriptTextRead(node) &&
      !visibleTags.some(
        (tag) =>
          tag.statement === enclosingStatement(node) &&
          entriesAt(tag.site, title).some(
            ({ ruling }) => ruling === "transcript-text",
          ),
      )
    )
      errors.push(
        `Missing transcript-text ledger entry at ${relative(node.getSourceFile())}:${line(node)} in ${title}`,
      );
    if (!expectedSite(node) || !containsVisibleLocator(node)) continue;
    const statement = enclosingStatement(node);
    if (!visibleTags.some((tag) => tag.statement === statement))
      errors.push(
        `Untagged :visible assertion at ${relative(node.getSourceFile())}:${line(node)} in ${title}`,
      );
  }
  for (const [site, node] of sites) {
    const original = node.getText();
    const candidates = (tags.get(site) ?? []).filter((tag) =>
      reachedNodes(current).has(tag.statement),
    );
    const entries = entriesAt(site, title);
    const downgrade =
      kind === "harness-ui" &&
      pinned &&
      inventory.stems[spec].ui?.registrations.some(
        (record) => record.title === title,
      );
    if (downgrade) {
      const requiredRuling = /\.not\s*\.toBeVisible\b/.test(original)
        ? "transcript-absence"
        : /Undo files only/.test(original)
          ? "preview-file-capability"
          : undefined;
      if (
        requiredRuling &&
        !entries.some((entry) => entry.ruling === requiredRuling)
      )
        errors.push(
          `Missing ${requiredRuling} ledger entry for ${site} in ${title}`,
        );
    }
    const browser = entries.filter(
      (entry) =>
        ![
          "rescope",
          "S1",
          "transcript-absence",
          "preview-file-capability",
          "transcript-text",
        ].includes(entry.ruling),
    );
    for (const entry of entries.filter((entry) => entry.ruling === "S1")) {
      usedLedger.add(entry);
      const witnesses = candidates.filter((tag) => tag.rule === "S1");
      if (witnesses.length !== 1)
        errors.push(`Missing S1 witness or duplicate at ${site} in ${title}`);
    }
    const moved = candidates.filter((tag) => tag.kind !== "strengthen");
    if (!moved.length && !browser.length)
      errors.push(`Unpaired ${site} in ${title}`);
    for (const entry of browser) {
      usedLedger.add(entry);
      if (
        !entry.coveredBy ||
        !["nav", "composer", "toast", "expand", ".active", "menu"].includes(
          entry.ruling,
        )
      )
        errors.push(`Missing or invalid coverage for ${site} in ${title}`);
      if (
        (pinned || entry.ruling === "menu") &&
        (!pinned ||
          !retainedCoverage(
            entry,
            site,
            title,
            spec,
            kind,
            pinned,
            originalTags,
            node,
          ))
      )
        errors.push(
          `Browser coverage is not a fidelity-checked registration for ${site} in ${title}`,
        );
      const coveringSite =
        mirror && entry.ruling === "composer" && site.startsWith("fixtures.ts:")
          ? mirror
          : entry.coveredBy;
      console.log(
        `| ${format(title)} | ${site} | \`${format(original)}\` | Chromium | ${coveringSite} | | browser (${entry.ruling}) | ${agents} | |`,
      );
    }

    for (const entry of entries.filter(({ ruling }) =>
      ["transcript-absence", "preview-file-capability"].includes(ruling),
    )) {
      const tag = moved.find(({ statement }) =>
        entry.ruling === "transcript-absence"
          ? /\.not\s*\.toBeVisible\b/.test(statement.getText()) &&
            normalized(original).replace(/,([})])/g, "$1") ===
              normalized(statement.getText().replace(/^await /, "")).replace(
                /,([})])/g,
                "$1",
              )
          : previewCapabilityFromPhase({ statement }, current, site),
      );
      const sourceMatches =
        entry.ruling === "transcript-absence"
          ? /\.not\s*\.toBeVisible\b/.test(original) &&
            /\.message\.user-message/.test(original) &&
            candidates.some((candidate) => candidate.rule === "S4")
          : /Undo files only/.test(original) &&
            /\.toHaveCount\(0\)/.test(original);
      if (!tag || !sourceMatches || !entry.reason)
        errors.push(
          `Invalid ${entry.ruling} substitution at ${site} in ${title}`,
        );
      else usedLedger.add(entry);
    }
    for (const entry of entries.filter(
      ({ ruling }) => ruling === "transcript-text",
    )) {
      const calls = [];
      for (const { statement } of moved) {
        visits(statement, (call) => {
          if (
            isTranscriptTextRead(call) &&
            normalized(call.getText()) === normalized(original)
          )
            calls.push(call);
        });
      }
      if (calls.length !== 1 || !entry.reason)
        errors.push(`Invalid transcript-text read at ${site} in ${title}`);
      else {
        usedLedger.add(entry);
        coveredTranscriptTextReads.add(calls[0]);
      }
    }
    const strictAssertion = (downgrade || canonical) && expectChain(node);
    if (strictAssertion && moved.length > 1)
      errors.push(`Multiple Node assertions for ${site} in ${title}`);
    for (const tag of candidates) {
      usedTags.add(tag);
      const transcript = tag.statement.getText();
      let kind = tag.kind ?? "verbatim";
      if (tag.kind === "rescope") {
        const waiver = entriesAt(site, title).find(
          (entry) => entry.ruling === "rescope" && entry.reason,
        );
        const refs = waiverReferences.get(waiver?.ledgerId);
        const [reference] = refs ?? [];
        if (
          !waiver ||
          !hasVisible(node, original) ||
          tag.rule !== "V1" ||
          refs?.length !== 1 ||
          reference.getSourceFile() !== tag.file ||
          reference.pos < tag.statement.pos ||
          reference.end > tag.statement.end ||
          usedLedger.has(waiver)
        )
          errors.push(
            `Unauthorized V1 waiver at ${tagLocation(tag)} for ${site}: expected one ledger id reference in the tagged assertion`,
          );
        else usedLedger.add(waiver);
        kind = "rescope V1";
      } else if (tag.kind === "strengthen") {
        if (tag.rule === "S1") {
          const expectations = [];
          visits(tag.statement, (node) => {
            if (ts.isCallExpression(node) && name(node.expression) === "expect")
              expectations.push(node);
          });
          if (
            expectations.length !== 1 ||
            !rootedInToolResult(expectations[0].arguments[0])
          )
            errors.push(
              `S1 requires a direct toolResult locator at ${tagLocation(tag)}`,
            );
        }
        kind = `strengthen ${tag.rule}`;
      } else if (/\.not\s*\.toBeVisible\b/.test(transcript)) {
        const witness = candidates.find((candidate) => candidate.rule === "S4");
        if (!witness) errors.push(`Missing S4 witness at ${site}`);
        kind = `absent (${witness ? tagLocation(witness) : "missing S4"})`;
      } else if (/\bassert\b/.test(transcript)) {
        kind = "state";
      } else if (/timeout|display: contents/.test(original)) {
        kind = "rewrite W2/W3";
      }
      let matches = normalized(original) === normalized(transcript);
      if (strictAssertion && tag.kind !== "strengthen") {
        const assertionTags = visibleTags.filter((other) => {
          const source = sites.get(other.site);
          return (
            other.statement === tag.statement && source && expectChain(source)
          );
        });
        if (assertionTags.length !== 1)
          errors.push(
            `Multiple master assertions bind to ${tagLocation(tag)} in ${title}`,
          );
        const previewRule = entries.find(
          ({ ruling }) => ruling === "preview-file-capability",
        );
        matches = previewRule
          ? usedLedger.has(previewRule)
          : sameAssertion(node, tag.statement);
        if (!matches && !previewRule)
          errors.push(`Assertion chain differs for ${site} in ${title}`);
      }
      const view = viewOf(tag, reached);
      const hidden =
        hasVisible(node, original) ||
        /\btaskPane\b|display: contents/.test(original)
          ? ""
          : "Only the active pane is rendered";
      console.log(
        `| ${format(title)} | ${site} | \`${format(original)}\` | ${view} | ${tagLocation(tag)} | \`${format(transcript)}\` | ${kind}${matches ? "" : " (review chain)"} | ${agents} | ${hidden} |`,
      );
    }
  }
}

function hasVisible(node, text) {
  if (
    visibility.test(text) ||
    /\b(?:assistantText|lastAssistantText|expectVisibleToolCall|expectSubtaskResult)\(/.test(
      text,
    )
  )
    return true;
  // A locator may have been bound above the matcher, such as the composer.
  const known = new Map();
  const file = node.getSourceFile();
  visits(file, (candidate) => {
    if (
      candidate.pos < node.pos &&
      ts.isVariableDeclaration(candidate) &&
      ts.isIdentifier(candidate.name) &&
      candidate.initializer
    )
      known.set(candidate.name.text, candidate.initializer.getText());
  });
  return [...known].some(
    ([variable, initializer]) =>
      text.match(/\b\w+\b/g)?.includes(variable) &&
      visibility.test(initializer),
  );
}

for (const [site, entries] of tags)
  for (const tag of entries)
    if (!usedTags.has(tag) || !masterSites.has(site))
      errors.push(`Dangling master tag ${site} at ${tagLocation(tag)}`);

for (const entry of ledger)
  if (
    !usedLedger.has(entry) &&
    (entry.ruling !== "S1" ||
      registrations.some(({ title }) => title === entry.registration))
  )
    errors.push(`Dangling ledger entry ${entry.site}`);

for (const call of transcriptTextReads) {
  if (!coveredTranscriptTextReads.has(call))
    errors.push(
      `Unaudited transcript text read at ${relative(call.getSourceFile())}:${line(call)}`,
    );
}

if (registrations.length)
  for (const [id, refs] of waiverReferences) {
    if (refs.length !== 1)
      errors.push(
        `V1 waiver ${id} must be referenced exactly once (found ${refs.length})`,
      );
    if (!ledger.some((entry) => entry.ledgerId === id && usedLedger.has(entry)))
      errors.push(`Unpaired V1 ledger id ${id}`);
  }

console.error(
  `${movedCount} moved registrations, ${portCount - movedCount} mirrored registrations, ${registrations.length - portCount} D3 project-memory registrations, ${masterSites.size} distinct master sites`,
);
for (const error of new Set(errors)) console.error(error);
process.exitCode = Number(errors.length > 0);
