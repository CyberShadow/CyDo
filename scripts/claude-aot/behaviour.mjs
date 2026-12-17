import { spawn } from "node:child_process";
import {
  mkdir,
  readFile,
  readdir,
  readlink,
  rm,
  writeFile,
} from "node:fs/promises";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";
import { resolveInput } from "./lib/artifacts.mjs";
import { cacheRoot } from "./lib/cache.mjs";
import {
  align,
  journalRows,
  pairRows,
  project,
  sameSignature,
} from "./projection.mjs";
import { changes, code, setDiff, table } from "./lib/report.mjs";
import { deadlineMs, scenarios } from "./scenarios.mjs";

const mockPath = fileURLToPath(
  new URL("../../tests/mock-api/server.mjs", import.meta.url),
);
const mcpPath = fileURLToPath(new URL("./mcp-fixture.mjs", import.meta.url));
const runFailureExit = 42;

function capture(command, args, options, isolatePid) {
  const child = isolatePid
    ? spawn(
        "bwrap",
        [
          "--unshare-pid",
          "--dev-bind",
          "/",
          "/",
          "--die-with-parent",
          command,
          ...args,
        ],
        { ...options, detached: true },
      )
    : spawn(command, args, { ...options, detached: true });
  let stderr = "";
  let spawnError;
  child.stderr.setEncoding("utf8").on("data", (chunk) => {
    stderr += chunk;
  });
  child.on("error", (error) => {
    spawnError = error.code;
  });
  let stopped = false;
  const stop = () => {
    if (stopped || !child.pid) return;
    stopped = true;
    try {
      process.kill(-child.pid, "SIGKILL");
    } catch (error) {
      if (error.code !== "ESRCH") throw error;
    }
  };
  const abort = () => {
    stop();
    child.stdin?.destroy();
    child.stdout.destroy();
    child.stderr.destroy();
  };
  child.once("exit", stop);
  const done = new Promise((resolve) => {
    child.once("close", (code, signal) =>
      resolve({ code, signal, spawnError, stderr }),
    );
  });
  return { child, done, abort };
}

async function run(cli, scenario, dir, logNamespace, isolatePid) {
  const [HOME, CLAUDE_CONFIG_DIR, TMPDIR, cwd] = [
    "home",
    "cfg",
    "tmp",
    "project",
  ].map((name) => join(dir, name));
  await mkdir(dir, { mode: 0o700 });
  await Promise.all(
    [HOME, CLAUDE_CONFIG_DIR, TMPDIR, cwd].map((path) => mkdir(path)),
  );

  const mock = capture(
    process.execPath,
    [mockPath],
    {
      env: { PATH: process.env.PATH, MOCK_API_PORT: "0" },
      stdio: ["ignore", "pipe", "pipe"],
    },
    isolatePid,
  );
  const mockLines = [];
  const ready = new Promise((resolve) => {
    createInterface({ input: mock.child.stdout }).on("line", (line) => {
      mockLines.push(line);
      const endpoint = line.match(
        /Mock API server .* listening on (http:\/\/127\.0\.0\.1:\d+)$/,
      );
      if (endpoint) resolve(endpoint[1]);
    });
  });
  const frames = [];
  const stdout = [];
  let journal = [];
  const journalFiles = [];
  let cliRun;
  let outcome;
  let failure;
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    mock.abort();
    cliRun?.abort();
  }, deadlineMs);

  try {
    const endpoint = await Promise.race([
      ready,
      mock.done.then(() => undefined),
    ]);
    if (!endpoint) {
      failure = "mock exited before announcing its endpoint";
    } else {
      const args = [
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--permission-prompt-tool",
        "stdio",
        "--strict-mcp-config",
      ];
      if (scenario.mcp)
        args.push(
          "--mcp-config",
          JSON.stringify({
            mcpServers: {
              cydo: { command: process.execPath, args: [mcpPath] },
            },
          }),
        );
      cliRun = capture(
        cli.path,
        args,
        {
          cwd,
          env: {
            PATH: process.env.PATH,
            HOME,
            CLAUDE_CONFIG_DIR,
            TMPDIR,
            ANTHROPIC_BASE_URL: endpoint,
            ANTHROPIC_API_KEY: "test-key-mock",
            CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: "1",
            DISABLE_TELEMETRY: "1",
            DISABLE_AUTOUPDATER: "1",
          },
        },
        isolatePid,
      );
      const { child } = cliRun;
      const received = [];
      let terminal = false;
      const send = (frame) => {
        frames.push({ direction: "stdin", frame });
        child.stdin.write(JSON.stringify(frame) + "\n");
      };
      child.stdin.on("error", (error) => {
        failure ??= `CLI stdin error (${error.code})`;
      });
      createInterface({ input: child.stdout }).on("line", (line) => {
        stdout.push(line);
        let frame;
        try {
          frame = JSON.parse(line);
          if (!frame || typeof frame.type !== "string") throw new Error();
        } catch {
          failure ??= `malformed stdout frame at line ${stdout.length}`;
          cliRun.abort();
          return;
        }
        frames.push({ direction: "stdout", frame });
        received.push(frame);
        if (
          !terminal &&
          frame.type === "control_request" &&
          frame.request?.subtype === "can_use_tool"
        ) {
          const allow = scenario.tools?.includes(frame.request.tool_name);
          send({
            type: "control_response",
            response: {
              subtype: "success",
              request_id: frame.request_id,
              response: allow
                ? { behavior: "allow", updatedInput: frame.request.input }
                : { behavior: "deny", message: "Unexpected fixture tool" },
            },
          });
        }
        if (!terminal && scenario.terminal(received)) {
          terminal = true;
          child.stdin.end();
        }
      });
      const namespace =
        logNamespace && child.pid
          ? readlink(`/proc/${child.pid}/ns/net`).then(
              (value) => logNamespace(child.pid, value),
              (error) => {
                failure ??= `cannot read CLI network namespace (${error.code})`;
              },
            )
          : undefined;
      for (const frame of scenario.frames) send(frame);
      [outcome] = await Promise.all([cliRun.done, namespace]);
      if (outcome.spawnError)
        failure = `CLI spawn failed (${outcome.spawnError})`;
      else if (!failure && outcome.code !== 0)
        failure = `CLI exited with ${outcome.signal ?? outcome.code}`;
      if (!terminal) failure ??= "terminal events missing";
      if (scenario.marker && !scenario.hasMarker(received, scenario.marker))
        failure ??= `missing marker ${scenario.marker}`;
      failure ??= scenario.validate?.(frames);
    }
    const files = (await readdir(CLAUDE_CONFIG_DIR, { recursive: true }))
      .filter((name) => /^projects\/.*\.jsonl$/.test(name))
      .sort();
    for (const name of files) {
      const raw = await readFile(join(CLAUDE_CONFIG_DIR, name), "utf8");
      journalFiles.push({ name, raw });
    }
    try {
      journal = journalRows(journalFiles);
    } catch (error) {
      failure ??= `malformed journal row at line ${error.cause.line}`;
    }
    if (scenario.journal && !journal.length) failure ??= "missing journal";
    if (!scenario.journal && files.length) failure ??= "unexpected journal";
  } finally {
    clearTimeout(timer);
    mock.abort();
    cliRun?.abort();
    await cliRun?.done;
    const mockOutcome = await mock.done;
    if (timedOut) failure = `deadline exceeded (${deadlineMs / 1000} s)`;
    await Promise.all(
      [HOME, CLAUDE_CONFIG_DIR, TMPDIR, cwd].map((path) =>
        rm(path, { recursive: true, force: true }),
      ),
    );
    await writeFile(
      join(dir, "capture.json"),
      JSON.stringify(
        {
          frames,
          stdout,
          journalFiles,
          mockLines,
          mockOutcome,
          outcome,
          failure,
        },
        null,
        2,
      ) + "\n",
      { mode: 0o600 },
    );
  }

  return failure ? { failure } : { frames, journal };
}

