import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";

const backendEnv = {
  ANTHROPIC_API_KEY: "",
  CLAUDE_CODE_OAUTH_TOKEN: "",
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
  HTTPS_PROXY: "http://127.0.0.1:9000",
  NODE_TLS_REJECT_UNAUTHORIZED: "0",
};

async function configureUsage(
  configDir: string,
  utilization: number,
  fiveHourResetAfterSeconds: number,
) {
  configureOAuth(configDir);
  await setUsage({ five_hour: { utilization } }, fiveHourResetAfterSeconds);
}

function configureOAuth(configDir: string) {
  writeFileSync(
    join(configDir, ".credentials.json"),
    JSON.stringify({
      claudeAiOauth: {
        accessToken: "fake",
        refreshToken: "fake",
        expiresAt: Date.now() + 86_400_000,
        scopes: ["user:profile", "user:inference"],
        subscriptionType: "max",
        rateLimitTier: "default_claude_max_20x",
      },
    }),
  );
}

async function setUsage(body: object, fiveHourResetAfterSeconds?: number) {
  const response = await fetch("http://127.0.0.1:9000/api/claude-usage", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      status: 200,
      body,
      fiveHourResetAfterSeconds,
    }),
  });
  assert.equal(response.status, 204);
}

// Only Claude reports plan usage.
harnessTest(
  "usage becomes unknown at rollover while idle",
  {
    only: ["claude"],
    because: "Only Claude reports plan usage",
    cydoConfig: `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {claude: {usage_polling_period: {timespan: {hours: 1}}}}
`,
    backendEnv,
  },
  async ({ client, agentType, backend }) => {
    await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 94, 10);

    const tid = await client.createTask(agentType, "hello");
    const initialIndex = await client.waitFor("94% five-hour usage", () => {
      const index = client.frames.findIndex(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.rows.some(
            (window) =>
              window.id === "five_hour" &&
              window.measure.utilization === 94 &&
              window.resets_at !== undefined,
          ),
      );
      return index === -1 ? undefined : index;
    });
    const initial = client.frames[initialIndex];
    assert.ok(initial && "type" in initial && initial.type === "agent_usage");

    const resetsAt = initial.rows.find(
      (window) => window.id === "five_hour",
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
            frame.profile === initial.profile &&
            frame.updated_at === initial.updated_at &&
            frame.rows.some(
              (window) =>
                window.id === "five_hour" &&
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

// Only Claude supports polling plan usage through its live session.
harnessTest(
  "default usage polling reports account usage during the first turn",
  {
    only: ["claude"],
    because: "Only Claude supports polling plan usage",
    cydoConfig: `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents: {claude: {driver: claude}}
`,
    backendEnv,
  },
  async ({ client, agentType, backend }) => {
    await configureUsage(backend.env.CLAUDE_CONFIG_DIR!, 37, 18_000);

    // Keep the first turn open so a turn-end poll cannot satisfy the test.
    const tid = await client.createTask(agentType, "run command sleep 5");
    const first = await client.waitFor(
      "startup poll or first turn result",
      () =>
        client.frames.find(
          (frame) =>
            ("type" in frame &&
              frame.type === "agent_usage" &&
              frame.rows.some(
                (window) =>
                  window.id === "five_hour" &&
                  window.models === undefined &&
                  window.measure.utilization === 37,
              )) ||
            ("event" in frame &&
              frame.tid === tid &&
              frame.event.type === "turn/result"),
        ),
    );
    assert.ok(
      "type" in first && first.type === "agent_usage",
      "Expected polled usage before the first turn result",
    );
  },
);

// Only Claude reports model-scoped plan usage.
harnessTest(
  "model-specific limits follow the task's model",
  {
    only: ["claude"],
    because: "Only Claude reports model-scoped plan usage",
    cydoConfig: `workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  claude:
    model_aliases: {large: sonnet, medium: fable, small: haiku}
`,
    backendEnv,
  },
  async ({ client, agentType, backend }) => {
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
    const tid = await client.createTask(agentType, "hello");
    const task = await client.waitFor("Sonnet usage model", () => {
      const current = client.tasks.get(tid);
      return current?.usageModel === "sonnet" ? current : undefined;
    });
    assert.ok(task.usageProfile);
    await client.waitFor("shared and Fable limits", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.profile === task.usageProfile &&
          frame.rows.some((row) => row.id === "seven_day") &&
          frame.rows.some(
            (row) =>
              row.label === "Fable weekly" &&
              row.models?.length === 1 &&
              row.models[0] === "fable",
          ),
      ),
    );
    const view = taskView(client, tid);
    await expect(view.locator(".account-usage-label")).toHaveText("Week");
    const tooltip = await view
      .locator(".account-usage-row")
      .getAttribute("title");
    assert.match(
      tooltip ?? "",
      /^Week: 25\.0%, resets: [^\n]+\nOther limits: Fable weekly 40%$/,
    );

    await client.waitFor("first turn result", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "turn/result",
      ),
    );
    const change = await client.setTaskOverrides(tid, { model_class: "medium" });
    assert.equal(change.error, undefined);
    await client.waitFor(
      "Fable task update",
      () => client.tasks.get(tid)?.usageModel === "fable",
    );
    await expect(
      taskView(client, tid).getByText("Fable weekly", { exact: true }),
    ).toBeVisible();
  },
);

// Only Claude reports usage for the model selected by its live session.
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
const claudeConfig = `default_agent: claude
workspaces:
  local:
    root: ${workspace}
agents:
  claude:
    driver: claude
    usage_polling_period: never
`;

// Claude reports a concrete usage model when launched with the default alias.
harnessTest(
  "live usage survives removal of the configured agent",
  {
    only: ["claude"],
    because: "Checks the Claude model and usage profile of a live session",
    cydoConfig: `${claudeConfig}  work-claude:
    driver: claude
    model_aliases: {large: default, medium: default, small: default}
    usage_polling_period: never
`,
  },
  async ({ client }) => {
    const tid = await client.createTask("work-claude", "hello");
    await client.waitForTurnIdle(
      tid,
      undefined,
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
    const { sessionInfo, usageModel, usageProfile } = running;
    assert.ok(usageProfile);
    const model = sessionInfo?.model;
    const family = model?.match(/^claude-(?:\d+-)*([a-z]+)(?:-|$)/)?.[1];
    assert.ok(family, `Expected a concrete Claude model, got ${model}`);
    assert.equal(usageModel, family);

    writeTestConfig(configPath, claudeConfig);
    await client.waitFor("reloaded catalog without work-claude", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          !frame.agents.some(({ name }) => name === "work-claude"),
      ),
    );

    const fresh = new HarnessClient();
    try {
      await fresh.waitForTaskList();
      const snapshot = fresh.frames
        .filter((frame) => "type" in frame && frame.type === "tasks_list")
        .flatMap((frame) => frame.tasks)
        .find((task) => task.tid === tid);
      assert.equal(snapshot?.agent_name, "work-claude");
      assert.equal(snapshot.alive, true);
      assert.equal(snapshot.usage_model, usageModel);
      assert.equal(snapshot.usage_profile, usageProfile);
      assert.equal(fresh.connected, true);

      const existing = client.tasks.get(tid);
      assert.equal(existing?.alive, true);
      assert.equal(existing.usageModel, usageModel);
      assert.equal(existing.usageProfile, usageProfile);
      assert.equal(client.connected, true);
    } finally {
      fresh.close();
    }
  },
);

// Claude supports model aliases and exposes the draft's model for plan usage.
harnessTest(
  "alias reload updates draft usage on the existing connection",
  {
    only: ["claude"],
    because: "Checks how Claude model aliases resolve for a draft's plan usage",
    cydoConfig: `${claudeConfig}    model_aliases: {large: sonnet, medium: sonnet, small: sonnet}
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createDraftTask(
      agentType,
      "Alias reload",
      "local",
      workspace,
    );
    const before = await client.waitFor("draft snapshot with Sonnet", () =>
      client.frames.find(
        (frame) =>
          "type" in frame &&
          frame.type === "task_updated" &&
          frame.task.tid === tid &&
          frame.task.usage_model === "sonnet",
      ),
    );
    assert.ok("type" in before && before.type === "task_updated");
    assert.equal(before.task.alive, false);
    assert.equal(before.task.browse_only, false);
    const since = client.frames.length;
    writeTestConfig(
      configPath,
      `${claudeConfig}    display_name: Reloaded aliases
    model_aliases: {large: fable, medium: fable, small: fable}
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
      "draft update with Fable",
      () =>
        client.frames
          .slice(since)
          .find(
            (frame) =>
              "type" in frame &&
              frame.type === "task_updated" &&
              frame.task.tid === tid &&
              frame.task.usage_model === "fable",
          ),
      10_000,
    );
    assert.ok("type" in after && after.type === "task_updated");
    assert.equal(after.task.alive, false);
    assert.equal(after.task.browse_only, before.task.browse_only);
    assert.equal(after.task.resumable, before.task.resumable);
    assert.equal(client.tasks.get(tid)?.usageModel, "fable");
  },
);

