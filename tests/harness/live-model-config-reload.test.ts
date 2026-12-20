import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { blockedCommand } from "../lib/blocked-command";
import type { AgentType } from "../lib/agent";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";
import { rawSource } from "../lib/raw-source";
import { endTask } from "../lib/session-lifecycle";

const workspace = "/tmp/cydo-test-workspace";
const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
const profiles = {
  claude: ["claude-sonnet-4-6", "low", "high", "anthropic"],
  codex: ["gpt-5.2-codex", "low", "high", "openai"],
  pi: ["anthropic/claude-sonnet-4-6", "low", "high", "anthropic"],
  opencode: ["anthropic/claude-sonnet-4-6", "low", "high", "anthropic"],
  agy: ["gemini-4-neon", "medium", "high", "gemini"],
} as const;

function profile(agent: AgentType) {
  assert.notEqual(agent, "copilot");
  return profiles[agent as keyof typeof profiles];
}

function config(agent: AgentType, effort: string) {
  return `default_agent: ${agent}
log_level: trace
agents:
  ${agent}:
    model_aliases:
      large: {model: ${profile(agent)[0]}, effort: ${effort}}
workspaces:
  local:
    root: ${workspace}
`;
}

const reloadCases = [
  ["applies a reloaded alias effort to the running agent", false, undefined],
  [
    "applies a reload made during a turn once the turn ends, with no further prompt",
    true,
    undefined,
  ],
  ["reports normalized Claude effort after a reload", false, "claude"],
  [
    "reports the OpenCode default variant as empty effort after a reload",
    false,
    "opencode",
  ],
  ["reports the Pi native clamp as synced after a reload", false, "pi"],
] as const;

