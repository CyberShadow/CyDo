import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { accessSync, constants, mkdtempSync } from "node:fs";
import {
  lstat,
  mkdir,
  readFile,
  readdir,
  readlink,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { createRequire } from "node:module";
import { constants as osConstants, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { text } from "node:stream/consumers";
import { setTimeout as delay } from "node:timers/promises";
import { readPackages, withRegistry } from "./registry.mjs";

const args = process.argv.slice(2);
const jail = args[0] === "--jail";
if (jail) args.shift();
assert.equal(
  args.length,
  1,
  "Usage: node smoke.mjs [--jail] <tarball directory>"
);

const platform = "cydo-linux-x64";
const activeGroups = new Set();
let shuttingDown = false;
let installedBinary;

for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    await Promise.all([...activeGroups].map((stop) => stop()));
    await rm(scratch, { recursive: true, force: true });
    process.exit(128 + osConstants.signals[signal]);
  });
}

// Create scratch synchronously so the handlers can always see its path.
const scratch = mkdtempSync(join(tmpdir(), "cydo-npm-smoke-"));
const prefix = join(scratch, "prefix");
const home = join(scratch, "home");
const npmBin = join(scratch, "npm-bin");
const env = { PATH: npmBin, HOME: home, XDG_RUNTIME_DIR: home };
const options = { cwd: scratch, env };

