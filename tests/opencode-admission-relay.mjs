import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { createServer, request } from "node:http";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { setTimeout as delay } from "node:timers/promises";

const [executable, directory, promptMarker, holdMode, ...args] =
  process.argv.slice(2);
const child = spawn(executable, args, {
  stdio: ["inherit", "pipe", "inherit"],
});
child.on("exit", (code) => process.exit(code ?? 1));
process.on("SIGTERM", () => child.kill("SIGTERM"));
const lines = createInterface({ input: child.stdout });
const [readiness] = await once(lines, "line");
lines.on("line", (line) => process.stdout.write(line + "\n"));
const { url } = JSON.parse(readiness);

let heldSession;
let completedTurns = 0;
const savedHistoryChild = join(directory, "history-child-id");
const rediscoveredChild =
  holdMode === "history" && existsSync(savedHistoryChild)
    ? readFileSync(savedHistoryChild, "utf8")
    : undefined;
let historyChild;
let liveChild;
let historyTaken = false;

function publishMarker(path, value) {
  const temporary = `${path}.tmp`;
  writeFileSync(temporary, value);
  renameSync(temporary, path);
}

function countTerminal(event) {
  if (
    event.type === "session.execution.succeeded" &&
    event.data.sessionID === heldSession
  ) {
    publishMarker(
      join(directory, "admission-completed-turns"),
      String(++completedTurns),
    );
  }
}

const relay = createServer(async (req, res) => {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const body = Buffer.concat(chunks);
  const holdPrompt =
    req.method === "POST" &&
    req.url.endsWith("/prompt") &&
    JSON.parse(body.toString()).text.includes(promptMarker);
  if (holdPrompt)
    heldSession =
      holdMode === "child-sse" ? liveChild : req.url.split("/").at(-2);
  const holdHistory =
    holdMode === "history" &&
    !historyTaken &&
    rediscoveredChild &&
    req.method === "GET" &&
    req.url.startsWith(`/api/session/${rediscoveredChild}/message?`) &&
    new URL(req.url, url).searchParams.get("order") === "asc";
  if (holdHistory) historyTaken = true;
  const upstream = request(
    new URL(req.url, url),
    {
      method: req.method,
      headers: req.headers,
    },
    async (response) => {
      if (holdPrompt && holdMode === "admission") {
        publishMarker(
          join(directory, "admission-upstream"),
          String(response.statusCode),
        );
        while (
          !res.destroyed &&
          !existsSync(join(directory, "admission-release"))
        )
          await delay(15);
        if (res.destroyed) return;
      }
      if (holdHistory) {
        publishMarker(
          join(directory, "history-held"),
          String(response.statusCode),
        );
        while (
          !res.destroyed &&
          !existsSync(join(directory, "admission-release"))
        )
          await delay(15);
        if (res.destroyed) return;
      }
      if (
        (holdMode === "sse" ||
          holdMode === "child-sse" ||
          holdMode === "echo") &&
        response.headers["content-type"]?.startsWith("text/event-stream")
      ) {
        // Hold the marked submission's echo or execution without delaying HTTP.
        res.writeHead(response.statusCode, response.headers);
        res.flushHeaders();
        const lines = createInterface({ input: response });
        const release = join(directory, "admission-release");
        let buffered = "";
        let holding = false;
        lines.on("line", (line) => {
          if (line.startsWith("data:")) {
            const event = JSON.parse(line.slice("data:".length));
            if (
              holdMode === "child-sse" &&
              event.type === "session.created" &&
              event.data.parentID
            )
              liveChild = event.data.sessionID;
            if (
              !holding &&
              !existsSync(release) &&
              event.data.sessionID === heldSession &&
              (((holdMode === "sse" || holdMode === "child-sse") &&
                event.type === "session.execution.started") ||
                (holdMode === "echo" &&
                  event.type === "session.inbox.enqueued" &&
                  event.data.item.payload.text?.includes(promptMarker)))
            ) {
              holding = true;
              writeFileSync(join(directory, "execution-held"), "");
              void (async () => {
                while (!res.destroyed && !existsSync(release)) await delay(15);
                if (res.destroyed) return;
                holding = false;
                res.write(buffered);
                buffered = "";
              })();
            }
            if (holding) countTerminal(event);
          }
          if (holding) buffered += line + "\n";
          else if (!res.destroyed) res.write(line + "\n");
        });
        lines.on("error", (error) => {
          if (!res.destroyed) res.destroy(error);
        });
        lines.on("close", () => {
          if (!res.destroyed) res.end();
        });
        return;
      }
      if (
        holdMode === "sse" &&
        req.method === "GET" &&
        req.url.includes("/message?") &&
        req.url.includes("order=desc")
      ) {
        res.on("finish", () =>
          publishMarker(
            join(directory, "eof-snapshot"),
            String(response.statusCode),
          ),
        );
      }
      // Observe the native terminals so the test can release its shell and
      // receipt in order. The event stream is forwarded byte for byte.
      if (response.headers["content-type"]?.startsWith("text/event-stream")) {
        const events = createInterface({ input: response });
        // Closing the downstream subscription aborts the upstream SSE body.
        events.on("error", (error) => {
          if (!res.destroyed) res.destroy(error);
        });
        events.on("line", (line) => {
          if (!line.startsWith("data:")) return;
          const event = JSON.parse(line.slice("data:".length));
          if (holdMode === "history" && !rediscoveredChild) {
            if (event.type === "session.created" && event.data.parentID)
              historyChild ??= event.data.sessionID;
            if (
              event.type === "session.execution.succeeded" &&
              event.data.sessionID === historyChild
            )
              publishMarker(savedHistoryChild, historyChild);
          }
          countTerminal(event);
        });
      }
      res.writeHead(response.statusCode, response.headers);
      response.pipe(res);
    },
  );
  upstream.on("error", (error) => res.destroy(error));
  res.on("close", () => upstream.destroy());
  upstream.end(body);
});
relay.listen(0, "127.0.0.1");
await once(relay, "listening");
process.stdout.write(
  JSON.stringify({
    ...JSON.parse(readiness),
    url: `http://127.0.0.1:${relay.address().port}`,
  }) + "\n",
);
