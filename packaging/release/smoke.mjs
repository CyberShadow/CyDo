import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { lstat, mkdir, readFile, readlink } from "node:fs/promises";
import { get } from "node:http";
import { join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { text } from "node:stream/consumers";
import { setTimeout as delay } from "node:timers/promises";

const [directoryArg] = process.argv.slice(2);
assert.equal(process.argv.length, 3, "Usage: node smoke.mjs <unpacked cydo directory>");
const directory = resolve(directoryArg);
const binary = join(directory, "cydo");
const runtimeHome = resolve("runtime-home");
const runtimePath = "/tmp/home";
const options = { env: { PATH: process.env.PATH } };

const direct = (...args) => [
  "bwrap",
  "--unshare-pid",
  "--as-pid-1",
  ...(args[0] === "server" ? ["--info-fd", "3"] : []),
  "--die-with-parent",
  "--tmpfs", "/",
  "--proc", "/proc",
  "--dev", "/dev",
  "--tmpfs", "/tmp",
  "--ro-bind", directory, directory,
  "--bind", runtimeHome, runtimePath,
  "--chdir", "/tmp",
  "--setenv", "PATH", "/bin",
  "--setenv", "HOME", runtimePath,
  "--setenv", "XDG_RUNTIME_DIR", runtimePath,
  binary,
  ...args,
];

async function withChild(file, args, options, run) {
  const child = spawn(file, args, { ...options, detached: true });
  const closed = new Promise((resolve) =>
    child.once("close", (...status) => resolve(status))
  );
  const spawned = once(child, "spawn");
  let stopping;
  const stop = () =>
    (stopping ??= (async () => {
      if (child.pid !== undefined) {
        try {
          process.kill(-child.pid, "SIGKILL");
        } catch (error) {
          if (error.code !== "ESRCH") throw error;
        }
      }
      await closed;
    })());
  try {
    await spawned;
    return await run(child, closed);
  } finally {
    await stop();
  }
}

async function exec(file, args, options) {
  return withChild(
    file,
    args,
    { ...options, stdio: ["ignore", "pipe", "pipe"] },
    async (child, closed) => {
      const output = Promise.all([
        text(child.stdout),
        text(child.stderr),
        closed,
      ]);
      const result = await Promise.race([
        output,
        delay(60_000, null, { ref: false }),
      ]);
      assert.ok(result, `Command timed out: ${[file, ...args].join(" ")}`);
      const [stdout, stderr, [code, signal]] = result;
      if (code !== 0) {
        throw Object.assign(
          new Error(
            `Command failed (${signal ?? code}): ${[file, ...args].join(
              " "
            )}\n${stderr}`
          ),
          { code, stderr }
        );
      }
      return { stdout, stderr };
    }
  );
}

async function withServer(run) {
  const [file, ...args] = direct("server");
  const childOptions = {
    ...options,
    stdio: ["ignore", 2, 2, "pipe"],
    env: {
      ...options.env,
      CYDO_LISTEN_ADDRESS: "127.0.0.1",
      CYDO_AUTH: "disabled",
    },
  };
  const url = "http://127.0.0.1:3940";
  await withChild(file, args, childOptions, async (child) => {
    for (let attempt = 0; ; attempt++) {
      const response = await fetch(url, {
        signal: AbortSignal.timeout(1_000),
      }).catch(() => undefined);
      if (response) {
        assert.equal(response.status, 200);
        const index = Buffer.from(await response.arrayBuffer());
        await run(child, url, index);
        break;
      }
      assert.equal(child.exitCode, null, "Server exited during startup");
      assert.equal(child.signalCode, null, "Server was killed during startup");
      assert.ok(attempt < 100, "Server did not start");
      await delay(100);
    }
  });
}


function webSocketExtensions(url) {
  return new Promise((resolve, reject) => {
    const request = get(new URL("/_/ws", url), {
      signal: AbortSignal.timeout(5_000),
      headers: {
        Connection: "Upgrade",
        Upgrade: "websocket",
        "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==",
        "Sec-WebSocket-Version": "13",
        "Sec-WebSocket-Extensions": "permessage-deflate",
      },
    });
    request.once("error", reject);
    request.once("response", (response) => {
      response.destroy();
      reject(new Error(`WebSocket upgrade returned HTTP ${response.statusCode}`));
    });
    request.once("upgrade", (response, socket) => {
      socket.destroy();
      resolve(response.headers["sec-websocket-extensions"]);
    });
  });
}

function runDirect(...args) {
  const [file, ...commandArgs] = direct(...args);
  return exec(file, commandArgs, options);
}

await mkdir(runtimeHome);
const help = await runDirect("--help");
assert.match(help.stdout + help.stderr, /Start the CyDo backend\./);
await runDirect("init");
await readFile(join(runtimeHome, ".config/cydo/config.yaml"));

const dist = join(directory, "web/dist");
await withServer(async (child, url, index) => {
  const { "child-pid": pid } = JSON.parse(await text(child.stdio[3]));
  assert.equal(await readlink(`/proc/${pid}/exe`), binary);
  const mountinfo = await readFile(`/proc/${pid}/mountinfo`, "utf8");
  const actual = mountinfo
    .trimEnd()
    .split("\n")
    .map((line) =>
      line
        .split(" ")[4]
        .replace(/\\([0-7]{3})/g, (_, octal) =>
          String.fromCharCode(parseInt(octal, 8))
        )
    );
  assert.deepEqual(
    actual.sort(),
    [
      "/",
      "/proc",
      "/dev",
      "/dev/full",
      "/dev/null",
      "/dev/pts",
      "/dev/random",
      "/dev/tty",
      "/dev/urandom",
      "/dev/zero",
      "/tmp",
      directory,
      runtimePath,
    ].sort(),
    "Unexpected mounts in the store-free jail"
  );
  await Promise.all(
    ["nix", "bin"].map((entry) =>
      assert.rejects(lstat(`/proc/${pid}/root/${entry}`), {
        code: "ENOENT",
      })
    )
  );
  assert.deepEqual(index, await readFile(join(dist, "index.html")));
  assert.equal(await webSocketExtensions(url), "permessage-deflate");
  const [, asset] = index
    .toString()
    .match(/<script[^>]+src="(\/_\/assets\/[^"]+\.js)"/);
  const response = await fetch(url + asset, {
    signal: AbortSignal.timeout(5_000),
  });
  assert.equal(response.status, 200);
  assert.deepEqual(
    Buffer.from(await response.arrayBuffer()),
    await readFile(join(dist, asset))
  );
});

const title = "release tarball smoke export";
const db = new DatabaseSync(join(runtimeHome, ".local/share/cydo/cydo.db"));
const { lastInsertRowid } = db
  .prepare("INSERT INTO tasks (title, status) VALUES (?, ?)")
  .run(title, "completed");
db.close();

await runDirect(
  "export-html",
  String(lastInsertRowid),
  "--output",
  join(runtimePath, "export.html"),
  "--project",
  "/tmp"
);
assert.ok(
  (await readFile(join(runtimeHome, "export.html"), "utf8")).includes(title)
);
