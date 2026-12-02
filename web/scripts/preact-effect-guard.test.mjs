import { spawn } from "node:child_process";
import { once } from "node:events";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";

const passed = (title) =>
  expect.objectContaining({ title, status: "passed", failureMessages: [] });

const escaped = (
  title,
  { deliveryFailed = false, callbackSkip = false } = {},
) =>
  expect.objectContaining({
    title,
    status: "failed",
    failureMessages: [
      ...(callbackSkip
        ? [
            expect.stringContaining(
              "Cannot skip a row with a recorded Preact effect violation",
            ),
          ]
        : []),
      expect.stringMatching(
        new RegExp(
          (deliveryFailed ? "first effect threw[\\s\\S]*" : "") +
            `outside act in "Preact effect guard > ${title}" .* by LateEffect:` +
            (deliveryFailed ? " 2 call\\(s\\)" : ""),
        ),
      ),
    ],
  });

const failed = (title, diagnostic) =>
  expect.objectContaining({
    title,
    status: "failed",
    failureMessages: [expect.stringContaining(diagnostic)],
  });

const fixture = (name, assertionResults, message = "") =>
  expect.objectContaining({
    name: expect.stringMatching(
      new RegExp(`/preactEffectGuard\\.${name}\\.fixture\\.tsx?$`),
    ),
    message,
    assertionResults,
  });

it("reports escaped and pending Preact effects on the rows that schedule them", async ({
  signal,
}) => {
  const tempDir = mkdtempSync(
    join(tmpdir(), "cydo-vitest-preact-effect-guard-"),
  );
  try {
    const reportPath = join(tempDir, "report.json");
    const require = createRequire(import.meta.url);
    const vitest = join(
      dirname(require.resolve("vitest/package.json")),
      "vitest.mjs",
    );
    const child = spawn(
      process.execPath,
      [
        vitest,
        "run",
        "--config=src/test-support/fixtures/preactEffectGuard.config.ts",
        "--maxWorkers=1",
        "--reporter=default",
        "--reporter=json",
        `--outputFile.json=${reportPath}`,
      ],
      {
        cwd: fileURLToPath(new URL("..", import.meta.url)),
        detached: true,
        stdio: ["ignore", "pipe", "pipe"],
      },
    );

    let output = "";
    for (const stream of [child.stdout, child.stderr]) {
      stream.setEncoding("utf8").on("data", (chunk) => {
        output += chunk;
      });
    }
    try {
      const [status] = await once(child, "close", { signal });
      expect(status, output).toBe(1);
    } finally {
      if (child.pid !== undefined) {
        try {
          process.kill(-child.pid, "SIGKILL");
        } catch (error) {
          if (error.code !== "ESRCH") throw error;
        }
      }
    }

    expect(output).not.toMatch(/Unhandled|cancelAnimationFrame is not defined/);
    const report = JSON.parse(readFileSync(reportPath, "utf8"));
    expect(report.testResults, output).toEqual([
      fixture("concurrent", [
        ...[
          "rejects a concurrent row before its body",
          "rejects a sequential row in a concurrent suite",
        ].map((title) =>
          failed(title, "Preact effect guard requires sequential tests"),
        ),
      ]),
      fixture("escape", [
        escaped("escapes act"),
        passed("act-owned"),
        escaped("escapes act under fake timers"),
        passed("act-owned under fake timers"),
        escaped("escapes act in onTestFinished"),
        escaped("records an escape in an expected failure"),
        escaped("records an escape from the first attempt"),
        escaped("records an escape before a dynamic skip"),
        escaped("keeps an escape when a failure callback skips", {
          callbackSkip: true,
        }),
        escaped("recovers from a delivery failure at teardown", {
          deliveryFailed: true,
        }),
        escaped("recovers from a delivery failure on a real timer", {
          deliveryFailed: true,
        }),
        passed("clean row after an escape"),
      ]),
      fixture("isolation", [
        passed("runs a clean act-owned row in a later file"),
      ]),
      fixture(
        "suiteScope",
        [
          expect.objectContaining({
            title: "fails its own escape behind a pending suite flush",
            status: "failed",
            failureMessages: [
              expect.stringMatching(
                /^(?![\s\S]*\bSuiteEffect\b)[\s\S]*outside act in "pending suite flush > fails its own escape behind a pending suite flush" .* by RowEffect:/,
              ),
            ],
          }),
          passed("starts with the suite flush delivered"),
        ],
        expect.stringMatching(
          /outside act in "file scope".* by SuiteEffect:[\s\S]*outside act in "file scope".* by SuiteFollowOn:/,
        ),
      ),
    ]);
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
});
