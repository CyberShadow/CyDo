import { readFileSync, rmSync, writeFileSync } from "node:fs";
import type { Locator, Page } from "@playwright/test";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  steerMessage,
  taskDetailsToggle,
  endSession,
  lastAssistantText,
  responseTimeout,
  currentTaskTid,
  historyPathForTask,
  readHistoryFile,
  openUndoMenu,
  chooseUndo,
  expectNoUnknownAgentData,
  type AgentType,
} from "./fixtures";

import { claudeHasEnqueued, enableClaudePromptSnapshots } from "../lib/history";

type TranscriptRow = {
  type: string;
  subtype?: string;
  uuid: string;
  parentUuid?: string;
  isSidechain?: boolean;
  rewound?: boolean;
  cutUuid?: string;
  leafUuid?: string;
  attachment?: { type: string; hookEvent?: string; prompt?: string };
  rendered?: { content: string }[];
  message?: {
    content:
      | string
      | {
          type: string;
          id?: string;
          tool_use_id?: string;
          input?: { command?: string };
        }[];
  };
};

function transcript(page: Page): TranscriptRow[] {
  return readHistoryFile(historyPathForTask(currentTaskTid(page)))
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line));
}

function attachments(rows: TranscriptRow[]) {
  return rows.filter((row) => row.type === "attachment" && !row.isSidechain);
}

function renderedTexts(rows: TranscriptRow[]) {
  return rows.flatMap(
    (row) => row.rendered?.map(({ content }) => content) ?? [],
  );
}

function chainedAttachments(rows: TranscriptRow[], root: TranscriptRow) {
  const parents = new Set([root.uuid]);
  return attachments(rows).filter((row) => {
    if (!parents.has(row.parentUuid!)) return false;
    parents.add(row.uuid);
    return true;
  });
}

function messageContaining(page: Page, content: Locator) {
  return page.locator(".message-list-inner > .message-wrapper").filter({
    has: content,
  });
}

function promptMessage(page: Page, text: string) {
  return messageContaining(
    page,
    page.locator(".user-message:not(.meta-message)", { hasText: text }),
  );
}

type SourceContext = {
  uuid: string;
  category: string;
  kind: "model_context" | "bookkeeping";
};

async function messageSource(message: Locator, checkRaw = false) {
  // Opening View source replaces the content used to locate this message.
  const id = await message.getAttribute("id");
  expect(id).toBeTruthy();
  const wrapper = message.page().locator(`[id=${JSON.stringify(id)}]`);
  const button = wrapper.locator(":scope > .message-actions .view-source-btn");
  await button.press("Enter");
  const view = wrapper.locator(":scope > .source-view");
  await expect(view).toBeVisible();
  const seqs = await view.locator(".source-event-seq").allTextContents();
  const events = view.locator(".source-event").filter({
    has: view
      .page()
      .locator(".source-event-type", { hasText: /^agent\/context$/ }),
  });
  const context: SourceContext[] = [];
  for (const event of await events.all()) {
    await event.locator(".source-event-header").click();
    const pre = event.locator(".source-event-body pre");
    const { uuid, category, kind } = JSON.parse(
      (await pre.textContent())!,
    ) as SourceContext;
    if (checkRaw && context.length === 0) {
      await event.getByRole("button", { name: "Raw", exact: true }).click();
      await expect(pre).toBeVisible();
      expect(JSON.parse((await pre.textContent())!)).toMatchObject({
        uuid,
        type: "attachment",
      });
    }
    context.push({ uuid, category, kind });
  }
  await button.press("Enter");
  await expect(view).toHaveCount(0);
  return { seqs, context };
}

async function disclosureSnapshot(page: Page) {
  const disclosures = [];
  for (const box of await page
    .locator(".message-list-inner .context-disclosure")
    .all()) {
    const summary = box.locator("summary");
    const text = (await summary.textContent())!.trim();
    const variant = await box.evaluate((element) =>
      ["setup", "line", "footer"].find((name) =>
        element.classList.contains(`context-disclosure-${name}`),
      ),
    );
    expect(variant).toBeDefined();
    await summary.click();
    await expect(box.locator("pre").first()).toBeVisible();
    disclosures.push({
      variant,
      summary: text,
      texts: await box.locator("pre").allTextContents(),
    });
    await summary.click();
    await expect(box.locator("pre")).toHaveCount(0);
  }
  return disclosures;
}

