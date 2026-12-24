// Stdio MCP server that elicits. No dependencies.
//
// Every tool result and every unsolicited request reports the client's reply
// exactly as the server received it, so tests assert on the server's view.
//
// Tools:
//   elicit {params, cancelWhen?, completeWhen?, finishWhen?}
//     sends elicitation/create with `params` verbatim and returns the reply.
//     An array of params opens multiple requests before waiting for replies.
//     The *When options are file paths: once one exists, the server withdraws
//     the request (cancelWhen), reports the link completed (completeWhen),
//     or finishes the tool while leaving the request open (finishWhen).
//   urlerror {elicitations}
//     fails the first call with error -32042, then succeeds.
// Env:
//   ELICIT_TRIGGER   file path: once it exists, send elicitation/create with
//                    its contents as params, outside any tool call
//   FIXTURE_LOG      JSONL file receiving the reply to each elicitation
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { createInterface } from "node:readline";

const send = (message) => {
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
};
const waiting = new Map();
let nextRequest = 0;
let urlCalls = 0;

const elicit = (params) => {
  const id = `elicit-${++nextRequest}`;
  const reply = new Promise((resolve) => waiting.set(id, resolve));
  send({ id, method: "elicitation/create", params });
  return { id, reply };
};

const record = (params, reply) => {
  if (process.env.FIXTURE_LOG)
    appendFileSync(
      process.env.FIXTURE_LOG,
      JSON.stringify({ message: params.message, reply }) + "\n",
    );
};

const when = (path, action) => {
  if (path === undefined) return;
  const timer = setInterval(() => {
    if (!existsSync(path)) return;
    clearInterval(timer);
    action();
  }, 25);
  timer.unref();
};

const text = (value) => ({
  content: [{ type: "text", text: JSON.stringify(value) }],
});

async function call(id, name, args) {
  if (name === "elicit") {
    if (Array.isArray(args.params)) {
      const replies = await Promise.all(
        args.params.map(async (params) => {
          const reply = await elicit(params).reply;
          record(params, reply);
          return reply;
        }),
      );
      send({ id, result: text(replies) });
      return;
    }
    const request = elicit(args.params);
    let finished = false;
    when(args.finishWhen, () => {
      finished = true;
      send({ id, result: text("finished with elicitation pending") });
    });
    when(args.cancelWhen, () => {
      finished = true;
      send({
        method: "notifications/cancelled",
        params: { requestId: request.id, reason: "fixture gave up" },
      });
      send({ id, result: text("withdrawn") });
    });
    when(args.completeWhen, () => {
      send({
        method: "notifications/elicitation/complete",
        params: { elicitationId: args.params.elicitationId },
      });
    });
    const reply = await request.reply;
    record(args.params, reply);
    if (!finished) send({ id, result: text(reply) });
  } else if (name === "urlerror") {
    if (++urlCalls === 1)
      send({
        id,
        error: {
          code: -32042,
          message: "URL elicitation needed",
          data: { elicitations: args.elicitations },
        },
      });
    else send({ id, result: text(`succeeded on call ${urlCalls}`) });
  }
}

const trigger = process.env.ELICIT_TRIGGER;
const schema = { type: "object", additionalProperties: true, properties: {} };
const tools = ["elicit", "urlerror"].map((name) => ({
  name,
  description: name,
  inputSchema: schema,
}));

for await (const line of createInterface({ input: process.stdin })) {
  const message = JSON.parse(line);
  if (message.method === undefined) {
    waiting.get(message.id)?.(message.error ?? message.result);
    waiting.delete(message.id);
  } else if (message.method === "initialize") {
    send({
      id: message.id,
      result: {
        protocolVersion: message.params.protocolVersion,
        capabilities: { tools: {} },
        serverInfo: { name: "elicitfixture", version: "1" },
      },
    });
  } else if (message.method === "notifications/initialized") {
    if (trigger)
      when(trigger, async () => {
        const params = JSON.parse(readFileSync(trigger, "utf8"));
        record(params, await elicit(params).reply);
      });
  } else if (message.method === "tools/list") {
    send({ id: message.id, result: { tools } });
  } else if (message.method === "tools/call") {
    void call(message.id, message.params.name, message.params.arguments);
  } else if (message.id !== undefined) {
    send({
      id: message.id,
      error: { code: -32601, message: "Method not found" },
    });
  }
}
process.exit(0);
