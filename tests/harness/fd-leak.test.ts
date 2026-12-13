import assert from "node:assert/strict";
import { readdirSync, readFileSync, readlinkSync } from "node:fs";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { HarnessClient } from "../../web/src/headless/client";
import { waitForShadowOutput } from "../lib/suggestion-trace";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { killTask } from "../lib/session-lifecycle";

function getFdCount(pid: number): number {
  return readdirSync(`/proc/${pid}/fd`).length;
}

async function waitForFdStabilization(
  pid: number,
  timeoutMs: number = 540_000,
  pollMs: number = 200,
  stableSamples: number = 4,
): Promise<void> {
  let stableCount = 0;
  let lastCount = getFdCount(pid);
  const deadline = Date.now() + timeoutMs;

  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, pollMs));
    const current = getFdCount(pid);
    if (current === lastCount) {
      stableCount += 1;
      if (stableCount >= stableSamples) {
        return;
      }
      continue;
    }
    lastCount = current;
    stableCount = 0;
  }

  throw new Error(
    `FD count for backend pid ${pid} did not stabilize within ${timeoutMs}ms (last count: ${lastCount})`,
  );
}

function getFdDetails(pid: number): string[] {
  const fdDir = `/proc/${pid}/fd`;
  const entries = readdirSync(fdDir);
  return entries.map((fd) => {
    try {
      return `${fd} -> ${readlinkSync(`${fdDir}/${fd}`)}`;
    } catch {
      return `${fd} -> (unreadable)`;
    }
  });
}

function backendChildren(pid: number): string[] {
  return readFileSync(`/proc/${pid}/task/${pid}/children`, "utf8")
    .trim()
    .split(/\s+/)
    .filter(Boolean);
}

async function runSessionCycle(
  client: HarnessClient,
  agentType: string,
  backendPid: number,
  dataHome: string,
  reply: string,
) {
  const previousChildren = new Set(backendChildren(backendPid));
  const tid = await client.createTask(
    agentType,
    `Please reply with "${reply}"`,
  );
  const view = taskView(client, tid);
  // master fd-leak.spec.ts:74
  // master fd-leak.spec.ts:118
  await expect(assistantText(view, reply)).toBeVisible();
  await waitForShadowOutput(client, tid, dataHome);
  const beforeKill = client.frames.length;
  // master fd-leak.spec.ts:81
  // master fd-leak.spec.ts:124
  await killTask(client, tid);
  // Agy can start a cold history worker after the task worker has exited.
  // Wait for the exit reload before waiting for its tracked history response.
  if (agentType === "agy") {
    await client.waitFor(`task ${tid} reloads history after kill`, () =>
      client.frames
        .slice(beforeKill)
        .some(
          (frame) =>
            "type" in frame && frame.type === "task_reload" && frame.tid === tid,
        ),
    );
  }
  await client.waitForHistory();
  await client.waitFor("backend child processes from the session cycle to exit", () =>
    backendChildren(backendPid).every((pid) => previousChildren.has(pid)),
  );
}

harnessTest(
  "agent session teardown does not leak file descriptors",
  { backendReadiness: { path: "/_/ws", connection: "close" } },
  async ({ client, backend, agentType }) => {
    await waitForFdStabilization(backend.pid);

    const fdBefore = getFdCount(backend.pid);
    const fdDetailsBefore = getFdDetails(backend.pid);

    await runSessionCycle(client, agentType, backend.pid, backend.env.XDG_DATA_HOME!, "fd-leak-test");
    await waitForFdStabilization(backend.pid);

    const fdAfter = getFdCount(backend.pid);
    const fdDetailsAfter = getFdDetails(backend.pid);

    // Compute which FDs are new (leaked)
    const beforeSet = new Set(fdDetailsBefore);
    const leakedFds = fdDetailsAfter.filter((fd) => !beforeSet.has(fd));

    // FD count should not grow — leaked ThreadAnchor socket pairs add 2 FDs each
    // master fd-leak.spec.ts:92
    assert.ok(
      fdAfter <= fdBefore,
      `FD count grew from ${fdBefore} to ${fdAfter} after session teardown (leak of ${fdAfter - fdBefore} FDs).\n` +
        `Before (${fdBefore} FDs):\n${fdDetailsBefore.join("\n")}\n\n` +
        `After (${fdAfter} FDs):\n${fdDetailsAfter.join("\n")}\n\n` +
        `New FDs:\n${leakedFds.join("\n")}`,
    );
  },
);

harnessTest(
  "FD count stays stable across multiple session cycles",
  { backendReadiness: { path: "/_/ws", connection: "close" } },
  async ({ client, backend, agentType }) => {
    await waitForFdStabilization(backend.pid);

    const fdBaseline = getFdCount(backend.pid);
    const cycles = 3;
    const fdCounts: number[] = [fdBaseline];

    for (let i = 0; i < cycles; i++) {
      await runSessionCycle(client, agentType, backend.pid, backend.env.XDG_DATA_HOME!, `cycle-${i}`);
      await waitForFdStabilization(backend.pid);

      const fdNow = getFdCount(backend.pid);
      fdCounts.push(fdNow);
    }

    const fdFinal = fdCounts[fdCounts.length - 1]!;
    const fdDetailsAfter = getFdDetails(backend.pid);

    // master fd-leak.spec.ts:134
    assert.ok(
      fdFinal <= fdBaseline + 1, // allow 1 FD of slack
      `FD count drifted over ${cycles} cycles: ${fdCounts.join(" → ")}\n` +
        `Final FDs (${fdFinal}):\n${fdDetailsAfter.join("\n")}`,
    );
  },
);