for (const [title, duringTurn, only] of reloadCases) {
  // Copilot has no live model or effort change.
  harnessTest(
    title,
    {
      ...(only
        ? {
            only: [only],
            because: "Exercises the driver's native effort normalization",
          }
        : {
            except: ["copilot"],
            because: "Copilot has no live model or effort change",
          }),
      cydoConfig: (agent) => config(agent, profile(agent)[1]),
    },
    async ({ client, agentType, backend }) => {
      const [model, initialEffort, normalEffort, captureApi] =
        profile(agentType);
      const [reloadedEffort, runningEffort] =
        only === "claude"
          ? ["HIGH", "high"]
          : only === "opencode"
            ? ["default", ""]
            : only === "pi"
              ? ["xhigh", "max"]
              : [normalEffort, normalEffort];
      const tid = await client.createDraftTask(
        agentType,
        "Reload live effort",
        "local",
        workspace,
      );
      const result = await client.setTaskOverrides(tid, {
        model_class: "large",
      });
      assert.equal(result.error, undefined);
      const send = async (text: string) => {
        client.sendMessage(tid, text);
        await client.waitForTurnIdle(tid, (task) =>
          [...task.blocks.values()].some(
            (block) => block.type === "text" && block.text.includes(text),
          ),
        );
      };
      await send("Live effort before configuration reload");
      assert.equal(client.tasks.get(tid)?.liveModel?.effort, initialEffort);

      if (duringTurn) {
        const gate = blockedCommand(backend.wsDir, "live-model-reload");
        try {
          client.sendMessage(tid, gate.prompt);
          await gate.waitForStart(client);
          await client.waitFor(
            "blocked turn is active",
            () => client.tasks.get(tid)?.isProcessing,
          );
          writeTestConfig(configPath, config(agentType, reloadedEffort));
          await client.waitFor(
            "model change waits for the blocked turn",
            () => {
              const live = client.tasks.get(tid)?.liveModel;
              return (
                live?.status === "waiting" && live.effort === initialEffort
              );
            },
          );
        } finally {
          gate.release();
        }
        await client.waitForTurnIdle(tid);
      } else {
        writeTestConfig(configPath, config(agentType, reloadedEffort));
      }
      const live = await client.waitFor(
        "reloaded effort applied to the live model",
        () => {
          const current = client.tasks.get(tid)?.liveModel;
          return current?.status === "synced" &&
            current.effort !== initialEffort
            ? current
            : undefined;
        },
      );
      assert.equal(live.model, model);
      assert.equal(live.effort, runningEffort);
      assert.deepEqual((await client.reloadHistory(tid)).liveModel, live);
      const offset = readMockCapture(captureApi).length;
      const prompt = "Live effort after configuration reload";
      await send(prompt);
      const request = readMockCapture<{
        model: string;
        effort?: string;
        reasoningEffort?: string;
        userText: string | null;
        lastUserTextBlocks?: string[];
        stream?: boolean;
        tools?: unknown[];
      }>(captureApi)
        .slice(offset)
        .find((record) =>
          agentType === "claude"
            ? record.stream === true &&
              record.lastUserTextBlocks?.includes(prompt)
            : agentType === "pi"
              ? record.tools?.length &&
                record.userText
                  ?.replace(/\n+\[\/SYSTEM\]\s*$/, "")
                  .trimEnd()
                  .endsWith(prompt)
              : record.userText === prompt,
        );
      assert.equal(request?.model, model.replace(/^anthropic\//, ""));
      assert.equal(
        agentType === "codex" ? request?.reasoningEffort : request?.effort,
        only === "opencode" ? null : runningEffort,
      );
    },
  );
}

const claudeCaptureDir = `${workspace}/claude-model-controls`;
const claudeCaptureEnv = {
  CYDO_CLAUDE_BIN: resolve("claude-capture-wrapper.sh"),
  CYDO_REAL_CLAUDE_BIN: process.env.CYDO_CLAUDE_BIN ?? "claude",
  CYDO_CAPTURE_DIR: claudeCaptureDir,
};

const claudeProfileModel = "claude-opus-4-8";
const claudeExplicitModel = "claude-sonnet-5-5";
const claudeProfilePair = [claudeProfileModel, "high"];

function writeClaudeProfile(
  path: string,
  settings: {
    model: string;
    effortLevel?: string;
    env?: { ANTHROPIC_MODEL: string };
  } = {
    model: claudeProfileModel,
    effortLevel: "high",
  },
) {
  mkdirSync(path, { recursive: true });
  writeFileSync(join(path, "settings.json"), JSON.stringify(settings));
}

function writeClaudeTaskModel(modelClass: string) {
  const dir = join(workspace, ".cydo");
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "task-types.yaml"),
    `task_types:
  conversation:
    model_class: ${JSON.stringify(modelClass)}
`,
  );
}

async function expectClaudeLiveDefault(client: HarnessClient, tid: number) {
  const live = await client.waitFor("Claude applies the live default", () => {
    const current = client.tasks.get(tid)?.liveModel;
    return current?.status === "refused" ||
      (current?.status === "synced" && current.model === "")
      ? current
      : undefined;
  });
  assert.deepEqual(
    [live.status, live.model, live.effort],
    ["synced", "", ""],
    live.reason,
  );
}

async function expectClaudeDefaultOpening(client: HarnessClient, tid: number) {
  const cursor = client.frames.length;
  client.resumeTask(tid);
  const opening = await client.waitFor("first synced opening model", () =>
    liveUpdates(client, tid, cursor).find(({ status }) => status === "synced"),
  );
  assert.deepEqual([opening.model, opening.effort], ["", ""]);
  assert.ok(!opening.reason);
}

