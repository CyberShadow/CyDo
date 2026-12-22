import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { withBackendProcess } from "../lib/backend";
import type { SpawnOptions } from "node:child_process";
import type { Page } from "@playwright/test";
/**
 * E2E tests for the session import feature.
 *
 * Verifies that:
 * 1. External sessions are discovered and shown in the Import group on
 *    backend startup (via the startup enumerateSessions() call).
 * 2. Clicking an importable session in the welcome-page project card loads
 *    its history in the session view.
 * 3. The "Import Session" button promotes the task out of the Import group.
 * 4. The Import group disappears once all importable sessions are promoted.
 *
 * Spins up its own per-test backend instance (following discover.spec.ts
 * conventions) so the test controls its own HOME directory and JSONL files,
 * independent of the worker-scoped backend fixture.
 *
 * Each test runs under the Playwright project for the native history it creates.
 */
import { test, expect } from "../playwright-fixtures";
import { execFileSync } from "child_process";
import { randomUUID } from "node:crypto";
import { copyFileSync, globSync, mkdirSync, readFileSync, rmSync, symlinkSync } from "fs";
import { writeTestConfig } from "../lib/config";
import { activeStatusBand, assistantText, chooseUndo, currentTaskTid, openUndoMenu, sendMessage } from "./fixtures";

// ---------------------------------------------------------------------------
// Helpers (following discover.spec.ts pattern)
// ---------------------------------------------------------------------------

const BACKEND_URL = "http://localhost:3940";

function backendOptions(
  workDir: string,
  workerHome: string,
  codexHome = process.env.CODEX_HOME,
): SpawnOptions {
  return {
    cwd: workDir,
    env: {
      ...process.env,
      CYDO_AUTH: "disabled",
      HOME: workerHome,
      CLAUDE_CONFIG_DIR: `${workerHome}/.claude`,
      CODEX_HOME: codexHome,
      XDG_DATA_HOME: `${workDir}/data`,
    },
    stdio: ["ignore", "inherit", "inherit"],
  };
}

function createWorkDir(suffix: string): { workDir: string; workerHome: string } {
  const workDir = `/tmp/cydo-session-import-${suffix}`;
  const workerHome = `${workDir}/home`;
  rmSync(workDir, { recursive: true, force: true });
  mkdirSync(`${workDir}/data`, { recursive: true });
  symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
  mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
  return { workDir, workerHome };
}

const projectPath = "/tmp/cydo-test-workspace";

function runClaude(
  workerHome: string,
  profileRoot: string,
  prompt: string,
  args: string[],
  cwd = projectPath,
): void {
  execFileSync(
    "claude",
    ["-p", prompt, "--output-format", "json", "--permission-mode", "acceptEdits", ...args],
    {
      cwd,
      env: { ...process.env, HOME: workerHome, CLAUDE_CONFIG_DIR: profileRoot },
      timeout: hangTimeout,
    },
  );
}

function createClaudeSession(
  workerHome: string,
  profileRoot: string,
  marker: string,
  sessionId = randomUUID(),
  cwd = projectPath,
): string {
  runClaude(workerHome, profileRoot, `${marker}: reply with OK`, ["--session-id", sessionId], cwd);
  const history = `${profileRoot}/projects/${cwd.replace(/\//g, "-")}/${sessionId}.jsonl`;
  expect(readFileSync(history, "utf8")).toContain(marker);
  return history;
}

// Claude only: uses native Claude JSONL discovery and import (a1a44340).
test(
  "a new real Claude session becomes importable after rescan",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("live-real-claude");
    const profileRoot = `${workerHome}/.claude`;
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      ["workspaces:", "  testws:", `    root: ${projectPath}`].join("\n") + "\n",
    );

    const existingMarker = "claude-before-cydo-starts";
    const newMarker = "claude-after-cydo-starts";
    createClaudeSession(workerHome, profileRoot, existingMarker);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(BACKEND_URL + "/testws/cydo-test-workspace");
          const sidebar = page.locator(".sidebar");
          const importGroup = sidebar.locator(".sidebar-item.sidebar-archive-node", {
            hasText: /Import \(\d+\)/,
          });
          const sessionLabel = (marker: string) =>
            sidebar.locator(".sidebar-item .sidebar-label", {
              hasText: marker,
            });

          await expect(importGroup).toHaveText("Import (1)");
          await importGroup.click();
          await expect(page).toHaveURL(/\/import/);
          await expect(sessionLabel(existingMarker)).toBeVisible();

          createClaudeSession(workerHome, profileRoot, newMarker);

          await expect(sessionLabel(newMarker)).not.toBeVisible();
          await page.getByRole("button", { name: "Rescan for importable sessions" }).click();
          await expect(sessionLabel(newMarker)).toBeVisible();
          await expect(importGroup).toHaveText("Import (2)");
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// ---------------------------------------------------------------------------
// Test: full import flow
// ---------------------------------------------------------------------------

