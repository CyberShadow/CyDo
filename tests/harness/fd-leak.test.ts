import { readdirSync, readFileSync, readlinkSync } from "node:fs";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import type { HarnessClient } from "../../web/src/headless/client";
import { waitForShadowOutput } from "../lib/suggestion-trace";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { killTask } from "../lib/session-lifecycle";

async function waitForStartupDiscovery(client: HarnessClient): Promise<void> {
  // Startup calls discoveryService.refresh(config) (source/cydo/server/app.d:1109),
  // which runs workspace discovery and then native session enumeration, keeping
  // scanInProgress_ true until both finish. onWebSocketAccepted (app.d:1236-1248)
  // sends tasks_list, notices_list, and scan_status{scanning:true} if a scan is
  // still active. Waiting for discovery to finish ensures no new startup FDs
  // are opened after the baseline is captured.
  await client.requestTaskTypes("local", "/tmp/cydo-test-workspace");
  await client.waitFor("startup discovery scan to finish", () => {
    const scanFrames = client.frames.filter(
      (frame) => "type" in frame && frame.type === "scan_status",
    );
    const latest = scanFrames.at(-1);
    return latest === undefined || !latest.scanning;
  });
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
    await waitForStartupDiscovery(client);
    // The first AgentProcess initializes ae's process-lifetime reaper sockets.
    const dataHome = backend.env.XDG_DATA_HOME!;
    await runSessionCycle(client, agentType, backend.pid, dataHome, "reaper-warmup");

    const fdDetailsBefore = getFdDetails(backend.pid);
    const beforeSet = new Set(fdDetailsBefore);

    await runSessionCycle(client, agentType, backend.pid, dataHome, "fd-leak-test");

    // Compare FD identity (fd number + readlink target, where socket/pipe
    // inodes are unique) rather than raw counts so a startup AnchorSocket
    // closing after the baseline cannot mask a newly leaked FD.
    // master fd-leak.spec.ts:92
    await client.waitFor(
      () => {
        const fdDetailsAfter = getFdDetails(backend.pid);
        const leakedFds = fdDetailsAfter.filter((fd) => !beforeSet.has(fd));
        return (
          `FD set to contain no entries outside baseline after session teardown ` +
          `(${leakedFds.length} new FD(s), baseline ${fdDetailsBefore.length}, current ${fdDetailsAfter.length}).\n` +
          `Before (${fdDetailsBefore.length} FDs):\n${fdDetailsBefore.join("\n")}\n\n` +
          `After (${fdDetailsAfter.length} FDs):\n${fdDetailsAfter.join("\n")}\n\n` +
          `New FDs:\n${leakedFds.join("\n")}`
        );
      },
      () => getFdDetails(backend.pid).every((fd) => beforeSet.has(fd)),
    );
  },
);

harnessTest(
  "FD count stays stable across multiple session cycles",
  { backendReadiness: { path: "/_/ws", connection: "close" } },
  async ({ client, backend, agentType }) => {
    await waitForStartupDiscovery(client);
    const dataHome = backend.env.XDG_DATA_HOME!;
    await runSessionCycle(client, agentType, backend.pid, dataHome, "reaper-warmup");

    const fdDetailsBaseline = getFdDetails(backend.pid);
    const baselineSet = new Set(fdDetailsBaseline);
    const cycles = 3;
    const fdCounts: number[] = [fdDetailsBaseline.length];

    for (let i = 0; i < cycles; i++) {
      await runSessionCycle(client, agentType, backend.pid, dataHome, `cycle-${i}`);

      // Allow at most 1 new FD entry outside the baseline so a startup FD
      // closing after the baseline cannot widen the tolerated slack.
      // master fd-leak.spec.ts:134
      await client.waitFor(
        () => {
          const fdDetailsAfter = getFdDetails(backend.pid);
          const newFds = fdDetailsAfter.filter((fd) => !baselineSet.has(fd));
          return (
            `new FDs outside baseline to stay <= 1 after cycle ${i} ` +
            `(currently ${newFds.length} new, total history: ${[...fdCounts, fdDetailsAfter.length].join(" → ")})\n` +
            `Current FDs (${fdDetailsAfter.length}):\n${fdDetailsAfter.join("\n")}\n\n` +
            `New FDs:\n${newFds.join("\n")}`
          );
        },
        () =>
          getFdDetails(backend.pid).filter((fd) => !baselineSet.has(fd))
            .length <= 1,
      );
      fdCounts.push(getFdDetails(backend.pid).length);
    }
  },
);
