#!/usr/bin/env node
// Browser-half fidelity check for Node-runner ports (plan 54566).
//
// usage: node browser-fidelity.cjs <repo> <master-rev> <allowlist.json> <stem>...
//   e.g. node browser-fidelity.cjs . 52f0d388 amendments.json ask-answer continuation ...
//
// Threat model: guard ported specs against accidental drift from master, including
// rewritten, merged, re-tagged, skipped or deleted registrations and spec-local
// setup changes. Shared fixture infrastructure (tests/harness-ui/fixtures.ts,
// tests/ui/fixtures.ts, and tests/lib/*) is covered by code review.
// Changes there outside the helpers a ported body binds to are out of scope.
//
// For every Playwright registration in tests/{harness-ui,ui}/<stem>.spec.ts:
//   VERBATIM  parsed syntax equals master's body (comments, whitespace, trailing
//             commas and quote style ignored; fixture renames applied).
//             Post-pin master additions and their setup match source text.
//   AMENDED   master's top-level statements are an ordered subsequence of the
//             registration's. Insertions must be read-only assertions or const
//             declarations they use. The fingerprint covers bound dependencies.
// Spec-local cell inputs and reachable helper declarations match master or
// have a reviewed content hash.
//   EDITED    anything else with a master title  -> FAIL
//   NEW       title not in master's spec          -> FAIL
//   SCOPE     agent tags differ from master's     -> FAIL (harness-ui only;
//             ui is the default-agent lane). An inventory tag change must
//             match both versions and give a reason.
// Then, across all registrations of each stem (both directories), SUBSET flags
// A when A's literal-sensitive statement list is an ordered subsequence of B's
// Distinct input literals (including continuation implement vs plan) stay distinct.
// and agents(A) ⊆ agents(B)                          -> FAIL
// Exit status 1 on any FAIL.
"use strict";
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const { createHash } = require("node:crypto");
const path = require("node:path");
const { pathToFileURL } = require("node:url");

const [repo, masterRev, allowPath, ...stems] = process.argv.slice(2);
const ts = require(path.resolve(repo, "web/node_modules/typescript"));
const amendmentEntries = JSON.parse(fs.readFileSync(allowPath, "utf8"));
const allow = new Map();
for (const entry of amendmentEntries) {
  if (typeof entry.reason !== "string" || !entry.reason.trim())
    throw new Error(`Amendment requires a non-empty reason: ${entry.title}`);
  const key = `${entry.stem}\0${entry.title}`;
  if (allow.has(key)) throw new Error(`Duplicate amendment: ${entry.title}`);
  allow.set(key, entry);
}
const inventory = JSON.parse(
  fs.readFileSync(
    path.join(path.dirname(allowPath), "e2e-browser-inventory.json"),
    "utf8",
  ),
);
// Fixture renames introduced by the restructuring (master name -> branch name).
const RENAMES = { restartableBackend: "backend" };
const AGENTS = ["claude", "codex", "copilot", "pi", "opencode"];
const LOCATORS = new Set([
  "locator",
  "filter",
  "first",
  "last",
  "nth",
  "getByRole",
  "getByText",
  "getByLabel",
  "getByPlaceholder",
  "getByAltText",
  "getByTitle",
  "getByTestId",
]);
const QUERIES = new Set([
  "textContent",
  "innerText",
  "count",
  "getAttribute",
  "isVisible",
  "isChecked",
  "inputValue",
]);
const PURE_ARRAY_METHODS = new Set([
  "find",
  "filter",
  "map",
  "some",
  "every",
  "includes",
  "indexOf",
  "slice",
]);
const MATCHERS = new Set([
  "toBe",
  "toEqual",
  "toStrictEqual",
  "toBeDefined",
  "toBeUndefined",
  "toBeNull",
  "toBeTruthy",
  "toBeFalsy",
  "toBeVisible",
  "toBeHidden",
  "toBeChecked",
  "toContain",
  "toContainText",
  "toHaveText",
  "toHaveCount",
  "toHaveAttribute",
  "toHaveValue",
  "toBeGreaterThan",
  "toBeLessThan",
  "toBeGreaterThanOrEqual",
  "toBeLessThanOrEqual",
  "toMatch",
]);
const hash = (value) => createHash("sha256").update(value).digest("hex");

