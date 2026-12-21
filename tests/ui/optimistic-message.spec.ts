import { readMockCapture } from "../../web/src/test-support/appendLogs";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { requestPromptReader } from "../lib/outbox-requests";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  currentTaskTid,
  flushRendering,
  openDraftObserver,
  type Page,
} from "./fixtures";

const workspace = "/tmp/cydo-test-workspace";
const launcher = `${workspace}/outbox-ui-agent`;
const ready = `${launcher}.ready`;

const startingTest = test.extend<{ releaseAgent: () => void }>({
  cydoConfig: async ({ agentType }, use) => {
    const executable =
      process.env[`CYDO_${agentType.toUpperCase()}_BIN`] ?? agentType;
    mkdirSync(workspace, { recursive: true });
    writeFileSync(
      launcher,
      `#!/bin/sh
until [ -f "${ready}" ]; do sleep 0.05; done
exec '${executable.replaceAll("'", "'\\''")}' "$@"
`,
      { mode: 0o755 },
    );
    try {
      await use(`default_agent: ${agentType}
workspaces:
  local:
    root: ${workspace}
agents:
  ${agentType}:
    driver: ${agentType}
    sandbox:
      env:
        CYDO_${agentType.toUpperCase()}_BIN: ${launcher}
`);
    } finally {
      rmSync(ready, { force: true });
    }
  },
  releaseAgent: async ({}, use) => use(() => writeFileSync(ready, "")),
});

function userRow(page: Page, text: string) {
  return page.locator(".user-message:visible", { hasText: text });
}

function composer(page: Page) {
  return page.locator(".input-textarea:visible").first();
}

function startingRow(page: Page, text: string) {
  return userRow(page, text).and(
    page
      .locator(".message-wrapper")
      .filter({
        has: page.locator(".message-meta .meta-badge.pending", {
          hasText: /^Starting…$/,
        }),
      })
      .locator("> .user-message"),
  );
}

function recallButton(row: ReturnType<typeof userRow>) {
  return row.locator("..").getByRole("button", { name: "Return to composer" });
}

function observeSends(page: Page) {
  const sends: string[] = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/_/ws") return;
    socket.on("framesent", ({ payload }) => {
      const { type } = JSON.parse(payload.toString());
      if (type === "seal_draft" || type === "message") sends.push(type);
    });
  });
  return sends;
}

function deliveredPrompts(...prompts: string[]) {
  const readPrompts = requestPromptReader(prompts);
  return readMockCapture("openai").flatMap(readPrompts);
}

async function useExplicitInitialHistory(page: Page) {
  await page.addInitScript(() => {
    window.WebSocket = class extends window.WebSocket {
      constructor(url: string | URL, protocols?: string | string[]) {
        const target = new URL(url, location.href);
        if (target.pathname === "/_/ws")
          target.searchParams.delete("focus_history");
        super(target, protocols);
      }
    };
  });
}

async function openPendingInPeer(page: Page, text: string) {
  const peer = await page.context().newPage();
  await peer.goto(page.url());
  await expect(startingRow(peer, text)).toBeVisible();
  return peer;
}

startingTest(
  "Send shows a pending row in both tabs, then the message once",
  async ({ page, agentType, releaseAgent }) => {
    const text = "outbox-both-tabs";
    await enterSession(page);
    const prompt = `Please reply with "${text}"`;
    await composer(page).fill(prompt);
    await expect(page).toHaveURL(/\/task\/\d+$/);
    const tid = currentTaskTid(page);
    const peer = await page.context().newPage();
    await useExplicitInitialHistory(peer);
    let holdPeerStartup = false;
    const startupFrames: (() => void)[] = [];
    let peerRequestedHistory = false;
    await peer.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        socket.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (frame.type === "request_history" && frame.tid === tid)
            peerRequestedHistory = true;
          server.send(data);
        });
        server.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            holdPeerStartup &&
            (frame.type === "task_updated" || frame.type === "task_catalog_updated") &&
            frame.task.tid === tid
          ) {
            startupFrames.push(() => socket.send(data));
          } else {
            socket.send(data);
          }
        });
      },
    );
    await peer.goto(page.url());
    await expect(composer(peer)).toHaveValue(prompt);

    await flushRendering(peer);
    expect(peerRequestedHistory).toBe(false);
    holdPeerStartup = true;
    await page.locator(".btn-send:visible").first().click();
    for (const tab of [page, peer]) {
      await expect(startingRow(tab, text)).toBeVisible();
    }
    // Give the peer's conversation pane a render while the draft still
    // owns the route. Release ownership before letting the agent answer.
    await expect.poll(() => startupFrames.length).toBeGreaterThan(0);
    await flushRendering(peer);
    expect(peerRequestedHistory).toBe(false);
    holdPeerStartup = false;
    for (const deliver of startupFrames) deliver();
    await expect.poll(() => peerRequestedHistory).toBe(true);
    releaseAgent();
    for (const [label, tab] of [
      ["sender", page],
      ["peer", peer],
    ] as const) {
      await expect(
        assistantText(tab, text),
        `${label} sees the assistant reply`,
      ).toBeVisible({
        timeout: responseTimeout(agentType),
      });
      await expect(userRow(tab, text)).toHaveCount(1);
      await expect(startingRow(tab, text)).toHaveCount(0);
    }
    expect(deliveredPrompts(prompt)).toEqual([prompt]);
  },
);

