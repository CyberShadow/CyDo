import { Buffer } from "node:buffer";
import {
  test,
  expect,
  enterSession,
  sendMessage,
  responseTimeout,
  assistantText,
  currentTaskTid,
} from "./fixtures";
import type { Page } from "./fixtures";

type SocketMessage = string | Buffer;

type TaskFrame = {
  tid?: number;
  draft?: string;
  entry_point?: string;
  agent_name?: string;
};

type ControlFrame = {
  type?: string;
  tid?: number;
  content?: unknown;
  entry_point?: string;
  agent_name?: string;
  old_draft?: string;
  new_draft?: string;
  task?: TaskFrame;
};

type ObservedControl = {
  sequence: number;
  frame: ControlFrame;
};

interface PageObserver {
  mark(): number;
  outbound(
    type?: string,
    query?: { tid?: number; since?: number },
  ): readonly ObservedControl[];
  inbound(
    type?: string,
    query?: { tid?: number; since?: number },
  ): readonly ObservedControl[];
}

interface OutboundHoldingObserver extends PageObserver {
  armOutgoingMutationHold(): number;
  heldOutgoing(): readonly ObservedControl[];
  forwarded(
    type?: string,
    query?: { tid?: number; since?: number },
  ): readonly ObservedControl[];
  releaseOutgoingHold(): void;
}

function parseControlFrame(message: SocketMessage): ControlFrame | null {
  try {
    return JSON.parse(
      typeof message === "string" ? message : message.toString(),
    ) as ControlFrame;
  } catch {
    return null;
  }
}

function frameTid(frame: ControlFrame): number | undefined {
  return frame.tid ?? frame.task?.tid;
}

function filterControls(
  controls: readonly ObservedControl[],
  type: string | undefined,
  query: { tid?: number; since?: number } | undefined,
): readonly ObservedControl[] {
  return controls.filter(
    (control) =>
      (type === undefined || control.frame.type === type) &&
      (query?.tid === undefined || frameTid(control.frame) === query.tid) &&
      (query?.since === undefined || control.sequence > query.since),
  );
}

function installPassiveObserver(page: Page): PageObserver {
  const outbound: ObservedControl[] = [];
  const inbound: ObservedControl[] = [];
  let sequence = 0;

  page.on("websocket", (socket) => {
    if (!socket.url().endsWith("/ws")) return;
    socket.on("framesent", (event) => {
      const frame = parseControlFrame(event.payload.toString());
      if (frame?.type) outbound.push({ sequence: ++sequence, frame });
    });
    socket.on("framereceived", (event) => {
      const frame = parseControlFrame(event.payload.toString());
      if (frame?.type) inbound.push({ sequence: ++sequence, frame });
    });
  });

  return {
    mark: () => sequence,
    outbound: (type, query) => filterControls(outbound, type, query),
    inbound: (type, query) => filterControls(inbound, type, query),
  };
}

function isDraftMutation(frame: ControlFrame | null): boolean {
  return (
    frame?.type === "set_entry_point" ||
    frame?.type === "set_agent_name" ||
    frame?.type === "set_draft"
  );
}

async function installOutboundHoldingObserver(
  page: Page,
): Promise<OutboundHoldingObserver> {
  const outbound: ObservedControl[] = [];
  const inbound: ObservedControl[] = [];
  const forwarded: ObservedControl[] = [];
  const held: ObservedControl[] = [];
  const heldFrames: { message: SocketMessage; observed?: ObservedControl }[] =
    [];
  const deferredFrames: {
    message: SocketMessage;
    observed?: ObservedControl;
  }[] = [];
  let sequence = 0;
  let armed = false;
  let holding = false;
  let replaying = false;
  let release = () => {
    throw new Error("WebSocket route was not installed");
  };

  await page.routeWebSocket(/\/ws$/, (browserSocket) => {
    const serverSocket = browserSocket.connectToServer();

    const forwardBrowserFrame = (entry: {
      message: SocketMessage;
      observed?: ObservedControl;
    }) => {
      if (entry.observed) forwarded.push(entry.observed);
      serverSocket.send(entry.message);
    };

    browserSocket.onMessage((message) => {
      const frame = parseControlFrame(message);
      const observed = frame?.type
        ? { sequence: ++sequence, frame }
        : undefined;
      if (observed) outbound.push(observed);
      const entry = { message, observed };

      if (replaying) {
        deferredFrames.push(entry);
        return;
      }
      if (holding || (armed && isDraftMutation(frame))) {
        holding = true;
        heldFrames.push(entry);
        if (observed) held.push(observed);
        return;
      }
      forwardBrowserFrame(entry);
    });

    serverSocket.onMessage((message) => {
      const frame = parseControlFrame(message);
      if (frame?.type) inbound.push({ sequence: ++sequence, frame });
      browserSocket.send(message);
    });

    release = () => {
      if (!holding) throw new Error("No outgoing draft mutation is held");
      armed = false;
      holding = false;
      replaying = true;
      try {
        while (heldFrames.length > 0) forwardBrowserFrame(heldFrames.shift()!);
        while (deferredFrames.length > 0)
          forwardBrowserFrame(deferredFrames.shift()!);
      } finally {
        replaying = false;
      }
    };
  });

  return {
    mark: () => sequence,
    outbound: (type, query) => filterControls(outbound, type, query),
    inbound: (type, query) => filterControls(inbound, type, query),
    armOutgoingMutationHold: () => {
      if (armed || holding) throw new Error("Outgoing mutation hold is active");
      armed = true;
      return sequence;
    },
    heldOutgoing: () => held,
    forwarded: (type, query) => filterControls(forwarded, type, query),
    releaseOutgoingHold: () => release(),
  };
}

