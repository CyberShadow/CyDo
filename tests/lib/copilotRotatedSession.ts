import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, readFileSync, watch } from "node:fs";
import { join } from "node:path";
import type { Readable } from "node:stream";
import { hangTimeout } from "../../web/src/test-support/hangTimeout";

type SessionEvent = { type: string; data: { content?: string } };
type RpcFrame = {
  id?: number;
  method?: string;
  params?: { event: SessionEvent };
  error?: unknown;
  result?: unknown;
};

async function* readFrames(stdout: Readable) {
  let buffer = Buffer.alloc(0);
  for await (const chunk of stdout as AsyncIterable<Buffer>) {
    buffer = Buffer.concat([buffer, chunk]);
    for (;;) {
      const separator = buffer.indexOf("\r\n\r\n");
      if (separator === -1) break;
      const header = /^Content-Length: (\d+)$/i.exec(
        buffer.toString("ascii", 0, separator),
      );
      assert.ok(header, "expected a Copilot Content-Length header");
      const start = separator + 4;
      const end = start + Number(header[1]);
      if (buffer.length < end) break;
      const frame = JSON.parse(buffer.toString("utf8", start, end)) as RpcFrame;
      buffer = buffer.subarray(end);
      yield frame;
    }
  }
}

export const rotatedTurns = ["001", "002", "003"].map((number) => ({
  marker: `turn ${number}`,
  reply: `rotated-history-reply-${number}`,
}));

export async function provisionCopilotRotatedSession(
  profile: string,
  projectPath: string,
  workerHome: string,
) {
  const child = spawn(
    "copilot",
    ["--headless", "--no-auto-update", "--stdio"],
    {
      cwd: projectPath,
      env: {
        ...process.env,
        HOME: workerHome,
        XDG_CONFIG_HOME: join(workerHome, ".config"),
        COPILOT_HOME: profile,
        // In Copilot 1.0.123, 4096 bytes is crossed on turn one, when the
        // CLI logs that it deferred rotation because the replay prefix
        // cannot amortize its retained copies. Let the first two turns
        // build a compacted prefix before crossing the threshold on turn three.
        COPILOT_SESSION_EVENT_LOG_ROTATION_BYTES: "115000",
        SSL_CERT_FILE: process.env.CYDO_TEST_COPILOT_CA,
      },
      stdio: ["pipe", "pipe", "inherit"],
      timeout: hangTimeout,
    },
  );
  const exited = once(child, "close");
  const frames = readFrames(child.stdout);
  const events: SessionEvent[] = [];
  let serial = 0;

  function write(frame: Record<string, unknown>) {
    const body = JSON.stringify({ jsonrpc: "2.0", ...frame });
    child.stdin.write(
      `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`,
    );
  }

  async function nextFrame() {
    const next = await frames.next();
    assert.ok(!next.done, "Copilot stdout closed");
    const frame = next.value;
    if (frame.method === "session.event") events.push(frame.params!.event);
    if (frame.method === "permission.request") {
      write({
        id: frame.id,
        result: { kind: "denied-interactively-by-user" },
      });
    }
    return frame;
  }

  async function call<Result>(method: string, params: Record<string, unknown>) {
    const id = ++serial;
    write({ id, method, params });
    for (;;) {
      const frame = await nextFrame();
      if (frame.id !== id || frame.method) continue;
      assert.equal(
        frame.error,
        undefined,
        `${method}: ${JSON.stringify(frame.error)}`,
      );
      return frame.result as Result;
    }
  }

  let journal: string;
  try {
    await once(child, "spawn");
    const ping = await call<{ protocolVersion: number }>("ping", {
      message: "rotated-history",
    });
    assert.equal(ping.protocolVersion, 4);
    const { sessionId } = await call<{ sessionId: string }>("session.create", {
      workingDirectory: projectPath,
      clientName: "cydo",
      model: "claude-opus-4.6",
      streaming: true,
      requestPermission: true,
      tools: [],
    });
    journal = join(profile, "session-state", sessionId);

    const archiveName = "events.1.jsonl";
    const archivePath = join(journal, archiveName);
    const headPath = join(journal, "events.jsonl");

    for (const [index, { marker, reply }] of rotatedTurns.entries()) {
      events.length = 0;
      const prompt = `${marker} ${"filler words ".repeat(1_000)}reply with "${reply}"`;
      await call("session.send", { sessionId, prompt });
      while (!events.some((event) => event.type === "session.idle")) {
        await nextFrame();
      }
      assert.ok(
        events.some(
          (event) =>
            event.type === "assistant.message" && event.data.content === reply,
        ),
        `expected reply for ${marker}`,
      );
      if (index < rotatedTurns.length - 1) {
        const result = await call<{ success: boolean }>(
          "session.history.compact",
          {
            sessionId,
            trigger: "manual",
          },
        );
        assert.ok(result.success, JSON.stringify(result));
      }
    }
    // The CLI can emit idle before both journal files have been published.
    const changes = watch(journal);
    try {
      await Promise.race([
        new Promise<void>((resolve, reject) => {
          function check() {
            try {
              const head = readFileSync(headPath, "utf8");
              const newline = head.indexOf("\n");
              if (newline === -1) return;
              const first = JSON.parse(head.slice(0, newline));
              if (
                first.type === "session.journal_link" &&
                first.data.previousFile === archiveName &&
                existsSync(archivePath)
              ) {
                resolve();
              }
            } catch (error) {
              if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
                reject(error);
              }
            }
          }
          changes.on("error", reject);
          changes.on("change", check);
          check();
        }),
        exited.then(() => {
          throw new Error(
            "Copilot exited before publishing the rotated journal",
          );
        }),
      ]);
    } finally {
      changes.close();
    }
  } finally {
    child.stdin.end();
    const [code, signal] = await exited;
    assert.equal(code, 0, `Copilot exited with ${code}/${signal}`);
  }

  const archive = readFileSync(join(journal, "events.1.jsonl"), "utf8")
    .trimEnd()
    .split("\n");
  const head = readFileSync(join(journal, "events.jsonl"), "utf8")
    .trimEnd()
    .split("\n");
  assert.equal(JSON.parse(head[0]!).type, "session.journal_link");
  console.log(
    `Copilot rotated journal: archive=${archive.length} records, head=${head.length} records`,
  );
}