startingTest(
  "Return to composer in tab B puts the text back in both tabs and the agent never receives it",
  async ({ page, agentType, releaseAgent }) => {
    const prompt = 'Please reply with "recalled-outbox-prompt"';
    await enterSession(page);
    await sendMessage(page, prompt);
    await page.mouse.move(0, 0);
    const senderRow = startingRow(page, prompt);
    await expect(senderRow).toBeVisible();
    const toolbar = senderRow.locator("..").locator(".message-actions");
    await expect(
      toolbar.getByRole("button", { name: "Return to composer" }),
    ).toHaveCount(1);
    await expect(toolbar).toHaveCSS("opacity", "0");
    await senderRow.hover();
    await expect(toolbar).toHaveCSS("opacity", "1");

    const peer = await openPendingInPeer(page, prompt);
    const pending = startingRow(peer, prompt);
    await pending.hover();
    await recallButton(pending).click();

    for (const tab of [page, peer]) {
      await expect(composer(tab)).toHaveValue(prompt);
      await expect(userRow(tab, prompt)).toHaveCount(0);
    }

    releaseAgent();
    const followup = 'Please reply with "after-outbox-recall"';
    await sendMessage(peer, followup);
    await expect(assistantText(peer, "after-outbox-recall")).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(userRow(peer, prompt)).toHaveCount(0);
    expect(deliveredPrompts(prompt, followup)).toEqual([followup]);
  },
);

startingTest(
  "welcome submit shows the conversation with a Starting… row",
  async ({ page, releaseAgent }) => {
    await enterSession(page);
    await sendMessage(page, "start from welcome");
    await expect(page).toHaveURL(/\/task\/\d+$/);
    await expect(startingRow(page, "start from welcome")).toBeVisible();
    await expect(page.locator(".task-type-picker:visible")).toHaveCount(0);
    await expect(composer(page)).toBeEditable();
    await expect(composer(page)).toHaveValue("");
    releaseAgent();
  },
);

test("reload restores the saved composer when a seal never reached the server", async ({
  page,
  agentType,
}) => {
  const prompt = 'Please reply with "uncommitted-outbox-prompt"';
  let droppedSeals = 0;
  let dropSeal = false;
  const sends = observeSends(page);
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((data) => {
        if (dropSeal && JSON.parse(data.toString()).type === "seal_draft") {
          droppedSeals++;
          return;
        }
        server.send(data);
      });
    },
  );

  await enterSession(page);
  await sendMessage(page, 'Please reply with "outbox-ready"');
  await expect(assistantText(page, "outbox-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const observer = await openDraftObserver(page);
  await composer(page).fill(prompt);
  await observer.waitFor(currentTaskTid(page), prompt);
  dropSeal = true;
  await page.locator(".btn-send:visible").first().click();
  await expect.poll(() => droppedSeals).toBe(1);

  sends.length = 0;
  await page.reload();
  await expect(assistantText(page, "outbox-ready")).toBeVisible();
  await expect(composer(page)).toHaveValue(prompt);
  await expect(userRow(page, prompt)).toHaveCount(0);
  expect(sends).toEqual([]);
});