async function snapshotTids(page: Page): Promise<Set<string>> {
  const tids = await page
    .locator(".sidebar-item[data-tid]")
    .evaluateAll((els: Element[]) =>
      els.map((el) => el.getAttribute("data-tid")!),
    );
  return new Set(tids);
}

async function waitForNewTid(page: Page, before: Set<string>): Promise<number> {
  let tid: string | undefined;
  await expect(async () => {
    const tids = await page
      .locator(".sidebar-item[data-tid]")
      .evaluateAll((els: Element[]) =>
        els.map((el) => el.getAttribute("data-tid")!),
      );
    tid = tids.find((candidate) => !before.has(candidate));
    expect(tid).toBeTruthy();
  }).toPass();
  return Number(tid);
}

async function createPersistedDraft(
  page: Page,
  observer: PageObserver,
  text: string,
): Promise<number> {
  const before = await snapshotTids(page);
  const input = page.locator(".input-textarea:visible");
  await expect(input).toHaveCount(1);
  await input.fill(text);
  const tid = await waitForNewTid(page, before);
  await expect
    .poll(() =>
      observer
        .outbound("set_draft", { tid })
        .some((control) => control.frame.content === text),
    )
    .toBe(true);
  return tid;
}

async function selectPersistedDraft(page: Page, tid: number): Promise<void> {
  const draft = page.locator(`.sidebar-item[data-tid="${tid}"]`);
  await expect(draft).toHaveCount(1);
  await draft.click();
  await expect(page).toHaveURL(new RegExp(`/task/${tid}(?:/|$)`));
  await expect(page.locator(".input-textarea:visible")).toHaveCount(1);
}

async function selectedEntryPoint(page: Page): Promise<string> {
  const entryPoint = await page
    .locator(".task-type-row.selected .task-type-name")
    .textContent();
  if (!entryPoint) throw new Error("Selected entry point was unavailable");
  return entryPoint.trim();
}

async function selectableAgentValues(page: Page): Promise<readonly string[]> {
  return page.locator(".agent-picker:visible option").evaluateAll((options) =>
    options
      .map((option) => option as HTMLOptionElement)
      .filter((option) => option.value.length > 0 && !option.disabled)
      .map((option) => option.value),
  );
}

async function expectControlledForm(
  page: Page,
  text: string,
  entryPoint: string,
  agent: string,
) {
  const input = page.locator(".input-textarea:visible");
  await expect(input).toHaveCount(1);
  await expect(input).toBeEnabled();
  await expect(input).toHaveValue(text);
  await expect(
    page.locator(".task-type-row.selected .task-type-name"),
  ).toHaveText(entryPoint);
  await expect(page.locator(".agent-picker:visible")).toHaveValue(agent);
}

async function expectDraftPropagation(
  sender: PageObserver,
  receiver: PageObserver,
  tid: number,
  oldText: string,
  text: string,
  senderSince: number,
  receiverSince: number,
): Promise<void> {
  await expect
    .poll(() => {
      const draftWasSent = sender
        .outbound("set_draft", { tid, since: senderSince })
        .some((control) => control.frame.content === text);
      const draftWasReceived = receiver
        .inbound("draft_updated", { tid, since: receiverSince })
        .some(
          (control) =>
            control.frame.old_draft === oldText &&
            control.frame.new_draft === text,
        );
      return draftWasSent && draftWasReceived;
    })
    .toBe(true);
}

async function observeLoadingTaskInsertion(page: Page): Promise<void> {
  await page.evaluate(() => {
    const testWindow = window as Window & {
      __cydoCrossTabLoading?: {
        state: { inserted: boolean };
        observer: MutationObserver;
      };
    };
    testWindow.__cydoCrossTabLoading?.observer.disconnect();
    const state = { inserted: false };
    const inspect = (node: Node) => {
      if (!(node instanceof Element)) return;
      if (
        node.matches(".session-empty") &&
        node.textContent?.includes("Loading task")
      )
        state.inserted = true;
      if (
        node
          .querySelector(".session-empty")
          ?.textContent?.includes("Loading task")
      )
        state.inserted = true;
    };
    const observer = new MutationObserver((records) => {
      for (const record of records)
        for (const node of record.addedNodes) inspect(node);
    });
    observer.observe(document.documentElement, {
      childList: true,
      subtree: true,
    });
    testWindow.__cydoCrossTabLoading = { state, observer };
  });
}