function surfaceReport(surface, repeats) {
  const signatures = new Map();
  const runs = repeats.map((side) =>
    side.map((run) =>
      run[surface].map((row, index) => {
        const signature = JSON.stringify(row);
        signatures.set(signature, row);
        return { index, row, signature };
      }),
    ),
  );
  const counts = runs.map((side) =>
    side.map((run) => {
      const tally = new Map();
      for (const { signature } of run)
        tally.set(signature, (tally.get(signature) ?? 0) + 1);
      return tally;
    }),
  );
  const countsFor = (signature) =>
    counts.map((side) => side.map((tally) => tally.get(signature) ?? 0));
  const unstable = new Set(
    [...signatures.keys()].filter((signature) =>
      countsFor(signature).some((side) => new Set(side).size > 1),
    ),
  );
  const stable = (run) =>
    run.filter(({ signature }) => !unstable.has(signature));
  let previousSize;
  do {
    previousSize = unstable.size;
    for (const side of runs) {
      const filtered = side.map(stable);
      for (let i = 0; i < filtered.length; i++) {
        for (let j = i + 1; j < filtered.length; j++) {
          for (const [before, after] of align(
            filtered[i],
            filtered[j],
            sameSignature,
          )) {
            if (!before || !after) unstable.add((before ?? after).signature);
          }
        }
      }
    }
  } while (unstable.size !== previousSize);

  const diff = [];
  function describe(before, after, label) {
    const kind = (before ?? after).kind;
    const fields = ["keys", "values"].flatMap((field) => {
      const delta = setDiff(new Set(before?.[field]), new Set(after?.[field]));
      return delta.added.length || delta.removed.length
        ? [`**${field}**\n\n${changes(delta)}`]
        : [];
    });
    if (!before || !after || fields.length)
      diff.push([`#### ${kind} (${label})`, ...fields].join("\n\n"));
  }
  const [oldRows, newRows] = runs.map(([first]) => stable(first));
  for (const [before, after] of pairRows(oldRows, newRows)) {
    const label = `old ${before ? before.index + 1 : "–"}, new ${after ? after.index + 1 : "–"}`;
    describe(before?.row, after?.row, label);
  }

  const appendix = [];
  for (const signature of unstable) {
    const row = signatures.get(signature);
    const [old, newer] = countsFor(signature);
    if (old.every((count) => count === 0) && newer.every((count) => count > 0))
      describe(undefined, row, "added, order unstable");
    if (newer.every((count) => count === 0) && old.every((count) => count > 0))
      describe(row, undefined, "removed, order unstable");
    appendix.push([old.join(", "), newer.join(", "), code(row)]);
  }
  return [
    `### ${surface}`,
    ...(diff.length ? diff : ["No stable changes."]),
    ...(appendix.length
      ? [
          "**Unstable signatures**",
          table(
            ["Old repeat counts", "New repeat counts", "Signature"],
            appendix,
          ),
        ]
      : []),
  ].join("\n\n");
}