async function snapshot(page: Page) {
  const disclosures = await disclosureSnapshot(page);
  const sources = [];
  for (const message of await page
    .locator(".message-list-inner > .message-wrapper")
    .all()) {
    const button = message.locator(
      ":scope > .message-actions .view-source-btn",
    );
    const source = (await button.count())
      ? await messageSource(message)
      : { context: [], seqs: [] };
    const nativeId = source.context.length
      ? await message.getAttribute("data-native-id")
      : null;
    if (source.context.length) expect(nativeId).toBeTruthy();
    sources.push({ ...source, nativeId });
  }
  return {
    disclosures,
    context: sources.map(({ nativeId, context }) => ({
      nativeId,
      records: context.map(({ uuid, category, kind }) => [
        uuid,
        category,
        kind,
      ]),
    })),
    seqs: sources.map(({ seqs }) => seqs),
  };
}

async function expectReplayParity(
  page: Page,
  agentType: AgentType,
  ready: Locator,
  live: Awaited<ReturnType<typeof snapshot>>,
  options: { checkView?: () => Promise<void>; checkSeqs?: boolean } = {},
) {
  const timeout = responseTimeout(agentType);
  await page.reload();
  await expect(ready).toBeVisible({ timeout });
  await options.checkView?.();
  const { seqs, ...reloaded } = await snapshot(page);
  const { seqs: liveSeqs, ...expected } = live;
  expect(reloaded).toEqual(expected);
  if (options.checkSeqs) expect(seqs).toEqual(liveSeqs);

  await endSession(page);
  await page.reload();
  await expect(ready).toBeVisible({ timeout });
  await options.checkView?.();
  const replayed = await snapshot(page);
  expect(replayed.disclosures).toEqual(expected.disclosures);
  expect(replayed.context.filter(({ records }) => records.length > 0)).toEqual(
    expected.context.filter(({ records }) => records.length > 0),
  );
}

const settingsPath = "/tmp/claude-test-home/settings.json";

function installHooks(hooks: Record<string, unknown>) {
  const original = readFileSync(settingsPath, "utf8");
  const settings = JSON.parse(original);
  writeFileSync(
    settingsPath,
    JSON.stringify({ ...settings, hooks: { ...settings.hooks, ...hooks } }),
  );
  return () => writeFileSync(settingsPath, original);
}

