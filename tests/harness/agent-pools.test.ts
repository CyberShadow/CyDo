import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "../../web/src/headless/locator";
import { taskView } from "../../web/src/headless/render";
import { HarnessClient } from "../../web/src/headless/client";
import { extractResultText } from "../../web/src/toolResultFields";
import { parseTestAgent, type AgentType } from "../lib/agent";
import type { TestBackend } from "../lib/backend";
import { writeTestConfig } from "../lib/config";
import { harnessTest } from "../lib/harness";
import { endTask } from "../lib/session-lifecycle";
import {
  codexUsageLimits,
  codexUsageWindow,
  configureOAuth,
  setCodexUsage,
  setUsage as setClaudeUsage,
  writeCodexChatgptProfile,
} from "../lib/plan-usage";

const workspace = "/tmp/cydo-test-workspace";
const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
const profileVars = {
  claude: "CLAUDE_CONFIG_DIR",
  codex: "CODEX_HOME",
  copilot: "COPILOT_HOME",
  pi: "PI_CODING_AGENT_DIR",
  agy: "ANTIGRAVITY_APP_DATA_DIR",
  opencode: "XDG_DATA_HOME",
};
const scoreFormula = `
        {%- set ns = namespace(headroom=100, blocked=now) -%}
        {%- for r in rows -%}
          {%- set h = 0 if r.status == 'rejected' else r.headroom | default(100) -%}
          {%- set ns.headroom = min(ns.headroom, h) -%}
          {%- if h <= 0 -%}{%- set ns.blocked = max(ns.blocked, r.resets_at | default(now + 604800)) -%}{%- endif -%}
        {%- endfor -%}
        {{ ns.headroom if ns.headroom > 0 else now - ns.blocked }}`;

// Manifest discovery has no selected agent. Each actual cell configures its own driver.
const driver = parseTestAgent(process.env.CYDO_TEST_AGENT ?? "claude");
const profile = (member: string) => `/tmp/pool-profile-${member}`;
function poolConfig(reloaded = false, score = false) {
  const polling =
    score && driver === "codex" ? "    usage_polling_period: {turns: 1}\n" : "";
  return `default_agent: ${driver}
workspaces:
  local: {root: ${workspace}}
agents:
  ${driver}: {driver: ${driver}}
  a:
    display_name: First member
    driver: ${driver}
    sandbox:
      env: {${profileVars[driver]}: ${profile("a")}, POOL_TEST_MEMBER: pool-profile-a}
${polling}  b:
    driver: ${driver}
    sandbox:
      env: {${profileVars[driver]}: ${profile("b")}, POOL_TEST_MEMBER: pool-profile-b}
${polling}  rr:
    display_name: ${reloaded ? "Reloaded rotation" : "Rotation"}
    pool:
      strategy: round_robin
      members: ${reloaded ? "[a]" : "[a, b]"}
  lru:
    pool: {strategy: least_recently_used, members: [a, b]}
${
  score
    ? `  scored:
    pool:
      strategy: score
      members: [a, b]
      score_formula: |-${scoreFormula}
`
    : ""
}`;
}

function setupProfiles(agentType: AgentType, backend: TestBackend) {
  for (const member of ["a", "b"]) {
    const target = profile(member);
    mkdirSync(target, { recursive: true });
    const source = backend.env[profileVars[agentType]]!;
    if (agentType === "claude")
      copyFileSync(
        join(source, "settings.json"),
        join(target, "settings.json"),
      );
    if (agentType === "codex")
      copyFileSync(join(source, "config.toml"), join(target, "config.toml"));
    if (agentType === "agy")
      copyFileSync(
        join(source, "antigravity-oauth-token"),
        join(target, "antigravity-oauth-token"),
      );
    if (agentType === "pi")
      for (const file of ["models.json", "auth.json", "settings.json"])
        copyFileSync(join(source, file), join(target, file));
  }
}