export async function runBehaviour(
  clis,
  names,
  repeat,
  out,
  parentNamespace,
  verbose,
  isolatePid,
) {
  const label = clis.map(({ label }) => label.replaceAll(" ", "-")).join("-");
  const id = `${new Date().toISOString().replaceAll(":", "")}-${label}`;
  const runs = join(cacheRoot, "runs");
  await mkdir(runs, { recursive: true, mode: 0o700 });
  const root = join(runs, id);
  await mkdir(root, { mode: 0o700 });
  const report = [
    "# Claude CLI behaviour diff",
    table(
      ["Side", "CLI"],
      [
        ["Old", code(clis[0].label)],
        ["New", code(clis[1].label)],
      ],
    ),
    `Private captures: ${code(`<cache>/runs/${id}/`)}`,
    `Repeats per side: ${repeat}`,
  ];
  let logNamespace = verbose
    ? (pid, namespace) => {
        console.error(
          `CLI PID ${pid} network namespace ${namespace}; parent ${parentNamespace}`,
        );
        logNamespace = undefined;
      }
    : undefined;
  let failed = false;
  for (const name of names) {
    report.push(`## ${name}`);
    const repeats = [[], []];
    const failures = [];
    for (let index = 1; index <= repeat; index++) {
      for (const [side, cli] of clis.entries()) {
        const runLabel = `${side === 0 ? "old" : "new"}-${name}-${index}`;
        const result = await run(
          cli,
          scenarios[name],
          join(root, runLabel),
          logNamespace,
          isolatePid,
        );
        if (result.failure)
          failures.push(`- ${runLabel} run failure: ${result.failure}`);
        else repeats[side].push(project(result));
      }
    }
    if (failures.length) {
      failed = true;
      report.push(failures.join("\n"));
      continue;
    }
    report.push(surfaceReport("stream", repeats));
    if (scenarios[name].journal) report.push(surfaceReport("journal", repeats));
    const unclassified = [
      ...new Set(repeats.flat().flatMap((run) => run.unclassified)),
    ].sort();
    if (unclassified.length)
      report.push(
        [
          "### Unclassified containers (presence only)",
          ...unclassified.map((container) => `- ${code(container)}`),
        ].join("\n"),
      );
  }
  const markdown = report.join("\n\n") + "\n";
  if (out) await writeFile(out, markdown);
  else process.stdout.write(markdown);
  return failed;
}

export async function behaviourCommand(inputs, options) {
  const repeat = Number(options.repeat ?? 4);
  if (!Number.isSafeInteger(repeat) || repeat < 1)
    throw new Error("--repeat requires a positive integer");
  const names = [...new Set(options.scenario ?? Object.keys(scenarios))];
  for (const name of names) {
    if (!Object.hasOwn(scenarios, name))
      throw new Error(`unknown scenario: ${name}`);
  }
  const clis = await Promise.all(
    [...new Set(inputs)].map(async (input) => [
      input,
      await resolveInput(input),
    ]),
  );
  const resolved = new Map(clis);
  const namespace = options.verbose
    ? await readlink("/proc/self/ns/net")
    : undefined;
  const args = [
    inputs.map((input) => resolved.get(input)),
    names,
    repeat,
    options.out,
    namespace,
    options.verbose,
    !options["no-netns"],
  ];
  if (options["no-netns"]) {
    if (await runBehaviour(...args)) process.exitCode = 1;
    return;
  }
  const child = spawn(
    "bwrap",
    [
      "--unshare-net",
      "--dev-bind",
      "/",
      "/",
      "--die-with-parent",
      process.execPath,
      "--input-type=module",
      "-e",
      `import { runBehaviour } from ${JSON.stringify(import.meta.url)}; if (await runBehaviour(...JSON.parse(process.argv[1]))) process.exitCode = ${runFailureExit};`,
      JSON.stringify(args),
    ],
    { stdio: "inherit" },
  );
  await new Promise((resolve, reject) => {
    child.once("error", (error) =>
      reject(new Error(`bwrap: ${error.code}; retry with --no-netns`)),
    );
    child.once("close", (code, signal) => {
      if (code === runFailureExit) process.exitCode = 1;
      if (code === 0 || code === runFailureExit) resolve();
      else
        reject(
          new Error(
            `isolated behaviour runner exited with ${signal ?? code}; use --no-netns to check namespace setup`,
          ),
        );
    });
  });
}
