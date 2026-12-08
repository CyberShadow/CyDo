import { serverEndpoints } from "./serverEndpoints";
import type { DraftImageUploadResponse } from "./protocol";

export interface PendingImage {
  id: string;
  name: string;
  mediaType: string;
  dataURL: string;
  file: Blob;
}

export function draftImageUrl(tid: number, id: string): string {
  return `${serverEndpoints.draftImage}?${new URLSearchParams({ tid: String(tid), id })}`;
}

export class DraftImageUploadRefused extends Error {}

export async function uploadDraftImage(
  tid: number,
  image: PendingImage,
  signal: AbortSignal,
): Promise<DraftImageUploadResponse> {
  const name = new URLSearchParams({ name: image.name });
  const response = await fetch(`${draftImageUrl(tid, image.id)}&${name}`, {
    method: "POST",
    body: image.file,
    headers: { "Content-Type": image.mediaType },
    signal,
  });
  if (!response.ok) throw new DraftImageUploadRefused(await response.text());
  return (await response.json()) as DraftImageUploadResponse;
}