function setupTypes() {
  const dir = join(workspace, ".cydo");
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "task-types.yaml"),
    `task_types:
  conversation:
    creatable_tasks:
      pooled-rr: {prompt_template: prompts/blank.md}
      pooled-lru: {prompt_template: prompts/blank.md}
  pooled-rr:
    read_only: true
    agent: rr
    output_type: []
    continuations:
      next:
        task_type: pooled-next
        keep_context: true
        prompt_template: prompts/enter_plan_mode.md
  pooled-next:
    read_only: true
    agent: rr
    allowed_agents: [rr]
    output_type: []
  pooled-lru:
    read_only: true
    agent: lru
    output_type: []
`,
  );
}

async function draft(
  client: HarnessClient,
  agentName?: string,
  entryPoint = "agentic",
) {
  const correlation_id = crypto.randomUUID();
  client["send"]({
    type: "create_task",
    workspace: "local",
    project_path: workspace,
    entry_point: entryPoint,
    agent_name: agentName,
    correlation_id,
  });
  const created = await client.waitFor("draft created", () =>
    client.frames.find(
      (frame) =>
        "type" in frame &&
        frame.type === "task_created" &&
        frame.correlation_id === correlation_id,
    ),
  );
  assert.ok("type" in created && created.type === "task_created");
  return created.tid;
}