// Claude-only: exercises Claude hook context attachments and source records.
test(
  "Claude discloses hook context and preserves each attachment in View source",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const firstPrompt = "run command echo ctx-tool";
    const release = "/tmp/cydo-test-workspace/context-disclosure-tool.release";
    const slowCommand = `while [ ! -f ${release} ]; do sleep 0.1; done; echo ctx-queued`;
    const queued = 'Please reply with "QUEUED"';
    const two = 'Please reply with "TWO"';
    const timeout = responseTimeout(agentType);
    const hook = (name: string, marker: string) => ({
      type: "command",
      command: `echo '${JSON.stringify({
        hookSpecificOutput: { hookEventName: name, additionalContext: marker },
      })}'`,
    });

    const restoreSettings = installHooks({
      SessionStart: [{ hooks: [hook("SessionStart", "ctx-start-marker")] }],
      UserPromptSubmit: [
        { hooks: [{ type: "command", command: "echo ctx-prompt-marker" }] },
      ],
      PostToolUse: [
        { matcher: "Bash", hooks: [hook("PostToolUse", "ctx-tool-marker")] },
      ],
    });
    const restoreMaster = enableClaudePromptSnapshots();
    try {
      await enterSession(page);
      await sendMessage(page, firstPrompt);
      await expect(lastAssistantText(page, /^Done\.$/)).toBeVisible({
        timeout,
      });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      await sendMessage(page, `run command ${slowCommand}`);
      const slowBash = page.locator(".tool-call", { hasText: slowCommand });
      await expect(slowBash).toBeVisible({ timeout });
      await expect(slowBash.locator(".tool-result-header")).toHaveCount(0);
      await steerMessage(page, queued);
      const tid = currentTaskTid(page);
      await expect
        .poll(() => claudeHasEnqueued(tid, queued), { timeout })
        .toBe(true);
      writeFileSync(release, "");
      await expect
        .poll(
          () =>
            attachments(transcript(page)).some(
              (row) =>
                row.attachment?.type === "queued_command" &&
                row.attachment.prompt === queued,
            ),
          { timeout },
        )
        .toBe(true);
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      await sendMessage(page, two);
      await expect(lastAssistantText(page, /^TWO$/)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });

      const setup = page.locator(".context-disclosure-setup");
      await expect(setup).toHaveCount(1);
      await expect(setup.locator("summary")).toHaveText(
        /^Session context:.*\(\d+ · \d+ (?:KB|B)\)$/,
      );
      const first = promptMessage(page, firstPrompt);
      const aboveFirst = first.locator("xpath=preceding-sibling::*[1]");
      await expect(aboveFirst).toHaveClass(/context-disclosure-setup/);
      await expect(first.locator(".context-disclosure-line")).toHaveCount(0);

      const rows = transcript(page);
      const findTool = (command: string) =>
        rows
          .flatMap(({ message }) =>
            Array.isArray(message?.content) ? message.content : [],
          )
          .find(
            (item) =>
              item.type === "tool_use" && item.input?.command === command,
          );
      const firstTool = findTool("echo ctx-tool");
      const queuedTool = findTool(slowCommand);
      expect(firstTool?.id).toBeTruthy();
      expect(queuedTool?.id).toBeTruthy();
      const firstBash = page.locator(
        `[id=${JSON.stringify(`tool-${firstTool!.id}`)}]`,
      );
      const queuedBash = page.locator(
        `[id=${JSON.stringify(`tool-${queuedTool!.id}`)}]`,
      );
      const footer = firstBash.locator(".context-disclosure-footer");
      await expect(footer.locator("summary")).toContainText(
        "hook_additional_context",
      );
      await expect(firstBash.locator(".tool-result-container")).toBeVisible();
      await firstBash.locator(".tool-result-header").click();
      await expect(firstBash.locator(".tool-result-container")).toHaveCount(0);
      await expect(footer).toBeVisible();
      const line = promptMessage(page, two).locator(
        ".context-disclosure-line summary",
      );
      const twoRow = rows.find(
        (row) => row.type === "user" && row.message?.content === two,
      )!;
      const twoCategories = new Set(
        chainedAttachments(rows, twoRow)
          .filter((row) => row.rendered?.length)
          .map((row) => row.attachment!.type),
      );
      expect(twoCategories.has("hook_success")).toBe(true);
      for (const category of twoCategories)
        await expect(line).toContainText(category);
      await expect(page.locator(".context-disclosure[open]")).toHaveCount(0);
      await expect(page.locator(".message-list-inner")).not.toContainText(
        /ctx-\w+-marker/,
      );
      expect(
        (
          await page.locator(".context-disclosure summary").allTextContents()
        ).join("\n"),
      ).not.toMatch(/prompt_snapshot|queued_command/);

      const start = attachments(rows).find(
        (row) =>
          row.attachment?.type === "hook_additional_context" &&
          renderedTexts([row]).some((text) =>
            text.includes("ctx-start-marker"),
          ),
      )!;
      const visible = await disclosureSnapshot(page);
      const startTexts = renderedTexts([start]);
      expect(startTexts).toHaveLength(1);
      expect(startTexts[0]).toContain("<system-reminder>");
      expect(
        visible.find(({ variant }) => variant === "setup")?.texts,
      ).toContain(startTexts[0]);
      const nativeTexts = new Set(renderedTexts(rows));
      for (const disclosure of visible)
        for (const text of disclosure.texts)
          expect(nativeTexts.has(text)).toBe(true);

      const firstResult = rows.find(
        (row) =>
          Array.isArray(row.message?.content) &&
          row.message.content.some(
            (item) =>
              item.type === "tool_result" && item.tool_use_id === firstTool!.id,
          ),
      )!;
      await footer.locator("summary").click();
      await expect(footer.locator("pre").first()).toBeVisible();
      expect(await footer.locator("pre").allTextContents()).toEqual(
        renderedTexts(chainedAttachments(rows, firstResult)),
      );
      await footer.locator("summary").click();

      const startupHook = attachments(rows).find(
        (row) =>
          row.attachment?.type === "hook_success" &&
          row.attachment.hookEvent === "SessionStart",
      )!;
      expect((await messageSource(first, true)).context).toContainEqual({
        uuid: startupHook.uuid,
        category: "hook_success",
        kind: "bookkeeping",
      });
      const queuedSource = (
        await messageSource(messageContaining(page, queuedBash))
      ).context;
      expect(queuedSource).toContainEqual(
        expect.objectContaining({
          category: "queued_command",
          kind: "model_context",
        }),
      );
      const firstSource = (
        await messageSource(messageContaining(page, firstBash))
      ).context;
      expect(firstSource).toContainEqual(
        expect.objectContaining({
          category: "prompt_snapshot",
          kind: "bookkeeping",
        }),
      );

      const live = await snapshot(page);
      expect(
        live.context
          .flatMap(({ records }) => records)
          .map(([uuid]) => uuid)
          .sort(),
      ).toEqual(
        attachments(rows)
          .map(({ uuid }) => uuid)
          .sort(),
      );
      await expectNoUnknownAgentData(page);
      await expectReplayParity(
        page,
        agentType,
        lastAssistantText(page, /^TWO$/),
        live,
        {
          checkSeqs: true,
        },
      );
    } finally {
      rmSync(release, { force: true });
      restoreMaster();
      restoreSettings();
    }
  },
);

