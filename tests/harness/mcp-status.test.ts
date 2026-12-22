import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import {
  appendFileSync,
  copyFileSync,
  existsSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import type { HarnessClient } from "../../web/src/headless/client";
import { expect, ProbeView } from "../../web/src/headless/locator";
import { taskView, taskViewWithDetails } from "../../web/src/headless/render";
import type {
  McpServerState,
  TaskMcpStatusMessage,
  TaskWriteResultMessage,
} from "../../web/src/generated/protocol";
import type { WsRequest } from "../../web/src/protocol";
import type { AgentType } from "../lib/agent";
import { harnessTest } from "../lib/harness";
import { assistantText } from "../lib/rendered-fixtures";
import { endTask } from "../lib/session-lifecycle";

const repo = "/tmp/cydo-test-workspace";
const script = join(repo, "mcp-status-fixture.mjs");
const healthy = "mcpfixture";
const failing = "mcpfailure";

function installFixture() {
  copyFileSync("mcp-status-fixture.mjs", script);
  copyFileSync(
    "third-party-mcp-fixture.mjs",
    join(repo, "third-party-mcp-fixture.mjs"),
  );
}

type Registration =
  | { command: string; args: string[] }
  | { type: "http"; url: string };

function configure(agentType: AgentType, servers: Record<string, Registration>) {
  if (agentType === "codex") {
    const sections = Object.entries(servers).map(([name, registration]) =>
      [
        `[mcp_servers.${name}]`,
        ...("url" in registration
          ? [`url = ${JSON.stringify(registration.url)}`]
          : [
              `command = ${JSON.stringify(registration.command)}`,
              `args = ${JSON.stringify(registration.args)}`,
            ]),
      ].join("\n"),
    );
    appendFileSync(
      join(process.env.CODEX_HOME!, "config.toml"),
      `\n${sections.join("\n\n")}\n`,
    );
    return;
  }
  if (agentType === "copilot") {
    const mcpServers = Object.fromEntries(
      Object.entries(servers).map(([name, registration]) => {
        assert.ok("command" in registration);
        return [name, { ...registration, type: "local", tools: ["*"] }];
      }),
    );
    writeFileSync(
      join(process.env.COPILOT_HOME!, "mcp-config.json"),
      JSON.stringify({ mcpServers }),
    );
    return;
  }
  if (agentType === "opencode") {
    const profilePath = join(
      process.env.XDG_CONFIG_HOME!,
      "opencode",
      "opencode.json",
    );
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    const mcp = Object.fromEntries(
      Object.entries(servers).map(([name, registration]) => {
        assert.ok("command" in registration);
        return [
          name,
          {
            type: "local",
            command: [registration.command, ...registration.args],
            codemode: false,
            protocol: "legacy",
          },
        ];
      }),
    );
    profile.mcp = { ...profile.mcp, ...mcp };
    writeFileSync(profilePath, JSON.stringify(profile));
    return;
  }
  assert.equal(agentType, "claude");
  writeFileSync(
    join(repo, ".mcp.json"),
    JSON.stringify({ mcpServers: servers }),
  );
  writeFileSync(
    join(repo, ".claude/settings.local.json"),
    JSON.stringify({ enableAllProjectMcpServers: true }),
  );
}

function stdio(name: string, initial: "ok" | "fail") {
  const flag = join(repo, name + ".flag");
  const log = join(repo, name + ".initialize");
  writeFileSync(flag, initial);
  return {
    registration: {
      command: process.execPath,
      args: [script, "stdio", flag, log],
    },
    flag,
    log,
  };
}

function snapshot(
  client: HarnessClient,
  tid: number,
  name: string,
  state: McpServerState,
  after = 0,
) {
  return client.waitFor(`${name} is ${state} in a fresh live snapshot`, () => {
    const current = client.tasks.get(tid)?.mcpStatus;
    return current?.live &&
      current.observed_at > after &&
      current.servers.some(
        (server) => server.name === name && server.state === state,
      )
      ? current
      : undefined;
  });
}

async function write(
  client: HarnessClient,
  tid: number,
  request: Pick<WsRequest, "type" | "mcp_server" | "enabled">,
) {
  const correlation_id = crypto.randomUUID();
  client.send({ ...request, tid, correlation_id });
  const result = await client.waitFor(`${request.type} acknowledgement`, () =>
    client.frames.find(
      (frame): frame is TaskWriteResultMessage =>
        "type" in frame &&
        frame.type === "task_write_result" &&
        frame.tid === tid &&
        frame.correlation_id === correlation_id,
    ),
  );
  return result.error;
}

function mcpPanel(view: ProbeView) {
  return view.locator(".task-panel-row", {
    has: view.getByText("MCP", { exact: true }),
  });
}

async function start(
  client: HarnessClient,
  agentType: AgentType,
  taskType = "blank",
) {
  const tid = await client.createTask(
    agentType,
    'Please reply with "mcp-ready"',
    taskType,
  );
  await expect(assistantText(await taskView(client, tid), "mcp-ready")).toBeVisible();
  await client.waitForTurnIdle(tid);
  return tid;
}

// Claude refreshes on session init. Codex, Copilot, and OpenCode send native MCP notifications.
harnessTest(
  "publishes live MCP status without a request",
  {
    only: ["claude", "codex", "copilot", "opencode"],
    because: "These drivers publish live status on native startup signals",
  },
  async ({ client, agentType }) => {
    installFixture();
    configure(agentType, {
      [healthy]: stdio(healthy, "ok").registration,
      [failing]: stdio(failing, "fail").registration,
    });
    const tid = await start(client, agentType);
    const reservedName = agentType === "opencode" ? "mcp__cydo_" : "cydo";
    await client.waitFor("live MCP startup inventory", () => {
      const current = client.tasks.get(tid)?.mcpStatus;
      return (
        current?.live &&
        current.servers.some(
          (server) => server.name === healthy && server.state === "connected",
        ) &&
        current.servers.some(
          (server) =>
            server.name === failing && server.state === "failed" && server.error,
        ) &&
        current.servers.some(
          (server) =>
            server.name === reservedName &&
            server.state === "connected" &&
            server.reserved,
        )
      );
    });
    assert.ok(
      client.frames.some(
        (frame) =>
          "type" in frame &&
          frame.type === "task_mcp_status" &&
          frame.tid === tid &&
          frame.snapshot.live,
      ),
    );
    assert.ok(
      client.sentFrames.every((frame) => frame.type !== "request_mcp_status"),
    );

    const panel = mcpPanel(await taskView(client, tid, { openInfo: true }));
    await expect(panel.locator("li", { hasText: healthy })).toContainText(
      "Connected",
    );
    await expect(panel.locator("li", { hasText: failing })).toContainText(
      "Failed",
    );
    const cydo = panel.locator("li", { hasText: "CyDo task tools" });
    await expect(cydo).toContainText("Connected");
    await expect(cydo.locator("button")).toHaveCount(0);
  },
);

// Claude and Codex map the HTTP authentication challenge to needs_auth.
harnessTest(
  "reports MCP authentication status",
  {
    only: ["claude", "codex"],
    because: "Claude and Codex expose MCP authentication status for HTTP 401",
  },
  async ({ client, agentType }) => {
    installFixture();
    const urlFile = join(repo, "mcp-auth.url");
    const fixture = spawn(process.execPath, [script, "http", urlFile], {
      stdio: "inherit",
    });
    const exited = once(fixture, "exit");
    try {
      const url = await Promise.race([
        client.waitFor(
          "MCP authentication fixture URL",
          () => existsSync(urlFile) && readFileSync(urlFile, "utf8").trim(),
        ),
        exited.then(([code]) => {
          throw new Error(
            `MCP authentication fixture exited with code ${code}`,
          );
        }),
      ]);
      configure(agentType, { mcpauth: { type: "http", url } });
      const tid = await start(client, agentType);
      if (agentType === "codex") {
        const current = await snapshot(client, tid, "mcpauth", "needs_auth");
        assert.ok(
          current.servers.some(
            (server) =>
              server.name === "mcpauth" &&
              server.native_status === "authenticationRequired",
          ),
        );
        return;
      }

      // Claude's OAuth discovery can still be pending at turn start.
      const server = await client.waitFor("MCP authentication discovery", async () => {
        assert.equal(
          await write(client, tid, { type: "request_mcp_status" }),
          undefined,
        );
        return client.tasks
          .get(tid)
          ?.mcpStatus?.servers.find(
            (server) =>
              server.name === "mcpauth" && server.state === "needs_auth",
          );
      });
      assert.equal(server.native_status, "needs-auth");
    } finally {
      fixture.kill();
      await exited;
    }
  },
);

// Claude and Copilot can retry a failed stdio transport and expose native errors.
harnessTest(
  "reconnects a failed MCP server",
  {
    only: ["claude", "copilot"],
    because: "Claude and Copilot expose native MCP reconnect",
  },
  async ({ client, agentType }) => {
    installFixture();
    const fixture = stdio(failing, "fail");
    configure(agentType, { [failing]: fixture.registration });
    const tid = await start(client, agentType);
    const initial = await snapshot(client, tid, failing, "failed");
    const reconnect = { type: "mcp_reconnect", mcp_server: failing } as const;

    const error = await write(client, tid, reconnect);
    if (agentType === "copilot") {
      const nativeError = initial.servers.find(
        (server) => server.name === failing,
      )?.error;
      assert.ok(nativeError);
      assert.equal(
        error,
        `Request session.mcp.restartServer failed with message: ${nativeError}`,
      );
    } else {
      assert.equal(error, "Connection closed");
    }
    const refreshed = await snapshot(
      client,
      tid,
      failing,
      "failed",
      initial.observed_at,
    );
    assert.equal(existsSync(fixture.log), false);
    writeFileSync(fixture.flag, "ok");
    assert.equal(await write(client, tid, reconnect), undefined);
    await snapshot(client, tid, failing, "connected", refreshed.observed_at);
    assert.match(readFileSync(fixture.log, "utf8"), /^initialize$/m);
  },
);

// Claude persists toggles across resume. Copilot applies them to the live session.
harnessTest(
  "toggles an MCP server",
  {
    only: ["claude", "copilot"],
    because: "Claude and Copilot expose native MCP enable and disable",
  },
  async ({ client, agentType, backend }) => {
    installFixture();
    configure(agentType, { [healthy]: stdio(healthy, "ok").registration });
    const tid = await start(client, agentType);
    const initial = await snapshot(client, tid, healthy, "connected");
    const toggle = { type: "mcp_toggle", mcp_server: healthy } as const;

    assert.equal(
      await write(client, tid, { ...toggle, enabled: false }),
      undefined,
    );
    const disabled = await snapshot(
      client,
      tid,
      healthy,
      "disabled",
      initial.observed_at,
    );
    if (agentType === "copilot") {
      assert.equal(initial.toggle_persistence, undefined);
      assert.equal(
        await write(client, tid, { ...toggle, enabled: true }),
        undefined,
      );
      const enabled = await snapshot(
        client,
        tid,
        healthy,
        "connected",
        disabled.observed_at,
      );
      // Leave the server disabled when ending to check that resume resets it.
      assert.equal(
        await write(client, tid, { ...toggle, enabled: false }),
        undefined,
      );
      const disabledAgain = await snapshot(
        client,
        tid,
        healthy,
        "disabled",
        enabled.observed_at,
      );
      await endTask(client, tid);
      await client.waitFor(
        "ended snapshot",
        () => client.tasks.get(tid)?.mcpStatus?.live === false,
      );
      client.sendMessage(tid, 'Please reply with "mcp-resumed"');
      await snapshot(
        client,
        tid,
        healthy,
        "connected",
        disabledAgain.observed_at,
      );
      await expect(
        assistantText(await taskView(client, tid), "mcp-resumed"),
      ).toBeVisible();
      await client.waitForTurnIdle(tid);
      return;
    }

    const profile = join(backend.env.CLAUDE_CONFIG_DIR!, ".claude.json");
    assert.ok(initial.toggle_persistence?.includes(profile));
    const disabledServers = () =>
      JSON.parse(readFileSync(profile, "utf8")).projects?.[repo]
        ?.disabledMcpServers ?? [];
    await client.waitFor("Claude saves the disabled server", () =>
      disabledServers().includes(healthy),
    );
    await endTask(client, tid);
    await client.waitFor(
      "ended snapshot",
      () => client.tasks.get(tid)?.mcpStatus?.live === false,
    );

    const cursor = client.frames.length;
    client.sendMessage(tid, 'Please reply with "mcp-resumed"');
    const resumed = await client.waitFor(
      "first live snapshot after resume",
      () =>
        client.frames
          .slice(cursor)
          .find(
            (frame): frame is TaskMcpStatusMessage =>
              "type" in frame &&
              frame.type === "task_mcp_status" &&
              frame.tid === tid &&
              frame.snapshot.live,
          ),
    );
    assert.equal(
      resumed.snapshot.servers.find((server) => server.name === healthy)?.state,
      "disabled",
    );
    await expect(
      assistantText(await taskView(client, tid), "mcp-resumed"),
    ).toBeVisible();
    await client.waitForTurnIdle(tid);
    assert.equal(
      await write(client, tid, { ...toggle, enabled: true }),
      undefined,
    );
    await snapshot(client, tid, healthy, "connected", disabled.observed_at);
    await client.waitFor(
      "Claude removes the disabled server",
      () => !disabledServers().includes(healthy),
    );
  },
);

// Claude and Copilot expose both mutation commands and run CyDo task tools over MCP.
harnessTest(
  "refuses MCP actions on CyDo's own server",
  {
    only: ["claude", "copilot"],
    because: "Claude and Copilot expose both MCP mutations",
  },
  async ({ client, agentType }) => {
    const tid = await start(client, agentType, "test_create_worktree");
    const initial = await snapshot(client, tid, "cydo", "connected");
    const refusal = "CyDo's own MCP server cannot be reconnected or toggled";
    assert.equal(
      await write(client, tid, {
        type: "mcp_toggle",
        mcp_server: "cydo",
        enabled: false,
      }),
      refusal,
    );
    assert.equal(
      await write(client, tid, { type: "mcp_reconnect", mcp_server: "cydo" }),
      refusal,
    );
    assert.equal(
      await write(client, tid, { type: "request_mcp_status" }),
      undefined,
    );
    await snapshot(client, tid, "cydo", "connected", initial.observed_at);

    client.sendMessage(tid, "call create worktree");
    const result = await client.waitFor(
      "CyDo tool result after the refusals",
      () =>
        [...client.tasks.get(tid)!.blocks.values()].find(
          (block) => block.name === "CreateWorktree" && block.result,
        )?.result,
    );
    assert.equal(result.isError ?? false, false);
    await client.waitForTurnIdle(tid);
  },
);

// Codex and OpenCode publish status with read-only MCP capabilities.
harnessTest(
  "refuses unsupported MCP actions with correlated errors",
  {
    only: ["codex", "opencode"],
    because: "Codex and OpenCode expose MCP status with read-only capabilities",
  },
  async ({ client, agentType }) => {
    installFixture();
    configure(agentType, { [healthy]: stdio(healthy, "ok").registration });
    const tid = await start(client, agentType);
    await snapshot(client, tid, healthy, "connected");

    const refusals = client.tasks.get(tid)?.actionRefusals;
    assert.equal(
      refusals?.mcp_toggle,
      "This agent does not support enabling or disabling MCP servers",
    );
    assert.equal(
      refusals.mcp_reconnect,
      "This agent does not support reconnecting MCP servers",
    );
    assert.equal(
      await write(client, tid, {
        type: "mcp_toggle",
        mcp_server: healthy,
        enabled: false,
      }),
      refusals.mcp_toggle,
    );
    assert.equal(
      await write(client, tid, { type: "mcp_reconnect", mcp_server: healthy }),
      refusals.mcp_reconnect,
    );
  },
);

// Claude and Codex publish a live snapshot that remains visible after End.
harnessTest(
  "keeps the last MCP status after the session ends",
  {
    only: ["claude", "codex"],
    because: "Claude and Codex publish MCP snapshots during a live session",
  },
  async ({ client, agentType }) => {
    installFixture();
    configure(agentType, { [healthy]: stdio(healthy, "ok").registration });
    const tid = await start(client, agentType);
    await snapshot(client, tid, healthy, "connected");
    const beforeEnd = client.frames.length;
    await endTask(client, tid);
    const after = await client.waitFor("last known MCP snapshot", () => {
      const current = client.tasks.get(tid)?.mcpStatus;
      return current?.live === false ? current : undefined;
    });
    const frames = client.frames.slice(beforeEnd);
    const exited = frames.findIndex(
      (frame) =>
        "event" in frame &&
        frame.tid === tid &&
        frame.event.type === "process/exit",
    );
    const stopped = frames.findIndex(
      (frame) =>
        "type" in frame &&
        frame.type === "task_updated" &&
        frame.task.tid === tid &&
        (frame.details.input_state ?? "stopped") === "stopped",
    );
    const offline = frames.findIndex(
      (frame) =>
        "type" in frame &&
        frame.type === "task_mcp_status" &&
        frame.tid === tid &&
        !frame.snapshot.live,
    );
    // The process exit frame drains pending catalog marks while the session is mapped.
    assert.ok(
      exited >= 0 && exited < stopped && stopped < offline,
      `Expected process exit, stopped details, then MCP offline (indices: ${exited}, ${stopped}, ${offline})`,
    );
    const lastLiveFrame = client.frames
      .filter(
        (frame): frame is TaskMcpStatusMessage =>
          "type" in frame &&
          frame.type === "task_mcp_status" &&
          frame.tid === tid &&
          frame.snapshot.live,
      )
      .at(-1);
    assert.ok(lastLiveFrame);
    assert.deepEqual(after, { ...lastLiveFrame.snapshot, live: false });
    const refusals = await client.waitFor(
      "MCP actions are refused after End",
      () => {
        const current = client.tasks.get(tid)?.actionRefusals;
        if (current?.mcp_status && current.mcp_reconnect && current.mcp_toggle)
          return {
            refresh: current.mcp_status,
            reconnect: current.mcp_reconnect,
            toggle: current.mcp_toggle,
          };
      },
    );
    const panel = mcpPanel(await taskView(client, tid, { openInfo: true }));
    await expect(panel.getByText(/^Not live · last checked/)).toHaveCount(1);
    const refresh = panel.locator("button").filter({ hasText: /^Refresh$/ });
    await expect(refresh).toBeDisabled();
    await expect(refresh).toHaveAttribute("title", refusals.refresh);
    const row = panel.locator("li").filter({ hasText: healthy });
    const reconnect = row.locator("button").filter({ hasText: /^Reconnect$/ });
    const toggle = row.locator("button").filter({ hasText: /^Disable$/ });
    await expect(reconnect).toBeDisabled();
    await expect(reconnect).toHaveAttribute("title", refusals.reconnect);
    await expect(toggle).toBeDisabled();
    await expect(toggle).toHaveAttribute("title", refusals.toggle);
    assert.equal(
      await write(client, tid, { type: "request_mcp_status" }),
      refusals.refresh,
    );

    if (agentType === "codex") {
      client.resumeTask(tid);
      await snapshot(client, tid, healthy, "connected", after.observed_at);
    }
  },
);

// Claude emits init rows before the separate live inventory arrives.
harnessTest(
  "shows MCP servers from session start before live status",
  {
    only: ["claude"],
    because: "Claude sends native MCP rows with the session init event",
  },
  async ({ client, agentType }) => {
    installFixture();
    configure(agentType, { [healthy]: stdio(healthy, "ok").registration });
    const tid = await client.createTask(agentType, undefined, "blank");
    await client.waitForTaskDetails(tid);
    let initial: { tid: number; markup: string } | undefined;
    client.onTaskEvent = (tid, event) => {
      if (event.type !== "session/init") return;
      client.onTaskEvent = undefined;
      assert.equal(client.tasks.get(tid)?.mcpStatus ?? null, null);
      initial = {
        tid,
        markup: taskViewWithDetails(client, tid, { openInfo: true }).render(),
      };
    };
    client.sendMessage(tid, 'Please reply with "mcp-ready"');
    const rendered = await client.waitFor(
      "markup at Claude init",
      () => initial,
    );
    assert.equal(rendered.tid, tid);
    assert.match(rendered.markup, /From session start/);
    const panel = mcpPanel(
      new ProbeView(client.waitFor.bind(client), () => rendered.markup),
    );
    await expect(panel).toContainText("From session start");
    await expect(panel.locator("li", { hasText: healthy })).toContainText(
      "Connected",
    );
    await expect(panel.locator("pre")).toHaveCount(0);
  },
);

// OpenCode one-shot title workers share the native event transport.
harnessTest(
  "generates a title with a configured OpenCode MCP server",
  {
    only: ["opencode"],
    because:
      "Checks that OpenCode one-shot workers tolerate native MCP startup",
  },
  async ({ client }) => {
    installFixture();
    configure("opencode", { [healthy]: stdio(healthy, "ok").registration });
    const title = "OpenCode MCP title";
    const tid = await client.createTask("opencode", `reply with "${title}"`);
    await expect(assistantText(await taskView(client, tid), title)).toBeVisible();
    await client.waitForTurnIdle(tid);
    await snapshot(client, tid, healthy, "connected");
    await client.waitFor(
      "the one-shot title is displayed",
      () => client.tasks.get(tid)?.title === title,
    );
  },
);