// Claude only: uses native Claude JSONL discovery and import (815218ed).
test("sidebar import preview keeps project scope and can promote the session", { tag: "@claude-only" }, async ({
  page,
}) => {
  const { workDir, workerHome } = createWorkDir("sidebar");
  const profileRoot = `${workerHome}/.claude`;
  const otherProjectPath = `${workDir}/other-project`;
  const otherMarker = "other project import session";
  mkdirSync(otherProjectPath);
  execFileSync("git", ["init", "-q"], { cwd: otherProjectPath });
  createClaudeSession(workerHome, profileRoot, "sidebar import group test");
  createClaudeSession(workerHome, profileRoot, otherMarker, randomUUID(), otherProjectPath);

  writeTestConfig(
    `${workerHome}/.config/cydo/config.yaml`,
    `workspaces:
  testws:
    root: ${projectPath}
  otherws:
    root: ${otherProjectPath}
`,
  );

  try {
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      async () => {

        await page.goto(BACKEND_URL + "/");
        await expect(
          page.locator(".project-card-sessions .sidebar-label", { hasText: otherMarker }),
        ).toBeVisible();

        // Navigate to the project view (shows sidebar with tasks).
        await page.goto(BACKEND_URL + "/testws/cydo-test-workspace");

        // Sidebar should appear.
        await expect(page.locator(".sidebar")).toBeVisible();

        // Wait for the Import group node to appear (enumerateSessions is async).
        const importGroupNode = page.locator(".sidebar-item.sidebar-archive-node", {
          hasText: /Import \(\d+\)/,
        });
        await expect(importGroupNode).toBeVisible();

        // Before clicking the group, its children should NOT be visible.
        const importableEntry = page.locator(".sidebar-item .sidebar-label", {
          hasText: "sidebar import group test",
        });
        await expect(importableEntry).not.toBeVisible();

        // Click the Import group node — should navigate to /import and expand.
        await importGroupNode.click();

        // URL must contain /import (not navigate to /).
        await expect(page).toHaveURL(/\/import/);

        // Group is now expanded: child importable session is visible.
        await expect(importableEntry).toBeVisible();

        // Click the importable session to load its history.
        await importableEntry.click();

        await expect
          .poll(() => new URL(page.url()).pathname)
          .toMatch(/^\/testws\/cydo-test-workspace\/task\/\d+$/);

        // History loads.
        await expect(
          page.locator(".message.user-message", {
            hasText: "sidebar import group test",
          }),
        ).toBeVisible();

        // Group remains expanded because a descendant is active.
        await expect(importableEntry).toBeVisible();
        await expect(importGroupNode).toHaveText("Import (1)");
        await expect(
          page.locator(".sidebar .sidebar-label", { hasText: otherMarker }),
        ).toHaveCount(0);

        const importButton = page.getByRole("button", { name: "Import Session" });
        await importButton.click();
        await expect(importButton).not.toBeVisible();
        await expect(page.locator(".btn-banner-resume")).toBeVisible();
        await expect(importGroupNode).not.toBeVisible();
        await expect(importableEntry).toBeVisible();
      },
      { baseURL: BACKEND_URL },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});

// Claude only: uses native Claude JSONL discovery and import (a6fd7c88).
test("importable session appears on startup, history loads, Import Session promotes it", { tag: "@claude-only" }, async ({
  page,
}) => {
  const { workDir, workerHome } = createWorkDir("import");
  createClaudeSession(workerHome, `${workerHome}/.claude`, "hello imported session");

  writeTestConfig(
    `${workerHome}/.config/cydo/config.yaml`,
    ["workspaces:", "  testws:", `    root: ${projectPath}`].join("\n") + "\n",
  );

  try {
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      async () => {
        await page.goto(BACKEND_URL + "/");

        // Welcome page: project card must appear.
        await expect(
          page.locator(".project-card-title", {
            hasText: "cydo-test-workspace",
          }),
        ).toBeVisible();

        // The importable session should appear in the project card task list.
        // enumerateSessions() runs asynchronously in a background thread, so
        // we wait for the session title to appear.
        const importableLabel = page.locator(
          ".project-card-sessions .sidebar-item .sidebar-label",
          { hasText: "hello imported session" },
        );
        await expect(importableLabel).toBeVisible();

        // Click the importable session to navigate to its project-scoped task URL.
        await importableLabel.click();

        // Session view with sidebar should now be visible.
        await expect(page.locator(".sidebar")).toBeVisible();

        // The Import group must be visible and expanded (the active task is a
        // descendant, so flattenTree renders the group's children).
        await expect(
          page.locator(".sidebar-item.sidebar-archive-node", {
            hasText: /Import \(1\)/,
          }),
        ).toBeVisible();

        // The importable session entry is visible inside the expanded group.
        await expect(
          page.locator(".sidebar-item .sidebar-label", {
            hasText: "hello imported session",
          }),
        ).toBeVisible();

        // History loads: the user message from the JSONL file is rendered.
        await expect(
          page.locator(".message.user-message", {
            hasText: "hello imported session",
          }),
        ).toBeVisible();

        // The "Import Session" button is shown for importable tasks.
        const importBtn = page.locator(".btn-resume", {
          hasText: "Import Session",
        });
        await expect(importBtn).toBeVisible();

        // Click "Import Session" to promote the task to a regular session.
        await importBtn.click();

        // After promotion the "Import Session" button disappears.
        await expect(importBtn).not.toBeVisible();

        // The Import group disappears because there are no more importable sessions.
        await expect(
          page.locator(".sidebar-item.sidebar-archive-node", {
            hasText: /Import/,
          }),
        ).not.toBeVisible();

        // The promoted session is now a regular resumable task in the sidebar.
        await expect(
          page.locator(".btn-banner-resume"),
        ).toBeVisible();
      },
      { baseURL: BACKEND_URL },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});

// Claude-only: imports sessions from Claude's JSONL history files.
test("import replay shows a real Claude compact boundary", { tag: "@claude-only" }, async ({
  page,
}) => {
  const { workDir, workerHome } = createWorkDir("compact-replay");
  const profileRoot = `${workerHome}/.claude`;
  const marker = "import replay compact fixture";
  const sessionId = randomUUID();
  const history = createClaudeSession(workerHome, profileRoot, marker, sessionId);
  runClaude(workerHome, profileRoot, "/compact", ["--resume", sessionId]);
  const rows = readFileSync(history, "utf8")
    .trimEnd().split("\n").map((line) => JSON.parse(line));
  expect(rows).toEqual(expect.arrayContaining([
    expect.objectContaining({
      type: "system",
      subtype: "compact_boundary",
    }),
  ]));

  writeTestConfig(
    `${workerHome}/.config/cydo/config.yaml`,
    ["workspaces:", "  testws:", `    root: ${projectPath}`].join("\n") + "\n",
  );

  try {
    await withBackendProcess(
      backendOptions(workDir, workerHome),
      async () => {
        await page.goto(BACKEND_URL + "/");

        const importableLabel = page.locator(
          ".project-card-sessions .sidebar-item .sidebar-label",
          { hasText: marker },
        );
        await expect(importableLabel).toBeVisible();
        await importableLabel.click();

        await expect(page).toHaveURL(/\/task\//);
        await expect(
          page.locator(".message.user-message", {
            hasText: marker,
          }),
        ).toBeVisible();

        // compact_boundary is durable and must remain visible in replay.
        await expect(page.locator(".compact-boundary-message")).toBeVisible();

        // Completed imported sessions should not resurrect transient banners.
        await expect(activeStatusBand(page)).toHaveAttribute("data-status", "idle");
      },
      { baseURL: BACKEND_URL },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// Split-root import preview/adoption test.
//
// Proves discovery is exact-rooted, not resolved via any bare-session-ID
// fallback: a poisoned same-session-ID sibling written under a different,
// unconfigured root (mirroring the backend-parent-profile-A vs.
// configured-profile-B split used by AC21/AC22/AC23 elsewhere in this unit)
// must never surface in the importable preview. It also proves workspace
// adoption is only durable after the server confirms it: reconfiguring the
// agent's profile root live (B -> C, with no re-scan — config reload only
// re-derives the workspace list, never re-enumerates native sessions) makes
// the server reject "Import Session" as a root mismatch, and the item must
// remain importable rather than silently promoting client-side.
// ---------------------------------------------------------------------------

function writeSplitRootConfig(
  configPath: string,
  profileRoot: string,
  displayName: string,
): void {
  writeTestConfig(
    configPath,
    `default_agent: work-claude
agents:
  work-claude:
    driver: claude
    display_name: ${displayName}
    sandbox:
      env:
        CLAUDE_CONFIG_DIR: ${profileRoot}
workspaces:
  testws:
    root: /tmp/cydo-test-workspace
`,
  );
}

// Claude-only: imports sessions from Claude's JSONL history files.
test(
  "importable preview is exact-rooted and a stale-root promote is rejected without promoting",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("split-root");
    const sessionId = randomUUID();
    const realMarker = "split-root-real-import-marker";
    const poisonMarker = "split-root-a-poison-import-marker";

    // profileB is the currently-configured work-claude root; profileA is the
    // backend's own parent CLAUDE_CONFIG_DIR (unconfigured for work-claude,
    // never scanned); profileC is the root work-claude is reconfigured to
    // live, after the one and only scan already happened against B.
    const profileB = `${workDir}/profile-b`;
    const profileA = `${workerHome}/.claude`;
    const profileC = `${workDir}/profile-c`;

    createClaudeSession(workerHome, profileB, realMarker, sessionId);
    createClaudeSession(workerHome, profileA, poisonMarker, sessionId);

    const configPath = `${workerHome}/.config/cydo/config.yaml`;
    writeSplitRootConfig(configPath, profileB, "Profile B");

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(BACKEND_URL + "/");

          const realLabel = page.locator(
            ".project-card-sessions .sidebar-item .sidebar-label",
            { hasText: realMarker },
          );
          await expect(realLabel).toBeVisible();
          await expect(
            page.locator(".welcome-page .sidebar-item .sidebar-label", {
              hasText: poisonMarker,
            }),
          ).toHaveCount(0);

          await realLabel.click();
          await expect(page).toHaveURL(/\/task\//);
          await expect(
            page.locator(".message.user-message", { hasText: realMarker }),
          ).toBeVisible();
          await expect(
            page.locator(".message.user-message", { hasText: poisonMarker }),
          ).toHaveCount(0);

          const importBtn = page.locator(".btn-resume", {
            hasText: "Import Session",
          });
          await expect(importBtn).toBeVisible();
          const taskUrl = page.url();

          // Reconfigure work-claude live, from B to C, with no backend restart.
          writeSplitRootConfig(configPath, profileC, "Profile C");

          // Observe the config-reload acknowledgement via a fresh draft's
          // picker on the project card (mirrors the AC21/AC23 reconfiguration-
          // ack pattern), before returning to the still-importable task.
          await page.goto(BACKEND_URL + "/");
          await page
            .locator(".project-card", { hasText: "cydo-test-workspace" })
            .locator('a[title="New task"]')
            .click();
          await expect(
            page.locator('.agent-picker option[value="work-claude"]'),
          ).toHaveText("Profile C");

          await page.goto(taskUrl);
          await expect(importBtn).toBeDisabled();

          const rejection = await page.evaluate(async () => {
            const tid = Number(location.pathname.split("/").at(-1));
            const ws = new WebSocket(new URL("/_/ws", location.href.replace(/^http/, "ws")));
            ws.binaryType = "arraybuffer";
            try {
              return await new Promise<string>((resolve, reject) => {
                ws.addEventListener("error", () => reject(new Error("Promotion test WebSocket failed")));
                ws.addEventListener("close", () => reject(new Error("Promotion test WebSocket closed without a rejection")));
                ws.addEventListener("open", () =>
                  ws.send(JSON.stringify({ type: "promote_task", tid, workspace: "testws" })),
                );
                ws.addEventListener("message", (event) => {
                  const payload =
                    typeof event.data === "string"
                      ? event.data
                      : new TextDecoder().decode(event.data);
                  const frame = JSON.parse(payload);
                  if (frame.type === "error" && frame.tid === tid) resolve(frame.message);
                });
              });
            } finally {
              ws.close();
            }
          });
          expect(rejection).toBe(
            `Cannot import session ${sessionId} into workspace 'testws': ` +
              `it resolves to ${profileC} but the scanned session belongs to ${profileB}`,
          );
          // The rejected promotion left the task importable.
          await expect(importBtn).toBeDisabled();
          await expect(
            page.locator(".sidebar-item.sidebar-archive-node", {
              hasText: /Import/,
            }),
          ).toBeVisible();
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// Copilot-only: imports a native Copilot session from its session-state directory.
test(
  "a standalone Copilot session is offered for import in its project",
  { tag: "@copilot-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("native-copilot");
    const profileRoot = `${workerHome}/.copilot`;
    const prompt = "Native Copilot import check";
    try {
      expect(process.env.HTTPS_PROXY).toBe("http://127.0.0.1:9001");
      expect(process.env.COPILOT_GITHUB_TOKEN).toBe("gho_mock_oauth_token");
      execFileSync("copilot", ["-p", prompt], {
        cwd: projectPath,
        env: {
          ...process.env,
          HOME: workerHome,
          XDG_CONFIG_HOME: `${workerHome}/.config`,
          XDG_DATA_HOME: `${workDir}/data`,
          COPILOT_HOME: profileRoot,
          SSL_CERT_FILE: process.env.CYDO_TEST_COPILOT_CA,
        },
        timeout: hangTimeout,
      });

      const stateDir = `${profileRoot}/session-state`;
      const histories = globSync("*/events.jsonl", { cwd: stateDir });
      expect(histories).toHaveLength(1);
      const history = readFileSync(`${stateDir}/${histories[0]}`, "utf8")
        .trimEnd().split("\n").map((line) => JSON.parse(line));
      expect(history).toEqual(expect.arrayContaining([
        expect.objectContaining({
          type: "user.message",
          data: expect.objectContaining({ content: prompt }),
        }),
        expect.objectContaining({ type: "assistant.message" }),
      ]));

      writeTestConfig(
        `${workerHome}/.config/cydo/config.yaml`,
        `default_agent: copilot
agents:
  copilot:
    driver: copilot
    sandbox:
      env:
        COPILOT_HOME: ${profileRoot}
workspaces:
  testws:
    root: ${projectPath}
`,
      );

      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(BACKEND_URL + "/");

          const project = page.locator(".project-card").filter({
            has: page.locator(".project-card-title", { hasText: "cydo-test-workspace" }),
          });
          await expect(project).toBeVisible();
          const entry = project.locator(".project-card-sessions .sidebar-label", {
            hasText: prompt,
          });
          await expect(entry).toBeVisible();
          await entry.click();

          await expect(page.locator(".message.user-message", { hasText: prompt })).toBeVisible();
          const importButton = page.getByRole("button", { name: "Import Session" });
          await expect(importButton).toBeVisible();
          await importButton.click();
          await expect(importButton).not.toBeVisible();
          await expect(page.locator(".btn-banner-resume")).toBeVisible();

          const sourceTid = currentTaskTid(page);
          const source = page.locator(`.sidebar-item[data-tid="${sourceTid}"]`);
          const original = page.locator(".message.user-message:visible", {
            hasText: prompt,
          });
          const first = page.locator(".message-wrapper:visible", { has: original });
          const checkCut = `check context omits user ${Buffer.from(prompt).toString("base64")}`;

          await first.hover();
          await expect(first.locator(".fork-btn")).toBeVisible();
          await first.locator(".fork-btn").click();
          await expect(page).not.toHaveURL(new RegExp(`/task/${sourceTid}$`));
          const childTid = currentTaskTid(page);
          await expect(page.locator(".input-textarea:visible")).toHaveValue(prompt);
          await expect(original).toHaveCount(0);
          await sendMessage(page, checkCut);
          await expect(assistantText(page, "context-check-passed")).toBeVisible();
          await expect(page).toHaveURL(new RegExp(`/task/${childTid}$`));

          await source.click();
          await expect(page).toHaveURL(new RegExp(`/task/${sourceTid}$`));
          await expect(original).toBeVisible();
          await openUndoMenu(first);
          await chooseUndo(page, "Undo conversation");
          await expect(original).toHaveCount(0);
          await expect(page.locator(".input-textarea:visible")).toHaveValue(prompt);
          await sendMessage(page, checkCut);
          await expect(assistantText(page, "context-check-passed")).toBeVisible();
          await expect(page).toHaveURL(new RegExp(`/task/${sourceTid}$`));
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// Codex-only: imports a native Codex session from its rollout history.
test("standalone Codex session appears under its project with its title and can be imported", {
  tag: "@codex-only",
}, async ({ page }) => {
  const { workDir, workerHome } = createWorkDir("native-codex");
  const codexHome = `${workerHome}/.codex`;
  const marker = "Native Codex import test. Reply with OK.";
  try {
    mkdirSync(`${codexHome}/shell_snapshots`, { recursive: true });
    copyFileSync(`${process.env.CODEX_HOME}/config.toml`, `${codexHome}/config.toml`);
    const events = execFileSync("codex", ["exec", "--json", marker], {
      cwd: projectPath,
      env: { ...process.env, HOME: workerHome, CODEX_HOME: codexHome },
      encoding: "utf8",
      timeout: hangTimeout,
    }).trimEnd().split("\n").map((line) => JSON.parse(line));
    expect(events).toContainEqual(expect.objectContaining({ type: "turn.completed" }));

    const rollouts = globSync("sessions/**/rollout-*.jsonl", { cwd: codexHome });
    expect(rollouts).toHaveLength(1);
    const history = readFileSync(`${codexHome}/${rollouts[0]}`, "utf8")
      .trimEnd().split("\n").map((line) => JSON.parse(line));
    expect(history[0]).toMatchObject({
      type: "session_meta",
      payload: { cwd: projectPath },
    });
    expect(history).toContainEqual(expect.objectContaining({
      type: "response_item",
      payload: expect.objectContaining({
        type: "message",
        role: "user",
        content: expect.arrayContaining([
          expect.objectContaining({ type: "input_text", text: marker }),
        ]),
      }),
    }));

    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      `default_agent: codex
workspaces:
  testws:
    root: ${projectPath}
`,
    );
    await withBackendProcess(
      backendOptions(workDir, workerHome, codexHome),
      async () => {
        await page.goto(BACKEND_URL + "/");

        const projectCard = page.locator(".project-card").filter({
          has: page.locator(".project-card-title", { hasText: "cydo-test-workspace" }),
        });
        await expect(projectCard).toBeVisible();
        const importableLabel = projectCard.locator(".project-card-sessions .sidebar-label", {
          hasText: marker,
        });
        await expect(importableLabel).toBeVisible();
        await importableLabel.click();

        await expect(page.locator(".message.user-message", { hasText: marker })).toBeVisible();
        const importBtn = page.locator(".btn-resume", { hasText: "Import Session" });
        await expect(importBtn).toBeVisible();
        await importBtn.click();
        await expect(importBtn).not.toBeVisible();
        await expect(page.locator(".btn-banner-resume")).toBeVisible();
      },
      { baseURL: BACKEND_URL },
    );
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
});

const checkOverlappingImportScopes =
  (reload: boolean) =>
  async ({ page }: { page: Page }) => {
    const { workDir, workerHome } = createWorkDir(
      reload ? "reconnect-scope-reload" : "reconnect-scope",
    );
    const marker = "import-preview-reconnect-scope";
    const latest = "import-preview-short-window";
    const afterRescan = "import-preview-after-rescan";
    const profileRoot = `${workerHome}/.claude`;
    const sessionId = randomUUID();
    createClaudeSession(workerHome, profileRoot, marker, sessionId);
    runClaude(workerHome, profileRoot, `reply with "${latest}"`, [
      "--resume",
      sessionId,
    ]);
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      `workspaces:
  first:
    root: ${projectPath}
  second:
    root: ${projectPath}
`,
    );
    const errors: Error[] = [];
    let lane = 0;
    let close: (() => Promise<void>) | undefined;
    let tid: number;
    const held: (() => void)[] = [];
    const replies: string[] = [];
    let release = false;
    const reloads: string[] = [];
    const requests: Array<{ resume?: unknown; workspace: string }> = [];
    page.on("pageerror", (error) => errors.push(error));
    await page.routeWebSocket(
      (u) => u.pathname === "/_/ws",
      (socket) => {
        const reconnecting = lane > 0;
        const server = socket.connectToServer();
        close = () => socket.close();
        if (!reconnecting) return;
        socket.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (frame.type === "request_history" && frame.tid === tid) {
            requests.push(frame);
            if (!release) {
              held.push(() =>
                server.send(
                  frame.workspace === "second"
                    ? JSON.stringify({ ...frame, max_events: 1 })
                    : payload,
                ),
              );
              return;
            }
          }
          server.send(payload);
        });
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (frame.tid === tid && frame.type?.startsWith("task_history_"))
            replies.push(frame.type);
          if (frame.tid === tid && frame.type === "task_reload")
            reloads.push(frame.reason);
          socket.send(payload);
        });
      },
    );
    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(`${BACKEND_URL}/first/cydo-test-workspace/import`);
          await page
            .locator(".sidebar .sidebar-label", { hasText: marker })
            .click();
          const reply = page.locator(".message.user-message", {
            hasText: marker,
          });
          await expect(reply).toBeVisible();
          await expect(page).toHaveURL(
            /\/first\/cydo-test-workspace\/task\/\d+$/,
          );
          tid = Number(new URL(page.url()).pathname.split("/").at(-1));
          lane = 1;
          await close!();
          await expect
            .poll(() => requests[0])
            .toMatchObject({ workspace: "first" });
          expect(requests[0]?.resume).toBeUndefined();
          await expect(page.locator(".session-loading:visible")).toBeVisible();
          const navigate = async (workspace: string) => {
            const path = `/${workspace}/cydo-test-workspace/task/${tid}`;
            await page.evaluate((path) => {
              history.pushState(null, "", path);
              window.dispatchEvent(new PopStateEvent("popstate"));
            }, path);
            await expect(page).toHaveURL(`${BACKEND_URL}${path}`);
          };
          await navigate("second");
          await expect.poll(() => requests[1]?.workspace).toBe("second");
          if (reload) {
            await page
              .locator(".sidebar .sidebar-item.sidebar-archive-node", {
                hasText: "Import (1)",
              })
              .click();
            await expect(page).toHaveURL(/\/import$/);
            runClaude(workerHome, profileRoot, `reply with "${afterRescan}"`, [
              "--resume",
              sessionId,
            ]);
            const rescan = page.getByRole("button", {
              name: "Rescan for importable sessions",
            });
            await rescan.click();
            await expect.poll(() => reloads).toEqual(["history_lineage"]);
            await expect(rescan).toBeEnabled();
            expect(held).toHaveLength(2);
            expect(replies).toEqual([]);

            // Let the first scope finish while the second reply can still replace it.
            held[0]!();
            await expect
              .poll(() => replies)
              .toEqual(["task_history_start", "task_history_end"]);
            // Drain the browser's frame batch before revisiting the task.
            await page.evaluate(async () => {
              for (let i = 0; i < 4; i++) await new Promise(requestAnimationFrame);
            });
          }
          await navigate("first");
          await expect
            .poll(() => requests)
            .toEqual([
              expect.objectContaining({
                workspace: "first",
              }),
              expect.objectContaining({ workspace: "second" }),
              expect.objectContaining({ workspace: "first" }),
            ]);
          expect(requests[1]?.resume).toBeUndefined();
          expect(requests[2]?.resume).toBeUndefined();
          expect(held).toHaveLength(3);
          release = true;
          if (!reload) {
            expect(replies).toEqual([]);
            held[0]!();
          }
          held[1]!();
          await expect
            .poll(() => replies)
            .toEqual([
              "task_history_start",
              "task_history_end",
              "task_history_start",
              "task_history_end",
            ]);
          const shortWindowMarker = page
            .locator(".message", { hasText: reload ? afterRescan : latest })
            .last();
          await expect(shortWindowMarker).toBeVisible();
          await expect(reply).toHaveCount(0);
          held[2]!();
          await expect
            .poll(() => replies.slice(4))
            .toEqual(["task_history_start", "task_history_end"]);
          await expect(reply).toHaveCount(1);
          await expect(reply).toBeVisible();
          if (reload) await expect(shortWindowMarker).toBeVisible();
          await expect(page).toHaveURL(
            /\/first\/cydo-test-workspace\/task\/\d+$/,
          );
          await expect(page.locator(".error-boundary-message")).toHaveCount(0);
          expect(errors).toEqual([]);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  };

// Claude import discovery supplies real native history previews for both workspaces.
test(
  "returns to the active import preview after overlapping reconnect replies",
  { tag: "@claude-only" },
  checkOverlappingImportScopes(false),
);

// Claude discovery observes an updated native session during the rescan.
test(
  "restores a revisited import scope after a rescan with overlapping replies",
  { tag: "@claude-only" },
  checkOverlappingImportScopes(true),
);

// Claude provides the native import fixture for both workspaces.
test(
  "retries a failed import scope on its next visit",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("scope-retry-error-v2");
    const marker = "import-scope-retry-marker";
    createClaudeSession(workerHome, `${workerHome}/.claude`, marker);
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      `workspaces:
  first:
    root: ${projectPath}
  second:
    root: ${projectPath}
`,
    );
    let tid: number;
    const requests: string[] = [];
    const replies: string[] = [];
    const errors: string[] = [];
    const pageErrors: Error[] = [];
    page.on("pageerror", (e) => pageErrors.push(e));
    await page.routeWebSocket(
      (u) => u.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        socket.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (
            frame.type === "request_history" &&
            (tid === undefined || frame.tid === tid)
          ) {
            requests.push(frame.workspace);

            if (
              frame.workspace === "second" &&
              requests.filter((w) => w === "second").length === 1
            ) {
              // Make this request fail at the real server while retaining a valid scope for retry.
              server.send(
                JSON.stringify({ ...frame, start_before: 2147483647 }),
              );
              return;
            }
          }
          server.send(payload);
        });
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (frame.tid === tid || tid === undefined) {
            if (frame.type?.startsWith("task_history_")) {
              replies.push(frame.type);
            }
            if (
              frame.type === "error" &&
              frame.operation === "request_history"
            ) {
              errors.push(frame.message);
            }
          }
          socket.send(payload);
        });
      },
    );
    const navigate = (path: string) =>
      page.evaluate((path) => {
        history.pushState(null, "", path);
        window.dispatchEvent(new PopStateEvent("popstate"));
      }, path);
    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(`${BACKEND_URL}/first/cydo-test-workspace/import`);
          await page
            .locator(".sidebar .sidebar-label", { hasText: marker })
            .click();
          const reply = page.locator(".message.user-message", {
            hasText: marker,
          });
          await expect(reply).toBeVisible({ timeout: 5000 });
          tid = Number(new URL(page.url()).pathname.split("/").at(-1));
          await expect
            .poll(() => replies, { timeout: 5000 })
            .toEqual(["task_history_start", "task_history_end"]);
          const second = `/second/cydo-test-workspace/task/${tid}`;
          await navigate(second);
          await expect
            .poll(() => errors, { timeout: 5000 })
            .toEqual(["History start_before exceeds history length"]);
          await expect(
            page.getByText("History start_before exceeds history length", {
              exact: true,
            }),
          ).toBeVisible();
          await expect
            .poll(() => requests, { timeout: 5000 })
            .toEqual(["first", "second"]);
          await navigate("/second/cydo-test-workspace/import");
          await expect(reply).toBeHidden({ timeout: 5000 });
          await navigate(second);
          await expect(page).toHaveURL(
            /\/second\/cydo-test-workspace\/task\/\d+$/,
          );
          await expect(reply).toBeVisible({ timeout: 5000 });
          expect(pageErrors).toEqual([]);
          await expect
            .poll(() => requests, { timeout: 5000 })
            .toEqual(["first", "second", "second"]);
          await expect
            .poll(() => replies, { timeout: 5000 })
            .toEqual([
              "task_history_start",
              "task_history_end",
              "task_history_start",
              "task_history_end",
            ]);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// Claude supplies the same native preview through three workspace routes.
test(
  "returns to the active import scope after another scope succeeds and a third fails",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("scope-overlap");
    const marker = "import-scope-overlap-marker";
    createClaudeSession(workerHome, `${workerHome}/.claude`, marker);
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      `workspaces:
  first:
    root: ${projectPath}
  second:
    root: ${projectPath}
  third:
    root: ${projectPath}
`,
    );
    let tid: number | undefined;
    let close: (() => Promise<void>) | undefined;
    let hold = false;
    let socketNumber = 0;
    const held: (() => void)[] = [];
    const requests: { socket: number; scope: string; resume: boolean }[] = [];
    const replies: { socket: number; type: string; message?: string }[] = [];
    const errors: Error[] = [];
    page.on("pageerror", (e) => errors.push(e));
    await page.routeWebSocket(
      (u) => u.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        const lane = ++socketNumber;
        close = () => socket.close();
        socket.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (
            frame.type === "request_history" &&
            (tid === undefined || frame.tid === tid)
          ) {
            requests.push({
              socket: lane,
              scope: frame.workspace,
              resume: !!frame.resume,
            });
            const send = () =>
              server.send(
                frame.workspace === "third"
                  ? JSON.stringify({ ...frame, start_before: 2147483647 })
                  : payload,
              );
            if (hold) held.push(send);
            else send();
          } else server.send(payload);
        });
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (
            (tid === undefined || frame.tid === tid) &&
            (frame.type?.startsWith("task_history_") ||
              (frame.type === "error" && frame.operation === "request_history"))
          )
            replies.push({
              socket: lane,
              type: frame.type,
              message: frame.message,
            });
          socket.send(payload);
        });
      },
    );
    const navigate = async (scope: string) => {
      const path = `/${scope}/cydo-test-workspace/task/${tid}`;
      await page.evaluate((path) => {
        history.pushState(null, "", path);
        window.dispatchEvent(new PopStateEvent("popstate"));
      }, path);
      await expect(page).toHaveURL(`${BACKEND_URL}${path}`);
      for (let i = 0; i < 4; i++)
        await page.evaluate(() => new Promise(requestAnimationFrame));
    };
    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(`${BACKEND_URL}/first/cydo-test-workspace/import`);
          await page
            .locator(".sidebar .sidebar-label", { hasText: marker })
            .click();
          const row = page.locator(".message.user-message", {
            hasText: marker,
          });
          await expect(row).toBeVisible();
          tid = Number(new URL(page.url()).pathname.split("/").at(-1));
          await expect
            .poll(() => replies.map((r) => r.type))
            .toEqual(["task_history_start", "task_history_end"]);
          hold = true;
          await navigate("second");
          await expect.poll(() => held.length).toBe(1);
          await navigate("third");
          await expect.poll(() => held.length).toBe(2);
          await navigate("first");
          await expect.poll(() => held.length).toBe(3);
          hold = false;
          held.forEach((send) => send());
          await expect(
            page.getByText("History start_before exceeds history length", {
              exact: true,
            }),
          ).toBeVisible();
          await expect
            .poll(() =>
              replies
                .filter((reply) => reply.socket === 1)
                .map((reply) => reply.type),
            )
            .toEqual([
              "task_history_start",
              "task_history_end",
              "task_history_start",
              "task_history_end",
              "error",
              "task_history_start",
              "task_history_end",
            ]);
          await expect(row).toHaveCount(1);
          for (let i = 0; i < 4; i++)
            await page.evaluate(() => new Promise(requestAnimationFrame));
          const prior = requests
            .filter((r) => r.socket === 1)
            .map((r) => r.scope);
          await close!();
          await expect
            .poll(() => requests.find((r) => r.socket === 2))
            .toBeTruthy();
          await expect(row).toBeVisible();
          expect(errors).toEqual([]);
          expect(requests.find((r) => r.socket === 2)?.scope).toEqual("first");
          expect(prior).toEqual(["first", "second", "third", "first"]);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// Claude supplies the real preview and rejects a request beyond its history.