// Claude exposes the task model family in its plan usage snapshots.
harnessTest(
  "task type reload recovers usage for a stopped task with an invalid model template",
  {
    only: ["claude"],
    because: "Checks the Claude model family exposed in task snapshots",
    cydoConfig: `${claudeConfig}    model_aliases: {large: sonnet, medium: fable, small: haiku}
`,
  },
  async ({ client, agentType }) => {
    const tid = await client.createTask(agentType, "hello", undefined, "blank");
    await client.waitForTurnIdle(tid, undefined, (task) => task.alive);
    client.killTask(tid);
    await client.waitFor("stopped task with Sonnet usage", () => {
      const task = client.tasks.get(tid);
      return task?.alive === false && task.usageModel === "sonnet";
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
              frame.type === "task_updated" &&
              frame.task.tid === tid &&
              frame.task.alive === false &&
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
      assert.equal(fresh.tasks.get(healthyTid)?.usageModel, "sonnet");

      const beforeCorrection = client.frames.length;
      writeModelClass("medium");
      await waitForModelUpdate(beforeCorrection, "fable");
      assert.equal(client.tasks.get(tid)?.usageModel, "fable");
      assert.equal(client.tasks.get(healthyTid)?.usageModel, "sonnet");
    } finally {
      fresh.close();
    }
  },
);

// Claude reports the concrete model it chooses when launched without a model flag.
harnessTest(
  "usage model stays unset until Claude reports the model it launched without",
  {
    only: ["claude"],
    because: "Checks Claude's model selection when no model flag was passed",
    cydoConfig: () => {
      const projectConfig = join(workspace, ".cydo");
      mkdirSync(projectConfig, { recursive: true });
      writeFileSync(
        join(projectConfig, "task-types.yaml"),
        `task_types:
  conversation:
    model_class: "{% if agent == 'nobody' %}large{% endif %}"
`,
      );
      return claudeConfig;
    },
  },
  async ({ client, agentType }) => {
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
          frame.type === "task_updated" &&
          frame.task.tid === tid,
      ),
    );
    assert.ok("type" in draft && draft.type === "task_updated");
    assert.equal(draft.task.task_type, "conversation");
    assert.equal(draft.task.usage_model, undefined);

    client.sendMessage(tid, "hello");
    const init = await client.waitFor("first Claude init", () =>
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
        if (frame.type === "tasks_list") return frame.tasks;
        if (frame.type === "task_updated") return [frame.task];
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
    const family = /^claude-(?:\d+-)*([a-z]+)(?:-|$)/.exec(model)?.[1];
    assert.ok(
      family,
      `Expected a concrete Claude model from session/init, got ${model}`,
    );
    await waitForSuccessfulTurn(client, tid);
    assert.equal(client.tasks.get(tid)?.usageModel, family);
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
    const tid = await client.createTask(agentType, "hello", undefined, "blank");
    await waitForSuccessfulTurn(client, tid);

    const overloadTurn = client.frames.length;
    client.sendMessage(tid, "usage-model-overload-probe");
    await waitForSuccessfulTurn(client, tid, overloadTurn);
    await expect(
      taskView(client, tid)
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
    assert.equal(client.tasks.get(tid)?.usageModel, "sonnet");

    const metadataIndex = client.frames.findIndex(
      (frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "session/metadata" &&
        frame.event.model === "claude-sonnet-5-5",
    );
    assert.notEqual(metadataIndex, -1, "Expected Sonnet metadata");
    assert.ok(
      client.frames
        .slice(metadataIndex + 1)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "task_updated" &&
            frame.task.tid === tid &&
            frame.task.usage_model === "sonnet",
        ),
      "Expected a Sonnet task update after fallback metadata",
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
  },
);

// Claude switches the whole Fable session to Opus after the mock refusal.
harnessTest(
  "usage model follows Claude's session-scoped refusal fallback",
  {
    only: ["claude"],
    because:
      "Exercises Claude's Fable refusal and session-scoped Opus fallback",
    cydoConfig: `${claudeConfig}    model_aliases: {large: fable, medium: fable, small: fable}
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
    assert.equal(client.tasks.get(tid)?.usageModel, "opus");
  },
);
