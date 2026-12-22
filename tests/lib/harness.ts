import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  checkProtocol,
  observeProtocol,
  readCaptures,
} from "../../scripts/claude-inspect/inventory.mjs";
import claudeReview from "../data/claude-protocol-review.json";
import { configureTreeSitterAssets } from "../../web/src/lib/treeSitterRuntime";
import { fieldsOfClass } from "../../web/src/taskStateFields";
import { HarnessClient } from "../../web/src/headless/client";
import { closeSnapshots } from "../../web/src/headless/snapshot";
import { extractResultText } from "../../web/src/toolResultFields";
import { parseTestAgent, type AgentType } from "./agent";
import { withBackend, type TestBackend } from "./backend";

const catalogFields = fieldsOfClass("catalog");

async function verifyResumedCatalog(client: HarnessClient) {
  const bootstraps = client.frames.filter(
    (frame) =>
      "type" in frame &&
      (frame.type === "tasks_resume" ||
        (frame.type === "tasks_list" && frame.complete)),
  );
  if (
    !bootstraps.some(
      (frame) => "type" in frame && frame.type === "tasks_resume",
    )
  )
    return;
  const latest = bootstraps.at(-1);
  assert.ok(latest && "type" in latest);
  assert.equal(
    client.catalogImageFloor,
    latest.type === "tasks_resume" ? latest.draft_images_seq : undefined,
  );

  const cold = new HarnessClient({ catalogResume: false });
  try {
    await cold.waitForTaskList();
    await client.waitFor(
      "resumed and cold catalogs at the same checkpoint",
      () => {
        cold.assertHealthy();
        const checkpoint = client.catalogCheckpoint;
        const coldCheckpoint = cold.catalogCheckpoint;
        if (
          !checkpoint ||
          !coldCheckpoint ||
          checkpoint.epoch !== coldCheckpoint.epoch ||
          checkpoint.rev !== coldCheckpoint.rev
        )
          return false;
        assert.deepEqual(
          new Set(client.tasks.keys()),
          new Set(cold.tasks.keys()),
        );
        for (const [tid, row] of client.tasks) {
          const expected = cold.tasks.get(tid)!;
          for (const field of catalogFields) {
            if (field === "childCount" || field === "serverDraftImages")
              continue;
            assert.deepEqual(
              row[field],
              expected[field],
              `task ${tid} field ${field}`,
            );
          }
          // seq is sampled from a global counter on send, outside the row revision.
          assert.deepEqual(
            row.serverDraftImages.images,
            expected.serverDraftImages.images,
            `task ${tid} draft images`,
          );
          assert.ok(
            row.serverDraftImages.seq <= expected.serverDraftImages.seq,
            `task ${tid} draft image sequence is ahead of the cold row`,
          );
        }
        return true;
      },
    );
  } finally {
    cold.close();
  }
}

type AgentRestriction = [AgentType, ...AgentType[]];

type Options = {
  backendEnv?: Record<string, string>;
  cydoConfig?: string | ((agentType: AgentType) => string);
  backendLogPath?: string;
  backendReadiness?: { path: "/_/ws"; connection: "close" };
  allowUnknownAgentData?: boolean;
  claudeProtocol?: { expect: string[] };
} & (
  | { only?: never; except?: never; because?: never }
  | { only: AgentRestriction; except?: never; because: string }
  | { only?: never; except: AgentRestriction; because: string }
);

type Body = (context: {
  client: HarnessClient;
  agentType: AgentType;
  backend: TestBackend;
}) => Promise<void>;

const tests: { title: string; options: Options; body: Body }[] = [];

export function harnessTest(title: string, options: Options, body: Body) {
  assert.ok(
    !tests.some((test) => test.title === title),
    `Duplicate test title: ${title}`,
  );
  for (const name of ["only", "except"] as const) {
    const restriction = options[name] as AgentType[] | undefined;
    if (!restriction) continue;
    if (restriction.length === 0)
      throw new Error(
        `Empty ${name} restriction in ${process.argv[1]} (${title})`,
      );
    if (typeof options.because !== "string" || options.because.trim() === "")
      throw new Error(
        `Missing because for ${name} restriction in ${process.argv[1]} (${title})`,
      );
  }
  tests.push({ title, options, body });
}

export async function waitForStartupDiscovery(
  client: HarnessClient,
  cursor = 0,
) {
  // The reply follows the bootstrap scan status, which is sent only if
  // discovery was active when the socket connected.
  await client.requestTaskTypes("local", "/tmp/cydo-test-workspace");
  await client.waitFor("startup discovery scan to finish", () => {
    const scanFrames = client.frames
      .slice(cursor)
      .filter((frame) => "type" in frame && frame.type === "scan_status");
    return !scanFrames.at(-1)?.scanning;
  });
}

export function sealTaskMessage(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  const task = client.tasks.get(tid);
  assert.ok(task, `Task ${tid} is unavailable`);
  return client.seal(tid, task.draftRev, text);
}

export async function expectSealedPromptReturn(
  client: HarnessClient,
  tid: number,
  cursor: number,
  prompt: string,
) {
  const returned = await client.waitFor(
    "sealed prompt returned to composer",
    () =>
      client.frames.slice(cursor).find(
        (frame) =>
          "type" in frame &&
          frame.type === "draft_updated" &&
          frame.tid === tid &&
          frame.op === "return",
      ),
  );
  assert.ok("type" in returned && returned.type === "draft_updated");
  assert.equal(returned.prefix, prompt);
  assert.equal(client.tasks.get(tid)?.serverDraft, prompt);
  assert.deepEqual(client.tasks.get(tid)?.outbox, []);
  return returned;
}