startingTest(
  "reload shows a committed pending row and sends nothing",
  async ({ page, agentType, releaseAgent }) => {
    const text = "committed-outbox-prompt";
    await enterSession(page);
    await sendMessage(page, `Please reply with "${text}"`);
    await expect(startingRow(page, text)).toBeVisible();
    await openPendingInPeer(page, text);

    const sends = observeSends(page);
    await page.reload();
    await expect(startingRow(page, text)).toBeVisible();
    await expect(composer(page)).toHaveValue("");
    releaseAgent();
    await expect(assistantText(page, text)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(userRow(page, text)).toHaveCount(1);
    expect(sends).toEqual([]);
  },
);

startingTest(
  "reload shows the server queue before initial history arrives",
  async ({ page, agentType, releaseAgent }) => {
    const text = "outbox-before-history";
    let holdHistory = false;
    let pushedTid: number | undefined;
    const heldFrames: (() => void)[] = [];
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        server.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            holdHistory &&
            (frame.type === "tasks_list" || frame.type === "tasks_resume") &&
            frame.history_tid
          )
            pushedTid = frame.history_tid;
          if (
            holdHistory &&
            (heldFrames.length ||
              (frame.type === "task_details" && frame.tid === pushedTid))
          ) {
            heldFrames.push(() => socket.send(data));
            return;
          }
          socket.send(data);
        });
      },
    );

    await enterSession(page);
    await sendMessage(page, `Please reply with "${text}"`);
    await expect(startingRow(page, text)).toBeVisible();
    await openPendingInPeer(page, text);

    const sends = observeSends(page);
    holdHistory = true;
    await page.reload();
    await expect.poll(() => heldFrames.length).toBeGreaterThan(0);
    await expect(startingRow(page, text)).toBeVisible();
    await expect(page.locator(".welcome-prompt:visible")).toHaveCount(0);
    holdHistory = false;
    for (const deliver of heldFrames) deliver();
    releaseAgent();
    await expect(assistantText(page, text)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    expect(sends).toEqual([]);
  },
);

test("Send seals and delivers once after the initial history request fails", async ({
  page,
  agentType,
}) => {
  const marker = "outbox-after-history-error";
  const prompt = `Please reply with "${marker}"`;
  let failHistory = false;
  let releaseSeal: (() => void) | undefined;
  const sends = observeSends(page);
  await useExplicitInitialHistory(page);
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      socket.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (failHistory && frame.type === "request_history") {
          server.send(JSON.stringify({ ...frame, start_before: 1_000_000 }));
          return;
        }
        if (failHistory && frame.type === "seal_draft") {
          releaseSeal = () => server.send(data);
          return;
        }
        server.send(data);
      });
    },
  );

  await enterSession(page);
  await sendMessage(page, 'Please reply with "outbox-history-ready"');
  await expect(assistantText(page, "outbox-history-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const initialHistoryError = page.waitForEvent("console", {
    predicate: (message) =>
      message.type() === "error" &&
      message.text().includes("History start_before exceeds history length"),
  });
  sends.length = 0;
  failHistory = true;
  await page.reload();
  await initialHistoryError;
  await page.getByRole("button", { name: "Dismiss" }).click();
  await sendMessage(page, prompt);
  await expect.poll(() => releaseSeal).toBeDefined();
  await expect(userRow(page, prompt)).toBeVisible();

  failHistory = false;
  releaseSeal!();
  await expect.poll(() => deliveredPrompts(prompt)).toEqual([prompt]);
  await page.reload();
  await expect(assistantText(page, marker)).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect(userRow(page, prompt)).toHaveCount(1);
  await expect.poll(() => sends).toEqual(["seal_draft"]);
});

startingTest(
  "an already connected tab opens the server queue without resending",
  async ({ page, agentType, releaseAgent }) => {
    const text = "outbox-from-connected-tab";
    await enterSession(page);
    const { peer } = await openDraftObserver(page);
    await peer.locator('a[title="New task"]').first().click();
    await expect(composer(peer)).toBeEnabled();
    const sends = observeSends(peer);

    await sendMessage(page, `Please reply with "${text}"`);
    await expect(startingRow(page, text)).toBeVisible();
    const tid = currentTaskTid(page);
    await peer
      .locator(`.sidebar-item[data-tid="${tid}"]:visible`)
      .first()
      .click();
    await expect(startingRow(peer, text)).toBeVisible();

    releaseAgent();
    await expect(assistantText(peer, text)).toBeVisible({
      timeout: responseTimeout(agentType),
    });
    await expect(userRow(peer, text)).toHaveCount(1);
    expect(sends).toEqual([]);
  },
);