async function loadingTaskWasInserted(page: Page): Promise<boolean> {
  return page.evaluate(() => {
    const state = (
      window as Window & {
        __cydoCrossTabLoading?: { state: { inserted: boolean } };
      }
    ).__cydoCrossTabLoading;
    if (!state) throw new Error("Loading task observer was unavailable");
    return state.state.inserted;
  });
}

test("draft creation syncs title and body to another tab", async ({
  page,
  browser,
  baseURL,
}) => {
  const observer = installPassiveObserver(page);
  const context2 = await browser.newContext({ baseURL });
  const page2 = await context2.newPage();

  await enterSession(page);
  await enterSession(page2);

  const draftText = "cross tab draft sync body";
  const draftTid = await createPersistedDraft(page, observer, draftText);

  const tab2Draft = page2.locator(`.sidebar-item[data-tid="${draftTid}"]`);
  await expect(tab2Draft).toHaveCount(1);
  await expect(tab2Draft.locator(".sidebar-label")).toHaveText(draftText);
  await tab2Draft.click();
  await expect(page2.locator(".input-textarea:visible")).toHaveValue(draftText);

  await context2.close();
  await page.locator(".input-textarea:visible").fill("");
  await expect(
    page.locator(`.sidebar-item[data-tid="${draftTid}"]`),
  ).toHaveCount(0);
});

test("a pending draft sender adopts a later peer update", async ({
  page,
  browser,
  baseURL,
}) => {
  const observerA = installPassiveObserver(page);
  const contextB = await browser.newContext({ baseURL });
  const pageB = await contextB.newPage();
  const observerB = installPassiveObserver(pageB);

  await enterSession(page);
  await enterSession(pageB);

  const textA = "pending sender draft";
  const initialSenderStart = observerA.mark();
  const initialReceiverStart = observerB.mark();
  const tid = await createPersistedDraft(page, observerA, textA);
  await expectDraftPropagation(
    observerA,
    observerB,
    tid,
    "",
    textA,
    initialSenderStart,
    initialReceiverStart,
  );

  await selectPersistedDraft(pageB, tid);
  const inputA = page.locator(".input-textarea:visible");
  const inputB = pageB.locator(".input-textarea:visible");
  await expect(inputA).toHaveValue(textA);
  await expect(inputB).toHaveValue(textA);

  const textB = "pending peer replacement";
  const peerSenderStart = observerB.mark();
  const peerReceiverStart = observerA.mark();
  await inputB.fill(textB);
  await expectDraftPropagation(
    observerB,
    observerA,
    tid,
    textA,
    textB,
    peerSenderStart,
    peerReceiverStart,
  );
  await expect(inputA).toHaveValue(textB);

  const finalSenderStart = observerA.mark();
  const finalReceiverStart = observerB.mark();
  await inputA.fill(textA);
  await expectDraftPropagation(
    observerA,
    observerB,
    tid,
    textB,
    textA,
    finalSenderStart,
    finalReceiverStart,
  );
  await expect(inputB).toHaveValue(textA);

  await contextB.close();
});

test("an active task sender adopts a later peer update", async ({
  page,
  browser,
  baseURL,
  agentType,
}) => {
  const observerA = installPassiveObserver(page);
  const contextB = await browser.newContext({ baseURL });
  const pageB = await contextB.newPage();
  const observerB = installPassiveObserver(pageB);

  await enterSession(page);
  await sendMessage(page, 'Please reply with "ordinary-draft-cross-tab"');
  await expect(assistantText(page, "ordinary-draft-cross-tab")).toBeVisible({
    timeout: responseTimeout(agentType),
  });

  const tid = currentTaskTid(page);

  await pageB.goto(page.url());
  await selectPersistedDraft(pageB, tid);
  const inputA = page.locator(".input-textarea:visible");
  const inputB = pageB.locator(".input-textarea:visible");
  await expect(inputA).toHaveValue("");
  await expect(inputB).toHaveValue("");

  const textA = "ordinary sender draft";
  const initialSenderStart = observerA.mark();
  const initialReceiverStart = observerB.mark();
  await inputA.fill(textA);
  await expectDraftPropagation(
    observerA,
    observerB,
    tid,
    "",
    textA,
    initialSenderStart,
    initialReceiverStart,
  );
  await expect(inputB).toHaveValue(textA);

  const textB = "ordinary peer replacement";
  const peerSenderStart = observerB.mark();
  const peerReceiverStart = observerA.mark();
  await inputB.fill(textB);
  await expectDraftPropagation(
    observerB,
    observerA,
    tid,
    textA,
    textB,
    peerSenderStart,
    peerReceiverStart,
  );
  await expect(inputA).toHaveValue(textB);

  const finalSenderStart = observerA.mark();
  const finalReceiverStart = observerB.mark();
  await inputA.fill(textA);
  await expectDraftPropagation(
    observerA,
    observerB,
    tid,
    textB,
    textA,
    finalSenderStart,
    finalReceiverStart,
  );
  await expect(inputB).toHaveValue(textA);

  await contextB.close();
});
