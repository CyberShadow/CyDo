import type { DraftUpdatedMessage } from "../../web/src/protocol";
import { expect, type Page } from "../harness-ui/fixtures";

export * from "../harness-ui/fixtures";

export function observeDraftUpdates(page: Page) {
  let connected = false;
  const drafts: Array<Pick<DraftUpdatedMessage, "tid" | "new_draft">> = [];
  page.on("websocket", (socket) => {
    if (new URL(socket.url()).pathname !== "/_/ws") return;
    socket.on("framereceived", ({ payload }) => {
      const frame = JSON.parse(payload.toString());
      if (frame.type === "agents_list") connected = true;
      if (frame.type === "draft_updated") drafts.push(frame);
    });
  });
  return {
    ready: () => expect.poll(() => connected).toBe(true),
    waitFor: (tid: number, draft: string) =>
      expect
        .poll(() =>
          drafts.some((frame) => frame.tid === tid && frame.new_draft === draft),
        )
        .toBe(true),
  };
}

export async function openDraftObserver(page: Page) {
  const peer = await page.context().newPage();
  const updates = observeDraftUpdates(peer);
  await peer.goto(new URL("/", page.url()).href);
  await updates.ready();
  return { peer, waitFor: updates.waitFor };
}