// Retiring an alias exercises each driver’s native default on resume.
harnessTest(
  "reports the native selection after resuming with a retired alias",
  {
    only: ["opencode", "agy", "claude"],
    because:
      "OpenCode retains the pair, Antigravity loads its default, and Claude restores the last model",
    cydoConfig: (agent) => {
      if (agent === "claude") writeClaudeTaskModel("large");
      return retiredAliasConfig(agent, true);
    },
  },
  async ({ client, agentType, backend }) => {
    const claude = agentType === "claude";
    if (claude) writeClaudeProfile(backend.env.CLAUDE_CONFIG_DIR!);
    const [model, effort, defaultModel] = retiredAliasSelection(agentType);
    const start = () =>
      client.createDraftTask(
        agentType,
        "Retire live alias",
        "local",
        workspace,
      );
    const prompt = async (tid: number, reply: string) => {
      const message = `reply with "${reply}"`;
      client.sendMessage(tid, message);
      await client.waitForTurnIdle(tid, (task) =>
        [...task.blocks.values()].some(
          (block) => block.type === "text" && block.text.includes(reply),
        ),
      );
      if (claude) {
        const [request] = claudeRequests(message);
        assert.ok(request, `Missing provider request for ${message}`);
        return request;
      }
      const request = readMockCapture<{
        userText: string | null;
        model: string;
        effort: string | null;
        tools?: unknown[];
      }>(profile(agentType)[3])
        .reverse()
        .find(
          (record) =>
            record.userText?.includes(message) &&
            (agentType !== "opencode" || record.tools?.length),
        );
      assert.ok(request, `Missing provider request for ${message}`);
      return request;
    };

    const tid = await start();
    if (!claude) {
      assert.equal(
        (await client.setTaskOverrides(tid, { model_class: "large" })).error,
        undefined,
      );
    }
    const providerModel = model.replace(/^anthropic\//, "");
    const initialRequest = await prompt(tid, "Use the alias model");
    assert.deepEqual(
      [initialRequest.model, initialRequest.effort],
      [providerModel, effort],
    );
    if (claude) {
      writeClaudeTaskModel("{{ '' }}");
      await expectClaudeLiveDefault(client, tid);
      // End before another turn can replace the last assistant row's model.
      await endTask(client, tid);
      const baseline = await start();
      const fresh = await prompt(baseline, "Show the native default");
      assert.deepEqual([fresh.model, fresh.effort], claudeProfilePair);
      await endTask(client, baseline);
      const resumeCursor = client.frames.length;
      await expectClaudeDefaultOpening(client, tid);
      const metadata = await client.waitFor(
        "Claude publishes the restored profile model before the next prompt",
        () =>
          client.frames
            .slice(resumeCursor)
            .find(
              (frame) =>
                "event" in frame &&
                frame.tid === tid &&
                frame.event.type === "session/metadata" &&
                frame.event.model === fresh.model,
            ),
      );
      assert.ok("seq" in metadata && metadata.seq !== undefined);
      const native = (await rawSource(backend, tid, metadata.seq)) as {
        type: string;
        response: {
          subtype: string;
          response: { model: string };
        };
      };
      assert.deepEqual(
        [native.type, native.response.subtype, native.response.response.model],
        ["control_response", "success", fresh.model],
      );
      const resumed = await prompt(tid, "Use the model after resume");
      assert.deepEqual(
        [resumed.model, resumed.effort],
        [fresh.model, fresh.effort],
      );
      return;
    }
    const clearReason =
      agentType === "opencode"
        ? "Model can't be cleared on a running task. Start a new task to use the default model."
        : "Model can't be cleared on a running task. End the task to clear it.";
    const refused = () => {
      const live = client.tasks.get(tid)?.liveModel;
      return live?.status === "refused" ? live : undefined;
    };
    writeTestConfig(configPath, retiredAliasConfig(agentType, false));
    assert.equal(
      (await client.waitFor("retired alias clear refused", refused)).reason,
      clearReason,
    );

    await endTask(client, tid);
    assert.equal(client.tasks.get(tid)?.liveModel, undefined);

    const baseline = await start();
    const defaultRequest = await prompt(baseline, "Show the native default");
    assert.equal(defaultRequest.model, defaultModel);
    await endTask(client, baseline);

    client.resumeTask(tid);
    const resumed = await client.waitFor("resumed selection settles", () => {
      const live = client.tasks.get(tid)?.liveModel;
      return live?.status === "synced" || live?.status === "refused"
        ? live
        : undefined;
    });
    const resumedRequest = await prompt(tid, "Use the model after resume");
    if (agentType === "agy") {
      assert.deepEqual(
        [resumed.status, resumed.model, resumed.effort],
        ["synced", "", ""],
      );
      assert.ok(!resumed.reason);
      assert.deepEqual(
        [resumedRequest.model, resumedRequest.effort],
        [defaultRequest.model, defaultRequest.effort],
      );
      assert.notEqual(resumedRequest.model, initialRequest.model);
    } else {
      assert.deepEqual(
        [resumed.status, resumed.model, resumed.effort, resumed.reason],
        ["refused", model, effort, clearReason],
      );
      assert.deepEqual(
        [resumedRequest.model, resumedRequest.effort],
        [providerModel, effort],
      );
      assert.notEqual(resumedRequest.model, defaultRequest.model);
    }
  },
);

function retiredAliasSelection(agent: AgentType) {
  if (agent === "claude")
    return [claudeExplicitModel, "medium", claudeProfileModel] as const;
  assert.ok(agent === "opencode" || agent === "agy");
  return agent === "opencode"
    ? (["anthropic/claude-opus-4-6", "low", "claude-sonnet-4-6"] as const)
    : (["gemini-3.1-pro", "low", "gemini-4-neon"] as const);
}

function retiredAliasConfig(agent: AgentType, hasAlias: boolean) {
  const [model, effort] = retiredAliasSelection(agent);
  // Antigravity's built-in large alias otherwise resolves to a named model.
  const aliases = hasAlias
    ? agent === "claude"
      ? `{large: {model: ${model}}}`
      : `{large: {model: ${model}, effort: ${effort}}}`
    : agent === "agy"
      ? '{large: ""}'
      : "{}";
  return `default_agent: ${agent}
log_level: trace
agents:
  ${agent}:
    model_aliases: ${aliases}
workspaces:
  local:
    root: ${workspace}
`;
}

// Pi accepts an unqualified ID when exactly one native provider offers it.
harnessTest(
  "keeps the qualified running model for a unique unqualified Pi selection",
  {
    only: ["pi"],
    because: "Pi resolves unqualified IDs against its native model catalog",
    cydoConfig: (agent) =>
      config(agent, profile(agent)[1]).replace(
        "anthropic/claude-sonnet-4-6",
        "claude-sonnet-4-6",
      ),
  },
  async ({ client }) => {
    const tid = await client.createDraftTask(
      "pi",
      "Unique unqualified model",
      "local",
      workspace,
    );
    assert.equal(
      (await client.setTaskOverrides(tid, { model_class: "large" })).error,
      undefined,
    );
    const cursor = client.frames.length;
    const prompt = 'reply with "Using the uniquely named Pi model"';
    client.sendMessage(tid, prompt);
    await client.waitForTurnIdle(tid, (task) =>
      [...task.blocks.values()].some(
        (block) =>
          block.type === "text" &&
          block.text.includes("Using the uniquely named Pi model"),
      ),
    );
    const qualified = profile("pi")[0];
    const current = client.tasks.get(tid)?.liveModel;
    assert.equal(current?.status, "synced");
    assert.equal(current.model, qualified);
    assert.ok(
      !client.frames
        .slice(cursor)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" ||
              frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            frame.task.live_model?.status === "applying",
        ),
      "Resolving the saved ID to the running model must avoid a live switch",
    );
  },
);

