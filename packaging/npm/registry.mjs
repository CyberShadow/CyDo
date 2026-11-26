import { once } from "node:events";
import { readdir, readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";

function readManifest(tarball) {
  const archive = gunzipSync(tarball);
  // npm pack writes 512-byte tar headers and pads each entry to a block.
  for (let offset = 0; offset < archive.length; ) {
    const name = archive.toString("utf8", offset, offset + 100).split("\0")[0];
    if (!name) break;
    const size = parseInt(
      archive.toString("ascii", offset + 124, offset + 136),
      8
    );
    const start = offset + 512;
    if (name === "package/package.json") {
      return JSON.parse(archive.toString("utf8", start, start + size));
    }
    offset = start + Math.ceil(size / 512) * 512;
  }
  throw new Error("Missing package/package.json in npm tarball");
}

export async function readPackages(directory) {
  const filenames = (await readdir(directory)).filter((name) =>
    name.endsWith(".tgz")
  );
  return Promise.all(
    filenames.map(async (filename) => {
      const tarball = await readFile(join(directory, filename));
      return { filename, tarball, manifest: readManifest(tarball) };
    })
  );
}

export async function withRegistry(packages, run) {
  const routes = new Map();
  const server = createServer((request, response) => {
    const route = routes.get(decodeURIComponent(request.url));
    if (!route) {
      response.writeHead(404).end();
      return;
    }
    response
      .writeHead(200, { "Content-Type": route.contentType })
      .end(route.body);
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const registry = `http://127.0.0.1:${server.address().port}`;
  try {
    for (const { filename, tarball, manifest } of packages) {
      const { name, version } = manifest;
      routes.set(`/${name}`, {
        contentType: "application/json",
        body: JSON.stringify({
          name,
          "dist-tags": { latest: version },
          versions: {
            [version]: {
              ...manifest,
              dist: { tarball: `${registry}/${filename}` },
            },
          },
        }),
      });
      routes.set(`/${filename}`, {
        contentType: "application/octet-stream",
        body: tarball,
      });
    }
    return await run(registry);
  } finally {
    await new Promise((resolve) => server.close(resolve));
  }
}
