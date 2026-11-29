#!/usr/bin/env node
"use strict";

const { execFileSync, spawnSync } = require("node:child_process");
const {
  cpSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const assert = require("node:assert/strict");

const repo = path.resolve(__dirname, "../..");
const tmp = mkdtempSync(path.join(os.tmpdir(), "locator-audit-"));
const gitDir = execFileSync("git", ["rev-parse", "--absolute-git-dir"], {
  cwd: repo,
  encoding: "utf8",
}).trim();
const audit = "docs/tools/e2e-locator-audit.cjs";

function run() {
  const { status, stderr, error } = spawnSync(process.execPath, [audit], {
    cwd: tmp,
    env: { ...process.env, GIT_DIR: gitDir },
    encoding: "utf8",
  });
  if (error) throw error;
  return { status, stderr };
}

function change(file, transform, expected) {
  const target = path.join(tmp, file);
  const original = readFileSync(target, "utf8");
  const changed = transform(original);
  assert.notEqual(changed, original, file);
  writeFileSync(target, changed);
  try {
    const { status, stderr } = run();
    assert.equal(status, expected ? 1 : 0, stderr);
    if (expected) assert.match(stderr, expected);
    console.log(`PASS ${expected ?? "valid aliased call"}`);
  } finally {
    writeFileSync(target, original);
  }
}

const memory = "tests/backend/project-memory.test.ts";
const basicFlow = "tests/harness/basic-flow.test.ts";
const askAnswer = "tests/backend/ask-answer.test.ts";
const beforeBasicFlowAssertion = (source, assertion) =>
  source.replace(
    "  // master basic-flow.spec.ts:49\n",
    `  ${assertion}\n  // master basic-flow.spec.ts:49\n`,
  );
const alias = (source) =>
  source
    .replace(
      "import { expect, rescope }",
      "import { expect, rescope as waive }",
    )
    .replaceAll("rescope(", "waive(");
const extra =
  'waive(taskView(client, tid).activePane.locator(".extra:visible"), "memory-placeholder")';

try {
  for (const dir of [
    "docs/tools",
    "web/src",
    "tests/harness",
    "tests/backend",
    "tests/lib",
    "tests/harness-ui",
  ]) {
    mkdirSync(path.dirname(path.join(tmp, dir)), { recursive: true });
    cpSync(path.join(repo, dir), path.join(tmp, dir), { recursive: true });
  }
  symlinkSync(
    path.join(repo, "web/node_modules"),
    path.join(tmp, "web/node_modules"),
  );
  const baseline = run();
  assert.equal(baseline.status, 0, baseline.stderr);
  change(memory, alias);
  change(
    memory,
    (source) =>
      alias(source).replace(
        "    // rescope: V1 master project-memory.spec.ts:103",
        `    ${extra};\n    // rescope: V1 master project-memory.spec.ts:103`,
      ),
    /must be referenced exactly once/,
  );
  change(
    memory,
    (source) =>
      alias(source)
        .replace(
          "    await expect(\n      waive(",
          `    await expect(\n      (${extra}, waive(`,
        )
        .replace(
          "      ),\n    ).toBeVisible();",
          "      )),\n    ).toBeVisible();",
        ),
    /Unauthorized V1 waiver.*expected one ledger id reference/,
  );
  change(
    "tests/harness/resume.test.ts",
    (source) =>
      source.replace(
        '    await waitForSidebarTask(welcome, "mcp-ready");\n',
        "",
      ),
    /Unpaired resume\.spec\.ts:216 in MCP tools work after backend restart/,
  );
  change(
    memory,
    (source) =>
      source.replace(
        '      await expectSubtaskResult(client, tid, "context-check-failed");\n',
        "",
      ),
    /Unpaired project-memory\.spec\.ts:27 in task type with memory: false/,
  );
  change(
    basicFlow,
    (source) =>
      source.replace(
        '  // master basic-flow.spec.ts:49\n  await expect(view.locator(".message.user-message")).toBeVisible();',
        '  async function neverCalled() {\n    // master basic-flow.spec.ts:49\n    await expect(view.locator(".message.user-message")).toBeVisible();\n  }',
      ),
    /Unpaired basic-flow\.spec\.ts:49 in basic message and response/,
  );
  change(
    askAnswer,
    (source) =>
      source.replace(
        'toolResult(childView, "Ask")',
        'childView.locator(".tool-result-section")',
      ),
    /S1 requires a direct toolResult locator/,
  );
  change(
    askAnswer,
    (source) =>
      source.replace(
        '    // strengthen: S1 master ask-answer.spec.ts:1143\n    await expect(\n      toolResult(childView, "Ask").getByText("recovered-answer", {\n        exact: true,\n      }),\n    ).toBeVisible();\n',
        "",
      ),
    /Missing S1 witness/,
  );
  for (const assertion of [
    'await expect(view.locator(".task-bar:visible")).toBeVisible();',
    String.raw`await expect(view.locator(".task-bar:\\76 isible")).toBeVisible();`,
  ]) {
    change(
      basicFlow,
      (source) => beforeBasicFlowAssertion(source, assertion),
      /Untagged :visible assertion/,
    );
  }
  change(
    basicFlow,
    (source) =>
      source.replace(
        '  // master basic-flow.spec.ts:51\n  await expect(lastAssistantText(view, "OK")).toBeVisible();',
        '  // master basic-flow.spec.ts:51\n  await expect(lastAssistantText(view, "OK")).toBeVisible();\n  await expect(lastAssistantText(view, "OK")).toBeVisible();',
      ),
    /Untagged :visible assertion/,
  );
  for (const [spec, title] of [
    ["resume", "MCP tools work after backend restart"],
    [
      "resume",
      "Answer a restored child question before asking the child a follow-up",
    ],
    ["session-lifecycle", "sending message to stopped session auto-resumes it"],
    ["continuation", "keep_context continuation injects prompt template"],
  ]) {
    change(
      `tests/harness-ui/${spec}.spec.ts`,
      (source) => source.replace(`"${title}"`, `"unregistered: ${title}"`),
      /Missing browser mirror/,
    );
  }
} finally {
  rmSync(tmp, { recursive: true, force: true });
}