function claudeControls() {
  return readdirSync(claudeCaptureDir).flatMap((pid) =>
    readFileSync(join(claudeCaptureDir, pid, "stdin.ndjson"), "utf8")
      .split("\n")
      .slice(0, -1)
      .map((line): { request?: { subtype?: string } } => JSON.parse(line))
      .filter(({ request }) =>
        ["set_model", "apply_flag_settings"].includes(request?.subtype ?? ""),
      ),
  );
}

function claudeAliasConfig(model: string, effort = "high", marker = "") {
  return config("claude", effort)
    .replace(profile("claude")[0], model)
    .replace(
      "    model_aliases:\n",
      `    model_aliases:\n${marker ? `      ${marker}: sonnet\n` : ""}`,
    );
}

function liveUpdates(client: HarnessClient, tid: number, cursor: number) {
  return client.frames
    .slice(cursor)
    .flatMap((frame) =>
      "type" in frame &&
      (frame.type === "task_updated" ||
        frame.type === "task_catalog_updated") &&
      frame.task.tid === tid &&
      frame.task.live_model
        ? [frame.task.live_model]
        : [],
    );
}

// The pinned Pi extension API changes the native selection inside a handled command.
for (const [title, change, requested, initial, changed] of [
  [
    "Pi reports an extension's model and effort with native source",
    "model",
    "low",
    "low",
    "high",
  ],
  [
    "Pi reapplies a saved clamp after an extension changes the effort",
    "effort",
    "xhigh",
    "max",
    "low",
  ],
] as const) {
  harnessTest(
    title,
    {
      only: ["pi"],
      because: "Exercises a native Pi extension command and its state readback",
      cydoConfig: config("pi", requested),
    },
    async ({ client, backend }) => {
      const tid = await client.createDraftTask("pi", title, "local", workspace);
      assert.equal(
        (await client.setTaskOverrides(tid, { model_class: "large" })).error,
        undefined,
      );
      const baseline = "Pi extension selection baseline";
      client.sendMessage(tid, baseline);
      await waitForReply(client, tid, baseline);
      const [model] = profile("pi");
      const opened = client.tasks.get(tid)?.liveModel;
      assert.deepEqual(
        [opened?.model, opened?.effort, opened?.status],
        [model, initial, "synced"],
      );
      const cursor = client.frames.length;
      const nativeModel =
        change === "model" ? "anthropic/claude-haiku-4-5" : model;
      client.sendMessage(tid, `/extension-selection ${change}`);
      await client.waitFor("Pi publishes the extension selection", () =>
        liveUpdates(client, tid, cursor).some(
          (update) => update.model === nativeModel && update.effort === changed,
        ),
      );
      if (change === "model") {
        const source = await client.waitFor("Pi publishes model metadata", () =>
          client.frames
            .slice(cursor)
            .find(
              (frame) =>
                "event" in frame &&
                frame.tid === tid &&
                frame.event.type === "session/metadata" &&
                frame.event.model === nativeModel,
            ),
        );
        assert.ok("seq" in source && source.seq !== undefined);
        const native = (await rawSource(backend, tid, source.seq)) as {
          type: string;
          command: string;
          success: boolean;
          data: {
            model: { provider: string; id: string };
            thinkingLevel: string;
          };
        };
        assert.deepEqual(
          [native.type, native.command, native.success],
          ["response", "get_state", true],
        );
        assert.equal(
          `${native.data.model.provider}/${native.data.model.id}`,
          nativeModel,
        );
        assert.equal(native.data.thinkingLevel, changed);
      }
      await client.waitFor("Pi restores its saved selection", () => {
        const updates = liveUpdates(client, tid, cursor);
        const changedIndex = updates.findIndex(
          (update) => update.model === nativeModel && update.effort === changed,
        );
        return (
          changedIndex >= 0 &&
          updates
            .slice(changedIndex + 1)
            .some(
              (update) =>
                update.status === "synced" &&
                update.model === model &&
                update.effort === initial,
            )
        );
      });
    },
  );
}

