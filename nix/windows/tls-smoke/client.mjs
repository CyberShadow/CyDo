import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { get } from "node:https";
import { createInterface } from "node:readline";

const [serverExe, pfx] = process.argv.slice(2);
const signal = AbortSignal.timeout(20_000);
const server = spawn(serverExe, ["serve", pfx], { stdio: ["ignore", "pipe", "inherit"] });
const exited = once(server, "exit", { signal: AbortSignal.timeout(32_000) });
const lines = createInterface({ input: server.stdout });
try {
  const port = await Promise.race([
    once(lines, "line", { signal }).then(([line]) => {
      assert.match(line, /^\d+$/);
      return Number(line);
    }),
    exited.then(([code]) => {
      throw new Error(`TLS server exited before listening (code ${code})`);
    }),
  ]);

  const request = get({
    hostname: "127.0.0.1",
    port,
    path: "/probe",
    rejectUnauthorized: true,
    headers: { Connection: "close" },
    signal,
  });
  const [response] = await once(request, "response");
  assert.equal(response.socket.authorized, true);
  assert.equal(response.statusCode, 200);
  response.setEncoding("utf8");
  let body = "";
  for await (const chunk of response) body += chunk;
  assert.equal(body, "CyDo TLS smoke");
  const [code, exitSignal] = await exited;
  assert.deepEqual([code, exitSignal], [0, null], "TLS server must exit normally");
  console.log(`Verified HTTPS GET /probe on 127.0.0.1:${port}: HTTP 200, body "${body}"`);
} finally {
  lines.close();
}
