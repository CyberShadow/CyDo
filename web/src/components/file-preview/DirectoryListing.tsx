import type { DirectoryListing as DirectoryListingData } from "../../generated/protocol";
import { resolvePosixPath } from "../../lib/localFileLinks";
import type { LocalFileAccess } from "../LocalFileContext";
import { ExpandableRow } from "./ExpandableRow";
import { fileTabUrl, LiveFilePreview } from "./LiveFilePreview";
import { OpenInFileViewerButton } from "./OpenInFileViewerButton";

function formatFileSize(bytes: number) {
  let size = bytes;
  for (const unit of ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]) {
    if (size < 1024) return `${Number(size.toFixed(1))} ${unit}`;
    size /= 1024;
  }
}

export function DirectoryListing({
  path,
  listing,
  access,
}: {
  path: string;
  listing: DirectoryListingData;
  access: LocalFileAccess;
}) {
  const remaining = listing.total - listing.entries.length;
  return (
    <div class="directory-listing">
      {listing.entries.map((entry, index) => {
        const entryPath = resolvePosixPath(path, entry.name);
        const isDirectory = entry.kind === "directory";
        const isFile = entry.kind === "file";
        return (
          <ExpandableRow
            summary={
              entry.size == null ? undefined : formatFileSize(entry.size)
            }
            key={entry.name_lossy ? index : entryPath}
            description={entryPath}
            copyPath={entry.name_lossy ? undefined : entryPath}
            labelHref={
              isFile && !entry.name_lossy
                ? fileTabUrl(access.tid, entryPath)
                : undefined
            }
            label={
              <span>
                <span
                  class={[
                    isDirectory && "directory-entry-name",
                    entry.name.startsWith(".") && "directory-entry-hidden",
                  ]
                    .filter(Boolean)
                    .join(" ")}
                >
                  {entry.name}
                  {isDirectory && "/"}
                </span>
                {entry.symlink_target !== undefined && (
                  <span class="directory-entry-target">
                    {" → "}
                    {entry.symlink_target}
                  </span>
                )}
              </span>
            }
            controls={
              isFile &&
              !entry.name_lossy && (
                <OpenInFileViewerButton path={entryPath} access={access} />
              )
            }
          >
            {!entry.name_lossy && (isDirectory || isFile) && (
              <LiveFilePreview path={entryPath} linkImage />
            )}
          </ExpandableRow>
        );
      })}
      {remaining > 0 && <div>… and {remaining} more</div>}
    </div>
  );
}