async function reloadClaudeAlias(
  client: HarnessClient,
  model: string,
  effort: string,
) {
  const marker = "reload-witness";
  const cursor = client.frames.length;
  writeTestConfig(configPath, claudeAliasConfig(model, effort, marker));
  await client.waitFor("reloaded alias catalog", () =>
    client.frames
      .slice(cursor)
      .some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          frame.agents.some((agent) =>
            agent.models.some(({ name }) => name === marker),
          ),
      ),
  );
  return cursor;
}

function claudeRequests(prompt: string) {
  return readMockCapture<{
    stream: boolean;
    model: string;
    effort: string;
    lastUserTextBlocks: string[];
    tools?: unknown[];
  }>("anthropic").filter(
    (record) =>
      record.stream &&
      record.tools?.length &&
      record.lastUserTextBlocks.some((block) => block.includes(prompt)),
  );
}

async function startClaudeAlias(client: HarnessClient) {
  const tid = await client.createDraftTask(
    "claude",
    "Claude alias reload",
    "local",
    workspace,
  );
  assert.equal(
    (await client.setTaskOverrides(tid, { model_class: "large" })).error,
    undefined,
  );
  return tid;
}

async function waitForReply(client: HarnessClient, tid: number, text: string) {
  await client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.includes(text),
    ),
  );
}