// Claude-only: exercises Claude manual compaction and context reinjection.
test(
  "Claude manual compaction puts reinjected context immediately after the banner",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const after = 'Please reply with "AFTER"';
    await enterSession(page);
    await sendMessage(page, 'Please reply with "BEFORE"');
    await expect(lastAssistantText(page, /^BEFORE$/)).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await taskDetailsToggle(page).click();
    const panel = page.getByRole("region", { name: "Task details" });
    await panel.getByRole("button", { name: "Compact", exact: true }).click({
      timeout,
    });
    await panel
      .getByRole("textbox", { name: "Compaction focus" })
      .press("Enter");
    const banner = page.locator(".compact-boundary-message");
    const checkBanner = async () => {
      await expect(banner).toContainText("[manual]", { timeout });
      await expect(banner).toContainText("tokens before", { timeout });
    };
    await checkBanner();
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });
    await sendMessage(page, after);
    const afterPrompt = promptMessage(page, after);
    await expect(afterPrompt).toBeVisible({ timeout });
    await expect(lastAssistantText(page, /^AFTER$/)).toBeVisible({ timeout });
    await expect(page.locator(".btn-stop:visible")).toHaveCount(0, { timeout });

    const setup = messageContaining(page, banner).locator(
      "xpath=following-sibling::*[1]",
    );
    await expect(setup).toHaveClass(/context-disclosure-setup/);
    const rows = transcript(page);
    const boundary = rows.findIndex(
      (row) => row.subtype === "compact_boundary",
    );
    expect(boundary).toBeGreaterThanOrEqual(0);
    const nextAssistant = rows.findIndex(
      (row, i) => i > boundary && row.type === "assistant",
    );
    expect(nextAssistant).toBeGreaterThan(boundary);
    const reinjected = renderedTexts(
      attachments(rows.slice(boundary + 1, nextAssistant)),
    );
    expect(reinjected.length).toBeGreaterThan(0);
    await setup.locator("summary").click();
    await expect(setup.locator("pre").first()).toBeVisible();
    expect(await setup.locator("pre").allTextContents()).toEqual(reinjected);
    await setup.locator("summary").click();
    await expect(
      promptMessage(page, after).locator(".context-disclosure-line"),
    ).toHaveCount(0);

    const stdout = rows.find(
      (row) =>
        typeof row.message?.content === "string" &&
        row.message.content.startsWith("<local-command-stdout>Compacted"),
    )!;
    const owned = chainedAttachments(rows, stdout).map(({ uuid }) => uuid);
    expect(owned.length).toBeGreaterThan(0);
    const echo = messageContaining(
      page,
      page.locator(".command-output", { hasText: /^Compacted$/ }),
    );
    expect((await messageSource(echo)).context.map(({ uuid }) => uuid)).toEqual(
      owned,
    );

    await expectReplayParity(
      page,
      agentType,
      afterPrompt,
      await snapshot(page),
      {
        checkView: checkBanner,
      },
    );
  },
);

