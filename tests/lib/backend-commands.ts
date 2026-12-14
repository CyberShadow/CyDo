import { readFileSync } from "node:fs";
import { setTimeout as delay } from "node:timers/promises";
import type { HarnessClient } from "../../web/src/headless/client";

export async function sendWhileBackendStopped<T>(
  client: HarnessClient,
  pid: number,
  send: () => T,
): Promise<T> {
  // Put the requests on one socket before the backend can grant a wake.
  process.kill(pid, "SIGSTOP");
  try {
    await client.waitFor("backend paused before reading commands", () =>
      /^State:\s+T/m.test(readFileSync(`/proc/${pid}/status`, "utf8")),
    );
    const requests = send();
    await client.waitFor(
      "requests written to the socket",
      () => client["socket"]!.bufferedAmount === 0,
    );
    await delay(50);
    return requests;
  } finally {
    process.kill(pid, "SIGCONT");
  }
}
