import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, readFileSync, renameSync } from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect } from "../../web/src/headless/locator";
import { messageListView, taskView } from "../../web/src/headless/render";
import { readBackendLog } from "../lib/backend";
import { readGeminiRequests } from "../lib/gemini-capture";
import { writeTestConfig } from "../lib/config";
import {
  expectSealedPromptReturn,
  harnessTest,
  waitForStartupDiscovery,
} from "../lib/harness";

function waitForAgy(client: HarnessClient, name: string) {
  return client.waitFor("Antigravity agent catalog entry", () => {
    for (const frame of client.frames) {
      if ("type" in frame && frame.type === "agents_list") {
        const agent = frame.agents.find((entry) => entry.name === name);
        if (agent) return agent;
      }
    }
  });
}

async function diagnosticBody(client: HarnessClient, tid: number) {
  return (await messageListView(client, tid)).locator(
    ".diagnostic-error .error-block p",
  );
}

function waitForReply(client: HarnessClient, tid: number, reply: string) {
  return client.waitForTurnIdle(tid, (task) =>
    [...task.blocks.values()].some(
      (block) => block.type === "text" && block.text.trim() === reply,
    ),
  );
}

const disabledLog = "/tmp/cydo-agy-disabled.log";

// AGY_ADC_AUTH can override Antigravity's OAuth authentication.
harnessTest(
  "configured ADC disables agy before launch",
  {
    only: ["agy"],
    because: "Checks Antigravity's AGY_ADC_AUTH availability rule",
    backendLogPath: disabledLog,
    cydoConfig: `
default_agent: agy
log_level: trace
agents:
  agy:
    driver: agy
    sandbox:
      env:
        AGY_ADC_AUTH: "1"
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType, backend }) => {
    const agent = await waitForAgy(client, agentType);
    assert.equal(agent.availability, "unavailable");
    assert.ok(agent.unavailable_reason);
    assert.match(agent.unavailable_reason, /Google account sign-in/);
    assert.match(agent.unavailable_reason, /AGY_ADC_AUTH/);

    const before = readGeminiRequests().length;

    const tid = await client.createTask(agentType);
    const prompt = "This task requires Google account sign-in";
    const cursor = client.frames.length;
    client.seal(tid, client.tasks.get(tid)!.draftRev, prompt);
    const reason = agent.unavailable_reason;
    await client.waitFor("task diagnostic carries the catalog reason", () =>
      client.frames.some(
        (frame) =>
          "event" in frame &&
          frame.tid === tid &&
          frame.event.type === "cydo/task_diagnostic" &&
          frame.event.severity === "error" &&
          frame.event.body.includes(reason),
      ),
    );

    await expectSealedPromptReturn(client, tid, cursor, prompt);

    client.disconnect();
    await backend.stop();
    assert.doesNotMatch(
      readFileSync(disabledLog, "utf8"),
      /agent process spawned: agy-/,
    );
    assert.equal(readGeminiRequests().length, before);
  },
);

// Checks the real Antigravity ACP authentication reply with no saved token.
harnessTest(
  "signed out agy reports the login command and native error",
  {
    only: ["agy"],
    because: "Checks Antigravity's native ACP authentication error",
  },
  async ({ client, agentType, backend }) => {
    const profile = backend.env.ANTIGRAVITY_APP_DATA_DIR;
    assert.ok(profile);
    const token = join(profile, "antigravity-oauth-token");
    const backup = `${token}.saved`;
    client.disconnect();
    await backend.stop();
    renameSync(token, backup);
    try {
      await backend.start();
      await client.reconnect();

      const tid = await client.createTask(agentType);
      const prompt = "This task needs a Google account";
      const cursor = client.frames.length;
      client.seal(tid, client.tasks.get(tid)!.draftRev, prompt);
      const instruction =
        "Sign in to Antigravity with a Google account by running `agy acp --login` in a terminal, then retry.";
      const nativeError =
        "No browser is available here (no graphical display is available to open a browser). Run `agy acp --login` in a terminal on this machine (personal Google accounts), then retry; or use a Gemini API key or Gemini Enterprise Agent Platform.";
      await expect(await diagnosticBody(client, tid)).toHaveText(
        `${instruction} ${nativeError}`,
      );
      await expectSealedPromptReturn(client, tid, cursor, prompt);
    } finally {
      renameSync(backup, token);
    }
  },
);

// Uses a native Antigravity command and the OAuth Cloud Code capture.
harnessTest(
  "agy isolates an inherited Gemini API key",
  {
    only: ["agy"],
    because: "Checks Antigravity's worker environment and OAuth model route",
    backendEnv: {
      GEMINI_API_KEY: "fixture",
      GOOGLE_GEMINI_BASE_URL: "http://127.0.0.1:9000",
    },
    cydoConfig: `
default_agent: agy
agents:
  agy:
    driver: agy
    sandbox:
      isolate_environment: true
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType, backend }) => {
    assert.equal(
      (await waitForAgy(client, agentType)).availability,
      "available",
    );
    const marker = join(backend.wsDir, "agy-isolated-key");
    const tid = await client.createTask(
      agentType,
      `run command test -z "\${GEMINI_API_KEY+x}" && touch '${marker}'`,
    );
    await waitForReply(client, tid, "Done.");
    assert.equal(readFileSync(marker, "utf8"), "");

    const requests = readGeminiRequests();
    assert.ok(requests.length > 0);
    assert.deepEqual(
      [...new Set(requests.map(({ route }) => route))],
      ["cloud-code"],
    );
  },
);