async function successfulTurn(
  client: HarnessClient,
  tid: number,
  since: number,
) {
  const result = await client.waitFor(`task ${tid} turn result`, () =>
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
  assert.equal(result.event.is_error, false, JSON.stringify(result.event));
  await client.waitForTurnIdle(tid);
}

async function sendTurn(client: HarnessClient, tid: number, prompt = "hello") {
  const since = client.frames.length;
  client.sendMessage(tid, prompt);
  await successfulTurn(client, tid, since);
}

async function runPooled(
  client: HarnessClient,
  pool: string,
  member: string,
  prompt = "hello",
) {
  const since = client.frames.length;
  const tid = await client.createTask(pool, prompt);
  await successfulTurn(client, tid, since);
  assert.equal((await client.waitForTaskDetails(tid)).agentName, member);
  return tid;
}

async function restart(client: HarnessClient, backend: TestBackend) {
  client.disconnect();
  await backend.restart();
  await client.reconnect();
}

harnessTest(
  "a pool draft binds at its first message after restart",
  { cydoConfig: poolConfig() },
  async ({ client, agentType, backend }) => {
    setupProfiles(agentType, backend);
    const tid = await draft(client, "rr");
    const snapshot = await client.waitFor("unallocated pool snapshot", () =>
      client.frames.find(
        (frame) =>
          "type" in frame &&
          (frame.type === "task_updated" ||
            frame.type === "task_catalog_updated") &&
          frame.task.tid === tid,
      ),
    );
    assert.ok(
      "type" in snapshot &&
        (snapshot.type === "task_updated" ||
          snapshot.type === "task_catalog_updated"),
    );
    assert.equal(snapshot.task.agent_name, "rr");
    assert.equal(snapshot.task.agent_bound ?? false, false);
    assert.equal(snapshot.task.driver, undefined);
    const types = await client.requestTaskTypes("local", workspace);
    assert.ok("type" in types && types.type === "project_task_types_list");
    const entry = types.entry_points.find(({ name }) => name === "agentic");
    assert.ok(entry?.settings_defaults);
    assert.equal(Object.hasOwn(entry.settings_defaults, "rr"), false);
    assert.equal(snapshot.task.usage_agent, undefined);
    await restart(client, backend);
    await client.reloadHistory(tid);
    const unbound = await client.waitForTaskDetails(tid);
    assert.equal(unbound.agentName, "rr");
    assert.equal(unbound.agentBound, false);
    const view = await taskView(client, tid, { openInfo: true });
    const infoAgent = view
      .locator(".task-panel-info .task-panel-row")
      .filter({ has: view.getByText("Agent", { exact: true }) })
      .locator("dd");
    await expect(infoAgent).toHaveText(
      "Rotation (pool, assigned at first message)",
    );

    const since = client.frames.length;
    await sendTurn(client, tid);
    assert.equal(client.tasks.get(tid)?.agentName, "a");
    assert.equal(client.tasks.get(tid)?.agentBound, true);
    const updates = client.frames
      .slice(since)
      .flatMap((frame) =>
        "type" in frame &&
        (frame.type === "task_updated" ||
          frame.type === "task_catalog_updated") &&
        frame.task.tid === tid
          ? [frame.task]
          : [],
      );
    const firstLeaf = updates.findIndex((task) => task.agent_name === "a");
    const firstAlive = updates.findIndex((task) => task.alive);
    assert.ok(
      firstLeaf >= 0 && firstAlive > firstLeaf,
      "the concrete agent is published before the task first becomes alive",
    );
    assert.equal(updates[firstLeaf]!.driver, agentType);
    await expect(infoAgent).toHaveText("a (First member)");
    await expect(view.getByText("pool, assigned at first message")).toHaveCount(
      0,
    );
  },
);

// needs a second driver; Codex is a base input of every cell
harnessTest(
  "a mixed pool frames the first message for its selected driver",
  {
    only: ["claude"],
    because: "Needs a second driver; Codex is a base input of every cell",
    cydoConfig: `default_agent: mixed
workspaces:
  local: {root: ${workspace}}
agents:
  claude-leaf: {driver: claude}
  codex-leaf: {driver: codex}
  mixed:
    pool: {strategy: round_robin, members: [claude-leaf, codex-leaf]}
`,
  },
  async ({ client }) => {
    const dir = join(workspace, ".cydo");
    const defs = join(dir, "defs");
    mkdirSync(defs, { recursive: true });
    writeFileSync(join(defs, "mixed-role.md"), "ROLE_MARKER_7");
    writeFileSync(
      join(dir, "task-types.yaml"),
      `user_entry_points:
  mixed-role:
    description: Mixed pool role test
    prompt_template: prompts/blank.md
task_types:
  mixed-role:
    agent: mixed
    system_prompt_template: mixed-role.md
    output_type: []
`,
    );

    const first = await draft(client, "mixed", "mixed-role");
    const snapshot = await client.waitFor("mixed pool draft snapshot", () =>
      client.frames.find(
        (frame) =>
          "type" in frame &&
          frame.type === "task_updated" &&
          frame.task.tid === first,
      ),
    );
    assert.ok("type" in snapshot && snapshot.type === "task_updated");
    assert.equal(snapshot.task.agent_name, "mixed");
    assert.equal(snapshot.task.driver, undefined);

    for (const [expectedDriver, hasRole] of [
      ["claude", false],
      ["codex", true],
    ] as const) {
      const tid = hasRole ? await draft(client, "mixed", "mixed-role") : first;
      const prompt = "Mixed pool first request";
      await sendTurn(client, tid, prompt);
      assert.equal(client.tasks.get(tid)?.agentName, `${expectedDriver}-leaf`);
      assert.equal(client.tasks.get(tid)?.driver, expectedDriver);

      const history = await client.reloadHistory(tid);
      const firstUser = history.messages.find(
        (message) => message.type === "user",
      );
      assert.ok(firstUser);
      const text = firstUser.content
        ?.filter((block) => block.type === "text")
        .map((block) => block.text)
        .join("");
      assert.ok(text?.includes(prompt), text);
      assert.equal(text.includes("ROLE_MARKER_7"), hasRole, text);
    }
  },
);

for (const strategy of ["rr", "lru"] as const) {
  harnessTest(
    `a ${strategy} pool spreads a child batch across member profiles`,
    { cydoConfig: poolConfig() },
    async ({ client, agentType, backend }) => {
      setupProfiles(agentType, backend);
      setupTypes();
      const since = client.frames.length;
      const prompt =
        agentType === "claude"
          ? "hello"
          : "run command printenv POOL_TEST_MEMBER";
      const parent = await client.createTask(
        agentType,
        `call 2 tasks pooled-${strategy} ${prompt}`,
      );
      const children = await client.waitFor("both children", () => {
        const tids = client.childTids(parent, "subtask");
        return tids.length === 2 ? tids.sort((a, b) => a - b) : undefined;
      });
      await Promise.all(
        children.map((tid) => successfulTurn(client, tid, since)),
      );
      const details = await Promise.all(
        children.map((tid) => client.waitForTaskDetails(tid)),
      );
      const names = details.map((task) => task.agentName);
      assert.deepEqual(strategy === "rr" ? names : [...names].sort(), [
        "a",
        "b",
      ]);
      for (const [index, tid] of children.entries()) {
        const name = names[index]!;
        if (agentType === "claude") {
          assert.equal(client.tasks.get(tid)?.usageAgent, name);
        } else {
          await client.waitFor(
            `child ${tid} command sees ${name}'s environment`,
            () =>
              [...client.tasks.get(tid)!.blocks.values()].some(
                (block) =>
                  block.type === "tool_use" &&
                  block.result &&
                  extractResultText(block.result.content)?.includes(
                    `pool-profile-${name}`,
                  ),
              ),
          );
        }
      }
    },
  );
}

harnessTest(
  "keep-context mode switches preserve the pooled member and rotation",
  { cydoConfig: poolConfig() },
  async ({ client, agentType, backend }) => {
    setupProfiles(agentType, backend);
    setupTypes();
    const parent = await client.createTask(
      agentType,
      "call task pooled-rr call switchmode next",
    );
    const child = await client.waitFor(
      "pooled child",
      () => client.childTids(parent, "subtask")[0],
    );
    await client.waitFor(
      "child switches modes",
      () => client.tasks.get(child)?.taskType === "pooled-next",
    );
    assert.equal((await client.waitForTaskDetails(child)).agentName, "a");
    await runPooled(client, "rr", "b");
  },
);

harnessTest(
  "allocated tasks resume on their original members while rotation restarts",
  { cydoConfig: poolConfig() },
  async ({ client, agentType, backend }) => {
    setupProfiles(agentType, backend);
    const a = await runPooled(client, "rr", "a");
    const b = await runPooled(client, "rr", "b");
    // Leave the live cursor on B so the next selection distinguishes a restart.
    await runPooled(client, "rr", "a");
    await restart(client, backend);
    for (const [tid, name] of [
      [a, "a"],
      [b, "b"],
    ] as const) {
      await client.reloadHistory(tid);
      await sendTurn(client, tid);
      assert.equal((await client.waitForTaskDetails(tid)).agentName, name);
    }
    await runPooled(client, "rr", "a");
  },
);

harnessTest(
  "membership reload affects drafts and new tasks while pinned tasks retain their member",
  { cydoConfig: poolConfig() },
  async ({ client, agentType, backend }) => {
    setupProfiles(agentType, backend);
    await runPooled(client, "rr", "a");
    const b = await runPooled(client, "rr", "b");
    const pending = await draft(client, "rr");
    writeTestConfig(configPath, poolConfig(true));
    await client.waitFor("reloaded pool catalog", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          frame.agents.some(
            (agent) =>
              agent.name === "rr" && agent.display_name === "Reloaded rotation",
          ),
      ),
    );
    await endTask(client, b);
    assert.equal(client.tasks.get(b)?.alive, false);
    await sendTurn(client, b);
    assert.equal((await client.waitForTaskDetails(b)).agentName, "b");
    await runPooled(client, "rr", "a");
    await sendTurn(client, pending);
    assert.equal((await client.waitForTaskDetails(pending)).agentName, "a");
  },
);