test(
  "keeps a failed import scope empty after reconnect",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("native-error-reconnect");
    const marker = "scope-native-error-reconnect-marker";
    const sessionId = randomUUID();
    const firstProfile = `${workerHome}/.claude`;
    createClaudeSession(workerHome, firstProfile, marker, sessionId);
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      `workspaces:
  first:
    root: ${projectPath}
  second:
    root: ${projectPath}
`,
    );

    let tid: number | undefined;
    let lane = 0;
    let close: (() => Promise<void>) | undefined;
    const wire: Array<{
      lane: number;
      type: string;
      workspace?: string;
      resume?: boolean;
      message?: string;
    }> = [];
    const pageErrors: string[] = [];
    page.on("pageerror", (err) => pageErrors.push(err.message));
    await page.routeWebSocket(
      (u) => u.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        const socketLane = ++lane;
        close = () => socket.close();
        socket.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (
            frame.type === "request_history" &&
            (tid === undefined || frame.tid === tid)
          )
            wire.push({
              lane: socketLane,
              type: frame.type,
              workspace: frame.workspace,
              resume: Boolean(frame.resume),
            });
          server.send(
            frame.type === "request_history" && frame.workspace === "second"
              ? JSON.stringify({ ...frame, start_before: 2147483647 })
              : payload,
          );
        });
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (
            (tid === undefined || frame.tid === tid) &&
            (frame.type?.startsWith("task_history_") ||
              (frame.type === "error" && frame.operation === "request_history"))
          )
            wire.push({
              lane: socketLane,
              type: frame.type,
              message: frame.message,
            });
          socket.send(payload);
        });
      },
    );
    const denied = "History start_before exceeds history length";
    const navigate = (path: string) =>
      page.evaluate((path) => {
        history.pushState(null, "", path);
        window.dispatchEvent(new PopStateEvent("popstate"));
      }, path);

    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(`${BACKEND_URL}/first/cydo-test-workspace/import`);
          await page
            .locator(".sidebar .sidebar-label", { hasText: marker })
            .click();
          const row = page.locator(".message.user-message:visible", {
            hasText: marker,
          });
          await expect(row).toBeVisible();
          tid = Number(new URL(page.url()).pathname.split("/").at(-1));
          const firstPath = `/first/cydo-test-workspace/task/${tid}`;
          const secondPath = `/second/cydo-test-workspace/task/${tid}`;
          await navigate(secondPath);
          await expect
            .poll(
              () =>
                wire.find((x) => x.lane === 1 && x.type === "error")?.message,
            )
            .toContain(denied);
          await expect(page).toHaveURL(`${BACKEND_URL}${secondPath}`);
          await expect(page.getByText(denied, { exact: true })).toBeVisible();
          await page.getByRole("button", { name: "Dismiss", exact: true }).click();
          await close!();
          await expect
            .poll(
              () =>
                wire.find((x) => x.lane === 2 && x.type === "error")?.message,
            )
            .toContain(denied);
          await expect(page.getByText(denied, { exact: true })).toBeVisible();
          await expect(page).toHaveURL(`${BACKEND_URL}${secondPath}`);
          expect(wire.filter((frame) => frame.lane === 2)).toEqual([
            {
              lane: 2,
              type: "request_history",
              workspace: "second",
              resume: false,
            },
            { lane: 2, type: "error", message: denied },
          ]);
          await expect(row).toHaveCount(0);
          expect(pageErrors).toEqual([]);

          // A new visit to the approved scope must still work.
          await navigate(firstPath);
          await expect(page).toHaveURL(`${BACKEND_URL}${firstPath}`);
          await expect(row).toHaveCount(1);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);

