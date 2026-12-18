import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";
import type { Socket } from "node:net";
import { expect, it } from "vitest";
import { openNodeWebSocket } from "./webSocket";

it("opens a Node WebSocket without offering an extension", async () => {
  const server = createServer();
  const sockets = new Set<Socket>();
  server.on("connection", (socket) => {
    sockets.add(socket);
    socket.once("close", () => sockets.delete(socket));
  });

  let extensionOffer: string | undefined;
  server.on("upgrade", (request, socket) => {
    extensionOffer = request.headers["sec-websocket-extensions"];
    const key = request.headers["sec-websocket-key"];
    assert(typeof key === "string");
    const accept = createHash("sha1")
      .update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
      .digest("base64");
    const headers = [
      "HTTP/1.1 101 Switching Protocols",
      "Upgrade: websocket",
      "Connection: Upgrade",
      `Sec-WebSocket-Accept: ${accept}`,
    ];
    if (extensionOffer?.includes("permessage-deflate")) {
      headers.push("Sec-WebSocket-Extensions: permessage-deflate");
    }
    socket.write(headers.join("\r\n") + "\r\n\r\n");
  });

  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  try {
    const address = server.address();
    assert(address && typeof address !== "string");
    const ws = openNodeWebSocket(`ws://127.0.0.1:${address.port}`);
    await new Promise<void>((resolve, reject) => {
      ws.addEventListener(
        "open",
        () => {
          resolve();
        },
        { once: true },
      );
      ws.addEventListener(
        "error",
        () => {
          reject(new Error("WebSocket upgrade failed"));
        },
        {
          once: true,
        },
      );
    });

    expect(extensionOffer).toBeUndefined();
    expect(ws.extensions).toBe("");
  } finally {
    const closed = once(server, "close");
    server.close();
    for (const socket of sockets) socket.destroy();
    await closed;
  }
});
