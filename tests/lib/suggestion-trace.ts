import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";

export function suggestionTracePath(dataHome: string, traceId: string) {
  return join(dataHome, "cydo", "suggestion-debug", traceId);
}

export async function waitForShadowOutput(
  client: HarnessClient,
  tid: number,
  dataHome: string,
): Promise<string[]> {
  const path = await client.waitFor("suggestion shadow output", () => {
    const traceId = client.tasks.get(tid)?.suggestionTraceId;
    if (!traceId) return;
    const output = join(
      suggestionTracePath(dataHome, traceId),
      "suggestions.json",
    );
    if (existsSync(output)) return output;
  });
  return JSON.parse(readFileSync(path, "utf8"));
}
