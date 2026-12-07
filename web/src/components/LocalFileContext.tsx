import { createContext, Fragment, type ComponentChildren } from "preact";
import { useContext } from "preact/hooks";
import { resolvePosixPath } from "../lib/localFileLinks";

export interface LocalFileAccess {
  tid: number;
  baseDir: string | null;
  agentCwd?: string;
  ancestorPaths: readonly string[];
  openInFileViewer?(path: string): void;
}

export const LocalFileContext = createContext<
  LocalFileAccess | { webUrl: URL } | { unavailableReason: string } | null
>(null);

export function useLocalFileAccess(): LocalFileAccess | null {
  const base = useContext(LocalFileContext);
  return base && "baseDir" in base ? base : null;
}

export function useLiveFileAccess(path: string | null): LocalFileAccess | null {
  const access = useLocalFileAccess();
  return path?.startsWith("/") ? access : null;
}

export function LocalFileDocument({
  filePath,
  agentReported = false,
  children,
}: {
  filePath: string;
  agentReported?: boolean;
  children: ComponentChildren;
}) {
  const access = useLocalFileAccess();
  if (!access) return <Fragment key={filePath}>{children}</Fragment>;
  const origin = agentReported ? access.agentCwd : access.baseDir;
  const path =
    filePath.startsWith("/") || origin?.startsWith("/")
      ? resolvePosixPath(origin ?? "/", filePath)
      : null;
  const baseDir =
    path === null ? null : path.slice(0, path.lastIndexOf("/")) || "/";
  const ancestorPaths =
    path === null ? access.ancestorPaths : [...access.ancestorPaths, path];
  return (
    <LocalFileContext.Provider
      key={path ?? filePath}
      value={{ ...access, baseDir, ancestorPaths }}
    >
      {children}
    </LocalFileContext.Provider>
  );
}