// Claude-only: exercises native Claude transcript rewinding.
test(
  "Claude native undo keeps the setup disclosure and the retained reply's source",
  { tag: "@claude-only" },
  async ({ page, agentType }) => {
    const timeout = responseTimeout(agentType);
    const kept = "CONTEXT-KEPT";
    const undone = "CONTEXT-UNDONE";
    const keptPrompt = `Please reply with "${kept}"`;
    const undonePrompt = `Please reply with "${undone}"`;
    const undoMethods: string[] = [];
    page.on("websocket", (socket) => {
      socket.on("framereceived", ({ payload }) => {
        const frame = JSON.parse(payload.toString());
        if (frame.type === "history_operations") {
          undoMethods.push(frame.history_operations?.undo?.user);
        }
      });
    });

    // Give the second prompt visible context to remove on undo.
    const restoreSettings = installHooks({
      UserPromptSubmit: [
        { hooks: [{ type: "command", command: "echo ctx-undo-marker" }] },
      ],
    });
    const restoreMaster = enableClaudePromptSnapshots();
    try {
      await enterSession(page);
      await sendMessage(page, keptPrompt);
      await expect(lastAssistantText(page, kept)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      const setup = promptMessage(page, keptPrompt).locator(
        "xpath=preceding-sibling::*[1]",
      );
      await expect(setup).toHaveClass(/context-disclosure-setup/, { timeout });
      const before = await disclosureSnapshot(page);
      const setupSummary = (await setup.locator("summary").textContent())!;

      await sendMessage(page, undonePrompt);
      await expect(lastAssistantText(page, undone)).toBeVisible({ timeout });
      await expect(page.locator(".btn-stop:visible")).toHaveCount(0, {
        timeout,
      });
      const undoneMessage = promptMessage(page, undonePrompt);
      await expect(
        undoneMessage.locator(".context-disclosure-line"),
      ).toBeVisible();
      await openUndoMenu(undoneMessage);
      await expect
        .poll(() => undoMethods.at(-1), { timeout })
        .toBe("claude_native");
      await chooseUndo(page, "Undo conversation");
      await expect(lastAssistantText(page, undone)).toHaveCount(0, { timeout });
      await expect(promptMessage(page, undonePrompt)).toHaveCount(0);
      await expect(lastAssistantText(page, kept)).toBeVisible();
      await expect(setup).toHaveClass(/context-disclosure-setup/);
      await expect(setup.locator("summary")).toHaveText(setupSummary);
      expect(await disclosureSnapshot(page)).toEqual(before);

      await expect
        .poll(() => transcript(page).some((row) => row.rewound))
        .toBe(true);
      const rows = transcript(page);
      const marker = rows.findLast((row) => row.rewound)!;
      const cut = rows.find((row) => row.uuid === marker.cutUuid)!;
      const retained = rows.find((row) => row.uuid === cut.parentUuid)!;
      expect(retained.parentUuid).toBe(marker.leafUuid);
      expect(retained.attachment?.type).toBe("prompt_snapshot");
      const reply = messageContaining(page, lastAssistantText(page, kept));
      expect((await messageSource(reply)).context).toContainEqual({
        uuid: retained.uuid,
        category: "prompt_snapshot",
        kind: "bookkeeping",
      });

      await expectReplayParity(
        page,
        agentType,
        lastAssistantText(page, kept),
        await snapshot(page),
      );
    } finally {
      restoreMaster();
      restoreSettings();
    }
  },
);