test("a delivered message remains visible once after reload", async ({
  page,
  agentType,
}) => {
  const text = "outbox-delivered";
  await enterSession(page);
  await sendMessage(page, `Please reply with "${text}"`);
  await expect(assistantText(page, text)).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const sends = observeSends(page);
  await page.reload();
  await expect(assistantText(page, text)).toBeVisible();
  await expect(userRow(page, text)).toHaveCount(1);
  expect(sends).toEqual([]);
});

test("Send stays available during a held draft set and reload restores the saved text", async ({
  page,
  agentType,
}) => {
  const prior = "older saved composer";
  const intended = 'Please reply with "outbox-held-echo-send"';
  let heldDraftEcho = false;
  const originalSends: string[] = [];
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      let draftId: string | undefined;
      socket.onMessage((data) => {
        const msg = JSON.parse(data.toString());
        if (msg.type === "seal_draft" || msg.type === "message")
          originalSends.push(msg.type);
        if (msg.type === "set_draft" && msg.content === prior) {
          draftId = msg.correlation_id;
        }
        server.send(data);
      });
      server.onMessage((data) => {
        const msg = JSON.parse(data.toString());
        if (
          msg.type === "draft_updated" &&
          draftId &&
          msg.correlation_id === draftId
        ) {
          heldDraftEcho = true;
          return;
        }
        socket.send(data);
      });
    },
  );
  await enterSession(page);
  await sendMessage(page, 'Please reply with "outbox-held-echo-ready"');
  await expect(assistantText(page, "outbox-held-echo-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  const observer = await openDraftObserver(page);
  await composer(page).fill(prior);
  await observer.waitFor(currentTaskTid(page), prior);
  await expect.poll(() => heldDraftEcho).toBe(true);
  originalSends.length = 0;
  const sends = observeSends(page);
  await composer(page).fill(intended);
  const send = page.locator(".btn-send:visible").first();
  await expect(send).toBeEnabled();
  await expect(composer(page)).toHaveValue(intended);
  await expect(userRow(page, intended)).toHaveCount(0);
  expect(originalSends).toEqual([]);

  await page.reload();
  await expect(assistantText(page, "outbox-held-echo-ready")).toBeVisible();
  await expect(composer(page)).toHaveValue(prior);
  await expect(userRow(page, intended)).toHaveCount(0);
  expect(deliveredPrompts(intended)).toEqual([]);
  expect(sends).toEqual([]);
});

startingTest(
  "restart restores server-held prompts once and in order",
  async ({ page, backend, releaseAgent }) => {
    const older = "older queued prompt before restart";
    const newer = "newer queued prompt before restart";
    const previous = "different saved composer before restart";
    const expected = older + "\n\n" + newer;
    let afterRestart = false;
    let restartSnapshot: string | undefined;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        let dropInbound = false;
        socket.onMessage((data) => {
          const msg = JSON.parse(data.toString());
          if (msg.type === "seal_draft" && msg.text === newer) {
            // The peer observes the committed queue while the sender awaits its echo.
            dropInbound = true;
          }
          server.send(data);
        });
        server.onMessage((data) => {
          if (dropInbound) return;
          const msg = JSON.parse(data.toString());
          if (afterRestart && msg.type === "tasks_list") {
            const tid = currentTaskTid(page);
            restartSnapshot =
              msg.tasks.find((entry: { tid: number }) => entry.tid === tid)
                ?.draft ?? restartSnapshot;
          }
          socket.send(data);
        });
      },
    );

    await enterSession(page);
    await sendMessage(page, older);
    await expect(startingRow(page, older)).toBeVisible();
    const observer = await openDraftObserver(page);
    const peer = observer.peer;
    await peer.goto(page.url());
    await expect(startingRow(peer, older)).toBeVisible();
    await composer(page).fill(previous);
    await observer.waitFor(currentTaskTid(page), previous);
    await expect(composer(peer)).toHaveValue(previous);
    await composer(page).fill(newer);
    await page.locator(".btn-send:visible").first().click();
    await expect(startingRow(peer, newer)).toBeVisible();
    expect(deliveredPrompts(older, newer)).toEqual([]);

    const sends = observeSends(page);
    const peerSends = observeSends(peer);
    await backend.crash();
    releaseAgent();
    afterRestart = true;
    await backend.start();
    await expect.poll(() => restartSnapshot).toBe(expected);
    for (const tab of [page, peer]) {
      await expect(composer(tab)).toBeEditable();
      await expect(composer(tab)).toHaveValue(expected, {
        timeout: 10_000,
      });
      await expect(userRow(tab, older)).toHaveCount(0);
      await expect(userRow(tab, newer)).toHaveCount(0);
    }
    expect(sends).toEqual([]);
    expect(peerSends).toEqual([]);
    expect(deliveredPrompts(older, newer)).toEqual([]);
  },
);

