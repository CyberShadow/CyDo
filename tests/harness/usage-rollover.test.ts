import { readMockCapture } from "../../web/src/test-support/appendLogs";
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { blockedCommand } from "../lib/blocked-command";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";
import {
  codexUsageLimits,
  codexUsageWindow,
  configureOAuth,
  configureUsage,
  setCodexUsage,
  setUsage,
  writeCodexChatgptProfile,
} from "../lib/plan-usage";

const backendEnv = {
  ANTHROPIC_API_KEY: "",
  CLAUDE_CODE_OAUTH_TOKEN: "",
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
  HTTPS_PROXY: "http://127.0.0.1:9000",
  NODE_TLS_REJECT_UNAUTHORIZED: "0",
};

// The idle rollover case needs a driver with plan usage and reset timestamps.
harnessTest(
  "usage becomes unknown at rollover while idle",
  {
    only: ["claude", "codex"],
    because: "Requires plan usage with a five-hour reset",
    cydoConfig: (agentType) => `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {${agentType}: {usage_polling_period: {timespan: {hours: 1}}}}
`,
    backendEnv: { ...backendEnv, OPENAI_API_KEY: "" },
  },
  async ({ client, agentType, backend }) => {
    const rowId = agentType === "claude" ? "five_hour" : "codex:primary";
    if (agentType === "claude") {
      await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 94, 10);
    } else {
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
      await setCodexUsage({
        plan_type: "plus",
        rate_limit: codexUsageLimits(
          codexUsageWindow(94, 300, Math.floor(Date.now() / 1000) + 10),
        ),
        credits: null,
        additional_rate_limits: null,
      });
    }

    const tid = await client.createTask(agentType, "hello");
    const initialIndex = await client.waitFor("94% five-hour usage", () => {
      const index = client.frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.rows.some(
            (window) =>
              window.id === rowId &&
              window.measure.utilization === 94 &&
              window.resets_at !== undefined,
          ),
      );
      return index === -1 ? undefined : index;
    });
    const initial = client.frames[initialIndex];
    assert.ok(initial && "type" in initial && initial.type === "agent_usage");

    const resetsAt = initial.rows.find(
      (window) => window.id === rowId,
    )?.resets_at;
    assert.ok(typeof resetsAt === "number");

    const resultIndex = await client.waitFor("first turn result", () => {
      const index = client.frames.findIndex(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result",
      );
      return index === -1 ? undefined : index;
    });
    assert.ok(
      Date.now() < resetsAt * 1000,
      "First turn must end before rollover",
    );

    await client.waitFor("five-hour usage becomes unknown after reset", () =>
      client.frames
        .slice(Math.max(initialIndex, resultIndex) + 1)
        .find(
          (frame) =>
            "type" in frame &&
            frame.type === "agent_usage" &&
            frame.agent === initial.agent &&
            frame.updated_at === initial.updated_at &&
            frame.rows.some(
              (window) =>
                window.id === rowId &&
                window.resets_at === resetsAt &&
                window.measure.utilization === undefined,
            ),
        ),
    );
    assert.ok(
      Date.now() >= resetsAt * 1000,
      "Rollover arrived before its reset",
    );
    assert.ok(
      !client.frames
        .slice(resultIndex + 1)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            (frame.event.type === "turn/working" ||
              frame.event.type === "turn/result"),
        ),
      "Expected rollover without another turn",
    );
  },
);

