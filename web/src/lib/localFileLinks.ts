import type {
  Image,
  Link,
  PhrasingContent,
  RootContent,
  TableCell,
} from "mdast";

export type LinkTarget =
  | { kind: "web" }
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
  if (baseDir instanceof URL) return { kind: "web" };
  if (baseDir !== null && !baseDir.startsWith("/")) {
    throw new Error("A local file base directory must be absolute");
  }
  const task = /^\/task\/(\d+)$/.exec(url);
  if (task) {
    const tid = Number(task[1]);
    if (Number.isSafeInteger(tid)) return { kind: "task", tid };
  }
  if (url.startsWith("#")) return { kind: "web" };
  if (/^file:/i.test(url)) {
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

  const destination = url.split("#", 1)[0]!;
  const path = destination.replace(/:\d+(?::\d+)?$/, "");
  const fileWithLine = path !== destination && /^[^:]*[./][^:]*$/.test(path);
  if (
    url.startsWith("//") ||
    (!fileWithLine && /^[a-z][a-z0-9+.-]*:/i.test(url))
  ) {
    return { kind: "web" };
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

export function resolveWebLink(url: string, baseUrl: URL): string | null {
  let target: URL;
  try {
    target = new URL(url, baseUrl);
  } catch (error) {
    if (error instanceof TypeError) return null;
    throw error;
  }
  return target.protocol === "http:" || target.protocol === "https:"
    ? target.href
    : null;
}

export type FileLinkNode = Link | Image;

export function collectHostedLinks(
  nodes: readonly (PhrasingContent | TableCell)[],
  baseDir: string | URL | null,
) {
  const links: {
    node: FileLinkNode;
    anchor: Link | null;
    target: Exclude<LinkTarget, { kind: "web" }>;
  }[] = [];
  function visit(node: RootContent, anchor: Link | null) {
    if (node.type === "link" || node.type === "image") {
      const target = classifyLinkTarget(node.url, baseDir);
      if (target.kind === "web") {
        if (node.type === "link") anchor ??= node;
      } else if (target.kind !== "task" || node.type === "link") {
        links.push({ node, target, anchor });
      }
    }
    if ("children" in node) {
      for (const child of node.children) visit(child, anchor);
    }
  }
  for (const node of nodes) visit(node, null);
  return links;
}