startingTest(
  "reload shows the server recall after the recall echo was lost",
  async ({ page, releaseAgent }) => {
    const item = "recall prefix must survive";
    const oldDraft = "\u0085old composer";
    const newer = "\uFEFFfresh edit after recall";
    let savedEcho = false;
    let cutRecall = false;
    let recall: string | undefined;
    const wire: string[] = [];
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        let hide = false;
        socket.onMessage((data) => {
          const msg = JSON.parse(data.toString());
          if (msg.type === "seal_draft" || msg.type === "message")
            wire.push(msg.type);
          if (hide && msg.type === "set_draft") return;
          server.send(data);
        });
        server.onMessage((data) => {
          const msg = JSON.parse(data.toString());
          if (msg.type === "draft_updated" && msg.text === oldDraft)
            savedEcho = true;
          if (
            cutRecall &&
            msg.type === "draft_updated" &&
            msg.op === "recall"
          ) {
            recall = msg.text;
            hide = true;
          }
          if (!hide) socket.send(data);
        });
      },
    );
    await enterSession(page);
    await sendMessage(page, item);
    const row = startingRow(page, item);
    await expect(row).toBeVisible();
    await composer(page).fill(oldDraft);
    await expect.poll(() => savedEcho).toBe(true);
    cutRecall = true;
    await row.hover();
    await recallButton(row).click();
    await expect.poll(() => recall).toBe(item + "\n\nold composer");
    releaseAgent();
    await composer(page).fill(newer);
    // Keep the old socket's writes blocked through pagehide.
    cutRecall = false;
    await page.reload();
    await expect(composer(page)).toHaveValue(item + "\n\nold composer");
    await expect(userRow(page, item)).toHaveCount(0);
    expect(wire).toEqual(["seal_draft"]);
  },
);

test("a held seal disables a second Send and reload shows the committed message", async ({
  page,
  agentType,
}) => {
  const submitted = 'Please reply with "held-seal-before-edit"';
  const draft = "unsent edit made while the seal echo is held";
  let heldEcho = false;
  await page.routeWebSocket(
    (url) => url.pathname === "/_/ws",
    (socket) => {
      const server = socket.connectToServer();
      let sealId: string | undefined;
      let holdInbound = false;
      socket.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (frame.type === "seal_draft" && frame.text === submitted)
          sealId = frame.correlation_id;
        server.send(data);
      });
      server.onMessage((data) => {
        const frame = JSON.parse(data.toString());
        if (
          sealId &&
          frame.type === "draft_updated" &&
          frame.correlation_id === sealId
        ) {
          heldEcho = true;
          holdInbound = true;
        }
        if (!holdInbound) socket.send(data);
      });
    },
  );

  await enterSession(page);
  await sendMessage(page, 'Please reply with "held-seal-edit-ready"');
  await expect(assistantText(page, "held-seal-edit-ready")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await sendMessage(page, submitted);
  await expect.poll(() => heldEcho).toBe(true);
  await expect(userRow(page, submitted)).toHaveCount(1);
  await expect(composer(page)).toHaveValue("");
  await composer(page).fill(draft);
  expect(await page.locator(".btn-send:visible").first().isDisabled()).toBe(
    true,
  );
  await expect(composer(page)).toHaveValue(draft);
  await expect(userRow(page, draft)).toHaveCount(0);

  const sends = observeSends(page);
  await page.reload();
  await expect(assistantText(page, "held-seal-before-edit")).toBeVisible({
    timeout: responseTimeout(agentType),
  });
  await expect(composer(page)).toHaveValue("");
  await expect(userRow(page, submitted)).toHaveCount(1);
  expect(sends).toEqual([]);
  expect(deliveredPrompts(submitted, draft)).toEqual([submitted]);
});

