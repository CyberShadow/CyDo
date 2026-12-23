import { useState } from "preact/hooks";
import { serverEndpoints } from "../../serverEndpoints";
import type { DirectoryListing as DirectoryListingData } from "../../generated/protocol";
import {
  isContentDocumentPath,
  isPatchPath,
  isSvgPath,
} from "../../lib/fileFormats";
import { formatBytes } from "../../lib/formatBytes";
import { basename } from "../../lib/shellStreamModel";
import { useVisibleFetch } from "../../useVisibleFetch";
import { type LocalFileAccess, useLiveFileAccess } from "../LocalFileContext";
import { DiffResult } from "../diff/DiffResult";
import { ResultImages } from "../ResultImages";
import { DirectoryListing } from "./DirectoryListing";
import { FileContentPreview } from "./FileContentPreview";

type LiveFileValue =
  | { kind: "image"; dataUrl: string }
  | { kind: "directory"; listing: DirectoryListingData }
  | { kind: "text"; text: string }
  | { kind: "media"; element: "video" | "audio"; version: string }
  | { kind: "pdf" | "binary"; size: number | null };

export function liveFileUrl(tid: number, path: string): string {
  return `${serverEndpoints.liveFile}?tid=${tid}&path=${encodeURIComponent(path)}`;
}

export function previewUrl(tid: number, path: string): string {
  return `${serverEndpoints.preview}?tid=${tid}&path=${encodeURIComponent(path)}`;
}

export function fileTabUrl(tid: number, path: string): string {
  return isContentDocumentPath(path)
    ? previewUrl(tid, path)
    : liveFileUrl(tid, path);
}

async function parseLiveFile(response: Response): Promise<LiveFileValue> {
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
  const element = mediaType?.startsWith("video/")
    ? "video"
    : mediaType?.startsWith("audio/")
      ? "audio"
      : null;
  if (element) {
    await response.body!.cancel();
    return { kind: "media", element, version: response.headers.get("ETag")! };
  }
  if (
    mediaType === "application/pdf" ||
    mediaType === "application/octet-stream"
  ) {
    const length = response.headers.get("Content-Length");
    await response.body!.cancel();
    return {
      kind: mediaType === "application/pdf" ? "pdf" : "binary",
      size: length === null ? null : Number(length),
    };
  }
  return { kind: "text", text: await response.text() };
}

// The router takes over a link unless it has a target or a non-empty download
// name, so every live-file link needs one of the two.
function MediaPlayer({
  element: Element,
  url,
  name,
  version,
}: {
  element: "video" | "audio";
  url: string;
  name: string;
  version: string;
}) {
  const [failed, setFailed] = useState(false);
  if (failed)
    return (
      <div class="source-loading live-file-notice">
        Cannot play this file in the browser.{" "}
        <a href={url} download={name}>
          Download
        </a>
      </div>
    );
  return (
    <Element
      class={Element === "video" ? "tool-result-image" : "live-file-audio"}
      // The server ignores the version. It stops the browser from reusing
      // cached data after the file changes.
      src={`${url}&version=${encodeURIComponent(version)}`}
      controls
      preload="metadata"
      onError={() => {
        setFailed(true);
      }}
    />
  );
}

function sizeLabel(label: string, size: number | null) {
  return size === null ? label : `${label}, ${formatBytes(size)}`;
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
  const { placeholder, state } = useVisibleFetch(
    liveFileUrl(tid, path),
    parseLiveFile,
  );

  const value = state.kind === "ready" ? state.value : undefined;

  return (
    <div ref={placeholder} style={value ? undefined : { minHeight: "4rem" }}>
      {state.kind === "loading" && <div class="source-loading">Loading…</div>}
      {state.kind === "unavailable" && (
        <div class="source-loading">Unavailable: {state.reason}</div>
      )}
      {value?.kind === "image" &&
        (linkImage ? (
          <a
            class="live-file-image-link"
            href={liveFileUrl(tid, path)}
            target="_blank"
            rel="noopener noreferrer"
          >
            <ResultImages srcs={[value.dataUrl]} />
          </a>
        ) : (
          <ResultImages srcs={[value.dataUrl]} />
        ))}
      {value?.kind === "media" && (
        <MediaPlayer
          element={value.element}
          url={liveFileUrl(tid, path)}
          name={basename(path)}
          version={value.version}
        />
      )}
      {value?.kind === "pdf" && (
        <div class="source-loading live-file-notice">
          {sizeLabel("PDF document", value.size)}{" "}
          <a
            href={liveFileUrl(tid, path)}
            target="_blank"
            rel="noopener noreferrer"
          >
            Open
          </a>
        </div>
      )}
      {value?.kind === "binary" && (
        <div class="source-loading live-file-notice">
          {sizeLabel("Binary file", value.size)}{" "}
          <a href={liveFileUrl(tid, path)} download={basename(path)}>
            Download
          </a>
        </div>
      )}
      {value?.kind === "directory" && (
        <DirectoryListing path={path} listing={value.listing} access={access} />
      )}
      {value?.kind === "text" &&
        (isPatchPath(path) ? (
          <DiffResult content={value.text} />
        ) : (
          <FileContentPreview
            filePath={path}
            content={value.text}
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