async function withChild(file, args, options, run) {
  assert.ok(!shuttingDown, "Smoke driver is shutting down");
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
  activeGroups.add(stop);
  try {
    await spawned;
    return await run(child, closed);
  } finally {
    await stop();
    activeGroups.delete(stop);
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

function findTool(name) {
  for (const directory of process.env.PATH.split(":")) {
    const file = resolve(directory, name);
    try {
      accessSync(file, constants.X_OK);
      return file;
    } catch (error) {
      if (
        error.code !== "ENOENT" &&
        error.code !== "EACCES" &&
        error.code !== "ENOTDIR"
      )
        throw error;
    }
  }
  assert.fail(`Cannot find ${name} on PATH`);
}

async function expectExit(file, args, code, pattern) {
  await assert.rejects(exec(file, args, options), (error) => {
    assert.equal(error.code, code, error.message);
    assert.match(error.stderr, pattern);
    return true;
  });
}

async function withServer(command, run, serverOptions = options) {
  const [file, ...args] = command("server");
  const childOptions = {
    stdio: ["ignore", 2, 2],
    ...serverOptions,
    env: {
      ...serverOptions.env,
      CYDO_LISTEN_ADDRESS: "127.0.0.1",
      CYDO_AUTH: "disabled",
    },
  };
  const url = "http://127.0.0.1:3940";
  await withChild(file, args, childOptions, async (child, closed) => {
    for (let attempt = 0; ; attempt++) {
      const response = await fetch(url, {
        signal: AbortSignal.timeout(1_000),
      }).catch(() => undefined);
      if (response) {
        assert.equal(response.status, 200);
        const index = Buffer.from(await response.arrayBuffer());
        await run(child, url, index, closed);
        break;
      }
      assert.equal(child.exitCode, null, "Server exited during startup");
      assert.equal(child.signalCode, null, "Server was killed during startup");
      assert.ok(attempt < 100, "Server did not start");
      await delay(100);
    }
  });
}

try {
  const packages = await readPackages(args[0]);
  await mkdir(home);
  await mkdir(npmBin);
  await symlink(process.execPath, join(npmBin, "node"));

  async function runNpm(tool, args, registry, name, installPrefix) {
    const state = join(scratch, name);
    await Promise.all([mkdir(state), mkdir(installPrefix)]);
    const userconfig = join(state, "userconfig");
    const globalconfig = join(state, "globalconfig");
    await Promise.all([writeFile(userconfig, ""), writeFile(globalconfig, "")]);
    return exec(
      findTool(tool),
      [
        "--prefix",
        installPrefix,
        "--userconfig",
        userconfig,
        "--globalconfig",
        globalconfig,
        "--registry",
        registry,
        "--cache",
        join(state, "cache"),
        "--script-shell",
        "/bin/sh",
        "--no-audit",
        "--no-fund",
        "--ignore-scripts",
        ...args,
      ],
      options
    );
  }

  const help = /Start the CyDo backend\./;
  await withRegistry(packages, async (registry) => {
    await runNpm("npm", ["i", "-g", "cydo"], registry, "install", prefix);
    const result = await runNpm(
      "npx",
      ["--yes", "cydo", "--help"],
      registry,
      "npx",
      join(scratch, "npx-prefix")
    );
    assert.match(result.stdout + result.stderr, help);
  });

  const launcher = join(prefix, "bin/cydo");
  const main = join(prefix, "lib/node_modules/cydo/launch.cjs");
  const binary = createRequire(main).resolve(`${platform}/cydo`);
  assert.ok(
    [
      join(prefix, "lib/node_modules/cydo/node_modules", platform, "cydo"),
      join(prefix, "lib/node_modules", platform, "cydo"),
    ].includes(binary),
    `Native executable resolved outside the expected npm locations: ${binary}`
  );
  const exportArgs = [
    "export-html",
    "999999",
    "--output",
    join(home, "export.html"),
    "--project",
    scratch,
  ];
  const directError = await exec(binary, exportArgs, options).then(
    () => assert.fail("Direct export unexpectedly succeeded"),
    (error) => error
  );
  assert.equal(directError.code, 1, directError.message);
  assert.match(directError.stderr, /no tasks found for the given IDs/);
  await assert.rejects(exec(launcher, exportArgs, options), (error) => {
    assert.equal(error.code, 1, error.message);
    assert.equal(error.stderr, directError.stderr);
    return true;
  });

  await withServer(
    (...args) => [launcher, ...args],
    async (child, _url, _index, exited) => {
      assert.equal(await readlink(`/proc/${child.pid}/exe`), binary);
      child.kill("SIGTERM");
      const result = await Promise.race([
        exited,
        delay(5_000, null, { ref: false }),
      ]);
      assert.deepEqual(result, [0, null], "Expected graceful SIGTERM shutdown");
    }
  );

  const missingPrefix = join(scratch, "missing-prefix");
  // npm 10 can still install a published optional dependency with --omit=optional.
  // A registry that returns 404 for the platform package exercises real resolution.
  await withRegistry(
    packages.filter(({ manifest }) => manifest.name !== platform),
    async (registry) => {
      await runNpm(
        "npm",
        ["i", "-g", "cydo"],
        registry,
        "missing",
        missingPrefix
      );
      await expectExit(
        join(missingPrefix, "bin/cydo"),
        ["--help"],
        1,
        /requires the cydo-linux-x64 optional package/
      );
    }
  );
  const preload = join(scratch, "old-node.cjs");
  await writeFile(preload, "delete process.execve;\n");
  await expectExit(
    process.execPath,
    ["--require", preload, main, "--help"],
    1,
    /requires Node\.js >= 22\.15\.0/
  );

  const runtimeHome = join(scratch, "runtime-home");
  await mkdir(runtimeHome);
  const runtimePath = jail ? "/tmp/home" : runtimeHome;
  const project = jail ? "/tmp" : scratch;
  const direct = (...args) =>
    jail
      ? [
          findTool("bwrap"),
          "--unshare-pid",
          "--as-pid-1",
          ...(args[0] === "server" ? ["--info-fd", "3"] : []),
          "--die-with-parent",
          "--tmpfs",
          "/",
          "--proc",
          "/proc",
          "--dev",
          "/dev",
          "--tmpfs",
          "/tmp",
          "--ro-bind",
          prefix,
          prefix,
          "--bind",
          runtimeHome,
          runtimePath,
          "--chdir",
          project,
          "--setenv",
          "PATH",
          "/bin",
          "--setenv",
          "HOME",
          runtimePath,
          "--setenv",
          "XDG_RUNTIME_DIR",
          runtimePath,
          binary,
          ...args,
        ]
      : [binary, ...args];
  const runtimeOptions = {
    ...options,
    env: { ...env, HOME: runtimeHome, XDG_RUNTIME_DIR: runtimeHome },
  };
  const runDirect = (...args) => {
    const [file, ...commandArgs] = direct(...args);
    return exec(file, commandArgs, runtimeOptions);
  };
  const directHelp = await runDirect("--help");
  assert.match(directHelp.stdout + directHelp.stderr, help);
  await runDirect("init");
  await readFile(join(runtimeHome, ".config/cydo/config.yaml"));

  const dist = join(dirname(binary), "web/dist");
  await withServer(
    direct,
    async (child, url, index) => {
      if (jail) {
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
            prefix,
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
      }
      assert.deepEqual(index, await readFile(join(dist, "index.html")));
      const [, asset] = index
        .toString()
        .match(/<script[^>]+src="(\/assets\/[^"]+\.js)"/);
      const response = await fetch(url + asset, {
        signal: AbortSignal.timeout(5_000),
      });
      assert.equal(response.status, 200);
      assert.deepEqual(
        Buffer.from(await response.arrayBuffer()),
        await readFile(join(dist, asset))
      );
    },
    jail
      ? { ...runtimeOptions, stdio: ["ignore", 2, 2, "pipe"] }
      : runtimeOptions
  );

  const title = "npm package smoke export";
  const db = new DatabaseSync(join(runtimeHome, ".local/share/cydo/cydo.db"));
  const { lastInsertRowid } = db
    .prepare("INSERT INTO tasks (title, status) VALUES (?, ?)")
    .run(title, "completed");
  db.close();

  const launcherOutput = join(runtimeHome, "launcher-export.html");
  await exec(
    launcher,
    [
      "export-html",
      String(lastInsertRowid),
      "--output",
      launcherOutput,
      "--project",
      scratch,
    ],
    runtimeOptions
  );
  assert.ok((await readFile(launcherOutput, "utf8")).includes(title));

  await runDirect(
    "export-html",
    String(lastInsertRowid),
    "--output",
    join(runtimePath, "export.html"),
    "--project",
    project
  );
  assert.ok(
    (await readFile(join(runtimeHome, "export.html"), "utf8")).includes(title)
  );
  if (jail) installedBinary = binary;
} catch (error) {
  if (!shuttingDown) throw error;
} finally {
  if (!shuttingDown) {
    // Only the successful Nix check needs the installed prefix for sandbox-init.
    if (installedBinary) {
      const entries = await readdir(scratch);
      await Promise.all(
        entries
          .filter((entry) => join(scratch, entry) !== prefix)
          .map((entry) =>
            rm(join(scratch, entry), { recursive: true, force: true })
          )
      );
    } else {
      await rm(scratch, { recursive: true, force: true });
    }
  }
}

if (!shuttingDown) {
  console.error(`npm smoke passed on Node ${process.version}`);
  if (installedBinary) console.log(installedBinary);
}