startingTest(
  "reconnect preserves a returned prompt after a draft save echo is lost",
  async ({ page, releaseAgent }) => {
    const item = "Queued prompt before recall";
    const saved = "Original persisted composer";
    const inFlight = "Save that reaches the server without an echo";
    const newest = "Most recent typing";
    const send = page.locator(".btn-send:visible").first();
    let closeCurrent: (() => void) | undefined;
    let savedCommitted = false;
    let setCommitted = false;
    let returnCommitted: string | undefined;
    let snapshot: string | undefined;
    let recoveredSave: string | undefined;
    const wire: string[] = [];
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        let hold = false;
        socket.onMessage((data) => {
          const { type } = JSON.parse(data.toString());
          if (["seal_draft", "message", "recall_outbox_item"].includes(type))
            wire.push(type);
          server.send(data);
        });
        server.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            frame.type === "draft_updated" &&
            frame.op === "set" &&
            frame.text === saved
          )
            savedCommitted = true;
          if (
            frame.type === "draft_updated" &&
            frame.op === "set" &&
            frame.text === inFlight
          ) {
            setCommitted = true;
            hold = true;
            closeCurrent = () => {
              void socket.close({ code: 1012, reason: "test disconnect" });
            };
          }
          if (frame.type === "draft_updated" && frame.op === "recall")
            returnCommitted = frame.text;
          if (frame.type === "draft_updated" && frame.op === "set" && snapshot)
            recoveredSave = frame.text;
          if (
            (frame.type === "tasks_list" || frame.type === "tasks_resume") &&
            !hold &&
            returnCommitted
          )
            snapshot ??= frame.tasks.find(
              ({ tid }: { tid: number }) => tid === currentTaskTid(page),
            )?.draft;
          if (!hold) socket.send(data);
        });
      },
    );
    try {
      await enterSession(page);
      await sendMessage(page, item);
      const pending = startingRow(page, item);
      await expect(pending).toBeVisible();
      await composer(page).fill(saved);
      await expect.poll(() => savedCommitted).toBe(true);
      await expect(send).toBeEnabled();
      await composer(page).fill(inFlight);
      await expect.poll(() => setCommitted).toBe(true);
      await expect(send).toBeEnabled();
      await pending.hover();
      await recallButton(pending).click();
      await expect.poll(() => returnCommitted).toBe(item + "\n\n" + inFlight);
      releaseAgent();
      await composer(page).fill(newest);
      closeCurrent!();
      await expect.poll(() => snapshot).toBe(item + "\n\n" + inFlight);
      await expect(send).toBeEnabled();
      const expected = item + "\n\n" + newest;
      await expect.poll(() => recoveredSave).toBeDefined();
      expect(recoveredSave).toBe(expected);
      await expect(composer(page)).toHaveValue(expected);
      await page.reload();
      await expect(composer(page)).toHaveValue(expected);
      await expect(userRow(page, item)).toHaveCount(0);
      expect(wire).toEqual(["seal_draft", "recall_outbox_item"]);
    } finally {
      releaseAgent();
    }
  },
);

