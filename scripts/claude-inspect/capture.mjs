import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { observeProtocol } from "./inventory.mjs";

function diff(oldInventory, newInventory) {
  function difference(from, to) {
    return from.filter((key) => !to.includes(key));
  }
  for (const section of new Set([
    ...Object.keys(oldInventory),
    ...Object.keys(newInventory),
  ])) {
    const oldValues = Object.hasOwn(oldInventory, section)
      ? oldInventory[section]
      : {};
    const newValues = Object.hasOwn(newInventory, section)
      ? newInventory[section]
      : {};
    const before = Array.isArray(oldValues) ? { rows: oldValues } : oldValues;
    const after = Array.isArray(newValues) ? { rows: newValues } : newValues;
    for (const kind of [
      ...new Set([...Object.keys(before), ...Object.keys(after)]),
    ].sort()) {
      const hadKind = Object.hasOwn(before, kind);
      const hasKind = Object.hasOwn(after, kind);
      if (!hadKind) console.log(`+ ${section} ${kind}`);
      if (!hasKind) console.log(`- ${section} ${kind}`);
      const oldKeys = hadKind ? before[kind] : [];
      const newKeys = hasKind ? after[kind] : [];
      for (const key of difference(newKeys, oldKeys))
        console.log(`+ ${section} ${kind}.${key}`);
      for (const key of difference(oldKeys, newKeys))
        console.log(`- ${section} ${kind}.${key}`);
    }
  }
}

async function capture(binary) {
  const mock = fileURLToPath(
    new URL("../../tests/mock-api/server.mjs", import.meta.url)
  );
  const home = mkdtempSync(join(tmpdir(), "cydo-claude-inspect-"));
  const server = spawn(process.execPath, [mock], {
    env: { ...process.env, MOCK_API_PORT: "0" },
    stdio: ["ignore", "pipe", "inherit"],
  });
  const serverExited = once(server, "exit");
  const lines = createInterface({ input: server.stdout });
  const deadline = setTimeout(() => server.kill(), 10_000);
  try {
    let baseURL;
    for await (const line of lines) {
      const match = /listening on (http:\/\/127\.0\.0\.1:\d+)/.exec(line);
      if (match) {
        baseURL = match[1];
        break;
      }
    }
    clearTimeout(deadline);
    if (!baseURL)
      throw Error("Mock API did not announce its listening address");
    const requests = [
      "initialize",
      "get_binary_version",
      "rewind_conversation",
    ].map((subtype, index) => ({
      type: "control_request",
      request_id: String(index),
      request: { subtype },
    }));
    const prompt = {
      type: "user",
      message: {
        role: "user",
        content: "run detached command sleep 0.2 && echo finished",
      },
      parent_tool_use_id: null,
    };
    const stdin = [...requests, prompt]
      .map((frame) => JSON.stringify(frame) + "\n")
      .join("");
    const run = spawnSync(
      binary,
      [
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--session-mirror",
        "--permission-mode",
        "acceptEdits",
        "--allowedTools",
        "Bash",
      ],
      {
        cwd: home,
        env: {
          PATH: process.env.PATH,
          HOME: home,
          CLAUDE_CONFIG_DIR: home,
          ANTHROPIC_API_KEY: "test-key",
          ANTHROPIC_BASE_URL: baseURL,
          CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
        },
        input: stdin,
        timeout: 30_000,
      }
    );
    if (run.error) throw run.error;
    if (run.status !== 0)
      throw Error(`Claude exited with status ${run.status}: ${run.stderr}`);
    const inventory = observeProtocol([{ stdin, stdout: run.stdout }]);
    if (inventory.diagnostics.length)
      throw Error(inventory.diagnostics.join("\n"));
    console.log(JSON.stringify(inventory, null, 2));
  } finally {
    clearTimeout(deadline);
    server.kill();
    await serverExited;
    rmSync(home, { recursive: true, force: true });
  }
}

const args = process.argv.slice(2);
if (args.length === 3 && args[0] === "--diff") {
  diff(...args.slice(1).map((path) => JSON.parse(readFileSync(path, "utf8"))));
} else if (args.length === 1) {
  await capture(resolve(args[0]));
} else {
  throw Error(
    "Usage: node capture.mjs BINARY | node capture.mjs --diff OLD NEW"
  );
}