harnessTest(
  "a draft can recover after its configured pool or agent is removed",
  {
    cydoConfig:
      poolConfig().replace(`default_agent: ${driver}`, "default_agent: rr") +
      `  removable: {driver: ${driver}}\n`,
  },
  async ({ client }) => {
    const poolDraft = await draft(client);
    const agentDraft = await draft(client, "removable");
    writeTestConfig(
      configPath,
      poolConfig().replace(/  rr:\n[\s\S]*?(?=  lru:\n)/, ""),
    );
    await client.waitFor("reloaded config without the draft agents", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          !frame.agents.some(
            ({ name }) => name === "rr" || name === "removable",
          ),
      ),
    );
    for (const [tid, name] of [
      [poolDraft, "rr"],
      [agentDraft, "removable"],
    ] as const) {
      const current = client.tasks.get(tid)!;
      const cursor = client.frames.length;
      client.seal(tid, current.draftRev, "This draft needs a configured agent");
      await client.waitFor("draft seal refused for a removed agent", () =>
        client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_write_result" &&
              frame.tid === tid &&
              frame.error?.includes(`Unknown configured agent: ${name}`),
          ),
      );
      assert.equal(client.tasks.get(tid)?.status, "pending");
      assert.equal(client.tasks.get(tid)?.draftRev, current.draftRev);
      const correlation_id = crypto.randomUUID();
      client["send"]({
        type: "set_agent_name",
        tid,
        agent_name: driver,
        correlation_id,
      });
      await client.waitFor("the failed draft changes agent", () => {
        const task = client.tasks.get(tid);
        return task?.detailsLoaded && task.agentName === driver;
      });
      await sendTurn(client, tid, "The draft still works");
    }
  },
);