function source(rel, rev) {
  rev ??= process.env.CYDO_FIDELITY_REV;
  if (!rev) {
    const p = path.join(repo, rel);
    return fs.existsSync(p) ? fs.readFileSync(p, "utf8") : null;
  }
  try {
    return execFileSync("git", ["-C", repo, "show", `${rev}:${rel}`], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
  } catch (error) {
    const entry = execFileSync(
      "git",
      ["-C", repo, "ls-tree", "--full-tree", rev, "--", rel],
      { encoding: "utf8" },
    );
    if (entry) throw error;
    return null;
  }
}

const defaultAgentPath = "tests/default-agent.json";
const defaultAgentSource = source(defaultAgentPath);
const auditedRevision = process.env.CYDO_FIDELITY_REV;
if (defaultAgentSource === null && !auditedRevision)
  throw new Error(`Missing ${defaultAgentPath} in the checkout`);
if (defaultAgentSource === null)
  console.log(
    `Using historical Claude default because ${defaultAgentPath} is absent at ${auditedRevision}`,
  );
const defaultTestAgent =
  defaultAgentSource === null ? "claude" : JSON.parse(defaultAgentSource);
if (!AGENTS.includes(defaultTestAgent))
  throw new Error(
    `Invalid default test agent in ${defaultAgentPath}: ${defaultTestAgent}`,
  );

// Preserve syntactic structure, including the presence of a return expression.
// SyntaxList separators and optional statement terminators are formatting.
function syntax(node, sf = node.getSourceFile()) {
  if (ts.isIdentifier(node))
    return [node.kind, RENAMES[node.text] ?? node.text];
  if (ts.isStringLiteral(node) || ts.isNumericLiteral(node))
    return [node.kind, node.text];
  const parsed = node.getChildren(sf);
  const children = parsed.filter(
    (child) =>
      (child.kind !== ts.SyntaxKind.SemicolonToken ||
        ts.isForStatement(node)) &&
      !(
        node.kind === ts.SyntaxKind.SyntaxList &&
        child.kind === ts.SyntaxKind.CommaToken
      ) &&
      child.kind !== ts.SyntaxKind.ExportKeyword &&
      !(
        child.kind === ts.SyntaxKind.SyntaxList &&
        child
          .getChildren(sf)
          .every((token) => token.kind === ts.SyntaxKind.ExportKeyword)
      ),
  );
  return parsed.length
    ? [node.kind, children.map((child) => syntax(child, sf))]
    : [node.kind, node.getText(sf)];
}

function fingerprint(node) {
  return JSON.stringify(syntax(node));
}

// A virtual declaration keeps Playwright binding resolution independent of
// whether the historical checkout has the Playwright package installed.
const PLAYWRIGHT_DECL = "/tree/node_modules/@playwright/test/index.d.ts";

function project(rev, roots) {
  const options = {
    noLib: true,
    types: [],
    moduleResolution: ts.ModuleResolutionKind.Node10,
  };
  const files = new Map();
  const read = (file) => {
    if (file === PLAYWRIGHT_DECL)
      return "export declare const test: unknown, expect: unknown;";
    const rel = path.posix.relative("/tree", file);
    if (rel.startsWith("../")) return null;
    if (!files.has(file)) files.set(file, source(rel, rev));
    return files.get(file);
  };
  const host = {
    ...ts.createCompilerHost(options),
    getCurrentDirectory: () => "/tree",
    directoryExists: (dir) => dir.startsWith("/tree"),
    fileExists: (file) => read(file) !== null,
    readFile: (file) => read(file) ?? undefined,
    getSourceFile: (file) => {
      const text = read(file);
      if (text === null) return;
      const sf = ts.createSourceFile(file, text, ts.ScriptTarget.Latest, true);
      if (sf.parseDiagnostics.length)
        throw new Error(
          `Parse error in ${file}: ${sf.parseDiagnostics[0].messageText}`,
        );
      return sf;
    },
  };
  const program = ts.createProgram(
    roots.map((file) => "/tree/" + file),
    options,
    host,
  );
  const checker = program.getTypeChecker();
  return {
    file: (file) => program.getSourceFile("/tree/" + file),
    declaration(node) {
      const symbol = checker.getSymbolAtLocation(node);
      if (!symbol) return undefined;
      const target =
        symbol.flags & ts.SymbolFlags.Alias
          ? checker.getAliasedSymbol(symbol)
          : symbol;
      return (
        target.valueDeclaration ??
        target.declarations?.[0] ??
        symbol.declarations?.[0]
      );
    },
  };
}

function importBindings(sf) {
  return sf.statements.flatMap((node) => {
    if (!ts.isImportDeclaration(node)) return [];
    const clause = node.importClause;
    const mod = node.moduleSpecifier.text;
    if (!clause) return [{ local: "", imported: "", mod }];
    const bindings = clause.namedBindings;
    return [
      ...(clause.name
        ? [{ local: clause.name.text, imported: "default", mod }]
        : []),
      ...(bindings && ts.isNamespaceImport(bindings)
        ? [{ local: bindings.name.text, imported: "*", mod }]
        : (bindings?.elements ?? []).map((binding) => ({
            local: binding.name.text,
            imported: (binding.propertyName ?? binding.name).text,
            mod,
          }))),
    ];
  });
}

function importOrigin(mod, stem) {
  if (mod === "./fixtures") return "fixtures";
  if (mod === "./test-config" || mod === "../lib/config") return "test-config";
  if (
    ["ask-answer", "project-memory"].includes(stem) &&
    [`./${stem}-helpers`, `../harness-ui/${stem}-helpers`].includes(mod)
  )
    return stem;
  return mod.replace(/^node:/, "");
}

function checkImports(master, branch, stem) {
  const imports = new Map(
    importBindings(master).map((binding) => [binding.local, binding]),
  );
  const extracted = new Set(
    master.statements.flatMap((node) =>
      node.name && ts.isIdentifier(node.name) ? [node.name.text] : [],
    ),
  );
  for (const { local, imported, mod } of importBindings(branch)) {
    const origin = importOrigin(mod, stem);
    const old = imports.get(local);
    if (
      old &&
      old.imported === imported &&
      importOrigin(old.mod, stem) === origin
    )
      continue;
    if (
      origin === stem &&
      local === imported &&
      (extracted.has(local) ||
        (stem === "ask-answer" && local === "observeSelectionHistory"))
    )
      continue;
    // Resume replaced its spec-local backend fixture with the shared fixture.
    if (
      stem === "resume" &&
      origin === "fixtures" &&
      ((local === "test" && imported === "test") ||
        (local === "expect" && imported === "expect"))
    )
      continue;
    fail(
      `IMPORT ${branch.fileName}: ${local} binds to ${imported} from ${mod}`,
    );
  }
}

function callable(declaration) {
  if (ts.isFunctionDeclaration(declaration)) return declaration;
  if (
    ts.isVariableDeclaration(declaration) &&
    declaration.initializer &&
    (ts.isArrowFunction(declaration.initializer) ||
      ts.isFunctionExpression(declaration.initializer))
  )
    return declaration.initializer;
}

function member(node) {
  if (ts.isPropertyAccessExpression(node)) return node.name.text;
  if (
    ts.isElementAccessExpression(node) &&
    ts.isStringLiteral(node.argumentExpression)
  )
    return node.argumentExpression.text;
}

function playwrightBinding(node, project, seen = new Set()) {
  if (ts.isParenthesizedExpression(node))
    return playwrightBinding(node.expression, project, seen);
  if (ts.isCallExpression(node)) {
    return (
      member(node.expression) === "extend" &&
      playwrightBinding(node.expression.expression, project, seen)
    );
  }
  if (ts.isPropertyAccessExpression(node) || ts.isElementAccessExpression(node))
    return playwrightBinding(node.expression, project, seen);
  if (!ts.isIdentifier(node)) return false;
  const declaration = project.declaration(node);
  if (!declaration || seen.has(declaration)) return false;
  seen.add(declaration);
  if (declaration.getSourceFile().fileName === PLAYWRIGHT_DECL)
    return declaration.name?.text === "test";
  if (ts.isImportSpecifier(declaration)) {
    const mod = declaration.parent.parent.parent.moduleSpecifier.text;
    return (
      mod === "@playwright/test" &&
      (declaration.propertyName ?? declaration.name).text === "test"
    );
  }
  return (
    ts.isVariableDeclaration(declaration) &&
    !!declaration.initializer &&
    playwrightBinding(declaration.initializer, project, seen)
  );
}

function optionsShape(node, omitTags) {
  if (!node) return null;
  if (!ts.isObjectLiteralExpression(node) || !omitTags)
    return fingerprint(node);
  const remaining = node.properties.filter((p) => p.name?.text !== "tag");
  return remaining.length ? JSON.stringify(remaining.map(fingerprint)) : null;
}

function tagsOf(node) {
  if (!node || !ts.isObjectLiteralExpression(node)) return [];
  const tags = node.properties.filter(
    (property) => property.name?.text === "tag",
  );
  if (tags.length > 1)
    throw new Error(
      `Duplicate tag properties in ${node.getSourceFile().fileName}: ${node.getText()}`,
    );
  const [tag] = tags;
  if (!tag) return [];
  if (!ts.isPropertyAssignment(tag))
    throw new Error(`Expected a tag property assignment: ${tag.getText()}`);
  const values = ts.isArrayLiteralExpression(tag.initializer)
    ? tag.initializer.elements
    : [tag.initializer];
  return values
    .map((v) => (ts.isStringLiteral(v) ? v.text : fingerprint(v)))
    .sort();
}

function registrations(sf, project) {
  const found = [];
  const visit = (n) => {
    if (
      ts.isCallExpression(n) &&
      playwrightBinding(n.expression, project) &&
      (ts.isIdentifier(n.expression) ||
        ["only", "skip", "fixme", "fail"].includes(member(n.expression)))
    ) {
      const fn = n.arguments.at(-1);
      if (
        ![2, 3].includes(n.arguments.length) ||
        !ts.isStringLiteralLike(n.arguments[0]) ||
        !(ts.isArrowFunction(fn) || ts.isFunctionExpression(fn)) ||
        !ts.isBlock(fn.body)
      ) {
        fail(
          `FORM ${sf.fileName}: unsupported Playwright registration at ${sf.getLineAndCharacterOfPosition(n.getStart()).line + 1}`,
        );
        return;
      }
      const opts = n.arguments.length === 3 ? n.arguments[1] : undefined;
      found.push({
        title: n.arguments[0].text,
        runner: fingerprint(n.expression),
        signature: JSON.stringify(
          fn
            .getChildren(sf)
            .filter((node) => node !== fn.body)
            .map((node) => syntax(node, sf)),
        ),
        line: sf.getLineAndCharacterOfPosition(n.getStart()).line + 1,
        tags: tagsOf(opts),
        opts,
        call: n,
        seq: fn.body.statements.map(fingerprint),
        node: fn.body,
        body: fingerprint(fn.body),
      });
      return;
    }
    ts.forEachChild(n, visit);
  };
  visit(sf);
  return found;
}

function context(sf, regs) {
  const calls = new Set(regs.map((r) => r.call));
  return sf.statements.filter(
    (statement) =>
      !(ts.isExpressionStatement(statement) && calls.has(statement.expression)),
  );
}

function sourceText(node) {
  return node.getFullText();
}

// Keep registration positions here and compare their contents separately
// using the current or historical source for each registration.
function orderedContext(sf, regs) {
  const titles = new Map(regs.map((r) => [r.call, r.title]));
  return sf.statements.map((statement) =>
    ts.isExpressionStatement(statement) && titles.has(statement.expression)
      ? { registration: titles.get(statement.expression) }
      : sourceText(statement),
  );
}

function checkContext(master, branch, expected, file) {
  const actual = branch.map(fingerprint);
  const reviewed = expected.map((entry) =>
    typeof entry === "number"
      ? master[entry] && hash(fingerprint(master[entry]))
      : entry.sha256,
  );
  if (JSON.stringify(actual.map(hash)) !== JSON.stringify(reviewed))
    fail(
      `CONTEXT ${file}: spec-local setup differs from the reviewed master projection`,
    );
}

function within(node, scope) {
  return (
    node.getSourceFile() === scope.getSourceFile() &&
    node.pos >= scope.pos &&
    node.end <= scope.end
  );
}

function helperReferences(node, project, ignored = new Set()) {
  const result = new Map();
  function visit(current) {
    if (ignored.has(current)) return;
    if (ts.isIdentifier(current)) {
      const target = project.declaration(current);
      if (
        target &&
        !within(target, node) &&
        (callable(target)?.body ||
          ts.isClassLike(target) ||
          ts.isEnumDeclaration(target) ||
          ts.isEnumMember(target) ||
          ts.isModuleDeclaration(target) ||
          (ts.isVariableDeclaration(target) && target.initializer) ||
          (ts.isPropertyDeclaration(target) && target.initializer))
      ) {
        const values = result.get(current.text) ?? new Set();
        values.add(target);
        result.set(current.text, values);
      }
    }
    ts.forEachChild(current, visit);
  }
  visit(node);
  return result;
}

function dependencies(nodes, project) {
  const found = new Set();
  function visit(node) {
    for (const bindings of helperReferences(node, project).values()) {
      for (const declaration of bindings) {
        if (found.has(declaration)) continue;
        found.add(declaration);
        visit(declaration);
      }
    }
  }
  for (const node of nodes) visit(node);
  return [...found];
}

function declarationKey(declaration) {
  return (
    declaration.getSourceFile().fileName.replace(/^\/tree\//, "") +
    ":" +
    declaration.name.getText()
  );
}

function amendmentFingerprint(statements, positions, project) {
  return hash(
    JSON.stringify([
      statements.map((statement, index) => [
        positions[index],
        fingerprint(statement),
      ]),
      dependencies(statements, project)
        .map((node) => [declarationKey(node), fingerprint(node)])
        .sort(),
    ]),
  );
}

function validAmendment(statements, project, approvedHelpers) {
  const declared = new Map();
  const used = new Set();
  let references = used;
  function unwrap(node) {
    return ts.isAwaitExpression(node) || ts.isParenthesizedExpression(node)
      ? unwrap(node.expression)
      : node;
  }
  function observerFactory(node) {
    if (!node) return false;
    const call = unwrap(node);
    if (!ts.isCallExpression(call) || !ts.isIdentifier(call.expression))
      return false;
    const declaration = project.declaration(call.expression);
    return (
      declaration &&
      approvedHelpers.observers?.[declarationKey(declaration)] ===
        hash(fingerprint(declaration))
    );
  }
  function pinnedLocator(node) {
    if (!ts.isIdentifier(node)) return false;
    const declaration = project.declaration(node);
    return (
      declaration &&
      approvedHelpers.locators?.[declarationKey(declaration)] ===
        hash(fingerprint(declaration))
    );
  }
  function locator(node) {
    node = unwrap(node);
    if (ts.isIdentifier(node)) {
      const declaration = project.declaration(node);
      return declared.has(declaration) && locator(declaration.initializer);
    }
    if (!ts.isCallExpression(node)) return false;
    if (pinnedLocator(node.expression)) return true;
    if (!ts.isPropertyAccessExpression(node.expression)) return false;
    const { expression: receiver, name } = node.expression;
    return (
      LOCATORS.has(name.text) &&
      ((ts.isIdentifier(receiver) &&
        receiver.text === "page" &&
        (name.text === "locator" || name.text.startsWith("getBy"))) ||
        locator(receiver))
    );
  }
  function observerCall(node) {
    const call = unwrap(node);
    if (observerFactory(call))
      return call.arguments.every(
        (arg) => (ts.isIdentifier(arg) && arg.text === "page") || pure(arg),
      );
    if (
      !ts.isCallExpression(call) ||
      !ts.isPropertyAccessExpression(call.expression)
    )
      return false;
    const { expression: receiver, name } = call.expression;
    if (name.text !== "returnedFrom" || !ts.isIdentifier(receiver))
      return false;
    const declaration = project.declaration(receiver);
    return (
      declared.has(declaration) &&
      observerFactory(declaration.initializer) &&
      pure(receiver) &&
      call.arguments.every(pure)
    );
  }
  function pure(node) {
    node = unwrap(node);
    if (ts.isIdentifier(node)) {
      if (["test", "page", "mouse", "keyboard"].includes(node.text))
        return false;
      const declaration = project.declaration(node);
      if (declared.has(declaration)) references.add(declaration);
      return true;
    }
    if (
      ts.isLiteralExpression(node) ||
      [
        ts.SyntaxKind.TrueKeyword,
        ts.SyntaxKind.FalseKeyword,
        ts.SyntaxKind.NullKeyword,
      ].includes(node.kind)
    )
      return true;
    if (ts.isPropertyAccessExpression(node))
      return (
        !["mouse", "keyboard", "evaluate"].includes(node.name.text) &&
        pure(node.expression)
      );
    if (ts.isElementAccessExpression(node))
      return pure(node.expression) && pure(node.argumentExpression);
    if (ts.isArrayLiteralExpression(node)) return node.elements.every(pure);
    if (ts.isObjectLiteralExpression(node))
      return node.properties.every(
        (property) =>
          ts.isPropertyAssignment(property) &&
          !ts.isComputedPropertyName(property.name) &&
          pure(property.initializer),
      );
    if (ts.isArrowFunction(node))
      return (
        node.parameters.every(
          (parameter) =>
            ts.isIdentifier(parameter.name) && !parameter.initializer,
        ) &&
        !ts.isBlock(node.body) &&
        pure(node.body)
      );
    if (ts.isConditionalExpression(node))
      return (
        pure(node.condition) && pure(node.whenTrue) && pure(node.whenFalse)
      );
    if (ts.isPrefixUnaryExpression(node))
      return (
        node.operator === ts.SyntaxKind.ExclamationToken && pure(node.operand)
      );
    if (ts.isBinaryExpression(node))
      return (
        [
          "===",
          "!==",
          "==",
          "!=",
          "&&",
          "||",
          "??",
          "+",
          "-",
          "<",
          ">",
          "<=",
          ">=",
        ].includes(node.operatorToken.getText()) &&
        pure(node.left) &&
        pure(node.right)
      );
    if (!ts.isCallExpression(node)) return false;
    if (observerCall(node)) return true;
    const callee = node.expression;
    const paneLocator = pinnedLocator(callee);
    if (
      !node.arguments.every(
        (argument) =>
          (paneLocator &&
            ts.isIdentifier(argument) &&
            argument.text === "page") ||
          pure(argument),
      )
    )
      return false;
    if (paneLocator) return true;
    if (!ts.isPropertyAccessExpression(callee)) return false;
    const receiver = callee.expression;
    const name = callee.name.text;
    if (LOCATORS.has(name))
      return (
        locator(node) &&
        ((ts.isIdentifier(receiver) && receiver.text === "page") ||
          pure(receiver))
      );
    if (QUERIES.has(name)) return locator(receiver) && pure(receiver);
    return PURE_ARRAY_METHODS.has(name) && pure(receiver);
  }

  function isExpect(node) {
    if (!ts.isIdentifier(node)) return false;
    const declaration = project.declaration(node);
    return (
      declaration?.getSourceFile().fileName === PLAYWRIGHT_DECL &&
      declaration.name?.text === "expect"
    );
  }
  function assertion(node) {
    node = unwrap(node);
    if (
      !ts.isCallExpression(node) ||
      !ts.isPropertyAccessExpression(node.expression) ||
      !MATCHERS.has(node.expression.name.text) ||
      !node.arguments.every(pure)
    )
      return false;
    let receiver = node.expression.expression;
    if (ts.isPropertyAccessExpression(receiver) && receiver.name.text === "not")
      receiver = receiver.expression;
    if (!ts.isCallExpression(receiver) || !receiver.arguments.length)
      return false;
    const fn = receiver.expression;
    if (isExpect(fn)) {
      // The pinned pane locator accepts the existing page parameter.
      return receiver.arguments.every(pure);
    }
    return (
      ts.isPropertyAccessExpression(fn) &&
      fn.name.text === "poll" &&
      isExpect(fn.expression) &&
      receiver.arguments.every(pure)
    );
  }
  let assertions = 0;
  for (const statement of statements) {
    if (
      ts.isVariableStatement(statement) &&
      statement.declarationList.flags & ts.NodeFlags.Const
    ) {
      for (const declaration of statement.declarationList.declarations) {
        if (!ts.isIdentifier(declaration.name) || !declaration.initializer)
          return false;
        references = new Set();
        if (!pure(declaration.initializer)) return false;
        declared.set(declaration, references);
        references = used;
      }
    } else if (
      ts.isExpressionStatement(statement) &&
      assertion(statement.expression)
    ) {
      assertions++;
    } else if (
      !ts.isExpressionStatement(statement) ||
      !observerCall(statement.expression)
    ) {
      return false;
    }
  }
  for (const declaration of used)
    for (const dependency of declared.get(declaration)) used.add(dependency);
  return assertions > 0 && declared.size === used.size;
}

// Pinned master and owning port snapshots predate e2eSpecInputs. Their
// derivations do not expose the per-spec source list as an evaluated value.
const preExportRevisions = new Set([
  "52f0d38840520a2db771a09109ef3698c80bdcb4", // pinned master
  "f7b238847bad4059c5e3cd7e1e8e0ff2e327b22f", // basic-flow and subtask-result
  "86673249ba5a8b2ea5ebb7df0e5256779b3a6bd7", // Ask/Answer harness
  "692ea2f6e2ccee5fb6180612d17a450aa72efc69", // Ask/Answer UI
  "05cb8a430a12c25426abf19b8cf13dc3d552175d", // continuation
  "d6082fce0833e0a15f983f79e47dd9464882dd01", // resume
  "50f77cc0d5844898c2e9515ec1388262cd1ea1ff", // session lifecycle
  "7d9146ef98c4b2074c394e313e354771251bf3ba", // fd leak
  "122e77b2bad33ce83267224e9c919579924f0261", // project memory
]);

function evaluateSpecInputs(rev) {
  const root = fs.realpathSync(repo);
  const flake = pathToFileURL(root);
  if (rev) {
    const commit = execFileSync(
      "git",
      ["rev-parse", "--verify", rev + "^{commit}"],
      {
        cwd: root,
        encoding: "utf8",
      },
    ).trim();
    if (preExportRevisions.has(commit)) {
      console.log(
        `SKIP input map at ${commit}: revision predates e2eSpecInputs export`,
      );
      return null;
    }
    flake.searchParams.set("rev", commit);
  }
  const ref = `git+${flake.href}#legacyPackages.x86_64-linux.e2eSpecInputs`;
  try {
    const inputs = JSON.parse(
      execFileSync(
        "nix",
        [
          "--extra-experimental-features",
          "nix-command flakes",
          "eval",
          "--json",
          ref,
        ],
        { cwd: root, encoding: "utf8" },
      ),
    );
    if (
      !inputs ||
      typeof inputs !== "object" ||
      Array.isArray(inputs) ||
      !Object.values(inputs).every(
        (files) =>
          Array.isArray(files) &&
          files.every((file) => typeof file === "string"),
      )
    )
      throw new Error("Expected an attribute set of input path lists");
    return inputs;
  } catch (error) {
    throw new Error(
      `Cannot evaluate spec inputs from ${ref}: ${error.message}`,
    );
  }
}

const branchSpecInputs = evaluateSpecInputs(process.env.CYDO_FIDELITY_REV);
const masterSpecInputs = evaluateSpecInputs(masterRev);
let currentSpecInputs;

function specInputs(inputs, file) {
  return (inputs[file.replace(/^tests\//, "")] ?? []).map(
    (file) => "tests/" + file,
  );
}

function checkSpecInputs(file, original, currentRev) {
  if (branchSpecInputs === null) return;
  const legacy = original.startsWith("tests/e2e/");
  const actual = specInputs(branchSpecInputs, file);
  const required = new Set(
    currentRev
      ? specInputs((currentSpecInputs ??= evaluateSpecInputs(currentRev)), file)
      : [
          ...(masterSpecInputs === null
            ? []
            : specInputs(masterSpecInputs, original)),
          ...(inventory.specInputs?.[file] ?? []),
        ],
  );
  for (const input of actual) {
    if (!required.delete(input))
      fail(`INPUT ${file}: unreviewed input ${input}`);
    const text = source(input);
    const fromMaster = currentRev
      ? source(input, currentRev)
      : source(
          legacy ? input.replace(/^tests\/harness-ui\//, "tests/e2e/") : input,
          masterRev,
        );
    if (
      text === null ||
      (text !== fromMaster &&
        (currentRev || inventory.inputHashes?.[input] !== hash(text)))
    )
      fail(`INPUT ${file}: ${input} differs from master or its approved hash`);
  }
  for (const input of required) fail(`INPUT ${file}: missing ${input}`);
}

function agentsFor(dir, tags) {
  if (dir === "ui") return [defaultTestAgent];
  let set = AGENTS;
  for (const t of tags) {
    const only = t.match(/^@(\w+)-only$/);
    const no = t.match(/^@no-(\w+)$/);
    if (only) set = set.filter((a) => a === only[1]);
    if (no) set = set.filter((a) => a !== no[1]);
  }
  return set;
}

// Ordered subsequence over statement token strings.
function isSubsequence(small, big) {
  let j = 0;
  for (const s of big) if (j < small.length && s === small[j]) j++;
  return j === small.length;
}

let failed = false;
let deviations = 0;
let subsets = 0;
const fail = (msg) => {
  failed = true;
  if (msg.startsWith("SUBSET ")) subsets++;
  else deviations++;
  console.log("FAIL " + msg);
};

for (const stem of stems) {
  const legacyPath = `tests/e2e/${stem}.spec.ts`;
  const masterPaths =
    source(legacyPath, masterRev) !== null
      ? [legacyPath]
      : ["harness-ui", "ui"]
          .map((dir) => `tests/${dir}/${stem}.spec.ts`)
          .filter((file) => source(file, masterRev) !== null);
  if (masterPaths.length !== 1)
    throw new Error(`Expected one master spec for ${stem}: ${masterPaths}`);
  const [masterPath] = masterPaths;
  const masterProject = project(masterRev, [masterPath]);
  const masterFile = masterProject.file(masterPath);
  if (!masterFile) throw new Error(`no master spec for ${stem}`);
  const masterRegs = registrations(masterFile, masterProject);
  const master = new Map(masterRegs.map((r) => [r.title, r]));
  const currentRev = inventory.currentMaster;
  const currentPaths =
    currentRev && masterPath === legacyPath
      ? ["harness-ui", "ui"]
          .map((dir) => `tests/${dir}/${stem}.spec.ts`)
          .filter((file) => source(file, currentRev) !== null)
      : [];
  const currentProject = currentPaths.length
    ? project(currentRev, currentPaths)
    : undefined;
  const additions = new Map();
  const currentContext = new Map();
  for (const file of currentPaths) {
    const sf = currentProject.file(file);
    const regs = registrations(sf, currentProject);
    const added = regs.filter((r) => !master.has(r.title));
    if (!added.length) continue;
    currentContext.set(file, orderedContext(sf, regs));
    for (const r of added) {
      additions.set(`${file.split("/")[1]}\0${r.title}`, r);
    }
  }

  const expectedFiles = inventory.stems[stem];
  if (!expectedFiles) throw new Error(`Missing browser inventory for ${stem}`);
  const scope = process.env.CYDO_FIDELITY_REV;
  const projected = inventory.revisions?.[scope]?.[stem] ?? expectedFiles;
  const paths = ["harness-ui", "ui"]
    .map((dir) => [dir, `tests/${dir}/${stem}.spec.ts`])
    .filter(([, file]) => source(file) !== null);
  const branchProject = project(
    undefined,
    paths.map(([, file]) => file),
  );
  const all = paths.flatMap(([dir, file]) => {
    const sf = branchProject.file(file);
    if (!currentContext.has(file)) checkImports(masterFile, sf, stem);
    checkSpecInputs(
      file,
      masterPath,
      currentContext.has(file) ? currentRev : undefined,
    );
    const regs = registrations(sf, branchProject);
    const expected = projected[dir];
    if (!expected) fail(`INVENTORY ${file}: unexpected spec`);
    else if (currentContext.has(file)) {
      if (
        JSON.stringify(orderedContext(sf, regs)) !==
        JSON.stringify(currentContext.get(file))
      )
        fail(
          `CONTEXT ${file}: spec-local setup or registration order differs from current master`,
        );
    } else if (expected.registrations.length > 0 || !expected.moved?.length)
      checkContext(
        context(masterFile, masterRegs),
        context(sf, regs),
        expected.context,
        file,
      );
    return regs.map((r) => ({ dir, ...r }));
  });
  const remaining = new Map(
    Object.entries(projected).flatMap(([dir, entry]) =>
      entry.registrations.map((registration) => [
        `${dir}\0${registration.title}`,
        registration,
      ]),
    ),
  );
  for (const r of all) {
    const key = `${r.dir}\0${r.title}`;
    const expected = remaining.get(key);
    if (!expected)
      fail(`INVENTORY ${stem}: unexpected or duplicate ${r.dir} "${r.title}"`);
    else if (JSON.stringify(r.tags) !== JSON.stringify(expected.tags))
      fail(`INVENTORY ${stem}: scope differs for ${r.dir} "${r.title}"`);
    r.amendmentRequired = expected?.amendment !== false;
    r.tagChange = expected?.tagChange;
    remaining.delete(key);
  }
  for (const key of additions.keys()) {
    const [dir, title] = key.split("\0");
    if (!projected[dir]?.registrations.some((r) => r.title === title))
      fail(
        `INVENTORY ${stem}: current master addition is unclassified ${dir} "${title}"`,
      );
  }
  for (const key of remaining.keys())
    fail(`INVENTORY ${stem}: missing ${key.replace("\0", " ")}`);
  for (const [dir, entry] of Object.entries(projected)) {
    const exists = paths.some(([actual]) => actual === dir);
    if (entry.registrations.length === 0 && entry.moved?.length) {
      if (exists) fail(`INVENTORY ${stem}: unexpected ${dir} spec after port`);
    } else if (!exists) {
      fail(`INVENTORY ${stem}: missing ${dir} spec`);
    }
  }

  console.log(`== ${stem}: ${all.length} browser registrations`);
  for (const r of all) {
    const where = `${stem} ${r.dir}:L${r.line} "${r.title}"`;
    const added = additions.get(`${r.dir}\0${r.title}`);
    if (added) {
      if (sourceText(r.call.parent) !== sourceText(added.call.parent))
        fail(`EDITED ${where}: current master addition must stay verbatim`);
      else console.log(`ok   VERBATIM ${where}`);
      continue;
    }
    const m = master.get(r.title);
    if (!m) {
      fail(`NEW ${where}`);
      continue;
    }
    if (r.runner !== m.runner || r.signature !== m.signature)
      fail(
        `EDITED ${where}: registration or callback signature differs from master`,
      );
    if (
      r.tagChange &&
      (!r.tagChange.reason?.trim() ||
        r.tags.length !== 1 ||
        m.tags.length !== 1 ||
        m.tags[0] !== r.tagChange.from)
    )
      fail(
        `OPTIONS ${where}: tag change does not match master or lacks a reason`,
      );
    if (
      optionsShape(r.opts, Boolean(r.tagChange)) !==
      optionsShape(m.opts, r.dir === "ui" || Boolean(r.tagChange))
    )
      fail(`OPTIONS ${where}: registration options differ from master`);
    if (r.body === m.body) {
      if (r.amendmentRequired && allow.has(`${stem}\0${r.title}`))
        fail(`EDITED ${where}: required amendment is missing`);
      else console.log(`ok   VERBATIM ${where}`);
      continue;
    }
    const ms = m.seq;
    const rs = r.seq;
    if (isSubsequence(ms, rs)) {
      const inserted = [];
      const positions = [];
      let j = 0;
      rs.forEach((s, i) => {
        if (j < ms.length && s === ms[j]) j++;
        else {
          inserted.push(r.node.statements[i]);
          positions.push([j - 1, ms[j - 1] ?? null]);
        }
      });
      const entry = allow.get(`${stem}\0${r.title}`);
      if (!entry) {
        fail(
          `AMENDED-NOT-ALLOWLISTED ${where} (+${inserted.length} statements)`,
        );
      } else {
        const fingerprint = amendmentFingerprint(
          inserted,
          positions,
          branchProject,
        );
        if (entry.sha256 !== fingerprint)
          fail(`EDITED ${where}: amendment syntax hash ${fingerprint}`);
        else if (
          !validAmendment(
            inserted,
            branchProject,
            inventory.amendmentHelpers ?? {},
          )
        )
          fail(`EDITED ${where}: inserted statements are not read-only`);
        else {
          r.approvedStatements = new Set(inserted);
          console.log(
            `ok   AMENDED ${where} (+${inserted.length} read-only statements)`,
          );
        }
      }
      continue;
    }
    fail(`EDITED ${where}`);
  }
  const compared = new Map();
  function compareCalls(from, to, ignored, baseline) {
    const text = baseline === masterProject ? fingerprint : sourceText;
    const expected = helperReferences(from, baseline);
    const actual = helperReferences(to, branchProject, ignored);
    for (const [name, currentBindings] of actual)
      for (const current of currentBindings) {
        const candidates = expected.get(name) ?? [];
        const currentText = text(current);
        const original = [...candidates].find(
          (declaration) => text(declaration) === currentText,
        );
        if (original && compared.get(current) === original) continue;
        compared.set(current, original ?? null);
        if (
          baseline === masterProject &&
          Object.hasOwn(inventory.helperHashes ?? {}, declarationKey(current))
        ) {
          for (const declaration of [
            current,
            ...dependencies([current], branchProject),
          ]) {
            const key = declarationKey(declaration);
            if (inventory.helperHashes[key] !== hash(fingerprint(declaration)))
              fail(
                `HELPER ${stem}: ${key} differs from its approved hash (actual ${hash(fingerprint(declaration))})`,
              );
          }
          continue;
        }
        if (!original) {
          fail(
            `HELPER ${stem}: ${name} differs from master (${current.getSourceFile().fileName})`,
          );
        } else compareCalls(original, current, undefined, baseline);
      }
    for (const name of expected.keys()) {
      if (!actual.has(name))
        fail(`HELPER ${stem}: ${name} no longer resolves to a function`);
    }
  }
  for (const r of all) {
    const added = additions.get(`${r.dir}\0${r.title}`);
    const m = added ?? master.get(r.title);
    if (m)
      compareCalls(
        m.node,
        r.node,
        r.approvedStatements,
        added ? currentProject : masterProject,
      );
  }
  // Rule (iii): no registration is a duplicate or subset of another.
  const abstracted = all.map((r) => ({
    ...r,
    agents: agentsFor(r.dir, r.tags),
  }));
  for (const a of abstracted)
    for (const b of abstracted) {
      if (a === b) continue;
      if (!a.agents.every((x) => b.agents.includes(x))) continue;
      if (isSubsequence(a.seq, b.seq))
        fail(
          `SUBSET ${stem} ${a.dir}:L${a.line} "${a.title}" [${a.agents}] ⊆ ${b.dir}:L${b.line} "${b.title}" [${b.agents}]`,
        );
    }
}
console.log(`Unlisted deviations: ${deviations}; subset pairs: ${subsets}`);
process.exit(failed ? 1 : 0);
