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
  const delayedPrefix = process.env.CYDO_DELAYED_START_PREFIX;
  if (!delayedPrefix) throw new Error("Missing CYDO_DELAYED_START_PREFIX");

  const interruptCompaction = process.env.CYDO_INTERRUPT_COMPACTION === "1";
  const compactionGate = "/tmp/cydo-backend/compaction-gated";
  let beforeInterrupt = [];
  let gatingCompaction = false;
  let interrupted = false;
  let carrierRequestId;
  let carrierThreadId;
  let carrierTurnId;
  let earlyCarrierReply;
  let held;
  let delayedId;
  const completed = new Set();

  function forwardHeld() {
    if (held && completed.has(carrierTurnId)) {
      codex.stdin.write(held + "\n");
      held = undefined;
    }
  }
  const requests = createInterface({ input: process.stdin });
  const responses = createInterface({ input: codex.stdout });

  requests.on("line", async (line) => {
    const frame = JSON.parse(line);
    const input = frame.params?.input?.[0]?.text;
    if (
      interruptCompaction &&
      frame.method === "turn/interrupt" &&
      frame.params.threadId === carrierThreadId &&
      frame.params.turnId === "" &&
      !interrupted
    ) {
      if (!gatingCompaction) throw new Error("Missing compaction gate");
      interrupted = true;
      codex.stdin.write(line + "\n");
      for (const buffered of beforeInterrupt) process.stdout.write(buffered + "\n");
      beforeInterrupt = [];
      return;
    }
    if (frame.method !== "turn/start") {
      codex.stdin.write(line + "\n");
      return;
    }
    if (input === "hold turn for rejected steer") {
      carrierRequestId = frame.id;
      carrierThreadId = frame.params.threadId;
    }
    if (!input?.startsWith(delayedPrefix) || delayedId !== undefined) {
      codex.stdin.write(line + "\n");
      return;
    }

    delayedId = frame.id;
    held = line;
    forwardHeld();
    if (interrupted) return;
    const release = await fetch(
      "http://127.0.0.1:9000/api/release-rejected-steer-carrier",
      { method: "POST" },
    );
    if (!release.ok) throw new Error("The mock did not accept the carrier release");
  });
  requests.on("close", () => codex.stdin.end());

  responses.on("line", (line) => {
    const frame = JSON.parse(line);
    if (carrierRequestId !== undefined && frame.id === carrierRequestId) {
      const turnId = frame.result?.turn?.id;
      if (!turnId || (carrierTurnId && carrierTurnId !== turnId))
        throw new Error(`Unexpected carrier reply: ${line}`);
      // Exercise compaction gating without relying on the carrier's RPC reply.
      if (interruptCompaction && !gatingCompaction) {
        earlyCarrierReply = line;
        return;
      }
      carrierTurnId = turnId;
      if (interruptCompaction) {
        process.stdout.write(line + "\n");
        return;
      }
    }
    if (delayedId !== undefined && frame.id === delayedId) {
      const freshId = frame.result?.turn?.id;
      if (!freshId || freshId === carrierTurnId)
        throw new Error(`Expected a fresh turn after carrier completion: ${line}`);
    }
    if (
      interruptCompaction &&
      !interrupted &&
      carrierRequestId !== undefined &&
      frame.method === "item/started" &&
      frame.params.threadId === carrierThreadId &&
      frame.params.item.type === "contextCompaction"
    ) {
      carrierTurnId = frame.params.turnId;
      gatingCompaction = true;
      if (earlyCarrierReply) {
        process.stdout.write(earlyCarrierReply + "\n");
        earlyCarrierReply = undefined;
      }
    }
    if (gatingCompaction && !interrupted) {
      beforeInterrupt.push(line);
      // Codex drops a prompt it has not recorded when an interrupt lands, and
      // records the carrier only after compaction finishes.
      if (
        frame.method === "item/completed" &&
        frame.params.turnId === carrierTurnId &&
        frame.params.item.type === "userMessage"
      )
        writeFileSync(compactionGate, "ready");
      return;
    }
    if (
      interruptCompaction &&
      frame.method === "turn/completed" &&
      frame.params.turn.id === carrierTurnId &&
      frame.params.turn.status !== "interrupted"
    ) {
      throw new Error(`The carrier did not interrupt: ${line}`);
    }
    process.stdout.write(line + "\n");
    if (frame.method === "turn/completed") completed.add(frame.params.turn.id);
    forwardHeld();
  });
}
