import { test as base, expect } from "@playwright/test";
import type { Locator, Page, TestInfo } from "@playwright/test";
import { execFileSync, spawn } from "child_process";
import type { ChildProcess } from "child_process";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  statSync,
  symlinkSync,
} from "fs";
import { join } from "path";
import { writeTestConfig } from "./test-config";

type AgentType = "claude" | "codex" | "copilot";

export const defaultBackendDbPath = "/tmp/cydo-backend/data/cydo/cydo.db";

// Allow for commits stretched by host load. The bound detects a stuck lock.
const liveBackendDbBusyTimeoutMs = 60_000;

/**
 * Read a DB that a running backend may be writing. Rollback-journal commits
 * take PENDING and EXCLUSIVE locks, and the CLI defaults to no busy wait.
 * The timeout bounds the lock wait while execFileSync blocks the worker.
 */
export function queryLiveBackendDb<Row>(dbPath: string, sql: string): Row[] {
  const output = execFileSync(
    "sqlite3",
    [
      "-readonly",
      "-cmd",
      `.timeout ${liveBackendDbBusyTimeoutMs}`,
      "-json",
      dbPath,
      sql,
    ],
    { encoding: "utf8" },
  );
  return output === "" ? [] : JSON.parse(output);
}

export function currentTaskTid(page: Page): number {
  const match = page.url().match(/\/task\/(\d+)(?:$|[/?#])/);
  if (!match) throw new Error(`Could not extract tid from URL: ${page.url()}`);
  return Number(match[1]);
}

export function lookupTaskSession(tid: number): {
  sessionId: string;
  projectPath: string;
  agentType: AgentType;
} {
  const [row] = queryLiveBackendDb<{
    agent_session_id: string | null;
    project_path: string;
    agent_type: string;
  }>(
    defaultBackendDbPath,
    `SELECT agent_session_id, project_path, agent_type FROM tasks WHERE tid = ${tid};`,
  );
  if (!row) throw new Error(`No task row found for tid ${tid}`);
  const {
    agent_session_id: sessionId,
    project_path: projectPath,
    agent_type: agentType,
  } = row;
  if (
    agentType !== "claude" &&
    agentType !== "codex" &&
    agentType !== "copilot"
  )
    throw new Error(`Unexpected agent type ${agentType} for tid ${tid}`);
  if (sessionId === null)
    throw new Error(`Task ${tid} (${agentType}) has no agent session ID yet`);
  if (!sessionId || !projectPath)
    throw new Error(`Incomplete task row for tid ${tid}: ${JSON.stringify(row)}`);
  return { sessionId, projectPath, agentType };
}

export function findFileRecursive(
  root: string,
  predicate: (path: string) => boolean,
): string | null {
  for (const entry of readdirSync(root)) {
    const fullPath = join(root, entry);
    const stat = statSync(fullPath);
    if (stat.isDirectory()) {
      const nested = findFileRecursive(fullPath, predicate);
      if (nested) return nested;
      continue;
    }
    if (predicate(fullPath)) return fullPath;
  }
  return null;
}

export function historyPathForTask(tid: number): string {
  const { sessionId, projectPath, agentType } = lookupTaskSession(tid);
  switch (agentType) {
    case "claude":
      return `/tmp/claude-test-home/projects/${projectPath.replace(/\//g, "-")}/${sessionId}.jsonl`;
    case "codex": {
      const path = findFileRecursive(
        "/tmp/codex-test-home/sessions",
        (candidate) =>
          candidate.endsWith(".jsonl") &&
          candidate.endsWith(`${sessionId}.jsonl`),
      );
      if (!path) throw new Error(`Could not find Codex history file for ${sessionId}`);
      return path;
    }
    case "copilot":
      return `/tmp/copilot-test-home/session-state/${sessionId}/events.jsonl`;
  }
}

export function readHistoryFile(historyPath: string): string {
  if (!existsSync(historyPath))
    throw new Error(`History file does not exist: ${historyPath}`);
  return readFileSync(historyPath, "utf8");
}

/** Navigate to the welcome page, click +, and wait for the InputBox to be ready. */
export async function enterSession(page: Page) {
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  await expect(page.locator(".input-textarea:visible").first()).toBeEnabled({
    timeout: 15_000,
  });
}

/** Scope per-task controls to this pane because other loaded panes stay mounted while hidden. */
export function taskPane(page: Page, tid: number): Locator {
  return page.locator(`div[data-tid="${tid}"]`);
}

/** Send a message from whichever input is currently visible. */
export async function sendMessage(page: Page, text: string) {
  const input = page.locator(".input-textarea:visible").first();
  const inputBox = input.locator(
    "xpath=ancestor::div[contains(concat(' ', normalize-space(@class), ' '), ' input-box ')]",
  );
  await expect(input).toBeEnabled({ timeout: 15_000 });
  await input.click();
  await input.fill(text);
  const sendBtn = inputBox.locator(".btn-send");
  try {
    await expect(sendBtn).toBeVisible({ timeout: 2_000 });
    await expect(sendBtn).toBeEnabled({ timeout: 2_000 });
  } catch {
    await input.clear();
    await input.pressSequentially(text);
    await expect(sendBtn).toBeVisible({ timeout: 2_000 });
    await expect(sendBtn).toBeEnabled({ timeout: 2_000 });
  }
  await sendBtn.click();
}

/** Open the message's undo menu and wait for the preview to populate its items. */
export async function openUndoMenu(message: Locator): Promise<Locator> {
  await message.hover();
  await message.locator(".undo-btn").click();
  const menu = message.locator(".undo-menu");
  await expect(
    menu.getByRole("menuitem", { name: "Undo conversation", exact: true }),
  ).toBeVisible();
  return menu;
}

export async function chooseUndo(
  page: Page,
  label: "Undo conversation" | "Undo conversation + files" | "Undo files only",
) {
  await page
    .getByRole("menu", { name: "Undo", exact: true })
    .getByRole("menuitem", { name: label, exact: true })
    .click();
}

/** Locate top-level assistant text blocks by content (excludes nested tool markdown). */
export function assistantText(
  page: Page,
  textOrRegex: string | RegExp,
): Locator {
  return page.locator('[data-testid="assistant-text"]:visible', {
    hasText: textOrRegex,
  });
}

/** Locate the latest top-level assistant text block that matches content. */
export function lastAssistantText(
  page: Page,
  textOrRegex: string | RegExp,
): Locator {
  return assistantText(page, textOrRegex).last();
}

export function activeStatusBand(page: Page) {
  return page.locator("[style*='display: contents'] .status-band");
}

/** Kill the active session and wait for it to become inactive. */
export async function killSession(page: Page, agentType: AgentType) {
  await page.locator(".btn-banner-stop").click();
  await expect(page.locator(".btn-banner-archive")).toBeVisible();
}

/** Gracefully end the active session (closes stdin) and wait for it to archive. */
export async function endSession(page: Page) {
  await page.locator(".btn-banner-end").click();
  await expect(page.locator(".btn-banner-archive")).toBeVisible();
}

/** Assertion budget for agent responses. Deliberately the shared generous
 * budget (see playwright.config.ts): condition waits return the moment they
 * are satisfied, so this costs nothing on passing runs and stops contention
 * from failing correctness tests. */
export function responseTimeout(_agentType: AgentType): number {
  return 540_000;
}

export async function visibleHistory(page: Page) {
  return page
    .locator(".message-wrapper .message:not(.meta-message)")
    .allTextContents();
}

export async function installCydoE2eBridge(page: Page) {
  await page.addInitScript(() => {
    (window as Window & { __cydoE2e?: object }).__cydoE2e = {};
  });
}

type BrowserShellWord = { kind: "literal"; value: string } | { kind: string };

type BrowserShellParseResult =
  | {
      ok: true;
      document: {
        commands: Array<{
          name: BrowserShellWord;
          arguments: Array<{ word: BrowserShellWord }>;
          span: { start: number; end: number };
        }>;
      };
    }
  | { ok: false; reason: string };

export type ShellParseBridgeSummary =
  | {
      ok: true;
      source: string;
      commands: Array<{
        name: string;
        argv: Array<string | null>;
        span: { start: number; end: number };
      }>;
    }
  | { ok: false; source: string; reason: string };

export async function parseShellThroughBridge(
  page: Page,
  source: string,
): Promise<ShellParseBridgeSummary> {
  return page.evaluate(async (source): Promise<ShellParseBridgeSummary> => {
    const bridge = (
      window as Window & {
        __cydoE2e?: {
          parseShell?: (source: string) => Promise<BrowserShellParseResult>;
        };
      }
    ).__cydoE2e;
    if (bridge?.parseShell === undefined)
      throw new Error("CyDo e2e shell parser bridge unavailable");

    const result = await bridge.parseShell(source);
    if (!result.ok) return { ok: false, source, reason: result.reason };

    const commands = result.document.commands.map((command) => {
      if (command.name.kind !== "literal")
        throw new Error(
          "CyDo e2e shell parser returned a nonliteral command name",
        );
      return {
        name: command.name.value,
        argv: [
          command.name.value,
          ...command.arguments.map((argument) =>
            argument.word.kind === "literal" ? argument.word.value : null,
          ),
        ],
        span: command.span,
      };
    });

    return { ok: true, source, commands };
  }, source);
}

export async function forkThroughBridge(page: Page, tid: number, anchor: string) {
  await page.evaluate(({ tid, anchor }) => {
    if (!window.__cydoE2e?.fork) throw new Error("CyDo e2e fork bridge unavailable");
    window.__cydoE2e.fork(tid, anchor);
  }, { tid, anchor });
}

export async function undoThroughBridge(
  page: Page,
  tid: number,
  anchor: string,
  dryRun: boolean,
  revertFiles: boolean,
) {
  await page.evaluate(({ tid, anchor, dryRun, revertFiles }) => {
    if (!window.__cydoE2e?.undo)
      throw new Error("CyDo e2e undo bridge unavailable");
    window.__cydoE2e.undo(tid, anchor, dryRun, true, revertFiles);
  }, { tid, anchor, dryRun, revertFiles });
}

type TestFixtures = {
  agentType: AgentType;
  backend: {
    port: number;
    baseURL: string;
    pid: number;
    wsDir: string;
    cwd: string;
    env: NodeJS.ProcessEnv;
    executable: string;
    controlSocket: string;
    restart: () => Promise<void>;
  };
  backendEnv: Record<string, string>;
  cydoConfig: string | undefined;
  auth: { mode: "disabled" } | { mode: "locked" } | { mode: "password"; password: string };
};

/**
 * Extended test fixture that:
 * - Starts a per-test CyDo backend on fixed port 3940 (test-scoped)
 * - Overrides baseURL to point to the backend
 * - Automatically asserts no unknown message types appear during any test
 *
 * With per-derivation Nix isolation, there is exactly one test running per
 * sandbox. No dynamic ports, unique workdirs, or process group draining needed.
 */
export const test = base.extend<TestFixtures>({
  backendEnv: [{}, { option: true }],
  cydoConfig: [undefined, { option: true }],
  auth: [{ mode: "disabled" }, { option: true }],

  backend: async ({ backendEnv, auth, cydoConfig }, use, testInfo: TestInfo) => {
    const workDir = "/tmp/cydo-backend";
    const runtimeDir = `${workDir}/runtime`;
    mkdirSync(`${workDir}/data`, { recursive: true });
    symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);

    if (cydoConfig !== undefined) {
      writeTestConfig("/tmp/playwright-home/.config/cydo/config.yaml", cydoConfig);
    }

    const env: NodeJS.ProcessEnv = {
      ...process.env,
      ...backendEnv,
      XDG_DATA_HOME: `${workDir}/data`,
      XDG_RUNTIME_DIR: runtimeDir,
    };
    const cydo = process.env.CYDO_BIN!;
    const controlSocket = join(runtimeDir, "cydo", "control", "control.sock");
    if (auth.mode === "disabled") env.CYDO_AUTH = "disabled";
    if (auth.mode === "password")
      execFileSync(cydo, ["passwd"], { cwd: workDir, env, input: `${auth.password}\n` });

    const baseURL = "http://localhost:3940";
    const start = async () => {
      const proc = spawn(cydo, [], {
        detached: true,
        cwd: workDir,
        env,
        stdio: ["ignore", "inherit", "inherit"],
      });

      // Poll for readiness
      const READY_TIMEOUT_MS = 60_000;
      const pollInterval = 500;
      const maxAttempts = READY_TIMEOUT_MS / pollInterval;
      let ready = false;
      try {
        for (let i = 0; i < maxAttempts; i++) {
          try {
            const res = await fetch(baseURL);
            if (res.ok || res.status < 500) {
              ready = true;
              return proc;
            }
          } catch {
            // not ready yet
          }
          if (proc.exitCode !== null || proc.signalCode !== null) {
            throw new Error(`CyDo backend exited before readiness: ${proc.signalCode ?? proc.exitCode}`);
          }
          await new Promise((r) => setTimeout(r, pollInterval));
        }
        throw new Error(`Backend did not become ready within ${READY_TIMEOUT_MS}ms`);
      } finally {
        if (!ready && proc.exitCode === null && proc.signalCode === null) {
          await killBackend(proc);
        }
      }
    };

    const stop = async (proc: ChildProcess) => {
      // SIGTERM the process group and wait for exit.
      // Acceptable outcomes:
      //   - clean exit (code === 0, signal === null) — backend handled SIGTERM.
      //   - terminated by SIGTERM (signal === "SIGTERM", code === null) — kernel
      //     delivered the signal before the backend's handler ran, or the handler
      //     re-raised. Both are normal.
      // Any other exit (non-zero code, or any other signal) indicates an abnormal
      // shutdown — including uncaught Throwables escaping main() (which exit with
      // a non-zero code and no signal).
      if (proc.exitCode === null && proc.signalCode === null) {
        await killBackend(proc);
      }
      const { exitCode: code, signalCode: signal } = proc;
      if (signal !== null && signal !== "SIGTERM") {
        throw new Error(`Backend exited with unexpected signal: ${signal}`);
      }
      if (signal === null && code !== 0) {
        throw new Error(`Backend exited abnormally with code ${code} (no signal)`);
      }
    };

    let proc = await start();
    try {
      await use({
        port: 3940,
        baseURL,
        get pid() {
          return proc.pid!;
        },
        wsDir: "/tmp/cydo-test-workspace",
        cwd: workDir,
        env,
        executable: cydo,
        controlSocket,
        restart: async () => {
          await stop(proc);
          proc = await start();
        },
      });
    } finally {
      await stop(proc);
    }
  },

  baseURL: async ({ backend }, use) => {
    await use(backend.baseURL);
  },

  agentType: async ({}, use, testInfo) => {
    const at = (testInfo.project.use as any).agentType ?? "claude";
    await use(at);
  },

  page: async ({ page }, use, testInfo: TestInfo) => {
    // page-level waits (waitForEvent and friends) share the assertion budget
    page.setDefaultTimeout(540_000);
    const pageErrors: string[] = [];
    page.on("console", (msg) =>
      console.error(`[browser] console.${msg.type()}: ${msg.text()}`),
    );
    page.on("pageerror", (error) => {
      const stack = error.stack ? `\n${error.stack}` : "";
      pageErrors.push(`${error.name}: ${error.message}${stack}`);
    });

    await use(page);

    if (pageErrors.length > 0) {
      expect(
        pageErrors,
        `Uncaught page errors:\n${pageErrors.join("\n---\n")}`,
      ).toEqual([]);
    }

    // After the test body: assert that the agent produced nothing CyDo
    // does not understand. Dev mode (on in every e2e config) renders such
    // data; collect all of it so one failing run lists everything an agent
    // upgrade introduced.
    await expectNoUnknownAgentData(page);
  },
});

export async function expectNoUnknownAgentData(page: Page) {
  const unknownData: string[] = [];
  const collect = async (label: string, selector: string, hasText?: RegExp) => {
    const nodes = page.locator(selector, hasText ? { hasText } : {});
    const texts = new Set(
      (await nodes.allInnerTexts()).map((text) =>
        text.replace(/\s+/g, " ").trim().slice(0, 400),
      ),
    );
    for (const text of texts) unknownData.push(`${label}: ${text}`);
  };
  await collect(
    "Protocol error",
    ".message.system-message",
    /Unknown message type/,
  );
  await collect(
    "Unrecognized",
    ".message.system-message",
    /Unrecognized agent data|Unknown system subtype/,
  );
  await collect("Unknown block", ".unknown-block");
  await collect("Unknown tool result fields", ".unknown-result-fields");
  await collect("Unknown extra fields", ".unknown-extra-fields");
  expect(
    unknownData,
    `Unknown agent data rendered in DOM:\n${unknownData.join("\n---\n")}`,
  ).toEqual([]);
}

test.beforeEach(async ({}, testInfo) => {
  // Tag-based agent gating. testInfo.tags preserves the leading "@" at runtime
  // (it is stripped only in `playwright --list --reporter=json` output).
  const agentType = testInfo.project.name;
  const tags = testInfo.tags;

  const onlyAgents = tags
    .filter((t) => t.startsWith("@") && t.endsWith("-only"))
    .map((t) => t.slice(1, -"-only".length));

  if (onlyAgents.length > 0) {
    test.skip(
      !onlyAgents.includes(agentType),
      `requires one of: ${onlyAgents.join(", ")}`,
    );
  }

  for (const t of tags) {
    if (t.startsWith("@no-")) {
      const forbid = t.slice("@no-".length);
      test.skip(agentType === forbid, `not on ${forbid}`);
    }
  }
});

/** Send SIGTERM to a backend process group and wait for it to exit. */
export async function killBackend(proc: ChildProcess): Promise<void> {
  const exitPromise = new Promise<void>((r) => proc.on("exit", () => r()));
  try {
    process.kill(-proc.pid!, "SIGTERM");
  } catch {
    // already gone
  }
  await exitPromise;
}

/** Read and parse every record from the Codex rollout JSONL for the given task. */
export function codexRolloutRecords(tid: number): any[] {
  const task = lookupTaskSession(tid);
  if (task.agentType !== "codex")
    throw new Error(`Task ${tid} is not a Codex task: ${task.agentType}`);
  const raw = readHistoryFile(historyPathForTask(tid));
  const lines = raw.split("\n");
  // Codex may be mid-append; a file not ending in a newline has a torn final
  // line that would fail JSON.parse, so drop it rather than parse garbage.
  if (!raw.endsWith("\n")) lines.pop();
  return lines.filter((line) => line.length > 0).map((line) => JSON.parse(line));
}

/** The error-branch sibling of openUndoDialogForUserMessage in undo-codex-alive.spec.ts. */
export async function expectUndoRefusalForUserMessage(
  page: Page,
  userText: string,
  expectedMessage: string,
): Promise<void> {
  // Duplicates openUndoDialogForUserMessage's wrapper-locating block rather than
  // sharing it: that helper lives above line 72 of undo-codex-alive.spec.ts,
  // and deduping would delete lines there, renumbering the pinned check attributes.
  const userMsg = page
    .locator(".message-wrapper:visible", {
      has: page.locator(
        ".message.user-message:visible:not(.pending):not(.meta-message)",
        { hasText: userText },
      ),
    })
    .last();
  await userMsg.hover();
  await expect(userMsg.locator(".undo-btn")).toBeVisible();
  await userMsg.locator(".undo-btn").click();
  const errorDialog = page.locator(".command-error-dialog");
  await expect(page.locator(".command-error-message:visible")).toHaveText(
    expectedMessage,
  );
  await errorDialog.getByRole("button", { name: "Dismiss" }).click();
  await expect(errorDialog).not.toBeVisible();
}

export { expect } from "@playwright/test";
export type { Locator, Page } from "@playwright/test";
export type { AgentType };