// Both plan-usage drivers poll at startup with their default schedule.
harnessTest(
  "default usage polling reports account usage during the first turn",
  {
    only: ["claude", "codex"],
    because: "Requires a driver that polls account plan usage at startup",
    cydoConfig: (agentType) => `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {${agentType}: {driver: ${agentType}}}
`,
    backendEnv: { ...backendEnv, OPENAI_API_KEY: "" },
  },
  async ({ client, agentType, backend }) => {
    const rowId = agentType === "claude" ? "five_hour" : "codex:primary";
    if (agentType === "claude") {
      await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 37, 18_000);
    } else {
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
      await setCodexUsage({
        plan_type: "plus",
        rate_limit: codexUsageLimits(codexUsageWindow(37, 300)),
        credits: null,
        additional_rate_limits: null,
      });
    }

    // Keep the first turn open so a turn-end poll cannot satisfy the test.
    const gate = blockedCommand(backend.wsDir, "startup-usage-poll");
    const tid = await client.createTask(agentType, gate.prompt);
    let first;
    try {
      first = await client.waitFor(
        "startup poll or first turn result",
        () =>
          client.frames.find(
            (frame) =>
              ("type" in frame &&
                frame.type === "agent_usage" &&
                frame.rows.some(
                  (window) =>
                    window.id === rowId &&
                    window.models === undefined &&
                    window.measure.utilization === 37,
                )) ||
              ("event" in frame &&
                frame.tid === tid &&
                frame.event.type === "turn/result"),
          ),
      );
    } finally {
      gate.release();
    }
    assert.ok(
      "type" in first && first.type === "agent_usage",
      "Expected polled usage before the first turn result",
    );
  },
);

const codexModel = "gpt-5.3-codex";
const sparkModel = "gpt-5.3-codex-spark";

// Both drivers expose model-scoped limits that the banner filters by task model.
harnessTest(
  "model-specific limits follow the task's model",
  {
    only: ["claude", "codex"],
    because: "Requires model-scoped plan limits and live model overrides",
    cydoConfig: (agentType) => {
      const aliases =
        agentType === "claude"
          ? "large: sonnet, medium: fable, small: haiku"
          : `large: ${codexModel}, medium: ${sparkModel}, small: ${codexModel}`;
      return `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  ${agentType}:
    model_aliases: {${aliases}}
`;
    },
    backendEnv: { ...backendEnv, OPENAI_API_KEY: "" },
  },
  async ({ client, agentType, backend }) => {
    const isClaude = agentType === "claude";
    const initialModel = isClaude ? "sonnet" : codexModel;
    const scopedModel = isClaude ? "fable" : sparkModel;
    const scopedLabel = isClaude ? "Fable weekly" : "Spark 5h";
    const sharedRowId = isClaude ? "seven_day" : "codex:primary";
    if (isClaude) {
      configureOAuth(backend.env.CLAUDE_CONFIG_DIR!);
      const resets_at = "2099-01-01T00:00:00Z";
      await setUsage({
        seven_day: { utilization: 25, resets_at },
        limits: [
          {
            kind: "weekly_scoped",
            group: "weekly",
            percent: 40,
            resets_at,
            scope: { model: { display_name: "Fable" } },
          },
        ],
      });
    } else {
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
      await setCodexUsage({
        plan_type: "plus",
        rate_limit: codexUsageLimits(codexUsageWindow(25, 10080)),
        credits: null,
        additional_rate_limits: [
          {
            metered_feature: "codex_spark",
            limit_name: "Spark",
            normal_model_slug: sparkModel,
            rate_limit: codexUsageLimits(codexUsageWindow(40, 300)),
          },
        ],
      });
    }
    const tid = await client.createTask(agentType, "hello");
    const task = await client.waitFor(`usage model ${initialModel}`, () => {
      const current = client.tasks.get(tid);
      return current?.usageModel === initialModel ? current : undefined;
    });
    assert.ok(task.usageAgent);
    await client.waitFor(`shared and ${scopedLabel} limits`, () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.agent === task.usageAgent &&
          frame.rows.some((row) => row.id === sharedRowId) &&
          frame.rows.some(
            (row) =>
              row.label === scopedLabel &&
              row.models?.length === 1 &&
              row.models[0] === scopedModel,
          ),
      ),
    );
    const view = await taskView(client, tid);
    await expect(view.locator(".account-usage-label")).toHaveText("Week");
    const tooltip = await view
      .locator(".account-usage-row")
      .getAttribute("title");
    assert.match(
      tooltip ?? "",
      new RegExp(
        `^Week: 25\\.0%, resets: [^\\n]+\\nOther limits: ${scopedLabel} 40%$`,
      ),
    );

    await client.waitFor("first turn result", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result",
      ),
    );
    const change = await client.setTaskOverrides(tid, {
      model_class: "medium",
    });
    assert.equal(change.error, undefined);
    await client.waitFor(
      `task update for ${scopedModel}`,
      () => client.tasks.get(tid)?.usageModel === scopedModel,
    );
    await expect(
      (await taskView(client, tid)).getByText(scopedLabel, { exact: true }),
    ).toBeVisible();
  },
);

