import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { request } from "node:http";
import { join } from "node:path";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";
import { harnessTest } from "../lib/harness";

harnessTest("cydo stop exits cleanly with the backend", {}, async ({
  backend,
  client,
}) => {
  const pid = backend.pid;
  const stop = () => {
    const result = spawnSync(backend.executable, ["stop"], {
      cwd: backend.cwd,
      env: backend.env,
      encoding: "utf8",
      timeout: hangTimeout,
    });
    if (result.error) throw result.error;
    return result;
  };

  await client.waitForHistory();
  client.disconnect();
  const controlSocket = join(backend.env.XDG_RUNTIME_DIR!, "cydo", "control", "control.sock");
  assert.ok(existsSync(controlSocket), "Control socket must exist before cydo stop");
  const stopped = stop();
  assert.equal(stopped.status, 0, stopped.stderr);
  assert.ok(!existsSync(controlSocket), "Control socket still exists after cydo stop exited");

  // Observe the CLI-initiated exit before the fixture can send SIGTERM.
  await client.waitFor("backend process to exit", () => {
    try {
      process.kill(pid, 0);
      return false;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ESRCH") throw error;
      return true;
    }
  });
  // The fixture verifies the recorded exit code and signal.
  await backend.stop();

  const absent = stop();
  assert.equal(absent.status, 2, absent.stderr);
  assert.equal(absent.stderr.trimEnd(), "No CyDo backend is running.");
});

harnessTest("agent MCP socket rejects the shutdown route", {}, async ({
  backend,
}) => {
  const status = await new Promise<number | undefined>((resolve, reject) => {
    const req = request(
      {
        socketPath: join(backend.env.XDG_RUNTIME_DIR!, "cydo", "mcp.sock"),
        method: "POST",
        path: "/control/shutdown",
        signal: AbortSignal.timeout(hangTimeout),
      },
      (response) => {
        response.on("error", reject);
        response.on("end", () => resolve(response.statusCode));
        response.resume();
      },
    );
    req.on("error", reject);
    req.end();
  });
  assert.equal(status, 404);
});
