import { readFileSync } from "node:fs";
import {
  type AgentType,
  test,
  expect,
  enterSession,
  sendMessage,
  killSession,
  responseTimeout,
  lastAssistantText,
  installCydoE2eBridge,
  parseShellThroughBridge,
} from "./fixtures";
import { toolCallForCommand } from "../harness-ui/semantic-shell-helpers";
import type { Locator, Page } from "@playwright/test";
import {
  deleteExport,
  exportHtml,
  installExportCdnRoutes,
  readExportCdnFixtures,
  type ExportCdnFixture,
  type ExportCdnFixtures,
  type ExportCdnRoutePolicy,
  type ExportCdnRouteState,
} from "./export-cdn-fixtures";

test.use({ serviceWorkers: "block" });

const JSDELIVR_HOST = "cdn.jsdelivr.net";
const UNPKG_HOST = "unpkg.com";
const ESM_HOST = "esm.sh";
const COMPOUND_COMMAND =
  "cd /tmp && python3 - <<'EOF'\nprint(1)\nEOF\ngit diff | cat";
const COMPOUND_HEADER = "cd /tmp && python3 - <<'EOF'\n";
const COMPOUND_BODY = "print(1)\n";
const COMPOUND_FOOTER = "EOF\ngit diff | cat";
const RICH_EXPORT_MARKER = "rich-export-marker";
const RUST_SOURCE = 'fn main() {\n    println!("rust-export-marker");\n}';
const MERMAID_SOURCE = "graph TD\n  Export[Export] --> Ready[Ready]";

type ExportDiagnostics = {
  console: Array<{ text: string; type: "error" | "warning" }>;
  failedRequests: Array<{ errorText: string | undefined; url: string }>;
  pageErrors: string[];
};

type ExportNavigation = {
  diagnostics: ExportDiagnostics;
  fixtures: ExportCdnFixtures;
  pageRequests: string[];
  routeState: ExportCdnRouteState;
};

type ExportAssets = {
  bash: readonly [ExportCdnFixture, ExportCdnFixture, ExportCdnFixture];
  python: readonly [ExportCdnFixture, ExportCdnFixture, ExportCdnFixture];
  core: ExportCdnFixture;
  mermaid: Readonly<{ jsdelivr: ExportCdnFixture; unpkg: ExportCdnFixture }>;
  runtime: readonly [ExportCdnFixture, ExportCdnFixture, ExportCdnFixture];
  shiki: Readonly<{ jsdelivr: ExportCdnFixture; unpkg: ExportCdnFixture }>;
};

