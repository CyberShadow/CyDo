import { parseGitObjectUri } from "./gitObjectUri";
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
  | {
      kind: "git-commit";
      hash: string;
      repositories: string[];
      repositoryGiven: boolean;
    }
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
  // Match schemes after the browser's URL preprocessing.
  const preprocessed = url
    .replace(/^[\x00-\x20]+/, "")
    .replace(/[\t\n\r]/g, "");
  const scheme = /^[a-z][a-z0-9+.-]*:/i.exec(preprocessed)?.[0].toLowerCase();
  if (scheme === "x-git-object:") {
    return classifyGitObject(preprocessed.slice(scheme.length), baseDir);
  }
  const destination = url.split("#", 1)[0]!;
  const path = destination.replace(/:\d+(?::\d+)?$/, "");
  const fileWithLine = path !== destination && /^[^:]*[./][^:]*$/.test(path);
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

function classifyGitObject(
  rest: string,
  baseDir: string | URL | null,
): LinkTarget {
  if (baseDir instanceof URL) {
    return {
      kind: "unresolved",
      reason: "git objects resolve only in local documents",
    };
  }
  if (baseDir !== null && !baseDir.startsWith("/")) {
    throw new Error("A local file base directory must be absolute");
  }
  const parsed = parseGitObjectUri(rest);
  if ("reason" in parsed) return { kind: "unresolved", reason: parsed.reason };

  const repositoryGiven = parsed.repositories.length > 0;
  if (!repositoryGiven && baseDir === null) {
    return { kind: "unresolved", reason: "the working directory is not known" };
  }
  const repositories = new Set<string>();
  for (const value of repositoryGiven ? parsed.repositories : [baseDir!]) {
    let path: string;
    if (value.startsWith("/")) {
      path = resolvePosixPath("/", value);
    } else if (/^file:/i.test(value)) {
      try {
        const url = new URL(value);
        if (url.hostname && url.hostname !== "localhost") continue;
        path = resolvePosixPath("/", decodeURIComponent(url.pathname));
      } catch {
        return {
          kind: "unresolved",
          reason: "malformed file URL or percent escape",
        };
      }
    } else if (/^[^/]*:/.test(value)) {
      continue;
    } else {
      if (baseDir === null) {
        return {
          kind: "unresolved",
          reason: "relative repository; the working directory is not known",
        };
      }
      path = resolvePosixPath(baseDir, value);
    }
    if (path.includes("\0"))
      return { kind: "unresolved", reason: "repository path contains NUL" };
    if (new TextEncoder().encode(path).length > 4096) {
      return { kind: "unresolved", reason: "repository path is too long" };
    }
    repositories.add(path);
  }
  if (repositories.size === 0) {
    return {
      kind: "unresolved",
      reason: `remote repository \`${parsed.repositories.join(", ")}\`; only local repositories are read`,
    };
  }
  if (repositories.size > 8) {
    return {
      kind: "unresolved",
      reason: "at most 8 repositories are supported",
    };
  }
  return {
    kind: "git-commit",
    hash: parsed.hash,
    repositories: [...repositories],
    repositoryGiven,
  };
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
