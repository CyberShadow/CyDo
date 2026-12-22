import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { harnessTest } from "../lib/harness";

const policy = "/tmp/cydo-title-policy";
const backendLauncher = `${policy}/backend`;
const release = `${policy}/gate/release`;
const titleWrapper = resolve("title-one-shot-env-wrapper.sh");
// Node raises its own soft limit, so the backend needs a launcher that lowers it.
const inheritedLimit = 1234;

function which(command: string) {
  return execFileSync("sh", ["-c", `command -v ${command}`], {
    encoding: "utf8",
  }).trim();
}

function openFileLimit(pid: number) {
  const limits = readFileSync(`/proc/${pid}/limits`, "utf8");
  const match = /^Max open files\s+(\d+)\s+(\d+)/m.exec(limits);
  assert.ok(match, limits);
  return { soft: Number(match[1]), hard: Number(match[2]) };
}

function processes() {
  const found: { pid: number; ppid: number; comm: string; argv: string[] }[] =
    [];
  for (const entry of readdirSync("/proc")) {
    if (!/^\d+$/.test(entry)) continue;
    try {
      const stat = readFileSync(`/proc/${entry}/stat`, "utf8");
      const argv = readFileSync(`/proc/${entry}/cmdline`, "utf8").split("\0");
      found.push({
        pid: Number(entry),
        ppid: Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1]),
        comm: stat.slice(stat.indexOf("(") + 1, stat.lastIndexOf(")")),
        argv,
      });
    } catch (error) {
      const code = (error as NodeJS.ErrnoException).code;
      if (code !== "ENOENT" && code !== "ESRCH") throw error;
    }
  }
  return found;
}

/** The backend's title one-shot child and everything below it. */
function titleProcessTree(backendPid: number) {
  const all = processes();
  const roots = all.filter(
    (p) =>
      p.ppid === backendPid &&
      p.argv.some((arg) => arg.includes("Generate a concise title")),
  );
  assert.equal(roots.length, 1, JSON.stringify(roots));
  const tree = [roots[0]!];
  for (const parent of tree)
    tree.push(...all.filter((p) => p.ppid === parent.pid));
  return tree;
}

harnessTest(
  "the title one-shot runs under the task's sandbox policy and inherited limits",
  {
    only: ["claude"],
    because: "Probes the policy through a wrapper around the Claude CLI",
    backendEnv: { CYDO_CLAUDE_BIN: titleWrapper },
    cydoConfig() {
      mkdirSync(`${policy}/read-only`, { recursive: true });
      mkdirSync(`${policy}/hidden`);
      mkdirSync(`${policy}/gate`);
      writeFileSync(`${policy}/read-only/file`, "");
      writeFileSync(`${policy}/hidden/file`, "");
      execFileSync("mkfifo", [release]);
      writeFileSync(
        backendLauncher,
        `#!/bin/sh
ulimit -Sn ${inheritedLimit} || exit 1
exec '${process.env.CYDO_BIN}' "$@"
`,
        { mode: 0o755 },
      );
      // The harness reads this when it spawns the backend, right after this.
      process.env.CYDO_BIN = backendLauncher;
      return `default_agent: claude
agents:
  claude:
    driver: claude
    sandbox:
      paths:
        /bin: ro
        /nix: ro
        ${policy}/read-only: ro
        ${policy}/gate: always_rw
      env:
        CYDO_REAL_CLAUDE_BIN: ${which("claude")}
        CYDO_TEST_TITLE: Sandbox Env Title
        CYDO_TEST_TITLE_POLICY_DIR: ${policy}
workspaces:
  local:
    root: /tmp/cydo-test-workspace
`;
    },
  },
  async ({ client, agentType, backend }) => {
    const tid = await client.createTask(
      agentType,
      'Please reply with "ordinary-reply"',
    );
    await client.waitFor("held title one-shot", () =>
      existsSync(`${policy}/gate/started`),
    );

    // A title left held would stall backend shutdown after a failed assertion.
    try {
      const backendLimit = openFileLimit(backend.pid);
      assert.ok(backendLimit.hard > inheritedLimit);
      assert.equal(backendLimit.soft, backendLimit.hard);

      const tree = titleProcessTree(backend.pid);
      assert.ok(
        tree.some((p) => p.comm === "bwrap"),
        JSON.stringify(tree),
      );
      assert.ok(
        tree.some((p) => p.argv[1] === titleWrapper),
        JSON.stringify(tree),
      );
      for (const { pid, comm } of tree)
        assert.equal(openFileLimit(pid).soft, inheritedLimit, `${pid} ${comm}`);
    } finally {
      await writeFile(release, "\n");
    }
    await client.waitFor(
      "probed title",
      () =>
        client.tasks.get(tid)?.title ===
        "Sandbox Env Title hidden=invisible read-only=rejected",
    );
    assert.equal(existsSync(`${policy}/read-only/written`), false);
    await client.waitForTurnIdle(tid);
  },
);