async function createRichExport(
  page: Page,
  agentType: AgentType,
  outputPath: string,
): Promise<string> {
  await enterSession(page);
  await sendMessage(page, "semantic shell compound heredoc");
  await expect(
    toolCallForCommand(
      page,
      COMPOUND_COMMAND,
      /^(?:semantic-shell-script|shell-command-raw)$/,
    ),
  ).toBeVisible({ timeout: responseTimeout(agentType) });
  await expect(lastAssistantText(page, "Done.")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await sendMessage(page, "rich export rendering fixture");
  await expect(lastAssistantText(page, RICH_EXPORT_MARKER)).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  await killSession(page, agentType);
  const tid = await page
    .locator(".sidebar-item.active")
    .getAttribute("data-tid");
  expect(tid).toBeTruthy();
  exportHtml(tid!, outputPath);
  return tid!;
}

function recordExportDiagnostics(page: Page): ExportDiagnostics {
  const diagnostics: ExportDiagnostics = {
    console: [],
    failedRequests: [],
    pageErrors: [],
  };
  page.on("console", (message) => {
    const type = message.type();
    if (type === "error" || type === "warning") {
      diagnostics.console.push({ text: message.text(), type });
    }
  });
  page.on("pageerror", (error) => {
    diagnostics.pageErrors.push(`${error.name}: ${error.message}`);
  });
  page.on("requestfailed", (request) => {
    const url = request.url();
    if (new URL(url).protocol !== "https:") return;
    diagnostics.failedRequests.push({
      errorText: request.failure()?.errorText,
      url,
    });
  });
  return diagnostics;
}

async function navigateExport(
  page: Page,
  outputPath: string,
  policy: ExportCdnRoutePolicy,
): Promise<ExportNavigation> {
  const diagnostics = recordExportDiagnostics(page);
  const pageRequests: string[] = [];
  page.on("request", (request) => pageRequests.push(request.url()));
  await installCydoE2eBridge(page);
  const fixtures = readExportCdnFixtures();
  const routeState = await installExportCdnRoutes(page, fixtures, policy);
  await page.goto(`file://${outputPath}`);
  return { diagnostics, fixtures, pageRequests, routeState };
}

function fixtureFile(
  fixtures: ExportCdnFixtures,
  predicate: (file: string) => boolean,
  description: string,
): string {
  const files = [
    ...new Set(fixtures.records.map((record) => record.file)),
  ].filter(predicate);
  expect(files, `fixture has one ${description} file`).toHaveLength(1);
  return files[0]!;
}

function fixtureForHost(
  fixtures: ExportCdnFixtures,
  file: string,
  host: string,
): ExportCdnFixture {
  const records = fixtures.records.filter(
    (record) => record.file === file && new URL(record.url).hostname === host,
  );
  expect(records, `${file} has one ${host} candidate`).toHaveLength(1);
  return records[0]!;
}

function exportAssets(fixtures: ExportCdnFixtures): ExportAssets {
  const shikiFile = fixtureFile(
    fixtures,
    (file) =>
      file.startsWith("files/shiki@") && file.endsWith("/dist/bundle-web.mjs"),
    "Shiki root",
  );
  const mermaidFile = fixtureFile(
    fixtures,
    (file) =>
      file.startsWith("files/mermaid@") &&
      file.endsWith("/dist/mermaid.esm.min.mjs"),
    "Mermaid root",
  );
  const coreFile = fixtureFile(
    fixtures,
    (file) =>
      file.startsWith("files/@shikijs/core@") &&
      file.endsWith("/dist/index.mjs"),
    "Shiki core module",
  );
  const runtimeFile = "files/web-tree-sitter/web-tree-sitter.wasm";
  const bashFile = "files/tree-sitter-bash/tree-sitter-bash.wasm";
  const pythonFile = "files/tree-sitter-python/tree-sitter-python.wasm";

  return {
    bash: [
      fixtureForHost(fixtures, bashFile, JSDELIVR_HOST),
      fixtureForHost(fixtures, bashFile, UNPKG_HOST),
      fixtureForHost(fixtures, bashFile, ESM_HOST),
    ],
    python: [
      fixtureForHost(fixtures, pythonFile, JSDELIVR_HOST),
      fixtureForHost(fixtures, pythonFile, UNPKG_HOST),
      fixtureForHost(fixtures, pythonFile, ESM_HOST),
    ],
    core: fixtureForHost(fixtures, coreFile, JSDELIVR_HOST),
    mermaid: {
      jsdelivr: fixtureForHost(fixtures, mermaidFile, JSDELIVR_HOST),
      unpkg: fixtureForHost(fixtures, mermaidFile, UNPKG_HOST),
    },
    runtime: [
      fixtureForHost(fixtures, runtimeFile, JSDELIVR_HOST),
      fixtureForHost(fixtures, runtimeFile, UNPKG_HOST),
      fixtureForHost(fixtures, runtimeFile, ESM_HOST),
    ],
    shiki: {
      jsdelivr: fixtureForHost(fixtures, shikiFile, JSDELIVR_HOST),
      unpkg: fixtureForHost(fixtures, shikiFile, UNPKG_HOST),
    },
  };
}

function actionFor(
  routeState: ExportCdnRouteState,
  url: string,
): ExportCdnRouteState["actions"][number] {
  const actions = routeState.actions.filter((action) => action.url === url);
  expect(actions, `one action for ${url}`).toHaveLength(1);
  return actions[0]!;
}

function tamperActionFor(
  routeState: ExportCdnRouteState,
  url: string,
): Extract<ExportCdnRouteState["actions"][number], { action: "tamper" }> {
  const action = actionFor(routeState, url);
  if (action.action !== "tamper") {
    throw new Error(`expected tamper action for ${url}; got ${action.action}`);
  }
  return action;
}

function assertActionCorrespondence(routeState: ExportCdnRouteState): void {
  expect(routeState.actions).toHaveLength(routeState.requests.length);
  expect(routeState.actions.map((action) => action.url)).toEqual(
    routeState.requests,
  );
}

function expectCandidateAttempts(
  routeState: ExportCdnRouteState,
  candidates: readonly ExportCdnFixture[],
): void {
  const urls = candidates.map((candidate) => candidate.url);
  expect(routeState.requests.filter((url) => urls.includes(url))).toEqual(urls);
}

function expectNoUnknownHttps(routeState: ExportCdnRouteState): void {
  expect(routeState.unexpectedHttps).toEqual([]);
  expect(
    routeState.requests.every((url) =>
      routeState.actions.some((action) => action.url === url),
    ),
  ).toBe(true);
}

function assertNoPageErrors(diagnostics: ExportDiagnostics): void {
  expect(diagnostics.pageErrors).toEqual([]);
}

function expectedIntegrityDiagnostic(
  url: string,
  integrity: string,
): (diagnostic: ExportDiagnostics["console"][number]) => boolean {
  const digest = integrity.replace(/^sha384-/, "");
  return (diagnostic) =>
    diagnostic.type === "error" &&
    diagnostic.text.includes(url) &&
    diagnostic.text.includes(digest) &&
    diagnostic.text.includes("computed SHA-384 integrity");
}

function expectedParserExhaustion(
  assetLabel: string,
): (diagnostic: ExportDiagnostics["console"][number]) => boolean {
  return (diagnostic) =>
    diagnostic.type === "error" &&
    diagnostic.text.startsWith(
      `Failed to preload shell parser AggregateError: failed to load ${assetLabel} from CDN candidates`,
    );
}

function expectedShikiExhaustion(
  diagnostic: ExportDiagnostics["console"][number],
): boolean {
  return (
    diagnostic.type === "warning" &&
    diagnostic.text.startsWith(
      "Shiki: failed to create highlighter AggregateError: failed to import shiki-root from CDN candidates",
    )
  );
}

function expectedBlockedResource(
  diagnostic: ExportDiagnostics["console"][number],
): boolean {
  return (
    diagnostic.type === "error" &&
    diagnostic.text ===
      "Failed to load resource: net::ERR_BLOCKED_BY_CLIENT.Inspector"
  );
}

function expectedFetchIntegrityFailure(
  url: string,
): (diagnostic: ExportDiagnostics["console"][number]) => boolean {
  return (diagnostic) =>
    diagnostic.type === "error" &&
    diagnostic.text === `Fetch API cannot load ${url}. SRI's integrity checks failed.`;
}

async function expectOnlyDiagnostics(
  diagnostics: ExportDiagnostics,
  expected: Array<
    (diagnostic: ExportDiagnostics["console"][number]) => boolean
  >,
): Promise<void> {
  if (expected.length > 0) {
    await expect
      .poll(() => diagnostics.console.length)
      .toBeGreaterThanOrEqual(expected.length);
  }
  const remaining = [...diagnostics.console];
  for (const matches of expected) {
    const index = remaining.findIndex(matches);
    expect(
      index,
      `expected console diagnostics: ${JSON.stringify(diagnostics.console)}`,
    ).toBeGreaterThanOrEqual(0);
    remaining.splice(index, 1);
  }
  expect(remaining).toEqual([]);
  assertNoPageErrors(diagnostics);
}

async function expectColored(locator: Locator): Promise<void> {
  await expect(locator).toBeVisible();
  await expect
    .poll(() => locator.locator('span[style*="color"]').count())
    .toBeGreaterThan(0);
}

async function expectStructuredShell(page: Page): Promise<void> {
  const semanticScript = page.locator('[data-testid="semantic-shell-script"]');
  const sourceTree = semanticScript.locator(
    '[data-testid="source-tree-input"]',
  );
  await expect(sourceTree).toBeVisible();
  await expect
    .poll(() =>
      sourceTree
        .locator(".source-tree-block")
        .evaluateAll((blocks) =>
          blocks.map((block) => block.textContent ?? ""),
        ),
    )
    .toEqual([COMPOUND_HEADER, COMPOUND_BODY, COMPOUND_FOOTER]);
  const middle = sourceTree.locator("pre.source-tree-block").nth(1);
  await expect(middle).toHaveText(COMPOUND_BODY);
  await expectColored(middle);
}

async function expectRawShell(page: Page): Promise<void> {
  const toolCall = toolCallForCommand(
    page,
    COMPOUND_COMMAND,
    "shell-command-raw",
  );
  const raw = toolCall.getByTestId("shell-command-raw");
  await expect(raw).toBeVisible();
  expect(await raw.textContent()).toBe(COMPOUND_COMMAND);
  await expect(
    toolCall.locator('[data-testid="source-tree-input"]'),
  ).toHaveCount(0);
}

async function expectRichRust(page: Page): Promise<void> {
  const rust = page.locator(
    '[data-testid="assistant-text"] pre.language-rust code',
  );
  await expect(rust).toContainText(RUST_SOURCE);
  await expectColored(rust);
}

async function expectRawRust(page: Page): Promise<void> {
  const rust = page.locator(
    '[data-testid="assistant-text"] pre.language-rust code',
  );
  await expect(rust).toContainText(RUST_SOURCE);
  expect(await rust.locator('span[style*="color"]').count()).toBe(0);
}

async function expectRichJq(page: Page): Promise<void> {
  const jq = page.locator('[data-testid="assistant-text"] pre.language-jq code');
  await expect(jq).toContainText(".a | select(.b)");
  await expectColored(jq);
}

async function expectRawJq(page: Page): Promise<void> {
  const jq = page.locator('[data-testid="assistant-text"] pre.language-jq code');
  await expect(jq).toContainText(".a | select(.b)");
  expect(await jq.locator('span[style*="color"]').count()).toBe(0);
}

async function expectRichMermaid(page: Page): Promise<void> {
  await expect(
    page.locator('[data-testid="assistant-text"] .mermaid-diagram svg'),
  ).toBeVisible();
  await expect(page.locator(".mermaid-error")).toHaveCount(0);
}

async function expectRawMermaid(page: Page): Promise<void> {
  const error = page.locator(".mermaid-error");
  await expect(error).toBeVisible();
  await expect(error.locator("pre.language-mermaid > code")).toContainText(
    MERMAID_SOURCE,
  );
  await expect(page.locator(".mermaid-diagram svg")).toHaveCount(0);
}

test(
  "export HTML renders a rich transcript through primary routed assets",
  async ({ page, agentType }) => {
    const outputPath = "/tmp/cydo-export-test.html";
    try {
      const tid = await createRichExport(page, agentType, outputPath);
      const navigation = await navigateExport(page, outputPath, {
        defaultAction: "abort",
        hostActions: { [JSDELIVR_HOST]: "fulfill" },
      });
      const assets = exportAssets(navigation.fixtures);

      expect(await parseShellThroughBridge(page, "echo export")).toEqual({
        ok: true,
        source: "echo export",
        commands: [
          {
            name: "echo",
            argv: ["echo", "export"],
            span: { start: 0, end: 11 },
          },
        ],
      });
      await expectStructuredShell(page);
      await expectRichRust(page);
      await expectRichJq(page);
      await expectRichMermaid(page);

      await expect(
        page.locator('[data-testid="assistant-text"]', {
          hasText: RICH_EXPORT_MARKER,
        }),
      ).toBeVisible();
      const sidebarItems = page.locator(".sidebar-item");
      expect(await sidebarItems.count()).toBeGreaterThan(0);
      await expect(page.locator(".input-textarea")).toHaveCount(0);

      const html = readFileSync(outputPath, "utf8");
      const match = html.match(
        /<script id="cydo-export-data" type="application\/json">([\s\S]*?)<\/script>/,
      );
      expect(match).toBeTruthy();
      const data = JSON.parse(match![1]);
      expect(
        data.tasks.find((task: { tid: number }) => task.tid === Number(tid))
          ?.driver,
      ).toBe(agentType);

      assertActionCorrespondence(navigation.routeState);
      expectNoUnknownHttps(navigation.routeState);
      expect(navigation.routeState.requests).toContain(
        assets.shiki.jsdelivr.url,
      );
      expect(navigation.routeState.requests).toContain(
        assets.mermaid.jsdelivr.url,
      );
      expect(navigation.routeState.requests).toEqual(
        expect.arrayContaining([
          assets.runtime[0].url,
          assets.bash[0].url,
          assets.python[0].url,
          assets.core.url,
        ]),
      );
      expect(
        navigation.routeState.actions.every(
          (action) =>
            action.action === "fulfill" &&
            new URL(action.url).hostname === JSDELIVR_HOST,
        ),
      ).toBe(true);
      expect(
        navigation.routeState.actions.some((action) =>
          action.file?.includes("/dist/chunks/"),
        ),
      ).toBe(true);
      expect(navigation.diagnostics.failedRequests).toEqual([]);
      await expectOnlyDiagnostics(navigation.diagnostics, []);
      expect(
        navigation.pageRequests.filter(
          (url) => url.startsWith("file:") && /\.wasm(?:$|[?#])/.test(url),
        ),
      ).toEqual([]);

      expect(html).not.toMatch(
        /\/assets\/(?:web-tree-sitter|tree-sitter-bash|tree-sitter-javascript|tree-sitter-python)-[^"']+\.wasm/,
      );
      expect(html).not.toContain("data:application/wasm");
      expect(html).not.toMatch(
        /new URL\(["']web-tree-sitter\.wasm["'],\s*import\.meta\.url\)/,
      );
      for (const record of navigation.fixtures.records) {
        expect(html).not.toContain(record.bytes.toString("base64"));
      }
    } finally {
      deleteExport(outputPath);
    }
  },
);

test(
  "export HTML falls back from every primary asset host",
  async ({ page, agentType }) => {
    const outputPath = "/tmp/cydo-export-all-primary-fallback.html";
    try {
      await createRichExport(page, agentType, outputPath);
      const navigation = await navigateExport(page, outputPath, {
        defaultAction: "abort",
        hostActions: { [UNPKG_HOST]: "fulfill" },
      });
      const assets = exportAssets(navigation.fixtures);

      await expectStructuredShell(page);
      await expectRichRust(page);
      await expectRichJq(page);
      await expectRichMermaid(page);
      assertActionCorrespondence(navigation.routeState);
      expectNoUnknownHttps(navigation.routeState);
      expectCandidateAttempts(navigation.routeState, [
        assets.shiki.jsdelivr,
        assets.shiki.unpkg,
      ]);
      expectCandidateAttempts(navigation.routeState, [
        assets.mermaid.jsdelivr,
        assets.mermaid.unpkg,
      ]);
      expectCandidateAttempts(
        navigation.routeState,
        assets.runtime.slice(0, 2),
      );
      expectCandidateAttempts(navigation.routeState, assets.bash.slice(0, 2));
      expectCandidateAttempts(navigation.routeState, assets.python.slice(0, 2));
      const primaryUrls = [
        assets.shiki.jsdelivr.url,
        assets.mermaid.jsdelivr.url,
        assets.runtime[0].url,
        assets.bash[0].url,
        assets.python[0].url,
      ];
      const jsdelivrRequests = navigation.routeState.requests.filter(
        (url) => new URL(url).hostname === JSDELIVR_HOST,
      );
      expect(jsdelivrRequests.slice().sort()).toEqual(
        primaryUrls.slice().sort(),
      );
      expect(
        jsdelivrRequests
          .filter(
            (url) =>
              navigation.fixtures.byUrl.get(url)?.contentType ===
              "application/javascript",
          )
          .sort(),
      ).toEqual(
        [assets.shiki.jsdelivr.url, assets.mermaid.jsdelivr.url].sort(),
      );
      expect(
        navigation.routeState.requests.filter(
          (url) => new URL(url).hostname === ESM_HOST,
        ),
      ).toEqual([]);
      expect(
        actionFor(navigation.routeState, assets.runtime[1].url).action,
      ).toBe("fulfill");
      expect(actionFor(navigation.routeState, assets.bash[1].url).action).toBe(
        "fulfill",
      );
      expect(actionFor(navigation.routeState, assets.python[1].url).action).toBe(
        "fulfill",
      );
      await expectOnlyDiagnostics(
        navigation.diagnostics,
        primaryUrls.map(() => expectedBlockedResource),
      );
    } finally {
      deleteExport(outputPath);
    }
  },
);

test(
  "export HTML uses tertiary parser-WASM candidates without transformed JavaScript",
  async ({ page, agentType }) => {
    const outputPath = "/tmp/cydo-export-tertiary-wasm.html";
    try {
      await createRichExport(page, agentType, outputPath);
      const fixtures = readExportCdnFixtures();
      const assets = exportAssets(fixtures);
      const urlActions = Object.fromEntries(
        [...assets.runtime, ...assets.bash, ...assets.python].map(
          (candidate, index) => [
            candidate.url,
            index % 3 === 2 ? "fulfill" : "abort",
          ],
        ),
      ) as Record<string, "abort" | "fulfill">;
      const navigation = await navigateExport(page, outputPath, {
        defaultAction: "abort",
        hostActions: { [JSDELIVR_HOST]: "fulfill" },
        urlActions,
      });

      await expectStructuredShell(page);
      await expectRichRust(page);
      await expectRichJq(page);
      await expectRichMermaid(page);
      assertActionCorrespondence(navigation.routeState);
      expectNoUnknownHttps(navigation.routeState);
      expectCandidateAttempts(navigation.routeState, assets.runtime);
      expectCandidateAttempts(navigation.routeState, assets.bash);
      expectCandidateAttempts(navigation.routeState, assets.python);
      const esmRequests = navigation.routeState.requests.filter(
        (url) => new URL(url).hostname === ESM_HOST,
      );
      expect(esmRequests.slice().sort()).toEqual(
        [assets.runtime[2].url, assets.bash[2].url, assets.python[2].url].sort(),
      );
      expect(
        navigation.routeState.requests.filter(
          (url) => new URL(url).hostname === ESM_HOST && !url.endsWith(".wasm"),
        ),
      ).toEqual([]);
      expect(
        navigation.routeState.requests.some((url) => url.includes("+esm")),
      ).toBe(false);
      const abortedUrls = Object.entries(urlActions)
        .filter(([, action]) => action === "abort")
        .map(([url]) => url);
      await expectOnlyDiagnostics(
        navigation.diagnostics,
        abortedUrls.map(() => expectedBlockedResource),
      );
    } finally {
      deleteExport(outputPath);
    }
  },
);

test(
  "export HTML rejects a tampered transitive Shiki module and restarts from unpkg",
  async ({ page, agentType }) => {
    const outputPath = "/tmp/cydo-export-shiki-tamper.html";
    try {
      await createRichExport(page, agentType, outputPath);
      const fixtures = readExportCdnFixtures();
      const assets = exportAssets(fixtures);
      const navigation = await navigateExport(page, outputPath, {
        defaultAction: "fulfill",
        urlActions: { [assets.core.url]: "tamper" },
      });

      await expectStructuredShell(page);
      await expectRichRust(page);
      await expectRichJq(page);
      await expectRichMermaid(page);
      assertActionCorrespondence(navigation.routeState);
      expectNoUnknownHttps(navigation.routeState);
      expectCandidateAttempts(navigation.routeState, [
        assets.shiki.jsdelivr,
        assets.shiki.unpkg,
      ]);
      const tampered = tamperActionFor(navigation.routeState, assets.core.url);
      expect(tampered).toMatchObject({
        action: "tamper",
        expectedIntegrity: assets.core.integrity,
        file: assets.core.file,
        status: 200,
      });
      await expectOnlyDiagnostics(navigation.diagnostics, [
        expectedIntegrityDiagnostic(
          assets.core.url,
          tampered.computedIntegrity,
        ),
      ]);
    } finally {
      deleteExport(outputPath);
    }
  },
);

test(
  "export HTML degrades parser structure after every tampered runtime WASM candidate",
  async ({ page, agentType }) => {
    const outputPath = "/tmp/cydo-export-parser-tamper.html";
    try {
      await createRichExport(page, agentType, outputPath);
      const fixtures = readExportCdnFixtures();
      const assets = exportAssets(fixtures);
      const navigation = await navigateExport(page, outputPath, {
        defaultAction: "abort",
        hostActions: { [JSDELIVR_HOST]: "fulfill" },
        urlActions: Object.fromEntries(
          assets.runtime.map((candidate) => [candidate.url, "tamper"]),
        ) as Record<string, "tamper">,
      });

      await expectRawShell(page);
      await expectRichRust(page);
      await expectRichJq(page);
      await expectRichMermaid(page);
      assertActionCorrespondence(navigation.routeState);
      expectNoUnknownHttps(navigation.routeState);
      expectCandidateAttempts(navigation.routeState, assets.runtime);
      const tamperedActions = assets.runtime.map((candidate) =>
        tamperActionFor(navigation.routeState, candidate.url),
      );
      for (const [index, action] of tamperedActions.entries()) {
        expect(action).toMatchObject({
          action: "tamper",
          expectedIntegrity: assets.runtime[index]!.integrity,
          file: assets.runtime[index]!.file,
          status: 200,
        });
      }
      await expectOnlyDiagnostics(navigation.diagnostics, [
        ...tamperedActions.map((action) =>
          expectedIntegrityDiagnostic(action.url, action.computedIntegrity),
        ),
        ...tamperedActions.map((action) =>
          expectedFetchIntegrityFailure(action.url),
        ),
        expectedParserExhaustion("web-tree-sitter.wasm"),
      ]);
    } finally {
      deleteExport(outputPath);
    }
  },
);

test(
  "export HTML remains readable when every generated CDN host is unavailable",
  async ({ page, agentType }) => {
    const outputPath = "/tmp/cydo-export-raw-degradation.html";
    try {
      await createRichExport(page, agentType, outputPath);
      const navigation = await navigateExport(page, outputPath, {
        defaultAction: "abort",
      });
      const assets = exportAssets(navigation.fixtures);
      const expectedUrls = [
        assets.shiki.jsdelivr.url,
        assets.shiki.unpkg.url,
        assets.mermaid.jsdelivr.url,
        assets.mermaid.unpkg.url,
        ...assets.runtime.map((candidate) => candidate.url),
        ...assets.bash.map((candidate) => candidate.url),
      ];

      await expectRawShell(page);
      await expectRawRust(page);
      await expectRawJq(page);
      await expectRawMermaid(page);
      assertActionCorrespondence(navigation.routeState);
      expectNoUnknownHttps(navigation.routeState);
      expect(navigation.routeState.requests.slice().sort()).toEqual(
        expectedUrls.slice().sort(),
      );
      expectCandidateAttempts(navigation.routeState, [
        assets.shiki.jsdelivr,
        assets.shiki.unpkg,
      ]);
      expectCandidateAttempts(navigation.routeState, [
        assets.mermaid.jsdelivr,
        assets.mermaid.unpkg,
      ]);
      expectCandidateAttempts(navigation.routeState, assets.runtime);
      expectCandidateAttempts(navigation.routeState, assets.bash);
      expect(
        navigation.routeState.actions.every(
          (action) => action.action === "abort",
        ),
      ).toBe(true);
      await expectOnlyDiagnostics(navigation.diagnostics, [
        ...expectedUrls.map(() => expectedBlockedResource),
        expectedShikiExhaustion,
        expectedShikiExhaustion,
        expectedShikiExhaustion,
        (diagnostic) =>
          expectedParserExhaustion("web-tree-sitter.wasm")(diagnostic) ||
          expectedParserExhaustion("tree-sitter-bash.wasm")(diagnostic),
      ]);
    } finally {
      deleteExport(outputPath);
    }
  },
);