// This checks how Claude's default alias is resolved at session init.
harnessTest(
  "usage model follows Claude's reported model after session init",
  {
    only: ["claude"],
    because:
      "Exercises a Claude alias that the driver resolves at session init",
    cydoConfig: `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  claude:
    model_aliases: {large: default, medium: default, small: default}
    usage_polling_period: never
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createDraftTask(
      agentType,
      "Model reporting",
      "local",
      "/tmp/cydo-test-workspace",
    );
    await client.waitFor(
      "resolved usage model before launch",
      () => client.tasks.get(tid)?.usageModel === "default",
    );
    assert.ok(
      !client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "session/init",
      ),
    );

    client.sendMessage(tid, "hello");
    const model = await client.waitFor("driver model from session/init", () => {
      for (const frame of client.frames) {
        if (
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "session/init"
        )
          return frame.event.model;
      }
    });
    const family = /^claude-(?:\d+-)*([a-z]+)(?:-|$)/.exec(model)?.[1];
    assert.ok(
      family,
      `Expected a concrete Claude model from session/init, got ${model}`,
    );
    await client.waitFor(
      "reported model in task state",
      () => client.tasks.get(tid)?.usageModel === family,
    );
  },
);

const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
const workspace = "/tmp/cydo-test-workspace";
const usageConfig = (agentType: string) => `default_agent: ${agentType}
workspaces:
  local:
    root: ${workspace}
agents:
  ${agentType}:
    driver: ${agentType}
    usage_polling_period: never
`;
const claudeConfig = usageConfig("claude");
const codexInitialModel = "gpt-5.6-sol";
const codexUpdatedModel = "gpt-5.6-terra";

// Both drivers bind a reported model and usage profile to a live task.
harnessTest(
  "live usage survives removal of the configured agent",
  {
    only: ["claude", "codex"],
    because: "Requires a live session with a reported usage model and profile",
    backendEnv: { OPENAI_API_KEY: "" },
    cydoConfig: (agentType) => {
      const model = agentType === "claude" ? "default" : codexInitialModel;
      return `${usageConfig(agentType)}  work-${agentType}:
    driver: ${agentType}
    model_aliases: {large: ${model}, medium: ${model}, small: ${model}}
    usage_polling_period: never
`;
    },
  },
  async ({ client, agentType, backend }) => {
    if (agentType === "codex")
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    const agentName = `work-${agentType}`;
    const tid = await client.createTask(agentName, "hello");
    await client.waitForTurnIdle(
      tid,
      (task) =>
        task.alive &&
        client.frames.some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "turn/result" &&
            !frame.event.is_error,
        ),
    );
    const running = client.tasks.get(tid);
    assert.ok(running);
    const { model, usageModel, usageAgent } = running;
    assert.ok(usageAgent);
    const expectedModel =
      agentType === "claude"
        ? model?.match(/^claude-(?:\d+-)*([a-z]+)(?:-|$)/)?.[1]
        : model;
    assert.ok(
      expectedModel,
      `Expected a concrete ${agentType} model, got ${model}`,
    );
    assert.equal(usageModel, expectedModel);

    writeTestConfig(configPath, usageConfig(agentType));
    await client.waitFor(`reloaded catalog without ${agentName}`, () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          !frame.agents.some(({ name }) => name === agentName),
      ),
    );

    const fresh = new HarnessClient();
    try {
      await fresh.waitForTaskList();
      const snapshot = fresh.frames
        .filter((frame) => "type" in frame && frame.type === "tasks_list")
        .flatMap((frame) => frame.tasks)
        .find((task) => task.tid === tid);
      assert.ok(snapshot);
      assert.equal(snapshot.alive, true);
      assert.equal(snapshot.usage_model, usageModel);
      assert.equal(snapshot.usage_agent, usageAgent);
      await fresh.reloadHistory(tid);
      const details = fresh.frames.find(
        (frame) =>
          "type" in frame && frame.type === "task_details" && frame.tid === tid,
      );
      assert.ok(
        details && "type" in details && details.type === "task_details",
      );
      assert.equal(snapshot.agent_name, agentName);
      assert.equal(snapshot.alive, true);
      assert.equal(snapshot.usage_model, usageModel);
      assert.equal(snapshot.usage_agent, usageAgent);
      assert.equal(fresh.connected, true);

      const existing = client.tasks.get(tid);
      assert.equal(existing?.alive, true);
      assert.equal(existing.usageModel, usageModel);
      assert.equal(existing.usageAgent, usageAgent);
      assert.equal(client.connected, true);
    } finally {
      fresh.close();
    }
  },
);

// Both drivers expose the model resolved from aliases in draft task snapshots.
harnessTest(
  "alias reload updates draft usage on the existing connection",
  {
    only: ["claude", "codex"],
    because: "Requires model aliases and a draft usage model",
    cydoConfig: (agentType) => {
      const model = agentType === "claude" ? "sonnet" : codexInitialModel;
      return `${usageConfig(agentType)}    model_aliases: {large: ${model}, medium: ${model}, small: ${model}}
`;
    },
  },
  async ({ client, agentType }) => {
    const initialModel = agentType === "claude" ? "sonnet" : codexInitialModel;
    const updatedModel = agentType === "claude" ? "fable" : codexUpdatedModel;
    const tid = await client.createDraftTask(
      agentType,
      "Alias reload",
      "local",
      workspace,
    );
    const before = await client.waitFor(
      `draft snapshot with ${initialModel}`,
      () =>
        client.frames.find(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" ||
              frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            frame.task.usage_model === initialModel,
        ),
    );
    assert.ok(
      "type" in before &&
        (before.type === "task_updated" ||
          before.type === "task_catalog_updated"),
    );
    assert.equal(before.task.alive ?? false, false);
    assert.equal(before.task.browse_only ?? false, false);
    const since = client.frames.length;
    writeTestConfig(
      configPath,
      `${usageConfig(agentType)}    display_name: Reloaded aliases
    model_aliases: {large: ${updatedModel}, medium: ${updatedModel}, small: ${updatedModel}}
`,
    );
    await client.waitFor("reloaded alias catalog", () =>
      client.frames
        .slice(since)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "agents_list" &&
            frame.agents.some(
              ({ display_name }) => display_name === "Reloaded aliases",
            ),
        ),
    );
    const after = await client.waitFor(
      `draft update with ${updatedModel}`,
      () =>
        client.frames
          .slice(since)
          .find(
            (frame) =>
              "type" in frame &&
              (frame.type === "task_updated" ||
                frame.type === "task_catalog_updated") &&
              frame.task.tid === tid &&
              frame.task.usage_model === updatedModel,
          ),
    );
    assert.ok(
      "type" in after &&
        (after.type === "task_updated" ||
          after.type === "task_catalog_updated"),
    );
    assert.equal(after.task.alive ?? false, false);
    assert.equal(
      after.task.browse_only ?? false,
      before.task.browse_only ?? false,
    );
    assert.equal(after.task.resumable ?? false, before.task.resumable ?? false);
    assert.equal(client.tasks.get(tid)?.usageModel, updatedModel);
  },
);

// Both drivers expose the resolved usage model in stopped task snapshots.
harnessTest(
  "task type reload recovers usage for a stopped task with an invalid model template",
  {
    only: ["claude", "codex"],
    because: "Requires model aliases and a stopped task usage model",
    backendEnv: { OPENAI_API_KEY: "" },
    cydoConfig: (agentType) => {
      const aliases =
        agentType === "claude"
          ? "large: sonnet, medium: fable, small: haiku"
          : `large: ${codexInitialModel}, medium: ${codexUpdatedModel}, small: gpt-5.6-luna`;
      return `${usageConfig(agentType)}    model_aliases: {${aliases}}
`;
    },
  },
  async ({ client, agentType, backend }) => {
    if (agentType === "codex")
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
    const initialModel = agentType === "claude" ? "sonnet" : codexInitialModel;
    const updatedModel = agentType === "claude" ? "fable" : codexUpdatedModel;
    const tid = await client.createTask(agentType, "hello", "blank");
    await client.waitForTurnIdle(tid, (task) => task.alive);
    client.killTask(tid, "task");
    await client.waitFor(`stopped task with ${initialModel} usage`, () => {
      const task = client.tasks.get(tid);
      return task?.alive === false && task.usageModel === initialModel;
    });
    const healthyTid = await client.createDraftTask(
      agentType,
      "Healthy task",
      "local",
      workspace,
    );

    const taskTypesPath = join(dirname(configPath), "task-types.yaml");
    const writeModelClass = (modelClass: string) =>
      writeFileSync(
        taskTypesPath,
        `task_types:
  blank:
    model_class: "${modelClass}"
`,
      );
    const waitForModelUpdate = (since: number, model: string | undefined) =>
      client.waitFor(`stopped task update with usage model ${model}`, () =>
        client.frames
          .slice(since)
          .find(
            (frame) =>
              "type" in frame &&
              (frame.type === "task_updated" ||
                frame.type === "task_catalog_updated") &&
              frame.task.tid === tid &&
              !frame.task.alive &&
              frame.task.usage_model === model,
          ),
      );

    const beforeInvalid = client.frames.length;
    writeModelClass("{{ missing_var }}");
    await waitForModelUpdate(beforeInvalid, undefined);

    const fresh = new HarnessClient();
    try {
      await fresh.waitForTaskList();
      const stopped = fresh.tasks.get(tid);
      assert.ok(stopped);
      assert.equal(stopped.alive, false);
      assert.equal(stopped.usageModel, undefined);
      assert.equal(fresh.tasks.get(healthyTid)?.usageModel, initialModel);

      const beforeCorrection = client.frames.length;
      writeModelClass("medium");
      await waitForModelUpdate(beforeCorrection, updatedModel);
      assert.equal(client.tasks.get(tid)?.usageModel, updatedModel);
      assert.equal(client.tasks.get(healthyTid)?.usageModel, initialModel);
    } finally {
      fresh.close();
    }
  },
);

// Both drivers report the model they choose when the task omits the model.
harnessTest(
  "usage model stays unset until the driver reports its selected model",
  {
    only: ["claude", "codex"],
    because: "Requires a reported model when the launch omits the model",
    backendEnv: { OPENAI_API_KEY: "" },
    cydoConfig: (agentType) => {
      const projectConfig = join(workspace, ".cydo");
      mkdirSync(projectConfig, { recursive: true });
      writeFileSync(
        join(projectConfig, "task-types.yaml"),
        `task_types:
  conversation:
    model_class: "{% if agent == 'nobody' %}large{% endif %}"
`,
      );
      return usageConfig(agentType);
    },
  },
  async ({ client, agentType, backend }) => {
    if (agentType === "codex") {
      const codexHome = backend.env.CODEX_HOME!;
      writeCodexChatgptProfile(codexHome);
      const path = join(codexHome, "config.toml");
      writeFileSync(
        path,
        `model = "${codexUpdatedModel}"
${readFileSync(path, "utf8")}`,
      );
    }
    const tid = await client.createDraftTask(
      agentType,
      "Default model",
      "local",
      workspace,
    );
    const draft = await client.waitFor("draft task snapshot", () =>
      client.frames.find(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated") &&
          frame.task.tid === tid,
      ),
    );
    assert.ok("type" in draft && draft.type === "task_updated");
    assert.equal(draft.task.task_type, "conversation");
    assert.equal(draft.task.usage_model, undefined);

    client.sendMessage(tid, "hello");
    const init = await client.waitFor(`first ${agentType} init`, () =>
      client.frames.find(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "session/init",
      ),
    );
    assert.ok("event" in init && init.event.type === "session/init");
    const entries = client.frames
      .slice(0, client.frames.indexOf(init))
      .flatMap((frame) => {
        if (!("type" in frame)) return [];
        if (frame.type === "tasks_list" || frame.type === "tasks_resume")
          return frame.tasks;
        if (
          frame.type === "task_updated" ||
          frame.type === "task_catalog_updated"
        )
          return [frame.task];
        return [];
      })
      .filter((entry) => entry.tid === tid);
    assert.ok(
      entries.some((entry) => entry.alive),
      "Expected a pre-init live snapshot",
    );
    for (const entry of entries)
      assert.equal(entry.usage_model || undefined, undefined);

    const model = init.event.model;
    const expectedModel =
      agentType === "claude"
        ? /^claude-(?:\d+-)*([a-z]+)(?:-|$)/.exec(model)?.[1]
        : codexUpdatedModel;
    assert.ok(
      expectedModel,
      `Expected a concrete ${agentType} model, got ${model}`,
    );
    if (agentType === "codex") assert.equal(model, expectedModel);
    await waitForSuccessfulTurn(client, tid);
    assert.equal(client.tasks.get(tid)?.usageModel, expectedModel);
  },
);

const overloadProfile = "/tmp/cydo-claude-usage-overload-profile";

async function waitForSuccessfulTurn(
  client: HarnessClient,
  tid: number,
  since = 0,
) {
  const result = await client.waitFor("turn result", () =>
    client.frames
      .slice(since)
      .find(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result",
      ),
  );
  assert.ok("event" in result && result.event.type === "turn/result");
  assert.ok(!result.event.is_error, JSON.stringify(result.event));
  await client.waitForTurnIdle(tid);
}

// The pinned Claude CLI can use Sonnet for one turn after repeated Opus overloads.
harnessTest(
  "usage model follows Claude's overload fallback for the turn, then the next turn's model",
  {
    claudeProtocol: {
      expect: ["system/api_retry", "system/model_fallback"],
    },
    only: ["claude"],
    because: "Exercises Claude's configured turn-scoped overload fallback",
    cydoConfig: `${claudeConfig}    model_aliases: {large: opus, medium: opus, small: opus}
`,
    backendEnv: { CLAUDE_CONFIG_DIR: overloadProfile },
  },
  async ({ client, agentType }) => {
    mkdirSync(overloadProfile, { recursive: true });
    writeFileSync(
      join(overloadProfile, "settings.json"),
      JSON.stringify({
        hasCompletedOnboarding: true,
        theme: "dark",
        skipDangerousModePermissionPrompt: true,
        autoUpdates: false,
        fallbackModel: ["sonnet"],
      }),
    );

    // The first prompt carries CyDo's session-start preface. Send the exact
    // mock trigger on the following turn.
    const tid = await client.createTask(agentType, "hello", "blank");
    await waitForSuccessfulTurn(client, tid);

    const running = client.tasks.get(tid)?.liveModel;
    assert.equal(running?.status, "synced");
    const overloadTurn = client.frames.length;
    client.sendMessage(tid, "usage-model-overload-probe");
    await waitForSuccessfulTurn(client, tid, overloadTurn);
    await expect(
      (await taskView(client, tid))
        .locator(".assistant-message")
        .getByText("fallback-answer", { exact: true }),
    ).toBeVisible();
    assert.ok(
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.subject === "Model switched",
      ),
    );
    for (const frame of client.frames.slice(overloadTurn)) {
      if (
        "type" in frame &&
        (frame.type === "task_updated" ||
          frame.type === "task_catalog_updated") &&
        frame.task.tid === tid
      )
        assert.deepEqual(frame.task.live_model, running);
    }
    assert.equal(client.tasks.get(tid)?.usageModel, "sonnet");

    assert.equal(client.tasks.get(tid)?.model, "claude-opus-5-5");
    assert.ok(
      client.frames
        .slice(overloadTurn)
        .some(
          (frame) =>
            "type" in frame &&
            (frame.type === "task_updated" ||
              frame.type === "task_catalog_updated") &&
            frame.task.tid === tid &&
            frame.task.usage_model === "sonnet",
        ),
      "Expected a Sonnet usage update for the fallback turn",
    );

    const nextTurn = client.frames.length;
    client.sendMessage(tid, "hello");
    await waitForSuccessfulTurn(client, tid, nextTurn);
    assert.ok(
      client.frames
        .slice(nextTurn)
        .some(
          (frame) =>
            "event" in frame &&
            frame.tid === tid &&
            frame.event.type === "session/init" &&
            frame.event.model === "claude-opus-5-5",
        ),
    );
    assert.equal(client.tasks.get(tid)?.usageModel, "opus");
    assert.deepEqual(client.tasks.get(tid)?.liveModel, running);
  },
);

// Claude switches the whole Fable session to Opus after the mock refusal.
harnessTest(
  "usage model follows Claude's session-scoped refusal fallback",
  {
    only: ["claude"],
    because:
      "Exercises Claude's Fable refusal and session-scoped Opus fallback",
    cydoConfig: `${claudeConfig}    model_aliases: {large: fable, medium: fable, small: haiku}
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "refuse-fallback-test");
    await waitForSuccessfulTurn(client, tid);
    const init = client.frames.find(
      (frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "session/init",
    );
    assert.ok(init && "event" in init && init.event.type === "session/init");
    assert.equal(init.event.model, "claude-fable-5-2");
    const notice = client.frames
      .flatMap((frame) => {
        if (!("event" in frame) || frame.tid !== tid) return [];
        if (frame.event.type === "turn/retracted") return [frame.event.notice];
        if (frame.event.type === "cydo/task_diagnostic") return [frame.event];
        return [];
      })
      .find((event) => event?.subject === "Model refused; switched");
    assert.ok(notice?.body);
    const settled = await client.reloadHistory(tid);
    assert.equal(settled.liveModel?.status, "refused");
    assert.equal(settled.usageModel, "opus");
    assert.equal(settled.liveModel.model, "claude-opus-4-8");
    assert.equal(settled.liveModel.reason, notice.body);

    const offset = readMockCapture("anthropic").length;
    const followUp = "Continue on the fallback model";
    const nextTurn = client.frames.length;
    client.sendMessage(tid, followUp);
    await waitForSuccessfulTurn(client, tid, nextTurn);
    const requests = readMockCapture<{
      stream: boolean;
      model: string;
      lastUserTextBlocks: string[];
    }>("anthropic")
      .slice(offset)
      .filter(
        (request) =>
          request.stream && request.lastUserTextBlocks.includes(followUp),
      );
    assert.ok(
      requests.length > 0,
      "Expected a provider request for the follow-up",
    );
    for (const request of requests)
      assert.equal(request.model, settled.liveModel.model);
    assert.deepEqual(client.tasks.get(tid)?.liveModel, settled.liveModel);
    assert.equal(client.tasks.get(tid)?.usageModel, "opus");
    for (const frame of client.frames) {
      if (
        "type" in frame &&
        (frame.type === "task_updated" ||
          frame.type === "task_catalog_updated") &&
        frame.task.tid === tid
      )
        assert.ok(
          !["waiting", "applying"].includes(
            frame.task.live_model?.status ?? "",
          ),
        );
    }

    assert.ok(
      !client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.subject === "Failed to load session history",
      ),
    );

    const write = await client.setTaskOverrides(tid, { model_class: "small" });
    assert.equal(write.error, undefined);
    const switched = await client.waitFor(
      "new saved model applies after fallback",
      () => {
        const live = client.tasks.get(tid)?.liveModel;
        return live?.status === "synced" && live.model === "claude-haiku-5-5"
          ? live
          : undefined;
      },
    );
    assert.deepEqual((await client.reloadHistory(tid)).liveModel, switched);
  },
);