startingTest(
  "a held recall disables Send until the returned draft can be sealed once",
  async ({ page, releaseAgent }) => {
    const item = "Queued prompt to recall";
    const draft = "Independent draft during recall";
    const send = page.locator(".btn-send:visible").first();
    const wire: { type: string; text?: string }[] = [];
    let hold = true;
    let recallEcho = false;
    let saved = false;
    let releaseEcho: (() => void) | undefined;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        const held: Parameters<typeof socket.send>[0][] = [];
        releaseEcho = () => {
          hold = false;
          for (const raw of held.splice(0)) socket.send(raw);
        };
        socket.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            ["seal_draft", "message", "recall_outbox_item"].includes(frame.type)
          )
            wire.push({ type: frame.type, text: frame.text });
          server.send(data);
        });
        server.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            frame.type === "draft_updated" &&
            frame.op === "set" &&
            frame.text === draft
          )
            saved = true;
          if (frame.type === "draft_updated" && frame.op === "recall")
            recallEcho = true;
          if (hold && recallEcho) held.push(data);
          else socket.send(data);
        });
      },
    );
    try {
      await enterSession(page);
      await sendMessage(page, item);
      const pending = startingRow(page, item);
      await expect(pending).toBeVisible({ timeout: 5000 });
      await composer(page).fill(draft);
      await expect.poll(() => saved, { timeout: 5000 }).toBe(true);
      await expect(send).toBeEnabled({ timeout: 5000 });
      await pending.hover();
      await recallButton(pending).click();
      await expect.poll(() => recallEcho, { timeout: 5000 }).toBe(true);
      await flushRendering(page);
      expect(await send.isDisabled()).toBe(true);
      await composer(page).press("Enter");
      releaseEcho!();

      const returned = item + "\n\n" + draft;
      await expect(composer(page)).toHaveValue(returned);
      await expect(send).toBeEnabled();
      expect(wire).toEqual([
        { type: "seal_draft", text: item },
        { type: "recall_outbox_item" },
      ]);
      await send.click();
      await expect(userRow(page, draft)).toHaveCount(1);
      await expect(composer(page)).toHaveValue("");
      await flushRendering(page);
      expect(wire).toEqual([
        { type: "seal_draft", text: item },
        { type: "recall_outbox_item" },
        { type: "seal_draft", text: returned },
      ]);
    } finally {
      releaseEcho?.();
      releaseAgent();
    }
  },
);

startingTest(
  "reconnect keeps the recalled prefix through two lost save echoes",
  async ({ page, agentType, releaseAgent }, info) => {
    const item = "Queued prompt to restore once";
    const interrupted = "Obsolete interrupted save";
    const newest = "Newest edit before the first reconnect";
    const finalEdit = "Newest edit before the second reconnect";
    const sent: { type: string; base_rev?: number; content?: string }[] = [];
    const committed: { rev: number; op: string; text: string }[] = [];
    const snapshots: { rev: number; text: string }[] = [];
    const close: (() => Promise<void>)[] = [];
    let tid: number;
    let connections = 0;
    let sealed = false;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        const epoch = ++connections;
        let drop = false;
        close.push(() =>
          socket.close({ code: 1012, reason: "test disconnect" }),
        );
        socket.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            [
              "seal_draft",
              "message",
              "recall_outbox_item",
              "set_draft",
            ].includes(frame.type)
          )
            sent.push(frame);
          server.send(data);
        });
        server.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            (frame.type === "tasks_list" || frame.type === "tasks_resume") &&
            epoch > 1
          ) {
            const task = frame.tasks.find(
              (candidate: { tid: number }) => candidate.tid === tid,
            );
            if (task)
              snapshots.push({ rev: task.draft_rev ?? 0, text: task.draft ?? "" });
          }
          if (frame.type === "draft_updated") {
            committed.push({ rev: frame.rev, op: frame.op, text: frame.text });
            if (frame.op === "seal") sealed = true;
            if (
              frame.op === "set" &&
              ((epoch === 1 && frame.text === interrupted) || epoch === 2)
            )
              drop = true;
          }
          // The draft view needs the project catalog to enable Send, independently of the lost echoes.
          if (!drop || frame.type === "project_task_types_list" || frame.type === "task_details")
            socket.send(data);
        });
      },
    );
    const send = page.locator(".btn-send:visible").first();
    try {
      await enterSession(page);
      await sendMessage(page, item);
      tid = currentTaskTid(page);
      const pending = startingRow(page, item);
      await expect(pending).toBeVisible();
      await expect.poll(() => sealed).toBe(true);
      expect(committed.find(({ op }) => op === "seal")?.text).toBe("");
      await composer(page).fill(interrupted);
      await expect.poll(() => committed.at(-1)?.text).toBe(interrupted);
      await expect(send).toBeEnabled();
      await pending.hover();
      await recallButton(pending).click();
      await expect
        .poll(() => committed.at(-1)?.text)
        .toBe(item + "\n\n" + interrupted);
      releaseAgent();
      await composer(page).fill(newest);
      await close[0]!();
      await expect
        .poll(() => snapshots[0]?.text)
        .toBe(item + "\n\n" + interrupted);
      await expect.poll(() => committed.at(-1)?.op).toBe("set");
      const firstRecovery = committed.at(-1)!.text;
      await expect(composer(page)).toHaveValue(firstRecovery);
      await expect(send).toBeEnabled();
      await composer(page).fill(item + "\n\n" + finalEdit);
      await close[1]!();
      await expect.poll(() => snapshots[1]?.text).toBe(firstRecovery);
      await expect(send).toBeEnabled();
      await expect
        .poll(() => committed.at(-1)?.text)
        .toBe(item + "\n\n" + finalEdit);
      await page.reload();
      await expect(composer(page)).toHaveValue(item + "\n\n" + finalEdit);
      expect(
        sent.filter(({ type }) => type !== "set_draft").map(({ type }) => type),
      ).toEqual(["seal_draft", "recall_outbox_item"]);
      // Give the released launcher a real turn before teardown removes its gate file.
      const witness = "reconnect-startup-completed";
      await sendMessage(page, `Please reply with "${witness}"`);
      await expect(assistantText(page, witness)).toBeVisible({
        timeout: responseTimeout(agentType),
      });
      expect(firstRecovery).toBe(item + "\n\n" + newest);
    } finally {
      releaseAgent();
      const evidence = JSON.stringify({
        committed,
        snapshots,
        wire: sent.map(({ type, base_rev, content }) => ({
          type,
          base_rev,
          content,
        })),
      });
      await info.attach("interrupted-save-revisions", {
        body: evidence,
        contentType: "application/json",
      });
    }
  },
);