// Claude resolves its explicit launch alias in the native init.
harnessTest(
  "Claude confirms its launch alias and skips an equivalent native ID reload",
  {
    only: ["claude"],
    because: "Checks Claude's native init and model control requests",
    cydoConfig: claudeAliasConfig("sonnet"),
    backendEnv: claudeCaptureEnv,
  },
  async ({ client }) => {
    const tid = await startClaudeAlias(client);
    const model = "claude-sonnet-5-5";
    const baseline = "Claude launch alias baseline";
    client.sendMessage(tid, baseline);
    await waitForReply(client, tid, baseline);
    assert.ok(
      claudeRequests(baseline).some((request) => request.model === model),
    );
    await client.waitFor("Claude confirms the concrete launch model", () => {
      const live = client.tasks.get(tid)?.liveModel;
      return live?.status === "synced" && live.model === model;
    });
    const before = claudeControls();
    const cursor = await reloadClaudeAlias(client, model, "high");
    const followUp = "Claude confirmed alias follow-up";
    client.sendMessage(tid, followUp);
    await waitForReply(client, tid, followUp);
    assert.ok(
      claudeRequests(followUp).some((request) => request.model === model),
    );
    assert.ok(
      liveUpdates(client, tid, cursor).every(
        ({ status }) => status === "synced",
      ),
    );
    assert.deepEqual(claudeControls(), before);
  },
);

// Claude reports native medium effort when launched with the med alias.
harnessTest(
  "Claude skips an effort apply when med is reloaded as medium",
  {
    only: ["claude"],
    because: "Checks Claude's native effort alias and control requests",
    cydoConfig: claudeAliasConfig(claudeExplicitModel, "med"),
    backendEnv: claudeCaptureEnv,
  },
  async ({ client }) => {
    const tid = await startClaudeAlias(client);
    const baseline = "Claude med alias baseline";
    client.sendMessage(tid, baseline);
    await waitForReply(client, tid, baseline);
    assert.ok(
      claudeRequests(baseline).some(
        ({ model, effort }) =>
          model === claudeExplicitModel && effort === "medium",
      ),
    );
    const running = client.tasks.get(tid)?.liveModel;
    assert.equal(running?.status, "synced");
    assert.equal(running.effort, "medium");
    const before = claudeControls();

    const cursor = await reloadClaudeAlias(
      client,
      claudeExplicitModel,
      "medium",
    );
    const followUp = "Claude medium alias follow-up";
    client.sendMessage(tid, followUp);
    await waitForReply(client, tid, followUp);
    assert.ok(
      claudeRequests(followUp).some(
        ({ model, effort }) =>
          model === claudeExplicitModel && effort === "medium",
      ),
    );
    assert.ok(
      liveUpdates(client, tid, cursor).every(
        ({ status, effort }) => status === "synced" && effort === "medium",
      ),
    );
    assert.deepEqual(claudeControls(), before);
  },
);

