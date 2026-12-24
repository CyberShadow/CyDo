import { readMockCapture } from "../../web/src/test-support/appendLogs";
import type { WsMessage } from "../../web/src/protocol";
import { expect } from "@playwright/test";
import type { Locator, Page, TestInfo } from "@playwright/test";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { test as base, waitForObservedTaskAlive, type AgentType } from "../playwright-fixtures";
import { withBackend, type BackendAuth, type TestBackend } from "../lib/backend";
import { defaultBackendDbPath, findTaskSession } from "../lib/history";
import { systemMessageOutcomes } from "../lib/cydo-outcome";
import type { TaskEventSeqEnvelope } from "../../web/src/protocol";

export { forkTask } from "../playwright-fixtures";

export {
  codexRolloutRecords,
  findFileRecursive,
  historyPathForTask,
  defaultBackendDbPath,
  queryLiveBackendDb,
  lookupTaskSession,
  readHistoryFile,
} from "../lib/history";

export function currentTaskTid(page: Page): number {
  const match = page.url().match(/\/task\/(\d+)(?:$|[/?#])/);
  if (!match) throw new Error(`Could not extract tid from URL: ${page.url()}`);
  return Number(match[1]);
}

/** Create a task from the New Task page and return its tid once it is open and listed.
 * Do not look for a new sidebar row instead: after a load the sidebar can still be filling in. */
export async function composeTask(
  page: Page,
  compose: () => Promise<void>,
): Promise<number> {
  await expect(page).not.toHaveURL(/\/task\/\d+/);
  await compose();
  await expect(page).toHaveURL(/\/task\/\d+(?:$|[/?#])/);
  const tid = currentTaskTid(page);
  await expect(page.locator(`.sidebar-item[data-tid="${tid}"]`)).toHaveCount(1);
  return tid;
}

/** Navigate to the welcome page, click +, and wait for the InputBox to be ready. */
export async function enterSession(page: Page) {
  await page.goto("/");
  await page.locator('a[title="New task"]').first().click();
  await expect(page.locator(".input-textarea:visible").first()).toBeEnabled();
}

export async function expectTaskSettingsScroll(
  panel: Locator,
  headerControls: Locator[],
) {
  const header = panel.locator(":scope > header");
  const body = panel.locator(".task-panel-body");
  const setting = panel.getByRole("combobox", { name: "Model", exact: true });

  await body.evaluate((element) => {
    element.scrollTop = element.scrollHeight;
  });
  const headerBottom = await header.evaluate(
    (element) => element.getBoundingClientRect().bottom,
  );
  expect((await setting.boundingBox())!.y).toBeLessThan(headerBottom);
  for (const control of headerControls) {
    await expect(control).toBeInViewport({ ratio: 1 });
  }
  await setting.evaluate((element) => {
    element.scrollIntoView({ block: "nearest" });
  });
  await expect(setting).toBeInViewport({ ratio: 1 });
  expect((await setting.boundingBox())!.y).toBeGreaterThanOrEqual(headerBottom);
}

/** Scope per-task controls to this pane because other loaded panes stay mounted while hidden. */
export function taskPane(page: Page, tid: number): Locator {
  return page.locator(`div[data-tid="${tid}"]`);
}

/** Wait for the composer to finish processing before sending a new turn. */
export function sendMessage(scope: Page | Locator, text: string) {
  return submitMessage(scope, text, true);
}

/** Send through the composer while the current turn is still active. */
export function steerMessage(scope: Page | Locator, text: string) {
  return submitMessage(scope, text, false);
}

async function submitMessage(
  scope: Page | Locator,
  text: string,
  waitForIdle: boolean,
) {
  const input = scope.locator(".input-textarea:visible").first();
  const inputBox = input.locator(
    "xpath=ancestor::div[contains(concat(' ', normalize-space(@class), ' '), ' input-box ')]",
  );
  if (waitForIdle) await expect(inputBox.locator(".btn-stop")).toHaveCount(0);
  await expect(input).toBeEnabled();
  await input.click();
  await input.fill(text);
  const sendBtn = inputBox.locator(".btn-send");
  await expect(input).toHaveValue(text);
  await expect(sendBtn).toBeEnabled();
  await sendBtn.click();
}

/** The user row of a steer the agent has accepted, whether or not it has read it yet. */
export function acceptedSteer(scope: Page | Locator, text: string) {
  return scope
    .locator(
      ".user-message.ack-2:visible, .user-message:visible:not(.pending)",
      { hasText: text },
    )
    .last();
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

/** Wait for the replacement history to return the undone prompts to the composer. */
export async function expectReturnedPrompts(
  scope: Page | Locator,
  prompts: readonly string[],
) {
  await expect(scope.locator(".input-textarea:visible").first()).toHaveValue(
    prompts.join("\n\n"),
  );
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

/** The task bar's panel toggle, whose name also says when settings differ. */
export function taskDetailsToggle(scope: Page | Locator) {
  return scope.getByRole("button", {
    name: /^Task details( — custom settings)?$/,
  });
}

export function activeStatusBand(page: Page) {
  return page.locator("[style*='display: contents'] .status-band");
}

/** Flush pending paint frames and Preact passive effects queued after them. */
export async function flushRendering(page: Page) {
  await page.evaluate(
    () =>
      new Promise<void>((resolve) => {
        requestAnimationFrame(() => {
          requestAnimationFrame(() => setTimeout(resolve, 0));
        });
      }),
  );
}

export async function killTask(
  view: Pick<Page, "getByRole">,
  scope: NonNullable<WsMessage["scope"]> = "task",
) {
  await view.getByRole("button", { name: "Kill", exact: true }).click();
  const menu = view.getByRole("menu", { name: "Kill", exact: true });
  await menu
    .getByRole("menuitem", {
      name: scope === "task" ? "Kill task" : /^Kill (task and )?children$/,
      exact: true,
    })
    .click();
}

export function waitForTaskAlive(
  page: Page,
  alive: boolean,
  tid = currentTaskTid(page),
) {
  return waitForObservedTaskAlive(page, tid, alive);
}

/** Kill once CyDo has persisted the task's native session ID, so the killed
 * task is resumable. Killing a new Copilot task before its first prompt is
 * confirmed can leave it non-resumable. */
export async function killResumableTask(
  view: Pick<Page, "getByRole">,
  tid: number,
  scope?: NonNullable<WsMessage["scope"]>,
) {
  await expect
    .poll(() => findTaskSession(tid, defaultBackendDbPath)?.sessionId)
    .toBeTruthy();
  await killTask(view, scope);
}

/** killSession for a task the test resumes afterwards. */
export async function killResumableSession(page: Page) {
  const tid = currentTaskTid(page);
  const pane = taskPane(page, tid);
  await killResumableTask(pane, tid);
  await waitForTaskAlive(page, false, tid);
}

/** Kill the active session and wait for it to become inactive. */
export async function killSession(page: Page, agentType: AgentType) {
  const tid = currentTaskTid(page);
  const pane = taskPane(page, tid);
  await killTask(pane);
  await waitForTaskAlive(page, false, tid);
}

/** Gracefully end the active session and wait for its process to stop. */
export async function endSession(page: Page) {
  const tid = currentTaskTid(page);
  const pane = taskPane(page, tid);
  await pane.locator(".btn-banner-end").click();
  await waitForTaskAlive(page, false, tid);
}

/** Assertion budget for agent responses. Deliberately the shared generous
 * budget (see playwright.config.ts): condition waits return the moment they
 * are satisfied, so this costs nothing on passing runs and stops contention
 * from failing correctness tests. */
export function responseTimeout(_agentType: AgentType): number {
  return hangTimeout;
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
  backend: TestBackend;
  backendEnv: Record<string, string>;
  backendLog: string | undefined;
  cydoConfig: string | undefined;
  auth: BackendAuth;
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
  backendLog: [undefined, { option: true }],
  cydoConfig: [undefined, { option: true }],
  auth: [{ mode: "disabled" }, { option: true }],

  backend: async ({ backendEnv, backendLog, auth, cydoConfig, validateAgentTags }, use) => {
    await withBackend(backendEnv, use, { auth, cydoConfig, logPath: backendLog });
  },

  baseURL: async ({ backend }, use) => {
    await use(backend.baseURL);
  },

  page: async ({ page }, use, testInfo: TestInfo) => {
    // page-level waits (waitForEvent and friends) share the assertion budget
    page.setDefaultTimeout(hangTimeout);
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
      (await nodes.allTextContents()).map((text) =>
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
  // Matches agentMessageHandlingFailedSubject in codex/app_server.d.
  await collect(
    "Agent message handling failed",
    ".diagnostic-error .error-block-label",
    /^Agent message handling failed$/,
  );
  await collect("Unknown block", ".unknown-block");
  await collect("Unknown tool result fields", ".unknown-result-fields");
  await collect("Unknown extra fields", ".unknown-extra-fields");
  expect(
    unknownData,
    `Unknown agent data rendered in DOM:\n${unknownData.join("\n---\n")}`,
  ).toEqual([]);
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

export function anthropicPromptRequest(matches: (text: string) => boolean): {
  userText: string;
  systemTextBlocks: string[];
} {
  const request = readMockCapture<{
    userText: string;
    systemTextBlocks: string[];
  }>("anthropic").findLast(
    (record) => typeof record.userText === "string" && matches(record.userText),
  );
  if (!request) throw new Error("No matching Anthropic provider request");
  return request;
}

export type DeliveredOutcome = Record<string, unknown>;

/**
 * agy declares `toolCallWaitUnbounded = false`: call outcomes reach a task as
 * system messages. Collects them in the shape of `observeDeliveredOutcomes`.
 */
export function observeDeliveredOutcomes(
  page: Page,
  tid = 1,
): DeliveredOutcome[][] {
  const outcomes: DeliveredOutcome[][] = [];
  page.on("websocket", (ws) => {
    ws.on("framereceived", ({ payload }) => {
      const data = JSON.parse(payload.toString()) as Partial<
        Pick<TaskEventSeqEnvelope, "tid" | "event">
      >;
      const event = data.event;
      if (
        data.tid !== tid ||
        event?.type !== "item/started" ||
        event.item_type !== "user_message" ||
        event.is_replay
      )
        return;
      const content =
        event.text ??
        event.content?.map((block) => block.text ?? "").join("") ??
        "";
      for (const meta of event.meta ?? []) {
        const items = systemMessageOutcomes(meta, content);
        if (items.length) outcomes.push(items);
      }
    });
  });
  return outcomes;
}

/** Wait for a delivered outcome, which must arrive exactly once. */
export async function waitForDeliveredOutcome(
  outcomes: DeliveredOutcome[][],
  expected: DeliveredOutcome,
): Promise<DeliveredOutcome> {
  const found = () =>
    outcomes
      .flat()
      .filter((item) =>
        Object.entries(expected).every(([key, value]) => item[key] === value),
      );
  await expect.poll(() => found().length).toBe(1);
  return found()[0]!;
}

/** The collapsed divider of each batch-results system message. */
export function resultsDivider(page: Page): Locator {
  return page
    .locator('[style*="display: contents"] .message-list .system-user-label')
    .filter({ hasText: /^Sub-task results$/ });
}
