import { pathToFileURL } from "node:url";
import { createInterface } from "node:readline";

const structuredContent = { note: "MCP fixture output", count: 1 };
const tools = [
  {
    name: "structured_note",
    description: "Return a structured test note",
    inputSchema: {
      type: "object",
      properties: {},
      additionalProperties: false,
    },
  },
];

export async function serveStdio(onInitialize = () => {}) {
  for await (const line of createInterface({ input: process.stdin })) {
    const { id, method, params } = JSON.parse(line);
    if (id === undefined) continue;
    let result;
    switch (method) {
      case "initialize":
        onInitialize();
        result = {
          protocolVersion: params.protocolVersion,
          capabilities: { tools: {} },
          serverInfo: { name: "mcpfixture", version: "1" },
        };
        break;
      case "tools/list":
        result = { tools };
        break;
      case "tools/call":
        if (params.name !== "structured_note")
          throw new Error(`Unexpected fixture tool: ${params.name}`);
        result = {
          content: [{ type: "text", text: JSON.stringify(structuredContent) }],
          structuredContent,
        };
        break;
      default:
        console.log(
          JSON.stringify({
            jsonrpc: "2.0",
            id,
            error: { code: -32601, message: "Method not found" },
          }),
        );
        continue;
    }
    console.log(JSON.stringify({ jsonrpc: "2.0", id, result }));
  }
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) await serveStdio();