// Claude accepts uppercase effort and natively falls back on Fable refusal.
harnessTest(
  "Claude preserves a native refusal across an effort casing reload",
  {
    only: ["claude"],
    because:
      "Checks Claude's session-wide Fable refusal and accepted effort casing",
    cydoConfig: claudeAliasConfig("claude-fable-5-2"),
    backendEnv: claudeCaptureEnv,
  },
  async ({ client }) => {
    const tid = await startClaudeAlias(client);
    client.sendMessage(tid, "refuse-fallback-test");
    await waitForReply(client, tid, "fallback-answer");
    await client.waitFor(
      "Claude publishes the native refusal",
      () => client.tasks.get(tid)?.liveModel?.status === "refused",
    );
    const refused = client.tasks.get(tid)?.liveModel;
    assert.equal(refused?.status, "refused");
    assert.equal(refused.model, "claude-opus-4-8");
    assert.match(refused.reason ?? "", /Switched to Opus 4\.8/);
    const before = claudeControls();
    const cursor = await reloadClaudeAlias(client, "claude-fable-5-2", "HIGH");
    const followUp = "Claude refusal casing follow-up";
    client.sendMessage(tid, followUp);
    await waitForReply(client, tid, followUp);
    assert.ok(
      claudeRequests(followUp).some(
        (request) => request.model === refused.model,
      ),
    );
    for (const update of liveUpdates(client, tid, cursor))
      assert.deepEqual(update, refused);
    assert.deepEqual(claudeControls(), before);
  },
);

// The real CLI emits the refusal and original_model after the reload is Waiting.
harnessTest(
  "Claude attributes a late Fable refusal while the Sonnet reload is waiting",
  {
    only: ["claude"],
    because: "Checks Claude's session-wide native fallback attribution",
    cydoConfig: claudeAliasConfig("fable"),
  },
  async ({ client, backend }) => {
    const tid = await startClaudeAlias(client);
    const prompt = "refuse-fallback-test hold model refusal";
    const release = join(backend.wsDir, "model-refusal.release");
    client.sendMessage(tid, prompt);
    const latest = "claude-sonnet-5-5";
    try {
      await client.waitFor("held Fable provider request", () =>
        claudeRequests(prompt).some(
          ({ model }) => model === "claude-fable-5-2",
        ),
      );
      await reloadClaudeAlias(client, latest, "high");
      await client.waitFor(
        "Sonnet reload waits for Fable turn",
        () => client.tasks.get(tid)?.liveModel?.status === "waiting",
      );
    } finally {
      writeFileSync(release, "");
    }

    await waitForReply(client, tid, "fallback-answer");
    assert.ok(
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/retracted" &&
          frame.event.notice?.body?.includes("Switched to Opus 4.8"),
      ),
    );
    await client.waitFor(
      "latest Sonnet pair syncs after the Fable refusal",
      () => {
        const live = client.tasks.get(tid)?.liveModel;
        assert.notEqual(live?.status, "refused", live?.reason);
        return (
          live?.status === "synced" &&
          live.model === latest &&
          live.effort === "high"
        );
      },
    );
    const followUp = "Latest Sonnet provider request after Fable refusal";
    client.sendMessage(tid, followUp);
    await waitForReply(client, tid, followUp);
    const requests = claudeRequests(followUp);
    assert.ok(requests.length, "Expected a provider request for the follow-up");
    for (const { model, effort } of requests) {
      assert.deepEqual([model, effort], [latest, "high"]);
    }
  },
);