const usageLog = "/tmp/cydo-agy-usage.log";

// agy usage reads only the default profile.
harnessTest(
  "agy reports usage as unavailable for a non-default profile",
  {
    only: ["agy"],
    because: "Checks Antigravity's default-profile-only usage report",
    backendLogPath: usageLog,
  },
  async ({ client, agentType, backend }) => {
    const reply = "Antigravity Usage Marker";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${reply}"`,
    );
    await waitForReply(client, tid, reply);
    await client.waitFor("Antigravity usage is unavailable", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "agent_usage" &&
          frame.agent === agentType &&
          frame.rows.length === 0 &&
          /default profile/.test(frame.error ?? ""),
      ),
    );
    await expect(
      (await taskView(client, tid)).locator(".sidebar-account .account-usage-error"),
    ).toHaveText(
      "usage unavailable: agy can only report quota for its default profile",
    );

    client.disconnect();
    await backend.stop();
    assert.doesNotMatch(
      readFileSync(usageLog, "utf8"),
      /agent process spawned: agy-usage/,
    );
  },
);

const defaultUsageHome = "/tmp/cydo-agy-default-home";

// agy usage --json reports quota families on the default profile.
harnessTest(
  "agy reports quota usage for its default profile",
  {
    only: ["agy"],
    because: "Checks Antigravity's default-profile usage polling and rendering",
    cydoConfig: `
default_agent: agy
agents:
  agy:
    driver: agy
    sandbox:
      env:
        HOME: ${defaultUsageHome}
        ANTIGRAVITY_APP_DATA_DIR: ${defaultUsageHome}/.gemini/antigravity-cli
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType, backend }) => {
    const sourceProfile = backend.env.ANTIGRAVITY_APP_DATA_DIR;
    assert.ok(sourceProfile);
    const defaultProfile = join(defaultUsageHome, ".gemini", "antigravity-cli");
    mkdirSync(defaultProfile, { recursive: true });
    copyFileSync(
      join(sourceProfile, "antigravity-oauth-token"),
      join(defaultProfile, "antigravity-oauth-token"),
    );

    const reply = "Antigravity Default Usage Marker";
    const tid = await client.createTask(
      agentType,
      `Please reply with "${reply}"`,
    );
    await waitForReply(client, tid, reply);

    const usageFrame = await client.waitFor(
      "Antigravity default-profile usage frame",
      () =>
        client.frames.find(
          (frame) =>
            "type" in frame &&
            frame.type === "agent_usage" &&
            frame.agent === agentType &&
            (frame.rows.length > 0 || Boolean(frame.error)),
        ),
    );
    assert.ok(usageFrame && "type" in usageFrame && usageFrame.type === "agent_usage");
    assert.equal(usageFrame.error ?? "", "");
    const expectedRows = [
      { label: "Gemini Models (Week)", value: "10%", hasReset: true },
      { label: "Gemini Models (5h)", value: "5%", hasReset: true },
      { label: "Claude and GPT models (Week)", value: "0%", hasReset: false },
      { label: "Claude and GPT models (5h)", value: "0%", hasReset: false },
    ];
    assert.deepEqual(
      usageFrame.rows.map((r) => Boolean(r.resets_at)),
      expectedRows.map((r) => r.hasReset),
    );

    const view = await taskView(client, tid);
    const rows = view.locator(".sidebar-account .account-usage-row");
    // The task runs a Gemini model, so the third-party limits have no bars.
    const visibleRows = expectedRows.slice(0, 2);
    await expect(rows).toHaveCount(visibleRows.length);
    for (const [i, expected] of visibleRows.entries()) {
      const row = rows.nth(i);
      await expect(row.locator(".account-usage-label")).toHaveText(
        expected.label,
      );
      await expect(row.locator(".account-usage-value")).toHaveText(
        expected.value,
      );
    }
    await expect(
      view.locator(".sidebar-account .account-usage"),
    ).toHaveAttribute(
      "title",
      "Account usage\nOther limits: Claude and GPT models (Week) 0%, Claude and GPT models (5h) 0%",
    );
  },
);

const importLog = "/tmp/cydo-agy-import.log";

async function scanNativeSessions(client: HarnessClient) {
  const offset = client.frames.length;
  client.refreshWorkspaces();
  await client.waitFor("native session scan completes", () =>
    client.frames
      .slice(offset)
      .some(
        (frame) =>
          "type" in frame && frame.type === "scan_status" && !frame.scanning,
      ),
  );
}

// Exercises discovery and history preview from Antigravity's shared profile.
harnessTest(
  "agy imports native conversations using one listing worker",
  {
    only: ["agy"],
    because: "Checks Antigravity's native discovery and ACP history replay",
    backendLogPath: importLog,
    cydoConfig: `default_agent: agy
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`,
  },
  async ({ client, agentType, backend }) => {
    await scanNativeSessions(client);
    assert.doesNotMatch(
      readFileSync(importLog, "utf8"),
      /agent process spawned: agy-/,
    );

    const replies = [
      "Antigravity Import Marker",
      "Another Native Conversation",
    ];
    for (const reply of replies) {
      const tid = await client.createTask(
        agentType,
        `Please reply with "${reply}"`,
        "blank",
      );
      await waitForReply(client, tid, reply);
      await client.waitFor(
        "the native title arrives",
        () => client.tasks.get(tid)?.title === `Native: ${reply}`,
      );
    }
    await scanNativeSessions(client);
    assert.doesNotMatch(
      readFileSync(importLog, "utf8"),
      /agent process spawned: agy-list/,
    );

    client.disconnect();
    await backend.stop();
    backend.resetState();
    await backend.start();
    const cursor = client.frames.length;
    await client.reconnect();
    await waitForStartupDiscovery(client, cursor);

    const offers = [...client.tasks.values()].filter(
      (task) => task.status === "importable",
    );
    assert.deepEqual(
      offers.map((task) => task.title).sort(),
      replies.map((reply) => `Native: ${reply}`).sort(),
    );
    const outbound = "[agy-list] > ";
    const { listingLog, listRequests } = await client.waitFor(
      "listing worker session/list logged",
      () => {
        const listingLog = readBackendLog(importLog);
        const listRequests = listingLog
          .split("\n")
          .filter((line) => line.includes(outbound))
          .map((line): { method?: string } =>
            JSON.parse(line.slice(line.indexOf(outbound) + outbound.length)),
          )
          .filter((request) => request.method === "session/list");
        return listRequests.length >= 1 && { listingLog, listRequests };
      },
    );
    assert.equal(
      [...listingLog.matchAll(/agent process spawned: agy-list/g)].length,
      1,
    );
    assert.equal(listRequests.length, 1);

    const importedReplies: string[] = [];
    for (const imported of offers) {
      assert.ok(imported.tid != null);
      const beforeHistory = client.frames.length;
      await client.reloadHistory(imported.tid);
      for (const frame of client.frames.slice(beforeHistory)) {
        if (
          "event" in frame &&
          frame.tid === imported.tid &&
          frame.event.type === "cydo/task_diagnostic"
        ) {
          assert.notEqual(frame.event.severity, "error", frame.event.body);
        }
      }

      const history = await messageListView(client, imported.tid);
      for (const reply of replies) {
        const user = history.locator(".message.user-message", {
          hasText: `Please reply with "${reply}"`,
        });
        if ((await user.count()) === 1) {
          await expect(
            history.locator(".message.assistant-message", {
              hasText: reply,
            }),
          ).toBeVisible();
          importedReplies.push(reply);
        }
      }
    }
    assert.deepEqual(importedReplies.sort(), replies.sort());
  },
);

const importFailureLog = "/tmp/cydo-agy-import-failure.log";

// The first configured Antigravity context supplies the shared profile's listing worker.
harnessTest(
  "agy import notices clear when the listing context becomes available",
  {
    only: ["agy"],
    because: "Checks Antigravity's ACP listing context availability",
    backendLogPath: importFailureLog,
  },
  async ({ client, agentType, backend }) => {
    await scanNativeSessions(client);
    for (const reply of ["First Import Marker", "Second Import Marker"]) {
      const tid = await client.createTask(
        agentType,
        `Please reply with "${reply}"`,
        "blank",
      );
      await waitForReply(client, tid, reply);
      await client.waitFor(
        "the native title arrives",
        () => client.tasks.get(tid)?.title === `Native: ${reply}`,
      );
    }

    const configPath = "/tmp/playwright-home/.config/cydo/config.yaml";
    const config = `default_agent: agy
log_level: trace
workspaces:
  local:
    root: /tmp/cydo-test-workspace
agents:
  agy:
    driver: agy
`;
    client.disconnect();
    await backend.stop();
    backend.resetState();
    writeTestConfig(
      configPath,
      config +
        `  adc:
    driver: agy
    sandbox:
      env:
        AGY_ADC_AUTH: "1"
`,
    );
    await backend.start();
    await client.reconnect();
    await scanNativeSessions(client);

    await client.waitFor("Antigravity import failure notice", () =>
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "notices_list" &&
          Object.entries(frame.notices).some(
            ([id, notice]) =>
              id.startsWith("import:") &&
              /adc/.test(notice.action ?? "") &&
              /AGY_ADC_AUTH/.test(notice.action ?? ""),
          ),
      ),
    );
    const offers = () =>
      [...client.tasks.values()].filter((task) => task.status === "importable");
    assert.equal(offers().length, 0);
    assert.doesNotMatch(
      readFileSync(importFailureLog, "utf8"),
      /agent process spawned: agy-list/,
    );

    const beforeReload = client.frames.length;
    writeTestConfig(configPath, config);
    await client.waitFor("reloaded config without adc", () =>
      client.frames
        .slice(beforeReload)
        .some(
          (frame) =>
            "type" in frame &&
            frame.type === "agents_list" &&
            !frame.agents.some(({ name }) => name === "adc"),
        ),
    );
    await scanNativeSessions(client);
    await client.waitFor("Antigravity import notices clear", () => {
      const latest = client.frames
        .slice(beforeReload)
        .reverse()
        .find((frame) => "type" in frame && frame.type === "notices_list");
      return (
        latest &&
        !Object.keys(latest.notices).some((id) => id.startsWith("import:"))
      );
    });
    assert.equal(offers().length, 2);
  },
);