// Codex supplies the driver-served history watermark that must survive a cross-driver reload.
harnessTest(
  "a stopped Codex task with history refuses a Claude pool using its former agent name",
  {
    only: ["codex"],
    because: "Codex uses driver-served native history",
    cydoConfig: poolConfig() + "  replaced: {driver: codex}\n",
  },
  async ({ client }) => {
    const tid = await draft(client, "replaced");
    await sendTurn(client, tid, "Remember the original task");
    await endTask(client, tid);
    const history = await client.reloadHistory(tid);
    assert.ok(
      [...history.blocks.values()].some((block) =>
        block.text?.includes("Remember the original task"),
      ),
    );

    const liveTid = await draft(client, "replaced");
    await sendTurn(client, liveTid, "Leave this process running");

    writeTestConfig(
      configPath,
      poolConfig() +
        `  replacement-member: {driver: claude}
  replaced:
    display_name: Replacement pool
    pool: {strategy: round_robin, members: [replacement-member]}
`,
    );
    await client.waitFor("reload replaces the agent with the pool", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agents_list" &&
          frame.agents.some(
            ({ name, display_name }) =>
              name === "replaced" && display_name === "Replacement pool",
          ),
      ),
    );
    for (const taskTid of [tid, liveTid]) {
      const view = await taskView(client, taskTid, { openInfo: true });
      const chip = view.locator(".task-bar-agent");
      const infoAgent = view
        .locator(".task-panel-info .task-panel-row")
        .filter({ has: view.getByText("Agent", { exact: true }) })
        .locator("dd");
      await expect(chip).toHaveText("replaced");
      assert.equal(await chip.getAttribute("data-driver"), null);
      await expect(infoAgent).toHaveText("replaced");
      await expect(view.locator(".task-bar-pool-marker")).toHaveCount(0);
    }
    const live = client.tasks.get(liveTid);
    assert(live?.workspace && live.projectPath);
    await client.requestTaskTypes(live.workspace, live.projectPath);
    const livePicker = (
      await taskView(client, liveTid, {
        openSettings: true,
      })
    ).locator('select[id$="-agent"]');
    // The configured alias owns display and selection. The mapped Codex
    // driver remains available to event handling after the alias becomes a pool.
    await expect(livePicker).toHaveCount(0);
    const running = client.tasks.get(liveTid);
    assert.equal(running?.detailsLoaded, true);
    assert.equal(running.configuredDriver, undefined);
    assert.equal(running.driver, "codex");

    const fresh = new HarnessClient();
    try {
      await fresh.waitForTaskList();
      const listed = fresh.tasks.get(liveTid);
      assert.equal(listed?.alive, true);
      assert.equal(listed?.resumable, false);
      assert.equal(listed?.sessionInfo, null);
      assert.equal(listed?.detailsLoaded, false);
      const running = await fresh.reloadHistory(liveTid);
      assert.equal(running.detailsLoaded, true);
      assert.equal(running.agentBound, true);
      assert.equal(running.configuredDriver, undefined);
      assert.equal(running.driver, "codex");
      // The replacement pool does not supply a driver for the bound task.
      const details = fresh.rawFrames
        .map(
          (frame) =>
            frame as {
              type?: string;
              tid?: number;
              details?: { driver?: string };
            },
        )
        .find(
          (frame) => frame.type === "task_details" && frame.tid === liveTid,
        );
      assert.ok(details?.details);
      assert.equal(Object.hasOwn(details.details, "driver"), false);

      assert(running.workspace && running.projectPath);
      await fresh.requestTaskTypes(running.workspace, running.projectPath);
      const view = await taskView(fresh, liveTid, { openSettings: true });
      await expect(view.locator(".task-bar-agent")).toHaveText("replaced");
      await expect(view.locator(".task-bar-pool-marker")).toHaveCount(0);
      await expect(view.locator('select[id$="-agent"]')).toHaveCount(0);
    } finally {
      fresh.close();
    }

    const liveStatus = client.tasks.get(liveTid)?.status;
    for (const [target, text] of [
      [tid, "Resume this Codex task"],
      [liveTid, "Try to use the old agent while it is live"],
    ] as const) {
      const current = client.tasks.get(target)!;
      const cursor = client.frames.length;
      client.seal(target, current.draftRev, text);
      await client.waitFor("seal refuses the replacement pool", () =>
        client.frames
          .slice(cursor)
          .some(
            (frame) =>
              "type" in frame &&
              frame.type === "task_write_result" &&
              frame.tid === target &&
              frame.error?.includes("Restore the original agent"),
          ),
      );
      assert.equal(client.tasks.get(target)?.draftRev, current.draftRev);
      assert.deepEqual(client.tasks.get(target)?.outbox, []);
    }
    assert.equal(client.tasks.get(liveTid)?.alive, true);
    assert.equal(client.tasks.get(liveTid)?.status, liveStatus);

    const another = await draft(client, driver);
    await sendTurn(client, another, "The backend still serves new tasks");
  },
);

