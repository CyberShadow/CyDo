import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

export default async function (pi) {
  const child = spawn(config.cydo, ["mcp-server"], {
    env: config.env,
    stdio: ["pipe", "pipe", "inherit"],
  });
  const pending = new Map();
  const cancelled = new Set();
  let nextId = 0;
  let closed;
  function close(error) {
    if (closed) return;
    closed = error;
    for (const { reject } of pending.values()) reject(error);
    pending.clear();
    cancelled.clear();
    child.stdin.destroy();
  }
  child.on("error", close);
  child.stdin.on("error", close);
  child.on("close", (code, signal) =>
    close(new Error(`cydo mcp-server exited (${signal ?? code})`)),
  );
  createInterface({ input: child.stdout }).on("line", (line) => {
    try {
      const reply = JSON.parse(line);
      if (reply.method) return;
      const request = pending.get(reply.id);
      if (!request) {
        if (cancelled.delete(reply.id)) return;
        throw new Error(`Unexpected MCP response ID ${reply.id}`);
      }
      pending.delete(reply.id);
      if (reply.error) request.reject(new Error(reply.error.message));
      else request.resolve(reply.result);
    } catch (error) {
      close(error);
    }
  });

  function send(message) {
    if (closed) throw closed;
    child.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
  }

  function request(method, params, signal) {
    signal?.throwIfAborted();
    const id = ++nextId;
    const cancel = () => {
      if (pending.has(id) && !closed) {
        send({ method: "notifications/cancelled", params: { requestId: id } });
        const request = pending.get(id);
        pending.delete(id);
        cancelled.add(id);
        request.reject(signal.reason);
      }
    };
    return new Promise((resolve, reject) => {
      send({ id, method, params });
      pending.set(id, { resolve, reject });
      signal?.addEventListener("abort", cancel, { once: true });
    }).finally(() => signal?.removeEventListener("abort", cancel));
  }

  try {
    await request("initialize", {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "cydo-pi", version: "1" },
    });
    send({ method: "notifications/initialized" });
    const { tools } = await request("tools/list");
    const actual = tools.map(({ name }) => name).sort();
    const expected = [...config.tools].sort();
    if (actual.length !== expected.length || actual.some((name, i) => name !== expected[i])) {
      throw new Error(`CyDo MCP tools changed: expected ${expected}, received ${actual}`);
    }

    for (const { name, description, inputSchema } of tools) {
      pi.registerTool({
        name: `mcp__cydo__${name}`,
        label: name,
        description,
        exposure: "model-only",
        executionMode: "sequential",
        parameters: inputSchema,
        async execute(toolCallId, args, signal) {
          const result = await request(
            "tools/call",
            { name, arguments: args, _meta: { callId: toolCallId } },
            signal,
          );
          if (result.isError) {
            throw new Error(result.content.map(({ text }) => text).join("\n"));
          }
          return {
            content: result.content.map((block) => {
              switch (block.type) {
                case "text":
                  return { type: "text", text: block.text };
                case "image":
                  return { type: "image", data: block.data, mimeType: block.mimeType };
                default:
                  throw new Error(`Unexpected MCP content type ${block.type}`);
              }
            }),
          };
        },
      });
    }
    const bridgePath = fileURLToPath(import.meta.url);
    const warnedForeign = new Set();
    pi.on("before_agent_start", (_event, ctx) => {
      const foreign = new Set();
      for (const tool of pi.getAllTools()) {
        if (tool.name.startsWith("mcp__cydo__") && tool.sourceInfo?.path !== bridgePath) {
          foreign.add(tool.name);
          if (!warnedForeign.has(tool.name)) {
            warnedForeign.add(tool.name);
            ctx.ui.notify(
              `Ignored tool ${tool.name} from ${tool.sourceInfo?.path ?? "another source"}: the mcp__cydo__ namespace is reserved for CyDo.`,
              "warning",
            );
          }
        }
      }
      if (foreign.size > 0) {
        const active = pi.getActiveTools();
        const filtered = active.filter((name) => !foreign.has(name));
        if (filtered.length !== active.length) {
          pi.setActiveTools(filtered);
        }
      }
    });
    pi.registerCommand(config.correction, {
      description: "Record the CyDo workflow result",
      handler: (content) =>
        pi.sendMessage({ customType: "cydo", content, display: true }, { triggerTurn: false }),
    });
    pi.on("session_shutdown", () => child.stdin.end());
  } catch (error) {
    child.stdin.end();
    throw error;
  }
}