startingTest(
  "restart returns a queued prompt without resaving obsolete composer text",
  async ({ page, backend, releaseAgent }, info) => {
    const item = "Queued prompt before unexpected restart";
    const old = "Composer save with no echo";
    const newest = "Replacement typed before restart";
    const wire: string[] = [];
    let tid: number;
    let committed: { text: string; rev: number } | undefined;
    let recovered: { text: string; rev: number } | undefined;
    let snapshot: { draft: string; draft_rev: number } | undefined;
    let expectRestart = false;
    await page.routeWebSocket(
      (url) => url.pathname === "/_/ws",
      (socket) => {
        const server = socket.connectToServer();
        let drop = false;
        socket.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (["message", "seal_draft"].includes(frame.type))
            wire.push(frame.type);
          server.send(data);
        });
        server.onMessage((data) => {
          const frame = JSON.parse(data.toString());
          if (
            frame.type === "draft_updated" &&
            frame.op === "set" &&
            frame.text === old
          ) {
            committed = { text: frame.text, rev: frame.rev };
            drop = true;
          }
          if (expectRestart && frame.type === "tasks_list")
            snapshot ??= frame.tasks.find(
              (task: { tid: number }) => task.tid === tid,
            );
          if (snapshot && frame.type === "draft_updated" && frame.op === "set")
            recovered = { text: frame.text, rev: frame.rev };
          if (!drop) socket.send(data);
        });
      },
    );
    const send = page.locator(".btn-send:visible");
    try {
      await enterSession(page);
      await sendMessage(page, item);
      tid = currentTaskTid(page);
      await expect(startingRow(page, item)).toBeVisible();
      await expect(composer(page)).toHaveValue("");
      await composer(page).fill(old);
      await expect.poll(() => committed?.text).toBe(old);
      await expect(send).toBeEnabled();
      await composer(page).fill(newest);
      await backend.crash();
      releaseAgent();
      expectRestart = true;
      await backend.start();
      await expect.poll(() => snapshot?.draft).toBe(item + "\n\n" + old);
      await expect.poll(() => recovered).toBeDefined();
      await expect(send).toBeEnabled();
      await expect(composer(page)).toHaveValue(recovered!.text);
      await page.reload();
      await expect(composer(page)).toHaveValue(recovered!.text);
      expect(wire).toEqual(["seal_draft"]);
      expect(recovered?.text).toBe(item + "\n\n" + newest);
    } finally {
      releaseAgent();
      await info.attach("restart-draft-recovery", {
        body: JSON.stringify({ committed, snapshot, recovered, wire }),
        contentType: "application/json",
      });
    }
  },
);
