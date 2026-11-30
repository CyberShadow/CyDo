const { execFileSync } = require("node:child_process");
const ts = require("../../web/node_modules/typescript");

const [
  master = "master",
  tip = "HEAD",
  baseline = "c07b29a6",
  original = "e2e-stage-4-pre-rebase-1",
] = process.argv.slice(2);

function isBrowserless(path) {
  return /^tests\/(?:harness|backend)\//.test(path);
}

function git(...args) {
  return execFileSync("git", args, {
    encoding: "utf8",
    maxBuffer: 16 * 1024 * 1024,
  });
}

function collect(revision) {
  const paths = git("ls-tree", "-r", "--name-only", revision, "tests")
    .trim()
    .split("\n")
    .filter((path) =>
      /^tests\/(?:e2e|harness-ui|ui|failure)\/.*\.spec\.ts$|^tests\/(?:harness|backend)\/.*\.test\.ts$/.test(
        path,
      ),
    );
  const titles = new Map();
  for (const path of paths) {
    const file = ts.createSourceFile(
      path,
      git("show", `${revision}:${path}`),
      ts.ScriptTarget.Latest,
      true,
    );
    function visit(node) {
      if (ts.isCallExpression(node)) {
        const callee = node.expression.getText(file);
        if (
          /^(?:test|\w+Test)(?:\.(?:only|skip|fixme))?$/.test(callee) &&
          node.arguments.length >= 2
        ) {
          const [title, callback] = node.arguments;
          if (ts.isStringLiteralLike(title)) {
            const locations = titles.get(title.text) ?? [];
            locations.push(path);
            titles.set(title.text, locations);
          } else if (
            !ts.isArrowFunction(title) &&
            (ts.isArrowFunction(callback) ||
              node.arguments.some(ts.isArrowFunction))
          ) {
            throw new Error(
              `Nonliteral test title in ${revision}:${path}: ${title.getText(file)}`,
            );
          }
        }
      }
      ts.forEachChild(node, visit);
    }
    visit(file);
  }
  return titles;
}

const former = collect(master);
const current = collect(tip);
if (process.env.CYDO_LIST_NEW_TITLES === "1") {
  const earlier = collect(baseline);
  for (const [title, paths] of former) {
    if (!earlier.has(title)) {
      console.log(
        `${paths.join(", ")}\t${title}\t${current.get(title)?.join(", ") ?? "missing"}`,
      );
    }
  }
  process.exit(0);
}

const retired = new Set([
  "draft persists across page reload",
  "codex tool call renders output content",
]);
const selectorGuard =
  "e2e specs do not use raw assistant text-content selector";
const guardReplacement =
  git(
    "ls-tree",
    "-r",
    "--name-only",
    tip,
    "tests/check-assistant-selectors.mjs",
  ).trim() &&
  /^\s*assistant-selector-guard =/m.test(git("show", `${tip}:flake.nix`));
if (guardReplacement) retired.add(selectorGuard);
const missing = [...former.keys()].filter(
  (title) => !current.has(title) && !retired.has(title),
);
const expectedPorts = [...collect(original)].filter(
  ([title, paths]) => former.has(title) && paths.some(isBrowserless),
);
const absentPorts = expectedPorts.filter(
  ([title]) => !current.get(title)?.some(isBrowserless),
);
const ports = [...former.keys()].filter((title) =>
  current.get(title)?.some(isBrowserless),
);
console.log(`Master titles: ${former.size}`);
console.log(`Rebased titles: ${current.size}`);
console.log(`Master titles in browserless specs: ${ports.length}`);
console.log(
  `Planned retirements: ${[...retired].filter((title) => former.has(title) && !current.has(title)).length}`,
);
console.log(`Missing titles: ${missing.length}`);
console.log(
  `Planned ports missing from browserless specs: ${absentPorts.length}`,
);
for (const title of missing)
  console.log(`  ${title} (${former.get(title).join(", ")})`);
for (const [title] of absentPorts) console.log(`  ${title}`);
process.exitCode = missing.length || absentPorts.length ? 1 : 0;
