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
  unlinkSync,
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
    "tests/ui",
  ]) {
    mkdirSync(path.dirname(path.join(tmp, dir)), { recursive: true });
    cpSync(path.join(repo, dir), path.join(tmp, dir), { recursive: true });
  }
  symlinkSync(
    path.join(repo, "web/node_modules"),
    path.join(tmp, "web/node_modules"),
  );
  cpSync(
    path.join(repo, "tests/default-agent.json"),
    path.join(tmp, "tests/default-agent.json"),
  );
  const baseline = run();
  assert.equal(baseline.status, 0, baseline.stderr);
  const ledger = "docs/tools/e2e-locator-ledger.json";
  const entries = JSON.parse(readFileSync(path.join(tmp, ledger), "utf8"));
  const offlineMenu = entries.find(
    ({ ruling, coveredBy, registration }) =>
      ruling === "menu" &&
      registration === "offline assistant undo retains its prompt" &&
      coveredBy?.startsWith("tests/harness-ui/undo.spec.ts:"),
  );
  assert.ok(offlineMenu, "Missing current offline undo menu coverage");
  {
    for (const unrelated of [
      "tests/harness-ui/undo.spec.ts:12",
      "tests/harness-ui/undo-steering.spec.ts:13",
    ]) {
      change(
        ledger,
        (source) => {
          const entries = JSON.parse(source);
          entries.find(
            ({ registration, site }) =>
              registration === offlineMenu.registration &&
              site === offlineMenu.site,
          ).coveredBy = unrelated;
          return JSON.stringify(entries);
        },
        /Browser coverage is not a fidelity-checked registration/,
      );
    }
    change(
      "tests/harness-ui/undo.spec.ts",
      (source) =>
        source.replace("The preceding prompt will remain.", "Changed."),
      /Browser coverage is not a fidelity-checked registration/,
    );
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source.replace(
          /    \/\/ master undo\.spec\.ts:206\n.*?\.toHaveCount\(0\);\n/,
          "",
        ),
      /Unpaired undo\.spec\.ts:206 in offline assistant undo/,
    );
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source
          .replace(
            "const endedPreview = await previewUndo(client, tid, anchor);",
            "await previewUndo(client, tid, anchor);",
          )
          .replace(
            "assert.equal(endedPreview.canRevertFiles, false);",
            "assert.equal(livePreview.canRevertFiles, false);",
          ),
      /Invalid preview-file-capability substitution at undo\.spec\.ts:195/,
    );
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source.replace(
          "assert.equal(endedPreview.canRevertFiles, false);",
          "assert.equal(livePreview.canRevertFiles, false);",
        ),
      /Invalid preview-file-capability substitution at undo\.spec\.ts:195/,
    );
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source.replace('except: ["codex"]', 'except: ["codex", "copilot"]'),
      /Agent coverage narrowed for offline assistant undo/,
    );
    change(
      "tests/harness/undo-steering.test.ts",
      (source) => source.replace(".not.toBeVisible()", ".toHaveCount(0)"),
      /Invalid transcript-absence substitution/,
    );
  }
  {
    change(
      ledger,
      (source) => {
        const entries = JSON.parse(source);
        const entry = entries.find(
          ({ registration, site }) =>
            registration ===
              "all agents publish canonical boundary replacements without duplicate transcript messages" &&
            site === "fixtures.ts:104",
        );
        assert.ok(entry, "Missing cross-spec browser coverage fixture");
        assert.equal(entry.coveredBy, "tests/harness-ui/undo.spec.ts:12");
        entry.coveredBy =
          "tests/harness-ui/history-fork-boundaries.spec.ts:249";
        return JSON.stringify(entries);
      },
      /Browser coverage is not a fidelity-checked registration/,
    );
  }
  {
    const file = "tests/harness/undo-claude-live-middle.test.ts";
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source.replace(
          'import { harnessTest } from "../lib/harness";',
          `import { harnessTest as register } from "../lib/harness";
const harnessTest: typeof register = (title, options, body) => {
  register(title, options, async (context) => {
    await body(context).catch(() => {});
  });
};`,
        ),
      /Classified port must directly import harnessTest in offline assistant undo retains its prompt/,
    );

    for (const [stem, title] of [
      ["undo", "offline assistant undo retains its prompt"],
      [
        "undo-steering",
        "undo removes preceding queue-operation lines from steering message",
      ],
    ]) {
      change(
        `tests/harness/${stem}.test.ts`,
        (source) =>
          source.replace(
            "await confirmConversationUndo(client, tid, anchor);",
            "await confirmConversationUndo(client, tid, anchor);\n    return;",
          ),
        new RegExp(`Translated callback differs in ${title}`),
      );
    }
    change(
      audit,
      (source) =>
        source.replace(
          '"offline assistant undo retains its prompt": {',
          '"missing port fingerprint fixture": {',
        ),
      /Missing callback fingerprint for classified port offline assistant undo retains its prompt/,
    );

    change(
      "tests/lib/rendered-fixtures.ts",
      (source) =>
        source.replace(
          `return view.locator('[data-testid="assistant-text"]:visible', {\n    hasText: textOrRegex,\n  });`,
          `return view.locator('[data-testid="assistant-text"]', { hasText: textOrRegex }).first();`,
        ),
      /Translated import assistantText differs/,
    );
    change(
      file,
      (source) =>
        source.replace(
          "retrySocketAssertion(error, deadline);",
          "return true;",
        ),
      /Translated callback differs/,
    );
    change(
      file,
      (source) => source.replace("throw error;", "return true;"),
      /Translated helper retrySocketAssertion differs/,
    );
    change(
      file,
      (source) =>
        source.replace(
          "retrySocketAssertion(error, userDeadline);",
          "return true;",
        ),
      /Translated callback differs in non-Codex live idle undo/,
    );
    change(
      file,
      (source) =>
        source.replace(
          "retrySocketAssertion(error, deadline);\n        }",
          "retrySocketAssertion(error, deadline);\n        } finally { return true; }",
        ),
      /Translated callback differs/,
    );
    change(
      file,
      (source) =>
        source.replace(
          "const replayFrames = frames.slice(reconnectStart);",
          "if (frames.length) return true;\n      const replayFrames = frames.slice(reconnectStart);",
        ),
      /Translated callback differs/,
    );
    const count = "assert.equal(targetUsers.length, 1);";
    for (const replacement of [
      "",
      "assert.equal(targetUsers.length, 2);",
      `${count}\n          // master undo-claude-live-middle.spec.ts:248\n          ${count}`,
    ]) {
      change(
        file,
        (source) => source.replace(count, replacement),
        /Assertion chain differs for undo-claude-live-middle\.spec\.ts:248|Multiple Node assertions for undo-claude-live-middle\.spec\.ts:248/,
      );
    }
    change(
      file,
      (source) =>
        source.replace("{ hasText: targetPrompt }", "{ hasText: bootstrap }"),
      /Assertion chain differs for undo-claude-live-middle\.spec\.ts:284/,
    );
    change(
      file,
      (source) =>
        source.replace(
          "client.rawFrames as readonly any[]",
          "client.frames as readonly any[]",
        ),
      /Canonical socket source differs/,
    );
  }
  {
    assert.ok(
      entries.some(
        ({ site, ruling }) =>
          site === "undo-claude-live-middle.spec.ts:60" &&
          ruling === "transcript-text",
      ),
      "Missing transcript-text ledger fixture",
    );
    change(
      ledger,
      (source) => {
        const entries = JSON.parse(source);
        return JSON.stringify(
          entries.filter(
            (entry) =>
              entry.site !== "undo-claude-live-middle.spec.ts:60" ||
              entry.ruling !== "transcript-text",
          ),
        );
      },
      /Unaudited transcript text read/,
    );
  }
  // Recreate the pre-switch UI placement in the temporary fixture.
  const uiUndo = "tests/ui/undo.spec.ts";
  const uiLocation = `${uiUndo}:14`;
  const inventoryPath = path.join(tmp, "docs/tools/e2e-browser-inventory.json");
  const inventoryText = readFileSync(inventoryPath, "utf8");
  const ledgerPath = path.join(tmp, ledger);
  const ledgerText = readFileSync(ledgerPath, "utf8");
  const fixtureInventory = JSON.parse(inventoryText);
  fixtureInventory.stems.undo.ui = {
    registrations: [{ title: offlineMenu.registration, tags: [] }],
  };
  writeFileSync(
    path.join(tmp, uiUndo),
    execFileSync("git", ["show", `955f44298:${uiUndo}`], {
      cwd: repo,
      encoding: "utf8",
    }),
  );
  writeFileSync(inventoryPath, JSON.stringify(fixtureInventory));
  writeFileSync(
    ledgerPath,
    JSON.stringify(
      entries.map((entry) =>
        entry.registration === offlineMenu.registration && entry.coveredBy
          ? { ...entry, coveredBy: uiLocation }
          : entry,
      ),
    ),
  );
  try {
    const downgrade = run();
    assert.equal(downgrade.status, 0, downgrade.stderr);
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source.replace(
          "    await expect(assistantText(view, selected)).toHaveCount(0);\n",
          "",
        ),
      /Assertion chain differs for undo\.spec\.ts:206/,
    );
    change(
      "tests/harness/undo.test.ts",
      (source) =>
        source.replace(
          "await expect(assistantText(view, selected)).toHaveCount(0)",
          "await expect(assistantText(view, later)).toHaveCount(0)",
        ),
      /Assertion chain differs for undo\.spec\.ts:206/,
    );
    change(
      ledger,
      (source) =>
        JSON.stringify([
          ...JSON.parse(source),
          { ...offlineMenu, site: "undo.spec.ts:206", coveredBy: uiLocation },
        ]),
      /Browser coverage is not a fidelity-checked registration for undo\.spec\.ts:206/,
    );
  } finally {
    writeFileSync(inventoryPath, inventoryText);
    writeFileSync(ledgerPath, ledgerText);
    unlinkSync(path.join(tmp, uiUndo));
  }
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
