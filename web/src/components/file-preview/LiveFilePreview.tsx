import { useEffect, useRef, useState } from "preact/hooks";
import type { DirectoryListing as DirectoryListingData } from "../../generated/protocol";
import {
  isContentDocumentPath,
  isPatchPath,
  isSvgPath,
} from "../../lib/fileFormats";
import { type LocalFileAccess, useLiveFileAccess } from "../LocalFileContext";
import { DiffResult } from "../diff/DiffResult";
import { ResultImages } from "../ResultImages";
import { DirectoryListing } from "./DirectoryListing";
import { FileContentPreview } from "./FileContentPreview";

type LiveFileState =
  | { kind: "loading" }
  | { kind: "image"; dataUrl: string }
  | { kind: "directory"; listing: DirectoryListingData }
  | { kind: "text"; text: string }
  | { kind: "unavailable"; reason: string };

const loading: LiveFileState = { kind: "loading" };

export function liveFileUrl(tid: number, path: string): string {
  return `/api/live-file?tid=${tid}&path=${encodeURIComponent(path)}`;
}

export function previewUrl(tid: number, path: string): string {
  return `/preview?tid=${tid}&path=${encodeURIComponent(path)}`;
}

export function fileTabUrl(tid: number, path: string): string {
  return isContentDocumentPath(path)
    ? previewUrl(tid, path)
    : liveFileUrl(tid, path);
}

function useLiveFile(tid: number, path: string) {
  const placeholder = useRef<HTMLDivElement>(null);
  const [state, setState] = useState<LiveFileState>(loading);

  useEffect(() => {
    setState(loading);
    const controller = new AbortController();
    let started = false;

    async function load(): Promise<LiveFileState> {
      const response = await fetch(liveFileUrl(tid, path), {
        cache: "no-store",
        signal: controller.signal,
      });
      if (!response.ok) {
        return { kind: "unavailable", reason: await response.text() };
      }
      const mediaType = response.headers.get("Content-Type");
      if (mediaType === "application/json") {
        return {
          kind: "directory",
          listing: (await response.json()) as DirectoryListingData,
        };
      }
      if (mediaType?.startsWith("image/")) {
        const blob = await response.blob();
        const dataUrl = await new Promise<string>((resolve, reject) => {
          const reader = new FileReader();
          reader.onload = () => {
            resolve(reader.result as string);
          };
          reader.onerror = () => {
            reject(new Error(reader.error!.message));
          };
          reader.readAsDataURL(blob);
        });
        return { kind: "image", dataUrl };
      }
      return { kind: "text", text: await response.text() };
    }

    function finish(value: LiveFileState) {
      if (!controller.signal.aborted) setState(value);
    }

    const observer = new IntersectionObserver((entries) => {
      if (started || !entries.some((entry) => entry.isIntersecting)) return;
      started = true;
      observer.disconnect();
      void load().then(finish, (error: unknown) => {
        finish({
          kind: "unavailable",
          reason: error instanceof Error ? error.message : String(error),
        });
      });
    });
    observer.observe(placeholder.current!);
    return () => {
      observer.disconnect();
      controller.abort();
    };
  }, [tid, path]);

  return { placeholder, state };
}

export function LiveFilePreview({
  path,
  linkImage = false,
}: {
  path: string;
  linkImage?: boolean;
}) {
  const access = useLiveFileAccess(path);
  return access ? (
    <LiveFileContent access={access} path={path} linkImage={linkImage} />
  ) : null;
}

function LiveFileContent({
  access,
  path,
  linkImage,
}: {
  access: LocalFileAccess;
  path: string;
  linkImage: boolean;
}) {
  const { tid } = access;
  const { placeholder, state } = useLiveFile(tid, path);

  return (
    <div
      ref={placeholder}
      style={
        state.kind === "loading" || state.kind === "unavailable"
          ? { minHeight: "4rem" }
          : undefined
      }
    >
      {state.kind === "loading" && <div class="source-loading">Loading…</div>}
      {state.kind === "unavailable" && (
        <div class="source-loading">Unavailable: {state.reason}</div>
      )}
      {state.kind === "image" &&
        (linkImage ? (
          <a
            class="live-file-image-link"
            href={liveFileUrl(tid, path)}
            target="_blank"
            rel="noopener noreferrer"
          >
            <ResultImages srcs={[state.dataUrl]} />
          </a>
        ) : (
          <ResultImages srcs={[state.dataUrl]} />
        ))}
      {state.kind === "directory" && (
        <DirectoryListing path={path} listing={state.listing} access={access} />
      )}
      {state.kind === "text" &&
        (isPatchPath(path) ? (
          <DiffResult content={state.text} />
        ) : (
          <FileContentPreview
            filePath={path}
            content={state.text}
            renderedView={
              isContentDocumentPath(path) && !isSvgPath(path) ? (
                <div class="live-file-frame">
                  <iframe src={previewUrl(tid, path)} title={path} />
                </div>
              ) : undefined
            }
            svgLink={
              linkImage && isSvgPath(path) ? previewUrl(tid, path) : undefined
            }
          />
        ))}
    </div>
  );
}