/** Wait until the turn fed by the unique matching system message has replied and ended. */
export function waitForTurnAfterSystemMessage(
  client: HarnessClient,
  tid: number,
  text: string,
) {
  return client.waitForTurnIdle(tid, (task) => {
    const matches = client.systemMessages(task, text);
    assert.ok(
      matches.length <= 1,
      `expected one "${text}" system message in task ${tid}, found ${matches.length}`,
    );
    if (matches.length === 0) return false;
    return task.messages
      .slice(task.messages.indexOf(matches[0]!) + 1)
      .some((message) => message.type === "assistant");
  });
}

export function commandResults(
  client: HarnessClient,
  tid: number,
  command: string,
): string[] {
  const results: string[] = [];
  for (const block of client.tasks.get(tid)?.blocks.values() ?? []) {
    if (block.type !== "tool_use" || !block.result) continue;
    const input = block.input as
      | { command?: unknown; cmd?: unknown }
      | undefined;
    const source = input?.command ?? input?.cmd;
    if (typeof source !== "string" || source.trim() !== command) continue;
    const output = extractResultText(block.result.content);
    if (output !== null) results.push(output.trim());
  }
  return results;
}

export async function runHarness(file: string) {
  const [stem, title] = process.argv.slice(2);
  if (stem === "--list") {
    console.log(
      JSON.stringify(
        tests.map(({ title, options }) => ({
          file,
          title,
          only: options.only,
          except: options.except,
          because: options.because,
          records: [],
        })),
      ),
    );
    return;
  }
  const matches = tests.filter(
    (test) =>
      file.split("/").at(-1) === `${stem}.test.ts` && test.title === title,
  );
  assert.equal(
    matches.length,
    1,
    `Expected one test for ${stem} / ${title}, found ${matches.length}`,
  );
  const { options, body } = matches[0]!;

  // ShellCommandInput reads the configured parser even on the initial render.
  // Use the same pinned WASM bytes emitted into the browser's asset directory.
  const assetDir = process.env.CYDO_SHELL_PARSER_ASSETS!;
  const assets = readdirSync(assetDir);
  const readAsset = (pattern: RegExp) => {
    const matches = assets.filter((asset) => pattern.test(asset));
    assert.equal(
      matches.length,
      1,
      `Expected one shell parser asset for ${pattern}`,
    );
    return readFileSync(join(assetDir, matches[0]!));
  };
  const runtime = readAsset(/^web-tree-sitter-.+\.wasm$/);
  configureTreeSitterAssets({
    kind: "bytes",
    loadRuntime: () => Promise.resolve(runtime),
    loadLanguage: async (grammar) =>
      readAsset(new RegExp(`^tree-sitter-${grammar}-.+\\.wasm$`)),
  });
  const agentType = parseTestAgent(process.env.CYDO_TEST_AGENT);
  assert.ok(
    (!options.only || options.only.includes(agentType)) &&
      !options.except?.includes(agentType),
    `${title} excludes agent ${agentType}`,
  );
  const cydoConfig =
    typeof options.cydoConfig === "function"
      ? options.cydoConfig(agentType)
      : options.cydoConfig;
  // Match the per-test timeout in tests/playwright.config.ts.
  const timeoutMs = 600_000;
  const budget = new AbortController();
  let closeClient: (() => void) | undefined;
  const timer = setTimeout(() => {
    budget.abort(
      new Error(`Test "${title}" exceeded the ${timeoutMs} ms timeout`),
    );
    closeClient?.();
  }, timeoutMs);
  const claudeProtocol =
    agentType === "claude" ? options.claudeProtocol : undefined;
  const captureDir =
    claudeProtocol && mkdtempSync(join(tmpdir(), "cydo-claude-protocol-"));
  const client = await withBackend(
    {
      ...options.backendEnv,
      ...(captureDir && {
        CYDO_CLAUDE_BIN: resolve("claude-capture-wrapper.sh"),
        CYDO_REAL_CLAUDE_BIN: process.env.CYDO_CLAUDE_BIN ?? "claude",
        CYDO_CAPTURE_DIR: captureDir,
      }),
    },
    async (backend) => {
      const connection = new HarnessClient();
      closeClient = () => {
        connection.close();
      };
      try {
        await connection.waitForTaskList();
        await body({ client: connection, agentType, backend });
        await connection.waitForHistory();
        connection.assertHealthy();
        await verifyResumedCatalog(connection);
        return connection;
      } finally {
        connection.close();
        closeClient = undefined;
        await closeSnapshots();
      }
    },
    {
      cydoConfig,
      budget: budget.signal,
      readinessRequest: options.backendReadiness,
      logPath: options.backendLogPath,
    },
  ).finally(() => {
    clearTimeout(timer);
  });
  if (claudeProtocol && captureDir) {
    const inventory = observeProtocol(await readCaptures(captureDir));
    const problems = checkProtocol(
      claudeReview,
      inventory,
      claudeProtocol.expect,
    );
    rmSync(captureDir, { recursive: true });
    assert.equal(
      problems.length,
      0,
      `Claude protocol review (docs/claude-cli-upgrades.md):\n${problems.join(
        "\n",
      )}`,
    );
  }
  if (!options.allowUnknownAgentData) {
    const problems = client.unknownAgentData();
    assert.equal(
      problems.length,
      0,
      `Unknown agent data:\n${problems.join("\n---\n")}`,
    );
  }
}
