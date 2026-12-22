import { serverEndpoints, serverPrefix } from "./src/serverEndpoints";
import { defineConfig } from "vite";
import preact from "@preact/preset-vite";
import type { ServerOptions } from "https";
import { readFileSync, existsSync } from "fs";

const tlsCert = process.env.CYDO_TLS_CERT;
const tlsKey = process.env.CYDO_TLS_KEY;
const backendPort = process.env.CYDO_LISTEN_PORT ?? "3940";

const assetsDir = serverEndpoints.assets.slice(1);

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
  worker: { format: "es" },
  plugins: [
    preact({ exclude: [/node_modules/, /\/src\/login\.ts$/] }),
    {
      name: "cydo-login-assets",
      configureServer(server) {
        server.middlewares.use((request, _response, next) => {
          if (request.url === "/login.css")
            request.url = "/src/login.css?direct";
          if (request.url === "/login.js") request.url = "/src/login.ts";
          next();
        });
      },
    },
  ],
  server: {
    https,
    proxy: {
      [`^${serverPrefix}(?:/|\\?|$)`]: { ...backendProxy, ws: true },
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
    assetsDir,
    sourcemap: true,
    rollupOptions: {
      input: ["index.html", "src/login.css", "src/login.ts"],
      output: {
        entryFileNames: (entry) =>
          entry.facadeModuleId?.endsWith("/src/login.ts")
            ? "login.js"
            : `${assetsDir}/[name]-[hash].js`,
        assetFileNames: (asset) =>
          asset.names.includes("login.css")
            ? "login.css"
            : `${assetsDir}/[name]-[hash][extname]`,
      },
    },
  },
});
