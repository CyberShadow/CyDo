import { defineConfig } from "vite";
import preact from "@preact/preset-vite";
import type { ServerOptions } from "https";
import { readFileSync, existsSync } from "fs";

const tlsCert = process.env.CYDO_TLS_CERT;
const tlsKey = process.env.CYDO_TLS_KEY;
const backendPort = process.env.CYDO_LISTEN_PORT ?? "3940";

const backendProto = tlsCert && tlsKey ? "https" : "http";

const https: ServerOptions | undefined =
  tlsCert && tlsKey && existsSync(tlsCert) && existsSync(tlsKey)
    ? { cert: readFileSync(tlsCert!), key: readFileSync(tlsKey!) }
    : undefined;

export default defineConfig({
  plugins: [preact()],
  server: {
    https,
    proxy: {
      "/ws": {
        target: `${backendProto}://localhost:${backendPort}`,
        ws: true,
        secure: false,
      },
      "/api": {
        target: `${backendProto}://localhost:${backendPort}`,
        secure: false,
      },
      "/auth": {
        target: `${backendProto}://localhost:${backendPort}`,
        secure: false,
      },
    },
  },
  optimizeDeps: {
    esbuildOptions: {
      minify: false,
    },
  },
  esbuild: {
    keepNames: true,
  },
  build: {
    outDir: "dist",
    sourcemap: true,
  },
});