// Claude supplies a native preview that can be promoted on the same task ID.
test(
  "reconnects with a full load after promoting a completed preview",
  { tag: "@claude-only" },
  async ({ page }) => {
    const { workDir, workerHome } = createWorkDir("promoted-preview-reconnect");
    const marker = "promoted-preview-reconnect-marker";
    createClaudeSession(workerHome, `${workerHome}/.claude`, marker);
    writeTestConfig(
      `${workerHome}/.config/cydo/config.yaml`,
      `workspaces:
  local:
    root: ${projectPath}
`,
    );
    let tid: number;
    let lane = 0;
    let close: (() => Promise<void>) | undefined;
    let holdRegular = false;
    const requests: { workspace: string; resume?: unknown }[] = [];
    const replies: string[] = [];
    const pushedTids: number[] = [];
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        const reconnecting = ++lane > 1;
        close = () => socket.close();
        socket.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (frame.type === "request_history" && frame.tid === tid) {
            if (reconnecting) requests.push(frame);
            else if (holdRegular) return;
          }
          server.send(payload);
        });
        server.onMessage((payload) => {
          const frame = JSON.parse(payload.toString());
          if (reconnecting && frame.type === "tasks_resume" && frame.history_tid)
            pushedTids.push(frame.history_tid);
          if (
            reconnecting &&
            frame.tid === tid &&
            frame.type?.startsWith("task_history_")
          )
            replies.push(frame.type);
          socket.send(payload);
        });
      },
    );
    try {
      await withBackendProcess(
        backendOptions(workDir, workerHome),
        async () => {
          await page.goto(`${BACKEND_URL}/local/cydo-test-workspace/import`);
          await page
            .locator(".sidebar .sidebar-label", { hasText: marker })
            .click();
          const row = page.locator(".message.user-message:visible", {
            hasText: marker,
          });
          await expect(row).toBeVisible();
          tid = Number(new URL(page.url()).pathname.split("/").at(-1));
          const promote = page.getByRole("button", { name: "Import Session" });
          holdRegular = true;
          await promote.click();
          await expect(promote).toHaveCount(0);
          await expect(
            page.locator(".btn-banner-resume:visible"),
          ).toBeVisible();
          expect(Number(new URL(page.url()).pathname.split("/").at(-1))).toBe(
            tid,
          );
          await close!();
          await expect
            .poll(() => replies)
            .toEqual(["task_history_start", "task_history_end"]);
          await expect(row).toHaveCount(1);
          expect(pushedTids).toEqual([tid]);
          expect(requests).toHaveLength(0);
        },
        { baseURL: BACKEND_URL },
      );
    } finally {
      rmSync(workDir, { recursive: true, force: true });
    }
  },
);