async function setUsage(
  agentType: AgentType,
  member: "a" | "b",
  primary: number,
  secondary?: number,
  resetSeconds = 18_000,
) {
  const token = `pool-token-${member}`;
  if (agentType === "claude") {
    await setClaudeUsage(
      {
        five_hour: { utilization: primary },
        seven_day:
          secondary === undefined
            ? null
            : {
                utilization: secondary,
                resets_at: new Date(Date.now() + 7 * 86_400_000).toISOString(),
              },
      },
      resetSeconds,
      token,
    );
  } else {
    const now = Math.floor(Date.now() / 1000);
    const weeklyOnly = member === "a";
    await setCodexUsage(
      {
        plan_type: weeklyOnly ? "pro" : "plus",
        rate_limit: codexUsageLimits(
          codexUsageWindow(
            primary,
            weeklyOnly ? 10080 : 300,
            now + resetSeconds,
          ),
          weeklyOnly
            ? null
            : codexUsageWindow(secondary ?? 0, 10080, now + 604_800),
        ),
        credits: null,
        additional_rate_limits: null,
      },
      200,
      token,
    );
  }
}

function waitForUsage(
  client: HarnessClient,
  member: string,
  window: string,
  utilization: number,
) {
  return client.waitFor(
    `${member}'s ${window} usage reaches ${utilization}%`,
    () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.agent === member &&
          frame.rows.some(
            (entry) =>
              entry.id === window && entry.measure.utilization === utilization,
          ),
      ),
  );
}

