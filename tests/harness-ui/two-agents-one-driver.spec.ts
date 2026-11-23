import { test as base } from "../playwright-fixtures";
import { randomUUID } from "node:crypto";
import { execFileSync, spawn } from "child_process";
import { mkdirSync, rmSync, symlinkSync } from "fs";
import { join } from "path";
import { writeTestConfig } from "../lib/config";

type WorkerFixtures = {
  backend: { baseURL: string };
};

function waitForOpen(ws: WebSocket): Promise<void> {
  return new Promise((resolve, reject) => {
    ws.addEventListener("open", () => resolve(), { once: true });
    ws.addEventListener(
      "error",
      () => reject(new Error("WebSocket failed to open")),
      { once: true },
    );
  });
}

function waitForMessage(
  ws: WebSocket,
  predicate: (data: any) => boolean,
  timeoutMs: number,
): Promise<any> {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => {
      ws.removeEventListener("message", onMessage);
      reject(
        new Error(
          `Timed out waiting for matching WebSocket message after ${timeoutMs}ms`,
        ),
      );
    }, timeoutMs);

    const onMessage = async (event: MessageEvent) => {
      try {
        let rawText: string;
        if (typeof event.data === "string") {
          rawText = event.data;
        } else if (event.data instanceof Blob) {
          rawText = await event.data.text();
        } else if (event.data instanceof ArrayBuffer) {
          rawText = Buffer.from(event.data).toString("utf8");
        } else {
          rawText = String(event.data);
        }
        const data = JSON.parse(rawText);
        if (!predicate(data)) {
          return;
        }
        clearTimeout(timeout);
        ws.removeEventListener("message", onMessage);
        resolve(data);
      } catch {
        // Ignore non-JSON frames.
      }
    };

    ws.addEventListener("message", onMessage);
  });
}

const test = base.extend<WorkerFixtures>({
  backend: [
    async (
      {},
      use: (value: WorkerFixtures["backend"]) => Promise<void>,
    ) => {
      const workDir = "/tmp/cydo-two-agents-one-driver";
      const workerHome = `${workDir}/home`;

      rmSync(workDir, { recursive: true, force: true });
      mkdirSync(`${workDir}/data`, { recursive: true });
      symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);
      mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
      writeTestConfig(
        `${workerHome}/.config/cydo/config.yaml`,
        [
          "default_agent: work-claude",
          "agents:",
          "  work-claude:",
          "    driver: claude",
          "    sandbox:",
          "      env:",
          '        CYDO_TEST_TITLE: "Work Title"',
          "  personal-claude:",
          "    driver: claude",
          "    sandbox:",
          "      env:",
          '        CYDO_TEST_TITLE: "Personal Title"',
          "workspaces:",
          "  local:",
          "    root: /tmp/cydo-test-workspace",
          "",
        ].join("\n"),
      );

      const wrapperPath = join(
        __dirname,
        "..",
        "title-one-shot-env-wrapper.sh",
      );
      const realClaudeBin = execFileSync("sh", ["-lc", "command -v claude"], {
        encoding: "utf8",
      }).trim();

      const proc = spawn(process.env.CYDO_BIN!, [], {
        detached: true,
        cwd: workDir,
        env: {
          ...process.env,
          CYDO_AUTH: "disabled",
          HOME: workerHome,
          CYDO_CLAUDE_BIN: wrapperPath,
          CYDO_REAL_CLAUDE_BIN: realClaudeBin,
          HTTPS_PROXY: "",
          https_proxy: "",
          NODE_TLS_REJECT_UNAUTHORIZED: "",
          XDG_DATA_HOME: `${workDir}/data`,
        },
        stdio: ["ignore", "inherit", "inherit"],
      });

      const baseURL = "http://localhost:3940";
      for (let i = 0; i < 60; i++) {
        try {
          const res = await fetch(baseURL);
          if (res.ok || res.status < 500) break;
        } catch {}
        await new Promise((resolve) => setTimeout(resolve, 500));
      }

      await use({ baseURL });

      try {
        process.kill(-proc.pid!, "SIGTERM");
      } catch {}
      await new Promise<void>((resolve) => proc.on("exit", resolve));
    },
    { scope: "worker" },
  ],
});

// Claude-only: the config declares both agents with `driver: claude` and
// wraps the Claude binary (CYDO_CLAUDE_BIN), whatever the cell's agent is.
test("two agents sharing a driver get separate sandbox envs", { tag: "@claude-only" }, async ({
  backend,
}) => {
  const ws = new WebSocket(`${backend.baseURL.replace("http", "ws")}/ws`);
  await waitForOpen(ws);

  async function createTask(agentName: string): Promise<number> {
    const created = waitForMessage(
      ws,
      (d) => d.type === "task_created" && typeof d.tid === "number",
      540_000,
    );
    ws.send(
      JSON.stringify({
        type: "create_task",
        workspace: "local",
        project_path: "/tmp/cydo-test-workspace",
        entry_point: "agentic",
        agent_name: agentName,
        correlation_id: `two-agents-${agentName}`,
      }),
    );
    return (await created).tid;
  }

  const tidWork = await createTask("work-claude");
  const tidPersonal = await createTask("personal-claude");

  for (const tid of [tidWork, tidPersonal]) {
    const end = waitForMessage(
      ws,
      (d) => d.type === "task_history_end" && d.tid === tid,
      540_000,
    );
    ws.send(JSON.stringify({ type: "request_history", tid }));
    await end;
  }

  const titleWork = waitForMessage(
    ws,
    (d) =>
      d.type === "title_update" && d.tid === tidWork && d.title === "Work Title",
    540_000,
  );
  const titlePersonal = waitForMessage(
    ws,
    (d) =>
      d.type === "title_update" &&
      d.tid === tidPersonal &&
      d.title === "Personal Title",
    540_000,
  );
  const resultWork = waitForMessage(
    ws,
    (d) =>
      d.tid === tidWork &&
      d.event?.type === "turn/result" &&
      d.event?.subtype === "success",
    540_000,
  );
  const resultPersonal = waitForMessage(
    ws,
    (d) =>
      d.tid === tidPersonal &&
      d.event?.type === "turn/result" &&
      d.event?.subtype === "success",
    540_000,
  );

  for (const tid of [tidWork, tidPersonal]) {
    ws.send(
      JSON.stringify({
        type: "message",
        correlation_id: randomUUID(),
        tid,
        content: [{ type: "text", text: 'Please reply with "done"' }],
      }),
    );
  }

  await Promise.all([titleWork, titlePersonal, resultWork, resultPersonal]);

  ws.close();
});
