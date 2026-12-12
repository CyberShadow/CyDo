import assert from "node:assert/strict";
import { serverEndpoints } from "../../web/src/serverEndpoints";
import type { TestBackend } from "./backend";

export async function rawSource(
  backend: TestBackend,
  tid: number,
  seq: number,
): Promise<unknown> {
  const response = await fetch(
    `${backend.baseURL}${serverEndpoints.rawSource}?tid=${tid}&seq=${seq}`,
  );
  assert.ok(
    response.ok,
    `Raw source for task ${tid}, seq ${seq}: HTTP ${response.status}`,
  );
  return response.json();
}