// Two agents sharing one profile keep separate usage.
harnessTest(
  "agents sharing a profile keep separate usage",
  {
    only: ["claude", "codex"],
    because: "Requires plan usage from Claude or Codex",
    backendEnv: { ...backendEnv, OPENAI_API_KEY: "" },
    cydoConfig: (agentType) => `default_agent: x
workspaces:
  local: {root: /tmp/cydo-test-workspace}
agents:
  y: {driver: ${agentType}}
  x:
    driver: ${agentType}
    usage_polling_period: never
${agentType === "claude" ? "    sandbox: {env: {CLAUDE_CODE_OAUTH_TOKEN: shared-usage-x}}" : ""}
`,
  },
  async ({ client, agentType, backend }) => {
    // Both agents inherit the same profile from the harness config.
    if (agentType === "claude") {
      await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 17, 18_000);
    } else {
      writeCodexChatgptProfile(backend.env.CODEX_HOME!);
      await setCodexUsage({
        plan_type: "plus",
        rate_limit: codexUsageLimits(codexUsageWindow(17, 300)),
        credits: null,
        additional_rate_limits: null,
      });
    }

    const usage = (agent: string, utilization: number) =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.agent === agent &&
          frame.rows.some((row) => row.measure.utilization === utilization),
      );

    const y = await client.createTask("y", "hello");
    await waitForSuccessfulTurn(client, y);
    await client.waitFor("y's 17% usage", () => usage("y", 17));

    const x = await client.createTask(
      "x",
      agentType === "claude"
        ? "usage headers fixture both"
        : "usage headers fixture 5h",
    );
    await waitForSuccessfulTurn(client, x);
    if (agentType === "claude") {
      const first = await client.waitFor(
        "x's first row-bearing usage update",
        () =>
          client.frames.find(
            (frame) =>
              "type" in frame &&
              frame.type === "agent_usage" &&
              frame.agent === "x" &&
              frame.rows.length > 0,
          ),
      );
      assert.ok("type" in first && first.type === "agent_usage");
      assert.equal(
        first.rows.find((row) => row.id === "five_hour")?.measure.utilization,
        42,
      );
      assert.equal(
        first.rows.find((row) => row.id === "seven_day")?.measure.utilization,
        71,
      );
      assert.equal(usage("y", 71), false, "x's weekly usage must not reach y");
    } else {
      await client.waitFor("x's 42% usage", () => usage("x", 42));
    }

    assert.equal(client.tasks.get(x)?.usageAgent, "x");
    assert.equal(client.tasks.get(y)?.usageAgent, "y");
    assert.equal(usage("y", 42), false, "x's report must not reach y");
    const rows = (await taskView(client, y)).locator(
      ".sidebar-account .account-usage-row",
    );
    await expect(rows).toHaveCount(1);
    await expect(rows.locator(".account-usage-value")).toHaveText("17%");
  },
);
