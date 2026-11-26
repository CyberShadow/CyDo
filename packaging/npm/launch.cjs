#!/usr/bin/env node
"use strict";

if (process.platform !== "linux" || process.arch !== "x64") {
  console.error(`CyDo is unavailable on ${process.platform}/${process.arch}.`);
  process.exit(1);
}

let binary;
try {
  binary = require.resolve("cydo-linux-x64/cydo");
} catch (error) {
  if (error.code !== "MODULE_NOT_FOUND") throw error;
  console.error(
    "CyDo requires the cydo-linux-x64 optional package. Reinstall without --omit=optional."
  );
  process.exit(1);
}

if (typeof process.execve !== "function") {
  console.error("CyDo requires Node.js >= 22.15.0.");
  process.exit(1);
}

process.execve(binary, [binary, ...process.argv.slice(2)], process.env);