// Scoring requires a driver with authenticated plan usage.
harnessTest(
  "score uses each member's polled usage and picks the earliest exhausted reset",
  {
    only: ["claude", "codex"],
    because: "Exercises polling and scoring with authenticated plan limits",
    cydoConfig: poolConfig(false, true),
    backendEnv: {
      ANTHROPIC_API_KEY: "",
      OPENAI_API_KEY: "",
      CLAUDE_CODE_OAUTH_TOKEN: "",
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
      HTTPS_PROXY: "http://127.0.0.1:9000",
      NODE_TLS_REJECT_UNAUTHORIZED: "0",
    },
  },
  async ({ client, agentType, backend }) => {
    setupProfiles(agentType, backend);
    const primaryId = agentType === "claude" ? "five_hour" : "codex:primary";
    const secondaryId =
      agentType === "claude" ? "seven_day" : "codex:secondary";
    for (const member of ["a", "b"]) {
      const token = `pool-token-${member}`;
      if (agentType === "claude") configureOAuth(profile(member), token);
      else writeCodexChatgptProfile(profile(member), token);
    }
    await setUsage(agentType, "a", 80);
    await setUsage(agentType, "b", 10);
    const a = await runPooled(client, "scored", "a");
    await waitForUsage(client, "a", primaryId, 80);
    const b = await runPooled(client, "scored", "b");
    await waitForUsage(client, "b", primaryId, 10);
    await runPooled(client, "scored", "b");

    await setUsage(agentType, "b", 10, 95);
    await sendTurn(client, b);
    await waitForUsage(client, "b", secondaryId, 95);
    await runPooled(client, "scored", "a");

    // Both providers carry reset times for windows at 100% utilization.
    await setUsage(agentType, "a", 100, undefined, 7200);
    await setUsage(agentType, "b", 100, 95, 3600);
    await sendTurn(client, a);
    await sendTurn(client, b);
    await waitForUsage(client, "a", primaryId, 100);
    await waitForUsage(client, "b", primaryId, 100);
    await runPooled(client, "scored", "b");
  },
);

// Exercises Claude usage pushes from separate accounts sharing one profile.
harnessTest(
  "a shared-profile score pool picks the Claude token with more headroom",
  {
    only: ["claude"],
    because: "Requires Claude usage pushes with an environment OAuth token",
    cydoConfig: `default_agent: scored
workspaces:
  local: {root: ${workspace}}
agents:
  a:
    driver: claude
    sandbox: {env: {CLAUDE_CODE_OAUTH_TOKEN: pool-token-a}}
  b:
    driver: claude
    sandbox: {env: {CLAUDE_CODE_OAUTH_TOKEN: pool-token-b}}
  scored:
    pool:
      strategy: score
      members: [a, b]
      score_formula: |-${scoreFormula}
`,
    backendEnv: {
      ANTHROPIC_API_KEY: "",
      CLAUDE_CODE_OAUTH_TOKEN: "",
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "",
      HTTPS_PROXY: "http://127.0.0.1:9000",
      NODE_TLS_REJECT_UNAUTHORIZED: "0",
    },
  },
  async ({ client }) => {
    await runPooled(client, "b", "b", "usage headers fixture 5h 10%");
    await waitForUsage(client, "b", "five_hour", 10);
    await runPooled(client, "a", "a", "usage headers fixture 5h 80%");
    await waitForUsage(client, "a", "five_hour", 80);
    await runPooled(client, "scored", "b");
  },
);
