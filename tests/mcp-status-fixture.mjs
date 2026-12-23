import {
  appendFileSync,
  readFileSync,
  renameSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import { serveStdio } from "./third-party-mcp-fixture.mjs";

const [mode, path, initializeLog] = process.argv.slice(2);

function publishMarker(path, value) {
  const temporary = `${path}.tmp`;
  writeFileSync(temporary, value);
  renameSync(temporary, path);
}

switch (mode) {
  case "stdio":
    switch (readFileSync(path, "utf8").trim()) {
      case "fail":
        console.error("MCP fixture is disabled by the test flag");
        process.exit(1);
      case "ok":
        await serveStdio(() => appendFileSync(initializeLog, "initialize\n"));
        break;
      default:
        throw new Error("Expected MCP fixture flag to be ok or fail");
    }
    break;
  case "http": {
    const server = createServer((request, response) => {
      const base = `http://127.0.0.1:${server.address().port}`;
      let metadata;
      if (request.url.startsWith("/.well-known/oauth-protected-resource")) {
        metadata = { resource: base + "/mcp", authorization_servers: [base] };
      } else if (
        request.url.startsWith("/.well-known/oauth-authorization-server")
      ) {
        metadata = {
          issuer: base,
          authorization_endpoint: base + "/authorize",
          token_endpoint: base + "/token",
          registration_endpoint: base + "/register",
          response_types_supported: ["code"],
          code_challenge_methods_supported: ["S256"],
        };
      } else if (request.url === "/register" && request.method === "POST") {
        request.resume();
        metadata = {
          client_id: "fixture-client",
          token_endpoint_auth_method: "none",
        };
      } else {
        response.writeHead(401, {
          "WWW-Authenticate": `Bearer resource_metadata="${base}/.well-known/oauth-protected-resource/mcp"`,
        });
        response.end();
        return;
      }
      response.writeHead(200, { "Content-Type": "application/json" });
      response.end(JSON.stringify(metadata));
    });
    server.listen(0, "127.0.0.1", () => {
      publishMarker(path, `http://127.0.0.1:${server.address().port}/mcp\n`);
    });
    break;
  }
  default:
    throw new Error("Expected stdio or http fixture mode");
}
