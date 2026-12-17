import { createInterface } from "node:readline";

const methods = new Map([
  [
    "initialize",
    ({ protocolVersion }) => ({
      protocolVersion,
      capabilities: { tools: {} },
      serverInfo: { name: "fixture", version: "1" },
    }),
  ],
  [
    "tools/list",
    () => ({
      tools: [
        {
          name: "CreateWorktree",
          description: "Return a fixed fixture marker",
          inputSchema: {
            type: "object",
            properties: {},
            additionalProperties: false,
          },
        },
      ],
    }),
  ],
  [
    "tools/call",
    ({ name }) =>
      name === "CreateWorktree"
        ? { content: [{ type: "text", text: "mcp-fixture-marker" }] }
        : undefined,
  ],
]);

for await (const line of createInterface({ input: process.stdin })) {
  const { id, method, params } = JSON.parse(line);
  if (id === undefined) continue;
  const result = methods.get(method)?.(params);
  const response =
    result === undefined
      ? { error: { code: -32601, message: "Method not found" } }
      : { result };
  console.log(JSON.stringify({ jsonrpc: "2.0", id, ...response }));
}
