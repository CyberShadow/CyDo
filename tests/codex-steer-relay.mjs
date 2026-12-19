import { spawn } from "node:child_process";
import { writeFileSync } from "node:fs";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
const appServer = args.includes("app-server");
const codex = spawn(process.env.CYDO_REAL_CODEX_BIN, args, {
  stdio: appServer ? ["pipe", "pipe", "inherit"] : "inherit",
});
codex.on("exit", (code, signal) => {
  if (signal) process.kill(process.pid, signal);
  else process.exit(code);
});

if (appServer) {
  let steer;
  let firstSteerId;
  const requests = createInterface({ input: process.stdin });
  const responses = createInterface({ input: codex.stdout });

  requests.on("line", async (line) => {
    const frame = JSON.parse(line);
    if (frame.method !== "turn/steer" || firstSteerId !== undefined) {
      codex.stdin.write(line + "\n");
      return;
    }

    firstSteerId = frame.id;
    steer = { line, turnId: frame.params.expectedTurnId };
    const release = await fetch(
      "http://127.0.0.1:9000/api/release-rejected-steer-carrier",
      { method: "POST" },
    );
    if (!release.ok) throw new Error("The mock did not accept the carrier release");
  });
  requests.on("close", () => codex.stdin.end());

  responses.on("line", (line) => {
    const frame = JSON.parse(line);
    process.stdout.write(line + "\n", () => {
      const completed = process.env.CYDO_REJECTED_STEER_MARKER;
      if (completed && firstSteerId !== undefined && frame.id === firstSteerId) {
        if (frame.error?.message !== "no active turn to steer")
          throw new Error(`Expected Codex to refuse the delayed steer: ${line}`);
        writeFileSync(completed, "");
      }
    });
    if (
      frame.method === "turn/completed" &&
      steer &&
      frame.params.turn.id === steer.turnId
    ) {
      codex.stdin.write(steer.line + "\n");
      steer = undefined;
    }
  });
}