// Claude uses the profile selection when CyDo leaves the model unset.
for (const selection of ["fable", "settings", "profile-env"] as const) {
  const reset = selection !== "fable";
  harnessTest(
    selection === "profile-env"
      ? "Claude matches the profile environment model on live clear and resume"
      : reset
        ? "Claude applies a live model clear and opens on the profile default"
        : "Claude keeps a profile Fable refusal on the first turn",
    {
      only: ["claude"],
      because:
        "Checks Claude's native profile selection and session-wide fallback",
      cydoConfig: () => {
        writeClaudeTaskModel("{{ '' }}");
        return claudeAliasConfig("claude-sonnet-5-5", '""');
      },
      backendEnv: claudeCaptureEnv,
    },
    async ({ client, backend }) => {
      const fable = "claude-fable-5-2";
      const fallback = claudeProfileModel;
      writeClaudeProfile(
        backend.env.CLAUDE_CONFIG_DIR!,
        selection === "profile-env"
          ? {
              model: claudeExplicitModel,
              effortLevel: "high",
              env: { ANTHROPIC_MODEL: claudeProfileModel },
            }
          : reset
            ? undefined
            : { model: fable },
      );
      const start = () =>
        client.createDraftTask("claude", "Profile default", "local", workspace);
      const send = async (tid: number, prompt: string) => {
        client.sendMessage(tid, prompt);
        await waitForReply(client, tid, prompt);
        const [request] = claudeRequests(prompt);
        assert.ok(request, `Missing provider request for ${prompt}`);
        return [request.model, request.effort];
      };
      if (reset) {
        const baseline = await start();
        const fresh = await send(baseline, "Claude fresh profile selection");
        assert.deepEqual(fresh, claudeProfilePair);
        await endTask(client, baseline);

        const tid = await start();
        assert.equal(
          (
            await client.setTaskOverrides(tid, {
              model_class: claudeExplicitModel,
            })
          ).error,
          undefined,
        );
        assert.deepEqual(
          await send(tid, "Claude selection before clearing the model"),
          [claudeExplicitModel, "medium"],
        );
        const beforeClear = claudeControls();
        assert.equal((await client.setTaskOverrides(tid, {})).error, undefined);
        await expectClaudeLiveDefault(client, tid);
        assert.deepEqual(
          await send(tid, "Claude selection after the live clear"),
          fresh,
        );
        assert.equal(claudeControls().length, beforeClear.length + 1);
        assert.equal(
          claudeControls().filter(
            ({ request }) => request?.subtype === "set_model",
          ).length,
          1,
        );

        await endTask(client, tid);
        await expectClaudeDefaultOpening(client, tid);
        assert.deepEqual(
          await send(tid, "Claude selection after resuming the cleared task"),
          fresh,
        );
        await endTask(client, tid);

        const beforeResume = claudeControls();
        const resumeCursor = client.frames.length;
        await expectClaudeDefaultOpening(client, baseline);
        const metadata = await client.waitFor(
          "Claude publishes the already-applied model before the next prompt",
          () =>
            client.frames
              .slice(resumeCursor)
              .find(
                (frame) =>
                  "event" in frame &&
                  frame.tid === baseline &&
                  frame.event.type === "session/metadata" &&
                  frame.event.model === claudeProfileModel,
              ),
        );
        assert.ok("seq" in metadata && metadata.seq !== undefined);
        const native = (await rawSource(backend, baseline, metadata.seq)) as {
          type: string;
          response: {
            subtype: string;
            response: { applied: { model: string } };
          };
        };
        assert.deepEqual(
          [
            native.type,
            native.response.subtype,
            native.response.response.applied.model,
          ],
          ["control_response", "success", claudeProfileModel],
        );
        assert.deepEqual(claudeControls(), beforeResume);
        assert.deepEqual(
          await send(baseline, "Claude selection after resuming the baseline"),
          fresh,
        );
        assert.deepEqual(claudeControls(), beforeResume);
        return;
      }
      const tid = await start();
      const prompt = "refuse-fallback-test";
      client.sendMessage(tid, prompt);
      await waitForReply(client, tid, "fallback-answer");
      assert.equal(claudeRequests(prompt)[0]?.model, fable);
      await client.waitFor(
        "Claude publishes the native default refusal",
        () => client.tasks.get(tid)?.liveModel?.status === "refused",
      );
      const refused = client.tasks.get(tid)?.liveModel;
      assert.equal(refused?.status, "refused");
      assert.equal(refused.model, fallback);
      assert.match(refused.reason ?? "", /Switched to Opus 4\.8/);

      const followUp = "Provider selection after the Claude profile refusal";
      client.sendMessage(tid, followUp);
      await waitForReply(client, tid, followUp);
      assert.deepEqual(
        [...new Set(claudeRequests(followUp).map(({ model }) => model))],
        [fallback],
      );
      assert.deepEqual(client.tasks.get(tid)?.liveModel, refused);
      assert.deepEqual(claudeControls(), []);
    },
  );
}
