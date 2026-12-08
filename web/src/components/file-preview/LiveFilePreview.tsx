import { serverEndpoints } from "../../serverEndpoints";
import type { DirectoryListing as DirectoryListingData } from "../../generated/protocol";
import {
  isContentDocumentPath,
  isPatchPath,
  isSvgPath,
} from "../../lib/fileFormats";
import { useVisibleFetch } from "../../useVisibleFetch";
import { type LocalFileAccess, useLiveFileAccess } from "../LocalFileContext";
import { DiffResult } from "../diff/DiffResult";
import { ResultImages } from "../ResultImages";
import { DirectoryListing } from "./DirectoryListing";
import { FileContentPreview } from "./FileContentPreview";

type LiveFileValue =
  | { kind: "image"; dataUrl: string }
  | { kind: "directory"; listing: DirectoryListingData }
  | { kind: "text"; text: string };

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
  return { kind: "text", text: await response.text() };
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
