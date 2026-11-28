import { defineConfig } from "vite";
import preact from "@preact/preset-vite";
import type { ServerOptions } from "https";
import { readFileSync, existsSync } from "fs";

const tlsCert = process.env.CYDO_TLS_CERT;
const tlsKey = process.env.CYDO_TLS_KEY;
const backendPort = process.env.CYDO_LISTEN_PORT ?? "3940";

const backendProto = tlsCert && tlsKey ? "https" : "http";
const backendProxy = {
  target: backendProto + "://localhost:" + backendPort,
  secure: false,
};

const https: ServerOptions | undefined =
  tlsCert && tlsKey && existsSync(tlsCert) && existsSync(tlsKey)
    ? { cert: readFileSync(tlsCert!), key: readFileSync(tlsKey!) }
    : undefined;

export default defineConfig({
  plugins: [
    preact(),
    {
      name: "cydo-login-stylesheet",
      configureServer(server) {
        server.middlewares.use((request, _response, next) => {
          if (request.url === "/login.css")
            request.url = "/src/login.css?direct";
          next();
        });
      },
    },
  ],
  server: {
    https,
    proxy: {
      "/ws": { ...backendProxy, ws: true },
      "/api": backendProxy,
      "/auth": backendProxy,
      "/preview": backendProxy,
      "^/": {
        ...backendProxy,
        bypass(request) {
          const host = request.headers.host?.toLowerCase().split(":")[0];
          if (host !== "cydo-content.localhost") return request.url;
        },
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
    rollupOptions: {
      input: ["index.html", "src/login.css"],
      output: {
        assetFileNames: (asset) =>
          asset.names.includes("login.css")
            ? "login.css"
            : "assets/[name]-[hash][extname]",
      },
    },
  },
});
