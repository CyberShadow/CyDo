import { openNodeWebSocket } from "../../web/src/headless/webSocket";
import { withBackendProcess } from "../lib/backend";
import { test as base, expect } from "../playwright-fixtures";
import { randomUUID } from "node:crypto";
import { execFileSync } from "child_process";
import { mkdirSync, cpSync, symlinkSync, writeFileSync } from "fs";
import { join } from "path";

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
      const workDir = "/tmp/cydo-suggestion-failure";
      const workerHome = `${workDir}/home`;

      mkdirSync(`${workDir}/data`, { recursive: true });
      symlinkSync("/tmp/cydo-test-workspace/defs", `${workDir}/defs`);

      mkdirSync(`${workerHome}/.config/cydo`, { recursive: true });
      cpSync(
        "/tmp/playwright-home/.config/cydo/config.yaml",
        `${workerHome}/.config/cydo/config.yaml`,
      );

      const codexHome = `${workDir}/codex-home`;
      mkdirSync(codexHome, { recursive: true });
      mkdirSync(`${codexHome}/shell_snapshots`, { recursive: true });
      writeFileSync(
        `${codexHome}/config.toml`,
        `model = "codex-mini-latest"
model_provider = "cydo-mock"
approval_policy = "never"
sandbox_mode = "danger-full-access"

[model_providers.cydo-mock]
name = "CyDo mock OpenAI"
base_url = "http://127.0.0.1:9000/v1"
wire_api = "responses"
requires_openai_auth = false
supports_websockets = false
`,
      );

      const wrapperPath = join(
        __dirname,
        "..",
        "suggestion-one-shot-fail-wrapper.sh",
      );
      const realClaudeBin = execFileSync("sh", ["-lc", "command -v claude"], {
        encoding: "utf8",
      }).trim();

      const baseURL = "http://localhost:3940";
      await withBackendProcess(
        {
          cwd: workDir,
          env: {
            ...process.env,
            CYDO_AUTH: "disabled",
            HOME: workerHome,
            CYDO_CLAUDE_BIN: wrapperPath,
            CYDO_REAL_CLAUDE_BIN: realClaudeBin,
            CODEX_HOME: codexHome,
            XDG_DATA_HOME: `${workDir}/data`,
          },
          stdio: ["ignore", "inherit", "inherit"],
        },
        () => use({ baseURL }),
        { baseURL },
      );
    },
    { scope: "worker" },
  ],

  baseURL: async ({ backend }, use) => {
    await use(backend.baseURL);
  },
});

test("suggestion one-shot rejection keeps session responsive", async ({
  backend,
}) => {
  const ws = openNodeWebSocket(`${backend.baseURL.replace("http", "ws")}/_/ws`);
  await waitForOpen(ws);

  const createdPromise = waitForMessage(
    ws,
    (data) => data.type === "task_created" && typeof data.tid === "number",
    540_000,
  );
  ws.send(
    JSON.stringify({
      type: "create_task",
      workspace: "local",
      project_path: "/tmp/cydo-test-workspace",
      entry_point: "agentic",
      correlation_id: "repro",
    }),
  );

  const created = await createdPromise;
  const tid = created.tid as number;

  const historyEndPromise = waitForMessage(
    ws,
    (data) => data.type === "task_history_end" && data.tid === tid,
    540_000,
  );
  ws.send(JSON.stringify({ type: "request_history", tid }));
  await historyEndPromise;

  let revision = 0;
  for (let i = 0; i < 6; i++) {
    const resultPromise = waitForMessage(
      ws,
      (data) =>
        data.event?.type === "turn/result" && data.event?.subtype === "success",
      540_000,
    );
    const correlationId = randomUUID();
    const sealed = waitForMessage(
      ws,
      (data) =>
        data.type === "draft_updated" &&
        data.tid === tid &&
        data.op === "seal" &&
        data.correlation_id === correlationId,
      540_000,
    );
    ws.send(
      JSON.stringify({
        type: "seal_draft",
        correlation_id: correlationId,
        tid,
        base_rev: revision,
        item_id: randomUUID(),
        text: 'Please reply with "done"',
        image_ids: [],
        composer: "",
      }),
    );
    revision = (await sealed).rev;
    await resultPromise;
  }

  ws.close();
});

test("top-level task creation rejects missing entry point", async ({
  backend,
}) => {
  const ws = openNodeWebSocket(`${backend.baseURL.replace("http", "ws")}/_/ws`);
  await waitForOpen(ws);

  const correlationId = randomUUID();
  const rejectionPromise = waitForMessage(
    ws,
    (data) =>
      data.type === "task_write_result" &&
      data.correlation_id === correlationId,
    540_000,
  );

  ws.send(
    JSON.stringify({
      type: "create_task",
      workspace: "local",
      project_path: "/tmp/cydo-test-workspace",
      correlation_id: correlationId,
    }),
  );

  const rejection = await rejectionPromise;
  expect(rejection.tid).toBe(-1);
  expect(rejection.error).toBe(
    "Top-level task creation requires an entry point",
  );
  ws.close();
});
