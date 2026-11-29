import type {
  Image,
  Link,
  PhrasingContent,
  RootContent,
  TableCell,
} from "mdast";

export type LinkTarget =
  | { kind: "web"; url: string }
  | { kind: "task"; tid: number }
  | { kind: "local"; path: string }
  | { kind: "unresolved"; reason: string };

export function resolvePosixPath(base: string, path: string): string {
  const parts: string[] = [];
  const absolute = path.startsWith("/") ? path : `${base}/${path}`;
  for (const part of absolute.split("/")) {
    if (part === "..") parts.pop();
    else if (part && part !== ".") parts.push(part);
  }
  return `/${parts.join("/")}`;
}

export function normalizeFilePath(path: string, cwd?: string): string {
  if (!cwd && !path.startsWith("/")) return path;
  return resolvePosixPath(cwd ?? "/", path);
}

export function classifyLinkTarget(
  url: string,
  baseDir: string | URL | null,
): LinkTarget {
  const destination = url.split("#", 1)[0]!;
  const path = destination.replace(/:\d+(?::\d+)?$/, "");
  const fileWithLine = path !== destination && /^[^:]*[./][^:]*$/.test(path);
  // Match schemes after the browser's URL preprocessing.
  const scheme = /^[a-z][a-z0-9+.-]*:/i
    .exec(url.replace(/^[\x00-\x20]+/, "").replace(/[\t\n\r]/g, ""))?.[0]
    .toLowerCase();
  if (
    scheme &&
    !fileWithLine &&
    !["http:", "https:", "mailto:", "file:"].includes(scheme)
  ) {
    return { kind: "unresolved", reason: "unsupported URL scheme" };
  }
  if (baseDir instanceof URL) return classifyWebLink(url, baseDir);
  if (baseDir !== null && !baseDir.startsWith("/")) {
    throw new Error("A local file base directory must be absolute");
  }
  const task = /^\/task\/(\d+)$/.exec(url);
  if (task) {
    const tid = Number(task[1]);
    if (Number.isSafeInteger(tid)) return { kind: "task", tid };
  }
  if (url.startsWith("#")) {
    return { kind: "unresolved", reason: "in-page anchor" };
  }
  if (scheme === "file:") {
    try {
      const parsed = new URL(url);
      if (parsed.hostname && parsed.hostname !== "localhost") {
        return { kind: "unresolved", reason: "file URL names another host" };
      }
      return {
        kind: "local",
        path: resolvePosixPath("/", decodeURIComponent(parsed.pathname)),
      };
    } catch {
      return { kind: "unresolved", reason: "malformed file URL" };
    }
  }

  if (url.startsWith("//") || (scheme && !fileWithLine)) {
    return classifyWebLink(url);
  }
  if (!path) return { kind: "unresolved", reason: "empty path" };
  if (!path.startsWith("/") && baseDir === null) {
    return {
      kind: "unresolved",
      reason: "relative path; the working directory is not known",
    };
  }
  return { kind: "local", path: resolvePosixPath(baseDir ?? "/", path) };
}

function classifyWebLink(url: string, baseUrl?: URL): LinkTarget {
  try {
    const target = new URL(url, baseUrl);
    if (
      target.protocol === "http:" ||
      target.protocol === "https:" ||
      (!baseUrl && target.protocol === "mailto:")
    ) {
      return { kind: "web", url: target.href };
    }
  } catch (error) {
    if (!(error instanceof TypeError)) throw error;
  }
  return { kind: "unresolved", reason: "unsupported web destination" };
}

export type FileLinkNode = Link | Image;

export function collectHostedLinks(
  nodes: readonly (PhrasingContent | TableCell)[],
  baseDir: string | URL | null,
) {
  const links: {
    node: FileLinkNode;
    anchor: Link | null;
    target: LinkTarget;
  }[] = [];
  function visit(node: RootContent, anchor: Link | null) {
    if (node.type === "link" || node.type === "image") {
      const target = classifyLinkTarget(node.url, baseDir);
      if (target.kind === "web" && node.type === "link") anchor ??= node;
      links.push({ node, target, anchor });
    }
    if ("children" in node) {
      for (const child of node.children) visit(child, anchor);
    }
  }
  for (const node of nodes) visit(node, null);
  return links;
}
