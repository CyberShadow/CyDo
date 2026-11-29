#!/usr/bin/env node
// Audit the locator transcriptions of browser registrations marked as moved.
// Use nix develop to supply the same CSS tokenizer as the locator adapter.
"use strict";

const { execFileSync } = require("node:child_process");
const { readdirSync } = require("node:fs");
const path = require("node:path");
const ts = require("../../web/node_modules/typescript");

const repo = path.resolve(__dirname, "../..");
const master = "52f0d388";
const inventory = require("./e2e-browser-inventory.json");
const ledger = require("./e2e-locator-ledger.json");
const registrations = [];
const masterSites = new Map();
const tags = new Map();
const usedTags = new Set();
const usedLedger = new Set();
const runtimeWaivers = require("../../web/src/headless/rescopeLedger.json");
const waiverReferences = new Map(
  Object.keys(runtimeWaivers).map((id) => [id, []]),
);
const errors = [];
const agents = ["claude", "codex", "copilot"];
const reads = new Set(["count", "isVisible", "textContent", "getAttribute"]);
const interactions = new Set(["click", "fill", "press", "pressSequentially"]);
const visibility = /:visible\b/;
let tokenizeCss;

const roots = [
  "tests/harness",
  "tests/backend",
  "tests/lib",
  "tests/harness-ui",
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

function addSites(body, helpers, found, expanded) {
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
      addSites(helper, helpers, found, expanded);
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
    entries.push({ kind, rule, file, statement, commentLine });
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
  const target = from(
    nodeRegistration.getSourceFile().fileName.includes("/backend/")
      ? ["claude"]
      : agents,
    (agent) => restrictions.get("only")?.includes(agent),
    (agent) => restrictions.get("except")?.includes(agent),
  );
  if (original.some((agent) => !target.includes(agent)))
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
  const masterFile = parse(`tests/e2e/${spec}.spec.ts`, master);
  const helpers = new Map([...masterFixtures, ...functions(masterFile)]);
  for (const { title, kind, tags: originalTags, mirrored } of moved) {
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
    addSites(old, helpers, sites, new Set());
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

for (const { title, sites, current, agents, mirror } of registrations) {
  const reached = reachedNodes(current);
  const visibleTags = [...tags.values()]
    .flat()
    .filter((tag) => tag.kind !== "strengthen" && reached.has(tag.statement));
  for (const node of reached) {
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
    const browser = entries.filter(
      (entry) => entry.ruling !== "rescope" && entry.ruling !== "S1",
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
        !["nav", "composer", "toast", "expand", ".active"].includes(
          entry.ruling,
        )
      )
        errors.push(`Missing or invalid coverage for ${site} in ${title}`);
      const coveringSite =
        mirror && entry.ruling === "composer" && site.startsWith("fixtures.ts:")
          ? mirror
          : entry.coveredBy;
      console.log(
        `| ${format(title)} | ${site} | \`${format(original)}\` | Chromium | ${coveringSite} | | browser (${entry.ruling}) | ${agents} | |`,
      );
    }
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
      const matches = normalized(original) === normalized(transcript);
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
